import 'dart:convert';

import 'package:flutter/foundation.dart' show compute;

import '../models.dart';
import '../parsers/header_utils.dart';
import '../parsers/html_dom.dart';
import '../parsers/json_catalog_parser.dart';
import '../parsers/xpath_engine.dart';
import 'drpy_engine.dart';
import 'maccms.dart';
import 'pan_share.dart';
import 'spider_jar.dart' show SessionCodeApprovals;

/// Site engines for type=3 sites that can be browsed without executing
/// a spider jar / JS rule:
///
/// - [SiteKind.remote]: remote spider protocol endpoint (CatVod/drpyS
///   path style, MacCMS-like query style, or POST-JSON action style;
///   the shape is auto-detected and cached).
/// - [SiteKind.xpath]: csp_XPath rule engine over a lightweight DOM.
/// - [SiteKind.drpy]: when Spider JS support is enabled and the
///   rule source approved (see [SiteEngine.drpyJsEnabled]), the rule
///   truly executes in the hidden WebView engine (drpy_engine.dart);
///   otherwise — and whenever execution fails — static field
///   extraction from the rule text (host/url/classes/headers) serves
///   the site via collect probing or generic XPath scraping.
/// - [SiteKind.collectProbe]: probe common MacCMS collect paths
///   behind the ext/api host and delegate to [MacCmsClient].
///
/// jar/unknown sites throw a readable error. JS rule code only
/// executes behind the opt-in gate below; nothing here bypasses
/// login/paywall/DRM.
class SiteEngine {
  /// drpy JS gate, synced from settings by app_state (parent wiring:
  /// set both fields wherever settings are applied, e.g. in
  /// `siteClient()` before [clientFor], and after the picker's
  /// one-tap confirmation persists `spiderJsEnabled: true` plus the
  /// rule's approval key). Defaults keep execution off.
  static bool drpyJsEnabled = false;
  static List<String> drpyJsApproved = const [];

  /// Test seam: replaces the platform WebView executor.
  static DrpyJsExecutor? drpyJsExecutorOverride;

  /// Approval identity for [site]'s rule source (rule URL, else
  /// site key). The picker stores this in `spiderJsApproved`.
  static String drpyApprovalKey(VodSite site) => drpyApprovalKeyOf(site);

  /// Gate state for the picker: `disabled`/`needsApproval` sites
  /// are hidden by the unavailable-site filter until the user
  /// confirms once (confirming enables + approves, like jars).
  static DrpyGateState drpyGate(VodSite site) => drpyGateState(
    site,
    enabled: drpyJsEnabled,
    approved: drpyJsApproved,
    sessionApproved: SessionCodeApprovals.drpyOnceKeys,
  );

  static final Map<String, DrpyRuleClient> _drpyClients = {};

  /// Drop cached drpy clients/sessions (settings toggle, approval
  /// revoked, tests). Next use re-fetches and re-initialises rules.
  static void resetDrpyClients() {
    for (final client in _drpyClients.values) {
      client.dispose();
    }
    _drpyClients.clear();
  }

  /// Release drpy WebView sessions + cached clients to free
  /// memory for sustained playback (v0.24). Screening used to
  /// leave up to 6 hidden WebViews resident through playback;
  /// rules re-initialise on next use. Callers delay this past
  /// episode resolve so an in-flight rule call is not killed.
  static Future<void> releaseDrpySessions() async {
    resetDrpyClients();
    await MethodChannelDrpyJsExecutor.instance.clearAll();
  }

  static SiteClient clientFor(
    VodSite site, {
    required SiteFetch fetch,
    SiteFetch? strictFetch,
  }) {
    switch (site.kind) {
      case SiteKind.maccmsJson:
      case SiteKind.maccmsXml:
        return _MacCmsSniffClient(site, fetch);
      case SiteKind.remote:
        if (!site.api.trim().startsWith('http')) {
          throw Exception('远程站点地址不是 http(s) URL：${site.api}');
        }
        return _RemoteClient(site, fetch);
      case SiteKind.xpath:
        return _XPathClient(site, fetch, strictFetch: strictFetch);
      case SiteKind.drpy:
        return _DrpyClient(site, fetch, strictFetch: strictFetch);
      case SiteKind.collectProbe:
        return _CollectProbeClient(site, fetch, strictFetch: strictFetch);
      case SiteKind.jar:
        throw Exception(site.unsupportedReason);
      case SiteKind.unknown:
        throw Exception(site.unsupportedReason);
    }
  }

  /// Probe common MacCMS collect paths derived from the site's
  /// ext/api; returns the site copy with probedApi/probedType set,
  /// or null when no endpoint answered like a collect API.
  /// Requests are sequential (rate-friendly); each relies on the
  /// fetch implementation's own timeout.
  static Future<VodSite?> probeCollect(
    VodSite site, {
    required SiteFetch fetch,
  }) async {
    final bases = await _collectBases(site, fetch);
    final tried = <String>{};
    for (final base in bases) {
      for (final candidate in _probeCandidates(base)) {
        if (!tried.add(candidate.uri.toString())) continue;
        try {
          final text = await fetch(
            candidate.uri,
            headers: JsonCatalogParser.siteRequestHeaders(site),
          );
          final type = _collectResponseType(text);
          if (type != null) {
            return site.copyWith(
              probedApi: candidate.endpoint,
              probedType: type,
            );
          }
        } catch (_) {
          // Not this path; keep probing.
        }
      }
    }
    return null;
  }
}

// ------------------------------------------------------------ helpers

String _readable(Object error) {
  var msg = error.toString();
  if (msg.startsWith('Exception: ')) msg = msg.substring(11);
  if (msg.startsWith('FormatException: ')) msg = msg.substring(17);
  return msg;
}

Future<String> _fetchText(
  SiteFetch fetch,
  Uri uri, {
  Map<String, String> headers = const {},
  String? body,
  String what = '站点',
}) async {
  try {
    return await fetch(uri, headers: headers, body: body);
  } catch (e) {
    throw Exception('请求$what失败：${_readable(e)}');
  }
}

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

Map<String, dynamic>? _asMap(dynamic value) =>
    value is Map ? value.map((k, v) => MapEntry(k.toString(), v)) : null;

/// JSON decode tolerant of comments (rule files in the wild carry
/// `//` and `/* */` comments) plus the usual dirty-JSON repairs.
dynamic _decodeRuleJson(String text) {
  return JsonCatalogParser.decodeTolerant(_stripJsonComments(text));
}

String _stripJsonComments(String text) {
  final buf = StringBuffer();
  var i = 0;
  String? quote;
  while (i < text.length) {
    final ch = text[i];
    if (quote != null) {
      buf.write(ch);
      if (ch == r'\' && i + 1 < text.length) {
        buf.write(text[i + 1]);
        i += 2;
        continue;
      }
      if (ch == quote) quote = null;
      i++;
      continue;
    }
    if (ch == '"') {
      quote = ch;
      buf.write(ch);
      i++;
    } else if (ch == '/' && i + 1 < text.length && text[i + 1] == '/') {
      while (i < text.length && text[i] != '\n') {
        i++;
      }
    } else if (ch == '/' && i + 1 < text.length && text[i + 1] == '*') {
      final end = text.indexOf('*/', i + 2);
      i = end < 0 ? text.length : end + 2;
    } else {
      buf.write(ch);
      i++;
    }
  }
  return buf.toString();
}

bool _isXPathRule(Map<String, dynamic> map) => map.keys.any(
  (k) =>
      k.startsWith('cate') ||
      k.startsWith('homeVod') ||
      k.startsWith('dt') ||
      k.startsWith('scVod') ||
      k == 'homeUrl' ||
      k == 'searchUrl',
);

String _absUrl(String base, String url) {
  final u = url.trim();
  if (u.isEmpty || u.startsWith('data:')) return u;
  if (u.startsWith('//')) {
    final scheme = Uri.tryParse(base)?.scheme ?? 'https';
    return '$scheme:$u';
  }
  if (u.startsWith('http://') || u.startsWith('https://')) return u;
  try {
    return Uri.parse(base).resolve(u).toString();
  } catch (_) {
    return u;
  }
}

/// Join a URL template onto a host without Uri.resolve, which would
/// percent-encode the {placeholder} braces.
String _joinTemplate(String host, String template) {
  final t = template.trim();
  if (t.startsWith('http://') || t.startsWith('https://')) return t;
  var h = host.trim();
  while (h.endsWith('/')) {
    h = h.substring(0, h.length - 1);
  }
  return t.startsWith('/') ? '$h$t' : '$h/$t';
}

bool _isDirectMedia(String url) => RegExp(
  r'\.(?:m3u8|mp4|flv|mkv|mpd|mov|webm)(?:\?|#|$)',
  caseSensitive: false,
).hasMatch(url.trim());

final _mediaUrlRe = RegExp(
  r'''https?://[^\s"'<>\\]+?\.(?:m3u8|mp4|flv|mkv|mpd)(?:\?[^\s"'<>\\]*)?''',
  caseSensitive: false,
);

/// Extract a direct media URL from a play page's HTML: MacCMS
/// `player_aaaa` JSON first, then embedded JSON `url` fields, then
/// any bare m3u8/mp4 link. Returns null when nothing direct is
/// present (the page likely needs a parse interface).
String? _extractMediaUrl(String html) {
  final text = html.replaceAll(r'\/', '/');

  final player = RegExp(
    r'player_(?:aaaa|data)\s*=\s*(\{.*?\})\s*;?\s*(?:</script>|$)',
    dotAll: true,
  ).firstMatch(text);
  if (player != null) {
    try {
      final map = _asMap(JsonCatalogParser.decodeTolerant(player.group(1)!));
      var url = _s(map ?? const {}, ['url', 'play_url', 'src']);
      final encrypt = _intOf(map?['encrypt'], 0);
      if (url.isNotEmpty && encrypt == 1) {
        url = Uri.decodeComponent(url);
      } else if (url.isNotEmpty && encrypt == 2) {
        try {
          url = utf8.decode(base64Decode(url));
        } catch (_) {
          // keep raw url
        }
      }
      if (url.startsWith('http')) return url;
    } catch (_) {
      // fall through to generic extraction
    }
  }

  String? firstOther;
  for (final m in RegExp(r'"url"\s*:\s*"([^"]+)"').allMatches(text)) {
    var url = m.group(1)!.replaceAll(r'\/', '/');
    if (url.contains('%3A') || url.contains('%2F')) {
      try {
        url = Uri.decodeComponent(url);
      } catch (_) {
        // keep raw
      }
    }
    if (!url.startsWith('http')) continue;
    if (_isDirectMedia(url)) return url;
    firstOther ??= url;
  }

  final bare = _mediaUrlRe.allMatches(text).map((m) => m.group(0)!).toList();
  if (bare.isNotEmpty) {
    return bare.firstWhere(
      (u) => u.toLowerCase().contains('.m3u8'),
      orElse: () => bare.first,
    );
  }
  // A JSON url that is not obviously a page may still be the stream
  // (extension-less CDN links); only trust it when it has no .html.
  if (firstOther != null && !firstOther.contains('.html')) return firstOther;
  return null;
}

// ------------------------------------------------------------- remote

enum _RemoteMode { path, query, post }

/// Remote spider protocol client. Three wire shapes are tried (the
/// first that answers with recognisable JSON is cached):
/// - path (CatVod/drpyS): `{api}/home`, `/category?tid=&pg=&extend=`,
///   `/detail?ids=`, `/search?wd=&pg=`, `/play?flag=&id=`
/// - query (MacCMS-like): `{api}?ac=list|detail&t=&pg=&ids=&wd=`,
///   play via `?ac=play&flag=&id=`
/// - POST JSON: `{action: home|category|detail|search|play, …}`
class _RemoteClient extends SiteClient {
  _RemoteClient(this.site, this.fetch);
  final VodSite site;
  final SiteFetch fetch;

  _RemoteMode? _mode;
  List<MacCmsCategory>? _cachedCategories;

  String get _base {
    var api = site.api.trim();
    while (api.endsWith('/')) {
      api = api.substring(0, api.length - 1);
    }
    return api;
  }

  Map<String, String> get _headers =>
      JsonCatalogParser.siteRequestHeaders(site);

  List<_RemoteMode> get _modeOrder {
    final preferred = _mode;
    final heuristic =
        _base.contains('provide/vod') || _base.toLowerCase().endsWith('.php')
        ? const [_RemoteMode.query, _RemoteMode.path, _RemoteMode.post]
        : const [_RemoteMode.path, _RemoteMode.query, _RemoteMode.post];
    if (preferred == null) return heuristic;
    return [preferred, ...heuristic.where((m) => m != preferred)];
  }

  Uri _pathUri(String path, Map<String, String> params) {
    final uri = Uri.parse('$_base$path');
    return params.isEmpty ? uri : uri.replace(queryParameters: params);
  }

  Uri _queryUri(Map<String, String> params) {
    final base = Uri.parse(_base);
    return base.replace(queryParameters: {...base.queryParameters, ...params});
  }

  /// Run one logical operation across wire shapes until one returns
  /// recognisable JSON. [request] builds (uri, body) per mode.
  Future<Map<String, dynamic>> _request(
    String what,
    (Uri, String?) Function(_RemoteMode mode) request,
  ) async {
    Object? lastError;
    for (final mode in _modeOrder) {
      final (uri, body) = request(mode);
      try {
        final text = await fetch(
          uri,
          headers: {
            ..._headers,
            if (body != null) 'Content-Type': 'application/json',
          },
          body: body,
        );
        // Large replies decode in a background isolate: sync
        // jsonDecode of a multi-MB detail froze the UI (ANR).
        final decoded = text.length > 20000
            ? await compute(JsonCatalogParser.decodeTolerant, text)
            : JsonCatalogParser.decodeTolerant(text);
        final map = _recognisable(decoded);
        if (map != null) {
          _mode = mode;
          return map;
        }
        lastError = Exception('响应不是预期的 JSON 数据');
      } catch (e) {
        lastError = e;
      }
    }
    throw Exception(
      '远程站点$what失败（已尝试路径/查询/POST 三种协议形态）：'
      '${_readable(lastError ?? '无响应')}',
    );
  }

  /// A response counts as recognisable when it is a JSON object (or
  /// bare list) carrying any of the usual spider keys, possibly
  /// nested under data/result.
  Map<String, dynamic>? _recognisable(dynamic decoded) {
    if (decoded is List) return {'list': decoded};
    final map = _asMap(decoded);
    if (map == null) return null;
    const keys = {
      'class',
      'type',
      'types',
      'categories',
      'list',
      'data',
      'result',
      'url',
      'playUrl',
      'vod_play_url',
      'vod_name',
      'code',
      'filters',
    };
    for (final nestedKey in ['data', 'result']) {
      final nested = _asMap(map[nestedKey]);
      if (nested != null && nested.keys.any(keys.contains)) {
        return {...map, ...nested};
      }
    }
    if (map.keys.any(keys.contains)) return map;
    return null;
  }

  @override
  Future<List<MacCmsCategory>> categories() async {
    if (_cachedCategories != null) return _cachedCategories!;
    final map = await _request(
      '分类',
      (mode) => switch (mode) {
        _RemoteMode.path => (_pathUri('/home', const {}), null),
        _RemoteMode.query => (_queryUri({'ac': 'list'}), null),
        _RemoteMode.post => (Uri.parse(_base), jsonEncode({'action': 'home'})),
      },
    );
    final cats = _categoriesFrom(map);
    _cachedCategories = cats;
    return cats;
  }

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) =>
      listFiltered(typeId: typeId, page: page);

  /// Content filter (v0.20) rides the protocol's own filter
  /// channel: CatVod path mode takes it as the `extend` JSON of
  /// /category (exactly what spider filters use), POST mode as an
  /// `extend` object, query mode as plain params. A filtered
  /// first page must hit /category even with no tid — /home has
  /// no filter channel. Sites that don't define these filter
  /// keys ignore them; the caller re-applies locally regardless.
  @override
  Future<MacCmsPage> listFiltered({
    String? typeId,
    int page = 1,
    Map<String, String>? filter,
  }) async {
    final tid = typeId ?? '';
    final extend = filter ?? const <String, String>{};
    final home = tid.isEmpty && page <= 1 && extend.isEmpty;
    final map = await _request(
      '列表',
      (mode) => switch (mode) {
        _RemoteMode.path =>
          home
              ? (_pathUri('/home', const {}), null)
              : (
                  _pathUri('/category', {
                    'tid': tid,
                    'pg': '$page',
                    'extend': jsonEncode(extend),
                  }),
                  null,
                ),
        _RemoteMode.query => (
          _queryUri({
            'ac': 'detail',
            if (tid.isNotEmpty) 't': tid,
            'pg': '$page',
            ...extend,
          }),
          null,
        ),
        _RemoteMode.post => (
          Uri.parse(_base),
          jsonEncode(
            home
                ? {'action': 'home'}
                : {
                    'action': 'category',
                    'tid': tid,
                    'pg': page,
                    'extend': extend,
                  },
          ),
        ),
      },
    );
    return _pageFrom(map, page);
  }

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) async {
    final map = await _request(
      '搜索',
      (mode) => switch (mode) {
        _RemoteMode.path => (
          _pathUri('/search', {'wd': keyword, 'pg': '$page'}),
          null,
        ),
        _RemoteMode.query => (
          _queryUri({'ac': 'detail', 'wd': keyword, 'pg': '$page'}),
          null,
        ),
        _RemoteMode.post => (
          Uri.parse(_base),
          jsonEncode({'action': 'search', 'wd': keyword, 'pg': page}),
        ),
      },
    );
    return _pageFrom(map, page);
  }

  /// ext value the detail endpoint may need (rule param / token):
  /// the ext object's own `ext` field, else a short plain-text ext.
  /// A rule-JSON or URL ext is not a detail parameter.
  String get _detailExt {
    final extJson = site.extJson;
    if (extJson != null) return extJson['ext']?.toString().trim() ?? '';
    final ext = site.ext.trim();
    if (ext.isEmpty || ext.startsWith('http') || ext.length > 1024) return '';
    return ext;
  }

  @override
  Future<MediaEntry> detail(MediaEntry entry) async {
    final id = entry.remoteId.isNotEmpty ? entry.remoteId : entry.url;
    if (id.isEmpty) {
      if (entry.episodes.isNotEmpty) return entry;
      throw Exception('该条目没有站点 id，无法加载详情');
    }
    final ext = _detailExt;
    final map = await _request(
      '详情',
      (mode) => switch (mode) {
        _RemoteMode.path => (
          _pathUri('/detail', {'ids': id, if (ext.isNotEmpty) 'ext': ext}),
          null,
        ),
        _RemoteMode.query => (
          _queryUri({
            'ac': 'detail',
            'ids': id,
            ...JsonCatalogParser.siteExtParams(site),
            if (ext.isNotEmpty) 'ext': ext,
          }),
          null,
        ),
        _RemoteMode.post => (
          Uri.parse(_base),
          jsonEncode({
            'action': 'detail',
            'ids': id,
            if (ext.isNotEmpty) 'ext': ext,
          }),
        ),
      },
    );
    final items = _itemsFrom(map);
    if (items.isEmpty) {
      // Parse/jx-type reply (v0.23): no list item, but parse/jx
      // flags/interface addresses plus a page address — build
      // lines for the parse/scrape chain instead of 没有详情.
      final parseEpisodes = JsonCatalogParser.parseTypeDetailEpisodes(
        map,
        baseUrl: _base,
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
              ? '站点返回的是解析型响应（parse/jx），但没有给出可播放的页面地址'
              : '站点没有返回该影片的详情',
        ),
      );
    }
    final full = items.first;
    var episodes = full.episodes.isNotEmpty ? full.episodes : entry.episodes;
    if (episodes.isEmpty) {
      episodes = JsonCatalogParser.parseTypeDetailEpisodes(
        map,
        baseUrl: _base,
        fallbackPageUrl: entry.url.startsWith('http')
            ? entry.url
            : (entry.remoteId.startsWith('http') ? entry.remoteId : ''),
      );
    }
    if (episodes.isEmpty) {
      throw Exception(JsonCatalogParser.noLineMessage(map));
    }
    return full.copyWith(
      episodes: episodes,
      poster: full.poster ?? entry.poster,
      description: full.description.isNotEmpty
          ? full.description
          : entry.description,
    );
  }

  @override
  Future<Episode> play(MediaEntry entry, Episode episode) async {
    if (!episode.needsResolve || _isDirectMedia(episode.url)) {
      return episode.copyResolved(episode.url, episode.headers);
    }
    // Site parse-interface line (v0.23): url is already
    // `interface + encoded page`; hand it to the caller's
    // scrape/parse chain instead of nesting it in /play.
    if (episode.flag == JsonCatalogParser.siteParseLineFlag) {
      return episode;
    }
    final map = await _request(
      '播放解析',
      (mode) => switch (mode) {
        _RemoteMode.path => (
          _pathUri('/play', {'flag': episode.flag, 'id': episode.url}),
          null,
        ),
        _RemoteMode.query => (
          _queryUri({'ac': 'play', 'flag': episode.flag, 'id': episode.url}),
          null,
        ),
        _RemoteMode.post => (
          Uri.parse(_base),
          jsonEncode({
            'action': 'play',
            'flag': episode.flag,
            'id': episode.url,
          }),
        ),
      },
    );
    var url = _s(map, ['url', 'playUrl', 'play_url', 'link', 'src']);
    if (url.isEmpty && map['urls'] is List) {
      for (final u in map['urls'] as List) {
        final m = _asMap(u);
        url = m == null ? u.toString() : _s(m, ['url', 'link']);
        if (url.isNotEmpty) break;
      }
    }
    if (url.isEmpty) throw Exception('站点播放接口没有返回地址');
    url = _absUrl(_base, url.replaceAll(r'\/', '/'));
    final headers = {
      ...episode.headers,
      ...HeaderUtils.parseBlob(map['header']),
      ...HeaderUtils.parseBlob(map['headers']),
    };
    final parse = _intOf(map['parse'] ?? map['jx'], -1);
    if (_isDirectMedia(url) || parse == 0) {
      return episode.copyResolved(url, headers);
    }
    // parse=1 (or a page-like URL): url is a play page. Try to pull
    // the direct stream out of it; if that fails hand the page back
    // still marked needsResolve so a parse interface can take over.
    if (url.startsWith('http')) {
      try {
        final html = await fetch(
          Uri.parse(url),
          headers: {..._headers, ...headers},
        );
        final media = _extractMediaUrl(html);
        if (media != null) {
          return episode.copyResolved(_absUrl(url, media), {
            'Referer': url,
            ...headers,
          });
        }
      } catch (_) {
        // fall through to needsResolve hand-back
      }
    }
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

  // ------------------------------------------------------- parsing

  List<MacCmsCategory> _categoriesFrom(Map<String, dynamic> map) {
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

  MacCmsPage _pageFrom(Map<String, dynamic> map, int requestedPage) {
    final cats = _categoriesFrom(map);
    if (cats.isNotEmpty) _cachedCategories ??= cats;
    final items = _itemsFrom(map);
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
      categories: cats,
    );
  }

  List<MediaEntry> _itemsFrom(Map<String, dynamic> map) {
    final classNames = {for (final c in _categoriesFrom(map)) c.id: c.name};
    dynamic raw;
    for (final key in ['list', 'data', 'result', 'vods', 'items']) {
      if (map[key] is List) {
        raw = map[key];
        break;
      }
    }
    // Detail responses sometimes carry the vod fields at top level.
    if (raw == null && _s(map, ['vod_name', 'name', 'title']).isNotEmpty) {
      raw = [map];
    }
    final items = <MediaEntry>[];
    if (raw is List) {
      for (final item in raw) {
        final m = _asMap(item);
        if (m == null) continue;
        try {
          final entry = _entryFrom(m, classNames);
          if (entry != null) items.add(entry);
        } catch (_) {
          // one malformed item never kills the page
        }
      }
    }
    return items;
  }

  MediaEntry? _entryFrom(
    Map<String, dynamic> item,
    Map<String, String> classNames,
  ) {
    final title = _s(item, ['vod_name', 'name', 'title']);
    if (title.isEmpty) return null;
    final vodId = _s(item, ['vod_id', 'id', 'vodId']);
    // Standard fields first, then the v0.21 full-field scan.
    final episodes = JsonCatalogParser.scanDetailEpisodes(
      item,
      existing: _episodesFrom(item),
      baseUrl: _base,
    );
    final poster = JsonCatalogParser.posterFromItem(item, baseUrl: _base);
    var group = _s(item, ['type_name', 'vod_class', 'class', 'category']);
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
    // Keep vod_area for the 地区 filter (see descriptionWithArea).
    description = descriptionWithArea(
      description,
      _s(item, ['vod_area', 'area']),
    );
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
    );
  }

  /// Episodes from vod_play_url (MacCMS string form, but episode ids
  /// may be opaque play ids rather than URLs — kept as-is with
  /// needsResolve) or structured play-list fields.
  List<Episode> _episodesFrom(Map<String, dynamic> item) {
    final episodes = _playEpisodesFrom(item);
    // Pan/download lines may live in down fields, alone or beside
    // the play lines; keep them instead of reporting 没有线路.
    final downUrl = _s(item, [
      'vod_down_url',
      'down_url',
      'vod_download_url',
      'download_url',
    ]);
    if (downUrl.isNotEmpty) {
      final downFrom = _s(item, ['vod_down_from', 'down_from']);
      final seen = {for (final e in episodes) e.url};
      for (final ep in _episodesFromPlayString(downUrl, downFrom)) {
        if (seen.add(ep.url)) {
          episodes.add(ep.flag.isNotEmpty ? ep : ep.copyWith(flag: '下载线路'));
        }
      }
    }
    return episodes;
  }

  List<Episode> _playEpisodesFrom(Map<String, dynamic> item) {
    final playUrl = _s(item, ['vod_play_url', 'play_url']);
    final playFrom = _s(item, ['vod_play_from', 'play_from']);
    if (playUrl.isNotEmpty) {
      return _episodesFromPlayString(playUrl, playFrom);
    }
    for (final key in [
      'vod_play_list',
      'play_list',
      'playList',
      'episodes',
      'urls',
      'sources',
    ]) {
      final raw = item[key];
      if (raw is! List || raw.isEmpty) continue;
      final episodes = <Episode>[];
      for (final node in raw) {
        final m = _asMap(node);
        if (m == null) continue;
        final flag = _s(m, ['from', 'flag', 'name', 'title', 'source']);
        final sub = m['urls'] ?? m['episodes'] ?? m['list'] ?? m['data'];
        if (sub is List) {
          for (final ep in sub) {
            final em = _asMap(ep);
            if (em != null) {
              final url = _s(em, ['url', 'link', 'id', 'href']);
              if (url.isEmpty) continue;
              episodes.add(
                _episode(_s(em, ['name', 'title', 'episode']), url, flag),
              );
            } else if (ep.toString().contains(r'$')) {
              episodes.addAll(_episodesFromPlayString(ep.toString(), flag));
            }
          }
        } else {
          final url = _s(m, ['url', 'link', 'href']);
          if (url.isNotEmpty) {
            episodes.add(
              _episode(
                _s(m, ['name', 'title', 'episode']),
                url,
                _s(m, ['from', 'flag', 'source']),
              ),
            );
          }
        }
      }
      if (episodes.isNotEmpty) return episodes;
    }
    return <Episode>[];
  }

  List<Episode> _episodesFromPlayString(String playUrl, String playFrom) {
    final flags = playFrom.split(r'$$$');
    final episodes = <Episode>[];
    final sources = playUrl.split(r'$$$');
    for (var i = 0; i < sources.length; i++) {
      final flag = i < flags.length ? flags[i].trim() : '';
      for (final part in sources[i].split('#')) {
        final seg = part.trim();
        if (seg.isEmpty) continue;
        // Fragment tail of the previous line (pan share links carry
        // `#/list/share`-style fragments), not a new episode.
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
        if (dollar > 0) {
          final name = seg.substring(0, dollar).trim();
          final url = seg.substring(dollar + 1).trim();
          if (url.isNotEmpty) episodes.add(_episode(name, url, flag));
        } else {
          episodes.add(_episode('播放', seg, flag));
        }
      }
    }
    return episodes;
  }

  Episode _episode(String name, String rawUrl, String flag) {
    final (url, headers) = HeaderUtils.splitUrlSuffix(rawUrl.trim());
    // Mark pan share lines (raw id/url kept: play() may expect the
    // exact value the site issued; PanShare.fromEpisode recovers
    // the share link from the stamped fields).
    return PanShare.markEpisode(
      Episode(
        name: name.isEmpty ? '播放' : name,
        url: url,
        headers: headers,
        flag: flag,
        needsResolve: !_isDirectMedia(url),
      ),
      flag: flag,
      contextText: rawUrl,
    );
  }
}

extension on Episode {
  Episode copyResolved(String url, Map<String, String> headers) {
    // A resolved direct stream is no longer a pan line; a resolved
    // value that is still a share link keeps its pan marking.
    final pan = PanShare.detect(url, flag: flag);
    return Episode(
      name: name,
      url: url,
      alternates: alternates,
      headers: headers,
      flag: flag,
      needsResolve: pan != null,
      panDriveId: pan?.driveId ?? '',
      panShareId: pan?.shareId ?? '',
      panCode: pan?.code ?? '',
    );
  }
}

// -------------------------------------------------------------- xpath

/// csp_XPath rule engine. The rule comes from ext (inline JSON or a
/// rule-JSON URL, comments tolerated). Field names follow the
/// mainstream FongMi XPath rule schema; `{cateId}` / `{catePg}` /
/// `{wd}` / `{playUrl}` / `{id}` placeholders are substituted and
/// relative URLs resolved against the page they were found on.
class _XPathClient extends SiteClient {
  _XPathClient(this.site, this.fetch, {this._ruleOverride, this.strictFetch});
  final VodSite site;
  final SiteFetch fetch;

  /// Strict-TLS fetch for the rule JSON itself (v0.28.36).
  final SiteFetch? strictFetch;
  final Map<String, dynamic>? _ruleOverride;

  Future<Map<String, dynamic>>? _ruleFuture;

  Future<Map<String, dynamic>> _rule() {
    if (_ruleOverride != null) return Future.value(_ruleOverride);
    return _ruleFuture ??= _loadRule();
  }

  Future<Map<String, dynamic>> _loadRule() async {
    final inline = site.extJson;
    if (inline != null) {
      if (_isXPathRule(inline)) return inline;
      final url = _s(inline, ['url', 'rule', 'ext']);
      if (url.startsWith('http')) return _fetchRule(url);
      throw Exception('XPath 规则 ext 不是有效的规则 JSON');
    }
    final ext = site.ext.trim();
    if (ext.startsWith('http')) return _fetchRule(ext);
    throw Exception('XPath 站点缺少规则（ext 为空）');
  }

  Future<Map<String, dynamic>> _fetchRule(String url) async {
    final text = await _fetchText(
      strictFetch ?? fetch,
      Uri.parse(url),
      headers: JsonCatalogParser.siteRequestHeaders(site),
      what: 'XPath 规则',
    );
    try {
      final decoded = _decodeRuleJson(text);
      final map = _asMap(decoded);
      if (map != null) return map;
    } catch (_) {
      // handled below
    }
    throw Exception('XPath 规则文件不是 JSON：$url');
  }

  String _field(Map<String, dynamic> rule, String key) =>
      rule[key]?.toString().trim() ?? '';

  Map<String, String> _headers(Map<String, dynamic> rule, {bool play = false}) {
    final ua = play && _field(rule, 'playUa').isNotEmpty
        ? _field(rule, 'playUa')
        : _field(rule, 'ua');
    // Site ext/config headers (UA/Cookie/Referer) plus any header
    // blob the rule itself declares; rule UA wins last.
    return {
      ...JsonCatalogParser.siteRequestHeaders(site),
      ...HeaderUtils.parseBlob(rule['header']),
      ...HeaderUtils.parseBlob(rule['headers']),
      if (ua.isNotEmpty) 'User-Agent': ua,
    };
  }

  String _homeUrl(Map<String, dynamic> rule) {
    final home = _field(rule, 'homeUrl');
    if (home.isNotEmpty) return home;
    // Derive from cateUrl / dtUrl host when homeUrl is absent.
    for (final key in ['cateUrl', 'dtUrl', 'searchUrl']) {
      final value = _field(rule, key);
      final uri = Uri.tryParse(value);
      if (uri != null && uri.hasScheme) return uri.origin;
    }
    return '';
  }

  Future<(HtmlElement, String)> _fetchPage(
    Map<String, dynamic> rule,
    String url, {
    bool play = false,
  }) async {
    final text = await _fetchText(
      fetch,
      Uri.parse(url),
      headers: _headers(rule, play: play),
      what: '站点页面',
    );
    return (parseHtml(text), url);
  }

  /// Evaluate a rule field inside [context]; when the result is an
  /// element, fall back to the attribute a human would mean
  /// (img src variants, a href) before using its text.
  String _value(
    Map<String, dynamic> rule,
    String key,
    HtmlNode context, {
    bool scoped = true,
  }) {
    final expr = _field(rule, key);
    if (expr.isEmpty) return '';
    final values = XPath.evaluate(expr, context, scoped: scoped);
    if (values.isEmpty) return '';
    final first = values.first;
    if (first is HtmlElement) {
      if (first.tag == 'img') {
        for (final attr in ['data-src', 'data-original', 'src']) {
          final v = first.attr(attr);
          if (v != null && v.trim().isNotEmpty) return v.trim();
        }
      }
      if (first.tag == 'a' && first.textContent.trim().isEmpty) {
        return first.attr('href')?.trim() ?? '';
      }
      return first.textContent.trim();
    }
    return first.toString().trim();
  }

  /// Regex extraction (`cateIdR` style): group 1 when present.
  String _regexExtract(String pattern, String value) {
    if (pattern.isEmpty || value.isEmpty) return value;
    try {
      final match = RegExp(pattern).firstMatch(value);
      if (match == null) return value;
      if (match.groupCount >= 1 && match.group(1) != null) {
        return match.group(1)!;
      }
      return match.group(0) ?? value;
    } catch (_) {
      return value;
    }
  }

  String _idValue(Map<String, dynamic> rule, String key, HtmlNode context) {
    final raw = _value(rule, key, context);
    return _regexExtract(_field(rule, '${key}R'), raw);
  }

  @override
  Future<List<MacCmsCategory>> categories() async {
    final rule = await _rule();
    final manual = _field(rule, 'cateManual');
    if (manual.isNotEmpty) {
      final cats = <MacCmsCategory>[];
      for (final part in manual.split('#')) {
        final seg = part.trim();
        if (seg.isEmpty) continue;
        final dollar = seg.indexOf(r'$');
        if (dollar > 0) {
          cats.add(
            MacCmsCategory(
              seg.substring(dollar + 1).trim(),
              seg.substring(0, dollar).trim(),
            ),
          );
        }
      }
      if (cats.isNotEmpty) return cats;
    }
    final home = _homeUrl(rule);
    if (home.isEmpty) throw Exception('XPath 规则缺少 homeUrl');
    final (doc, pageUrl) = await _fetchPage(rule, home);
    final nodeExpr = _field(rule, 'cateNode');
    if (nodeExpr.isEmpty) return const [];
    final cats = <MacCmsCategory>[];
    for (final node in XPath.elements(nodeExpr, doc)) {
      final name = _value(rule, 'cateName', node);
      var id = _idValue(rule, 'cateId', node);
      if (name.isEmpty || id.isEmpty) continue;
      // Keep path-like ids resolvable later via cateUrl substitution;
      // bare ids stay bare.
      if (id.contains('/') && !id.startsWith('http')) {
        id = _absUrl(pageUrl, id);
      }
      cats.add(MacCmsCategory(id, name));
    }
    return cats;
  }

  List<MediaEntry> _entriesFromNodes(
    Map<String, dynamic> rule,
    List<HtmlElement> nodes,
    String pageUrl, {
    required String prefix,
  }) {
    final entries = <MediaEntry>[];
    final seen = <String>{};
    for (final node in nodes) {
      final title = _value(rule, '${prefix}Name', node);
      if (title.isEmpty) continue;
      var id = _idValue(rule, '${prefix}Id', node);
      if (id.isEmpty) continue;
      var posterRaw = _value(rule, '${prefix}Img', node);
      if (posterRaw.isEmpty) posterRaw = _imgFallback(node);
      final poster = posterRaw.isEmpty
          ? ''
          : JsonCatalogParser.resolveSiteUrl(posterRaw, baseUrl: pageUrl);
      final mark = _value(rule, '${prefix}Mark', node);
      if (!seen.add('$id|$title')) continue;
      entries.add(
        MediaEntry(
          id: 'site|${site.key}|$id|$title',
          title: title,
          url: '',
          kind: MediaKind.vod,
          poster: poster.isEmpty ? null : poster,
          group: site.name,
          sourceId: site.sourceId,
          description: mark,
          remoteId: id,
          siteKey: site.key,
          siteName: site.name,
        ),
      );
    }
    return entries;
  }

  String _fillTemplate(
    String template,
    Map<String, String> values, {
    bool encodeWd = true,
  }) {
    var out = template;
    values.forEach((key, value) {
      final replacement = key == 'wd' && encodeWd
          ? Uri.encodeComponent(value)
          : value;
      out = out.replaceAll('{$key}', replacement);
    });
    return out;
  }

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) async {
    final rule = await _rule();
    final tid = typeId ?? '';
    if (tid.isEmpty) {
      final home = _homeUrl(rule);
      if (home.isEmpty) throw Exception('XPath 规则缺少 homeUrl');
      final (doc, pageUrl) = await _fetchPage(rule, home);
      final nodes = XPath.elements(_field(rule, 'homeVodNode'), doc);
      return MacCmsPage(
        items: _entriesFromNodes(rule, nodes, pageUrl, prefix: 'homeVod'),
        page: 1,
        pageCount: 1,
      );
    }
    final cateUrl = _field(rule, 'cateUrl');
    final String url;
    if (cateUrl.isNotEmpty) {
      url = _absUrl(
        _homeUrl(rule),
        _fillTemplate(cateUrl, {
          'cateId': tid,
          'catePg': '$page',
          'pg': '$page',
          'page': '$page',
          'tid': tid,
        }),
      );
    } else if (tid.startsWith('http')) {
      url = tid;
    } else {
      throw Exception('XPath 规则缺少 cateUrl，无法打开分类');
    }
    final (doc, pageUrl) = await _fetchPage(rule, url);
    var nodes = XPath.elements(_field(rule, 'cateVodNode'), doc);
    var prefix = 'cateVod';
    if (nodes.isEmpty && _field(rule, 'homeVodNode').isNotEmpty) {
      nodes = XPath.elements(_field(rule, 'homeVodNode'), doc);
      prefix = 'homeVod';
    }
    final items = _entriesFromNodes(rule, nodes, pageUrl, prefix: prefix);
    return MacCmsPage(
      items: items,
      page: page,
      pageCount: items.isEmpty ? page : page + 1,
    );
  }

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) async {
    final rule = await _rule();
    final searchUrl = _field(rule, 'searchUrl');
    if (searchUrl.isEmpty) throw Exception('该 XPath 规则不支持搜索');
    final url = _absUrl(
      _homeUrl(rule),
      _fillTemplate(searchUrl, {
        'wd': keyword,
        'catePg': '$page',
        'pg': '$page',
        'page': '$page',
      }),
    );
    final (doc, pageUrl) = await _fetchPage(rule, url);
    var nodes = XPath.elements(_field(rule, 'scVodNode'), doc);
    var prefix = 'scVod';
    if (nodes.isEmpty && _field(rule, 'cateVodNode').isNotEmpty) {
      nodes = XPath.elements(_field(rule, 'cateVodNode'), doc);
      prefix = 'cateVod';
    }
    if (nodes.isEmpty && _field(rule, 'homeVodNode').isNotEmpty) {
      nodes = XPath.elements(_field(rule, 'homeVodNode'), doc);
      prefix = 'homeVod';
    }
    final items = _entriesFromNodes(rule, nodes, pageUrl, prefix: prefix);
    return MacCmsPage(
      items: items,
      page: page,
      pageCount: items.isEmpty ? page : page + 1,
    );
  }

  /// Poster from the first usable `<img>` under [node] when the
  /// rule's Img field came back empty (lazy-load attrs included).
  String _imgFallback(HtmlNode node) {
    if (node is! HtmlElement) return '';
    final imgs = [
      if (node.tag == 'img') node,
      ...node.descendants.where((e) => e.tag == 'img'),
    ];
    for (final img in imgs) {
      for (final attr in const [
        'data-src',
        'data-original',
        'data-lazy-src',
        'src',
      ]) {
        final v = img.attr(attr)?.trim() ?? '';
        if (v.isNotEmpty && !v.startsWith('data:image/gif')) return v;
      }
    }
    return '';
  }

  /// v0.21: scan the whole detail page (anchor hrefs + text, which
  /// includes script-embedded JSON) for pan/media lines the rule's
  /// dtUrl selectors missed. When rule episodes already exist only
  /// pan lines are added, so page trailers/ads never join the list.
  List<Episode> _scanDoc(
    HtmlElement doc,
    String pageUrl,
    List<Episode> existing,
  ) {
    final buf = StringBuffer();
    for (final el in doc.descendants) {
      for (final attr in const ['href', 'src', 'data-url', 'data-href']) {
        final v = el.attr(attr)?.trim() ?? '';
        if (v.isNotEmpty) buf.writeln('<a href="$v">');
      }
      if (buf.length > 300000) break;
    }
    buf.write(doc.textContent);
    final scanned = JsonCatalogParser.scanDetailEpisodes(
      {'vod_content': buf.toString()},
      existing: existing,
      baseUrl: pageUrl,
    );
    if (existing.isEmpty) return scanned;
    return [
      ...existing,
      for (final ep in scanned.skip(existing.length))
        if (ep.isPanShare) ep,
    ];
  }

  @override
  Future<MediaEntry> detail(MediaEntry entry) async {
    final rule = await _rule();
    final dtUrl = _field(rule, 'dtUrl');
    final String url;
    if (entry.remoteId.startsWith('http') &&
        (dtUrl.isEmpty || dtUrl.contains('{'))) {
      url = entry.remoteId;
    } else if (dtUrl.isNotEmpty) {
      url = _absUrl(
        _homeUrl(rule),
        _fillTemplate(dtUrl, {
          'id': entry.remoteId,
          'vodId': entry.remoteId,
          'cateId': entry.remoteId,
        }),
      );
    } else if (entry.remoteId.isNotEmpty) {
      url = _absUrl(_homeUrl(rule), entry.remoteId);
    } else {
      throw Exception('该条目没有详情地址');
    }
    final (doc, pageUrl) = await _fetchPage(rule, url);
    final dtNodeExpr = _field(rule, 'dtNode');
    final dtNodes = dtNodeExpr.isEmpty
        ? const <HtmlElement>[]
        : XPath.elements(dtNodeExpr, doc);
    final HtmlNode scope = dtNodes.isEmpty ? doc : dtNodes.first;

    String field(String key) => _value(rule, key, scope);
    final title = field('dtName');
    var posterRaw = field('dtImg');
    if (posterRaw.isEmpty) {
      // og:image / twitter:image / first content img, in that order.
      for (final expr in const [
        "//meta[@property='og:image']/@content",
        "//meta[@name='twitter:image']/@content",
        "//meta[@property='og:image:url']/@content",
      ]) {
        final values = XPath.evaluate(expr, doc);
        if (values.isNotEmpty && values.first.toString().trim().isNotEmpty) {
          posterRaw = values.first.toString().trim();
          break;
        }
      }
    }
    if (posterRaw.isEmpty) posterRaw = _imgFallback(scope);
    final poster = posterRaw.isEmpty
        ? ''
        : JsonCatalogParser.resolveSiteUrl(posterRaw, baseUrl: pageUrl);
    final descParts = <String>[
      if (field('dtDesc').isNotEmpty) field('dtDesc'),
      if (field('dtActor').isNotEmpty) '主演：${field('dtActor')}',
      if (field('dtDirector').isNotEmpty) '导演：${field('dtDirector')}',
      if (field('dtArea').isNotEmpty) '地区：${field('dtArea')}',
    ];

    final episodes = _scanDoc(
      doc,
      pageUrl,
      _episodes(rule, doc, scope, pageUrl),
    );
    if (episodes.isEmpty) {
      throw Exception(
        JsonCatalogParser.noLineMessage({
          'dtName': title,
          'dtImg': posterRaw,
          'dtDesc': field('dtDesc'),
          'dtCate': field('dtCate'),
          'pageText': doc.textContent,
          'anchors': [
            for (final el in doc.descendants)
              if (el.tag == 'a') el.attr('href') ?? '',
          ],
        }, prefix: '详情页没有解析到播放线路（已扫描全页，未找到播放或网盘链接，规则可能已失效）'),
      );
    }
    return MediaEntry(
      id: entry.id,
      title: title.isEmpty ? entry.title : title,
      url: episodes.first.url,
      kind: MediaKind.vod,
      poster: poster.isEmpty ? entry.poster : poster,
      group: field('dtCate').isEmpty ? entry.group : field('dtCate'),
      sourceId: site.sourceId,
      description: descParts.isEmpty ? entry.description : descParts.join('\n'),
      year: field('dtYear').isEmpty ? entry.year : field('dtYear'),
      rating: entry.rating,
      episodes: episodes,
      remoteId: entry.remoteId,
      siteKey: site.key,
      siteName: site.name,
    );
  }

  List<Episode> _episodes(
    Map<String, dynamic> rule,
    HtmlElement doc,
    HtmlNode scope,
    String pageUrl,
  ) {
    final fromNodes = _field(rule, 'dtFromNode').isEmpty
        ? const <HtmlElement>[]
        : XPath.elements(_field(rule, 'dtFromNode'), doc);
    final flags = [
      for (final node in fromNodes) _value(rule, 'dtFromName', node),
    ];
    final containers = _field(rule, 'dtUrlNode').isEmpty
        ? const <HtmlElement>[]
        : XPath.elements(_field(rule, 'dtUrlNode'), doc);
    final subExpr = _field(rule, 'dtUrlSubNode');

    List<Episode> fromSubs(List<HtmlElement> subs, String flag) {
      final out = <Episode>[];
      for (final sub in subs) {
        var id = _idValue(rule, 'dtUrlId', sub);
        if (id.isEmpty && sub.tag == 'a') id = sub.attr('href')?.trim() ?? '';
        if (id.isEmpty) continue;
        var name = _value(rule, 'dtUrlName', sub);
        if (name.isEmpty) name = sub.textContent.trim();
        // Path/URL ids become absolute play-page URLs; bare ids stay
        // bare for the playUrl template to fill. Pan share links/ids
        // stay raw (absolutising a schemeless share host against the
        // detail page would corrupt it) and get pan marking.
        final isPan = PanShare.detect(id, flag: flag) != null;
        final resolved = isPan
            ? id
            : (id.contains('/') || id.startsWith('http'))
            ? _absUrl(pageUrl, id)
            : id;
        out.add(
          PanShare.markEpisode(
            Episode(
              name: name.isEmpty ? '播放' : name,
              url: resolved,
              flag: flag,
              needsResolve: !_isDirectMedia(resolved),
            ),
            flag: flag,
            contextText: id,
          ),
        );
      }
      return out;
    }

    final episodes = <Episode>[];
    if (containers.isNotEmpty) {
      for (var i = 0; i < containers.length; i++) {
        final flag = i < flags.length && flags[i].isNotEmpty
            ? flags[i]
            : '线路${i + 1}';
        final subs = subExpr.isEmpty
            ? XPath.elements('.//a', containers[i])
            : XPath.elements(subExpr, containers[i], scoped: true);
        episodes.addAll(fromSubs(subs, flag));
      }
    } else {
      final subs = subExpr.isEmpty
          ? const <HtmlElement>[]
          : XPath.elements(
              subExpr,
              scope,
              scoped: scope is! HtmlElement || !scope.isDocument,
            );
      episodes.addAll(fromSubs(subs, flags.isEmpty ? '' : flags.first));
    }
    return episodes;
  }

  @override
  Future<Episode> play(MediaEntry entry, Episode episode) async {
    final rule = await _rule();
    if (_isDirectMedia(episode.url)) {
      return episode.copyResolved(episode.url, episode.headers);
    }
    final playUrl = _field(rule, 'playUrl');
    final String pageUrl;
    if (playUrl.isEmpty || playUrl == '{playUrl}') {
      pageUrl = _absUrl(_homeUrl(rule), episode.url);
    } else if (episode.url.startsWith('http') &&
        playUrl.contains('{playUrl}') &&
        playUrl.replaceAll('{playUrl}', '').contains('http')) {
      // Episode already carries an absolute play-page URL; filling
      // the template would nest it inside another URL.
      pageUrl = episode.url;
    } else {
      pageUrl = _absUrl(
        _homeUrl(rule),
        _fillTemplate(playUrl, {'playUrl': episode.url}, encodeWd: false),
      );
    }
    if (!pageUrl.startsWith('http')) {
      throw Exception('播放页地址无效：$pageUrl');
    }
    final headers = {
      ..._headers(rule, play: true),
      'Referer': _homeUrl(rule).isNotEmpty ? _homeUrl(rule) : pageUrl,
    };
    final html = await _fetchText(
      fetch,
      Uri.parse(pageUrl),
      headers: headers,
      what: '播放页',
    );
    final media = _extractMediaUrl(html);
    if (media == null) {
      throw Exception('未能从播放页提取到直链，可能需要解析接口或该线路受限');
    }
    return episode.copyResolved(_absUrl(pageUrl, media), {
      ...episode.headers,
      if (headers['User-Agent'] != null) 'User-Agent': headers['User-Agent']!,
      'Referer': pageUrl,
    });
  }
}

// --------------------------------------------------------------- drpy

/// drpy client: true JS execution when the gate allows it, static
/// extraction otherwise. Execution failure (or an empty result
/// where content is required) falls back to the static path; when
/// both fail the error names the drpy stage that failed first.
class _DrpyClient extends SiteClient {
  _DrpyClient(this.site, this.fetch, {this.strictFetch});
  final VodSite site;
  final SiteFetch fetch;
  final SiteFetch? strictFetch;

  _StaticDrpyClient? _static;
  _StaticDrpyClient get _staticClient =>
      _static ??= _StaticDrpyClient(site, fetch, strictFetch: strictFetch);

  bool get _jsAllowed => SiteEngine.drpyGate(site) == DrpyGateState.approved;

  DrpyRuleClient get _jsClient => SiteEngine._drpyClients.putIfAbsent(
    '${site.key}|${drpyApprovalKeyOf(site)}',
    () => DrpyRuleClient(
      site,
      fetch: fetch,
      strictFetch: strictFetch,
      executor: SiteEngine.drpyJsExecutorOverride,
    ),
  );

  Future<T> _run<T>(
    String stage,
    Future<T> Function(SiteClient client) op, {
    bool Function(T result)? accept,
  }) async {
    if (!_jsAllowed) return op(_staticClient);
    try {
      final result = await op(_jsClient);
      if (accept == null || accept(result)) return result;
      throw Exception('drpy 执行返回为空（$stage 阶段）');
    } catch (e) {
      try {
        return await op(_staticClient);
      } catch (e2) {
        throw Exception(
          'drpy JS 执行失败（$stage 阶段）：${_readable(e)}；'
          '静态兜底也失败：${_readable(e2)}',
        );
      }
    }
  }

  @override
  Future<List<MacCmsCategory>> categories() => _run(
    '分类(home)',
    (c) => c.categories(),
    accept: (cats) => cats.isNotEmpty,
  );

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) =>
      listFiltered(typeId: typeId, page: page);

  @override
  Future<MacCmsPage> listFiltered({
    String? typeId,
    int page = 1,
    Map<String, String>? filter,
  }) => _run(
    '列表(category)',
    (c) => c.listFiltered(typeId: typeId, page: page, filter: filter),
    // An empty later page is a legitimate end-of-list; an empty
    // first page means the rule did not really work here.
    accept: (result) => result.items.isNotEmpty || page > 1,
  );

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) =>
      // Empty search results are legitimate; only failures fall back.
      _run('搜索(search)', (c) => c.search(keyword, page: page));

  @override
  Future<MediaEntry> detail(MediaEntry entry) => _run(
    '详情(detail)',
    (c) => c.detail(entry),
    accept: (result) => result.episodes.isNotEmpty,
  );

  @override
  Future<Episode> play(MediaEntry entry, Episode episode) =>
      // A needsResolve hand-back (parse=1) is a valid JS result:
      // the caller's scrape/parse fallback takes over from there.
      _run('播放(lazy)', (c) => c.play(entry, episode));
}

/// Static fallback: literal fields are read
/// statically from the rule text (host / url / searchUrl /
/// class_name / class_url / headers). When those point at a MacCMS
/// host, collect probing takes over; when they describe category
/// pages, a generic XPath scrape is synthesised; otherwise the site
/// is rejected with a readable reason.
class _StaticDrpyClient extends SiteClient {
  _StaticDrpyClient(this.site, this.fetch, {this.strictFetch});
  final VodSite site;
  final SiteFetch fetch;
  final SiteFetch? strictFetch;

  Future<SiteClient>? _innerFuture;

  Future<SiteClient> _inner() => _innerFuture ??= _resolve();

  String? get _ruleUrl {
    final extJson = site.extJson;
    if (extJson != null) {
      for (final key in ['js', 'url', 'rule']) {
        final value = _s(extJson, [key]);
        if (value.startsWith('http')) return value;
      }
      return null;
    }
    final ext = site.ext.trim();
    if (ext.startsWith('http')) return ext;
    final api = site.api.trim();
    // api is often the drpy engine itself with the rule in ext; only
    // fetch api when ext carries nothing usable.
    if (api.startsWith('http') && api.toLowerCase().endsWith('.js')) {
      return api;
    }
    return null;
  }

  Future<SiteClient> _resolve() async {
    final ruleUrl = _ruleUrl;
    if (ruleUrl == null) {
      throw Exception(
        '该 JS 规则需要执行脚本才能使用（开启 Spider JS 支持并确认该规则后可真执行）；'
        '静态兜底未找到可用字段，可尝试探测采集接口',
      );
    }
    final js = await _fetchText(
      strictFetch ?? fetch,
      Uri.parse(ruleUrl),
      headers: JsonCatalogParser.siteRequestHeaders(site),
      what: 'JS 规则',
    );
    final fields = _DrpyFields.extract(js);
    final host = fields.host;
    if (host == null || !host.startsWith('http')) {
      throw Exception(
        '该 JS 规则需要执行脚本才能使用（开启 Spider JS 支持并确认该规则后可真执行）；'
        '静态兜底未找到可用字段，可尝试探测采集接口',
      );
    }
    final headers = {
      ...JsonCatalogParser.siteRequestHeaders(site),
      ...fields.headers,
    };

    // 1) host (or host+url) is / hides a MacCMS collect API.
    final probeSite = VodSite(
      key: site.key,
      name: site.name,
      api: host,
      type: 3,
      sourceId: site.sourceId,
      headers: headers,
      ext: fields.url != null && fields.url!.contains('api.php')
          ? _absUrl(host, fields.url!)
          : host,
    );
    final probed = await SiteEngine.probeCollect(probeSite, fetch: fetch);
    if (probed != null) {
      final ruleHeaders = headers;
      return MacCmsClient(
        probed,
        siteFetch: (uri, {headers = const {}, body}) =>
            fetch(uri, headers: {...ruleHeaders, ...headers}, body: body),
      );
    }

    // 2) Category-page template -> generic XPath scrape.
    final urlTemplate = fields.url;
    if (urlTemplate != null &&
        (urlTemplate.contains('fyclass') || urlTemplate.contains('fypage'))) {
      return _XPathClient(
        site,
        fetch,
        ruleOverride: fields.toXPathRule(host),
        strictFetch: strictFetch,
      );
    }

    throw Exception(
      '该 JS 规则需要执行脚本才能使用（开启 Spider JS 支持并确认该规则后可真执行）；'
      '静态兜底未找到可用字段，可尝试探测采集接口',
    );
  }

  @override
  Future<List<MacCmsCategory>> categories() async =>
      (await _inner()).categories();

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) async =>
      (await _inner()).list(typeId: typeId, page: page);

  @override
  Future<MacCmsPage> listFiltered({
    String? typeId,
    int page = 1,
    Map<String, String>? filter,
  }) async =>
      (await _inner()).listFiltered(typeId: typeId, page: page, filter: filter);

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) async =>
      (await _inner()).search(keyword, page: page);

  @override
  Future<MediaEntry> detail(MediaEntry entry) async =>
      (await _inner()).detail(entry);

  @override
  Future<Episode> play(MediaEntry entry, Episode episode) async =>
      (await _inner()).play(entry, episode);
}

/// Literal fields statically extracted from a drpy rule. Regex only;
/// no JS is evaluated, so computed values simply won't be found.
class _DrpyFields {
  _DrpyFields({
    this.host,
    this.url,
    this.searchUrl,
    this.detailUrl,
    this.className,
    this.classUrl,
    this.headers = const {},
  });
  final String? host;
  final String? url;
  final String? searchUrl;
  final String? detailUrl;
  final String? className;
  final String? classUrl;
  final Map<String, String> headers;

  static _DrpyFields extract(String js) {
    // Prefer the `var rule = { … }` block when present so stray
    // literals elsewhere in the file don't win.
    var scope = js;
    final ruleAt = js.indexOf(RegExp(r'\brule\s*='));
    if (ruleAt >= 0) scope = js.substring(ruleAt);

    String? literal(String key) {
      final re = RegExp(
        '''(?:^|[,{\\s])$key\\s*:\\s*(['"`])((?:(?!\\1).)*)\\1''',
      );
      final value = re.firstMatch(scope)?.group(2)?.trim();
      if (value == null || value.isEmpty) return null;
      // Reject values that are clearly fragments of an expression.
      if (value.contains(r'${') || value.endsWith('+')) return null;
      return value;
    }

    var host = literal('host');
    if (host != null &&
        (!host.startsWith('http') || !host.contains('.') || host.length < 12)) {
      host = null;
    }
    final headers = <String, String>{};
    final headerBlock = RegExp(r'''headers\s*:\s*\{([^}]*)\}''')
        .firstMatch(scope)
        ?.group(1);
    if (headerBlock != null) {
      for (final m in RegExp(
        r'''['"]?([\w-]+)['"]?\s*:\s*(['"])((?:(?!\2).)*)\2''',
      ).allMatches(headerBlock)) {
        headers[HeaderUtils.canonicalName(m.group(1)!)] = m.group(3)!;
      }
    }
    return _DrpyFields(
      host: host,
      url: literal('url'),
      searchUrl: literal('searchUrl'),
      detailUrl: literal('detailUrl'),
      className: literal('class_name'),
      classUrl: literal('class_url'),
      headers: headers,
    );
  }

  /// Synthesise a generic XPath rule from drpy templates:
  /// `fyclass`→{cateId}, `fypage`→{catePg}, `**`→{wd}, `fyid`→{id}.
  Map<String, dynamic> toXPathRule(String host) {
    String convert(String template) => template
        .replaceAll('fyclass', '{cateId}')
        .replaceAll('fypage', '{catePg}')
        .replaceAll('fyid', '{id}')
        .replaceAll('**', '{wd}');
    final cateManual = () {
      final names = (className ?? '').split('&');
      final ids = (classUrl ?? '').split('&');
      if (names.length != ids.length || names.first.trim().isEmpty) {
        return '';
      }
      return [
        for (var i = 0; i < names.length; i++)
          '${names[i].trim()}\$${ids[i].trim()}',
      ].join('#');
    }();
    const vodNode =
        "//a[contains(@href,'voddetail') or contains(@href,'/detail/') "
        "or contains(@href,'/id/') or contains(@href,'vod/show')]"
        "[@title or ./img]";
    return {
      'homeUrl': host,
      if (headers['User-Agent'] != null) 'ua': headers['User-Agent'],
      if (cateManual.isNotEmpty) 'cateManual': cateManual,
      'cateUrl': _joinTemplate(host, convert(url ?? '')),
      'cateVodNode': vodNode,
      'cateVodName': '@title|./img/@alt|.',
      'cateVodId': '@href',
      'cateVodImg': './img/@data-src|./img/@data-original|./img/@src',
      'homeVodNode': vodNode,
      'homeVodName': '@title|./img/@alt|.',
      'homeVodId': '@href',
      'homeVodImg': './img/@data-src|./img/@data-original|./img/@src',
      'dtUrl': detailUrl != null
          ? _joinTemplate(host, convert(detailUrl!))
          : '{id}',
      'dtName': '//h1/text()|//title/text()',
      'dtImg':
          "//meta[@property='og:image']/@content|"
          "//img[contains(@class,'pic') or contains(@class,'cover')]/@src",
      'dtDesc': "//meta[@name='description']/@content",
      'dtUrlSubNode':
          "//a[contains(@href,'vodplay') or contains(@href,'/play/') "
          "or contains(@href,'play-')]",
      'dtUrlId': '@href',
      'dtUrlName': './text()|@title',
      if (searchUrl != null)
        'searchUrl': _joinTemplate(host, convert(searchUrl!)),
      'scVodNode': vodNode,
      'scVodName': '@title|./img/@alt|.',
      'scVodId': '@href',
      'scVodImg': './img/@data-src|./img/@data-original|./img/@src',
      'playUrl': '{playUrl}',
    };
  }
}

// ------------------------------------------------------- MacCMS sniff

/// MacCMS client with endpoint sniffing (v0.28.36): configs
/// frequently declare type 0/1 with the site homepage (or a
/// wrong path) as api instead of the collect endpoint, and
/// every call then parses HTML as JSON/XML and fails. On the
/// first failure whose shape says "not a collect reply", probe
/// the standard collect paths behind the api host once and
/// retry through the discovered endpoint. A genuine collect
/// reply (even an empty one) never triggers sniffing, and the
/// probe result is cached for the client's lifetime.
class _MacCmsSniffClient extends SiteClient {
  _MacCmsSniffClient(this.site, this.fetch)
    : _direct = MacCmsClient(site, siteFetch: fetch);
  final VodSite site;
  final SiteFetch fetch;
  final MacCmsClient _direct;
  Future<SiteClient?>? _sniffedFuture;
  bool _sniffTried = false;

  bool _looksLikeWrongEndpoint(Object e) {
    final msg = e.toString();
    return msg.contains('FormatException') ||
        msg.contains('不是有效的') ||
        msg.contains('返回异常') ||
        msg.contains('HTTP 404') ||
        msg.contains('没有返回') ||
        msg.contains('未返回');
  }

  Future<SiteClient?> _sniffed() {
    if (_sniffTried) return _sniffedFuture ?? Future.value(null);
    _sniffTried = true;
    // Already a collect-shaped endpoint: nothing to sniff.
    final api = (site.probedApi.isNotEmpty ? site.probedApi : site.api)
        .toLowerCase();
    if (api.contains('provide/vod') || api.contains('api.php')) {
      return _sniffedFuture = Future.value(null);
    }
    return _sniffedFuture = () async {
      final probed = await SiteEngine.probeCollect(site, fetch: fetch);
      return probed == null ? null : MacCmsClient(probed, siteFetch: fetch);
    }();
  }

  Future<T> _run<T>(Future<T> Function(SiteClient client) op) async {
    try {
      return await op(_direct);
    } catch (e) {
      if (!_looksLikeWrongEndpoint(e)) rethrow;
      final sniffed = await _sniffed();
      if (sniffed == null) rethrow;
      return op(sniffed);
    }
  }

  @override
  Future<List<MacCmsCategory>> categories() => _run((c) => c.categories());
  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) =>
      _run((c) => c.list(typeId: typeId, page: page));
  @override
  Future<MacCmsPage> listFiltered({
    String? typeId,
    int page = 1,
    Map<String, String>? filter,
  }) => _run((c) => c.listFiltered(typeId: typeId, page: page, filter: filter));
  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) =>
      _run((c) => c.search(keyword, page: page));
  @override
  Future<MediaEntry> detail(MediaEntry entry) => _run((c) => c.detail(entry));
  @override
  Future<Episode> play(MediaEntry entry, Episode episode) =>
      _run((c) => c.play(entry, episode));
}

// ------------------------------------------------------- collectProbe

class _CollectProbeClient extends SiteClient {
  _CollectProbeClient(this.site, this.fetch, {this.strictFetch});
  final VodSite site;
  final SiteFetch fetch;
  final SiteFetch? strictFetch;

  Future<SiteClient>? _innerFuture;

  Future<SiteClient> _inner() => _innerFuture ??= _resolve();

  Future<SiteClient> _resolve() async {
    // ext may be a rule JSON URL: XPath rules go to the XPath
    // engine, collect info goes to probing.
    final ext = site.ext.trim();
    if (ext.startsWith('http') &&
        (ext.toLowerCase().contains('.json') || site.extJson == null)) {
      try {
        final text = await (strictFetch ?? fetch)(
          Uri.parse(ext),
          headers: JsonCatalogParser.siteRequestHeaders(site),
        );
        final map = _asMap(_decodeRuleJson(text));
        if (map != null && _isXPathRule(map)) {
          return _XPathClient(
            site,
            fetch,
            ruleOverride: map,
            strictFetch: strictFetch,
          );
        }
        if (map == null && _collectResponseType(text) != null) {
          // ext itself is a collect endpoint.
          final probed = site.copyWith(
            probedApi: ext,
            probedType: _collectResponseType(text),
          );
          return MacCmsClient(probed, siteFetch: fetch);
        }
      } catch (_) {
        // Not fetchable / not JSON: fall through to probing.
      }
    }
    final probed = await SiteEngine.probeCollect(site, fetch: fetch);
    if (probed == null) {
      throw Exception('未探测到采集接口，该站点可能需要 jar 才能使用');
    }
    return MacCmsClient(probed, siteFetch: fetch);
  }

  @override
  Future<List<MacCmsCategory>> categories() async =>
      (await _inner()).categories();

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) async =>
      (await _inner()).list(typeId: typeId, page: page);

  @override
  Future<MacCmsPage> listFiltered({
    String? typeId,
    int page = 1,
    Map<String, String>? filter,
  }) async =>
      (await _inner()).listFiltered(typeId: typeId, page: page, filter: filter);

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) async =>
      (await _inner()).search(keyword, page: page);

  @override
  Future<MediaEntry> detail(MediaEntry entry) async =>
      (await _inner()).detail(entry);

  @override
  Future<Episode> play(MediaEntry entry, Episode episode) async =>
      (await _inner()).play(entry, episode);
}

/// Candidate base URLs for collect probing, from ext JSON fields,
/// an ext rule/info JSON document, ext itself, and api.
Future<List<String>> _collectBases(VodSite site, SiteFetch fetch) async {
  final bases = <String>[];
  void add(String? value) {
    final v = value?.trim() ?? '';
    if (v.startsWith('http') && !bases.contains(v)) bases.add(v);
  }

  void addFromMap(Map<String, dynamic>? map) {
    if (map == null) return;
    for (final key in [
      'url',
      'host',
      'api',
      'siteUrl',
      'site',
      'domain',
      'baseUrl',
    ]) {
      add(map[key]?.toString());
    }
  }

  addFromMap(site.extJson);
  final ext = site.ext.trim();
  if (ext.startsWith('http') && ext.toLowerCase().contains('.json')) {
    try {
      final text = await fetch(
        Uri.parse(ext),
        headers: JsonCatalogParser.siteRequestHeaders(site),
      );
      final map = _asMap(_decodeRuleJson(text));
      if (map != null && !_isXPathRule(map)) addFromMap(map);
    } catch (_) {
      // ignore: ext itself is still a candidate base below
    }
  }
  add(ext);
  add(site.api);
  return bases;
}

class _ProbeCandidate {
  const _ProbeCandidate(this.uri, this.endpoint);
  final Uri uri;

  /// Endpoint stored as probedApi (probe query stripped).
  final String endpoint;
}

const _probePaths = [
  '/api.php/provide/vod/',
  '/api.php/provide/vod/at/json/',
  '/api.php/provide/vod/at/xml/',
  '/inc/api.php',
  '/api.php/app/provide/vod/',
  '/api.php/app/vod/',
  '/provide/vod/',
];

List<_ProbeCandidate> _probeCandidates(String base) {
  final uri = Uri.tryParse(base);
  if (uri == null || !uri.hasScheme) return const [];
  final out = <_ProbeCandidate>[];

  void add(Uri endpoint) {
    final probe = endpoint.replace(
      queryParameters: {...endpoint.queryParameters, 'ac': 'list'},
    );
    final stored = endpoint.replace(
      queryParameters: {
        for (final e in endpoint.queryParameters.entries)
          if (e.key != 'ac') e.key: e.value,
      },
    );
    out.add(
      _ProbeCandidate(
        probe,
        stored.query.isEmpty
            ? stored.removeFragment().toString().replaceAll(RegExp(r'\?$'), '')
            : stored.toString(),
      ),
    );
  }

  final lower = base.toLowerCase();
  final looksLikeEndpoint =
      lower.contains('provide/vod') ||
      lower.contains('api.php') ||
      lower.contains('ac=list') ||
      lower.contains('ac=detail');
  if (looksLikeEndpoint) {
    add(uri);
    return out;
  }
  // Origin-rooted paths, plus paths under the base's own directory
  // (sites installed in a subfolder, e.g. https://host/cms/).
  final prefixes = <String>{''};
  final slash = uri.path.lastIndexOf('/');
  final dir = uri.path.endsWith('/')
      ? uri.path.substring(0, uri.path.length - 1)
      : (slash > 0 ? uri.path.substring(0, slash) : '');
  if (dir.isNotEmpty && dir != '/') prefixes.add(dir);
  for (final prefix in prefixes) {
    for (final path in _probePaths) {
      add(uri.replace(path: '$prefix$path', query: ''));
    }
  }
  return out;
}

/// 1 = JSON collect, 0 = XML collect, null = not a collect response.
int? _collectResponseType(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.contains('<rss') ||
      (trimmed.contains('<list') && trimmed.contains('<ty'))) {
    return 0;
  }
  try {
    final decoded = JsonCatalogParser.decodeTolerant(trimmed);
    final map = _asMap(decoded);
    if (map == null) return null;
    final hasClass = map['class'] is List && (map['class'] as List).isNotEmpty;
    final hasList = map['list'] is List;
    if (hasClass || hasList) return 1;
  } catch (_) {
    return null;
  }
  return null;
}
