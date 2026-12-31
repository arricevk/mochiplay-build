/// Core data models shared by every source adapter.
library;

import 'dart:convert';

enum MediaKind { vod, live }

// Tolerant JSON readers (v0.8 crash review): persisted/imported JSON
// with wrong types (int where String expected, etc.) must degrade to
// defaults, never throw a cast error on startup.
String _str(Map<String, dynamic> j, String k, [String d = '']) =>
    j[k]?.toString() ?? d;
String? _strOrNull(Map<String, dynamic> j, String k) => j[k]?.toString();
int _int(Map<String, dynamic> j, String k, [int d = 0]) =>
    j[k] is num ? (j[k] as num).toInt() : d;
bool _bool(Map<String, dynamic> j, String k, [bool d = false]) =>
    j[k] is bool ? j[k] as bool : d;
Map<String, String> _strMap(Object? v) => v is Map
    ? v.map((k, val) => MapEntry(k.toString(), val.toString()))
    : const {};

enum SourceType {
  auto,
  m3u,
  jsonCatalog,
  xmltv,
  asset,
  text,
  tvbox,
  xmlCatalog,
}

class Episode {
  const Episode({
    required this.name,
    required this.url,
    this.alternates = const [],
    this.headers = const {},
    this.flag = '',
    this.needsResolve = false,
    this.panDriveId = '',
    this.panShareId = '',
    this.panCode = '',
    this.panFileId = '',
  });
  final String name;
  final String url;

  /// Backup lines for the same episode; the player switches to these
  /// automatically when the primary line fails to open.
  final List<String> alternates;

  /// Per-episode anti-hotlink headers (e.g. `url|User-Agent=…` suffix
  /// in MacCMS vod_play_url); merged over the entry headers at play time.
  final Map<String, String> headers;

  /// Play-source flag/line name (remote/XPath sites pass it to play()).
  final String flag;

  /// True when [url] is a play-page id/URL that the site engine must
  /// resolve to a direct stream before opening (remote/XPath/drpy).
  /// Cloud-drive share lines are also marked: they must go through
  /// the pan-share resolve/login path, never straight to the player.
  final bool needsResolve;

  /// Cloud-drive share line markers (v0.20), set by PanShare.detect
  /// when this episode is a 网盘分享 instead of a direct stream.
  /// [panDriveId] aligns with `CloudKind.name` / `CloudAccount.id`
  /// in cloud_drives.dart: `aliyun|quark|pan115|tianyi|baidu|pan123|
  /// mobile139|xunlei`. Empty for ordinary lines.
  final String panDriveId;

  /// Share id extracted from the share link (or the bare id the site
  /// gave when [flag] named the drive). May be empty when only the
  /// drive could be identified from the link host.
  final String panShareId;

  /// 提取码/访问码 when the link or surrounding text carried one.
  final String panCode;

  /// File id inside the share when the line carried one (v0.28.33:
  /// Base64-JSON pan ids like {"a":"pan139","b":{...fileId}}), so
  /// host resolution picks that file instead of the largest video.
  final String panFileId;

  bool get isPanShare => panDriveId.isNotEmpty;

  List<String> get lines => [url, ...alternates.where((u) => u != url)];

  Episode copyWith({
    String? name,
    String? url,
    List<String>? alternates,
    Map<String, String>? headers,
    String? flag,
    bool? needsResolve,
    String? panDriveId,
    String? panShareId,
    String? panCode,
    String? panFileId,
  }) => Episode(
    name: name ?? this.name,
    url: url ?? this.url,
    alternates: alternates ?? this.alternates,
    headers: headers ?? this.headers,
    flag: flag ?? this.flag,
    needsResolve: needsResolve ?? this.needsResolve,
    panDriveId: panDriveId ?? this.panDriveId,
    panShareId: panShareId ?? this.panShareId,
    panCode: panCode ?? this.panCode,
    panFileId: panFileId ?? this.panFileId,
  );

  Map<String, dynamic> toJson() => {
    'name': name,
    'url': url,
    if (alternates.isNotEmpty) 'alternates': alternates,
    if (headers.isNotEmpty) 'headers': headers,
    if (flag.isNotEmpty) 'flag': flag,
    if (needsResolve) 'needsResolve': true,
    if (panDriveId.isNotEmpty) 'panDriveId': panDriveId,
    if (panShareId.isNotEmpty) 'panShareId': panShareId,
    if (panCode.isNotEmpty) 'panCode': panCode,
    if (panFileId.isNotEmpty) 'panFileId': panFileId,
  };
  factory Episode.fromJson(Map<String, dynamic> j) => Episode(
    name: _str(j, 'name', '播放'),
    url: _str(j, 'url'),
    alternates: j['alternates'] is List
        ? (j['alternates'] as List).map((e) => e.toString()).toList()
        : const [],
    headers: _strMap(j['headers']),
    flag: _str(j, 'flag'),
    needsResolve: _bool(j, 'needsResolve'),
    // Absent in pre-v0.20 persisted JSON: defaults keep old data valid.
    panDriveId: _str(j, 'panDriveId'),
    panShareId: _str(j, 'panShareId'),
    panCode: _str(j, 'panCode'),
    panFileId: _str(j, 'panFileId'),
  );
}

class MediaEntry {
  const MediaEntry({
    required this.id,
    required this.title,
    required this.url,
    this.kind = MediaKind.vod,
    this.poster,
    this.group = '未分组',
    this.sourceId = '',
    this.description = '',
    this.year = '',
    this.rating = '',
    this.remarks = '',
    this.area = '',
    this.language = '',
    this.director = '',
    this.actors = '',
    this.doubanRating = '',
    this.updatedAt = '',
    this.totalEpisodes = '',
    this.siteName = '',
    this.tvgId,
    this.headers = const {},
    this.episodes = const [],
    this.remoteId = '',
    this.siteKey = '',
    this.action = '',
  });

  final String id;
  final String title;

  /// Direct stream URL of the first/default episode.
  final String url;
  final MediaKind kind;
  final String? poster;
  final String group;
  final String sourceId;
  final String description;
  final String year;
  final String rating;

  /// Detail metadata (v0.28): MacCMS vod_remarks / vod_area /
  /// vod_lang / vod_director / vod_actor / vod_douban_score /
  /// vod_time / vod_total, kept as dedicated fields instead of
  /// being dropped or packed into [description], so the detail
  /// page can show the full picture. Empty = source didn't say.
  final String remarks;
  final String area;
  final String language;
  final String director;
  final String actors;

  /// 豆瓣 score only when the source labels it as such
  /// (vod_douban_score); [rating] stays the generic site score.
  final String doubanRating;

  /// Source update time (vod_time), as the site wrote it.
  final String updatedAt;

  /// Declared total episode count (vod_total), '' when unknown.
  final String totalEpisodes;

  /// Display name of the site this entry came from （来源站点）.
  final String siteName;

  /// XMLTV channel id used to attach EPG data (live entries).
  final String? tvgId;
  final Map<String, String> headers;
  final List<Episode> episodes;

  /// MacCMS vod_id for site entries whose episodes load lazily via detail.
  final String remoteId;

  /// VodSite.key this entry came from ('' for plain subscriptions).
  final String siteKey;

  /// Spider action string (TVBox Vod `action`/`vod_action`): a
  /// non-empty value marks a 配置中心-style card — tapping it calls
  /// spider.action(action) instead of opening detail/playback.
  /// Kept verbatim; the spider owns its encoding.
  final String action;

  bool get isLive => kind == MediaKind.live;

  bool get isAction => action.trim().isNotEmpty;

  List<Episode> get playableEpisodes =>
      episodes.isNotEmpty ? episodes : [Episode(name: '播放', url: url)];

  /// True only when a real address/id exists. playableEpisodes is
  /// NEVER empty (it synthesises Episode(url: url) even when url
  /// is ''), so emptiness checks on it silently short-circuit
  /// detail resolution — v0.28.43/44 regression: every catalog
  /// card opened the player with an empty address and nothing
  /// played. Use this for any "has lines?" decision.
  bool get hasPlayableAddress =>
      url.trim().isNotEmpty ||
      episodes.any((e) =>
          e.url.trim().isNotEmpty ||
          e.alternates.any((u) => u.trim().isNotEmpty));

  MediaEntry copyWith({
    String? id,
    String? title,
    String? url,
    MediaKind? kind,
    String? group,
    String? sourceId,
    List<Episode>? episodes,
    String? poster,
    String? description,
    String? year,
    String? rating,
    String? remarks,
    String? area,
    String? language,
    String? director,
    String? actors,
    String? doubanRating,
    String? updatedAt,
    String? totalEpisodes,
    String? siteName,
    Map<String, String>? headers,
    String? action,
  }) => MediaEntry(
    id: id ?? this.id,
    title: title ?? this.title,
    url: url ?? this.url,
    kind: kind ?? this.kind,
    poster: poster ?? this.poster,
    group: group ?? this.group,
    sourceId: sourceId ?? this.sourceId,
    description: description ?? this.description,
    year: year ?? this.year,
    rating: rating ?? this.rating,
    remarks: remarks ?? this.remarks,
    area: area ?? this.area,
    language: language ?? this.language,
    director: director ?? this.director,
    actors: actors ?? this.actors,
    doubanRating: doubanRating ?? this.doubanRating,
    updatedAt: updatedAt ?? this.updatedAt,
    totalEpisodes: totalEpisodes ?? this.totalEpisodes,
    siteName: siteName ?? this.siteName,
    tvgId: tvgId,
    headers: headers ?? this.headers,
    episodes: episodes ?? this.episodes,
    remoteId: remoteId,
    siteKey: siteKey,
    action: action ?? this.action,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'url': url,
    'kind': kind.name,
    'poster': poster,
    'group': group,
    'sourceId': sourceId,
    'description': description,
    'year': year,
    'rating': rating,
    'remarks': remarks,
    'area': area,
    'language': language,
    'director': director,
    'actors': actors,
    'doubanRating': doubanRating,
    'updatedAt': updatedAt,
    'totalEpisodes': totalEpisodes,
    'siteName': siteName,
    'tvgId': tvgId,
    'headers': headers,
    'episodes': episodes.map((e) => e.toJson()).toList(),
    'remoteId': remoteId,
    'siteKey': siteKey,
    if (action.isNotEmpty) 'action': action,
  };

  factory MediaEntry.fromJson(Map<String, dynamic> j) => MediaEntry(
    id: _str(j, 'id'),
    title: _str(j, 'title', '未命名'),
    url: _str(j, 'url'),
    kind: j['kind'] == 'live' ? MediaKind.live : MediaKind.vod,
    poster: _strOrNull(j, 'poster'),
    group: _str(j, 'group', '未分组'),
    sourceId: _str(j, 'sourceId'),
    description: _str(j, 'description'),
    year: _str(j, 'year'),
    rating: _str(j, 'rating'),
    remarks: _str(j, 'remarks'),
    area: _str(j, 'area'),
    language: _str(j, 'language'),
    director: _str(j, 'director'),
    actors: _str(j, 'actors'),
    doubanRating: _str(j, 'doubanRating'),
    updatedAt: _str(j, 'updatedAt'),
    totalEpisodes: _str(j, 'totalEpisodes'),
    siteName: _str(j, 'siteName'),
    tvgId: _strOrNull(j, 'tvgId'),
    headers: _strMap(j['headers']),
    episodes: j['episodes'] is List
        ? (j['episodes'] as List)
              .whereType<Map>()
              .map((e) => Episode.fromJson(e.cast<String, dynamic>()))
              .toList()
        : const [],
    remoteId: _str(j, 'remoteId'),
    siteKey: _str(j, 'siteKey'),
    // Spider list items spell it `action` or `vod_action`; the
    // persisted form is `action`. Absent in old JSON: '' default.
    action: _str(j, 'action').isNotEmpty
        ? _str(j, 'action')
        : _str(j, 'vod_action'),
  );
}

/// How a TVBox site is browsed. [SiteKind.jar] executes the config's
/// spider jar, only after explicit user opt-in + per-jar approval.
enum SiteKind {
  maccmsJson, // type=1 collection API
  maccmsXml, // type=0 collection API
  remote, // type=3 with http(s) api: remote spider protocol endpoint
  xpath, // csp_XPath* with ext rules (URL or inline JSON)
  drpy, // drpy JS rule: static fields only, JS never executed
  collectProbe, // ext points at a site/collect host: probe MacCMS paths
  jar, // pure csp_xxx jar class, no usable ext: never executed
  unknown,
}

/// A TVBox `sites` entry. type=1 = MacCMS JSON采集 API, type=0 = MacCMS
/// XML采集 API. type=3 is classified by [kind]: remote-protocol, XPath
/// rules, drpy static fields and collect-probe sites are browsable
/// without running code; pure jar sites stay disabled.
class VodSite {
  const VodSite({
    required this.key,
    required this.name,
    required this.api,
    required this.type,
    this.sourceId = '',
    this.headers = const {},
    this.ext = '',
    this.searchable = true,
    this.quickSearch = true,
    this.changeable = 1,
    this.filterable = true,
    this.categories = const [],
    this.probedApi = '',
    this.probedType = -1,
    this.jarUrl = '',
    this.jarMd5 = '',
    this.vipFlags = const [],
  });
  final String key;
  final String name;
  final String api;
  final int type;
  final String sourceId;

  /// Site-level headers from the TVBox config (`header`/`ua` fields),
  /// sent on collection-API requests.
  final Map<String, String> headers;

  /// Raw TVBox `ext` (URL, inline JSON string, or plain text).
  final String ext;
  final bool searchable;

  /// TVBox `quickSearch`: whether the site joins the quick
  /// (aggregate) search channel. Upstream default is 1 — a site
  /// that does not declare it IS quick-searchable; only an
  /// explicit 0 (drpy templates ship that) opts out. Ordinary
  /// per-site search is unaffected either way.
  final bool quickSearch;

  /// TVBox `changeable` tri-state (换源， v0.28.13): 0 = config
  /// locks the site out of source-switching permanently (the
  /// Wex 配置中心 and other non-content pseudo-sites ship
  /// `changeable:0` — never an auto-switch/fallback target,
  /// never the persisted default, never in aggregate search;
  /// manual entry still opens it), 1 = switchable (default),
  /// 2 = the user closed switching for this site; 2 is a
  /// runtime state persisted with the site and merged back
  /// over a reloaded config whose value is 1, while a config
  /// value of 0 overrides the user state. Configs normally
  /// only write 0/1.
  final int changeable;
  final bool filterable;

  /// Currently switchable-to (auto 换源/fallback/aggregate
  /// targets). v0.28.47 correction: real configs (王二小 99站）
  /// ship changeable:0 on 96 sites including nearly every
  /// content site — 0 is the ecosystem default, not a lock.
  /// Excluding it left aggregate search with 1 site （搜云初令
  /// 1/1 找到0部）. Pseudo-sites are already excluded by
  /// searchable:0 / isNonContentSite. Only the user's own
  /// close (2) excludes a site now.
  bool get isChangeable => changeable != 2;

  /// Config-locked (`changeable:0`): UI must not offer to
  /// re-enable switching, and the site must not become the
  /// persisted default site.
  bool get changeableLocked => changeable == 0;

  /// Normalise a raw config/persisted `changeable` value
  /// (0/1/2, bool, or numeric string) to the tri-state.
  /// Anything unrecognised degrades to 1 (switchable), the
  /// upstream default.
  static int normalizeChangeable(dynamic raw) {
    if (raw == null) return 1;
    if (raw is bool) return raw ? 1 : 0;
    final v = raw is num ? raw.toInt() : int.tryParse(raw.toString().trim());
    return (v == 0 || v == 2) ? v! : 1;
  }

  /// Merge the persisted user state into a freshly parsed
  /// site list (config reload): a previous `changeable:2`
  /// (user closed) survives when the new config says 1; a
  /// new config `changeable:0` lock wins over the user
  /// state; sites are matched by [key]. Sites with no
  /// previous counterpart keep their parsed value.
  static List<VodSite> mergeUserChangeable(
    List<VodSite> fresh,
    List<VodSite> previous,
  ) {
    if (previous.isEmpty) return fresh;
    final prevByKey = <String, VodSite>{};
    for (final s in previous) {
      prevByKey.putIfAbsent(s.key, () => s);
    }
    return [
      for (final s in fresh)
        if (s.changeable == 1 && prevByKey[s.key]?.changeable == 2)
          s.copyWith(changeable: 2)
        else
          s,
    ];
  }

  /// Config-declared category whitelist (`categories` field); empty = all.
  final List<String> categories;

  /// MacCMS endpoint discovered by 尝试探测 (persisted with the site).
  final String probedApi;
  final int probedType; // 0 xml / 1 json / -1 none

  /// Spider jar declared by the user's own config (`spider` field,
  /// site-level `jar` overrides). Only loaded when the user enabled
  /// Spider jar support and approved this exact jar (see settings).
  final String jarUrl;
  final String jarMd5;

  /// Config-level `flags` (+ site `flag`) for spider
  /// playerContent vipFlags (v0.27): mainstream players pass
  /// these; flag-gated spiders decide direct-vs-parse by them.
  final List<String> vipFlags;

  /// Stable content fingerprint for persisted screening verdicts
  /// (v0.16): source + site identity + everything that decides how
  /// the site behaves. A verdict recorded for this fingerprint
  /// survives restarts indefinitely; when the source updates and
  /// the site's api/ext/jar changes, the fingerprint changes and
  /// the old verdict no longer applies (site reads as 待测 until
  /// the next manual 梳理）. FNV-1a 64-bit, hex.
  /// v0.28.36: fingerprint memoised per instance (Expando keeps
  /// the const constructor). healthOf() runs inside sort
  /// comparators, so the uncached getter re-hashed the whole
  /// ext (often KBs of JSON) O(n log n) times per picker build.
  static final _fingerprintCache = Expando<String>('vodSiteFingerprint');

  String get fingerprint {
    final cached = _fingerprintCache[this];
    if (cached != null) return cached;
    final raw =
        '$sourceId\u0000$key\u0000$api\u0000$type\u0000$ext'
        '\u0000$jarUrl\u0000$jarMd5\u0000$probedApi\u0000$probedType';
    var h1 = 0x811c9dc5;
    var h2 = 0x01000193;
    for (final unit in raw.codeUnits) {
      h1 = ((h1 ^ (unit & 0xff)) * 0x01000193) & 0xffffffff;
      h2 = ((h2 ^ ((unit >> 8) & 0xff)) * 0x85ebca6b) & 0xffffffff;
      h2 = ((h2 ^ (unit & 0xff)) * 0xc2b2ae35) & 0xffffffff;
    }
    final value =
        'fp:${h1.toRadixString(16).padLeft(8, '0')}'
        '${h2.toRadixString(16).padLeft(8, '0')}';
    _fingerprintCache[this] = value;
    return value;
  }

  /// Approval identity for the jar: its declared md5 when present,
  /// else the URL. A changed md5 therefore needs fresh approval.
  String get jarApprovalKey =>
      jarMd5.isNotEmpty ? 'md5:$jarMd5' : 'url:$jarUrl';

  SiteKind get kind {
    if (probedApi.isNotEmpty) {
      return probedType == 0 ? SiteKind.maccmsXml : SiteKind.maccmsJson;
    }
    final a = api.trim();
    final lower = a.toLowerCase();
    // Relative collect APIs (api.php/… without scheme/host) are
    // still MacCMS; the parser resolves them against the config
    // URL when it can (v0.26 — previously unknown/格式不支持）.
    if (type == 1 && a.isNotEmpty) return SiteKind.maccmsJson;
    if (type == 0 && a.isNotEmpty) return SiteKind.maccmsXml;
    if (type != 3 && type != 4) return SiteKind.unknown;
    // type3 + collect-shaped http api stays remote: the remote
    // engine already speaks the MacCMS query protocol (v0.13).
    // type 3/4 from here.
    if (lower.contains('drpy') || lower.endsWith('.js')) {
      return SiteKind.drpy;
    }
    if (a.startsWith('http')) {
      if (lower.endsWith('.jar')) return SiteKind.jar;
      return SiteKind.remote;
    }
    var extTrim = ext.trim();
    // ext shipped base64-encoded (decodes to a rule URL / JSON).
    if (extTrim.isNotEmpty &&
        !extTrim.startsWith('{') &&
        !extTrim.startsWith('http')) {
      final decoded = _tryBase64Text(extTrim);
      if (decoded != null &&
          (decoded.startsWith('http') || decoded.startsWith('{'))) {
        extTrim = decoded;
      }
    }
    final extJson = _extJson(extTrim);
    if (lower.contains('xpath') ||
        lower.contains('xbiubiu') ||
        lower.contains('xyq') ||
        lower.contains('hiker')) {
      return extTrim.isEmpty ? SiteKind.jar : SiteKind.xpath;
    }
    if (extJson != null) {
      if (extJson.keys.any(
        (k) =>
            k.startsWith('cate') ||
            k.startsWith('homeVod') ||
            k.startsWith('dt') ||
            k == 'homeUrl' ||
            k == 'searchUrl',
      )) {
        return SiteKind.xpath;
      }
      if (extJson.containsKey('js') ||
          (extJson['url']?.toString().endsWith('.js') ?? false)) {
        return SiteKind.drpy;
      }
      if ([
        'url',
        'host',
        'api',
        'siteUrl',
        'site',
        'domain',
        'baseUrl',
      ].any((k) => (extJson[k]?.toString() ?? '').startsWith('http'))) {
        return SiteKind.collectProbe;
      }
      return SiteKind.jar;
    }
    if (extTrim.startsWith('http')) {
      final el = extTrim.toLowerCase();
      if (el.endsWith('.js')) return SiteKind.drpy;
      // Rule JSON URL vs site homepage: probe engine decides by content.
      return SiteKind.collectProbe;
    }
    // Relative rule paths (resolved against the config URL at
    // parse time when possible; kind is still recognisable).
    final el = extTrim.toLowerCase();
    if (el.endsWith('.js')) return SiteKind.drpy;
    if (el.endsWith('.json')) return SiteKind.collectProbe;
    if (a.isEmpty && extTrim.isEmpty) return SiteKind.unknown;
    return SiteKind.jar;
  }

  static String? _tryBase64Text(String raw) {
    final compact = raw.replaceAll(RegExp(r'\s'), '');
    if (compact.length < 16 || compact.length % 4 != 0) return null;
    if (!RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(compact)) return null;
    try {
      return utf8.decode(base64Decode(compact)).trim();
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic>? _extJson(String ext) {
    if (!ext.startsWith('{')) return null;
    try {
      final d = jsonDecode(ext);
      return d is Map ? d.cast<String, dynamic>() : null;
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic>? get extJson => _extJson(ext.trim());

  /// Browsable without jar execution.
  bool get supported => kind != SiteKind.jar && kind != SiteKind.unknown;

  /// Browsable given the user's Spider jar setting. Jar sites also
  /// need per-jar approval, checked by the caller via [jarApprovalKey].
  bool supportedWhen({required bool jarEnabled}) =>
      supported || (jarEnabled && kind == SiteKind.jar && jarUrl.isNotEmpty);

  String get kindLabel => switch (kind) {
    SiteKind.maccmsJson => '采集',
    SiteKind.maccmsXml => '采集XML',
    SiteKind.remote => '远程',
    SiteKind.xpath => 'XPath',
    SiteKind.drpy => 'JS规则',
    SiteKind.collectProbe => '探测',
    SiteKind.jar => 'jar',
    SiteKind.unknown => '未知',
  };

  String get unsupportedReason => switch (kind) {
    SiteKind.jar => 'spider jar 站点：在设置开启「Spider jar 支持」后可用；也可尝试探测采集接口',
    _ => '不支持的站点类型 type=$type',
  };

  VodSite copyWith({
    String? probedApi,
    int? probedType,
    String? jarUrl,
    String? jarMd5,
    List<String>? vipFlags,
    int? changeable,
  }) => VodSite(
    key: key,
    name: name,
    api: api,
    type: type,
    sourceId: sourceId,
    headers: headers,
    ext: ext,
    searchable: searchable,
    quickSearch: quickSearch,
    changeable: changeable ?? this.changeable,
    filterable: filterable,
    categories: categories,
    probedApi: probedApi ?? this.probedApi,
    probedType: probedType ?? this.probedType,
    jarUrl: jarUrl ?? this.jarUrl,
    jarMd5: jarMd5 ?? this.jarMd5,
    vipFlags: vipFlags ?? this.vipFlags,
  );

  Map<String, dynamic> toJson() => {
    'key': key,
    'name': name,
    'api': api,
    'type': type,
    'sourceId': sourceId,
    if (headers.isNotEmpty) 'headers': headers,
    if (ext.isNotEmpty) 'ext': ext,
    'searchable': searchable,
    'quickSearch': quickSearch,
    // Tri-state persisted verbatim so a user-closed 2
    // survives restarts and merges over config reloads.
    'changeable': changeable,
    'filterable': filterable,
    if (categories.isNotEmpty) 'categories': categories,
    if (probedApi.isNotEmpty) 'probedApi': probedApi,
    if (probedType >= 0) 'probedType': probedType,
    if (jarUrl.isNotEmpty) 'jarUrl': jarUrl,
    if (jarMd5.isNotEmpty) 'jarMd5': jarMd5,
    if (vipFlags.isNotEmpty) 'vipFlags': vipFlags,
  };
  factory VodSite.fromJson(Map<String, dynamic> j) => VodSite(
    key: j['key']?.toString() ?? '',
    name: j['name']?.toString() ?? '未命名站点',
    api: j['api']?.toString() ?? '',
    type: (j['type'] as num?)?.toInt() ?? 3,
    sourceId: j['sourceId']?.toString() ?? '',
    headers: _strMap(j['headers']),
    ext: j['ext']?.toString() ?? '',
    searchable: j['searchable'] == null
        ? true
        : (j['searchable'] == true || j['searchable'] == 1),
    // Missing quickSearch defaults to 1 (upstream); only an
    // explicit false/0 opts out.
    quickSearch: j['quickSearch'] == null
        ? true
        : (j['quickSearch'] == true || j['quickSearch'] == 1),
    changeable: normalizeChangeable(j['changeable']),
    filterable: j['filterable'] == null
        ? true
        : (j['filterable'] == true || j['filterable'] == 1),
    categories: j['categories'] is List
        ? (j['categories'] as List).map((e) => e.toString()).toList()
        : const [],
    probedApi: j['probedApi']?.toString() ?? '',
    probedType: (j['probedType'] as num?)?.toInt() ?? -1,
    jarUrl: j['jarUrl']?.toString() ?? '',
    jarMd5: j['jarMd5']?.toString() ?? '',
    vipFlags: j['vipFlags'] is List
        ? (j['vipFlags'] as List).map((e) => e.toString()).toList()
        : const [],
  );
}

/// What a TVBox `parses` entry actually is (v0.25, extended
/// v0.28.13 for the FongMi semantic drift).
///
/// Two dialects share the `type` numbers, told apart by the
/// `url` shape — the marker word always wins:
/// - Classic TVBox: `type:0` Web parse / `type:1` Json parse
///   (real http(s) URL, directly callable); `type:2` batch
///   markers (`url:"Parallel"` 并行 / `url:"Sequence"` 轮询）;
///   `type:3` aggregate markers (`url:"Demo"` Json聚合 /
///   `url:"Web"` Web聚合）.
/// - Current FongMi: `type:2` = jar Json extension
///   (jsonExt), `type:3` = jar Mix aggregate (jsonExtMix,
///   flag-matched), `type:4` = parallel attempt over the
///   other interfaces. A type2/3 entry carrying a real
///   http(s) URL is the FongMi form, NOT a classic marker —
///   misreading it as an aggregate (the pre-v0.28.13 type3
///   bug) silently dropped the interface itself.
/// The marker word is NOT an address: requesting it (the
/// pre-v0.25 bug, often with a random uniqueness suffix like
/// `DemoYlvgiJCkcA4WI4GK9NQh`) only yields `No host specified
/// in URI`. Aggregates are expanded into the ordinary
/// interfaces they cover — see
/// `PlaybackFallbackChain.planParses` — and are never
/// requested. jarJson/mix entries with a real URL stay
/// callable over HTTP (Json-parse shaped) until the jar
/// jsonExt/mixExt reflection lands; they are never expanded
/// away as aggregates.
enum ParseKind {
  /// Ordinary callable interface (type 0/1, real http(s) URL).
  normal,

  /// FongMi `type:2` with a real URL: jar Json extension.
  jarJson,

  /// FongMi `type:3` with a real URL: jar Mix aggregate.
  mix,

  /// `Demo` marker: aggregate over the Json (type 1) interfaces.
  jsonAggregate,

  /// `Web` marker: aggregate over the Web (type 0) interfaces.
  webAggregate,

  /// `Parallel` marker / FongMi `type:4`: race interfaces
  /// in parallel.
  parallel,

  /// `Sequence` marker: try the Json interfaces one by one.
  sequence,
}

extension ParseKindLabel on ParseKind {
  String get label => switch (this) {
    ParseKind.normal => '普通解析',
    ParseKind.jarJson => 'Jar Json解析',
    ParseKind.mix => 'Mix聚合解析',
    ParseKind.jsonAggregate => 'Json聚合',
    ParseKind.webAggregate => 'Web聚合',
    ParseKind.parallel => '并行聚合',
    ParseKind.sequence => '轮询聚合',
  };
}

/// A user-configured TVBox `parses` resolver interface. Only ever
/// called with the user's own configured URL — and only when
/// [isCallable]; aggregate markers ([ParseKind] != normal) expand
/// to ordinary interfaces instead of being requested.
class ParseInterface {
  const ParseInterface({
    required this.name,
    required this.url,
    this.type = 0,
    this.headers = const {},
    this.flags = const [],
    this.sourceId = '',
  });
  final String name;
  final String url;
  final int type;
  final Map<String, String> headers;
  final List<String> flags;
  final String sourceId;

  /// Aggregate marker word at the start of [url], if any. Markers
  /// are a bare word plus an optional uniqueness suffix
  /// (`Demo`, `WebYlvgi…`, `Parallel…`, `Sequence…`, `SuperParse`)
  /// — never a URL (no scheme/host/path), so a real interface
  /// address can never match.
  static ParseKind? markerKindOf(String url) {
    final t = url.trim();
    if (t.isEmpty || t.contains('://') || t.contains('/') || t.contains('.')) {
      return null;
    }
    final m = RegExp(
      r'^(demo|web|parallel|sequence|superparse)[A-Za-z0-9_-]*$',
      caseSensitive: false,
    ).firstMatch(t);
    if (m == null) return null;
    return switch (m.group(1)!.toLowerCase()) {
      'demo' => ParseKind.jsonAggregate,
      'web' => ParseKind.webAggregate,
      'parallel' || 'superparse' => ParseKind.parallel,
      'sequence' => ParseKind.sequence,
      _ => null,
    };
  }

  bool get _hasHttpUrl {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.host.isEmpty) return false;
    return uri.scheme == 'http' || uri.scheme == 'https' || uri.scheme.isEmpty;
  }

  /// Semantic kind, by `url` shape first (v0.28.13):
  /// 1. A marker word (`Demo`/`Web`/`Parallel`/`Sequence` +
  ///    suffix) is always the classic aggregate, whatever
  ///    the type says.
  /// 2. `type:4` is the FongMi parallel attempt (classic
  ///    TVBox has no type4; the old sequence reading was a
  ///    guess) — an aggregate strategy, never an address,
  ///    even if a stray URL rides along.
  /// 3. `type:2`/`type:3` with a real http(s) URL are the
  ///    FongMi jar Json / Mix forms — callable interfaces,
  ///    never classic aggregates.
  /// 4. `type:2`/`type:3` with no usable URL keep the
  ///    classic aggregate reading (Parallel / Demo): a
  ///    url-less FongMi ext entry cannot be called anyway,
  ///    and expanding to the Json pool is the safe fallback.
  /// 5. Everything else is an ordinary interface.
  ParseKind get kind {
    final marker = markerKindOf(url);
    if (marker != null) return marker;
    if (type == 4) return ParseKind.parallel;
    if (_hasHttpUrl) {
      if (type == 2) return ParseKind.jarJson;
      if (type == 3) return ParseKind.mix;
      return ParseKind.normal;
    }
    if (type == 2) return ParseKind.parallel;
    if (type == 3) return ParseKind.jsonAggregate;
    return ParseKind.normal;
  }

  /// Aggregate *strategies* that expand to other interfaces
  /// and must never be requested. jarJson/mix are interfaces
  /// in their own right, not strategies.
  bool get isAggregate => switch (kind) {
    ParseKind.jsonAggregate ||
    ParseKind.webAggregate ||
    ParseKind.parallel ||
    ParseKind.sequence => true,
    ParseKind.normal || ParseKind.jarJson || ParseKind.mix => false,
  };

  /// True only for an interface with a real http(s) address
  /// — the only entries that may ever receive an HTTP
  /// request. Aggregate markers and host-less junk are
  /// excluded; jarJson/mix with a real URL are included
  /// (called Json-parse style until jar ext reflection).
  bool get isCallable => !isAggregate && _hasHttpUrl;

  ParseInterface copyWith({
    String? name,
    String? url,
    int? type,
    Map<String, String>? headers,
    List<String>? flags,
    String? sourceId,
  }) => ParseInterface(
    name: name ?? this.name,
    url: url ?? this.url,
    type: type ?? this.type,
    headers: headers ?? this.headers,
    flags: flags ?? this.flags,
    sourceId: sourceId ?? this.sourceId,
  );

  Map<String, dynamic> toJson() => {
    'name': name,
    'url': url,
    'type': type,
    if (headers.isNotEmpty) 'headers': headers,
    if (flags.isNotEmpty) 'flags': flags,
    'sourceId': sourceId,
  };
  factory ParseInterface.fromJson(Map<String, dynamic> j) => ParseInterface(
    name: _str(j, 'name', '解析接口'),
    url: _str(j, 'url'),
    type: _int(j, 'type'),
    headers: _strMap(j['headers']),
    flags: j['flags'] is List
        ? (j['flags'] as List).map((e) => e.toString()).toList()
        : const [],
    sourceId: _str(j, 'sourceId'),
  );
}

/// Dedupe `parses` entries (v0.25): the same interface commonly
/// arrives repeatedly via nested/multi-warehouse configs (the user
/// log showed one interface tried many times). Ordinary entries
/// dedupe by normalised URL, or by same name + same host/path
/// (query keys may differ per copy); flags/headers of duplicates
/// are merged into the kept first entry so flag matching is not
/// lost. Aggregate markers dedupe by kind — one `Demo` marker
/// (whatever its suffix) is enough to express the strategy.
/// Non-callable non-aggregate junk (host-less URLs) is dropped.
/// Order of first appearance is preserved.
List<ParseInterface> dedupeParseInterfaces(List<ParseInterface> parses) {
  final out = <ParseInterface>[];
  final indexByKey = <String, int>{};

  String urlKey(ParseInterface p) {
    final uri = Uri.tryParse(p.url.trim());
    if (uri == null) return 'raw:${p.url.trim().toLowerCase()}';
    final scheme = uri.scheme.isEmpty ? 'https' : uri.scheme.toLowerCase();
    final port = uri.hasPort ? ':${uri.port}' : '';
    return 'url:$scheme://${uri.host.toLowerCase()}$port${uri.path}'
        '${uri.hasQuery ? '?${uri.query}' : ''}';
  }

  String nameKey(ParseInterface p) {
    final uri = Uri.tryParse(p.url.trim());
    return 'name:${p.name.trim().toLowerCase()}|'
        '${uri?.host.toLowerCase() ?? ''}${uri?.path ?? ''}';
  }

  for (final p in parses) {
    if (p.isAggregate) {
      final key = 'agg:${p.kind.name}';
      if (indexByKey.containsKey(key)) continue;
      indexByKey[key] = out.length;
      out.add(p);
      continue;
    }
    if (!p.isCallable) continue;
    final uk = urlKey(p);
    final nk = nameKey(p);
    final existing = indexByKey[uk] ?? indexByKey[nk];
    if (existing != null) {
      final kept = out[existing];
      final flags = {...kept.flags, ...p.flags}.toList();
      final headers = {...p.headers, ...kept.headers};
      if (flags.length != kept.flags.length ||
          headers.length != kept.headers.length) {
        out[existing] = kept.copyWith(flags: flags, headers: headers);
      }
      indexByKey[uk] = existing;
      indexByKey[nk] = existing;
      continue;
    }
    indexByKey[uk] = out.length;
    indexByKey[nk] = out.length;
    out.add(p);
  }
  return out;
}

/// One sub-warehouse of a multi-warehouse （多仓） subscription.
class WarehouseRef {
  const WarehouseRef({required this.name, required this.url});
  final String name;
  final String url;
  Map<String, dynamic> toJson() => {'name': name, 'url': url};
  factory WarehouseRef.fromJson(Map<String, dynamic> j) =>
      WarehouseRef(name: _str(j, 'name'), url: _str(j, 'url'));
}

class SubscriptionSource {
  const SubscriptionSource({
    required this.id,
    required this.name,
    required this.url,
    this.type = SourceType.auto,
    this.builtin = false,
    this.lastUpdated,
    this.itemCount = 0,
    this.lastError,
    this.diagnostic,
    this.summary,
    this.inlineContent,
    this.warehouses = const [],
    this.disabledWarehouseUrls = const [],
  });

  final String id;
  final String name;
  final String url;
  final SourceType type;
  final bool builtin;
  final DateTime? lastUpdated;
  final int itemCount;
  final String? lastError;

  /// Categorised parse diagnostic detail (format, counts, failure
  /// groups, raw errors). Only shown when the user taps 查看详情 —
  /// never auto-popped after add/refresh.
  final String? diagnostic;

  /// One-line human summary of the last add/refresh, e.g.
  /// 解析出 320 条，站点 12 个，3 个嵌套列表抓取失败，已保留原条目.
  /// This is what SnackBars and the card show by default.
  final String? summary;

  /// Pasted / file-imported subscription text kept locally; when set,
  /// refresh parses this instead of fetching [url].
  final String? inlineContent;

  /// Multi-warehouse sub-configs declared by this source (v0.26);
  /// empty for single-warehouse / ordinary sources. Old records
  /// without it get it filled on the next refresh.
  final List<WarehouseRef> warehouses;

  /// Warehouse URLs the user turned off; only enabled warehouses
  /// are fetched/merged. New warehouses default to enabled.
  final List<String> disabledWarehouseUrls;

  bool get isMultiWarehouse => warehouses.length > 1;
  List<WarehouseRef> get enabledWarehouses => [
    for (final w in warehouses)
      if (!disabledWarehouseUrls.contains(w.url)) w,
  ];

  SubscriptionSource copyWith({
    DateTime? lastUpdated,
    int? itemCount,
    String? lastError,
    bool clearError = false,
    String? diagnostic,
    String? summary,
    List<WarehouseRef>? warehouses,
    List<String>? disabledWarehouseUrls,
  }) => SubscriptionSource(
    id: id,
    name: name,
    url: url,
    type: type,
    builtin: builtin,
    lastUpdated: lastUpdated ?? this.lastUpdated,
    itemCount: itemCount ?? this.itemCount,
    lastError: clearError ? null : (lastError ?? this.lastError),
    diagnostic: diagnostic ?? this.diagnostic,
    summary: summary ?? this.summary,
    inlineContent: inlineContent,
    warehouses: warehouses ?? this.warehouses,
    disabledWarehouseUrls: disabledWarehouseUrls ?? this.disabledWarehouseUrls,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'type': type.name,
    'builtin': builtin,
    'lastUpdated': lastUpdated?.toIso8601String(),
    'itemCount': itemCount,
    'lastError': lastError,
    'diagnostic': diagnostic,
    'summary': summary,
    'inlineContent': inlineContent,
    'warehouses': [for (final w in warehouses) w.toJson()],
    'disabledWarehouseUrls': disabledWarehouseUrls,
  };

  factory SubscriptionSource.fromJson(Map<String, dynamic> j) =>
      SubscriptionSource(
        id: _str(j, 'id'),
        name: _str(j, 'name', '未命名源'),
        url: _str(j, 'url'),
        type: SourceType.values.firstWhere(
          (t) => t.name == j['type'],
          orElse: () => SourceType.auto,
        ),
        builtin: _bool(j, 'builtin'),
        lastUpdated: j['lastUpdated'] == null
            ? null
            : DateTime.tryParse(j['lastUpdated'].toString()),
        itemCount: _int(j, 'itemCount'),
        lastError: _strOrNull(j, 'lastError'),
        diagnostic: _strOrNull(j, 'diagnostic'),
        summary: _strOrNull(j, 'summary'),
        inlineContent: _strOrNull(j, 'inlineContent'),
        warehouses: [
          if (j['warehouses'] is List)
            for (final w in j['warehouses'] as List)
              if (w is Map) WarehouseRef.fromJson(w.cast<String, dynamic>()),
        ].where((w) => w.url.isNotEmpty).toList(),
        disabledWarehouseUrls: [
          if (j['disabledWarehouseUrls'] is List)
            for (final u in j['disabledWarehouseUrls'] as List) u.toString(),
        ],
      );
}

class EpgProgram {
  const EpgProgram({
    required this.channelId,
    required this.title,
    required this.start,
    required this.stop,
    this.description = '',
  });
  final String channelId;
  final String title;
  final DateTime start;
  final DateTime stop;
  final String description;

  bool isOnAt(DateTime t) => !t.isBefore(start) && t.isBefore(stop);
}

class HistoryEntry {
  const HistoryEntry({
    required this.entry,
    required this.episodeName,
    required this.watchedAt,
    this.positionMs = 0,
  });
  final MediaEntry entry;
  final String episodeName;
  final DateTime watchedAt;
  final int positionMs;

  Map<String, dynamic> toJson() => {
    'entry': entry.toJson(),
    'episodeName': episodeName,
    'watchedAt': watchedAt.toIso8601String(),
    'positionMs': positionMs,
  };

  factory HistoryEntry.fromJson(Map<String, dynamic> j) => HistoryEntry(
    entry: j['entry'] is Map
        ? MediaEntry.fromJson((j['entry'] as Map).cast<String, dynamic>())
        : const MediaEntry(id: '', title: '未命名', url: ''),
    episodeName: _str(j, 'episodeName'),
    watchedAt: DateTime.tryParse(_str(j, 'watchedAt')) ?? DateTime.now(),
    positionMs: _int(j, 'positionMs'),
  );
}

/// A stream candidate found by the web scraper.
class ScrapedCandidate {
  const ScrapedCandidate({
    required this.url,
    required this.kindLabel,
    this.title = '',
    this.poster,
  });
  final String url;

  /// e.g. HLS / MP4 / DASH / 网页播放器
  final String kindLabel;
  final String title;
  final String? poster;
}
