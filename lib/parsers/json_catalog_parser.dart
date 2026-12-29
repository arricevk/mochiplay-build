import 'dart:convert';

import '../models.dart';
import '../services/cloud_drives.dart';
import '../services/pan_share.dart';
import 'header_utils.dart';
import 'url_normalizer.dart';

/// One pending external reference for a top-level TVBox field
/// (`proxy`/`rules`/`doh`/`headers` given as a string URL, or
/// as a string element inside the array): the fetched payload
/// must be a JSON array of objects, merged into [field].
class ConfigExternalRef {
  const ConfigExternalRef(this.field, this.url);
  final String field;
  final String url;
  @override
  bool operator ==(Object other) =>
      other is ConfigExternalRef && other.field == field && other.url == url;
  @override
  int get hashCode => Object.hash(field, url);
  @override
  String toString() => 'ConfigExternalRef($field, $url)';
}

/// Top-level TVBox network/sniff fields (v0.28.13):
/// `proxy{name,hosts,urls}`, `rules{name,hosts,regex,script,
/// click,exclude}`, `doh{name,url,ips}`, `headers{host,header}`.
/// Each may be an inline array of objects OR a string URL
/// pointing at a JSON array (elements may likewise be string
/// URLs). The sync parser keeps inline objects and records
/// string forms as [pendingRefs]; [resolvePending] actually
/// fetches and merges them, failures never block the config.
class TvBoxConfigExtras {
  const TvBoxConfigExtras({
    this.proxy = const [],
    this.rules = const [],
    this.doh = const [],
    this.headers = const [],
    this.pendingRefs = const [],
  });
  final List<Map<String, dynamic>> proxy;
  final List<Map<String, dynamic>> rules;
  final List<Map<String, dynamic>> doh;
  final List<Map<String, dynamic>> headers;
  final List<ConfigExternalRef> pendingRefs;

  static const fields = ['proxy', 'rules', 'doh', 'headers'];

  bool get isEmpty =>
      proxy.isEmpty &&
      rules.isEmpty &&
      doh.isEmpty &&
      headers.isEmpty &&
      pendingRefs.isEmpty;

  List<Map<String, dynamic>> listOf(String field) => switch (field) {
    'proxy' => proxy,
    'rules' => rules,
    'doh' => doh,
    'headers' => headers,
    _ => const [],
  };

  /// Union of two extras (multi-warehouse merge): objects
  /// dedupe by their JSON encoding, refs by field+url.
  TvBoxConfigExtras merge(TvBoxConfigExtras other) {
    List<Map<String, dynamic>> union(
      List<Map<String, dynamic>> a,
      List<Map<String, dynamic>> b,
    ) {
      final seen = <String>{};
      return [
        for (final e in [...a, ...b])
          if (seen.add(jsonEncode(e))) e,
      ];
    }

    return TvBoxConfigExtras(
      proxy: union(proxy, other.proxy),
      rules: union(rules, other.rules),
      doh: union(doh, other.doh),
      headers: union(headers, other.headers),
      pendingRefs: {...pendingRefs, ...other.pendingRefs}.toList(),
    );
  }

  /// Headers declared for [host] by the top-level TVBox
  /// `headers` extras (v0.28.36: parsed since v0.28.13 but
  /// never applied). Entry shape: `{host, header:{...}}`;
  /// host may be a bare domain, a URL, or a `*.domain`
  /// wildcard. Later entries win per header name.
  Map<String, String> headersForHost(String host) {
    final h = host.trim().toLowerCase();
    if (h.isEmpty || headers.isEmpty) return const {};
    final out = <String, String>{};
    for (final entry in headers) {
      var declared = (entry['host'] ?? entry['domain'] ?? '')
          .toString()
          .trim()
          .toLowerCase();
      if (declared.isEmpty) continue;
      final uri = Uri.tryParse(
        declared.contains('://') ? declared : 'https://$declared',
      );
      if (uri != null && uri.host.isNotEmpty) declared = uri.host;
      final wildcard = declared.startsWith('*.');
      final domain = wildcard ? declared.substring(2) : declared;
      final matches = wildcard
          ? h == domain || h.endsWith('.$domain')
          : h == domain;
      if (!matches) continue;
      final header = entry['header'] ?? entry['headers'];
      if (header is Map) {
        header.forEach((k, v) {
          final name = k.toString().trim();
          final value = v.toString().trim();
          if (name.isNotEmpty && value.isNotEmpty) out[name] = value;
        });
      }
    }
    return out;
  }

  /// Fetch every pending external ref (bounded, concurrent)
  /// and merge the returned JSON arrays into their fields.
  /// A fetched payload may itself contain string-URL elements
  /// — those are followed one more level. Any failure (HTTP
  /// error, non-JSON, wrong shape) drops just that ref with a
  /// note; the rest of the config is never blocked.
  Future<({TvBoxConfigExtras extras, List<String> notes})> resolvePending({
    required Future<String> Function(Uri uri) fetch,
    int maxRefs = 12,
  }) async {
    if (pendingRefs.isEmpty) return (extras: this, notes: const <String>[]);
    final notes = <String>[];
    var current = TvBoxConfigExtras(
      proxy: proxy,
      rules: rules,
      doh: doh,
      headers: headers,
    );
    var queue = {...pendingRefs}.take(maxRefs).toList();
    if (pendingRefs.length > queue.length) {
      notes.add('顶层外链过多，仅拉取前 ${queue.length} 个，其余已跳过。');
    }
    // Level 0 = refs from the config itself; level 1 = string
    // elements inside a fetched array. Deeper chains stop.
    for (var level = 0; level < 2 && queue.isNotEmpty; level++) {
      final results = await Future.wait([
        for (final ref in queue)
          () async {
            try {
              final text = await fetch(Uri.parse(ref.url));
              return (
                ref: ref,
                decoded: JsonCatalogParser.decodeTolerant(text),
                error: null as Object?,
              );
            } catch (e) {
              return (ref: ref, decoded: null, error: e);
            }
          }(),
      ]);
      final nextQueue = <ConfigExternalRef>[];
      for (final r in results) {
        if (r.error != null) {
          notes.add('顶层外链 ${r.ref.field} 拉取失败（${r.ref.url}），已跳过，不影响配置其余部分。');
          continue;
        }
        final (objects, nestedRefs) = JsonCatalogParser._extrasFromValue(
          r.ref.field,
          r.decoded,
          baseUrl: r.ref.url,
        );
        if (objects.isEmpty && nestedRefs.isEmpty) {
          notes.add('顶层外链 ${r.ref.field} 内容不是 JSON 对象数组（${r.ref.url}），已跳过。');
          continue;
        }
        current = current.merge(
          TvBoxConfigExtras(
            proxy: r.ref.field == 'proxy' ? objects : const [],
            rules: r.ref.field == 'rules' ? objects : const [],
            doh: r.ref.field == 'doh' ? objects : const [],
            headers: r.ref.field == 'headers' ? objects : const [],
          ),
        );
        if (objects.isNotEmpty) {
          notes.add(
            '顶层外链 ${r.ref.field} 已合并 ${objects.length} 条（${r.ref.url}）。',
          );
        }
        nextQueue.addAll(nestedRefs);
      }
      queue = {...nextQueue}.take(maxRefs).toList();
    }
    return (extras: current, notes: notes);
  }
}

/// Result of parsing a JSON subscription: entries plus human notes
/// (e.g. TVBox sites that need a spider jar we deliberately do not run).
class JsonParseResult {
  const JsonParseResult(
    this.entries, {
    this.formatLabel = 'JSON 点播',
    this.notes = const [],
    this.sites = const [],
    this.parses = const [],
    this.warehouses = const [],
    this.epgUrls = const [],
    this.extras = const TvBoxConfigExtras(),
  });
  final List<MediaEntry> entries;
  final String formatLabel;
  final List<String> notes;

  /// TVBox sites (all kinds; jar sites disabled, others browsable).
  final List<VodSite> sites;

  /// TVBox `parses` resolver interfaces declared by the config.
  final List<ParseInterface> parses;

  /// Multi-warehouse （多仓） sub-configs (name + URL), when the
  /// payload is a warehouse index rather than a config itself.
  final List<WarehouseRef> warehouses;
  List<String> get warehouseUrls => [for (final w in warehouses) w.url];

  /// EPG （节目单） URLs declared on lives/channels, de-duplicated.
  final List<String> epgUrls;

  /// Top-level `proxy`/`rules`/`doh`/`headers`: inline
  /// objects plus pending string-URL external refs.
  final TvBoxConfigExtras extras;
}

/// Tolerant JSON subscription parser. Understands:
/// - MochiPlay schema `{items:[{title,episodes:[{name,url,alternates}]}]}`
/// - bare lists and wrappers under items/list/data/results/videos
/// - MacCMS 苹果CMS API: `{class:[{type_id,type_name}], list:[{vod_name,
///   vod_pic, type_id, vod_play_from, vod_play_url}]}` where play_url is
///   `name$url#name$url` and multiple play sources are separated by `$$$`
///   (aligned by episode index into backup lines); dirty variants
///   (newline/space separated, missing names, `name: url`, thunder://
///   wrappers, relative paths) are tolerated too — see
///   [episodesFromPlayUrl].
/// - TVBox config: `{sites:[…], lives:[{name,url|channels:[…]}],
///   parses:[…]}` — lives are extracted as live entries (with `epg` /
///   `logo` templates), sites keep ext/searchable/categories, parses
///   become [ParseInterface]s; spider jars are NOT executed.
/// - Multi-warehouse indexes: `{urls:[{name,url}]}` / `{storeHouse:[…]}`
///   / a bare `[{name,url}]` list, when no sites are present.
/// - CatVod-ish nesting (`{video:{sites:[…]}, live:[…]}`,
///   `{data:{sites:…}}`) is unwrapped one level.
/// - slightly broken JSON: BOM, leading junk, trailing commas.
/// - Top-level `proxy` / `rules` / `doh` / `headers` are kept as
///   [TvBoxConfigExtras]: inline object arrays directly, string
///   URL forms (whole field or array element) as pending refs
///   for [TvBoxConfigExtras.resolvePending] to fetch and merge.
///   `ads` and other unused TVBox fields are ignored, never an
///   error.
class JsonCatalogParser {
  static bool looksLikeJson(String content) {
    final head = content.trimLeft().replaceFirst('﻿', '');
    return head.startsWith('{') || head.startsWith('[');
  }

  static bool looksLikeTvBox(String content) =>
      content.contains('"sites"') ||
      content.contains('"lives"') ||
      content.contains('"spider"') ||
      content.contains('"storeHouse"') ||
      content.contains('"parses"');

  static List<MediaEntry> parse(String content, {String sourceId = ''}) =>
      parseDetailed(content, sourceId: sourceId).entries;

  static JsonParseResult parseDetailed(
    String content, {
    String sourceId = '',
    String baseUrl = '',
  }) {
    final decoded = decodeTolerant(content);
    if (decoded is List) {
      final warehouse = _warehouseFromBareList(decoded);
      if (warehouse != null) {
        return JsonParseResult(
          const [],
          formatLabel: 'TVBox 多仓配置',
          notes: ['多仓配置：含 ${warehouse.length} 个子仓地址，将逐个抓取合并。'],
          warehouses: warehouse,
        );
      }
    }
    if (decoded is Map) {
      final root = _effectiveRoot(decoded.cast<String, dynamic>());
      final hasTvBoxKeys =
          root.containsKey('sites') ||
          root.containsKey('lives') ||
          root.containsKey('parses') ||
          root.containsKey('storeHouse') ||
          root.containsKey('spider');
      // `urls` alone is a warehouse index; alongside a catalog list it
      // is something else, so only treat it as 多仓 without one.
      final warehouseOnly =
          (root.containsKey('urls') || root.containsKey('storeHouse')) &&
          !root.containsKey('list') &&
          !root.containsKey('items');
      // A config carrying only top-level network fields
      // (proxy/rules/doh/headers, possibly string-URL form)
      // is still TVBox; alongside a catalog list those keys
      // belong to the catalog and must not hijack it.
      final extrasOnly =
          TvBoxConfigExtras.fields.any(root.containsKey) &&
          !root.containsKey('list') &&
          !root.containsKey('items') &&
          !root.containsKey('class');
      if (hasTvBoxKeys || warehouseOnly || extrasOnly) {
        return _parseTvBox(root, sourceId, baseUrl: baseUrl);
      }
    }
    final classNames = <String, String>{};
    void readClasses(dynamic holder) {
      if (holder is Map && holder['class'] is List) {
        for (final c in holder['class'] as List) {
          if (c is Map) {
            final id = c['type_id']?.toString() ?? '';
            final name = c['type_name']?.toString() ?? '';
            if (id.isNotEmpty && name.isNotEmpty) classNames[id] = name;
          }
        }
      }
    }

    readClasses(decoded);
    if (decoded is Map) readClasses(decoded['data']);
    final list = _extractList(decoded);
    final entries = <MediaEntry>[];
    var macCms = false;
    for (final raw in list) {
      if (raw is! Map) continue;
      final item = raw.cast<String, dynamic>();
      if (item.containsKey('vod_name') || item.containsKey('vod_play_url')) {
        macCms = true;
      }
      final entry = _parseItem(item, sourceId, classNames);
      if (entry != null) entries.add(entry);
    }
    return JsonParseResult(
      entries,
      formatLabel: macCms ? 'MacCMS JSON 点播' : 'JSON 点播',
    );
  }

  /// Max JSON nesting accepted from a site reply (v0.22 crash
  /// guard). Legit catalogs nest <20 deep; a hostile/broken reply
  /// with tens of thousands of `[[[[…` makes jsonDecode allocate a
  /// gigantic tree (and later recursive walks stack-overflow).
  /// Reject it as a format error so callers show a readable
  /// failure instead of dying.
  static const maxJsonDepth = 128;

  /// String-aware bracket depth of [text] (brackets inside JSON
  /// strings don't count). O(n), no allocation.
  static int jsonNestingDepth(String text) {
    var depth = 0;
    var maxDepth = 0;
    var inString = false;
    var escaped = false;
    for (var i = 0; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (c == 0x5c) {
          escaped = true;
        } else if (c == 0x22) {
          inString = false;
        }
        continue;
      }
      if (c == 0x22) {
        inString = true;
      } else if (c == 0x7b || c == 0x5b) {
        depth++;
        if (depth > maxDepth) maxDepth = depth;
      } else if (c == 0x7d || c == 0x5d) {
        if (depth > 0) depth--;
      }
    }
    return maxDepth;
  }

  /// jsonDecode with repairs for common dirty payloads.
  static dynamic decodeTolerant(String content) {
    var text = content.replaceFirst('﻿', '').trim();
    if (jsonNestingDepth(text) > maxJsonDepth) {
      throw const FormatException('JSON 嵌套过深，已拒绝解析');
    }
    try {
      return jsonDecode(text);
    } on FormatException {
      // Extract the outermost JSON value from surrounding junk
      // (JSONP wrappers, HTML error pages with embedded JSON, …).
      final start = text.indexOf(RegExp(r'[\{\[]'));
      final end = text.lastIndexOf(RegExp(r'[\}\]]'));
      if (start >= 0 && end > start) {
        text = text.substring(start, end + 1);
      }
      // Remove trailing commas before } or ].
      text = text.replaceAllMapped(RegExp(r',\s*([}\]])'), (m) => m.group(1)!);
      return jsonDecode(text);
    }
  }

  // ------------------------------------------------------------------
  // v0.21: detail full-field scan, poster aliases, site headers.
  //
  // Pan-only sites （观影/七味4K shape) list films fine but the detail
  // reply puts the share links anywhere except the standard fields:
  // inside vod_content/vod_remarks HTML, in non-standard fields
  // (quark_url, pan, links…), nested maps/lists, JSON-stringified
  // blobs, or escaped (\/, \uXXXX, &amp;, percent-encoded). Other
  // players surface those lines; scanning only vod_play_url /
  // vod_down_url reported 没有可播放线路. The helpers below are the
  // shared fallback every site engine runs over the whole detail
  // item, plus the poster/headers repairs that go with it.

  /// Poster field aliases across MacCMS/spider/drpy dialects.
  static const posterKeys = [
    'vod_pic',
    'pic',
    'poster',
    'vod_img',
    'img',
    'cover',
    'vod_cover',
    'image',
    'vod_image',
    'thumb',
    'thumbnail',
    'vod_thumb',
    'pic_url',
    'poster_url',
    'img_url',
    'image_url',
    'cover_url',
    'vod_pic_url',
    'big_pic',
    'vod_big_pic',
    'backdrop',
    'banner',
    'vod_banner',
    'logo',
    'icon',
  ];

  /// Best poster URL for a vod item: every alias in [posterKeys]
  /// (string / list / `{url:…}` shapes, HTML `<img>` values, escaped
  /// forms), then poster keys nested one or two levels down, then an
  /// `<img>` embedded in the content/description. Relative and
  /// protocol-relative paths are resolved against [baseUrl]; a
  /// placeholder image （占位图） only wins when nothing real exists.
  /// Returns '' when no usable poster is present.
  static String posterFromItem(
    Map<String, dynamic> item, {
    String baseUrl = '',
  }) {
    final candidates = <String>[];
    void consider(dynamic value) {
      try {
        final url = _posterValue(value, baseUrl);
        if (url.isNotEmpty && !candidates.contains(url)) {
          candidates.add(url);
        }
      } catch (_) {
        // Single-field isolation: a bad poster field is skipped.
      }
    }

    for (final key in posterKeys) {
      if (item.containsKey(key)) consider(item[key]);
    }
    if (candidates.isEmpty) {
      // Nested wrappers: {vod:{vod_pic:…}}, {data:{poster:…}}, …
      // v0.22 crash guard: node budget + cycle (path identity) set —
      // a huge/cyclic structure must not walk forever on the UI
      // isolate (list pages run this per item).
      var budget = 2000;
      final path = <Object>{};
      void walk(dynamic node, int depth) {
        if (depth > 2 || candidates.isNotEmpty || budget-- <= 0) return;
        if (node is Map) {
          if (!path.add(node)) return;
          try {
            for (final key in posterKeys) {
              if (node.containsKey(key)) consider(node[key]);
            }
            if (candidates.isEmpty) {
              for (final v in node.values) {
                if (budget <= 0 || candidates.isNotEmpty) break;
                walk(v, depth + 1);
              }
            }
          } finally {
            path.remove(node);
          }
        } else if (node is List) {
          if (!path.add(node)) return;
          try {
            for (final v in node) {
              if (budget <= 0 || candidates.isNotEmpty) break;
              walk(v, depth + 1);
            }
          } finally {
            path.remove(node);
          }
        }
      }

      try {
        walk(item, 0);
      } catch (_) {
        // One malformed nested field never kills the poster lookup.
      }
    }
    if (candidates.isEmpty) {
      for (final key in const [
        'vod_content',
        'content',
        'vod_blurb',
        'description',
        'desc',
        'vod_remarks',
        'remarks',
        'des',
      ]) {
        final v = item[key];
        if (v is String && v.contains('<img')) {
          consider(v);
          if (candidates.isNotEmpty) break;
        }
      }
    }
    if (candidates.isEmpty) return '';
    for (final c in candidates) {
      if (!_isPlaceholderPoster(c)) return c;
    }
    return candidates.first;
  }

  static bool _isPlaceholderPoster(String url) {
    final lower = url.toLowerCase();
    return lower.contains('nopic') ||
        lower.contains('no-pic') ||
        lower.contains('no_pic') ||
        lower.contains('placeholder') ||
        lower.contains('default_pic') ||
        lower.contains('pic_default') ||
        lower.contains('/default.jpg') ||
        lower.contains('/default.png');
  }

  /// One poster field value -> absolute URL ('' when unusable).
  /// Depth/breadth/length capped (v0.22): a cyclic or deeply
  /// nested list/map value used to recurse until stack overflow.
  static String _posterValue(dynamic value, String baseUrl, [int depth = 0]) {
    if (depth > 6) return '';
    if (value is List) {
      var seen = 0;
      for (final v in value) {
        if (++seen > 20) break;
        final url = _posterValue(v, baseUrl, depth + 1);
        if (url.isNotEmpty) return url;
      }
      return '';
    }
    if (value is Map) {
      for (final key in const ['url', 'src', 'href', 'path', 'pic', 'img']) {
        final url = _posterValue(value[key], baseUrl, depth + 1);
        if (url.isNotEmpty) return url;
      }
      return '';
    }
    if (value == null || value is Map || value is List) return '';
    // Only scalars stringify; a collection's toString can be huge.
    if (value is! String && value is! num && value is! bool) return '';
    var raw = value.toString();
    // data:image posters may legitimately be large; anything else
    // beyond a few KiB is not a poster URL — scan only the head
    // (an <img> tag, if present, lives there).
    final isDataImage = raw.trimLeft().startsWith('data:image');
    if (raw.length > (isDataImage ? 512 * 1024 : 32768)) {
      if (isDataImage) return '';
      raw = raw.substring(0, 32768);
    }
    var text = unescapeDetailText(raw).trim();
    if (text.isEmpty || _placeholderValues.contains(text.toLowerCase())) {
      return '';
    }
    // HTML value: <img src="…" data-src="…">
    final img = RegExp(
      r'''(?:data-src|data-original|src)\s*=\s*["']([^"']+)["']''',
      caseSensitive: false,
    ).firstMatch(text);
    if (img != null) text = img.group(1)!.trim();
    // `name$url`, `url#url2`, `url,url2`, whitespace-separated lists:
    // keep the first URL-shaped token.
    if (text.contains(r'$') && !text.startsWith('http')) {
      text = text.split(r'$').last.trim();
    }
    for (final token in text.split(RegExp(r'[\s#,;，；|]+'))) {
      final t = token.trim().replaceAll(RegExp(r'''^["']|["']$'''), '');
      if (t.isEmpty) continue;
      final resolved = resolveSiteUrl(t, baseUrl: baseUrl);
      if (resolved.isNotEmpty) return resolved;
    }
    return '';
  }

  /// Resolve a possibly-relative site URL (poster or media path)
  /// against [baseUrl]. Protocol-relative gets the base scheme (or
  /// https), bare domains get https, relative paths resolve against
  /// the base. Returns '' for placeholders and for relative paths
  /// with no base to resolve against (they can never load).
  static String resolveSiteUrl(String raw, {String baseUrl = ''}) {
    var u = unescapeDetailText(raw).trim();
    if (u.length >= 2 &&
        ((u.startsWith('"') && u.endsWith('"')) ||
            (u.startsWith("'") && u.endsWith("'")))) {
      u = u.substring(1, u.length - 1).trim();
    }
    if (u.isEmpty || _placeholderValues.contains(u.toLowerCase())) return '';
    if (u.startsWith('data:image')) return u;
    if (u.startsWith('//')) {
      final scheme = Uri.tryParse(baseUrl.trim())?.scheme;
      return '${scheme == null || scheme.isEmpty ? 'https' : scheme}:$u';
    }
    if (RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*://').hasMatch(u)) {
      return normalizePlayUrl(u);
    }
    if (looksLikeDomainUrl(u)) return normalizePlayUrl(u);
    final base = baseUrl.trim();
    if (base.isEmpty) return '';
    try {
      final resolved = Uri.parse(base).resolve(u).toString();
      return resolved.contains('://') ? resolved : '';
    } catch (_) {
      return '';
    }
  }

  /// Undo the escaping layers detail fields arrive with: `\/`,
  /// `\uXXXX`, HTML entities, and whole-URL percent-encoding
  /// (`https%3A%2F%2Fpan.quark.cn%2Fs%2F…`). Percent-decoding only
  /// runs when an encoded scheme/host marker is present, so normal
  /// query strings keep their escapes.
  static String unescapeDetailText(String raw) {
    var text = raw;
    // v0.22: entity code points are range-checked — a field
    // containing `&#999999999;` / `&#x110000;` used to throw
    // RangeError from String.fromCharCode and kill the detail.
    String charFor(int? code, String fallback) =>
        (code == null || code < 0 || code > 0x10ffff)
        ? fallback
        : String.fromCharCode(code);
    if (text.contains(r'\/')) text = text.replaceAll(r'\/', '/');
    if (text.contains(r'\u')) {
      text = text.replaceAllMapped(RegExp(r'\\u([0-9a-fA-F]{4})'), (m) {
        final code = int.tryParse(m.group(1)!, radix: 16);
        return charFor(code, m.group(0)!);
      });
    }
    if (text.contains('&')) {
      text = text
          .replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]{1,8});'), (m) {
            final code = int.tryParse(m.group(1)!, radix: 16);
            return charFor(code, m.group(0)!);
          })
          .replaceAllMapped(RegExp(r'&#(\d{1,10});'), (m) {
            final code = int.tryParse(m.group(1)!);
            return charFor(code, m.group(0)!);
          })
          .replaceAll('&quot;', '"')
          .replaceAll('&#39;', "'")
          .replaceAll('&apos;', "'")
          .replaceAll('&lt;', '<')
          .replaceAll('&gt;', '>')
          .replaceAll('&nbsp;', ' ')
          .replaceAll('&amp;', '&');
    }
    if (RegExp(r'%3A%2F%2F|%2F%2F', caseSensitive: false).hasMatch(text)) {
      for (var i = 0; i < 2; i++) {
        try {
          final decoded = Uri.decodeComponent(text);
          if (decoded == text) break;
          text = decoded;
        } catch (_) {
          break;
        }
        if (!RegExp(r'%3A%2F%2F', caseSensitive: false).hasMatch(text)) {
          break;
        }
      }
    }
    return text;
  }

  /// Headers a site's requests must carry: ext-declared
  /// header/headers/ua/referer/cookie merged under the site's own
  /// config headers (site wins). Several engines used to send only
  /// one of the two, so UA/Cookie-gated pan sites answered detail
  /// with empty play fields while other players (sending both) got
  /// the lines. No UA is invented here: the app fetch layer supplies
  /// its default/configured UA when neither source declares one.
  static Map<String, String> siteRequestHeaders(VodSite site) {
    final extJson = site.extJson;
    final declared = {
      if (extJson != null) ...HeaderUtils.fromConfigMap(extJson),
      ...HeaderUtils.canonicalize(site.headers),
    };
    // Spider-source slot Cookie （一号盘/盘链/挂载直链/蜗牛4K, v0.23):
    // only when this site conservatively names a saved slot, and
    // never over a Cookie the config itself declares.
    return {
      ...SpiderSlotCredentials.headersFor(
        siteName: site.name,
        siteKey: site.key,
        hosts: SpiderSlotCredentials.hostsForSite(
          api: site.api,
          probedApi: site.probedApi,
          ext: site.ext,
        ),
        existing: declared,
      ),
      ...declared,
    };
  }

  /// Base URL for resolving a site's relative posters/paths: the
  /// probed/api endpoint when it is http(s), else a host declared in
  /// ext, else an http ext itself.
  static String siteBaseUrl(VodSite site) {
    for (final candidate in [site.probedApi, site.api]) {
      final c = candidate.trim();
      if (c.startsWith('http')) return c;
    }
    final extJson = site.extJson;
    if (extJson != null) {
      for (final key in const [
        'host',
        'url',
        'api',
        'siteUrl',
        'site',
        'domain',
        'baseUrl',
      ]) {
        final v = extJson[key]?.toString().trim() ?? '';
        if (v.startsWith('http')) return v;
        if (v.isNotEmpty && looksLikeDomainUrl(v)) return 'https://$v';
      }
    }
    final ext = site.ext.trim().split(r'$$$').first.trim();
    if (ext.startsWith('http')) return ext;
    return '';
  }

  /// Extra query params a site declares in ext (`params`/`query`/
  /// `extraParams` scalar map) for collect/detail requests — some
  /// installs gate the detail reply on a token param carried there.
  static Map<String, String> siteExtParams(VodSite site) {
    final extJson = site.extJson;
    if (extJson == null) return const {};
    for (final key in const [
      'params',
      'query',
      'extraParams',
      'extra_params',
    ]) {
      final raw = extJson[key];
      if (raw is Map) {
        return {
          for (final e in raw.entries)
            if (e.value != null && e.value.toString().trim().isNotEmpty)
              e.key.toString(): e.value.toString().trim(),
        };
      }
    }
    return const {};
  }

  static final _panHostRe = RegExp(
    r'(?:https?://|//)?(?:[A-Za-z0-9-]+\.)*'
    r'(?:pan\.quark\.cn|aliyundrive\.com|alipan\.com|pan\.baidu\.com|'
    r'yun\.baidu\.com|115cdn\.com|115\.com|anxia\.com|pan\.xunlei\.com|'
    r'cloud\.189\.cn|123pan\.com|123pan\.cn|123684\.com|123865\.com|'
    r'123912\.com|yun\.139\.com|caiyun\.139\.com|cloud\.139\.com)'
    r'(?::\d{1,5})?(?:/[^\s"<>$，。；;、）)\]]*)?',
    caseSensitive: false,
  );

  static final _mediaUrlScanRe = RegExp(
    r'(?:https?|ftp|rtsp|rtsps|rtmp|rtmps)://[^\s"<>#$，。；;、）)\]]+?'
    r'\.(?:m3u8|mp4|mkv|flv|mpd|mov|webm|m4v|avi|wmv|rmvb|ts)'
    r'(?:\?[^\s"<>#$，。；;、）)\]]*)?',
    caseSensitive: false,
  );

  static final _magnetScanRe = RegExp(
    r'(?:magnet:\?[^\s"<>#$，。；;、）)\]]+|ed2k://[^\s"<>#$，。；;、）)\]]+'
    r'|thunder://[A-Za-z0-9+/=]+)',
    caseSensitive: false,
  );

  static final _attrUrlRe = RegExp(
    r'''(?:href|src|data-url|data-href|data-link)\s*=\s*["']([^"']+)["']''',
    caseSensitive: false,
  );

  /// Field names that hint the value is a play/download line even
  /// when the value itself is an opaque id.
  static final _lineKeyRe = RegExp(
    r'play|down|download|episode|source|link|url|href|pan|drive|share|'
    r'magnet|m3u8|stream|video|vod_url|网盘|下载|播放|线路|云盘|夸克|阿里|'
    r'百度|迅雷|天翼|quark|aliyun|alipan|baidu|xunlei|tianyi|115|123pan|139',
    caseSensitive: false,
  );

  static final _posterKeyRe = RegExp(
    r'pic|poster|img|image|cover|thumb|avatar|logo|icon|banner|backdrop',
    caseSensitive: false,
  );

  /// Recursively scan a whole detail item (any Map/List/String
  /// shape) for cloud-drive share lines and direct media lines the
  /// standard vod_play_url/vod_down_url parsing missed, and return
  /// [existing] plus the newly found episodes (de-duplicated by pan
  /// identity / URL, existing lines first, order preserved).
  ///
  /// Covered: vod_content/vod_remarks and every other field,
  /// non-standard field names, nested maps/lists (sibling
  /// name/flag/pwd give the line its flag and extraction code),
  /// HTML-embedded hrefs, play-string values in odd fields, bare
  /// share ids under a drive-naming key/flag, JSON-stringified
  /// blobs, and escaped forms (see [unescapeDetailText]).
  /// Opaque values under line-hinting keys are only used when no
  /// recognisable line was found anywhere, so junk fields never
  /// add lines beside real ones.
  static List<Episode> scanDetailEpisodes(
    dynamic root, {
    List<Episode> existing = const [],
    String baseUrl = '',
    bool canonicalizePan = true,
  }) {
    final out = List<Episode>.of(existing);
    final seen = <String>{};
    // An episode is the same line under any of its identities: its
    // URL, its pan drive+share id, or the bare share id as URL
    // (standard-field parsing canonicalises pan URLs, the scan may
    // meet the raw id first).
    Set<String> dedupeKeys(Episode e) => {
      'url|${e.url.trim()}',
      if (e.panShareId.isNotEmpty) ...{
        'pan|${e.panDriveId}|${e.panShareId}',
        'url|${e.panShareId}',
      },
      for (final alt in e.alternates) 'url|${alt.trim()}',
    };
    for (final e in existing) {
      seen.addAll(dedupeKeys(e));
    }
    final rawCandidates = <Episode>[];
    var budget = 4000;
    // v0.22 crash guards. The node budget alone did not bound the
    // work: 4000 fields × 300k chars of regex scanning (plus a
    // PanShare.detect per match, unbounded) could pin the UI
    // isolate for minutes / OOM on a hostile detail reply — list
    // pages run this per item, screening runs it per site. Cap
    // total scanned chars and total regex matches processed, and
    // stop as soon as the result cap is reached.
    var charBudget = 600000;
    var matchBudget = 800;
    bool full() => out.length >= 200;

    void addEpisode(Episode ep) {
      if (ep.url.trim().isEmpty || ep.url.length > 16384 || full()) return;
      final keys = dedupeKeys(ep);
      if (keys.any(seen.contains)) return;
      seen.addAll(keys);
      out.add(ep);
    }

    void addPan(PanShareInfo info, String flag, String name) {
      addEpisode(
        Episode(
          name: name.isNotEmpty ? name : '播放',
          url: canonicalizePan && info.url.isNotEmpty
              ? info.url
              : (info.url.isNotEmpty ? info.url : info.shareId),
          flag: flag.isNotEmpty ? flag : info.driveLabel,
          needsResolve: true,
          panDriveId: info.driveId,
          panShareId: info.shareId,
          panCode: info.code,
        ),
      );
    }

    void scanString(
      String raw,
      String key,
      String flagHint,
      String nameHint,
      String codeHint,
      int depth,
    ) {
      if (budget-- <= 0 || charBudget <= 0 || full()) return;
      final cap = charBudget < 300000 ? charBudget : 300000;
      var text = raw.length > cap ? raw.substring(0, cap) : raw;
      charBudget -= text.length;
      text = unescapeDetailText(text);
      final trimmed = text.trim();
      if (trimmed.isEmpty ||
          (trimmed.length <= 32 &&
              _placeholderValues.contains(trimmed.toLowerCase()))) {
        return;
      }
      // JSON-stringified nested blob: scan its structure instead.
      if ((trimmed.startsWith('{') || trimmed.startsWith('[')) &&
          trimmed.length > 2) {
        try {
          final decoded = decodeTolerant(trimmed);
          if (decoded is Map || decoded is List) {
            // ignore: avoid_dynamic_calls
            _scanNode(
              decoded,
              key,
              flagHint,
              nameHint,
              codeHint,
              depth + 1,
              scanString,
              budgetRef: () => budget,
              spend: () => budget--,
              path: <Object>{},
            );
            return;
          }
        } catch (_) {
          // not JSON after all; fall through to text scanning
        }
      }
      final keyLower = key.toLowerCase();
      final isPosterKey = _posterKeyRe.hasMatch(keyLower);
      // Bounded context for PanShare code recovery: passing the
      // whole (up to 300k) field made detect() regex-scan it per
      // match. The code sits next to the link; head+tail suffices
      // for the field-level hint, per-match windows are separate.
      final context = codeHint.isNotEmpty
          ? '提取码 $codeHint'
          : (text.length <= 4096
                ? text
                : '${text.substring(0, 2048)} ${text.substring(text.length - 2048)}');
      // Cheap substring prefilters (v0.22): the pan/media/magnet
      // regexes over a 300k field cost seconds each in Dart even
      // with zero matches. Only run a regex when a marker that
      // any match must contain is present.
      final lower = text.length > 4096 ? text.toLowerCase() : null;
      bool hasAny(List<String> markers) {
        final hay = lower ?? text.toLowerCase();
        return markers.any(hay.contains);
      }

      final mayHaveAttr = text.contains('<') && text.contains('=');
      final mayHavePan = hasAny(const [
        'pan.quark',
        'aliyundrive',
        'alipan',
        'pan.baidu',
        'yun.baidu',
        '115cdn',
        '115.com',
        'anxia',
        'pan.xunlei',
        'cloud.189',
        '123pan',
        '123684',
        '123865',
        '123912',
        'yun.139',
        'caiyun',
        'cloud.139',
      ]);
      final mayHaveMedia = hasAny(const [
        '.m3u8',
        '.mp4',
        '.mkv',
        '.flv',
        '.mpd',
        '.mov',
        '.webm',
        '.m4v',
        '.avi',
        '.wmv',
        '.rmvb',
        '.ts',
      ]);
      final mayHaveMagnet = hasAny(const ['magnet:', 'ed2k://', 'thunder://']);
      final driveFlag = PanShare.driveIdForFlag(flagHint) != null
          ? flagHint
          : (PanShare.driveIdForFlag(key) != null ? key : flagHint);

      if (!isPosterKey) {
        // HTML-embedded links first (href carries the clean URL).
        for (final m
            in mayHaveAttr
                ? _attrUrlRe.allMatches(text)
                : const <RegExpMatch>[]) {
          if (full() || matchBudget-- <= 0) break;
          final href = m.group(1)!.trim();
          final pan = PanShare.detect(
            href,
            flag: driveFlag,
            contextText: context,
          );
          if (pan != null) {
            addPan(pan, driveFlag, nameHint);
          } else if (_mediaUrlScanRe.hasMatch(href) ||
              _magnetScanRe.hasMatch(href)) {
            final url = normalizePlayUrl(href);
            addEpisode(
              Episode(
                name: nameHint.isNotEmpty ? nameHint : '播放',
                url: url,
                flag: flagHint,
                needsResolve: false,
              ),
            );
          }
        }
        // Every pan share link in the text (a field may hold several
        // drives); the window around each carries its 提取码.
        for (final m
            in mayHavePan
                ? _panHostRe.allMatches(text)
                : const <RegExpMatch>[]) {
          if (full() || matchBudget-- <= 0) break;
          final start = m.start - 40 < 0 ? 0 : m.start - 40;
          final end = m.end + 60 > text.length ? text.length : m.end + 60;
          final window = text.substring(start, end);
          final pan = PanShare.detect(
            m.group(0)!,
            flag: driveFlag,
            contextText: codeHint.isEmpty ? window : '$window 提取码 $codeHint',
          );
          if (pan != null) addPan(pan, driveFlag, nameHint);
        }
        // Direct media / magnet lines embedded in prose or HTML.
        for (final m
            in mayHaveMedia
                ? _mediaUrlScanRe.allMatches(text)
                : const <RegExpMatch>[]) {
          if (full() || matchBudget-- <= 0) break;
          addEpisode(
            Episode(
              name: nameHint.isNotEmpty ? nameHint : '播放',
              url: normalizePlayUrl(m.group(0)!),
              flag: flagHint,
              needsResolve: false,
            ),
          );
        }
        for (final m
            in mayHaveMagnet
                ? _magnetScanRe.allMatches(text)
                : const <RegExpMatch>[]) {
          if (full() || matchBudget-- <= 0) break;
          addEpisode(
            Episode(
              name: nameHint.isNotEmpty ? nameHint : '播放',
              url: normalizePlayUrl(m.group(0)!),
              flag: flagHint.isNotEmpty ? flagHint : '下载线路',
              needsResolve: false,
            ),
          );
        }
        // Play-string form hiding in a non-standard field.
        final looksPlayString =
            trimmed.contains(r'$$$') ||
            (trimmed.contains(r'$') &&
                (trimmed.contains('://') ||
                    _panHostRe.hasMatch(trimmed) ||
                    _lineKeyRe.hasMatch(keyLower)));
        if (looksPlayString) {
          for (final ep in episodesFromPlayUrl(trimmed, playFrom: driveFlag)) {
            if (full() || matchBudget-- <= 0) break;
            if (ep.isPanShare ||
                looksLikeMediaUrl(ep.url) ||
                _lineKeyRe.hasMatch(keyLower)) {
              addEpisode(
                ep.flag.isNotEmpty ? ep : ep.copyWith(flag: driveFlag),
              );
            }
          }
        }
        // Bare share id under a drive-naming key/flag.
        if (PanShare.driveIdForFlag(driveFlag) != null &&
            !trimmed.contains('://') &&
            trimmed.length <= 200) {
          final pan = PanShare.detect(
            trimmed,
            flag: driveFlag,
            contextText: context,
          );
          if (pan != null) addPan(pan, driveFlag, nameHint);
        }
        // Relative media path as the whole value of a line field.
        // A play string also ends in .m3u8 with no whitespace, so
        // $/# separators disqualify the value outright.
        if (_lineKeyRe.hasMatch(keyLower) &&
            !trimmed.contains(r'$') &&
            !trimmed.contains('#') &&
            trimmed.contains('/') &&
            RegExp(
              r'^[^\s]+\.(?:m3u8|mp4|mkv|flv|mpd|mov|webm)(?:\?\S*)?$',
              caseSensitive: false,
            ).hasMatch(trimmed)) {
          final resolved = resolveSiteUrl(trimmed, baseUrl: baseUrl);
          if (resolved.isNotEmpty) {
            addEpisode(
              Episode(
                name: nameHint.isNotEmpty ? nameHint : '播放',
                url: resolved,
                flag: flagHint,
                needsResolve: false,
              ),
            );
          }
        }
        // Opaque line value under a line-hinting key: held back
        // unless nothing recognisable turns up anywhere.
        if (_lineKeyRe.hasMatch(keyLower) &&
            !keyLower.contains('douban') &&
            !keyLower.contains('imdb') &&
            !keyLower.contains('tmdb') &&
            trimmed.length >= 4 &&
            trimmed.length <= 2048 &&
            !trimmed.contains(RegExp(r'\s')) &&
            !trimmed.startsWith('<')) {
          final (clean, headers) = HeaderUtils.splitUrlSuffix(trimmed);
          final pan = PanShare.detect(
            clean,
            flag: driveFlag,
            contextText: context,
          );
          if (pan != null) {
            addPan(pan, driveFlag, nameHint);
          } else if (rawCandidates.length < 200) {
            rawCandidates.add(
              Episode(
                name: nameHint.isNotEmpty ? nameHint : '播放',
                url: clean,
                headers: headers,
                flag: flagHint.isNotEmpty
                    ? flagHint
                    : (keyLower.contains('down') || keyLower.contains('下载')
                          ? '下载线路'
                          : ''),
                needsResolve: true,
              ),
            );
          }
        }
      }
    }

    try {
      _scanNode(
        root,
        '',
        '',
        '',
        '',
        0,
        scanString,
        budgetRef: () => budget,
        spend: () => budget--,
        path: <Object>{},
      );
    } catch (_) {
      // Last-resort isolation: whatever was found so far (or the
      // pre-existing lines) still returns; a scan failure must
      // never take the whole detail down with it.
    }
    if (out.isEmpty) {
      for (final ep in rawCandidates) {
        addEpisode(ep);
        if (out.length >= 50) break;
      }
    }
    return out;
  }

  /// Recursive walker for [scanDetailEpisodes]; sibling name/flag
  /// and pwd/code fields become the hints for nested values. The
  /// top-level item's own name is the film title, not a line name,
  /// so name hints only start below the root.
  ///
  /// v0.22 crash guards: depth cap (8) + shared node budget +
  /// cycle protection via the identity [path] set (a self-
  /// referencing map/list — impossible from JSON but constructible
  /// by engines merging structures — used to branch exponentially
  /// until the budget ran out, and sibling/key `toString()` on a
  /// huge nested value could allocate unboundedly). Sibling hints
  /// only accept short scalars; every child is isolated so one
  /// malformed field cannot kill its siblings.
  static void _scanNode(
    dynamic node,
    String key,
    String flagHint,
    String nameHint,
    String codeHint,
    int depth,
    void Function(String, String, String, String, String, int) scanString, {
    required int Function() budgetRef,
    required void Function() spend,
    required Set<Object> path,
  }) {
    if (depth > 8 || budgetRef() <= 0) return;
    spend();
    if (node is Map) {
      if (!path.add(node)) return;
      try {
        String sibling(List<String> keys) {
          for (final k in keys) {
            final v = node[k];
            if (v is String) {
              final t = v.trim();
              if (t.isNotEmpty) {
                return t.length > 128 ? t.substring(0, 128) : t;
              }
            } else if (v is num) {
              return v.toString();
            }
          }
          return '';
        }

        final flag = sibling(const ['flag', 'from', 'source', 'line', '线路']);
        final name = depth == 0
            ? ''
            : sibling(const ['name', 'title', 'label', 'episode']);
        final code = sibling(const [
          'pwd',
          'code',
          'password',
          'passcode',
          'extractCode',
          'accessCode',
          '提取码',
        ]);
        final effectiveFlag = flag.isNotEmpty
            ? flag
            : (PanShare.driveIdForFlag(name) != null ? name : flagHint);
        final effectiveName =
            name.isNotEmpty &&
                name.length <= 40 &&
                PanShare.driveIdForFlag(name) == null
            ? name
            : nameHint;
        final effectiveCode = code.isNotEmpty && code.length <= 16
            ? code
            : codeHint;
        for (final entry in node.entries) {
          if (budgetRef() <= 0) break;
          try {
            final rawKey = entry.key;
            final key = rawKey is String
                ? (rawKey.length > 128 ? rawKey.substring(0, 128) : rawKey)
                : (rawKey is num ? rawKey.toString() : '');
            // vod_play_url/vod_down_url take their flag from the
            // sibling vod_play_from/vod_down_from, exactly like the
            // standard-field parsers; without it a bare share id in
            // the down field scans as an unmarked duplicate.
            final fromRaw = key.endsWith('_url')
                ? node['${key.substring(0, key.length - 4)}_from']
                : null;
            final fromSibling = fromRaw is String
                ? fromRaw.trim()
                : (fromRaw is num ? fromRaw.toString() : null);
            _scanNode(
              entry.value,
              key,
              // A drive-naming key ({quark:{url:…,pwd:…}}) flags its
              // whole subtree, so a bare share id inside still resolves.
              (fromSibling != null && fromSibling.isNotEmpty)
                  ? (fromSibling.length > 128
                        ? fromSibling.substring(0, 128)
                        : fromSibling)
                  : PanShare.driveIdForFlag(key) != null
                  ? key
                  : effectiveFlag,
              effectiveName,
              effectiveCode,
              depth + 1,
              scanString,
              budgetRef: budgetRef,
              spend: spend,
              path: path,
            );
          } catch (_) {
            // Isolate the bad field; keep scanning siblings.
          }
        }
      } finally {
        path.remove(node);
      }
    } else if (node is List) {
      if (!path.add(node)) return;
      try {
        for (final v in node) {
          if (budgetRef() <= 0) break;
          try {
            _scanNode(
              v,
              key,
              flagHint,
              nameHint,
              codeHint,
              depth + 1,
              scanString,
              budgetRef: budgetRef,
              spend: spend,
              path: path,
            );
          } catch (_) {
            // Isolate the bad element; keep scanning siblings.
          }
        }
      } finally {
        path.remove(node);
      }
    } else if (node is String) {
      try {
        scanString(node, key, flagHint, nameHint, codeHint, depth);
      } catch (_) {
        // Single-field isolation (bad regex input, entity, …).
      }
    }
  }

  /// Field inventory of a detail reply for the no-line error:
  /// `vod_play_url:空 vod_down_url:空 vod_content:长812 links:数组2项`.
  /// Field names + emptiness/length only — never values, so no URL
  /// or token can leak into an error toast/log. Known play fields
  /// come first, then the rest in reply order, capped in count and
  /// total length; one nesting level is expanded with `a.b` paths.
  static String detailFieldSummary(dynamic root) {
    // v0.22: this runs on the error path — it must never throw or
    // allocate proportionally to a hostile reply (the old version
    // copied the whole map and trim()-copied every string).
    try {
      return _detailFieldSummary(root);
    } catch (_) {
      return '详情字段异常';
    }
  }

  static String _detailFieldSummary(dynamic root) {
    dynamic node = root;
    if (node is List && node.isNotEmpty) node = node.first;
    if (node is Map) {
      // Unwrap a {list:[item]} / {data:item} envelope one level.
      for (final key in const ['list', 'data', 'result', 'vods', 'items']) {
        final v = node[key];
        if (v is List && v.isNotEmpty && v.first is Map) {
          node = v.first;
          break;
        }
        if (v is Map && v.isNotEmpty) {
          node = v;
          break;
        }
      }
    }
    if (node is! Map) return '详情不是对象';
    final map = node;

    int trimmedLength(String v) {
      var a = 0;
      var b = v.length;
      while (a < b && v.codeUnitAt(a) <= 0x20) {
        a++;
      }
      while (b > a && v.codeUnitAt(b - 1) <= 0x20) {
        b--;
      }
      return b - a;
    }

    String describe(dynamic v) {
      if (v == null) return '空';
      if (v is String) {
        final n = trimmedLength(v);
        return n == 0 ? '空' : '长$n';
      }
      if (v is List) return v.isEmpty ? '空' : '数组${v.length}项';
      if (v is Map) return v.isEmpty ? '空' : '对象${v.length}字段';
      // Small numbers/booleans are safe to show and are exactly
      // what distinguishes parse:1/jx:1 from parse:0 in a toast.
      if (v is bool) return '$v';
      if (v is num && v.abs() < 100000) return '$v';
      return '有值';
    }

    String safeKey(Object? k) {
      if (k is! String) return '（异常字段名）';
      if (k.length > 64) return '（异常字段名）';
      final t = k.trim();
      if (t.isEmpty ||
          t.length > 40 ||
          t.contains('://') ||
          t.contains('?') ||
          t.contains('=') ||
          t.contains(RegExp(r'\s'))) {
        return '（异常字段名）';
      }
      return t;
    }

    const priority = [
      'vod_play_url',
      'vod_play_from',
      'vod_down_url',
      'vod_down_from',
      'play_url',
      'down_url',
      'download_url',
      'vod_pic',
      'vod_name',
      'vod_remarks',
      'vod_content',
    ];
    final entries = <String>[];
    final emitted = <String>{};
    void emit(Object? path, dynamic v) {
      if (entries.length >= 36) return;
      entries.add('${safeKey(path)}:${describe(v)}');
    }

    for (final key in priority) {
      if (map.containsKey(key)) {
        emit(key, map[key]);
        emitted.add(key);
      }
    }
    var scanned = 0;
    for (final e in map.entries) {
      if (entries.length >= 36 || ++scanned > 200) break;
      final key = e.key;
      if (key is String && emitted.contains(key)) continue;
      emit(key, e.value);
      // Expand one nesting level so a buried play field shows up.
      final v = e.value;
      final prefix = key is String && key.length <= 40 ? key : '字段';
      if (v is Map) {
        for (final sub in v.entries.take(8)) {
          emit('$prefix.${safeKey(sub.key)}', sub.value);
        }
      } else if (v is List && v.isNotEmpty && v.first is Map) {
        for (final sub in (v.first as Map).entries.take(8)) {
          emit('$prefix[].${safeKey(sub.key)}', sub.value);
        }
      }
    }
    var summary = entries.join(' ');
    if (summary.length > 360) summary = '${summary.substring(0, 360)}…';
    return summary.isEmpty ? '详情无字段' : summary;
  }

  /// No-line error text with the field inventory attached, shared
  /// by every engine so the toast itself says what the site sent.
  /// No 「可换个站点」 suffix: the caller (vod_tab) appends that
  /// advice itself, and having it in both places produced the
  /// duplicated 「可换个站点，可换个站点」 toast (v0.23). The
  /// site's own msg goes right after the head so it survives the
  /// toast's length cap.
  static String noLineMessage(dynamic detailRoot, {String prefix = ''}) {
    final head = prefix.isEmpty
        ? '该影片在站点上没有可播放线路（已扫描全部详情字段，未找到播放或网盘链接）'
        : prefix;
    return detailEmptyMessage(detailRoot, head: head);
  }

  /// Empty-detail error text: [head] + the site's readable msg
  /// (when it sent one) + the field inventory. Shared by every
  /// engine's detail path so MacCMS / remote / spider / drpy all
  /// phrase the same reply the same way, with no duplicated
  /// 「可换个站点」 (the UI layer adds that advice once).
  static String detailEmptyMessage(dynamic detailRoot, {required String head}) {
    final msg = detailMsgText(detailRoot);
    final hint = msg.isEmpty ? '' : '（站点提示：$msg）';
    return '$head$hint。站点返回字段：${detailFieldSummary(detailRoot)}';
  }

  /// The site's own msg/message text from a detail reply, made
  /// safe for a toast: HTML/control chars stripped, whitespace
  /// collapsed, embedded URLs reduced to scheme+host (a msg that
  /// is really a tokened link must not leak its query), hard
  /// truncated so a hostile/huge msg cannot flood the UI.
  /// Generic success notices （数据列表/success/…) return '' —
  /// they tell the user nothing.
  static String detailMsgText(dynamic root) {
    try {
      for (final map in _detailCandidateMaps(root)) {
        for (final key in const [
          'msg',
          'message',
          'errmsg',
          'error',
          'tips',
          '提示',
        ]) {
          final v = map[key];
          if (v is! String) continue;
          final text = _sanitizeMsgText(v);
          if (text.isNotEmpty) return text;
        }
      }
    } catch (_) {
      // Error-path helper: never throw.
    }
    return '';
  }

  static String _sanitizeMsgText(String raw) {
    var text = unescapeDetailText(
      raw.length > 4096 ? raw.substring(0, 4096) : raw,
    );
    text = text
        .replaceAll(RegExp(r'<[^>]*>'), ' ')
        .replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ')
        .replaceAllMapped(
          RegExp(r'https?://([^\s/?#]+)[^\s]*', caseSensitive: false),
          (m) => '链接(${m.group(1)})',
        )
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    const generic = {
      '数据列表',
      'success',
      'ok',
      '成功',
      '获取成功',
      '请求成功',
      '操作成功',
      'successfully',
    };
    if (text.isEmpty || generic.contains(text.toLowerCase())) return '';
    if (RegExp(r'^\d+$').hasMatch(text)) return '';
    return text.length > 80 ? '${text.substring(0, 80)}…' : text;
  }

  /// Line flag stamped on episodes synthesised from a parse/jx
  /// detail reply whose target is a play page: playback feeds the
  /// page to the configured parse interfaces (rotation) and the
  /// page scraper, exactly like a spider `parse:1` hand-back.
  static const parseLineFlag = '解析线路';

  /// Line flag for the site's own parse/jx interface address
  /// combined with the play page (`interface + encoded page`).
  /// Engines skip their own play() for this flag — the URL is
  /// already a resolver address, so the scrape/parse chain takes
  /// it directly instead of nesting it in another play request.
  static const siteParseLineFlag = '站点解析';

  /// Episodes from a parse/jx-type detail reply (v0.23): the
  /// detail endpoint answered with a playerContent-shaped payload
  /// — `list` empty/absent, but `parse`/`jx` flags or interface
  /// addresses plus a page/direct address in
  /// `url`/`play`/`data`/`result`/`urls` (or a URL inside `msg`,
  /// or the entry's own page address as [fallbackPageUrl]) —
  /// instead of a vod item. 蜗牛｜4K answered exactly this shape
  /// (`list:空 msg:长27 parse:有值 jx:有值`) and every film was
  /// reported line-less.
  ///
  /// Construction, so the existing playback chain consumes it:
  /// - page address -> one [parseLineFlag] episode, needsResolve,
  ///   so site play() / parse-interface rotation / page scrape
  ///   resolve it to a direct stream at play time;
  /// - each site parse/jx interface address (cap 4) -> one
  ///   [siteParseLineFlag] episode `interface + encoded page`,
  ///   needsResolve, as an extra selectable/auto-rotated line;
  /// - direct media address with no parse flag -> plain episode;
  /// - play-string values (`$$$`/`#`/`$`) -> normal play-string
  ///   episodes; pan share addresses keep their pan marking.
  ///
  /// Returns [] when the reply carries no usable address (e.g.
  /// parse/jx flags with only a msg): the caller then reports
  /// [detailEmptyMessage], which surfaces that msg. A msg/fallback
  /// address is only used when a parse/jx signal is present, so an
  /// ordinary empty detail never fabricates a line from a help
  /// link or the list entry.
  static List<Episode> parseTypeDetailEpisodes(
    dynamic root, {
    String baseUrl = '',
    String fallbackPageUrl = '',
  }) {
    try {
      return _parseTypeDetailEpisodes(
        root,
        baseUrl: baseUrl,
        fallbackPageUrl: fallbackPageUrl,
      );
    } catch (_) {
      return const [];
    }
  }

  static List<Episode> _parseTypeDetailEpisodes(
    dynamic root, {
    required String baseUrl,
    required String fallbackPageUrl,
  }) {
    final maps = _detailCandidateMaps(root);
    if (maps.isEmpty) return const [];

    bool flagTruthy(dynamic v) =>
        v == true ||
        (v is num && v != 0) ||
        (v is String &&
            const {'1', 'true', 'yes'}.contains(v.trim().toLowerCase()));
    bool flagPresent(dynamic v) =>
        v != null && !(v is String && v.trim().isEmpty);

    var parseSignal = false;
    var parseTruthy = false;
    final interfaces = <String>[];
    final headers = <String, String>{};
    String flagHint = '';

    void addInterface(String raw) {
      final u = resolveSiteUrl(raw.trim(), baseUrl: baseUrl);
      if (u.isEmpty ||
          u.length > 4096 ||
          interfaces.contains(u) ||
          interfaces.length >= 4) {
        return;
      }
      interfaces.add(u);
    }

    // A parse/jx string is an interface prefix when it carries a
    // target parameter slot (`?url=`, trailing `=`/`?`/`&`, or a
    // `{url}` placeholder); a bare address is kept aside as a
    // possible page address instead of being glued to the page.
    final bareParseAddresses = <String>[];
    void collectParseValue(dynamic v, int depth) {
      if (depth > 2 || v == null) return;
      if (v is List) {
        for (final e in v.take(8)) {
          collectParseValue(e, depth + 1);
        }
        return;
      }
      if (v is Map) {
        collectParseValue(v['url'] ?? v['link'] ?? v['href'], depth + 1);
        return;
      }
      if (v is! String) return;
      final t = unescapeDetailText(v).trim();
      if (t.isEmpty || t.length > 4096 || t.contains(RegExp(r'\s'))) return;
      if (t.contains('{url}') ||
          t.contains('url=') ||
          t.endsWith('=') ||
          t.endsWith('?') ||
          t.endsWith('&')) {
        addInterface(t);
      } else if (t.startsWith('http') || looksLikeDomainUrl(t)) {
        bareParseAddresses.add(t);
      }
    }

    for (final map in maps) {
      for (final key in const [
        'parse',
        'jx',
        'jiexi',
        'parseUrl',
        'jxUrl',
        'parse_url',
        'jx_url',
        'parses',
      ]) {
        if (!map.containsKey(key)) continue;
        final v = map[key];
        if (flagPresent(v)) parseSignal = true;
        if (flagTruthy(v)) parseTruthy = true;
        collectParseValue(v, 0);
      }
      headers.addAll(HeaderUtils.parseBlob(map['header']));
      headers.addAll(HeaderUtils.parseBlob(map['headers']));
      if (flagHint.isEmpty) {
        for (final key in const ['flag', 'from', 'source']) {
          final v = map[key];
          if (v is String &&
              v.trim().isNotEmpty &&
              v.trim().length <= 32 &&
              !v.contains('://')) {
            flagHint = v.trim();
            break;
          }
        }
      }
    }
    if (interfaces.isNotEmpty) parseSignal = true;

    // Play-string payload hiding in play/data/result: normal
    // episodes, no synthesis needed.
    for (final map in maps) {
      for (final key in const ['play', 'data', 'result', 'vod_play_url']) {
        final v = map[key];
        if (v is String &&
            (v.contains(r'$$$') || (v.contains(r'$') && v.contains('#')))) {
          final eps = episodesFromPlayUrl(
            v,
            playFrom: flagHint.isNotEmpty ? flagHint : parseLineFlag,
          );
          if (eps.isNotEmpty) {
            // Catalog play-string parsing leaves http page
            // addresses needsResolve=false; in a parse-type reply
            // they are play pages for the parse/scrape chain.
            return [
              for (final ep in eps)
                ep.copyWith(
                  needsResolve:
                      ep.needsResolve ||
                      parseTruthy ||
                      (ep.url.startsWith('http') && !looksLikeMediaUrl(ep.url)),
                ),
            ];
          }
        }
      }
    }

    // Page/direct address candidates, most explicit first.
    final candidates = <String>[];
    void addCandidate(String raw) {
      final t = unescapeDetailText(raw).trim();
      if (t.isEmpty || t.length > 8192) return;
      if (!candidates.contains(t)) candidates.add(t);
    }

    for (final map in maps) {
      for (final key in const [
        'url',
        'playUrl',
        'play_url',
        'link',
        'src',
        'href',
        'play',
        'data',
        'result',
      ]) {
        final v = map[key];
        if (v is String) addCandidate(v);
      }
      final urls = map['urls'];
      if (urls is List) {
        for (final u in urls.take(8)) {
          if (u is String) {
            addCandidate(u);
          } else if (u is Map) {
            final inner = u['url'] ?? u['link'];
            if (inner is String) addCandidate(inner);
          }
        }
      }
    }
    // Bare parse/jx addresses are last-resort targets only: they
    // may be interface roots, so they never become alternates.
    final explicitCount = candidates.length;
    candidates.addAll(bareParseAddresses);
    if (parseSignal) {
      // A URL inside msg, then the entry's own page address: only
      // with a parse/jx signal, so neither fabricates a line for
      // an ordinary empty detail.
      for (final map in maps) {
        for (final key in const ['msg', 'message']) {
          final v = map[key];
          if (v is String) {
            final m = RegExp(
              r'https?://[^\s"<>，。；;、）)\]]+',
              caseSensitive: false,
            ).firstMatch(unescapeDetailText(v));
            if (m != null) {
              final u = m.group(0)!;
              // An interface address in msg (`…?url=`) combines
              // with the page/fallback instead of posing as it.
              if (u.contains('url=') || u.endsWith('=')) {
                addInterface(u);
              } else {
                addCandidate(u);
              }
            }
          }
        }
      }
      if (fallbackPageUrl.trim().isNotEmpty) {
        addCandidate(fallbackPageUrl);
      }
    }
    if (candidates.isEmpty) return const [];

    // First usable address wins as the page/direct target; extra
    // distinct http addresses become backup alternates.
    String target = '';
    var targetHeaders = const <String, String>{};
    final alternates = <String>[];
    for (var ci = 0; ci < candidates.length; ci++) {
      var value = candidates[ci];
      // Prose wrapping a link: keep the link.
      if (value.contains(RegExp(r'\s'))) {
        final m = RegExp(
          r'https?://[^\s"<>，。；;、）)\]]+',
          caseSensitive: false,
        ).firstMatch(value);
        if (m == null) continue;
        value = m.group(0)!;
      }
      final (clean, suffixHeaders) = HeaderUtils.splitUrlSuffix(value);
      final resolved = resolveSiteUrl(clean, baseUrl: baseUrl);
      final usable =
          resolved.startsWith('http') ||
          resolved.startsWith('magnet:') ||
          resolved.startsWith('ed2k://') ||
          PanShare.detect(clean) != null;
      if (usable && resolved.isNotEmpty) {
        if (target.isEmpty) {
          target = resolved;
          targetHeaders = suffixHeaders;
        } else if (ci < explicitCount &&
            resolved != target &&
            alternates.length < 4) {
          alternates.add(resolved);
        }
        continue;
      }
      // Opaque play id (spider/drpy/remote play() consumes it):
      // only under a parse/jx signal, never from a bare id field.
      if (target.isEmpty &&
          parseSignal &&
          clean.length >= 4 &&
          clean.length <= 2048 &&
          RegExp(r'^[A-Za-z0-9][A-Za-z0-9_\-./:?=&%+~]*$').hasMatch(clean) &&
          !_placeholderValues.contains(clean.toLowerCase())) {
        target = clean;
        targetHeaders = suffixHeaders;
      }
    }
    if (target.isEmpty) return const [];

    final epHeaders = {...headers, ...targetHeaders};
    final isDirect = looksLikeMediaUrl(target) && !parseTruthy;
    final episodes = <Episode>[
      PanShare.markEpisode(
        Episode(
          name: '播放',
          url: target,
          alternates: alternates,
          headers: epHeaders,
          flag: flagHint.isNotEmpty ? flagHint : parseLineFlag,
          needsResolve: !isDirect,
        ),
        flag: flagHint,
      ),
    ];
    // Site-declared parse interfaces as extra lines, combined the
    // same way the configured parses are called
    // (`interface + encodeComponent(page)`).
    if (target.startsWith('http')) {
      for (final iface in interfaces) {
        final combined = iface.contains('{url}')
            ? iface.replaceAll('{url}', Uri.encodeComponent(target))
            : '$iface${Uri.encodeComponent(target)}';
        if (combined == target || combined.length > 8192) continue;
        episodes.add(
          Episode(
            name: '播放',
            url: combined,
            headers: epHeaders,
            flag: siteParseLineFlag,
            needsResolve: true,
          ),
        );
      }
    }
    return episodes;
  }

  /// True when a detail reply is parse/jx-shaped (parse/jx key
  /// present in the root or one nested level), even if it carried
  /// no usable address — lets the error say so instead of the
  /// generic 没有详情.
  static bool isParseTypeDetail(dynamic root) {
    try {
      for (final map in _detailCandidateMaps(root)) {
        for (final key in const ['parse', 'jx', 'jiexi']) {
          final v = map[key];
          if (v != null && !(v is String && v.trim().isEmpty)) return true;
        }
      }
    } catch (_) {}
    return false;
  }

  /// Root map plus one/two nested envelope levels
  /// (`data`/`result`/`play`/first list item), bounded and
  /// cycle-safe, for the parse-type detail helpers above.
  static List<Map<String, dynamic>> _detailCandidateMaps(dynamic root) {
    final out = <Map<String, dynamic>>[];
    final seen = <Object>{};
    void add(dynamic v, int depth) {
      if (out.length >= 12 || depth > 2) return;
      if (v is Map) {
        if (!seen.add(v)) return;
        out.add(v.map((k, val) => MapEntry(k.toString(), val)));
        for (final key in const [
          'data',
          'result',
          'play',
          'vod',
          'video',
          'detail',
        ]) {
          add(v[key], depth + 1);
        }
        for (final key in const ['list', 'items', 'vods']) {
          final l = v[key];
          if (l is List && l.isNotEmpty) add(l.first, depth + 1);
        }
      } else if (v is List && v.isNotEmpty) {
        add(v.first, depth + 1);
      }
    }

    add(root, 0);
    return out;
  }

  /// Unwrap one level of CatVod / wrapper nesting: sites may live
  /// under `video`/`vod`/`data`/`config`, lives under `live`, and a
  /// few configs rename the keys (`site`, `vodSites`).
  static Map<String, dynamic> _effectiveRoot(Map<String, dynamic> root) {
    final eff = Map<String, dynamic>.of(root);
    for (final key in ['data', 'video', 'vod', 'config', 'tvbox']) {
      final v = root[key];
      if (v is Map) {
        v.forEach((k, value) => eff.putIfAbsent(k.toString(), () => value));
      }
    }
    if (!eff.containsKey('sites')) {
      for (final key in ['site', 'vodSites', 'vod_sites']) {
        if (eff[key] is List) {
          eff['sites'] = eff[key];
          break;
        }
      }
    }
    if (!eff.containsKey('lives')) {
      final live = eff['live'];
      if (live is List) {
        eff['lives'] = live;
      } else if (live is Map) {
        if (live['lives'] is List) {
          eff['lives'] = live['lives'];
        } else if (live.containsKey('channels') || live.containsKey('url')) {
          eff['lives'] = [live];
        }
      }
    }
    return eff;
  }

  // ------------------------------------------------------------------
  // TVBox
  // ------------------------------------------------------------------

  static JsonParseResult _parseTvBox(
    Map<String, dynamic> root,
    String sourceId, {
    String baseUrl = '',
  }) {
    final entries = <MediaEntry>[];
    final notes = <String>[];
    final epgUrls = <String>[];
    void addEpg(dynamic raw) {
      if (raw == null) return;
      for (final part in raw.toString().split(RegExp(r'[\s,;]+'))) {
        final u = _templateUrl(part);
        if (u.contains('://') && !epgUrls.contains(u)) epgUrls.add(u);
      }
    }

    addEpg(root['epg'] ?? root['epgUrl'] ?? root['epg_url']);

    for (final live in _asMapList(root['lives'])) {
      final name = _str(live, ['name', 'title']);
      // Anti-hotlink headers declared on the live source itself
      // (`ua` / `header` fields); channels may override per-channel.
      final liveHeaders = HeaderUtils.fromConfigMap(live);
      final liveLogo = _str(live, ['logo', 'pic', 'icon']);
      addEpg(live['epg'] ?? live['epgUrl'] ?? live['epg_url']);
      final channels = _channelList(live['channels']);
      if (channels != null) {
        for (final c in channels) {
          final title = _str(c, ['name', 'title']);
          addEpg(c['epg'] ?? c['epgUrl'] ?? c['epg_url']);
          final cleaned = <(String, Map<String, String>)>[];
          for (final rawUrl in _channelUrls(c['urls'] ?? c['url'])) {
            final (url, headers) = HeaderUtils.splitUrlSuffix(rawUrl);
            final normalized = normalizePlayUrl(url);
            if (!_isAddress(normalized)) continue;
            if (cleaned.any((e) => e.$1 == normalized)) continue;
            cleaned.add((normalized, headers));
          }
          if (cleaned.isEmpty) continue;
          final chHeaders = {
            ...liveHeaders,
            ...HeaderUtils.fromConfigMap(c),
            for (final (_, h) in cleaned) ...h,
          };
          final displayTitle = title.isEmpty ? '未命名频道' : title;
          final poster = _posterFor(
            _str(c, ['logo', 'pic', 'icon']),
            liveLogo,
            displayTitle,
          );
          final tvgId = _str(c, ['tvg-id', 'tvgId', 'tvg_id', 'epgId']);
          entries.add(
            MediaEntry(
              id: '$sourceId|tvbox|$displayTitle|${cleaned.first.$1}',
              title: displayTitle,
              url: cleaned.first.$1,
              kind: MediaKind.live,
              poster: poster,
              group: name.isEmpty ? 'TVBox 直播' : name,
              sourceId: sourceId,
              tvgId: tvgId.isEmpty ? null : tvgId,
              headers: chHeaders,
              episodes: [
                Episode(
                  name: '播放',
                  url: cleaned.first.$1,
                  alternates: cleaned.skip(1).map((e) => e.$1).toList(),
                  headers: chHeaders,
                ),
              ],
            ),
          );
        }
      } else {
        final (url, urlHeaders) = HeaderUtils.splitUrlSuffix(
          _str(live, ['url', 'api']),
        );
        final normalized = normalizePlayUrl(url);
        if (_isAddress(normalized)) {
          // A playlist URL; libmpv can open M3U playlists directly, and
          // the user can also add it as its own subscription.
          final displayName = name.isEmpty ? 'TVBox 直播列表' : name;
          entries.add(
            MediaEntry(
              id: '$sourceId|tvbox-live|$normalized',
              title: displayName,
              url: normalized,
              kind: MediaKind.live,
              poster: _posterFor('', liveLogo, displayName),
              group: 'TVBox 直播',
              sourceId: sourceId,
              headers: {...liveHeaders, ...urlHeaders},
            ),
          );
        }
      }
    }

    // Spider jar declaration: "https://…/spider.jar;md5=xxxx" (the
    // md5 part optional). Attached to every site; a site-level `jar`
    // field overrides it. The jar is only ever loaded after the user
    // enables Spider jar support and approves this exact jar.
    final (spiderJarUrl, spiderJarMd5) = parseSpiderField(
      root['spider']?.toString() ?? '',
      baseUrl: baseUrl,
    );

    // Config-level vip flags (v0.27): root `flags` list is what
    // mainstream players hand to spider playerContent as
    // vipFlags; attach to every site (site `flag` merges in).
    final configFlags = _stringList(root['flags'] ?? root['flag']);
    final sites = <VodSite>[];
    for (final m in _asMapList(root['sites'])) {
      var api = _str(m, ['api', 'url']);
      if (api.startsWith('//')) api = 'https:$api';
      // Relative collect/rule paths resolve against the config URL.
      if (baseUrl.isNotEmpty &&
          api.isNotEmpty &&
          !api.startsWith('http') &&
          !api.toLowerCase().startsWith('csp_') &&
          (api.contains('/') || api.contains('.'))) {
        api = Uri.parse(baseUrl).resolve(api).toString();
      }
      final name = _str(m, ['name', 'key']);
      final key = _str(m, ['key']);
      final extRaw = m['ext'];
      sites.add(
        VodSite(
          key: key.isEmpty ? '$sourceId|$name|$api' : '$sourceId|$key',
          name: name.isEmpty ? '未命名站点' : name,
          api: api,
          type: _intValue(m['type'], 3),
          sourceId: sourceId,
          headers: {
            // ext may be a JSON *string* carrying header/ua — that
            // shape used to drop them, so detail requests went out
            // without the site's UA/Cookie and pan sites answered
            // with empty play fields (v0.21).
            ...HeaderUtils.fromConfigMap(_extMap(extRaw)),
            ...HeaderUtils.fromConfigMap(m),
          },
          ext: resolveExtPaths(_extString(extRaw), baseUrl: baseUrl),
          searchable: _boolField(m['searchable'], true),
          // quickSearch defaults to 1 upstream; an explicit
          // 0 (drpy templates) stays 0.
          quickSearch: _boolField(m['quickSearch'], true),
          // changeable tri-state: 0 config-locked, 1
          // switchable (default), 2 user-closed.
          changeable: VodSite.normalizeChangeable(m['changeable']),
          filterable: _boolField(m['filterable'], true),
          categories: _categories(m['categories']),
          // Site jar overrides the global spider as a pair (v0.28.1):
          // inheriting the global md5 for a site-level jar URL made
          // ensureJar reject the download on md5 mismatch.
          jarUrl: () {
            final (u, _) = parseSpiderField(_str(m, ['jar']), baseUrl: baseUrl);
            return u.isNotEmpty ? u : spiderJarUrl;
          }(),
          jarMd5: () {
            final (u, d) = parseSpiderField(_str(m, ['jar']), baseUrl: baseUrl);
            return u.isNotEmpty ? d : spiderJarMd5;
          }(),
          vipFlags: {
            ...configFlags,
            ..._stringList(m['flag'] ?? m['flags']),
          }.toList(),
          // playerType and friends are deliberately ignored.
        ),
      );
    }

    final parses = _parseInterfaces(root, sourceId);

    // Multi-warehouse: only when there are no sites of our own —
    // alongside sites, `urls` means something else in some configs.
    var warehouses = const <WarehouseRef>[];
    if (sites.isEmpty) {
      warehouses = _dedupeWarehouses([
        ..._warehousesFrom(root['urls']),
        ..._warehousesFrom(root['storeHouse'] ?? root['storehouse']),
      ]);
    }

    if (sites.isNotEmpty) {
      notes.add(_sitesNote(sites));
    }
    if (parses.isNotEmpty) {
      final aggregates = parses.where((p) => p.isAggregate).length;
      notes.add(
        '含 ${parses.length} 个解析接口（parses'
        '${aggregates > 0 ? '，含 $aggregates 个聚合标记，播放时自动展开' : ''}'
        '），播放时可选用。',
      );
    }
    if (warehouses.isNotEmpty) {
      notes.add('多仓配置：含 ${warehouses.length} 个子仓，可在订阅卡片「仓库选择」里勾选启用的仓库。');
    }
    if (epgUrls.isNotEmpty) {
      notes.add('含 ${epgUrls.length} 个 EPG 节目单地址。');
    }
    if (spiderJarUrl.isNotEmpty) {
      notes.add(
        '配置声明了 spider jar（$spiderJarUrl'
        '${spiderJarMd5.isEmpty ? '' : '，md5 $spiderJarMd5'}）；'
        '在设置开启「Spider jar 支持」并确认后，jar 站点可用。',
      );
    }
    final extras = _parseExtras(root, baseUrl: baseUrl);
    if (!extras.isEmpty) {
      final inline = TvBoxConfigExtras.fields
          .map((f) => extras.listOf(f).length)
          .fold(0, (a, b) => a + b);
      notes.add(
        '含顶层 proxy/rules/doh/headers 配置'
        '${inline > 0 ? ' $inline 条' : ''}'
        '${extras.pendingRefs.isNotEmpty ? '，另有 ${extras.pendingRefs.length} 个外链待拉取合并' : ''}'
        '。',
      );
    }
    final warehouseOnly =
        warehouses.isNotEmpty && sites.isEmpty && entries.isEmpty;
    return JsonParseResult(
      entries,
      formatLabel: warehouseOnly ? 'TVBox 多仓配置' : 'TVBox 配置',
      notes: notes,
      sites: sites,
      parses: parses,
      warehouses: warehouses,
      epgUrls: epgUrls,
      extras: extras,
    );
  }

  /// Resolve relative path segments in a spider `ext` against the
  /// config URL (v0.28.1, FongMi Decoder.getExt behaviour): exts
  /// like `./lib/wogg.json` or
  /// `token$$$./lib/token.json$$$1` only work when the spider
  /// receives an absolute URL. Segments that are not relative
  /// paths (URLs, `file://…`, plain flags) pass through verbatim.
  static String resolveExtPaths(String ext, {String baseUrl = ''}) {
    if (ext.isEmpty || baseUrl.trim().isEmpty) return ext;
    if (ext.trimLeft().startsWith('{') || ext.trimLeft().startsWith('[')) {
      return ext;
    }
    return ext
        .split(r'$$$')
        .map((segment) {
          final s = segment.trim();
          if (s.startsWith('./') || s.startsWith('../')) {
            final resolved = resolveSiteUrl(s, baseUrl: baseUrl);
            return resolved.isEmpty ? segment : resolved;
          }
          return segment;
        })
        .join(r'$$$');
  }

  /// Parse a TVBox `spider`/`jar` field: `url;md5=xxxx`,
  /// `url;md5;xxxx`, `url;xxxx` or a bare URL. Relative jar paths
  /// (`./jar/fty.jar`, common in FongMi configs) resolve against
  /// [baseUrl] (v0.28.1). Returns (url, md5-lowercase).
  static (String, String) parseSpiderField(String raw, {String baseUrl = ''}) {
    final text = raw.trim();
    if (text.isEmpty) return ('', '');
    final parts = text.split(';').map((e) => e.trim()).toList();
    var url = parts.first;
    if (url.startsWith('//')) url = 'https:$url';
    if (!url.contains('://') && baseUrl.trim().isNotEmpty) {
      final resolved = resolveSiteUrl(url, baseUrl: baseUrl);
      if (resolved.isNotEmpty) url = resolved;
    }
    var md5 = '';
    for (final part in parts.skip(1)) {
      final lower = part.toLowerCase();
      if (lower.startsWith('md5=')) {
        md5 = part.substring(4).trim().toLowerCase();
      } else if (RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(part)) {
        md5 = part.toLowerCase();
      }
    }
    return (url, md5);
  }

  static String _sitesNote(List<VodSite> sites) {
    const order = [
      SiteKind.maccmsJson,
      SiteKind.maccmsXml,
      SiteKind.remote,
      SiteKind.xpath,
      SiteKind.drpy,
      SiteKind.collectProbe,
    ];
    final counts = <SiteKind, int>{};
    for (final s in sites) {
      counts[s.kind] = (counts[s.kind] ?? 0) + 1;
    }
    final usable = sites.where((s) => s.supported).length;
    final jar = counts[SiteKind.jar] ?? 0;
    final unknown = counts[SiteKind.unknown] ?? 0;
    final breakdown = [
      for (final kind in order)
        if ((counts[kind] ?? 0) > 0)
          '${sites.firstWhere((s) => s.kind == kind).kindLabel} ${counts[kind]}',
    ].join('、');
    final tail = [
      if (jar > 0) 'jar 站点 $jar 个（开启 Spider jar 支持后可用）',
      if (unknown > 0) '未知类型 $unknown 个暂不支持',
    ].join('；');
    if (usable == 0) {
      return 'TVBox 配置含 ${sites.length} 个点播站点，暂无可直接浏览的站点'
          '${tail.isEmpty ? '' : '（$tail）'}。';
    }
    return 'TVBox 配置含 ${sites.length} 个点播站点，其中 $usable 个可用'
        '（$breakdown），已接入点播页可直接浏览/搜索/播放'
        '${tail.isEmpty ? '' : '；$tail'}。';
  }

  static List<ParseInterface> _parseInterfaces(
    Map<String, dynamic> root,
    String sourceId,
  ) {
    final out = <ParseInterface>[];
    for (final m in _asMapList(root['parses'] ?? root['parse'])) {
      final url = _str(m, ['url', 'api']);
      // A url-less entry is only meaningful as an aggregate
      // strategy: FongMi type:4 parallel (and classic
      // type:2/3 markers whose word went missing). Ordinary
      // type:0/1 entries without an address are junk.
      if (url.isEmpty && ![2, 3, 4].contains(_intValue(m['type'], 0))) {
        continue;
      }
      final ext = _extMap(m['ext']);
      final headers = <String, String>{
        ...HeaderUtils.fromConfigMap(m),
        ...HeaderUtils.parseBlob(ext['header'] ?? ext['headers']),
      };
      final ua = ext['ua'] ?? ext['userAgent'];
      if (ua != null && ua.toString().trim().isNotEmpty) {
        headers['User-Agent'] = ua.toString().trim();
      }
      out.add(
        ParseInterface(
          name: _str(m, ['name', 'title']).isEmpty
              ? '解析接口${out.length + 1}'
              : _str(m, ['name', 'title']),
          // Aggregate markers (Demo/Web/Parallel/Sequence + suffix,
          // v0.25) are kept verbatim: they are expansion strategies
          // for planParses, never request addresses.
          url: url.startsWith('//') ? 'https:$url' : url.trim(),
          type: _intValue(m['type'], 0),
          headers: headers,
          flags: _stringList(ext['flag'] ?? ext['flags'] ?? m['flag']),
          sourceId: sourceId,
        ),
      );
    }
    // Same interface repeated inside one config (or one marker per
    // nested copy) collapses here; cross-source duplicates are
    // deduped again at plan time.
    return dedupeParseInterfaces(out);
  }

  /// Split one top-level extras value into inline objects and
  /// pending external refs (v0.28.13). Shapes: array of
  /// objects, array mixing objects and string URLs, a bare
  /// string URL, a single object, or a JSON-stringified array.
  /// Relative string URLs resolve against [baseUrl] (the
  /// config URL, or the fetched ref's own URL); unresolvable
  /// or non-URL strings are dropped, never an error.
  static (List<Map<String, dynamic>>, List<ConfigExternalRef>) _extrasFromValue(
    String field,
    dynamic raw, {
    String baseUrl = '',
  }) {
    final objects = <Map<String, dynamic>>[];
    final refs = <ConfigExternalRef>[];
    void addString(String s) {
      final t = s.trim();
      if (t.isEmpty) return;
      if (t.startsWith('[') || t.startsWith('{')) {
        try {
          final (objs, nested) = _extrasFromValue(
            field,
            decodeTolerant(t),
            baseUrl: baseUrl,
          );
          objects.addAll(objs);
          refs.addAll(nested);
          return;
        } catch (_) {
          return; // not JSON: not a ref either
        }
      }
      final resolved = resolveSiteUrl(t, baseUrl: baseUrl);
      if (resolved.startsWith('http://') || resolved.startsWith('https://')) {
        final ref = ConfigExternalRef(field, resolved);
        if (!refs.contains(ref)) refs.add(ref);
      }
    }

    if (raw is List) {
      for (final e in raw) {
        if (e is Map) {
          objects.add(e.cast<String, dynamic>());
        } else if (e is String) {
          addString(e);
        }
      }
    } else if (raw is Map) {
      objects.add(raw.cast<String, dynamic>());
    } else if (raw is String) {
      addString(raw);
    }
    return (objects, refs);
  }

  /// Top-level `proxy`/`rules`/`doh`/`headers` of a TVBox
  /// config, inline + pending external refs.
  static TvBoxConfigExtras _parseExtras(
    Map<String, dynamic> root, {
    String baseUrl = '',
  }) {
    final lists = <String, List<Map<String, dynamic>>>{};
    final refs = <ConfigExternalRef>[];
    for (final field in TvBoxConfigExtras.fields) {
      if (!root.containsKey(field)) continue;
      final (objects, fieldRefs) = _extrasFromValue(
        field,
        root[field],
        baseUrl: baseUrl,
      );
      lists[field] = objects;
      refs.addAll(fieldRefs);
    }
    return TvBoxConfigExtras(
      proxy: lists['proxy'] ?? const [],
      rules: lists['rules'] ?? const [],
      doh: lists['doh'] ?? const [],
      headers: lists['headers'] ?? const [],
      pendingRefs: refs,
    );
  }

  /// Warehouse entries from `urls` / `storeHouse` in any of their
  /// shapes: `[{name,url}]`, `["https://…"]`, a single string, or a
  /// `{name: url}` map. Names are kept for the warehouse picker;
  /// unnamed entries fall back to the URL host.
  static List<WarehouseRef> _warehousesFrom(dynamic raw) {
    final out = <WarehouseRef>[];
    void add(String u, [String name = '']) {
      final t = u.trim();
      if (!(t.startsWith('http://') ||
          t.startsWith('https://') ||
          t.startsWith('//'))) {
        return;
      }
      final url = t.startsWith('//') ? 'https:$t' : t;
      if (out.any((w) => w.url == url)) return;
      final label = name.trim().isNotEmpty
          ? name.trim()
          : (Uri.tryParse(url)?.host ?? url);
      out.add(WarehouseRef(name: label, url: url));
    }

    if (raw is String) {
      for (final part in raw.split(RegExp(r'[\s,;]+'))) {
        add(part);
      }
    } else if (raw is List) {
      for (final e in raw) {
        if (e is String) {
          add(e);
        } else if (e is Map) {
          add(
            (e['url'] ?? e['api'] ?? '').toString(),
            (e['name'] ?? e['title'] ?? '').toString(),
          );
        }
      }
    } else if (raw is Map) {
      if (raw.containsKey('url')) {
        add(
          raw['url'].toString(),
          (raw['name'] ?? raw['title'] ?? '').toString(),
        );
      } else {
        for (final entry in raw.entries) {
          final v = entry.value;
          if (v is String) add(v, entry.key.toString());
          if (v is Map) {
            add(
              (v['url'] ?? '').toString(),
              (v['name'] ?? entry.key).toString(),
            );
          }
        }
      }
    }
    return out;
  }

  static List<WarehouseRef> _dedupeWarehouses(List<WarehouseRef> all) {
    final seen = <String>{};
    return [
      for (final w in all)
        if (seen.add(w.url)) w,
    ];
  }

  /// A bare top-level list is a warehouse index when every element is
  /// a config URL or a `{name,url}` pair pointing at a non-media URL.
  /// Catalog lists (`{title,url:…m3u8}`, vod items) return null.
  static List<WarehouseRef>? _warehouseFromBareList(List<dynamic> list) {
    if (list.isEmpty) return null;
    final refs = <WarehouseRef>[];
    for (final e in list) {
      String? url;
      var name = '';
      if (e is String) {
        url = e.trim();
      } else if (e is Map) {
        final keys = e.keys.map((k) => k.toString()).toSet();
        if (!keys.every((k) => {'name', 'url', 'title'}.contains(k))) {
          return null;
        }
        url = (e['url'] ?? '').toString().trim();
        name = (e['name'] ?? e['title'] ?? '').toString().trim();
      } else {
        return null;
      }
      if (!(url.startsWith('http://') || url.startsWith('https://')) ||
          looksLikeMediaUrl(url)) {
        return null;
      }
      if (!refs.any((w) => w.url == url)) {
        refs.add(
          WarehouseRef(
            name: name.isNotEmpty ? name : (Uri.tryParse(url)?.host ?? url),
            url: url,
          ),
        );
      }
    }
    return refs.isEmpty ? null : refs;
  }

  // ------------------------------------------------------------------
  // Small tolerant readers
  // ------------------------------------------------------------------

  static List<Map<String, dynamic>> _asMapList(dynamic raw) {
    if (raw is List) {
      return [
        for (final e in raw)
          if (e is Map) e.cast<String, dynamic>(),
      ];
    }
    if (raw is Map) {
      // `{name: {...}}` or `{name: "url"}` shapes.
      return [
        for (final entry in raw.entries)
          if (entry.value is Map)
            {
              'name': entry.key.toString(),
              ...(entry.value as Map).cast<String, dynamic>(),
            }
          else if (entry.value is String)
            {'name': entry.key.toString(), 'url': entry.value},
      ];
    }
    return const [];
  }

  /// channels as a list of maps, or a `{频道名: urls}` map; null when
  /// the live entry has no channels at all (playlist-URL form).
  static List<Map<String, dynamic>>? _channelList(dynamic raw) {
    if (raw is List) {
      return [
        for (final e in raw)
          if (e is Map) e.cast<String, dynamic>(),
      ];
    }
    if (raw is Map) {
      return [
        for (final entry in raw.entries)
          if (entry.value is Map)
            {
              'name': entry.key.toString(),
              ...(entry.value as Map).cast<String, dynamic>(),
            }
          else
            {'name': entry.key.toString(), 'urls': entry.value},
      ];
    }
    return null;
  }

  /// Channel url field: a string, a list, or `#`-joined backup lines.
  static List<String> _channelUrls(dynamic raw) {
    final out = <String>[];
    void add(String s) {
      final t = s.trim();
      if (t.isEmpty) return;
      final parts = t.split('#');
      if (parts.length > 1 &&
          parts.every((p) => p.contains('://') || p.startsWith('//'))) {
        out.addAll(parts.map((p) => p.trim()));
      } else {
        out.add(t);
      }
    }

    if (raw is List) {
      for (final e in raw) {
        add(e.toString());
      }
    } else if (raw != null) {
      add(raw.toString());
    }
    return out;
  }

  static int _intValue(dynamic raw, int fallback) {
    if (raw is num) return raw.toInt();
    return int.tryParse(raw?.toString().trim() ?? '') ?? fallback;
  }

  /// TVBox booleans arrive as bool, 0/1, or "0"/"1"/"true".
  static bool _boolField(dynamic raw, bool fallback) {
    if (raw == null) return fallback;
    if (raw is bool) return raw;
    if (raw is num) return raw != 0;
    final s = raw.toString().trim().toLowerCase();
    if (s == '1' || s == 'true' || s == 'yes') return true;
    if (s == '0' || s == 'false' || s == 'no' || s.isEmpty) return false;
    return fallback;
  }

  static String _extString(dynamic raw) {
    if (raw == null) return '';
    if (raw is String) return raw.trim();
    if (raw is Map || raw is List) {
      try {
        return jsonEncode(raw);
      } catch (_) {
        return raw.toString();
      }
    }
    return raw.toString();
  }

  static Map<String, dynamic> _extMap(dynamic raw) {
    if (raw is Map) return raw.cast<String, dynamic>();
    if (raw is String && raw.trim().startsWith('{')) {
      try {
        final d = jsonDecode(raw);
        if (d is Map) return d.cast<String, dynamic>();
      } catch (_) {
        // not JSON: no fields to extract
      }
    }
    return const {};
  }

  static List<String> _stringList(dynamic raw) {
    if (raw is List) {
      return [
        for (final e in raw)
          if (e.toString().trim().isNotEmpty) e.toString().trim(),
      ];
    }
    if (raw is String && raw.trim().isNotEmpty) {
      return raw
          .split(RegExp(r'[,，、;；|]'))
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
    }
    return const [];
  }

  static List<String> _categories(dynamic raw) {
    if (raw is List) {
      return [
        for (final e in raw)
          if (e is Map)
            _str(e.cast<String, dynamic>(), ['name', 'title', 'type_name'])
          else
            e.toString().trim(),
      ].where((s) => s.isNotEmpty).toList();
    }
    return _stringList(raw);
  }

  static List<String> _dedupe(List<String> items) {
    final seen = <String>{};
    return [
      for (final i in items)
        if (seen.add(i)) i,
    ];
  }

  /// URL templates (`logo`/`epg` with `{name}` placeholders) must not
  /// have their braces percent-encoded; only fix the scheme.
  static String _templateUrl(String raw) {
    final t = raw.trim();
    if (t.startsWith('//')) return 'https:$t';
    if (!t.contains('://') && looksLikeDomainUrl(t)) return 'https://$t';
    return t;
  }

  static String? _posterFor(String own, String template, String title) {
    final raw = own.isNotEmpty ? own : template;
    if (raw.isEmpty) return null;
    final replaced = raw.replaceAll('{name}', Uri.encodeComponent(title));
    final u = _templateUrl(replaced);
    return u.contains('://') ? u : null;
  }

  /// Something the player can at least attempt: any `scheme://`,
  /// magnet (so the player can explain), or a relative media path.
  static bool _isAddress(String url) {
    final u = url.trim();
    if (u.isEmpty) return false;
    if (u.contains('://') || u.toLowerCase().startsWith('magnet:')) {
      return true;
    }
    return looksLikeMediaUrl(u);
  }

  static List<dynamic> _extractList(dynamic decoded) {
    if (decoded is List) return decoded;
    if (decoded is Map) {
      for (final key in [
        'items',
        'list',
        'data',
        'results',
        'videos',
        'vod_list',
      ]) {
        final v = decoded[key];
        if (v is List) return v;
        if (v is Map) {
          final nested = _extractList(v);
          if (nested.isNotEmpty) return nested;
        }
      }
      // Single object that is itself one item.
      if (decoded.containsKey('vod_name') || decoded.containsKey('title')) {
        return [decoded];
      }
    }
    return const [];
  }

  static String _str(Map<String, dynamic> m, List<String> keys) {
    for (final k in keys) {
      final v = m[k];
      if (v != null && v.toString().trim().isNotEmpty) {
        return v.toString().trim();
      }
    }
    return '';
  }

  // ------------------------------------------------------------------
  // Episodes from play_url
  // ------------------------------------------------------------------

  /// Public for the MacCMS client: `name$url#…` per source, sources
  /// separated by `$$$`, aligned by index into backup lines.
  ///
  /// Tolerated variants beyond the canonical form:
  /// - episodes separated by newlines instead of `#`;
  /// - several episodes space-separated on one line
  ///   (`第1集 https://a/1 第2集 https://a/2`, names may contain spaces
  ///   when the `#`/newline form is used);
  /// - missing episode names (bare URL list → 第N集）;
  /// - name and URL separated by space, `:`/`：` or `,` instead of `$`;
  /// - name on its own line, URL on the next;
  /// - `url|User-Agent=…` header suffixes;
  /// - thunder/qqdl/flashget wrappers, protocol-relative and
  ///   bare-domain URLs (via [normalizePlayUrl]);
  /// - relative paths kept as-is (no base to resolve against);
  /// - cloud-drive share lines （网盘）: share URL with/without
  ///   scheme, bare share id under a drive-naming flag, code in
  ///   `pwd=` or trailing text — marked via [PanShare] and kept as
  ///   their own episodes instead of being dropped or merged into
  ///   backup lines;
  /// - any other non-empty `name$value` line is retained raw with
  ///   needsResolve, so a film only reports 没有线路 when the site
  ///   truly gave nothing.
  static List<Episode> episodesFromPlayUrl(
    String playUrl, {
    String playFrom = '',
  }) => _episodesFromPlayUrl(playUrl, playFrom: playFrom);

  static List<Episode> _episodesFromPlayUrl(
    String playUrl, {
    String playFrom = '',
  }) {
    // v0.22 crash guard: bound the split/merge work. A legit
    // long series play string is well under 2M chars / 32 sources;
    // beyond that the tail is dropped rather than OOMing.
    if (playUrl.length > 2000000) playUrl = playUrl.substring(0, 2000000);
    final flags = playFrom.split(r'$$$');
    String flagAt(int i) => i < flags.length ? flags[i].trim() : '';
    // Multiple play sources separated by $$$; align by index so the
    // extra sources become backup lines of each episode. Each source
    // keeps its own flag: a drive-naming flag is what turns a bare
    // share id into a pan line, and an empty first source must not
    // shift flags onto the wrong lines.
    final sources = <(String, List<Episode>)>[];
    final parts = playUrl.split(r'$$$');
    for (var i = 0; i < parts.length && i < 32; i++) {
      final eps = _episodesFromSource(parts[i], flag: flagAt(i));
      if (eps.isNotEmpty) sources.add((flagAt(i), eps));
    }
    if (sources.isEmpty) return const [];

    bool isPanSource(List<Episode> eps) => eps.every((e) => e.isPanShare);
    final normal = [
      for (final s in sources)
        if (!isPanSource(s.$2)) s,
    ];
    final pan = [
      for (final s in sources)
        if (isPanSource(s.$2)) s,
    ];

    // Pan sources are whole-series share lines: merging one into
    // per-episode backup lines would bury it (and lose its drive
    // marking). Keep them as their own episodes after the aligned
    // normal lines. When every source is pan, fall through to the
    // usual alignment so extra drives become backup lines.
    final aligned = normal.isEmpty ? sources : normal;
    final perSource = [for (final s in aligned) s.$2];
    final primary = perSource.first;
    final placeholder = RegExp(r'^(播放|第\d+集)$');
    final merged = <Episode>[
      for (var i = 0; i < primary.length; i++)
        primary[i].copyWith(
          // A real name from a backup source beats a generated one.
          name: placeholder.hasMatch(primary[i].name)
              ? (perSource
                    .skip(1)
                    .where((s) => i < s.length)
                    .map((s) => s[i].name)
                    .firstWhere(
                      (n) => !placeholder.hasMatch(n),
                      orElse: () => primary[i].name,
                    ))
              : primary[i].name,
          flag: primary[i].flag.isNotEmpty ? primary[i].flag : aligned.first.$1,
          alternates: _dedupe([
            ...primary[i].alternates,
            for (final other in perSource.skip(1))
              if (i < other.length && other[i].url != primary[i].url)
                other[i].url,
          ]),
        ),
    ];
    if (normal.isNotEmpty) {
      final seen = {for (final e in merged) e.url};
      for (final (flag, eps) in pan) {
        for (final ep in eps) {
          if (seen.add(ep.url)) {
            merged.add(ep.flag.isNotEmpty ? ep : ep.copyWith(flag: flag));
          }
        }
      }
    }
    return merged;
  }

  static List<Episode> _episodesFromSource(String src, {String flag = ''}) {
    final eps = <Episode>[];
    String? pendingName;
    var segments = 0;
    for (final (segment, sepBefore) in _splitSegments(src)) {
      if (++segments > 10000 || eps.length >= 5000) break;
      final seg = segment.trim();
      if (seg.isEmpty) continue;
      // `https://a/1.m3u8#t=10` — a `#` fragment, not a separator:
      // glue it back onto the previous episode. Pan share links use
      // fragments too (quark `#/list/share`, mobile139 `#/w/i/<id>`),
      // so re-mark after gluing: the share id may live in the tail.
      if (sepBefore.startsWith('#') &&
          eps.isNotEmpty &&
          pendingName == null &&
          !seg.contains(r'$') &&
          !seg.contains('://') &&
          (seg.contains('=') || seg.startsWith('/')) &&
          !looksLikeMediaUrl(seg)) {
        final last = eps.last;
        eps[eps.length - 1] = PanShare.markEpisode(
          last.copyWith(url: '${last.url}#$seg'),
          flag: flag,
          canonicalizeUrl: true,
        );
        continue;
      }
      final (parsed, nameOnly) = _parseSegment(seg, pendingName, flag: flag);
      if (nameOnly != null) {
        pendingName = nameOnly;
        continue;
      }
      eps.addAll(parsed);
      pendingName = null;
    }
    // A lone raw token (bare share id / opaque line id) or a trailing
    // one with no URL after it is still a line the site gave: retain
    // it needsResolve instead of reporting the film as line-less.
    // A lone human name (no token shape) stays dropped.
    if (pendingName != null && _isRawToken(pendingName)) {
      eps.add(
        PanShare.markEpisode(
          Episode(name: '', url: pendingName, needsResolve: true),
          flag: flag,
          canonicalizeUrl: true,
        ),
      );
    }
    // Fill in generated names for nameless episodes.
    return [
      for (var i = 0; i < eps.length; i++)
        eps[i].name.isNotEmpty
            ? eps[i]
            : eps[i].copyWith(name: eps.length == 1 ? '播放' : '第${i + 1}集'),
    ];
  }

  /// Token-shaped raw line value: no spaces/CJK prose, at least a
  /// few chars — a share id or opaque play id, not an episode name.
  static bool _isRawToken(String s) =>
      s.length >= 4 &&
      RegExp(r'^[A-Za-z0-9][A-Za-z0-9_\-./:?=&%+~]*$').hasMatch(s) &&
      !_placeholderValues.contains(s.toLowerCase());

  /// Values sites use for "nothing here": truly empty lines.
  static const _placeholderValues = {
    '-',
    '--',
    'null',
    'undefined',
    'none',
    '暂无',
    '无',
    '暂无资源',
    '敬请期待',
    '更新中',
    '待更新',
  };

  /// Split on `#` runs and newlines, remembering the separator that
  /// preceded each segment (for fragment detection).
  static List<(String, String)> _splitSegments(String src) {
    final out = <(String, String)>[];
    final sepRe = RegExp(r'#+|\r\n|\r|\n');
    var start = 0;
    var sep = '';
    for (final m in sepRe.allMatches(src)) {
      out.add((src.substring(start, m.start), sep));
      sep = m.group(0)!;
      start = m.end;
    }
    out.add((src.substring(start), sep));
    return out;
  }

  static final _urlStartRe = RegExp(
    r'(?:https?|ftp|rtsp|rtsps|rtmp|rtmps|srt|udp|mms|thunder|qqdl|flashget|ed2k)://'
    r'|magnet:\?'
    r'|(?<![\w/])//(?=[\w.-]+\.)',
    caseSensitive: false,
  );

  /// Parse one `#`/newline segment, which may still hold several
  /// space-separated episodes. Returns (episodes, nameOnly): when the
  /// segment is just an episode name, nameOnly carries it for the
  /// next segment.
  static (List<Episode>, String?) _parseSegment(
    String seg,
    String? pendingName, {
    String flag = '',
  }) {
    // Candidate URL starts; a scheme right after '=' is a header
    // value (`|Referer=https://…`), not another episode.
    final matches = <Match>[];
    for (final m in _urlStartRe.allMatches(seg)) {
      if (m.start > 0 && seg[m.start - 1] == '=') continue;
      matches.add(m);
    }
    // Accept later matches only when plain name text sits between
    // them and the previous URL — `|`/`=` in between means the match
    // is inside a header suffix.
    final accepted = <Match>[];
    final tokenEnds = <int>[];
    for (final m in matches) {
      if (accepted.isEmpty) {
        accepted.add(m);
        continue;
      }
      final prevEnd = _tokenEnd(seg, accepted.last.start, m.start);
      final between = seg.substring(prevEnd, m.start);
      if (between.contains('|') || between.contains('=')) continue;
      tokenEnds.add(prevEnd);
      accepted.add(m);
    }
    if (accepted.length >= 2) {
      tokenEnds.add(_tokenEnd(seg, accepted.last.start, seg.length));
      final eps = <Episode>[];
      for (var i = 0; i < accepted.length; i++) {
        final nameStart = i == 0 ? 0 : tokenEnds[i - 1];
        var name = _cleanName(seg.substring(nameStart, accepted[i].start));
        if (name.isEmpty && i == 0) name = pendingName ?? '';
        eps.add(
          _episode(
            name,
            seg.substring(accepted[i].start, tokenEnds[i]),
            flag: flag,
            context: seg,
          ),
        );
      }
      return (eps, null);
    }

    // Canonical `name$value` (the `$` whose left side is not itself
    // a URL). The value may be a stream address, a pan share link /
    // bare share id, or an opaque raw line id: every non-placeholder
    // value is retained (raw ones needsResolve) instead of dropping
    // the episode — and with it, for pan-only sites, the whole film.
    for (var i = seg.indexOf(r'$'); i >= 0; i = seg.indexOf(r'$', i + 1)) {
      final name = seg.substring(0, i).trim();
      final rest = seg.substring(i + 1).trim();
      if (rest.isEmpty || name.contains('://')) continue;
      if (_placeholderValues.contains(rest.toLowerCase())) continue;
      final isAddress = _looksLikeAddressStart(rest);
      final isPan = PanShare.detect(rest, flag: flag, contextText: seg) != null;
      // `a$b$https://…`: this `$` is not the separator; try the next.
      if (!isAddress && !isPan && rest.contains(r'$')) continue;
      return (
        [
          _episode(
            name.isEmpty ? (pendingName ?? '') : name,
            isAddress || isPan
                ? _trimUrlTail(rest)
                : rest.split(RegExp(r'\s')).first,
            flag: flag,
            context: seg,
          ),
        ],
        null,
      );
    }

    // Single scheme URL, optionally preceded by a name separated by
    // space / colon / comma.
    if (accepted.length == 1) {
      final m = accepted.first;
      var name = _cleanName(seg.substring(0, m.start));
      if (name.isEmpty) name = pendingName ?? '';
      return (
        [
          _episode(
            _panLabelName(name, seg, flag: flag),
            _trimUrlTail(seg.substring(m.start)),
            flag: flag,
            context: seg,
          ),
        ],
        null,
      );
    }

    // Bare-domain URL, optionally preceded by a name.
    final domainMatch = RegExp(
      r'(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}(?::\d{1,5})?(?:/[^\s]*)?',
    ).firstMatch(seg);
    if (domainMatch != null && looksLikeDomainUrl(domainMatch.group(0)!)) {
      var name = _cleanName(seg.substring(0, domainMatch.start));
      if (name.isEmpty) name = pendingName ?? '';
      return (
        [
          _episode(
            _panLabelName(name, seg, flag: flag),
            domainMatch.group(0)!,
            flag: flag,
            context: seg,
          ),
        ],
        null,
      );
    }

    // Relative media path, alone or after a name.
    final relMatch = RegExp(
      r'(?:^|\s)((?:/|\./|\.\./)[^\s]+|[^\s/]+(?:/[^\s]+)+)',
    ).firstMatch(seg);
    if (relMatch != null) {
      final token = relMatch.group(1)!;
      if (looksLikeMediaUrl(token) || token.startsWith('/')) {
        var name = _cleanName(seg.substring(0, relMatch.start));
        if (name.isEmpty) name = pendingName ?? '';
        return ([_episode(name, token, flag: flag, context: seg)], null);
      }
    }
    if (looksLikeMediaUrl(seg)) {
      return (
        [_episode(pendingName ?? '', seg, flag: flag, context: seg)],
        null,
      );
    }

    // Bare share id (optionally labelled) under a drive-naming flag:
    // `正片 abc123XYZ`, `链接：abc123XYZ`, or the id alone.
    if (PanShare.driveIdForFlag(flag) != null) {
      final info = PanShare.detect(seg, flag: flag);
      if (info != null) {
        var name = pendingName ?? '';
        if (name.isEmpty) {
          name = _panLabelName(
            _cleanName(seg.replaceAll(info.shareId, ' ')),
            seg,
            flag: flag,
          );
        }
        return (
          [
            Episode(
              name: name,
              url: info.url,
              flag: flag,
              needsResolve: true,
              panDriveId: info.driveId,
              panShareId: info.shareId,
              panCode: info.code,
            ),
          ],
          null,
        );
      }
    }

    // Just a name (URL presumably on the next segment), or junk.
    final name = _cleanName(seg);
    if (name.isNotEmpty && name.length <= 60 && !seg.contains('://')) {
      return (const [], name);
    }
    return (const [], null);
  }

  /// End of the URL token starting at [start], bounded by [limit]
  /// (the next episode's URL): first whitespace, or a `,`/`;`
  /// separator that introduces the next name.
  static int _tokenEnd(String seg, int start, int limit) {
    var end = limit;
    for (var i = start; i < limit; i++) {
      final c = seg[i];
      if (c == ' ' || c == '\t') {
        end = i;
        break;
      }
      if ((c == ',' || c == ';' || c == '，' || c == '；') &&
          seg.substring(i, limit).contains(r'$')) {
        end = i;
        break;
      }
    }
    return end;
  }

  static bool _looksLikeAddressStart(String rest) {
    final token = rest.split(RegExp(r'\s')).first;
    if (token.startsWith('//') ||
        token.startsWith('/') ||
        token.startsWith('./') ||
        token.startsWith('../')) {
      return true;
    }
    if (RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*:').hasMatch(token)) return true;
    return looksLikeDomainUrl(token) || looksLikeMediaUrl(token);
  }

  /// Drop a trailing remark glued after a space (`url 备注`) while
  /// keeping spaces that belong to the address (`my file.mp4`,
  /// header suffixes with spaced UA values).
  static String _trimUrlTail(String urlPart) {
    final t = urlPart.trim();
    if (t.contains('|')) return t;
    final space = t.indexOf(RegExp(r'\s'));
    if (space < 0) return t;
    final tail = t.substring(space).trim();
    if (tail.contains('/') ||
        tail.contains('=') ||
        RegExp(
          r'\.(m3u8|mpd|flv|mp4|mkv|ts|mov|webm)\b',
          caseSensitive: false,
        ).hasMatch(tail)) {
      return t;
    }
    return t.substring(0, space);
  }

  static String _cleanName(String raw) {
    var name = raw.trim();
    name = name.replaceAll(RegExp(r'^[\s,$#|：:，;；\-—]+'), '');
    name = name.replaceAll(RegExp(r'[\s,$#|：:，;；\-—]+$'), '');
    return name.trim();
  }

  /// A name that is only a pan label (`夸克链接`, `网盘地址`, `链接`)
  /// is not an episode name; drop it so a generated name is used.
  static String _panLabelName(String name, String seg, {String flag = ''}) {
    if (PanShare.detect(seg, flag: flag) == null) return name;
    final label = RegExp(
      r'^(夸克|阿里|百度|115|迅雷|天翼|123|移动|网盘|分享|云盘)*(链接|地址|网盘|分享)?$',
    );
    return label.hasMatch(name.trim()) ? '' : name;
  }

  static Episode _episode(
    String name,
    String rawUrl, {
    String flag = '',
    String context = '',
  }) {
    var url = rawUrl.trim().replaceAll(RegExp(r'[,;，；]+$'), '');
    // `url|User-Agent=…` header suffix — but a bare share id glued
    // as `id|code` has no `=` in the suffix and must stay whole for
    // pan detection below.
    final headers = <String, String>{};
    final pipe = url.indexOf('|');
    final pipeIsCode =
        pipe > 0 &&
        !url.substring(pipe + 1).contains('=') &&
        PanShare.detect(url, flag: flag, contextText: context) != null;
    if (pipe > 0 && !pipeIsCode) {
      for (final part in url.substring(pipe + 1).split('|')) {
        headers.addAll(HeaderUtils.parseBlob(part.trim()));
      }
      url = url.substring(0, pipe).trim();
    }
    // `url$备注` remark suffix — but a `$` inside the query string
    // (`?token=a$b=1`) belongs to the address.
    final dollar = url.indexOf(r'$');
    if (dollar > 0 && !url.substring(dollar).contains('://')) {
      final query = url.indexOf('?');
      final inQuery =
          query >= 0 && query < dollar && url.substring(dollar).contains('=');
      if (!inQuery) url = url.substring(0, dollar).trim();
    }
    final normalized = normalizePlayUrl(url);
    final episode = Episode(
      name: name,
      url: normalized,
      headers: headers,
      flag: flag,
      // Raw ids / unknown schemes cannot be opened directly; known
      // stream/page addresses keep the historical direct handling.
      needsResolve: _needsResolve(normalized),
    );
    return PanShare.markEpisode(
      episode,
      flag: flag,
      canonicalizeUrl: true,
      contextText: context.isNotEmpty ? context : rawUrl,
    );
  }

  static bool _needsResolve(String url) {
    final scheme = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*):')
        .firstMatch(url)
        ?.group(1)
        ?.toLowerCase();
    if (scheme != null) {
      const known = {
        'http',
        'https',
        'ftp',
        'rtsp',
        'rtsps',
        'rtmp',
        'rtmps',
        'srt',
        'udp',
        'mms',
        'magnet',
        'ed2k',
      };
      return !known.contains(scheme);
    }
    return !looksLikeMediaUrl(url);
  }

  // ------------------------------------------------------------------
  // Catalog items
  // ------------------------------------------------------------------

  static MediaEntry? _parseItem(
    Map<String, dynamic> item,
    String sourceId,
    Map<String, String> classNames,
  ) {
    final title = _str(item, ['title', 'name', 'vod_name', 'video_name']);
    if (title.isEmpty) return null;

    var episodes = <Episode>[];
    final itemFlag = _str(item, ['vod_play_from', 'play_from', 'flag', 'from']);
    final rawEpisodes = item['episodes'] ?? item['play_list'] ?? item['urls'];
    if (rawEpisodes is List) {
      for (var i = 0; i < rawEpisodes.length; i++) {
        final e = rawEpisodes[i];
        if (e is Map) {
          final m = e.cast<String, dynamic>();
          final url = _str(m, ['url', 'link', 'src']);
          if (url.isEmpty) continue;
          final epFlag = _str(m, ['flag', 'from', 'source']);
          final (clean, headers) = HeaderUtils.splitUrlSuffix(url);
          final normalized = normalizePlayUrl(clean);
          // Keep pan share lines and raw ids, not only addresses.
          if (!_isAddress(normalized) &&
              PanShare.detect(
                    clean,
                    flag: epFlag.isNotEmpty ? epFlag : itemFlag,
                  ) ==
                  null &&
              !_isRawToken(clean)) {
            continue;
          }
          final name = _str(m, ['name', 'title', 'label']);
          final alts = <String>[];
          if (m['alternates'] is List) {
            for (final x in m['alternates'] as List) {
              final alt = normalizePlayUrl(
                HeaderUtils.splitUrlSuffix(x.toString()).$1,
              );
              if (_isAddress(alt) && alt != normalized && !alts.contains(alt)) {
                alts.add(alt);
              }
            }
          }
          var episode = Episode(
            name: name.isEmpty ? '第${i + 1}集' : name,
            url: normalized,
            alternates: alts,
            headers: headers,
            flag: epFlag.isNotEmpty ? epFlag : itemFlag,
            needsResolve: _needsResolve(normalized),
            panDriveId: _str(m, ['panDriveId']),
            panShareId: _str(m, ['panShareId']),
            panCode: _str(m, ['panCode']),
          );
          if (!episode.isPanShare) {
            episode = PanShare.markEpisode(
              episode,
              flag: episode.flag,
              canonicalizeUrl: true,
              contextText: url,
            );
          }
          episodes.add(episode);
        } else if (e is String && e.trim().isNotEmpty) {
          if (e.contains(r'$') || e.contains('#') || e.contains('\n')) {
            episodes.addAll(_episodesFromPlayUrl(e, playFrom: itemFlag));
          } else {
            final normalized = normalizePlayUrl(
              HeaderUtils.splitUrlSuffix(e.trim()).$1,
            );
            if (_isAddress(normalized) ||
                PanShare.detect(e.trim(), flag: itemFlag) != null ||
                _isRawToken(e.trim())) {
              episodes.add(
                PanShare.markEpisode(
                  Episode(
                    name: '第${i + 1}集',
                    url: normalized,
                    flag: itemFlag,
                    needsResolve: _needsResolve(normalized),
                  ),
                  flag: itemFlag,
                  canonicalizeUrl: true,
                  contextText: e.trim(),
                ),
              );
            }
          }
        }
      }
    }
    final playUrl = _str(item, ['vod_play_url', 'play_url', 'episodes_str']);
    if (episodes.isEmpty && playUrl.isNotEmpty) {
      episodes = _episodesFromPlayUrl(playUrl, playFrom: itemFlag);
    }
    // Download fields are where pan-only sites put their share
    // lines when vod_play_url is empty (or in addition to it).
    final downUrl = _str(item, [
      'vod_down_url',
      'down_url',
      'vod_download_url',
      'download_url',
    ]);
    if (downUrl.isNotEmpty) {
      final downFrom = _str(item, ['vod_down_from', 'down_from']);
      final seen = {for (final e in episodes) e.url};
      for (final ep in _episodesFromPlayUrl(downUrl, playFrom: downFrom)) {
        if (seen.add(ep.url)) {
          episodes.add(ep.flag.isNotEmpty ? ep : ep.copyWith(flag: '下载线路'));
        }
      }
    }
    // v0.21: pan/media lines hiding in content, remarks or
    // non-standard/nested fields (see scanDetailEpisodes).
    episodes = scanDetailEpisodes(item, existing: episodes);
    final directUrl = _str(item, ['url', 'link', 'src', 'stream', 'm3u8']);
    if (episodes.isEmpty && directUrl.isNotEmpty) {
      final normalized = normalizePlayUrl(
        HeaderUtils.splitUrlSuffix(directUrl).$1,
      );
      if (_isAddress(normalized) ||
          PanShare.detect(directUrl, flag: itemFlag) != null ||
          _isRawToken(directUrl)) {
        episodes = [
          PanShare.markEpisode(
            Episode(
              name: '播放',
              url: normalized,
              flag: itemFlag,
              needsResolve: _needsResolve(normalized),
            ),
            flag: itemFlag,
            canonicalizeUrl: true,
            contextText: directUrl,
          ),
        ];
      }
    }
    if (episodes.isEmpty) return null;

    final poster = posterFromItem(item);
    final kindStr = _str(item, ['kind', 'type']).toLowerCase();
    var group = _str(item, [
      'group',
      'category',
      'type_name',
      'class',
      'vod_class',
    ]);
    if (group.isEmpty) {
      group = classNames[item['type_id']?.toString()] ?? '点播';
    }
    return MediaEntry(
      id: '$sourceId|$title|${episodes.first.url}',
      title: title,
      url: episodes.first.url,
      kind: kindStr == 'live' ? MediaKind.live : MediaKind.vod,
      poster: poster.isEmpty ? null : poster,
      group: group,
      sourceId: sourceId,
      description: _str(item, [
        'description',
        'desc',
        'vod_content',
        'intro',
        'summary',
      ]).replaceAll(RegExp(r'<[^>]+>'), ''),
      year: _str(item, ['year', 'vod_year']),
      rating: _str(item, ['rating', 'score', 'vod_score']),
      headers: HeaderUtils.fromConfigMap(item),
      episodes: episodes,
    );
  }
}
