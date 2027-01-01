import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../models.dart';
import '../parsers/header_utils.dart';
import '../parsers/json_catalog_parser.dart';
import 'code_exec_guard.dart';
import 'crash_marker.dart';
import 'error_log.dart';
import 'maccms.dart';
import 'pan_config_sync.dart';
import 'pan_share.dart';

/// Spider jar support: runs the TVBox spider jar declared by the
/// user's own subscription config (`spider` field, site-level `jar`
/// override) in the native engine, after the user enabled the
/// feature and approved that exact jar. Sites are `csp_Xxx` classes
/// inside the jar; see SpiderJarEngine.kt for the loader.
///
/// MethodChannel `mochiplay/spider_jar` protocol:
/// - `ensureJar {url, md5}` -> `{ok, path, md5Actual, cached}`:
///   downloads the jar (browser UA, redirects followed), verifies
///   md5 when the config declares one, caches it read-only under
///   filesDir/spider_jars/. A cached jar with matching md5 is
///   returned without downloading. `url` may also carry the raw
///   TVBox `url;md5;xxxx` form.
/// - `call {jarPath, api, ext, method, args, siteKey}` ->
///   `{result: String}` where result is the spider method's JSON
///   string. `api` is `csp_Xxx` or a fully-qualified class name;
///   `method` is one of homeContent / homeVideoContent /
///   categoryContent / detailContent / searchContent /
///   playerContent / action, with `args` as documented on
///   [SpiderJarClient]. `action` carries `args: {action: String}`
///   (the 配置中心 card's Vod action string) and returns the
///   spider's Result JSON (`web`/`msg`/`list`).
///   Instances are cached per jar+api+ext+siteKey natively; calls
///   run on a background thread with a 20s timeout.
/// - `clearCache {}` -> `{ok}`: deletes cached jars and instances.
/// - `jarInfo {url, md5}` -> `{cached, path, md5Actual}` without
///   downloading (`path`/`md5Actual` null when not cached).
/// - `proxyInfo {}` -> `{url, port}`: loopback base URL of the
///   spider local-proxy server (started on first spider call;
///   tries the mainstream port 9978 first). Spiders that return
///   `http://127.0.0.1:9978/proxy?...` play URLs are served by it
///   directly; no Dart handling is needed for those.
///
/// Multiple jars coexist: the global `spider`, site-level `jar`
/// overrides and different warehouses each keep their own jarUrl/
/// jarMd5 on the [VodSite], and the native side caches class
/// loaders per jar file and instances per jar+api+ext+siteKey.
/// `ext` is passed to the spider's init verbatim as a string —
/// plain text, a URL, base64, or a JSON object the config parser
/// already serialised — exactly as TVBox hosts pass it.
///
/// Every native failure replies with error code `spider_error` and a
/// readable message; [SpiderJarService] rethrows it as an [Exception]
/// carrying that message.
class SpiderJarInfo {
  const SpiderJarInfo({
    required this.path,
    required this.md5Actual,
    required this.cached,
  });
  final String path;
  final String md5Actual;
  final bool cached;
}

/// Jar failure categories, mirroring the native
/// SpiderJarEngine.JarErrorKind tags (【下载失败】etc. prefixed
/// to native error messages). Log classification only: the
/// user still sees the full native message.
enum SpiderJarErrorKind {
  download('下载失败'),
  md5Mismatch('md5不符'),
  notAJar('非jar文件'),
  shellRejected('壳拒绝'),
  initFailed('Init失败'),
  classMissing('类缺失'),
  dependencyMissing('依赖缺失'),
  other('spider错误');

  const SpiderJarErrorKind(this.tag);
  final String tag;
}

/// Classify a native spider-jar error message by its
/// 【tag】prefix, falling back to keyword matching for
/// messages from older native builds without tags.
SpiderJarErrorKind classifySpiderJarError(String message) {
  for (final kind in SpiderJarErrorKind.values) {
    if (message.contains('【${kind.tag}】')) return kind;
  }
  if (message.contains('md5 校验失败')) {
    return SpiderJarErrorKind.md5Mismatch;
  }
  if (message.contains('下载 spider jar 失败') || message.contains('下载到的不是 jar')) {
    return message.contains('不是 jar')
        ? SpiderJarErrorKind.notAJar
        : SpiderJarErrorKind.download;
  }
  if (message.contains('找不到 spider 类')) {
    return SpiderJarErrorKind.classMissing;
  }
  if (message.contains('缺少依赖类')) {
    return SpiderJarErrorKind.dependencyMissing;
  }
  if (message.contains('Init 初始化曾失败') || message.contains('初始化失败')) {
    return SpiderJarErrorKind.initFailed;
  }
  return SpiderJarErrorKind.other;
}

class SpiderJarService {
  SpiderJarService([MethodChannel? channel])
    : _channel = channel ?? const MethodChannel('mochiplay/spider_jar');

  static final SpiderJarService instance = SpiderJarService();

  final MethodChannel _channel;

  /// Download (or reuse the cached copy of) the jar at [url],
  /// verifying [md5] when non-empty.
  Future<SpiderJarInfo> ensureJar(String url, String md5) async {
    final reply = await _invoke('ensureJar', {'url': url, 'md5': md5});
    return SpiderJarInfo(
      path: reply['path']?.toString() ?? '',
      md5Actual: reply['md5Actual']?.toString() ?? '',
      cached: reply['cached'] == true,
    );
  }

  /// Cache state for [url]/[md5] without downloading; null when the
  /// jar is not cached.
  Future<SpiderJarInfo?> jarInfo(String url, String md5) async {
    final reply = await _invoke('jarInfo', {'url': url, 'md5': md5});
    if (reply['cached'] != true) return null;
    return SpiderJarInfo(
      path: reply['path']?.toString() ?? '',
      md5Actual: reply['md5Actual']?.toString() ?? '',
      cached: true,
    );
  }

  /// Delete all cached jars and live spider instances.
  Future<void> clearCache() async {
    await _invoke('clearCache', const {});
  }

  /// Loopback base URL of the spider local-proxy server, e.g.
  /// `http://127.0.0.1:9978/proxy`; empty when it could not bind.
  Future<String> proxyInfo() async {
    final reply = await _invoke('proxyInfo', const {});
    return reply['url']?.toString() ?? '';
  }

  /// Invoke one spider method; returns its raw JSON string.
  Future<String> call({
    required String jarPath,
    required String api,
    required String ext,
    required String method,
    Map<String, Object?> args = const {},
    String siteKey = '',
  }) async {
    // Six-channel pan credential rewrite before EVERY spider
    // invocation (P0): a jar may have cleared/rewritten the
    // channel files on the previous call, so login-time sync is
    // not enough. Best-effort; native then re-asserts
    // NewWexFnw_preferences from the sync file inside the call.
    // (Proxy HTTP calls into an already-loaded spider are
    // re-synced natively; Dart cannot intercept those.)
    // v0.28.29 ANR fix: awaited but run in a background isolate
    // — the synchronous rewrite on the UI isolate froze the
    // 获取播放地址 dialog's first frame.
    await PanConfigSync.ensureBeforeSpiderCallAsync();
    final reply = await _invoke('call', {
      'jarPath': jarPath,
      'api': api,
      'ext': ext,
      'method': method,
      'args': args,
      'siteKey': siteKey,
    });
    return reply['result']?.toString() ?? '';
  }

  /// Invoke spider.action(actionString) （配置中心链路）; returns
  /// its raw Result JSON string. Rides the same `call` channel
  /// method as every spider call, so the native side applies the
  /// same per-jar serial lock, pan-credential pre-sync and error
  /// passthrough. Parse with [SpiderJarParser.parseActionResult].
  Future<String> action({
    required String jarPath,
    required String api,
    required String ext,
    required String actionString,
    String siteKey = '',
  }) => call(
    jarPath: jarPath,
    api: api,
    ext: ext,
    method: 'action',
    args: {'action': actionString},
    siteKey: siteKey,
  );

  /// Max spider reply accepted (v0.22): a jar returning tens of
  /// MB of JSON would OOM the Dart side decoding it. Legit
  /// list/detail replies are far below this.
  static const maxResultChars = 8 * 1024 * 1024;

  /// Jar identity for keyed serialisation (v0.28.11): calls into
  /// one jar share one Guard shell/Init/native decryptor and must
  /// not overlap (site switch + picker retest + screening used to
  /// run two homeContent/Init on the same shell at once). The
  /// native file is `<md5>.jar` or `<sha256(url)>.jar`, so the
  /// call key is the file stem; ensureJar keys by declared md5
  /// when present (same stem), else by URL.
  static String? _jarKey(String method, Map<String, Object?> arguments) {
    if (method == 'call') {
      final path = arguments['jarPath']?.toString() ?? '';
      final name = path.split('/').last;
      return name.endsWith('.jar')
          ? 'jar:${name.substring(0, name.length - 4)}'
          : 'jar:$path';
    }
    if (method == 'ensureJar') {
      final md5 = arguments['md5']?.toString().trim().toLowerCase() ?? '';
      if (RegExp(r'^[0-9a-f]{32}$').hasMatch(md5)) return 'jar:$md5';
      return 'jarurl:${arguments['url']}';
    }
    return null;
  }

  Future<Map<String, dynamic>> _invoke(
    String method,
    Map<String, Object?> arguments,
  ) async {
    // v0.22 crash isolation: jar execution/download goes through
    // the shared concurrency guard (screening/测速 batches must
    // not run 16 jars at once now that support defaults on), and
    // every call has a Dart-side timeout slightly above the
    // native one (call 20s / ensureJar 120s) so a lost native
    // reply can never hang the caller forever. Metadata calls
    // (jarInfo/proxyInfo/clearCache) stay unguarded and fast.
    final guarded = method == 'call' || method == 'ensureJar';
    // v0.28.23: background （梳理/预加载） calls cap at 10s so a
    // hung site frees the single jar slot for the user quickly
    // (log: homeContent 20s timeouts serially blocking taps);
    // interactive calls keep 30s. Native may still finish the
    // abandoned call in its own thread; its result is discarded.
    final timeout = method == 'ensureJar'
        ? const Duration(seconds: 135)
        : CodeExecGuards.inBackgroundZone
        ? const Duration(seconds: 10)
        : const Duration(seconds: 30);
    Future<Map<String, dynamic>> invoke() async {
      try {
        final reply = await _channel
            .invokeMethod<Object?>(method, arguments)
            .timeout(timeout);
        if (reply is Map) {
          final result = reply['result'];
          if (result is String && result.length > maxResultChars) {
            throw Exception('spider 返回数据过大，已拒绝（站点异常）');
          }
          return reply.map((k, v) => MapEntry(k.toString(), v));
        }
        return const {};
      } on TimeoutException {
        throw Exception(
          method == 'call' ? 'spider 调用超时，站点可能无响应' : 'spider jar 操作超时，请稍后再试',
        );
      } on PlatformException catch (e) {
        throw Exception(e.message ?? 'spider jar 调用失败（${e.code}）');
      } on MissingPluginException {
        throw Exception('当前平台不支持 spider jar（仅 Android 可用）');
      }
    }

    if (!guarded) return invoke();
    // Interactive spider calls breadcrumb start/end (v0.28.11) so
    // a native crash while switching sites leaves the exact
    // method/api/site as the last log line; background screening
    // calls would flood the log and stay silent. Api/site names
    // only — never ext (it can carry pan credentials).
    final trace =
        (method == 'call' || method == 'ensureJar') &&
        (!CodeExecGuards.inBackgroundZone ||
            arguments['method'] == 'homeVideoContent' ||
            arguments['method'] == 'homeContent');
    final label = method == 'call'
        ? '${arguments['method']} api=${arguments['api']} '
              'site=${arguments['siteKey']}'
        : 'ensureJar';
    return CodeExecGuards.jar.run(
      () async {
        if (trace) ErrorLog.breadcrumb('spider-call', '开始 $label');
        // v0.28.40: mark EVERY jar call (incl. background retest/
        // preload chains), not just interactive site-load. The
        // 16:52 SIGSEGV died inside AiNewGuanYing homeVideoContent
        // during a background chain with no marker, so startup
        // could not identify/disable the suspect. An existing
        // marker (interactive site-load) is preserved.
        final siteKey = arguments['siteKey']?.toString() ?? '';
        // v0.28.65: always mark the call actually executing.
        // The old peek()==null guard let a stale/interactive
        // marker for site A mask a background crash inside
        // site B, so startup disabled A and B stayed eligible
        // to crash again. Jar calls are serial, so save the
        // previous marker, overwrite with this call, and
        // restore it afterwards.
        final previousMarker = CrashMarker.peek();
        final marked = method == 'call' && siteKey.isNotEmpty;
        if (marked) {
          CrashMarker.begin(
            'site',
            siteKey,
            arguments['api']?.toString() ?? siteKey,
            arguments['method']?.toString() ?? 'call',
          );
        }
        try {
          final reply = await invoke();
          if (trace) ErrorLog.breadcrumb('spider-call', '完成 $label');
          return reply;
        } catch (e) {
          if (trace) {
            ErrorLog.breadcrumb(
              'spider-call',
              '失败 $label kind=${classifySpiderJarError('$e').tag}：$e',
            );
          }
          rethrow;
        } finally {
          if (marked) {
            CrashMarker.end('site', siteKey);
            if (previousMarker != null) {
              CrashMarker.begin(
                previousMarker.kind,
                previousMarker.id,
                previousMarker.name,
                previousMarker.stage,
              );
            }
          }
        }
      },
      key: _jarKey(method, arguments),
      // v0.28.17: interactive calls queued behind the global
      // serial slot are dropped when the user switches
      // site/warehouse (epoch bump) instead of running stale
      // site code after the switch. Background screening calls
      // keep their own cancellation and pass no epoch.
      epoch: CodeExecGuards.inBackgroundZone ? null : CodeExecGuards.jarEpoch,
    );
  }
}

/// ----------------------------------------------------------------
/// Code-execution approval (v0.18 目标4): jar + drpy share this
/// decision model. The dialogs below only *ask* — persisting is the
/// caller's job:
/// - [CodeApprovalDecision.once] → [SessionCodeApprovals.grantJarOnce]
///   / `grantDrpyOnce` + turn the feature switch on, but do NOT
///   append to `spiderJarApproved` / `spiderJsApproved`. The grant
///   lives in process memory only and dies with the app.
/// - [CodeApprovalDecision.always] → existing persisted flow
///   (`AppState.enableSpiderJarFor` / `enableSpiderJsFor`).
/// - [CodeApprovalDecision.denied] → change nothing.
///
/// Unwired call sites for the integrator (this change must not edit
/// vod_tab.dart / app_state.dart / site_engine.dart):
/// 1. vod_tab `_SitePickerState._pick` (~line 1421 jar, ~1432 drpy):
///    replace `showJarUnlockConfirm`/`showDrpyUnlockConfirm` bool
///    flow with [showJarApprovalDialog] / `showDrpyApprovalDialog`
///    and branch once/always as above; banner confirms
///    (`_unlockJarFromBanner`/`_unlockDrpyFromBanner`, no site)
///    keep the old switch-only dialog.
/// 2. app_state `siteSupported`: also accept
///    [SessionCodeApprovals.jarOnceApproved]`(site.jarApprovalKey)`;
///    `siteClient` jar error path likewise. Add
///    `enableSpiderJarOnceFor(site)` mirroring `enableSpiderJarFor`
///    minus the persisted approval (switch on + session grant +
///    cache invalidation), and the drpy twin.
/// 3. app_state `_syncDrpyGate` / site_engine `SiteEngine.drpyGate`:
///    pass `sessionApproved: SessionCodeApprovals.drpyOnceKeys` to
///    `drpyGateState` (new optional parameter) so 仅本次 drpy grants
///    actually execute; `drpySiteLocked` should treat session-
///    approved rules as unlocked for the banner/hide counts.
/// 4. app_state `clearSpiderJars`: also
///    [SessionCodeApprovals.clearJar] (settings revoke already does).
enum CodeApprovalDecision { denied, once, always }

/// Process-lifetime 仅本次允许 grants, keyed exactly like the
/// persisted approvals (jar: `md5:…`/`url:…`, drpy: rule URL /
/// `site:<key>`). Never written to disk; a changed jar md5 or rule
/// URL is a different key and asks again, same as persisted.
abstract final class SessionCodeApprovals {
  static final Set<String> _jarOnce = {};
  static final Set<String> _drpyOnce = {};

  static void grantJarOnce(String jarApprovalKey) =>
      _jarOnce.add(jarApprovalKey);
  static bool jarOnceApproved(String jarApprovalKey) =>
      _jarOnce.contains(jarApprovalKey);
  static void revokeJarOnce(String jarApprovalKey) =>
      _jarOnce.remove(jarApprovalKey);
  static Set<String> get jarOnceKeys => Set.unmodifiable(_jarOnce);

  static void grantDrpyOnce(String approvalKey) => _drpyOnce.add(approvalKey);
  static bool drpyOnceApproved(String approvalKey) =>
      _drpyOnce.contains(approvalKey);
  static void revokeDrpyOnce(String approvalKey) =>
      _drpyOnce.remove(approvalKey);
  static Set<String> get drpyOnceKeys => Set.unmodifiable(_drpyOnce);

  static void clearJar() => _jarOnce.clear();
  static void clearDrpy() => _drpyOnce.clear();
  static void clearAll() {
    _jarOnce.clear();
    _drpyOnce.clear();
  }
}

/// Host part of [url] for prominent display; falls back to the raw
/// string trimmed, or 未知域名 when empty/unparseable.
String approvalSourceHost(String url) {
  final host = Uri.tryParse(url.trim())?.host ?? '';
  if (host.isNotEmpty) return host;
  final raw = url.trim();
  return raw.isEmpty ? '未知域名' : raw;
}

/// Hash 摘要： first 8 … last 4 (`abcd1234…wxyz`), so a changed
/// jar/rule is recognisable at a glance without a 32-char wall.
/// Short/empty hashes pass through (empty → 未声明）.
String approvalHashDigest(String hash) {
  final h = hash.trim();
  if (h.isEmpty) return '未声明';
  if (h.length <= 12) return h;
  return '${h.substring(0, 8)}…${h.substring(h.length - 4)}';
}

/// Whether [site]'s jar looks *changed* versus persisted approvals:
/// an approval exists for the same jar URL but under a different
/// key (config gained/changed its md5). A brand-new jar with no
/// prior approval for its URL is a first approval, not a change —
/// the old md5 itself is unrecoverable from the approval list, so
/// this is deliberately conservative.
bool jarApprovalChanged(VodSite site, List<String> persistedApproved) =>
    !persistedApproved.contains(site.jarApprovalKey) &&
    persistedApproved.contains('url:${site.jarUrl}');

/// Prominent source block shared by the jar/drpy dialogs: 来源域名
/// and 哈希摘要 big and selectable, full URL/hash small underneath.
Widget approvalSourceBlock({
  required BuildContext context,
  required String hostLabel,
  required String host,
  required String digestLabel,
  required String digest,
  required String fullText,
}) {
  final muted = Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.72);
  Widget big(String label, String value) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(label, style: TextStyle(fontSize: 12, color: muted)),
      SelectableText(
        value,
        style: const TextStyle(
          fontSize: 19,
          fontWeight: FontWeight.w900,
          fontFamily: 'monospace',
        ),
      ),
    ],
  );
  return Container(
    width: double.infinity,
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.errorContainer
          .withValues(alpha: 0.45),
      borderRadius: BorderRadius.circular(14),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        big(hostLabel, host),
        const SizedBox(height: 8),
        big(digestLabel, digest),
        const SizedBox(height: 8),
        SelectableText(
          fullText,
          style: TextStyle(fontSize: 11.5, color: muted),
        ),
      ],
    ),
  );
}

/// Three-way approval actions shared by jar/drpy dialogs:
/// 取消 / 仅本次允许 / 始终允许.
List<Widget> approvalDialogActions(BuildContext context) => [
  TextButton(
    onPressed: () => Navigator.of(context).pop(CodeApprovalDecision.denied),
    child: const Text('取消'),
  ),
  OutlinedButton(
    onPressed: () => Navigator.of(context).pop(CodeApprovalDecision.once),
    child: const Text('仅本次允许'),
  ),
  FilledButton(
    onPressed: () => Navigator.of(context).pop(CodeApprovalDecision.always),
    child: const Text('始终允许'),
  ),
];

/// First-approval / changed-jar confirmation with the source host
/// and md5 摘要 front and centre. [changed] switches the copy to
/// the re-approval warning (jar 更新后必须重新确认）. Returns the
/// user's [CodeApprovalDecision]; see the section comment for how
/// callers persist each outcome. 仅本次允许 is process-only and is
/// never written to settings.
Future<CodeApprovalDecision> showJarApprovalDialog(
  BuildContext context, {
  required VodSite site,
  bool alreadyEnabled = false,
  bool changed = false,
}) async {
  final decision = await showDialog<CodeApprovalDecision>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(changed ? 'jar 已变更，需重新授权' : '授权这个 jar？'),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              changed
                  ? '站点「${site.name}」的 jar 与上次授权时不一致'
                        '（地址或 md5 已变化），旧授权已失效。'
                        '请核对下面的来源域名与 md5 摘要后再决定：'
                  : '站点「${site.name}」需要运行订阅配置声明的 jar 代码。'
                        '请先核对来源域名与 md5 摘要：',
            ),
            const SizedBox(height: 12),
            approvalSourceBlock(
              context: ctx,
              hostLabel: '来源域名',
              host: approvalSourceHost(site.jarUrl),
              digestLabel: 'jar md5 摘要',
              digest: site.jarMd5.isEmpty
                  ? '配置未声明 md5'
                  : approvalHashDigest(site.jarMd5),
              fullText:
                  'jar 地址：${site.jarUrl}\n'
                  '完整 md5：${site.jarMd5.isEmpty ? '（未声明，无法校验完整性）' : site.jarMd5}',
            ),
            const SizedBox(height: 12),
            Text(
              '风险：jar 代码以应用权限运行，可读取应用数据并联网，'
              '且源作者可远程更新 jar。只应授权你信任的源。\n\n'
              '「仅本次允许」只在本次打开 App 期间有效，不保存授权，'
              '下次启动会重新询问；「始终允许」会记住这个 md5，'
              'jar 变更后仍会重新询问。'
              '${alreadyEnabled ? '' : '\n\n任一允许都会同时开启「Spider jar 支持」。'}',
            ),
          ],
        ),
      ),
      actions: approvalDialogActions(ctx),
    ),
  );
  return decision ?? CodeApprovalDecision.denied;
}

/// [SiteClient] for `SiteKind.jar` sites: drives the spider class
/// named by `site.api` inside the jar declared by `site.jarUrl`.
///
/// The jar is ensured lazily on first use and the path cached for
/// the client's lifetime; a failed ensure is not cached, so the next
/// call retries the download.
class SpiderJarClient extends SiteClient {
  SpiderJarClient(this.site, {SpiderJarService? service})
    : _service = service ?? SpiderJarService.instance;

  final VodSite site;
  final SpiderJarService _service;

  Future<String>? _jarPathFuture;
  List<MacCmsCategory>? _categories;
  MacCmsPage? _homePage;

  Future<String> _jarPath() {
    if (site.jarUrl.trim().isEmpty) {
      throw Exception('配置未声明 spider jar 地址，请刷新订阅源');
    }
    return _jarPathFuture ??= _service
        .ensureJar(site.jarUrl, site.jarMd5)
        .then((info) => info.path)
        .catchError((Object e) {
          _jarPathFuture = null; // allow retry after a failed download
          throw e;
        });
  }

  Future<String> _call(String method, Map<String, Object?> args) async {
    return _service.call(
      jarPath: await _jarPath(),
      api: site.api,
      // v0.28.5: pan credentials merged into JSON/empty ext so
      // spiders that take the token from ext see the 网盘页 login
      // (preferences sync covers the Wex_* readers).
      ext: PanConfigSync.mergeExt(site.ext),
      method: method,
      args: args,
      siteKey: site.key,
    );
  }

  /// homeContent carries both categories and (usually) a home list;
  /// cache both so categories() + list() cost one spider call.
  Future<MacCmsPage> _loadHome() async {
    final cached = _homePage;
    if (cached != null) return cached;
    final text = await _call('homeContent', {'filter': site.filterable});
    final page = SpiderJarParser.parsePage(text, site);
    _categories = page.categories;
    return _homePage = page;
  }

  @override
  Future<List<MacCmsCategory>> categories() async {
    final cached = _categories;
    if (cached != null) return cached;
    return (await _loadHome()).categories;
  }

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) async {
    if (typeId == null || typeId.isEmpty) {
      if (page > 1) {
        // Spiders have no paged home API.
        return MacCmsPage(
          items: const [],
          page: page,
          pageCount: page,
          categories: _categories ?? const [],
        );
      }
      // Prefer homeVideoContent recommendations; many spiders leave
      // it unimplemented (empty result), then the homeContent list
      // is the fallback.
      try {
        final text = await _call('homeVideoContent', const {});
        final homeVideo = SpiderJarParser.parsePage(text, site);
        if (homeVideo.items.isNotEmpty) {
          return MacCmsPage(
            items: homeVideo.items,
            page: 1,
            pageCount: 1,
            categories: _categories ?? homeVideo.categories,
          );
        }
      } catch (_) {
        // Fall through to homeContent; its error (if any) is the one
        // worth surfacing.
      }
      return _loadHome();
    }
    final text = await _call('categoryContent', {
      'tid': typeId,
      'pg': page,
      'filter': site.filterable,
      'extend': const <String, String>{},
    });
    return SpiderJarParser.parsePage(text, site, requestedPage: page);
  }

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) async {
    final text = await _call('searchContent', {
      'key': keyword,
      'quick': site.quickSearch,
      'pg': page,
    });
    return SpiderJarParser.parsePage(text, site, requestedPage: page);
  }

  /// 配置中心 action: hand the card's action string to
  /// spider.action() and parse its Result. Not a [SiteClient]
  /// method — only jar spiders implement action; the UI checks
  /// the client type before calling.
  Future<SpiderActionResult> action(String actionString) async {
    final text = await _service.action(
      jarPath: await _jarPath(),
      api: site.api,
      ext: PanConfigSync.mergeExt(site.ext),
      actionString: actionString,
      siteKey: site.key,
    );
    return SpiderJarParser.parseActionResult(text, site);
  }

  @override
  Future<MediaEntry> detail(MediaEntry entry) async {
    // ext already rides every _call (spider init); the id falls
    // back to the list url some spiders put the detail id in.
    final primary = entry.remoteId.isNotEmpty ? entry.remoteId : entry.url;
    if (primary.isEmpty) {
      if (entry.episodes.isNotEmpty) return entry;
      throw Exception('该条目没有站点 id，无法加载详情');
    }
    // v0.28.5: some Guard pan spiders answer detailContent with
    // name/poster/remarks but empty vod_play_url/vod_play_from for
    // the home-list id （立播/七味 shape), while the same film via
    // searchContent carries a different vod_id whose detail has
    // the lines. FongMi only ever tries the list id, but its
    // spiders get the pan cookie from 配置中心 and build lines
    // either way; here, retry with the alternate id and with a
    // title search before reporting 没有可播放线路.
    final tried = <String>{};
    Object? lastError;
    Future<MediaEntry?> attempt(String id) async {
      if (id.isEmpty || !tried.add(id)) return null;
      try {
        return await _detailOnce(entry, id);
      } catch (e) {
        lastError = e;
        return null;
      }
    }

    final first = await attempt(primary);
    if (first != null) return first;
    if (entry.url.isNotEmpty && entry.url != primary) {
      final alt = await attempt(entry.url);
      if (alt != null) return alt;
    }
    if (entry.title.trim().isNotEmpty) {
      try {
        final page = await search(entry.title.trim());
        final matches = page.items.where(
          (item) =>
              item.title.trim() == entry.title.trim() &&
              item.remoteId.isNotEmpty,
        );
        for (final match in matches.take(3)) {
          final hit = await attempt(match.remoteId);
          if (hit != null) return hit;
        }
        // Search items sometimes already carry episodes.
        for (final match in page.items) {
          if (match.title.trim() == entry.title.trim() &&
              match.episodes.isNotEmpty) {
            return entry.copyWith(
              url: match.episodes.first.url,
              episodes: match.episodes,
            );
          }
        }
      } catch (_) {
        // Search is a fallback; keep the original detail error.
      }
    }
    throw lastError ?? Exception('站点没有返回该影片的详情');
  }

  Future<MediaEntry> _detailOnce(MediaEntry entry, String id) async {
    final text = await _call('detailContent', {
      'ids': [id],
    });
    // Parse in a background isolate for large replies so the
    // resolve dialog never freezes into an ANR (v0.28.42).
    final args = (text, site.toJson(), entry.url, entry.remoteId);
    final parsed = text.length > 20000
        ? await compute(_parseSpiderDetailIsolate, args)
        : _parseSpiderDetailIsolate(args);
    final fullJson = parsed['full'];
    final full = fullJson is Map
        ? MediaEntry.fromJson(fullJson.cast<String, dynamic>())
        : null;
    final parseEpisodes = [
      for (final e in (parsed['parseEpisodes'] as List? ?? const []))
        Episode.fromJson((e as Map).cast<String, dynamic>()),
    ];
    if (full == null) {
      if (parseEpisodes.isNotEmpty) {
        return entry.copyWith(
          url: parseEpisodes.first.url,
          episodes: parseEpisodes,
        );
      }
      if (entry.episodes.isNotEmpty) return entry;
      throw Exception(parsed['emptyMsg']?.toString() ?? '站点没有返回该影片的详情');
    }
    if (full.episodes.isEmpty) {
      if (parseEpisodes.isEmpty) {
        throw Exception(parsed['noLineMsg']?.toString() ?? '没有可播放线路');
      }
      return entry.copyWith(
        title: full.title,
        url: parseEpisodes.first.url,
        group: full.group,
        poster: full.poster ?? entry.poster,
        description: full.description.isNotEmpty
            ? full.description
            : entry.description,
        year: full.year.isNotEmpty ? full.year : entry.year,
        rating: full.rating.isNotEmpty ? full.rating : entry.rating,
        episodes: parseEpisodes,
      );
    }
    return entry.copyWith(
      title: full.title,
      url: full.episodes.first.url,
      group: full.group,
      poster: full.poster ?? entry.poster,
      description: full.description.isNotEmpty
          ? full.description
          : entry.description,
      year: full.year.isNotEmpty ? full.year : entry.year,
      rating: full.rating.isNotEmpty ? full.rating : entry.rating,
      episodes: full.episodes,
    );
  }


  @override
  Future<Episode> play(MediaEntry entry, Episode episode) async {
    if (!episode.needsResolve) return episode;
    // Site parse-interface line (v0.23): already a resolver
    // address; the caller's scrape/parse chain takes it directly
    // instead of nesting it in playerContent.
    if (episode.flag == JsonCatalogParser.siteParseLineFlag) {
      return episode;
    }
    try {
      // vipFlags (v0.27 audit): mainstream players pass the
      // config's flags list; spiders compare the episode flag
      // against it to decide direct-vs-parse handling. Passing
      // [] made flag-gated spiders (咕噜-class) refuse or return
      // a page address here while playing fine elsewhere. Site
      // flags come from the config ext/flag field; the episode's
      // own flag is always included.
      final vipFlags = <String>{
        ...site.vipFlags,
        if (episode.flag.isNotEmpty) episode.flag,
      }.toList();
      Future<Episode> callPlayer(String flag, String id) async {
        final text = await _call('playerContent', {
          'flag': flag,
          'id': id,
          'vipFlags': vipFlags,
        });
        return SpiderJarParser.parsePlay(text, episode);
      }

      try {
        return await callPlayer(episode.flag, episode.url);
      } catch (e) {
        // MisaTV jar_spider_android.play retryAuth: logged in but
        // the shell still answers 未配置 Cookie — it holds the
        // pre-login snapshot. Force a credential resync (native
        // evicts instances + rewrites every channel) and retry
        // exactly once before surfacing auth guidance.
        if (PanConfigSync.isPanAuthError(e.toString()) &&
            PanConfigSync.hasAny) {
          // v0.28.10: refresh the drive session first (absorb
          // rotated __puus / detect guest state), then force a
          // resync. Rewriting the same stale cookie never fixed
          // auth on v0.28.9.
          final driveId = PanConfigSync.authDriveId(e.toString());
          if (driveId != null) {
            await PanConfigSync.refreshSession(driveId);
          }
          PanConfigSync.rewriteSyncFile();
          await Future<void>.delayed(const Duration(milliseconds: 300));
          return await callPlayer(episode.flag, episode.url);
        }
        // v0.28.5 悦悦-class “播放参数错误”: some spiders validate
        // flag/id strictly and reject the exact vod_play_from
        // segment (or want the decoded id). Retry the mainstream
        // variants once — empty flag, decoded Base64 id — but
        // never for pan-auth errors, where retrying only delays
        // the real guidance.
        final msg = e.toString();
        if (PanConfigSync.isPanAuthError(msg)) rethrow;
        final decodedId = SpiderJarParser.decodeEncodedEpisodeUrl(episode.url);
        final variants = <(String, String)>[
          if (episode.flag.isNotEmpty) ('', episode.url),
          if (decodedId.isNotEmpty && decodedId != episode.url)
            (episode.flag, decodedId),
        ];
        for (final (flag, id) in variants) {
          try {
            return await callPlayer(flag, id);
          } catch (_) {
            // Next variant; original error wins below.
          }
        }
        rethrow;
      }
    } catch (_) {
      // Short-drama spiders (ManJu*Guard class) encode the episode
      // id as Base64 of a JSON array [{"name":..,"url":..}] and
      // decode it inside playerContent; when that internal call
      // comes back empty here (host ABI/network differences), the
      // id itself already carries the play address — decode it
      // host-side instead of feeding the Base64 blob to external
      // parse interfaces, which can only time out on it.
      final decoded = SpiderJarParser.decodeEncodedEpisodeUrl(episode.url);
      if (decoded.isNotEmpty) {
        return SpiderJarParser.parsePlay(
          jsonEncode({
            'parse': SpiderJarParser.isDirectMedia(decoded) ? 0 : 1,
            'url': decoded,
          }),
          episode,
        );
      }
      // Some spiders put a direct stream in vod_play_url and their
      // playerContent is broken/unimplemented; the direct URL still
      // plays, so prefer that over surfacing the spider error.
      if (SpiderJarParser.isDirectMedia(episode.url)) {
        return Episode(
          name: episode.name,
          url: episode.url,
          alternates: episode.alternates,
          headers: episode.headers,
          flag: episode.flag,
          needsResolve: false,
        );
      }
      rethrow;
    }
  }
}

/// Web page a spider.action() Result asks the host to open
/// （扫码登录页）: `web: {url, mode, cookie, header...}`. [mode]
/// and [cookie] are carried for completeness; the embedded
/// WebView currently honours url + userAgent only (see vod_tab).
class SpiderActionWeb {
  const SpiderActionWeb({
    required this.url,
    this.mode = '',
    this.cookie = '',
    this.userAgent = '',
  });
  final String url;
  final String mode;
  final String cookie;
  final String userAgent;
}

/// Parsed spider.action() Result: at most one of [web] (open
/// page), [items] (refresh list, [hasList]) and [msg] (toast)
/// normally drives the UI, in that priority; a Result may carry
/// msg alongside web/list as a secondary notice.
class SpiderActionResult {
  const SpiderActionResult({
    this.msg = '',
    this.web,
    this.items = const [],
    this.hasList = false,
  });
  final String msg;
  final SpiderActionWeb? web;
  final List<MediaEntry> items;

  /// The Result carried a list field (even when empty), so the
  /// UI should replace the grid rather than treat it as no-op.
  final bool hasList;

  bool get isEmpty => web == null && !hasList && msg.isEmpty;
}

/// Pure parsers for spider JSON (unit-tested with fixtures).
///
/// Spider output follows the MacCMS/TVBox shape — `class` categories,
/// `list` of vod_* items, `vod_play_from`/`vod_play_url` episode
/// strings, `{parse,url,header}` play results — but field spelling
/// and types vary by spider, so everything here is tolerant: wrong
/// types degrade to defaults, one malformed item never kills a page.
/// Detail-reply parse off the UI isolate (v0.28.42 ANR fix):
/// a multi-MB detailContent JSON decoded + episode-scanned
/// synchronously froze the 获取播放地址 dialog (system ANR).
/// Returns plain JSON maps so it can cross the isolate port.
Map<String, Object?> _parseSpiderDetailIsolate(
  (String, Map<String, dynamic>, String, String) args,
) {
  final (text, siteJson, entryUrl, remoteId) = args;
  final site = VodSite.fromJson(siteJson);
  final full = SpiderJarParser.parseDetail(text, site);
  dynamic root;
  try {
    root = SpiderJarParser.decodeMap(text);
  } catch (_) {
    root = null;
  }
  final parseEpisodes = JsonCatalogParser.parseTypeDetailEpisodes(
    root,
    baseUrl: JsonCatalogParser.siteBaseUrl(site),
    fallbackPageUrl: entryUrl.startsWith('http')
        ? entryUrl
        : (remoteId.startsWith('http') ? remoteId : ''),
  );
  return {
    'full': full?.toJson(),
    'parseEpisodes': [for (final e in parseEpisodes) e.toJson()],
    'emptyMsg': JsonCatalogParser.detailEmptyMessage(
      root,
      head: JsonCatalogParser.isParseTypeDetail(root)
          ? '站点返回的是解析型响应（parse/jx），但没有给出可播放的页面地址'
          : '站点没有返回该影片的详情',
    ),
    'noLineMsg': JsonCatalogParser.noLineMessage(root),
  };
}

class SpiderJarParser {
  static bool isDirectMedia(String url) => RegExp(
    r'\.(?:m3u8|mp4|flv|mkv|mpd|mov|webm)(?:\?|#|$)',
    caseSensitive: false,
  ).hasMatch(url.trim());

  /// Decode a spider reply to a map. Empty reply -> empty map; a
  /// bare list becomes `{'list': [...]}`.
  static Map<String, dynamic> decodeMap(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return const {};
    dynamic decoded;
    try {
      decoded = JsonCatalogParser.decodeTolerant(trimmed);
    } catch (_) {
      throw const FormatException('spider 返回的不是 JSON');
    }
    if (decoded is List) return {'list': decoded};
    if (decoded is Map) return decoded.cast<String, dynamic>();
    throw const FormatException('spider 返回的不是 JSON');
  }

  static List<MacCmsCategory> parseCategories(String text) =>
      _categoriesFrom(decodeMap(text));

  static List<MacCmsCategory> _categoriesFrom(Map<String, dynamic> map) {
    final out = <MacCmsCategory>[];
    for (final key in ['class', 'type', 'types', 'categories']) {
      final raw = map[key];
      if (raw is List) {
        for (final item in raw) {
          final m = _asMap(item);
          if (m == null) continue;
          final id = _s(m, ['type_id', 'id', 'tid', 'typeId', 'value']);
          final name = _s(m, ['type_name', 'name', 'title', 'label']);
          if (id.isNotEmpty && name.isNotEmpty) {
            out.add(MacCmsCategory(id, name));
          }
        }
      } else if (raw is Map) {
        raw.forEach((k, v) {
          if (v.toString().trim().isNotEmpty) {
            out.add(MacCmsCategory(k.toString(), v.toString().trim()));
          }
        });
      }
      if (out.isNotEmpty) break;
    }
    return out;
  }

  static MacCmsPage parsePage(
    String text,
    VodSite site, {
    int requestedPage = 1,
  }) {
    final map = decodeMap(text);
    final items = _itemsFrom(map, site);
    var pageCount = _intOf(
      map['pagecount'] ?? map['pageCount'] ?? map['totalPage'] ?? map['pages'],
      -1,
    );
    if (pageCount < 0) {
      final total = _intOf(map['total'], -1);
      final limit = _intOf(map['limit'] ?? map['pageSize'] ?? map['size'], 0);
      pageCount = (total > 0 && limit > 0)
          ? (total + limit - 1) ~/ limit
          : (items.isEmpty ? requestedPage : requestedPage + 1);
    }
    return MacCmsPage(
      items: items,
      page: _intOf(
        map['page'] ?? map['pg'] ?? map['currentPage'],
        requestedPage,
      ),
      pageCount: pageCount,
      categories: _categoriesFrom(map),
    );
  }

  /// First item of a detailContent reply, episodes included.
  static MediaEntry? parseDetail(String text, VodSite site) {
    final items = _itemsFrom(decodeMap(text), site);
    return items.isEmpty ? null : items.first;
  }

  static List<MediaEntry> _itemsFrom(Map<String, dynamic> map, VodSite site) {
    final classNames = {for (final c in _categoriesFrom(map)) c.id: c.name};
    dynamic raw;
    for (final key in ['list', 'data', 'result', 'vods', 'items']) {
      if (map[key] is List) {
        raw = map[key];
        break;
      }
    }
    // Detail replies sometimes carry the vod fields at top level.
    if (raw == null && _s(map, ['vod_name', 'name', 'title']).isNotEmpty) {
      raw = [map];
    }
    final items = <MediaEntry>[];
    if (raw is List) {
      for (final item in raw) {
        final m = _asMap(item);
        if (m == null) continue;
        try {
          final entry = _entryFrom(m, site, classNames);
          if (entry != null) items.add(entry);
        } catch (_) {
          // One malformed item never kills the page.
        }
      }
    }
    return items;
  }

  static MediaEntry? _entryFrom(
    Map<String, dynamic> item,
    VodSite site,
    Map<String, String> classNames,
  ) {
    final title = _s(item, ['vod_name', 'name', 'title']);
    if (title.isEmpty) return null;
    final vodId = _s(item, ['vod_id', 'id', 'vodId']);
    final episodes = episodesFromPlayString(
      _s(item, ['vod_play_url', 'play_url']),
      _s(item, ['vod_play_from', 'play_from']),
    );
    // v0.28.5: some spiders return vod_play_url as a list/map
    // ([{name,url}], {flag: [{name,url}]}) instead of the MacCMS
    // string; _s() dropped those to '' and the detail reported
    // vod_play_url:空 with no lines.
    if (episodes.isEmpty) {
      episodes.addAll(
        episodesFromDynamic(
          item['vod_play_url'] ?? item['play_url'],
          _s(item, ['vod_play_from', 'play_from']),
        ),
      );
    }
    // Pan/download lines may live in down fields instead.
    final downUrl = _s(item, [
      'vod_down_url',
      'down_url',
      'vod_download_url',
      'download_url',
    ]);
    if (downUrl.isNotEmpty) {
      final seen = {for (final e in episodes) e.url};
      for (final ep in episodesFromPlayString(
        downUrl,
        _s(item, ['vod_down_from', 'down_from']),
      )) {
        if (seen.add(ep.url)) {
          episodes.add(ep.flag.isNotEmpty ? ep : ep.copyWith(flag: '下载线路'));
        }
      }
    }
    // v0.21: full-field scan for pan/media lines outside the
    // standard fields, poster aliases + relative-path repair
    // (relative posters used to be dropped to placeholder).
    final scanned = JsonCatalogParser.scanDetailEpisodes(
      item,
      existing: episodes,
      baseUrl: JsonCatalogParser.siteBaseUrl(site),
    );
    episodes
      ..clear()
      ..addAll(scanned);
    final poster = JsonCatalogParser.posterFromItem(
      item,
      baseUrl: JsonCatalogParser.siteBaseUrl(site),
    );
    var group = _s(item, ['type_name', 'vod_class', 'category']);
    if (group.isEmpty) {
      group = classNames[item['type_id']?.toString()] ?? site.name;
    }
    var description = _s(item, [
      'vod_content',
      'vod_blurb',
      'content',
      'desc',
    ]).replaceAll(RegExp(r'<[^>]+>'), '').trim();
    if (description.isEmpty) {
      description = _s(item, ['vod_remarks', 'remarks', 'note']);
    }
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
      episodes: episodes,
      remoteId: vodId,
      siteKey: site.key,
      siteName: site.name,
      action: _actionOf(item),
    );
  }

  /// Vod action string (`action` / `vod_action`), verbatim: the
  /// spider owns its encoding, so no trimming beyond the empty
  /// check. A map/list value (some spiders nest JSON) is
  /// re-encoded so action() receives an equivalent JSON string.
  static String _actionOf(Map<String, dynamic> item) {
    final raw = item['action'] ?? item['vod_action'];
    if (raw is String) return raw.trim().isEmpty ? '' : raw;
    if (raw is num) return raw.toString();
    if (raw is Map || raw is List) return jsonEncode(raw);
    return '';
  }

  /// spider.action() Result JSON -> [SpiderActionResult].
  /// Tolerant like the rest of the parser: `web` as map or bare
  /// URL string, `msg` aliases, list under the usual keys.
  /// Empty/`{}` (spider default) parses to an empty result.
  static SpiderActionResult parseActionResult(String text, VodSite site) {
    final map = decodeMap(text);
    SpiderActionWeb? web;
    final rawWeb = map['web'];
    if (rawWeb is String && rawWeb.trim().isNotEmpty) {
      web = SpiderActionWeb(url: rawWeb.trim());
    } else if (rawWeb is Map) {
      final m = rawWeb.map((k, v) => MapEntry(k.toString(), v));
      final url = _s(m, ['url', 'link', 'href']);
      if (url.isNotEmpty) {
        final headers = HeaderUtils.parseBlob(m['header'] ?? m['headers']);
        web = SpiderActionWeb(
          url: url,
          mode: _s(m, ['mode']),
          cookie: _s(m, ['cookie', 'Cookie']).isNotEmpty
              ? _s(m, ['cookie', 'Cookie'])
              : (headers['Cookie'] ?? headers['cookie'] ?? ''),
          userAgent: _s(m, ['ua', 'userAgent', 'user_agent']).isNotEmpty
              ? _s(m, ['ua', 'userAgent', 'user_agent'])
              : (headers['User-Agent'] ?? headers['user-agent'] ?? ''),
        );
      }
    }
    final hasList = [
      'list',
      'data',
      'result',
      'vods',
      'items',
    ].any((k) => map[k] is List);
    return SpiderActionResult(
      msg: _s(map, ['msg', 'message', 'tip']),
      web: web,
      items: hasList ? _itemsFrom(map, site) : const [],
      hasList: hasList,
    );
  }

  /// Episodes from the MacCMS play string form:
  /// sources split by `$$$` (flag per source from [playFrom]),
  /// episodes by `#`, name/id by the first `$`. Unlike the catalog
  /// parser, sources are NOT merged into alternates: each episode
  /// keeps its own line flag because playerContent needs it, and
  /// every episode is marked needsResolve — the id is opaque until
  /// playerContent resolves it.
  static List<Episode> episodesFromPlayString(String playUrl, String playFrom) {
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
        // Mark pan share lines; raw id/url kept for playerContent.
        episodes.add(
          PanShare.markEpisode(
            Episode(
              name: name.isEmpty ? '播放' : name,
              url: url,
              headers: headers,
              flag: flag,
              needsResolve: true,
            ),
            flag: flag,
            contextText: rawUrl,
          ),
        );
      }
    }
    return episodes;
  }

  /// Episodes from a non-string vod_play_url: list of
  /// {name,url/id} maps or bare strings, or a flag->list map.
  static List<Episode> episodesFromDynamic(dynamic raw, String playFrom) {
    final episodes = <Episode>[];
    void addOne(String name, String url, String flag) {
      final u = url.trim();
      if (u.isEmpty) return;
      episodes.add(
        PanShare.markEpisode(
          Episode(
            name: name.trim().isEmpty ? '播放' : name.trim(),
            url: u,
            flag: flag,
            needsResolve: true,
          ),
          flag: flag,
        ),
      );
    }

    void walk(dynamic node, String flag) {
      if (node is List) {
        for (final e in node) {
          walk(e, flag);
        }
      } else if (node is Map) {
        final m = node.map((k, v) => MapEntry(k.toString(), v));
        final url = _s(m, ['url', 'id', 'play_url', 'link', 'src']);
        if (url.isNotEmpty) {
          addOne(
            _s(m, ['name', 'title', 'episode']),
            url,
            _s(m, ['flag', 'from']).isNotEmpty ? _s(m, ['flag', 'from']) : flag,
          );
        } else {
          m.forEach((k, v) => walk(v, k));
        }
      } else if (node is String && node.trim().isNotEmpty) {
        // A string inside the structure may itself be MacCMS form.
        final parsed = episodesFromPlayString(node, flag);
        if (parsed.isNotEmpty) {
          episodes.addAll(parsed);
        } else {
          addOne('播放', node, flag);
        }
      }
    }

    walk(raw, playFrom.split(r'$$$').first.trim());
    return episodes;
  }

  /// Decode a Base64-JSON episode id (short-drama shape:
  /// `W3sibmFtZSI6...` = `[{"name":..,"url":..}]`) to its first
  /// play address. Returns '' for anything that is not exactly
  /// that shape, so opaque ids are never mangled: the raw id is
  /// what playerContent receives first, this is only the
  /// fallback when the spider returns no address.
  static String decodeEncodedEpisodeUrl(String id) {
    final trimmed = id.trim();
    if (trimmed.length < 16 ||
        !RegExp(r'^[A-Za-z0-9+/=_-]+$').hasMatch(trimmed)) {
      return '';
    }
    try {
      var normalized = trimmed.replaceAll('-', '+').replaceAll('_', '/');
      while (normalized.length % 4 != 0) {
        normalized += '=';
      }
      final text = utf8.decode(base64Decode(normalized)).trim();
      if (!text.startsWith('[') && !text.startsWith('{')) return '';
      final decoded = jsonDecode(text);
      String? pick(dynamic v) {
        if (v is Map) {
          for (final k in ['url', 'playUrl', 'play_url', 'link', 'src']) {
            final u = v[k]?.toString().trim() ?? '';
            if (u.startsWith('http')) return u;
          }
          for (final value in v.values) {
            final hit = pick(value);
            if (hit != null) return hit;
          }
        } else if (v is List) {
          for (final e in v) {
            final hit = pick(e);
            if (hit != null) return hit;
          }
        } else if (v is String && v.trim().startsWith('http')) {
          return v.trim();
        }
        return null;
      }

      return pick(decoded) ?? '';
    } catch (_) {
      return '';
    }
  }

  /// playerContent reply -> resolved (or parse-interface-bound)
  /// episode. `parse: 0` means [url] is a direct stream; `parse: 1`
  /// means it is a play page for a parse interface, so the episode
  /// stays needsResolve. Without a parse flag, direct-media URLs
  /// resolve and page-like URLs stay needsResolve.
  static Episode parsePlay(String text, Episode episode) {
    final trimmed = text.trim();
    if (trimmed.startsWith('http') && !trimmed.startsWith('{')) {
      // A few spiders return the bare stream URL.
      return _resolved(episode, trimmed, episode.headers, false);
    }
    final map = decodeMap(trimmed);
    var url = _s(map, ['url', 'playUrl', 'play_url', 'link', 'src']);
    if (url.isEmpty && map['urls'] is List) {
      for (final u in map['urls'] as List) {
        final m = _asMap(u);
        url = m == null ? u.toString() : _s(m, ['url', 'link']);
        if (url.isNotEmpty) break;
      }
    }
    if (url.isEmpty) {
      // Pan spiders explain themselves in msg （未配置网盘 Cookie /
      // 分享已失效 / 需转存…); swallowing it left only the generic
      // line and made every pan line look identically broken.
      final msg = _s(map, ['msg', 'message', 'error', 'tip']);
      throw Exception(
        msg.isEmpty ? 'spider 播放接口没有返回地址' : 'spider 播放接口没有返回地址：$msg',
      );
    }
    url = url.replaceAll(r'\/', '/');
    final (cleanUrl, suffixHeaders) = HeaderUtils.splitUrlSuffix(url);
    final headers = {
      ...episode.headers,
      ...suffixHeaders,
      ...HeaderUtils.parseBlob(map['header']),
      ...HeaderUtils.parseBlob(map['headers']),
    };
    final parse = _intOf(map['parse'] ?? map['jx'], -1);
    final needsResolve = switch (parse) {
      0 => false,
      1 => true,
      _ => !isDirectMedia(cleanUrl),
    };
    return _resolved(episode, cleanUrl, headers, needsResolve);
  }

  static Episode _resolved(
    Episode episode,
    String url,
    Map<String, String> headers,
    bool needsResolve,
  ) {
    // Still a share link -> keep pan marking; direct stream -> clear.
    final pan = PanShare.detect(url, flag: episode.flag);
    return Episode(
      name: episode.name,
      url: url,
      alternates: episode.alternates,
      headers: headers,
      flag: episode.flag,
      needsResolve: pan != null || needsResolve,
      panDriveId: pan?.driveId ?? '',
      panShareId: pan?.shareId ?? '',
      panCode: pan?.code ?? '',
    );
  }

  static Map<String, dynamic>? _asMap(dynamic v) =>
      v is Map ? v.map((k, val) => MapEntry(k.toString(), val)) : null;

  static String _s(Map<String, dynamic> m, List<String> keys) {
    for (final k in keys) {
      final v = m[k];
      if (v is String && v.trim().isNotEmpty) return v.trim();
      if (v is num) return v.toString();
    }
    return '';
  }

  static int _intOf(dynamic v, int fallback) =>
      v is num ? v.toInt() : int.tryParse(v?.toString() ?? '') ?? fallback;
}
