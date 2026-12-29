import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../models.dart';
import '../parsers/header_utils.dart';
import '../parsers/json_catalog_parser.dart';
import 'code_exec_guard.dart';
import 'maccms.dart';
import 'pan_share.dart';
import 'spider_jar.dart'
    show
        CodeApprovalDecision,
        SessionCodeApprovals,
        approvalDialogActions,
        approvalHashDigest,
        approvalSourceBlock,
        approvalSourceHost;

/// drpy JS rule execution (v0.15).
///
/// A drpy site's rule script comes from the user's own subscription
/// config (`ext` rule URL / inline rule). It is only executed after
/// the user enabled Spider JS support in settings AND approved that
/// exact rule source — the same risk confirmation as spider jars
/// (see [drpyGateState] and `SiteEngine.drpyJsEnabled`). Nothing is
/// bundled; no rule ships with the app.
///
/// Execution runs in a hidden Android WebView (no new dependency):
/// the injected runtime ([drpyPreludeJs]) provides the drpy surface
/// (rule object, moban templates, pdfh/pdfa/pd over a lightweight
/// DOM, setResult, urljoin, localStorage shim) and a synchronous
/// `req`/`request` bridge backed by OkHttp on the native side
/// (DrpyJsEngine.kt, channel `mochiplay/drpy_js`). Each site gets an
/// isolated WebView session; a call times out after 20s and the
/// session is destroyed.
///
/// Channel protocol:
/// - `evaluate {session, script, resultId, timeoutMs}` -> `{result}`
///   where result is the JSON envelope the script reported through
///   `MochiBridge.__result(resultId, json)`:
///   `{ok:true, result:"<json string>"}` or `{ok:false, error:"…"}`.
///   The script must contain the placeholder `__MOCHI_ID__`, which
///   the executor replaces with [resultId] before sending.
/// - `dispose {session}` -> `{ok}` destroys that session's WebView.
/// - `clearAll {}` -> `{ok}` destroys every session.
abstract class DrpyJsExecutor {
  /// Run [script] in the named session; returns the raw envelope
  /// JSON string reported by the script.
  Future<String> evaluate({
    required String session,
    required String script,
    Duration timeout = const Duration(seconds: 20),
  });

  Future<void> dispose(String session) async {}

  /// Destroy every native session (v0.24 memory release before
  /// sustained playback; next use re-initialises rules).
  Future<void> clearAll() async {}
}

class MethodChannelDrpyJsExecutor extends DrpyJsExecutor {
  MethodChannelDrpyJsExecutor([MethodChannel? channel])
    : _channel = channel ?? const MethodChannel('mochiplay/drpy_js');

  static final MethodChannelDrpyJsExecutor instance =
      MethodChannelDrpyJsExecutor();

  final MethodChannel _channel;
  int _seq = 0;

  /// Max rule script / result accepted (v0.22 crash guard): a
  /// rule or reply of tens of MB would OOM across the channel.
  static const maxScriptChars = 4 * 1024 * 1024;
  static const maxResultChars = 8 * 1024 * 1024;

  @override
  Future<String> evaluate({
    required String session,
    required String script,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (script.length > maxScriptChars) {
      throw Exception('drpy JS 规则过大，已拒绝执行（站点异常）');
    }
    final resultId = 'drpy-${++_seq}';
    // v0.22: shared concurrency guard (batch screening/测速 must
    // not spin up unbounded WebView sessions now that JS support
    // defaults on) + Dart-side timeout above the native one so a
    // lost reply (e.g. renderer death) cannot hang forever.
    return CodeExecGuards.drpy.run(() async {
      try {
        final reply = await _channel
            .invokeMethod<Object?>('evaluate', {
              'session': session,
              'script': script.replaceAll('__MOCHI_ID__', resultId),
              'resultId': resultId,
              'timeoutMs': timeout.inMilliseconds,
            })
            .timeout(timeout + const Duration(seconds: 10));
        if (reply is Map) {
          final result = reply['result']?.toString() ?? '';
          if (result.length > maxResultChars) {
            throw Exception('drpy JS 返回数据过大，已拒绝（站点异常）');
          }
          return result;
        }
        return '';
      } on TimeoutException {
        throw Exception('drpy JS 执行超时，站点可能无响应');
      } on PlatformException catch (e) {
        throw Exception(e.message ?? 'drpy JS 执行失败（${e.code}）');
      } on MissingPluginException {
        throw Exception('当前平台不支持 drpy JS 执行（仅 Android 可用）');
      }
    });
  }

  @override
  Future<void> dispose(String session) async {
    try {
      await _channel.invokeMethod<Object?>('dispose', {'session': session});
    } catch (_) {
      // Session teardown is best-effort.
    }
  }

  @override
  Future<void> clearAll() async {
    try {
      await _channel.invokeMethod<Object?>('clearAll');
    } catch (_) {
      // Best-effort memory release.
    }
  }
}

/// Whether a drpy site may execute its rule right now.
enum DrpyGateState {
  /// Not a drpy site; the gate does not apply.
  notDrpy,

  /// Spider JS support is off in settings: the site stays on the
  /// static-field fallback (and the picker hides it by default).
  disabled,

  /// Support is on but this rule source was not approved yet: the
  /// picker should ask once (same confirmation as spider jars);
  /// confirming turns the switch on AND approves this rule.
  needsApproval,

  /// Enabled and approved: the rule may execute.
  approved,
}

/// Picker confirmation callback the UI layer supplies for a drpy
/// site that is not [DrpyGateState.approved] yet. Implementations
/// show the risk dialog; on confirm they persist
/// `spiderJsEnabled: true` plus [approvalKey] appended to
/// `spiderJsApproved` (one tap both enables and approves, exactly
/// like the jar flow), sync `SiteEngine.drpyJsEnabled` /
/// `SiteEngine.drpyJsApproved`, and return true. Returning false
/// leaves the site on the static fallback.
typedef DrpyApprovalConfirm = Future<bool> Function(
  VodSite site,
  String approvalKey,
);

/// Three-way variant of [DrpyApprovalConfirm] (v0.18): 仅本次允许
/// grants via [SessionCodeApprovals.grantDrpyOnce] without
/// persisting; 始终允许 persists like the jar flow. The picker
/// should migrate to this + [showDrpyApprovalDialog] (see the
/// unwired-call-site list in spider_jar.dart).
typedef DrpyApprovalDecisionConfirm = Future<CodeApprovalDecision> Function(
  VodSite site,
  String approvalKey,
);

/// The rule script URL a drpy site declares, or null when the rule
/// is inline / missing. `ext` may be `ruleUrl$$$params`.
String? drpyRuleUrlOf(VodSite site) {
  final extJson = site.extJson;
  if (extJson != null) {
    for (final key in ['js', 'url', 'rule']) {
      final value = extJson[key]?.toString().trim() ?? '';
      if (value.startsWith('http')) return value.split(r'$$$').first;
    }
    return null;
  }
  final ext = site.ext.trim();
  if (ext.startsWith('http')) return ext.split(r'$$$').first;
  final api = site.api.trim();
  if (api.startsWith('http') && api.toLowerCase().endsWith('.js')) {
    return api;
  }
  return null;
}

/// Approval identity for a drpy rule source: its URL when declared,
/// else the site key (inline rules). A changed rule URL therefore
/// needs fresh approval, mirroring the jar md5 rule.
String drpyApprovalKeyOf(VodSite site) =>
    drpyRuleUrlOf(site) ?? 'site:${site.key}';

DrpyGateState drpyGateState(
  VodSite site, {
  required bool enabled,
  required List<String> approved,
  Set<String> sessionApproved = const {},
}) {
  if (site.kind != SiteKind.drpy) return DrpyGateState.notDrpy;
  if (!enabled) return DrpyGateState.disabled;
  final key = drpyApprovalKeyOf(site);
  return approved.contains(key) || sessionApproved.contains(key)
      ? DrpyGateState.approved
      : DrpyGateState.needsApproval;
}

/// Stable 16-hex fingerprint of a rule URL (two FNV-1a 32-bit
/// lanes, same scheme as VodSite.fingerprint). Display-only: it
/// lets the user recognise "same rule source as last time" in the
/// approval dialog; the approval identity itself stays the URL.
String drpyRuleUrlHash(String ruleUrl) {
  var h1 = 0x811c9dc5;
  var h2 = 0x01000193;
  for (final unit in ruleUrl.trim().codeUnits) {
    h1 = ((h1 ^ (unit & 0xff)) * 0x01000193) & 0xffffffff;
    h2 = ((h2 ^ ((unit >> 8) & 0xff)) * 0x85ebca6b) & 0xffffffff;
    h2 = ((h2 ^ (unit & 0xff)) * 0xc2b2ae35) & 0xffffffff;
  }
  return '${h1.toRadixString(16).padLeft(8, '0')}'
      '${h2.toRadixString(16).padLeft(8, '0')}';
}

/// First-approval / changed-rule confirmation, mirroring
/// `showJarApprovalDialog`: 来源域名 + 规则 URL 哈希摘要 prominent,
/// 取消 / 仅本次允许 / 始终允许. Inline rules (no URL) show
/// 内嵌规则 and hash the site key instead. [changed] is for when
/// the caller knows the rule URL moved since last approval.
Future<CodeApprovalDecision> showDrpyApprovalDialog(
  BuildContext context, {
  required VodSite site,
  bool alreadyEnabled = false,
  bool changed = false,
}) async {
  final ruleUrl = drpyRuleUrlOf(site);
  final hash = drpyRuleUrlHash(ruleUrl ?? 'site:${site.key}');
  final decision = await showDialog<CodeApprovalDecision>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(changed ? 'JS 规则已变更，需重新授权' : '授权这个 JS 规则？'),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              changed
                  ? '站点「${site.name}」的 drpy 规则地址与上次授权时不一致，'
                        '旧授权已失效。请核对下面的来源域名与规则哈希后再决定：'
                  : '站点「${site.name}」需要运行订阅配置声明的 drpy JS '
                        '规则代码。请先核对来源域名与规则哈希：',
            ),
            const SizedBox(height: 12),
            approvalSourceBlock(
              context: ctx,
              hostLabel: '来源域名',
              host: ruleUrl == null ? '内嵌规则（无域名）' : approvalSourceHost(ruleUrl),
              digestLabel: '规则 URL 哈希摘要',
              digest: approvalHashDigest(hash),
              fullText:
                  '规则地址：${ruleUrl ?? '内嵌在订阅配置中（站点 ${site.key}）'}\n'
                  '完整哈希：$hash',
            ),
            const SizedBox(height: 12),
            Text(
              '风险：JS 规则代码可以联网抓取数据，只应授权你信任的源；'
              '规则内容可被源作者远程更新，地址变化后会重新询问。\n\n'
              '「仅本次允许」只在本次打开 App 期间有效，不保存授权，'
              '下次启动会重新询问；「始终允许」会记住这个规则地址。'
              '${alreadyEnabled ? '' : '\n\n任一允许都会同时开启「JS 规则支持」。'}',
            ),
          ],
        ),
      ),
      actions: approvalDialogActions(ctx),
    ),
  );
  return decision ?? CodeApprovalDecision.denied;
}

/// [SiteClient] that truly executes a drpy rule in the JS engine.
///
/// The rule text is fetched once (through the app's [SiteFetch], so
/// site headers apply), the session is initialised once (prelude +
/// rule + 预处理), and each browsing operation is one JS action
/// returning spider-shaped JSON (`class`/`list`/`vod_play_url`/…),
/// mapped onto the existing models here.
class DrpyRuleClient extends SiteClient {
  DrpyRuleClient(
    this.site, {
    required this.fetch,
    this.strictFetch,
    DrpyJsExecutor? executor,
    String? sessionId,
  }) : _executor = executor ?? MethodChannelDrpyJsExecutor.instance,
       _session = sessionId ?? 'drpy|${site.key}|${++_seq}';

  static int _seq = 0;

  final VodSite site;
  final SiteFetch fetch;

  /// Strict-TLS fetch for the JS rule source (v0.28.36): the
  /// rule executes, so its download never rides trust-all.
  final SiteFetch? strictFetch;
  final DrpyJsExecutor _executor;
  final String _session;

  Future<void>? _initFuture;
  bool _initialized = false;
  Map<String, dynamic> _meta = const {};
  List<MacCmsCategory>? _categories;
  MacCmsPage? _homePage;

  String get _baseUrl {
    final host = _meta['host']?.toString().trim() ?? '';
    return host.startsWith('http') ? host : JsonCatalogParser.siteBaseUrl(site);
  }

  /// Rule metadata from init (title/host/searchable/playParse/…).
  Map<String, dynamic> get meta => _meta;

  Future<void> dispose() async {
    _initialized = false;
    _initFuture = null;
    await _executor.dispose(_session);
  }

  String get _extParam {
    final extJson = site.extJson;
    if (extJson != null) {
      final inner = extJson['ext']?.toString() ?? '';
      if (inner.isNotEmpty) return inner;
      // No nested ext field: other players hand the rule the whole
      // ext object (token/host/params live there); dropping it left
      // detail requests unauthenticated and play fields empty.
      return site.ext.trim();
    }
    final ext = site.ext.trim();
    final sep = ext.indexOf(r'$$$');
    return sep >= 0 ? ext.substring(sep + 3) : '';
  }

  Future<String> _loadRuleSource() async {
    final ruleUrl = drpyRuleUrlOf(site);
    if (ruleUrl == null) {
      final ext = site.ext.trim();
      if (ext.contains('rule') && ext.contains('{')) {
        return sanitizeDrpyRuleSource(ext);
      }
      throw Exception('该 JS 规则没有可下载的规则地址');
    }
    final String js;
    try {
      js = await (strictFetch ?? fetch)(
        Uri.parse(ruleUrl),
        headers: JsonCatalogParser.siteRequestHeaders(site),
      );
    } catch (e) {
      throw Exception('下载 JS 规则失败：${_readable(e)}');
    }
    if (js.trim().isEmpty) throw Exception('JS 规则内容为空');
    return sanitizeDrpyRuleSource(js);
  }

  /// Minimal source fix-ups so module-style rules run as a classic
  /// script: drop `import …` lines, turn `export default {…}` into
  /// the `rule` global, drop bare `export {…}` lists.
  static String sanitizeDrpyRuleSource(String js) {
    var out = js.replaceAll(
      RegExp(r'^\s*import\s+[^;\n]*(?:from\s+[^;\n]*)?;?\s*$', multiLine: true),
      '',
    );
    out = out.replaceAll(RegExp(r'export\s+default\s+'), 'var rule = ');
    out = out.replaceAll(
      RegExp(r'^\s*export\s*\{[^}]*\};?\s*$', multiLine: true),
      '',
    );
    return out;
  }

  Future<void> _ensureInit() {
    if (_initialized) return Future.value();
    return _initFuture ??= () async {
      try {
        final source = await _loadRuleSource();
        final params = jsonEncode({
          'ext': _extParam,
          'siteHeaders': JsonCatalogParser.siteRequestHeaders(site),
          'storeNs': site.key,
        });
        final script =
            '$drpyPreludeJs\n$source\n'
            ';__mochiFinish("__MOCHI_ID__", function(){ '
            'return __mochiDrpy.init($params); });';
        final meta = await _evaluate(script, '初始化(init)');
        _meta = meta;
        _initialized = true;
      } catch (_) {
        _initFuture = null;
        rethrow;
      }
    }();
  }

  Future<Map<String, dynamic>> _evaluate(String script, String stage) async {
    final envelopeText = await _executor.evaluate(
      session: _session,
      script: script,
    );
    dynamic envelope;
    try {
      envelope = jsonDecode(envelopeText);
    } catch (_) {
      throw Exception('drpy 执行失败（$stage 阶段）：引擎返回了无法解析的结果');
    }
    if (envelope is! Map) {
      throw Exception('drpy 执行失败（$stage 阶段）：引擎返回了无法解析的结果');
    }
    if (envelope['ok'] != true) {
      final error = envelope['error']?.toString() ?? '未知 JS 错误';
      // First line only: JS stack traces are noise for the user.
      throw Exception('drpy 执行失败（$stage 阶段）：${error.split('\n').first}');
    }
    final result = envelope['result']?.toString() ?? '';
    if (result.isEmpty) return const {};
    final decoded = jsonDecode(result);
    if (decoded is Map) {
      return decoded.map((k, v) => MapEntry(k.toString(), v));
    }
    return {'list': decoded};
  }

  Future<Map<String, dynamic>> _action(
    String name,
    Map<String, Object?> params,
    String stage,
  ) async {
    await _ensureInit();
    final script =
        ';__mochiFinish("__MOCHI_ID__", function(){ '
        'return __mochiDrpy.action(${jsonEncode(name)}, '
        '${jsonEncode(params)}); });';
    try {
      return await _evaluate(script, stage);
    } catch (e) {
      // The native session may have been evicted/timed out and
      // recreated blank: re-initialise once and retry the action.
      final msg = e.toString();
      if (msg.contains('__mochiDrpy') || msg.contains('规则未初始化')) {
        _initialized = false;
        _initFuture = null;
        await _executor.dispose(_session);
        await _ensureInit();
        return _evaluate(script, stage);
      }
      rethrow;
    }
  }

  Future<MacCmsPage> _home() async {
    if (_homePage != null) return _homePage!;
    final map = await _action('home', const {}, '分类(home)');
    final cats = _categoriesFrom(map);
    _categories = cats;
    return _homePage = MacCmsPage(
      items: _itemsFrom(map),
      page: 1,
      pageCount: 1,
      categories: cats,
    );
  }

  @override
  Future<List<MacCmsCategory>> categories() async {
    final home = await _home();
    if (home.categories.isEmpty) {
      throw Exception('drpy 执行失败（分类(home) 阶段）：规则没有返回分类');
    }
    return home.categories;
  }

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) =>
      listFiltered(typeId: typeId, page: page);

  /// Filter hints reach the rule (v0.28.36): previously the
  /// inherited default dropped [filter] entirely, so drpy
  /// sites always listed unfiltered and only the local
  /// re-filter applied. The extend map rides into the JS
  /// category action, where it overrides filter_def defaults
  /// in __mochiFilterString (fyfilter / {{fl.*}} templates).
  @override
  Future<MacCmsPage> listFiltered({
    String? typeId,
    int page = 1,
    Map<String, String>? filter,
  }) async {
    final tid = typeId ?? '';
    if (tid.isEmpty && page <= 1 && (filter == null || filter.isEmpty)) {
      final home = await _home();
      if (home.items.isNotEmpty || home.categories.isEmpty) return home;
      // No 推荐 content: show the first category instead of a
      // blank home page.
      return list(typeId: home.categories.first.id, page: 1);
    }
    final map = await _action('category', {
      'tid': tid,
      'pg': page,
      if (filter != null && filter.isNotEmpty) 'extend': filter,
    }, '列表(category)');
    return _pageFrom(map, page);
  }

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) async {
    final map = await _action('search', {
      'wd': keyword,
      'pg': page,
    }, '搜索(search)');
    return _pageFrom(map, page);
  }

  @override
  Future<MediaEntry> detail(MediaEntry entry) async {
    if (entry.remoteId.isEmpty && entry.episodes.isNotEmpty) return entry;
    final id = entry.remoteId.isNotEmpty ? entry.remoteId : entry.url;
    if (id.isEmpty) throw Exception('该条目没有站点 id，无法加载详情');
    final map = await _action('detail', {'id': id}, '详情(detail)');
    final items = _itemsFrom(map);
    if (items.isEmpty) {
      // Parse/jx-type reply (v0.23): rule detail answered
      // playerContent-shaped — synthesise lines for the
      // parse/scrape chain instead of reporting 没有详情.
      final parseEpisodes = JsonCatalogParser.parseTypeDetailEpisodes(
        map,
        baseUrl: _baseUrl,
        fallbackPageUrl: entry.url.startsWith('http')
            ? entry.url
            : (entry.remoteId.startsWith('http') ? entry.remoteId : ''),
      );
      if (parseEpisodes.isNotEmpty) {
        return entry.copyWith(
          url: parseEpisodes.first.url,
          episodes: parseEpisodes,
        );
      }
      if (entry.episodes.isNotEmpty) return entry;
      throw Exception(
        JsonCatalogParser.detailEmptyMessage(
          map,
          head: JsonCatalogParser.isParseTypeDetail(map)
              ? 'drpy 规则返回的是解析型响应（parse/jx），但没有给出可播放的页面地址'
              : 'drpy 执行失败（详情(detail) 阶段）：规则没有返回详情',
        ),
      );
    }
    final full = items.first;
    if (full.episodes.isEmpty) {
      final parseEpisodes = JsonCatalogParser.parseTypeDetailEpisodes(
        map,
        baseUrl: _baseUrl,
        fallbackPageUrl: entry.url.startsWith('http')
            ? entry.url
            : (entry.remoteId.startsWith('http') ? entry.remoteId : ''),
      );
      if (parseEpisodes.isEmpty) {
        throw Exception(
          JsonCatalogParser.noLineMessage(
            map,
            prefix: '该影片在站点上没有可播放线路（drpy 规则详情已全字段扫描，未找到播放或网盘链接）',
          ),
        );
      }
      return full.copyWith(
        url: parseEpisodes.first.url,
        episodes: parseEpisodes,
        poster: full.poster ?? entry.poster,
        description: full.description.isNotEmpty
            ? full.description
            : entry.description,
      );
    }
    return full.copyWith(
      poster: full.poster ?? entry.poster,
      description: full.description.isNotEmpty
          ? full.description
          : entry.description,
    );
  }

  @override
  Future<Episode> play(MediaEntry entry, Episode episode) async {
    if (!episode.needsResolve || _isDirectMedia(episode.url)) {
      return _resolved(episode, episode.url, episode.headers);
    }
    // Site parse-interface line (v0.23): already a resolver
    // address; the caller's scrape/parse chain takes it directly
    // instead of nesting it in lazy play.
    if (episode.flag == JsonCatalogParser.siteParseLineFlag) {
      return episode;
    }
    final map = await _action('play', {
      'flag': episode.flag,
      'id': episode.url,
    }, '播放(lazy)');
    final url = _s(map, ['url', 'playUrl', 'link']);
    if (url.isEmpty) {
      throw Exception('drpy 执行失败（播放(lazy) 阶段）：规则没有返回播放地址');
    }
    final headers = {
      ...episode.headers,
      ...HeaderUtils.parseBlob(map['header']),
      ...HeaderUtils.parseBlob(map['headers']),
    };
    final parse = map['parse'] is num
        ? (map['parse'] as num).toInt()
        : int.tryParse(map['parse']?.toString() ?? '') ?? 0;
    if (parse == 0 || _isDirectMedia(url)) {
      return _resolved(episode, url, headers);
    }
    // parse=1: url is still a play page. Hand it back marked
    // needsResolve so the caller's scrape/parse fallback takes over.
    return PanShare.markEpisode(
      Episode(
        name: episode.name,
        url: url,
        alternates: episode.alternates,
        headers: headers,
        flag: episode.flag,
        needsResolve: true,
        panDriveId: episode.panDriveId,
        panShareId: episode.panShareId,
        panCode: episode.panCode,
      ),
      flag: episode.flag,
    );
  }

  Episode _resolved(Episode episode, String url, Map<String, String> headers) {
    // Still a share link -> keep pan marking; direct stream -> clear.
    final pan = PanShare.detect(url, flag: episode.flag);
    return Episode(
      name: episode.name,
      url: url,
      alternates: episode.alternates,
      headers: headers,
      flag: episode.flag,
      needsResolve: pan != null,
      panDriveId: pan?.driveId ?? '',
      panShareId: pan?.shareId ?? '',
      panCode: pan?.code ?? '',
    );
  }

  // --------------------------------------------------------- parsing

  List<MacCmsCategory> _categoriesFrom(Map<String, dynamic> map) {
    final out = <MacCmsCategory>[];
    final raw = map['class'];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          final id = _s(item.cast<String, dynamic>(), ['type_id', 'id', 'tid']);
          final name = _s(item.cast<String, dynamic>(), [
            'type_name',
            'name',
            'title',
          ]);
          if (id.isNotEmpty && name.isNotEmpty) {
            out.add(MacCmsCategory(id, name));
          }
        }
      }
    }
    return out;
  }

  MacCmsPage _pageFrom(Map<String, dynamic> map, int requestedPage) {
    final items = _itemsFrom(map);
    var pageCount = _intOf(map['pagecount'] ?? map['pageCount'], -1);
    if (pageCount < 0) {
      pageCount = items.isEmpty ? requestedPage : requestedPage + 1;
    }
    return MacCmsPage(
      items: items,
      page: _intOf(map['page'], requestedPage),
      pageCount: pageCount,
      categories: _categories ?? const [],
    );
  }

  List<MediaEntry> _itemsFrom(Map<String, dynamic> map) {
    final raw = map['list'];
    final items = <MediaEntry>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is! Map) continue;
        try {
          final entry = _entryFrom(item.cast<String, dynamic>());
          if (entry != null) items.add(entry);
        } catch (_) {
          // One malformed item never kills the page.
        }
      }
    }
    return items;
  }

  MediaEntry? _entryFrom(Map<String, dynamic> item) {
    final title = _s(item, ['vod_name', 'name', 'title']);
    if (title.isEmpty) return null;
    final vodId = _s(item, ['vod_id', 'id']);
    final episodes = _episodesFrom(
      _s(item, ['vod_play_url', 'play_url']),
      _s(item, ['vod_play_from', 'play_from']),
    );
    // Pan/download lines may live in down fields instead.
    final downUrl = _s(item, [
      'vod_down_url',
      'down_url',
      'vod_download_url',
      'download_url',
    ]);
    if (downUrl.isNotEmpty) {
      final seen = {for (final e in episodes) e.url};
      for (final ep in _episodesFrom(
        downUrl,
        _s(item, ['vod_down_from', 'down_from']),
      )) {
        if (seen.add(ep.url)) {
          episodes.add(ep.flag.isNotEmpty ? ep : ep.copyWith(flag: '下载线路'));
        }
      }
    }
    // v0.21: full-field scan + poster aliases/relative repair
    // (relative posters used to stay relative and render as
    // placeholders).
    final scanned = JsonCatalogParser.scanDetailEpisodes(
      item,
      existing: episodes,
      baseUrl: _baseUrl,
    );
    episodes
      ..clear()
      ..addAll(scanned);
    final poster = JsonCatalogParser.posterFromItem(item, baseUrl: _baseUrl);
    var group = _s(item, ['type_name', 'vod_class', 'class']);
    if (group.isEmpty) group = site.name;
    final remarks = _s(item, ['vod_remarks', 'remarks']);
    var description = _s(item, [
      'vod_content',
      'content',
    ]).replaceAll(RegExp(r'<[^>]+>'), '').trim();
    if (description.isEmpty) description = remarks;
    return MediaEntry(
      id: 'site|${site.key}|$vodId|$title',
      title: title,
      url: episodes.isEmpty ? '' : episodes.first.url,
      kind: MediaKind.vod,
      poster: poster.isEmpty ? null : poster,
      group: group,
      sourceId: site.sourceId,
      description: description,
      year: _s(item, ['vod_year', 'year']),
      rating: _s(item, ['vod_score', 'score']),
      remarks: _s(item, ['vod_remarks', 'remarks', 'note']),
      area: _s(item, ['vod_area', 'area']),
      language: _s(item, ['vod_lang', 'lang', 'language']),
      director: _s(item, ['vod_director', 'director']),
      actors: _s(item, ['vod_actor', 'actor', 'actors']),
      doubanRating: _s(item, ['vod_douban_score', 'douban_score']),
      updatedAt: _s(item, ['vod_time', 'time']),
      totalEpisodes: _s(item, ['vod_total', 'total']),
      headers: JsonCatalogParser.siteRequestHeaders(site),
      episodes: episodes,
      remoteId: vodId,
      siteKey: site.key,
      siteName: site.name,
    );
  }

  List<Episode> _episodesFrom(String playUrl, String playFrom) {
    if (playUrl.trim().isEmpty) return <Episode>[];
    final flags = playFrom.split(r'$$$');
    final episodes = <Episode>[];
    final sources = playUrl.split(r'$$$');
    for (var i = 0; i < sources.length; i++) {
      final flag = i < flags.length ? flags[i].trim() : '';
      for (final part in sources[i].split('#')) {
        final seg = part.trim();
        if (seg.isEmpty) continue;
        // Fragment tail of the previous line (pan share links),
        // not a new episode.
        if (episodes.isNotEmpty &&
            !seg.contains(r'$') &&
            !seg.contains('://') &&
            (seg.startsWith('/') || seg.contains('='))) {
          final last = episodes.last;
          episodes[episodes.length - 1] = PanShare.markEpisode(
            last.copyWith(url: '${last.url}#$seg'),
            flag: flag,
          );
          continue;
        }
        final dollar = seg.indexOf(r'$');
        final name = dollar > 0 ? seg.substring(0, dollar).trim() : '播放';
        final rawUrl = dollar > 0 ? seg.substring(dollar + 1).trim() : seg;
        if (rawUrl.isEmpty) continue;
        final (url, headers) = HeaderUtils.splitUrlSuffix(rawUrl);
        // Mark pan share lines; raw id/url kept for lazy play.
        episodes.add(
          PanShare.markEpisode(
            Episode(
              name: name.isEmpty ? '播放' : name,
              url: url,
              headers: headers,
              flag: flag,
              needsResolve: !_isDirectMedia(url),
            ),
            flag: flag,
            contextText: rawUrl,
          ),
        );
      }
    }
    return episodes;
  }
}

bool _isDirectMedia(String url) => RegExp(
  r'\.(?:m3u8|mp4|flv|mkv|mpd|mov|webm)(?:\?|#|$)',
  caseSensitive: false,
).hasMatch(url.trim());

String _s(Map<String, dynamic> map, List<String> keys) {
  for (final key in keys) {
    final value = map[key];
    if (value != null && value.toString().trim().isNotEmpty) {
      return value.toString().trim();
    }
  }
  return '';
}

int _intOf(dynamic value, int fallback) => value is num
    ? value.toInt()
    : int.tryParse(value?.toString() ?? '') ?? fallback;

String _readable(Object error) {
  var msg = error.toString();
  if (msg.startsWith('Exception: ')) msg = msg.substring(11);
  return msg;
}

/// The drpy runtime injected before the user's rule script. See
/// DrpyJsEngine.kt for the native bridge (`MochiBridge`) it calls.
const drpyPreludeJs = r'''
// MochiPlay drpy runtime prelude (injected before the user's rule).
// Implements the drpy rule surface used by mainstream rules on top of
// a synchronous native bridge (MochiBridge): req/request, pdfh/pdfa/pd
// over a lightweight DOM, moban templates, js: segments, lazy, etc.
// Top level uses var/function only so declarations persist as globals
// across evaluateJavascript calls in the same WebView session.
var MOBILE_UA = 'Mozilla/5.0 (Linux; Android 11; M2007J3SC Build/RKQ1.200826.002; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/77.0.3865.120 MQQBrowser/6.2 TBS/045714 Mobile Safari/537.36';
var PC_UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/95.0.4638.54 Safari/537.36';
var UC_UA = 'Mozilla/5.0 (Linux; U; Android 9; zh-CN; MI 9 Build/PKQ1.181121.001) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/57.0.2987.108 UCBrowser/12.5.5.1035 Mobile Safari/537.36';
var IOS_UA = 'Mozilla/5.0 (iPhone; CPU iPhone OS 13_2_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/13.0.3 Mobile/15E148 Safari/604.1';
var UA = MOBILE_UA;
var HOST = '';
var VODS = [];
var VOD = {};
var input = '';
var html = '';
var MY_URL = '';
var MY_CATE = '';
var MY_PAGE = 1;
var MY_FL = {};
var TYPE = '';
var flag = '';
var ext = '';
var module = { exports: {} };
var exports = module.exports;
var __mochiSiteHeaders = {};
var __mochiStoreNs = 'default';

function log() {
  var parts = [];
  for (var i = 0; i < arguments.length; i++) {
    var a = arguments[i];
    parts.push(typeof a === 'string' ? a : JSON.stringify(a));
  }
  try { MochiBridge.log(parts.join(' ')); } catch (e) {}
}
var print = log;
// console.* stays the WebView's own (forwarded to logcat natively);
// rules that want bridge logging use log()/print().

function sleep(ms) {
  ms = Math.min(Math.max(parseInt(ms) || 0, 0), 10000);
  if (ms > 0) { try { MochiBridge.sleep(ms); } catch (e) {} }
}

// ---------------------------------------------------------- storage
var localStorage = {
  getItem: function (k) {
    try { var v = MochiBridge.storeGet(__mochiStoreNs + '|' + k); return v == null ? null : v; }
    catch (e) { return null; }
  },
  setItem: function (k, v) {
    try { MochiBridge.storeSet(__mochiStoreNs + '|' + k, String(v)); } catch (e) {}
  },
  removeItem: function (k) {
    try { MochiBridge.storeRemove(__mochiStoreNs + '|' + k); } catch (e) {}
  },
  clear: function () {}
};
var sessionStorage = localStorage;
function setItem(k, v) { localStorage.setItem(k, v); }
function getItem(k, d) { var v = localStorage.getItem(k); return v == null ? (d === undefined ? '' : d) : v; }
var local = {
  get: function (k, d) { return getItem(k, d); },
  set: function (k, v) { setItem(k, v); },
  delete: function (k) { localStorage.removeItem(k); }
};

// ------------------------------------------------------------- crypto
function md5(s) { return MochiBridge.digest('MD5', String(s)); }
function sha1(s) { return MochiBridge.digest('SHA-1', String(s)); }
function sha256(s) { return MochiBridge.digest('SHA-256', String(s)); }
function base64Encode(s) {
  return btoa(unescape(encodeURIComponent(String(s))));
}
function base64Decode(s) {
  try { return decodeURIComponent(escape(atob(String(s).replace(/-/g, '+').replace(/_/g, '/')))); }
  catch (e) { return atob(String(s)); }
}
var CryptoJS = {
  MD5: function (s) { var h = md5(s); return { toString: function () { return h; } }; },
  SHA1: function (s) { var h = sha1(s); return { toString: function () { return h; } }; },
  SHA256: function (s) { var h = sha256(s); return { toString: function () { return h; } }; },
  HmacSHA256: function (msg, key) {
    var h = MochiBridge.hmac('HmacSHA256', String(key), String(msg));
    return { toString: function () { return h; } };
  },
  HmacSHA1: function (msg, key) {
    var h = MochiBridge.hmac('HmacSHA1', String(key), String(msg));
    return { toString: function () { return h; } };
  },
  enc: {
    Utf8: {
      parse: function (s) { return String(s); },
      stringify: function (s) { return String(s); }
    },
    Hex: { parse: function (s) { return String(s); }, stringify: function (s) { return String(s); } },
    Base64: {
      parse: function (s) { return base64Decode(s); },
      stringify: function (s) { return base64Encode(s); }
    }
  }
};
function require(name) {
  if (name === 'crypto') {
    return {
      createHash: function (algo) {
        var buf = '';
        return {
          update: function (s) { buf += String(s); return this; },
          digest: function () {
            var a = String(algo).toLowerCase();
            if (a === 'md5') return md5(buf);
            if (a === 'sha1') return sha1(buf);
            if (a === 'sha256') return sha256(buf);
            throw new Error('crypto 不支持算法 ' + algo);
          }
        };
      }
    };
  }
  throw new Error('规则 require 了不支持的模块: ' + name);
}

// ---------------------------------------------------------------- url
function urljoin(base, url) {
  var u = String(url == null ? '' : url).trim();
  if (!u) return u;
  if (/^https?:\/\//i.test(u) || u.indexOf('data:') === 0) return u;
  var b = String(base || HOST || '').trim();
  if (!b) return u;
  if (u.indexOf('//') === 0) {
    var scheme = (b.match(/^([a-z]+):/i) || [null, 'https'])[1];
    return scheme + ':' + u;
  }
  try { return new URL(u, b).href; } catch (e) { return u; }
}
var joinUrl = urljoin;
function parseQuery(qs) {
  var out = {};
  String(qs || '').replace(/^\?/, '').split('&').forEach(function (pair) {
    if (!pair) return;
    var i = pair.indexOf('=');
    var k = i < 0 ? pair : pair.substring(0, i);
    var v = i < 0 ? '' : pair.substring(i + 1);
    try { out[decodeURIComponent(k)] = decodeURIComponent(v.replace(/\+/g, ' ')); }
    catch (e) { out[k] = v; }
  });
  return out;
}
function buildQuery(obj) {
  return Object.keys(obj || {}).map(function (k) {
    return encodeURIComponent(k) + '=' + encodeURIComponent(obj[k]);
  }).join('&');
}
function urlencode(s) { return encodeURIComponent(String(s)); }
function encodeUrl(s) { return encodeURIComponent(String(s)); }
function decodeUrl(s) { try { return decodeURIComponent(String(s)); } catch (e) { return String(s); } }

// --------------------------------------------------------------- http
function __mochiResolveUa(v) {
  if (v === 'MOBILE_UA') return MOBILE_UA;
  if (v === 'PC_UA') return PC_UA;
  if (v === 'UC_UA') return UC_UA;
  if (v === 'IOS_UA') return IOS_UA;
  if (v === 'UA') return UA;
  return v;
}
function __mochiHeaders(extra) {
  var out = {};
  function merge(src) {
    if (!src || typeof src !== 'object') return;
    Object.keys(src).forEach(function (k) {
      var v = src[k];
      if (v == null || v === '') return;
      out[k] = __mochiResolveUa(String(v));
    });
  }
  if (typeof rule !== 'undefined' && rule) merge(rule.headers);
  merge(__mochiSiteHeaders);
  merge(extra);
  var hasUa = Object.keys(out).some(function (k) { return k.toLowerCase() === 'user-agent'; });
  if (!hasUa) out['User-Agent'] = MOBILE_UA;
  return out;
}
function req(url, options) {
  options = options || {};
  var method = String(options.method || (options.data != null || options.body != null ? 'POST' : 'GET')).toUpperCase();
  var headers = __mochiHeaders(options.headers);
  var body = null;
  var data = options.data != null ? options.data : options.body;
  if (data != null) {
    if (typeof data === 'object') {
      var ct = '';
      Object.keys(headers).forEach(function (k) {
        if (k.toLowerCase() === 'content-type') ct = headers[k].toLowerCase();
      });
      if (ct.indexOf('json') >= 0) {
        body = JSON.stringify(data);
      } else {
        body = buildQuery(data);
        if (!ct) headers['Content-Type'] = 'application/x-www-form-urlencoded';
      }
    } else {
      body = String(data);
    }
  }
  var payload = {
    url: urljoin(HOST, String(url)),
    method: method,
    headers: headers,
    body: body,
    timeout: options.timeout || (typeof rule !== 'undefined' && rule && rule.timeout) || 15000,
    encoding: options.encoding || (typeof rule !== 'undefined' && rule && rule.encoding) || '',
    redirect: !(options.redirect === false || options.redirect === 'manual')
  };
  var raw = MochiBridge.req(JSON.stringify(payload));
  var resp = JSON.parse(raw);
  if (resp.error) throw new Error(resp.error);
  if (options.withHeaders || options.withHeader) {
    return {
      content: resp.content || '',
      body: resp.content || '',
      headers: resp.headers || {},
      statusCode: resp.status || 0,
      status: resp.status || 0
    };
  }
  return resp.content || '';
}
var request = req;
function post(url, data, options) {
  options = options || {};
  options.method = 'POST';
  if (data != null) options.data = data;
  return req(url, options);
}
function requestAsync(url, options) {
  return Promise.resolve().then(function () { return req(url, options); });
}
function fetch(url, options) {
  options = options || {};
  return Promise.resolve().then(function () {
    var r = req(url, {
      method: options.method || 'GET',
      headers: options.headers || {},
      data: options.body != null ? options.body : options.data,
      withHeaders: true
    });
    return {
      status: r.statusCode,
      ok: r.statusCode >= 200 && r.statusCode < 300,
      headers: {
        get: function (k) { return r.headers[String(k).toLowerCase()] || null; }
      },
      text: function () { return Promise.resolve(r.content); },
      json: function () { return Promise.resolve(JSON.parse(r.content)); }
    };
  });
}
function getCookie(url) {
  try { return MochiBridge.cookies(urljoin(HOST, String(url || HOST))); } catch (e) { return ''; }
}

// ------------------------------------------------------------ mini DOM
var __mochiVoid = { area: 1, base: 1, br: 1, col: 1, embed: 1, hr: 1, img: 1, input: 1, link: 1, meta: 1, param: 1, source: 1, track: 1, wbr: 1 };
var __mochiAutoClose = {
  li: ['li'], p: ['p'], tr: ['tr', 'td', 'th'], td: ['td', 'th'], th: ['td', 'th'],
  option: ['option'], dt: ['dt', 'dd'], dd: ['dt', 'dd']
};
function __mochiDecodeEntities(s) {
  return String(s)
    .replace(/&#x([0-9a-fA-F]+);/g, function (_, h) { return String.fromCodePoint(parseInt(h, 16)); })
    .replace(/&#(\d+);/g, function (_, d) { return String.fromCodePoint(parseInt(d, 10)); })
    .replace(/&nbsp;/g, ' ')
    .replace(/&quot;/g, '"')
    .replace(/&#39;|&apos;/g, "'")
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&amp;/g, '&');
}
function __mochiParseHtml(source) {
  var root = { tag: '#document', attrs: {}, children: [], parent: null };
  var stack = [root];
  var text = String(source == null ? '' : source);
  var i = 0;
  function top() { return stack[stack.length - 1]; }
  function addText(t) {
    if (t) top().children.push({ tag: '#text', text: __mochiDecodeEntities(t), attrs: {}, children: [], parent: top() });
  }
  while (i < text.length) {
    var lt = text.indexOf('<', i);
    if (lt < 0) { addText(text.substring(i)); break; }
    if (lt > i) addText(text.substring(i, lt));
    if (text.substr(lt, 4) === '<!--') {
      var endComment = text.indexOf('-->', lt + 4);
      i = endComment < 0 ? text.length : endComment + 3;
      continue;
    }
    var gt = text.indexOf('>', lt);
    if (gt < 0) { addText(text.substring(lt)); break; }
    var inside = text.substring(lt + 1, gt);
    i = gt + 1;
    if (!inside || inside.charAt(0) === '!' || inside.charAt(0) === '?') continue;
    if (inside.charAt(0) === '/') {
      var closeTag = inside.substring(1).trim().split(/\s/)[0].toLowerCase();
      for (var s = stack.length - 1; s > 0; s--) {
        if (stack[s].tag === closeTag) { stack.length = s; break; }
      }
      continue;
    }
    var selfClose = /\/\s*$/.test(inside);
    if (selfClose) inside = inside.replace(/\/\s*$/, '');
    var nameMatch = inside.match(/^([a-zA-Z][\w:-]*)/);
    if (!nameMatch) { addText('<' + inside + '>'); continue; }
    var tag = nameMatch[1].toLowerCase();
    var attrText = inside.substring(nameMatch[0].length);
    var attrs = {};
    var attrRe = /([^\s"'<>\/=]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'<>`]+)))?/g;
    var am;
    while ((am = attrRe.exec(attrText)) !== null) {
      var av = am[2] != null ? am[2] : (am[3] != null ? am[3] : (am[4] != null ? am[4] : ''));
      attrs[am[1].toLowerCase()] = __mochiDecodeEntities(av);
    }
    var closers = __mochiAutoClose[tag];
    if (closers) {
      while (stack.length > 1 && closers.indexOf(top().tag) >= 0) stack.pop();
    }
    var node = { tag: tag, attrs: attrs, children: [], parent: top() };
    top().children.push(node);
    if (tag === 'script' || tag === 'style' || tag === 'textarea' || tag === 'title') {
      var closeIdx = text.toLowerCase().indexOf('</' + tag, i);
      var rawText = closeIdx < 0 ? text.substring(i) : text.substring(i, closeIdx);
      if (rawText) {
        node.children.push({ tag: '#text', text: tag === 'title' || tag === 'textarea' ? __mochiDecodeEntities(rawText) : rawText, attrs: {}, children: [], parent: node });
      }
      if (closeIdx < 0) { i = text.length; }
      else {
        var closeGt = text.indexOf('>', closeIdx);
        i = closeGt < 0 ? text.length : closeGt + 1;
      }
      continue;
    }
    if (!selfClose && !__mochiVoid[tag]) stack.push(node);
  }
  return root;
}
function __mochiText(node) {
  if (!node) return '';
  if (node.tag === '#text') return node.text;
  if (node.tag === 'script' || node.tag === 'style') return '';
  var out = '';
  node.children.forEach(function (c) { out += __mochiText(c); });
  return out;
}
function __mochiEscapeAttr(s) {
  return String(s).replace(/&/g, '&amp;').replace(/"/g, '&quot;');
}
function __mochiOuter(node) {
  if (!node) return '';
  if (node.tag === '#text') return node.text;
  if (node.tag === '#document') return node.children.map(__mochiOuter).join('');
  var attrs = Object.keys(node.attrs).map(function (k) {
    return ' ' + k + '="' + __mochiEscapeAttr(node.attrs[k]) + '"';
  }).join('');
  if (__mochiVoid[node.tag]) return '<' + node.tag + attrs + '>';
  return '<' + node.tag + attrs + '>' + node.children.map(__mochiOuter).join('') + '</' + node.tag + '>';
}
function __mochiInner(node) {
  if (!node) return '';
  return node.children.map(__mochiOuter).join('');
}
function __mochiDescendants(node, includeSelf, out) {
  out = out || [];
  if (includeSelf && node.tag !== '#document' && node.tag !== '#text') out.push(node);
  node.children.forEach(function (c) {
    if (c.tag !== '#text') {
      out.push(c);
      __mochiDescendants(c, false, out);
    }
  });
  return out;
}

// ------------------------------------------------------------ selector
function __mochiSplitSelector(sel) {
  // Split into steps: [{combinator:' '|'>'|'+'|'~', compound:'...'}]
  var steps = [];
  var buf = '';
  var depth = 0;
  var quote = null;
  var combinator = ' ';
  function flush() {
    var c = buf.trim();
    if (c) steps.push({ combinator: combinator, compound: c });
    buf = '';
  }
  var s = String(sel).trim();
  for (var i = 0; i < s.length; i++) {
    var ch = s.charAt(i);
    if (quote) {
      buf += ch;
      if (ch === quote) quote = null;
      continue;
    }
    if (ch === '"' || ch === "'") { quote = ch; buf += ch; continue; }
    if (ch === '[' || ch === '(') depth++;
    if (ch === ']' || ch === ')') depth--;
    if (depth === 0 && (ch === '>' || ch === '+' || ch === '~')) {
      flush();
      combinator = ch;
      continue;
    }
    if (depth === 0 && /\s/.test(ch)) {
      var had = buf.trim().length > 0;
      flush();
      if (had) combinator = ' ';
      continue;
    }
    buf += ch;
  }
  flush();
  return steps;
}
function __mochiParseCompound(compound) {
  var parsed = { tag: null, id: null, classes: [], attrs: [], pseudos: [] };
  var rest = compound;
  var tagMatch = rest.match(/^(\*|[a-zA-Z][\w-]*)/);
  if (tagMatch) {
    parsed.tag = tagMatch[1].toLowerCase();
    rest = rest.substring(tagMatch[0].length);
  }
  while (rest.length > 0) {
    var m;
    if ((m = rest.match(/^#([\w-]+)/))) {
      parsed.id = m[1];
    } else if ((m = rest.match(/^\.([\w-]+)/))) {
      parsed.classes.push(m[1]);
    } else if ((m = rest.match(/^\[\s*([^\s\]~|^$*=\]]+)\s*(?:([~|^$*]?=)\s*(?:"([^"]*)"|'([^']*)'|([^\]]*)))?\]/))) {
      parsed.attrs.push({
        name: m[1].toLowerCase(),
        op: m[2] || null,
        value: (m[3] != null ? m[3] : (m[4] != null ? m[4] : (m[5] != null ? m[5].trim() : '')))
      });
    } else if ((m = rest.match(/^:([\w-]+)(?:\(([^)]*)\))?/))) {
      parsed.pseudos.push({ name: m[1].toLowerCase(), arg: m[2] != null ? m[2].trim() : null });
    } else {
      // Unknown fragment: skip one char to avoid an infinite loop.
      rest = rest.substring(1);
      continue;
    }
    rest = rest.substring(m[0].length);
  }
  return parsed;
}
function __mochiMatchCompound(node, parsed) {
  if (node.tag === '#text' || node.tag === '#document') return false;
  if (parsed.tag && parsed.tag !== '*' && node.tag !== parsed.tag) return false;
  if (parsed.id && node.attrs.id !== parsed.id) return false;
  if (parsed.classes.length) {
    var cls = ' ' + (node.attrs.class || '') + ' ';
    for (var i = 0; i < parsed.classes.length; i++) {
      if (cls.indexOf(' ' + parsed.classes[i] + ' ') < 0) return false;
    }
  }
  for (var a = 0; a < parsed.attrs.length; a++) {
    var at = parsed.attrs[a];
    var v = node.attrs[at.name];
    if (v == null) return false;
    if (!at.op) continue;
    if (at.op === '=' && v !== at.value) return false;
    if (at.op === '*=' && v.indexOf(at.value) < 0) return false;
    if (at.op === '^=' && v.indexOf(at.value) !== 0) return false;
    if (at.op === '$=' && v.substring(v.length - at.value.length) !== at.value) return false;
    if (at.op === '~=' && (' ' + v + ' ').indexOf(' ' + at.value + ' ') < 0) return false;
    if (at.op === '|=' && v !== at.value && v.indexOf(at.value + '-') !== 0) return false;
  }
  for (var p = 0; p < parsed.pseudos.length; p++) {
    var ps = parsed.pseudos[p];
    if (ps.name === 'eq' || ps.name === 'lt' || ps.name === 'gt' ||
        ps.name === 'first' || ps.name === 'last' ||
        ps.name === 'even' || ps.name === 'odd') continue; // set-level
    if (ps.name === 'contains' || ps.name === 'containsown') {
      var needle = String(ps.arg || '').replace(/^['"]|['"]$/g, '');
      if (__mochiText(node).indexOf(needle) < 0) return false;
    } else if (ps.name === 'has') {
      if (__mochiQuery(node, ps.arg || '', false).length === 0) return false;
    } else if (ps.name === 'not') {
      var inner = __mochiParseCompound(ps.arg || '');
      if (__mochiMatchCompound(node, inner)) return false;
    } else if (ps.name === 'first-child' || ps.name === 'last-child' ||
               ps.name === 'nth-child' || ps.name === 'nth-of-type') {
      var siblings = node.parent ? node.parent.children.filter(function (c) { return c.tag !== '#text'; }) : [node];
      if (ps.name === 'nth-of-type') siblings = siblings.filter(function (c) { return c.tag === node.tag; });
      var idx = siblings.indexOf(node) + 1;
      if (ps.name === 'first-child' && idx !== 1) return false;
      if (ps.name === 'last-child' && idx !== siblings.length) return false;
      if ((ps.name === 'nth-child' || ps.name === 'nth-of-type') &&
          !__mochiNth(idx, ps.arg)) return false;
    } else if (ps.name === 'empty') {
      if (__mochiText(node).trim() !== '' || node.children.some(function (c) { return c.tag !== '#text'; })) return false;
    } else if (ps.name === 'parent') {
      if (node.children.length === 0) return false;
    }
    // Unknown pseudos are ignored rather than failing the whole rule.
  }
  return true;
}
function __mochiNth(idx, arg) {
  var a = String(arg || '').toLowerCase().replace(/\s/g, '');
  if (a === 'odd') return idx % 2 === 1;
  if (a === 'even') return idx % 2 === 0;
  var m = a.match(/^([+-]?\d*)n([+-]\d+)?$/);
  if (m) {
    var coef = m[1] === '' || m[1] === '+' ? 1 : (m[1] === '-' ? -1 : parseInt(m[1], 10));
    var off = m[2] ? parseInt(m[2], 10) : 0;
    if (coef === 0) return idx === off;
    var diff = idx - off;
    return diff % coef === 0 && diff / coef >= 0;
  }
  return idx === parseInt(a, 10);
}
function __mochiApplySetPseudos(nodes, pseudos) {
  var out = nodes;
  pseudos.forEach(function (ps) {
    var n = parseInt(ps.arg, 10);
    if (ps.name === 'eq') out = out[n < 0 ? out.length + n : n] ? [out[n < 0 ? out.length + n : n]] : [];
    else if (ps.name === 'lt') out = out.slice(0, n);
    else if (ps.name === 'gt') out = out.slice(n + 1);
    else if (ps.name === 'first') out = out.slice(0, 1);
    else if (ps.name === 'last') out = out.slice(-1);
    else if (ps.name === 'even') out = out.filter(function (_, i) { return i % 2 === 0; });
    else if (ps.name === 'odd') out = out.filter(function (_, i) { return i % 2 === 1; });
  });
  return out;
}
function __mochiQuery(rootNode, selector, includeSelf) {
  var groups = [];
  var buf = '';
  var depth = 0;
  var quote = null;
  var s = String(selector || '');
  for (var i = 0; i < s.length; i++) {
    var ch = s.charAt(i);
    if (quote) { buf += ch; if (ch === quote) quote = null; continue; }
    if (ch === '"' || ch === "'") { quote = ch; buf += ch; continue; }
    if (ch === '[' || ch === '(') depth++;
    if (ch === ']' || ch === ')') depth--;
    if (ch === ',' && depth === 0) { groups.push(buf); buf = ''; continue; }
    buf += ch;
  }
  if (buf.trim()) groups.push(buf);
  var all = [];
  groups.forEach(function (group) {
    var steps = __mochiSplitSelector(group);
    if (!steps.length) return;
    var current = [rootNode];
    steps.forEach(function (step, stepIdx) {
      var parsed = __mochiParseCompound(step.compound);
      var candidates = [];
      current.forEach(function (base) {
        if (stepIdx === 0 && step.combinator === ' ') {
          __mochiDescendants(base, includeSelf, candidates);
        } else if (step.combinator === '>') {
          base.children.forEach(function (c) { if (c.tag !== '#text') candidates.push(c); });
        } else if (step.combinator === '+' || step.combinator === '~') {
          if (!base.parent) return;
          var sibs = base.parent.children.filter(function (c) { return c.tag !== '#text'; });
          var at = sibs.indexOf(base);
          if (step.combinator === '+') { if (sibs[at + 1]) candidates.push(sibs[at + 1]); }
          else candidates = candidates.concat(sibs.slice(at + 1));
        } else {
          __mochiDescendants(base, false, candidates);
        }
      });
      var seen = [];
      var matched = [];
      candidates.forEach(function (node) {
        if (seen.indexOf(node) >= 0) return;
        seen.push(node);
        if (__mochiMatchCompound(node, parsed)) matched.push(node);
      });
      current = __mochiApplySetPseudos(matched, parsed.pseudos);
    });
    current.forEach(function (node) { if (all.indexOf(node) < 0) all.push(node); });
  });
  return all;
}
function __mochiRootOf(htmlSource) {
  if (htmlSource && typeof htmlSource === 'object' && htmlSource.tag) return htmlSource;
  return __mochiParseHtml(htmlSource);
}
function __mochiFirstElement(rootNode) {
  var els = rootNode.children.filter(function (c) { return c.tag !== '#text'; });
  return els.length === 1 ? els[0] : rootNode;
}
function pdfa(htmlSource, ruleStr) {
  var rootNode = __mochiRootOf(htmlSource);
  var sel = String(ruleStr || '').trim();
  if (!sel) return [];
  return __mochiQuery(rootNode, sel, true).map(__mochiOuter);
}
function __mochiExtract(node, extraction) {
  if (!node) return '';
  var ex = String(extraction == null ? 'Text' : extraction).trim();
  if (ex === '' || /^text$/i.test(ex)) {
    return __mochiText(node).replace(/\s+/g, ' ').trim();
  }
  if (/^html$/i.test(ex)) return __mochiInner(node).trim();
  if (/^outerhtml$/i.test(ex)) return __mochiOuter(node);
  var v = node.attrs[ex.toLowerCase()];
  return v == null ? '' : String(v).trim();
}
function pdfh(htmlSource, ruleStr) {
  var rootNode = __mochiRootOf(htmlSource);
  var raw = String(ruleStr == null ? '' : ruleStr).trim();
  if (!raw) return '';
  // '||' alternatives: first non-empty wins.
  var alternatives = raw.split('||');
  for (var a = 0; a < alternatives.length; a++) {
    var part = alternatives[a].trim();
    var sep = part.indexOf('&&');
    var sel = sep < 0 ? part : part.substring(0, sep).trim();
    var extraction = sep < 0 ? 'Text' : part.substring(sep + 2).trim();
    var node;
    if (!sel) {
      node = __mochiFirstElement(rootNode);
    } else {
      node = __mochiQuery(rootNode, sel, true)[0];
    }
    var value = __mochiExtract(node, extraction);
    if (value) return value;
  }
  return '';
}
function pd(htmlSource, ruleStr, baseUrl) {
  var value = pdfh(htmlSource, ruleStr);
  if (!value) return value;
  return urljoin(baseUrl || MY_URL || HOST, value);
}
var jsp = { pdfh: pdfh, pdfa: pdfa, pd: pd };

// ------------------------------------------------------------- moban
var muban = {
  mxpro: {
    class_name: '电影&电视剧&综艺&动漫',
    class_url: '1&2&3&4',
    url: '/vodshow/fyclass--------fypage---.html',
    searchUrl: '/vodsearch/**----------fypage---.html',
    searchable: 2, quickSearch: 0, filterable: 0,
    headers: { 'User-Agent': 'MOBILE_UA' },
    timeout: 5000, class_parse: '', cate_exclude: '',
    play_parse: true, lazy: '', limit: 6, double: true,
    '推荐': '*',
    '一级': '.module-items .module-item;a&&title;img&&data-src;.module-item-text&&Text;a&&href',
    '二级': {
      title: 'h1&&Text;.module-info-tag&&Text',
      img: '.module-item-pic img&&data-src',
      desc: '.module-info-introduction-content&&Text',
      content: '.module-info-item:eq(2)&&Text;.module-info-item:eq(1)&&Text;.module-info-item:eq(0)&&Text;.module-info-item:eq(3)&&Text;.module-info-item:eq(4)&&Text',
      tabs: '.module-tab-item',
      lists: '.module-play-list:eq(#id) a'
    },
    '搜索': '.module-search-item;a&&title;img&&data-src;.module-item-text&&Text;a&&href'
  },
  mxone5: {
    class_name: '电影&电视剧&综艺&动漫',
    class_url: '1&2&3&4',
    url: '/vodshow/fyclass--------fypage---.html',
    searchUrl: '/vodsearch/**----------fypage---.html',
    searchable: 2, quickSearch: 0, filterable: 0,
    headers: { 'User-Agent': 'MOBILE_UA' },
    timeout: 5000, class_parse: '', cate_exclude: '',
    play_parse: true, lazy: '', limit: 6, double: true,
    '推荐': '*',
    '一级': '.hl-vod-list .hl-list-item;a&&title;img&&data-src;.hl-pic-text&&Text;a&&href',
    '二级': {
      title: '.hl-dc-title&&Text;.hl-dc-content&&Text',
      img: '.hl-lazy&&data-src',
      desc: '.hl-content-wrap&&Text',
      content: '.hl-dc-content li:eq(2)&&Text;.hl-dc-content li:eq(1)&&Text;.hl-dc-content li:eq(0)&&Text;.hl-dc-content li:eq(3)&&Text;.hl-dc-content li:eq(4)&&Text',
      tabs: '.hl-plays-from a',
      lists: '.hl-plays-list:eq(#id) a'
    },
    '搜索': '*'
  },
  '首图': {
    class_name: '电影&电视剧&综艺&动漫',
    class_url: '1&2&3&4',
    url: '/vodshow/fyclass--------fypage---.html',
    searchUrl: '/vodsearch/**----------fypage---.html',
    searchable: 2, quickSearch: 0, filterable: 0,
    headers: { 'User-Agent': 'MOBILE_UA' },
    timeout: 5000, class_parse: '', cate_exclude: '',
    play_parse: true, lazy: '', limit: 6, double: false,
    '推荐': '*',
    '一级': '.stui-vodlist li;a&&title;img&&data-original;.pic-text&&Text;a&&href',
    '二级': {
      title: '.stui-content__detail .title&&Text;.stui-content__detail p:eq(0)&&Text',
      img: '.stui-content__thumb img&&data-original',
      desc: '.detail-sketch&&Text',
      content: '.stui-content__detail p:eq(1)&&Text;.stui-content__detail p:eq(2)&&Text;.stui-content__detail p:eq(3)&&Text;.stui-content__detail p:eq(4)&&Text;.stui-content__detail p:eq(5)&&Text',
      tabs: '.stui-pannel__head h3',
      lists: '.stui-content__playlist:eq(#id) a'
    },
    '搜索': '.stui-vodlist__media li;a&&title;img&&data-original;.pic-text&&Text;a&&href'
  },
  '首图2': {
    class_name: '电影&电视剧&综艺&动漫',
    class_url: '1&2&3&4',
    url: '/vodshow/fyclass--------fypage---.html',
    searchUrl: '/vodsearch/**----------fypage---.html',
    searchable: 2, quickSearch: 0, filterable: 0,
    headers: { 'User-Agent': 'MOBILE_UA' },
    timeout: 5000, class_parse: '', cate_exclude: '',
    play_parse: true, lazy: '', limit: 6, double: false,
    '推荐': '*',
    '一级': '.myui-vodlist li;a&&title;img&&data-original;.pic-text&&Text;a&&href',
    '二级': {
      title: '.myui-content__detail .title&&Text;.myui-content__detail p:eq(0)&&Text',
      img: '.myui-content__thumb img&&data-original',
      desc: '.detail-sketch&&Text',
      content: '.myui-content__detail p:eq(1)&&Text;.myui-content__detail p:eq(2)&&Text;.myui-content__detail p:eq(3)&&Text;.myui-content__detail p:eq(4)&&Text;.myui-content__detail p:eq(5)&&Text',
      tabs: '.myui-panel__head h3',
      lists: '.myui-content__list:eq(#id) a'
    },
    '搜索': '.myui-vodlist__media li;a&&title;img&&data-original;.pic-text&&Text;a&&href'
  },
  '默认': {
    class_name: '电影&电视剧&综艺&动漫',
    class_url: '1&2&3&4',
    url: '/vodshow/fyclass--------fypage---.html',
    searchUrl: '/vodsearch/**----------fypage---.html',
    searchable: 2, quickSearch: 0, filterable: 0,
    headers: { 'User-Agent': 'MOBILE_UA' },
    timeout: 5000, class_parse: '', cate_exclude: '',
    play_parse: true, lazy: '', limit: 6, double: false,
    '推荐': '*',
    '一级': '.vodlist li;a&&title;img&&data-original;.pic-text&&Text;a&&href',
    '二级': {
      title: 'h1&&Text',
      img: '.vodlist_thumb img&&data-original',
      desc: '.vodlist_desc&&Text',
      content: '',
      tabs: '.playfrom li',
      lists: '.playlist:eq(#id) a'
    },
    '搜索': '*'
  },
  vfed: {
    class_name: '电影&电视剧&综艺&动漫',
    class_url: '1&2&3&4',
    url: '/vodshow/fyclass--------fypage---.html',
    searchUrl: '/vodsearch/**----------fypage---.html',
    searchable: 2, quickSearch: 0, filterable: 0,
    headers: { 'User-Agent': 'MOBILE_UA' },
    timeout: 5000, class_parse: '', cate_exclude: '',
    play_parse: true, lazy: '', limit: 6, double: false,
    '推荐': '*',
    '一级': '.fed-list-item;a&&title;img&&data-original;.fed-list-remarks&&Text;a&&href',
    '二级': {
      title: '.fed-part-eone&&Text',
      img: '.fed-list-pics&&data-original',
      desc: '.fed-part-esan&&Text',
      content: '',
      tabs: '.fed-play-item .fed-part-rows li',
      lists: '.fed-play-item:eq(#id) .fed-part-rows:eq(1) a'
    },
    '搜索': '*'
  },
  '海螺3': {
    class_name: '电影&电视剧&综艺&动漫',
    class_url: '1&2&3&4',
    url: '/vodshow/fyclass--------fypage---.html',
    searchUrl: '/vodsearch/**----------fypage---.html',
    searchable: 2, quickSearch: 0, filterable: 0,
    headers: { 'User-Agent': 'MOBILE_UA' },
    timeout: 5000, class_parse: '', cate_exclude: '',
    play_parse: true, lazy: '', limit: 6, double: true,
    '推荐': '*',
    '一级': '.hl-vod-list .hl-list-item;a&&title;img&&data-src;.hl-pic-text&&Text;a&&href',
    '二级': {
      title: '.hl-dc-title&&Text',
      img: '.hl-lazy&&data-src',
      desc: '.hl-content-wrap&&Text',
      content: '',
      tabs: '.hl-plays-from a',
      lists: '.hl-plays-list:eq(#id) a'
    },
    '搜索': '*'
  },
  '采集1': {
    url: '/api.php/provide/vod/?ac=detail&t=fyclass&pg=fypage',
    searchUrl: '/api.php/provide/vod/?ac=detail&wd=**&pg=fypage',
    detailUrl: '/api.php/provide/vod/?ac=detail&ids=fyid',
    searchable: 2, quickSearch: 0, filterable: 0,
    headers: { 'User-Agent': 'MOBILE_UA' },
    timeout: 5000, class_parse: '', cate_exclude: '',
    play_parse: false, lazy: '', limit: 6, double: false,
    '推荐': 'js:let _u=HOST+rule.url.replace("fyclass","").replace("fypage","1");let _j=JSON.parse(request(_u));setResult(_j.list||[]);',
    '一级': 'js:let _j=JSON.parse(request(input));setResult(_j.list||[]);',
    '二级': 'js:let _j=JSON.parse(request(input));VOD=(_j.list||[])[0]||{};',
    '搜索': 'js:let _j=JSON.parse(request(input));setResult(_j.list||[]);'
  }
};
var moban = muban;

// ------------------------------------------------------------- engine
function setResult(d) { VODS = d || []; }
function __mochiIsJs(v) {
  return typeof v === 'function' ||
    (typeof v === 'string' && v.trim().indexOf('js:') === 0);
}
function __mochiEvalJs(v) {
  if (typeof v === 'function') return v();
  var code = String(v).trim();
  if (code.indexOf('js:') === 0) code = code.substring(3);
  // Indirect eval runs in global scope so rule globals (input, VODS,
  // pdfh, ...) are visible and assignments to them persist.
  return (0, eval)(code);
}
function __mochiJoinHost(template) {
  var t = String(template || '').trim();
  if (/^https?:\/\//i.test(t)) return t;
  var host = String(HOST || '').replace(/\/+$/, '');
  if (!host) return t;
  return t.charAt(0) === '/' ? host + t : host + '/' + t;
}
var __mochiExtend = {};
function __mochiFilterString(tid) {
  var fl = {};
  var defs = (rule.filter_def && (rule.filter_def[tid] || rule.filter_def)) || {};
  if (defs && typeof defs === 'object') {
    Object.keys(defs).forEach(function (k) { fl[k] = defs[k]; });
  }
  // Caller filter hints (v0.28.36) override rule defaults.
  Object.keys(__mochiExtend || {}).forEach(function (k) {
    if (__mochiExtend[k] != null && __mochiExtend[k] !== '') fl[k] = __mochiExtend[k];
  });
  var filter = rule.filter && (rule.filter[tid] || rule.filter['*']);
  if (Array.isArray(filter)) {
    filter.forEach(function (f) {
      if (f && f.key && Array.isArray(f.value) && f.value.length && fl[f.key] == null) {
        fl[f.key] = f.value[0].v != null ? f.value[0].v : '';
      }
    });
  }
  MY_FL = fl;
  var tpl = String(rule.filter_url || '');
  if (!tpl) return '';
  return tpl.replace(/\{\{fl\.(\w+)\}\}/g, function (_, k) {
    return fl[k] == null ? '' : String(fl[k]);
  });
}
function __mochiBuildUrl(template, tid, page, wd) {
  var t = String(template || '');
  if (__mochiIsJs(t)) {
    input = t;
    var produced = __mochiEvalJs(t);
    t = typeof produced === 'string' ? produced : String(input || '');
  }
  t = t.replace(/fyclass/g, tid == null ? '' : String(tid));
  t = t.replace(/fypage/g, String(page || 1));
  if (t.indexOf('fyfilter') >= 0) {
    t = t.replace(/fyfilter/g, __mochiFilterString(tid));
  }
  t = t.replace(/\{\{fl\.(\w+)\}\}/g, function (_, k) {
    __mochiFilterString(tid);
    return MY_FL[k] == null ? '' : String(MY_FL[k]);
  });
  if (wd != null) t = t.replace(/\*\*/g, encodeURIComponent(wd));
  return __mochiJoinHost(t);
}
function __mochiNormalizeVod(item, pageUrl) {
  if (!item || typeof item !== 'object') return null;
  var title = item.vod_name || item.title || item.name || '';
  if (!String(title).trim()) return null;
  var id = item.vod_id != null ? item.vod_id : (item.url != null ? item.url : (item.id != null ? item.id : ''));
  var pic = item.vod_pic || item.pic || item.img || item.poster || item.vod_img ||
    item.cover || item.thumb || item.image || item.pic_url || item.poster_url || '';
  if (Array.isArray(pic)) pic = pic[0] || '';
  if (pic && typeof pic === 'object') pic = pic.url || pic.src || '';
  // Preserve every field the rule returned (vod_down_url, quark,
  // nested links, ...): normalising to a fixed field set used to
  // drop exactly the pan lines pan-only sites return (v0.21).
  var out = {};
  Object.keys(item).forEach(function (k) { out[k] = item[k]; });
  out.vod_id = String(id);
  out.vod_name = String(title).trim();
  out.vod_pic = pic ? urljoin(pageUrl || HOST, String(pic)) : '';
  out.vod_remarks = String(item.vod_remarks || item.remarks || item.desc || item.note || '');
  out.type_name = String(item.type_name || item.type || '');
  out.vod_year = String(item.vod_year || item.year || '');
  out.vod_area = String(item.vod_area || item.area || '');
  out.vod_actor = String(item.vod_actor || item.actor || '');
  out.vod_director = String(item.vod_director || item.director || '');
  out.vod_content = String(item.vod_content || item.content || '');
  out.vod_play_from = String(item.vod_play_from || '');
  out.vod_play_url = String(item.vod_play_url || '');
  return out;
}
function __mochiPanLinks(htmlSource) {
  // Pan share links anywhere in the detail HTML (outside the
  // rule's tab/list selectors), unescaped and de-duplicated.
  var text = String(htmlSource || '').replace(/\\\//g, '/').replace(/&amp;/g, '&');
  var re = /(?:https?:\/\/|\/\/)?(?:[A-Za-z0-9-]+\.)*(?:pan\.quark\.cn|aliyundrive\.com|alipan\.com|pan\.baidu\.com|yun\.baidu\.com|115cdn\.com|115\.com|anxia\.com|pan\.xunlei\.com|cloud\.189\.cn|123pan\.com|123pan\.cn|123684\.com|123865\.com|123912\.com|yun\.139\.com|caiyun\.139\.com|cloud\.139\.com)(?::\d{1,5})?(?:\/[^\s"'<>，。；;、）)]*)?/gi;
  var seen = {};
  var out = [];
  var m;
  while ((m = re.exec(text)) !== null) {
    var link = m[0].replace(/[,.;，。；]+$/, '');
    if (link.indexOf('//') === 0) link = 'https:' + link;
    else if (link.indexOf('://') < 0) link = 'https://' + link;
    if (!seen[link]) { seen[link] = 1; out.push(link); }
    if (out.length >= 20) break;
  }
  return out;
}
function __mochiParseList(htmlSource, spec, pageUrl) {
  var raw = String(spec || '').trim();
  if (raw === '*') raw = String(rule['一级'] || '').trim();
  if (!raw) return [];
  if (__mochiIsJs(raw)) {
    VODS = [];
    var returned = __mochiEvalJs(raw);
    var items = Array.isArray(returned) ? returned : VODS;
    return (items || []).map(function (it) { return __mochiNormalizeVod(it, pageUrl); })
      .filter(function (it) { return !!it; });
  }
  var segments = raw.split(';');
  var out = [];
  function fieldsFrom(itemHtml, segs) {
    var title = pdfh(itemHtml, segs[0] || 'a&&title');
    if (!title) title = pdfh(itemHtml, 'a&&Text');
    if (!title) return null;
    var link = segs[3] ? pdfh(itemHtml, segs[3]) : pdfh(itemHtml, 'a&&href');
    var pic = segs[1] ? pdfh(itemHtml, segs[1]) : '';
    if (!pic) pic = pdfh(itemHtml, 'img&&data-src||img&&data-original||img&&src');
    var remarks = segs[2] ? pdfh(itemHtml, segs[2]) : '';
    return {
      vod_id: link ? urljoin(pageUrl || HOST, link) : '',
      vod_name: title,
      vod_pic: pic ? urljoin(pageUrl || HOST, pic) : '',
      vod_remarks: remarks || '',
      type_name: '', vod_year: '', vod_area: '', vod_actor: '',
      vod_director: '', vod_content: '', vod_play_from: '', vod_play_url: ''
    };
  }
  if (rule.double && segments.length >= 6 && TYPE === 'home') {
    pdfa(htmlSource, segments[0]).forEach(function (outer) {
      pdfa(outer, segments[1]).forEach(function (inner) {
        var v = fieldsFrom(inner, segments.slice(2));
        if (v) out.push(v);
      });
    });
    return out;
  }
  pdfa(htmlSource, segments[0]).forEach(function (itemHtml) {
    var v = fieldsFrom(itemHtml, segments.slice(1));
    if (v) out.push(v);
  });
  return out;
}
function __mochiCategories(homeHtml) {
  var cats = [];
  var parse = rule.class_parse;
  if (parse && String(parse).trim()) {
    if (__mochiIsJs(parse)) {
      VODS = [];
      var returned = __mochiEvalJs(parse);
      var arr = Array.isArray(returned) ? returned : VODS;
      (arr || []).forEach(function (c) {
        if (c && (c.type_id != null || c.id != null)) {
          cats.push({
            type_id: String(c.type_id != null ? c.type_id : c.id),
            type_name: String(c.type_name || c.name || '')
          });
        }
      });
    } else if (homeHtml) {
      var segs = String(parse).split(';');
      var idRe = segs[3] ? new RegExp(segs[3]) : null;
      pdfa(homeHtml, segs[0]).forEach(function (itemHtml) {
        var name = pdfh(itemHtml, segs[1] || 'a&&Text');
        var id = pdfh(itemHtml, segs[2] || 'a&&href');
        if (idRe && id) {
          var m = id.match(idRe);
          if (m) id = m[1] != null ? m[1] : m[0];
        }
        if (name && id) cats.push({ type_id: String(id), type_name: name });
      });
    }
  }
  if (!cats.length && rule.class_name && rule.class_url) {
    var names = String(rule.class_name).split('&');
    var ids = String(rule.class_url).split('&');
    for (var i = 0; i < names.length && i < ids.length; i++) {
      if (names[i].trim() && ids[i].trim()) {
        cats.push({ type_id: ids[i].trim(), type_name: names[i].trim() });
      }
    }
  }
  var exclude = String(rule.cate_exclude || '');
  if (exclude) {
    var words = exclude.split('|').filter(function (w) { return w; });
    cats = cats.filter(function (c) {
      return !words.some(function (w) { return c.type_name.indexOf(w) >= 0; });
    });
  }
  return cats;
}
function __mochiDetailId(rawId) {
  var id = String(rawId || '').trim();
  if (rule.detailUrl) {
    var fyid = id;
    if (/^https?:\/\//i.test(id) || id.charAt(0) === '/') {
      var path = id.replace(/^https?:\/\/[^/]+/i, '').split(/[?#]/)[0];
      var parts = path.split('/').filter(function (p) { return p; });
      var last = parts.length ? parts[parts.length - 1] : '';
      fyid = last.replace(/\.[a-z0-9]+$/i, '');
      // /voddetail/123-1.html style: keep the leading id token.
      var dash = fyid.match(/^(\d+)[-_]/);
      if (dash) fyid = dash[1];
    }
    return __mochiJoinHost(String(rule.detailUrl).replace(/fyid/g, fyid));
  }
  return urljoin(HOST, id);
}
function __mochiParseDetail(htmlSource, pageUrl, rawId) {
  var spec = rule['二级'];
  if (__mochiIsJs(spec)) {
    VOD = {};
    var returned = __mochiEvalJs(spec);
    var vodObj = (returned && typeof returned === 'object' && !Array.isArray(returned))
      ? returned : VOD;
    var normalized = __mochiNormalizeVod(vodObj, pageUrl);
    if (!normalized) throw new Error('二级 js 没有返回影片信息');
    if (!normalized.vod_id) normalized.vod_id = String(rawId || '');
    return normalized;
  }
  var obj = spec;
  if (typeof spec === 'string' && spec.trim()) {
    var segs = spec.split(';');
    obj = {
      title: segs[0] || '', img: segs[1] || '', desc: segs[2] || '',
      content: segs[3] || '', tabs: segs[4] || '', lists: segs[5] || ''
    };
  }
  if (!obj || typeof obj !== 'object') {
    throw new Error('规则没有二级定义');
  }
  var titleParts = String(obj.title || 'h1&&Text').split(';');
  var name = pdfh(htmlSource, titleParts[0]) || pdfh(htmlSource, 'title&&Text');
  var typeName = titleParts[1] ? pdfh(htmlSource, titleParts[1]) : '';
  var img = obj.img ? pdfh(htmlSource, obj.img) : '';
  if (!img) img = pdfh(htmlSource, 'meta[property="og:image"]&&content');
  var desc = obj.desc ? pdfh(htmlSource, obj.desc) : '';
  var contentSegs = String(obj.content || '').split(';');
  function contentAt(i) {
    return contentSegs[i] && contentSegs[i].trim() ? pdfh(htmlSource, contentSegs[i]) : '';
  }
  var tabs = [];
  var playUrls = [];
  var tabItems = [];
  if (__mochiIsJs(obj.tabs)) {
    var tabReturned = __mochiEvalJs(obj.tabs);
    tabItems = Array.isArray(tabReturned) ? tabReturned : [];
    tabs = tabItems.map(function (t) { return String(t && t.name != null ? t.name : t); });
  } else if (obj.tabs) {
    tabItems = pdfa(htmlSource, obj.tabs);
    tabs = tabItems.map(function (t) {
      return pdfh(t, obj.tab_text || '&&Text') || '线路';
    });
  }
  var tabExclude = String(rule.tab_exclude || '');
  var listsSpec = String(obj.lists || '');
  function episodesFor(tabIndex) {
    var eps = [];
    if (__mochiIsJs(listsSpec)) {
      input = pageUrl;
      var returned = __mochiEvalJs(listsSpec.replace(/#id/g, String(tabIndex)));
      (Array.isArray(returned) ? returned : []).forEach(function (ep) {
        if (ep && (ep.url || ep.href)) {
          eps.push(String(ep.name || ep.title || '播放') + '$' + String(ep.url || ep.href));
        } else if (typeof ep === 'string') {
          eps.push(ep);
        }
      });
      return eps;
    }
    if (!listsSpec) return eps;
    var sel = listsSpec.replace(/#id/g, String(tabIndex));
    pdfa(htmlSource, sel).forEach(function (itemHtml) {
      var epName = pdfh(itemHtml, obj.list_text || '&&Text') || '播放';
      var epUrl = obj.list_url ? pdfh(itemHtml, obj.list_url) : '';
      if (!epUrl) epUrl = pdfh(itemHtml, '&&href') || pdfh(itemHtml, 'a&&href');
      if (epUrl) eps.push(epName.replace(/[$#]/g, ' ') + '$' + urljoin(pageUrl || HOST, epUrl));
    });
    return eps;
  }
  if (tabs.length) {
    var keptTabs = [];
    var keptUrls = [];
    for (var ti = 0; ti < tabs.length; ti++) {
      if (tabExclude && tabs[ti].indexOf(tabExclude) >= 0) continue;
      var eps = episodesFor(ti);
      if (eps.length) {
        keptTabs.push(tabs[ti]);
        keptUrls.push(eps.join('#'));
      }
    }
    tabs = keptTabs;
    playUrls = keptUrls;
  } else {
    var only = episodesFor(0);
    if (only.length) {
      tabs = ['播放'];
      playUrls = [only.join('#')];
    }
  }
  return {
    vod_id: String(rawId || ''),
    vod_name: name || '',
    vod_pic: img ? urljoin(pageUrl || HOST, img) : '',
    vod_remarks: contentAt(4),
    type_name: typeName || '',
    vod_year: contentAt(2),
    vod_area: contentAt(3),
    vod_actor: contentAt(1),
    vod_director: contentAt(0),
    vod_content: desc || '',
    vod_play_from: tabs.join('$$$'),
    vod_play_url: playUrls.join('$$$')
  };
}

var __mochiDrpy = {
  init: function (params) {
    params = params || {};
    ext = params.ext == null ? '' : String(params.ext);
    __mochiSiteHeaders = params.siteHeaders || {};
    __mochiStoreNs = params.storeNs || 'default';
    if (typeof rule === 'undefined' || !rule || typeof rule !== 'object') {
      if (module.exports && typeof module.exports === 'object' &&
          (module.exports.host || module.exports.title)) {
        rule = module.exports;
      } else {
        throw new Error('规则没有定义 rule 对象');
      }
    }
    var templateName = rule['模板'] || rule.template;
    if (templateName && muban[templateName]) {
      var tpl = muban[templateName];
      var merged = {};
      Object.keys(tpl).forEach(function (k) { merged[k] = tpl[k]; });
      Object.keys(rule).forEach(function (k) {
        if (k === '二级' && rule[k] && typeof rule[k] === 'object' &&
            tpl[k] && typeof tpl[k] === 'object') {
          var sub = {};
          Object.keys(tpl[k]).forEach(function (sk) { sub[sk] = tpl[k][sk]; });
          Object.keys(rule[k]).forEach(function (sk) { sub[sk] = rule[k][sk]; });
          merged[k] = sub;
        } else {
          merged[k] = rule[k];
        }
      });
      rule = merged;
    }
    HOST = String(rule.host || '').replace(/\/+$/, '');
    if (rule.hostJs) {
      input = HOST;
      var hostReturned = __mochiEvalJs(
        String(rule.hostJs).indexOf('js:') === 0 ? rule.hostJs : 'js:' + rule.hostJs);
      if (typeof hostReturned === 'string' && hostReturned) HOST = hostReturned.replace(/\/+$/, '');
      else if (typeof input === 'string' && /^https?:\/\//.test(input)) HOST = input.replace(/\/+$/, '');
      rule.host = HOST;
    }
    var pre = rule['预处理'];
    if (pre) {
      __mochiEvalJs(typeof pre === 'function' || String(pre).trim().indexOf('js:') === 0
        ? pre : 'js:' + pre);
      if (rule.host) HOST = String(rule.host).replace(/\/+$/, '');
    }
    if (!HOST || !/^https?:\/\//i.test(HOST)) {
      throw new Error('规则 host 无效: ' + (HOST || '(空)'));
    }
    return JSON.stringify({
      title: String(rule.title || ''),
      host: HOST,
      searchable: rule.searchable == null ? 1 : rule.searchable,
      quickSearch: rule.quickSearch || 0,
      filterable: rule.filterable || 0,
      playParse: rule.play_parse === false ? 0 : 1,
      hasLazy: !!rule.lazy
    });
  },
  action: function (name, params) {
    params = params || {};
    if (typeof rule === 'undefined' || !rule) throw new Error('规则未初始化');
    HOST = String(rule.host || HOST || '').replace(/\/+$/, '');
    var result;
    if (name === 'home') {
      TYPE = 'home'; MY_PAGE = 1; MY_CATE = '';
      input = HOST; MY_URL = HOST;
      html = '';
      try { html = request(HOST); } catch (e) { html = ''; }
      var cats = __mochiCategories(html);
      var list = [];
      var recommend = rule['推荐'];
      if (recommend && String(recommend).trim()) {
        try {
          list = __mochiParseList(html, recommend, HOST);
        } catch (e) {
          list = [];
        }
      }
      var limit = parseInt(rule.limit, 10);
      if (limit > 0 && list.length > limit * 6) list = list.slice(0, limit * 6);
      result = { 'class': cats, list: list, page: 1, pagecount: 1 };
    } else if (name === 'category') {
      TYPE = 'cate';
      __mochiExtend = (params.extend && typeof params.extend === 'object') ? params.extend : {};
      MY_CATE = String(params.tid == null ? '' : params.tid);
      MY_PAGE = parseInt(params.pg, 10) || 1;
      var cateUrl = __mochiBuildUrl(rule.url, MY_CATE, MY_PAGE, null);
      input = cateUrl; MY_URL = cateUrl;
      html = '';
      var spec = rule['一级'];
      if (__mochiIsJs(spec)) {
        try { html = request(cateUrl); } catch (e) { html = ''; }
      } else {
        html = request(cateUrl);
      }
      var items = __mochiParseList(html, spec, cateUrl);
      result = {
        list: items, page: MY_PAGE,
        pagecount: items.length ? MY_PAGE + 1 : MY_PAGE,
        limit: items.length, total: items.length
      };
    } else if (name === 'search') {
      TYPE = 'search';
      MY_PAGE = parseInt(params.pg, 10) || 1;
      if (rule.searchable === 0 || rule.searchable === '0') {
        throw new Error('该站规则声明不支持搜索');
      }
      var wd = String(params.wd || '');
      var searchTpl = String(rule.searchUrl || '');
      if (!searchTpl) throw new Error('规则没有 searchUrl');
      var postBody = null;
      var postAt = searchTpl.indexOf(';post');
      if (postAt >= 0) {
        var rest = searchTpl.substring(postAt + 5);
        if (rest.charAt(0) === ';') rest = rest.substring(1);
        postBody = rest.replace(/\*\*/g, encodeURIComponent(wd))
          .replace(/fypage/g, String(MY_PAGE));
        searchTpl = searchTpl.substring(0, postAt);
      }
      var searchUrl = __mochiBuildUrl(searchTpl, '', MY_PAGE, postBody == null ? wd : null);
      input = searchUrl; MY_URL = searchUrl;
      var searchSpec = rule['搜索'] || '*';
      if (postBody != null) {
        html = request(searchUrl, {
          method: 'POST', data: postBody,
          headers: { 'Content-Type': 'application/x-www-form-urlencoded' }
        });
      } else if (__mochiIsJs(searchSpec)) {
        try { html = request(searchUrl); } catch (e) { html = ''; }
      } else {
        html = request(searchUrl);
      }
      var found = __mochiParseList(html, searchSpec, searchUrl);
      result = {
        list: found, page: MY_PAGE,
        pagecount: found.length ? MY_PAGE + 1 : MY_PAGE,
        limit: found.length, total: found.length
      };
    } else if (name === 'detail') {
      TYPE = 'detail';
      var rawId = String(params.id == null ? '' : params.id);
      var detailUrl = __mochiDetailId(rawId);
      var before = rule['二级访问前'];
      if (before) {
        input = detailUrl;
        __mochiEvalJs(typeof before === 'function' ||
          String(before).trim().indexOf('js:') === 0 ? before : 'js:' + before);
        if (typeof input === 'string' && input && input !== detailUrl) {
          detailUrl = urljoin(HOST, input);
        }
      }
      input = detailUrl; MY_URL = detailUrl;
      html = '';
      if (__mochiIsJs(rule['二级'])) {
        try { html = request(detailUrl); } catch (e) { html = ''; }
      } else {
        html = request(detailUrl);
      }
      var vod = __mochiParseDetail(html, detailUrl, rawId);
      if (vod && !String(vod.vod_play_url || '').trim() &&
          !String(vod.vod_down_url || '').trim()) {
        var panLinks = __mochiPanLinks(html);
        if (panLinks.length) {
          vod.vod_play_from = '网盘';
          vod.vod_play_url = panLinks.map(function (u) {
            return '播放$' + u;
          }).join('#');
        }
      }
      result = { list: [vod] };
    } else if (name === 'play') {
      TYPE = 'play';
      flag = String(params.flag || '');
      var playId = String(params.id == null ? '' : params.id);
      input = urljoin(HOST, playId);
      MY_URL = input;
      var lazy = rule.lazy;
      if (!lazy || (typeof lazy === 'string' && !lazy.trim())) {
        result = {
          parse: rule.play_parse === false ? 0 : 1,
          url: input,
          header: __mochiHeaders({})
        };
      } else {
        var returned = __mochiEvalJs(lazy);
        var out = returned != null && returned !== '' ? returned : input;
        if (typeof out === 'string') {
          result = { parse: 0, url: urljoin(HOST, out), header: __mochiHeaders({}) };
        } else if (out && typeof out === 'object') {
          result = {
            parse: out.parse == null ? (out.jx == null ? 0 : out.jx) : out.parse,
            url: urljoin(HOST, String(out.url || '')),
            header: out.header || out.headers || __mochiHeaders({})
          };
        } else {
          throw new Error('lazy 没有返回播放地址');
        }
      }
    } else {
      throw new Error('未知 drpy 动作: ' + name);
    }
    return JSON.stringify(result);
  }
};

function __mochiFinish(id, fn) {
  Promise.resolve()
    .then(fn)
    .then(function (r) {
      MochiBridge.__result(id, JSON.stringify({
        ok: true,
        result: typeof r === 'string' ? r : JSON.stringify(r == null ? null : r)
      }));
    })
    .catch(function (e) {
      MochiBridge.__result(id, JSON.stringify({
        ok: false,
        error: String((e && e.stack) || e)
      }));
    });
}

''';
