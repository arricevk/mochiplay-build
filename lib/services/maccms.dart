import 'dart:convert';

import 'package:xml/xml.dart';

import '../models.dart';
import '../parsers/json_catalog_parser.dart';

/// MacCMS （苹果CMS）采集 API client for TVBox type=1 (JSON) and type=0
/// (XML) sites from the user's own subscription config. These are the
/// sites' public collection APIs; no spider jar is ever executed.
///
/// Endpoints (api base may already carry a query string):
/// - `?ac=list` categories (+ first page on some installs)
/// - `?ac=detail&t=<type_id>&pg=<page>` films in a category
/// - `?ac=detail&ids=<vod_id>` detail incl. vod_play_url episodes
/// - `?ac=detail&wd=<keyword>&pg=<page>` search
class MacCmsCategory {
  const MacCmsCategory(this.id, this.name);
  final String id;
  final String name;
}

class MacCmsPage {
  const MacCmsPage({
    required this.items,
    required this.page,
    required this.pageCount,
    this.categories = const [],
  });
  final List<MediaEntry> items;
  final int page;
  final int pageCount;
  final List<MacCmsCategory> categories;
  bool get hasMore => page < pageCount;
}

typedef MacCmsFetcher = Future<String> Function(Uri uri);

/// Fetch with optional headers / POST body, shared by site engines.
typedef SiteFetch = Future<String> Function(
  Uri uri, {
  Map<String, String> headers,
  String? body,
});

/// Uniform browsing interface for every site kind (MacCMS, remote
/// spider protocol, XPath rules, drpy static, collect probe).
abstract class SiteClient {
  Future<List<MacCmsCategory>> categories();
  Future<MacCmsPage> list({String? typeId, int page = 1});

  /// Category list with content-filter hints (v0.20: 类型/地区/
  /// 年份/排序 as an extend-style map, keys `class`/`area`/`year`/
  /// `by` — the common CatVod/drpy filter keys). Clients whose
  /// protocol carries filters (remote spider `extend`, MacCMS
  /// query params some installs honour) override this; everyone
  /// else inherits the default, which ignores [filter] — the
  /// caller always applies the same filter locally on top, so an
  /// ignored or partially honoured filter never loses entries.
  /// A separate method (not a new [list] parameter) so existing
  /// subclasses in other files keep compiling unchanged.
  Future<MacCmsPage> listFiltered({
    String? typeId,
    int page = 1,
    Map<String, String>? filter,
  }) => list(typeId: typeId, page: page);

  Future<MacCmsPage> search(String keyword, {int page = 1});
  Future<MediaEntry> detail(MediaEntry entry);

  /// Resolve an episode marked needsResolve to a direct stream.
  Future<Episode> play(MediaEntry entry, Episode episode) async => episode;
}

class MacCmsClient extends SiteClient {
  MacCmsClient(this.site, {MacCmsFetcher? fetch, this.siteFetch})
    : fetch =
          fetch ??
          ((_) => throw StateError('MacCmsClient 需要 fetch 或 siteFetch'));
  final VodSite site;
  final MacCmsFetcher fetch;

  /// Header-aware fetch (v0.21). When present every request carries
  /// the site's ext + config headers (UA/Cookie/Referer) — the plain
  /// [fetch] closure cannot, which is how detail requests used to
  /// go out bare and pan sites answered with empty play fields.
  final SiteFetch? siteFetch;

  Future<String> _get(Uri uri) {
    final sf = siteFetch;
    if (sf != null) {
      return sf(uri, headers: JsonCatalogParser.siteRequestHeaders(site));
    }
    return fetch(uri);
  }

  Uri _uri(Map<String, String> params) {
    final base = Uri.parse(
      (site.probedApi.isNotEmpty ? site.probedApi : site.api).trim(),
    );
    return base.replace(
      queryParameters: {
        ...base.queryParameters,
        // Token/extra params the config declares in ext; the
        // operation's own params always win.
        ...JsonCatalogParser.siteExtParams(site),
        ...params,
      },
    );
  }

  @override
  Future<List<MacCmsCategory>> categories() async {
    final text = await _get(_uri({'ac': 'list'}));
    return site.kind == SiteKind.maccmsXml
        ? MacCmsParser.parseXmlCategories(text)
        : MacCmsParser.parseJsonCategories(text);
  }

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) =>
      listFiltered(typeId: typeId, page: page);

  /// The stock MacCMS collect API has no standard area/year/type
  /// filter parameters; some installs/plugins honour `vod_area` /
  /// `vod_year` / `vod_class`, the rest ignore unknown params and
  /// return the plain category page. Either way the caller
  /// re-applies the filter locally, so sending the hints is safe.
  /// Sort (`by`) is not sent: no collect install defines it and an
  /// invented ordering param risks an empty page on strict ones.
  @override
  Future<MacCmsPage> listFiltered({
    String? typeId,
    int page = 1,
    Map<String, String>? filter,
  }) async {
    final text = await _get(
      _uri({
        'ac': 'detail',
        if (typeId != null && typeId.isNotEmpty) 't': typeId,
        'pg': '$page',
        if (filter?['class']?.isNotEmpty == true)
          'vod_class': filter!['class']!,
        if (filter?['area']?.isNotEmpty == true) 'vod_area': filter!['area']!,
        if (filter?['year']?.isNotEmpty == true) 'vod_year': filter!['year']!,
      }),
    );
    return site.kind == SiteKind.maccmsXml
        ? MacCmsParser.parseXmlPage(text, site)
        : MacCmsParser.parseJsonPage(text, site);
  }

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) async {
    final text = await _get(
      _uri({'ac': 'detail', 'wd': keyword, 'pg': '$page'}),
    );
    return site.kind == SiteKind.maccmsXml
        ? MacCmsParser.parseXmlPage(text, site)
        : MacCmsParser.parseJsonPage(text, site);
  }

  /// Full detail with episodes; falls back to the list entry on failure
  /// is the caller's choice — here errors propagate with a readable msg.
  @override
  Future<MediaEntry> detail(MediaEntry entry) async {
    // Always ask the detail endpoint: list items may already carry
    // a scanned pan/media line (v0.21) that is not the full line
    // set. List lines remain the fallback when detail fails/empty.
    if (entry.remoteId.isEmpty && entry.title.isEmpty) return entry;
    // ids is the detail key; a list item without vod_id falls back
    // to a title search instead of asking for ids= (which some
    // installs answer with an empty-fields shell item).
    final params = entry.remoteId.isNotEmpty
        ? {'ac': 'detail', 'ids': entry.remoteId}
        : {'ac': 'detail', 'wd': entry.title, 'pg': '1'};
    final String text;
    try {
      text = await _get(_uri(params));
    } catch (_) {
      if (entry.episodes.isNotEmpty) return entry;
      rethrow;
    }
    final page = site.kind == SiteKind.maccmsXml
        ? MacCmsParser.parseXmlPage(text, site)
        : MacCmsParser.parseJsonPage(text, site);
    if (page.items.isEmpty) {
      if (entry.episodes.isNotEmpty) return entry;
      // Parse/jx-type reply (v0.23): list empty but the endpoint
      // answered playerContent-shaped — parse/jx flags or
      // interface addresses plus a page address. Synthesise
      // playable lines for the parse/scrape chain instead of
      // reporting 没有详情 (蜗牛｜4K shape).
      final root = _rawDetailRoot(text);
      final parseEpisodes = JsonCatalogParser.parseTypeDetailEpisodes(
        root,
        baseUrl: JsonCatalogParser.siteBaseUrl(site),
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
      throw Exception(
        JsonCatalogParser.detailEmptyMessage(
          root,
          head: JsonCatalogParser.isParseTypeDetail(root)
              ? '站点返回的是解析型响应（parse/jx），但没有给出可播放的页面地址'
              : '站点没有返回该影片的详情',
        ),
      );
    }
    var full = page.items.first;
    if (entry.remoteId.isEmpty && page.items.length > 1) {
      full = page.items.firstWhere(
        (e) => e.title == entry.title,
        orElse: () => full,
      );
    }
    if (full.episodes.isEmpty) {
      if (entry.episodes.isNotEmpty) {
        return mergeDetailMeta(full, entry).copyWith(episodes: entry.episodes);
      }
      // Parse/jx fields on the item/root the scan does not turn
      // into lines (interface addresses, msg-carried page) get
      // one synthesis pass before giving up (v0.23).
      final parseEpisodes = JsonCatalogParser.parseTypeDetailEpisodes(
        _rawDetailRoot(text),
        baseUrl: JsonCatalogParser.siteBaseUrl(site),
        fallbackPageUrl: entry.url.startsWith('http')
            ? entry.url
            : (entry.remoteId.startsWith('http') ? entry.remoteId : ''),
      );
      if (parseEpisodes.isNotEmpty) {
        return mergeDetailMeta(
          full,
          entry,
        ).copyWith(url: parseEpisodes.first.url, episodes: parseEpisodes);
      }
      // Episodes include the v0.21 full-field scan, so empty here
      // means no recognisable line anywhere in the reply; the
      // field inventory says what the site actually sent.
      throw Exception(JsonCatalogParser.noLineMessage(_rawDetailRoot(text)));
    }
    // Keep any list-scanned lines the detail reply did not repeat.
    final merged = List<Episode>.of(full.episodes);
    final seenUrls = {for (final e in merged) e.url};
    for (final ep in entry.episodes) {
      if (seenUrls.add(ep.url)) merged.add(ep);
    }
    return mergeDetailMeta(full, entry).copyWith(episodes: merged);
  }

  /// Decoded detail reply for the field-summary error (JSON), or a
  /// field map scraped from the XML item; never throws.
  dynamic _rawDetailRoot(String text) {
    if (site.kind == SiteKind.maccmsXml) {
      return MacCmsParser.xmlDetailFieldMap(text);
    }
    try {
      return JsonCatalogParser.decodeTolerant(text);
    } catch (_) {
      return null;
    }
  }
}

/// Detail reply wins, list entry fills the gaps (v0.28): some
/// installs send full metadata on the list page but a thinner
/// detail item (or vice versa); neither should erase the other.
MediaEntry mergeDetailMeta(MediaEntry full, MediaEntry entry) {
  String pick(String a, String b) => a.isNotEmpty ? a : b;
  return full.copyWith(
    poster: full.poster ?? entry.poster,
    description: pick(full.description, entry.description),
    year: pick(full.year, entry.year),
    rating: pick(full.rating, entry.rating),
    remarks: pick(full.remarks, entry.remarks),
    area: pick(full.area, entry.area),
    language: pick(full.language, entry.language),
    director: pick(full.director, entry.director),
    actors: pick(full.actors, entry.actors),
    doubanRating: pick(full.doubanRating, entry.doubanRating),
    updatedAt: pick(full.updatedAt, entry.updatedAt),
    totalEpisodes: pick(full.totalEpisodes, entry.totalEpisodes),
    siteName: pick(full.siteName, entry.siteName),
  );
}

/// MediaEntry has no dedicated area field; the site's vod_area is
/// kept as a 「地区：X」 first line of the description (v0.20) so
/// the VOD 地区 filter can match it locally and the detail page
/// shows it as useful metadata instead of dropping it.
String descriptionWithArea(String description, String area) {
  final a = area.trim();
  if (a.isEmpty || description.contains(a)) return description;
  return description.isEmpty ? '地区：$a' : '地区：$a\n$description';
}

/// Pure parsers (unit-tested with fixtures).
class MacCmsParser {
  static List<MacCmsCategory> parseJsonCategories(String text) {
    final decoded = JsonCatalogParser.decodeTolerant(text);
    final out = <MacCmsCategory>[];
    if (decoded is Map && decoded['class'] is List) {
      for (final c in decoded['class'] as List) {
        if (c is Map) {
          final id = c['type_id']?.toString() ?? '';
          final name = c['type_name']?.toString() ?? '';
          if (id.isNotEmpty && name.isNotEmpty) {
            out.add(MacCmsCategory(id, name));
          }
        }
      }
    }
    return out;
  }

  static MacCmsPage parseJsonPage(String text, VodSite site) {
    dynamic decoded;
    try {
      decoded = JsonCatalogParser.decodeTolerant(text);
    } catch (_) {
      throw const FormatException('站点返回的不是 JSON');
    }
    if (decoded is List) decoded = <String, dynamic>{'list': decoded};
    if (decoded is! Map) throw const FormatException('站点返回的不是 JSON');
    final map = decoded.cast<String, dynamic>();
    final classNames = {
      for (final c in parseJsonCategories(text)) c.id: c.name,
    };
    final items = <MediaEntry>[];
    final list = map['list'] ?? map['data'] ?? map['result'];
    if (list is List) {
      for (final raw in list) {
        if (raw is Map) {
          MediaEntry? e;
          try {
            e = _jsonItem(
              raw.map((k, v) => MapEntry(k.toString(), v)),
              site,
              classNames,
            );
          } catch (_) {
            e = null; // one malformed item never kills the page
          }
          if (e != null) items.add(e);
        }
      }
    }
    return MacCmsPage(
      items: items,
      page: _int(map['page'], 1),
      pageCount: _int(map['pagecount'], 1),
      categories: parseJsonCategories(text),
    );
  }

  /// Play lines plus download-field lines. Pan-only sites often
  /// leave vod_play_url empty and put share links in vod_down_url;
  /// those are playable lines (via the pan login/transfer path),
  /// not a reason to report 没有线路.
  static List<Episode> _episodes(Map<String, dynamic> item) {
    final playUrl = _s(item, ['vod_play_url', 'play_url']);
    final playFrom = _s(item, ['vod_play_from', 'play_from']);
    final episodes = playUrl.isEmpty
        ? <Episode>[]
        : JsonCatalogParser.episodesFromPlayUrl(playUrl, playFrom: playFrom);
    final downUrl = _s(item, [
      'vod_down_url',
      'down_url',
      'vod_download_url',
      'download_url',
    ]);
    if (downUrl.isNotEmpty) {
      final downFrom = _s(item, ['vod_down_from', 'down_from']);
      final seen = {for (final e in episodes) e.url};
      for (final ep in JsonCatalogParser.episodesFromPlayUrl(
        downUrl,
        playFrom: downFrom,
      )) {
        if (seen.add(ep.url)) {
          episodes.add(ep.flag.isNotEmpty ? ep : ep.copyWith(flag: '下载线路'));
        }
      }
    }
    return episodes;
  }

  static MediaEntry? _jsonItem(
    Map<String, dynamic> item,
    VodSite site,
    Map<String, String> classNames,
  ) {
    final title = _s(item, ['vod_name', 'name', 'title']);
    if (title.isEmpty) return null;
    final vodId = _s(item, ['vod_id', 'id']);
    // Standard play/down fields first, then the v0.21 full-field
    // scan (content/remarks/non-standard/nested/escaped pan lines).
    final episodes = JsonCatalogParser.scanDetailEpisodes(
      item,
      existing: _episodes(item),
      baseUrl: JsonCatalogParser.siteBaseUrl(site),
    );
    final poster = JsonCatalogParser.posterFromItem(
      item,
      baseUrl: JsonCatalogParser.siteBaseUrl(site),
    );
    var group = _s(item, ['type_name', 'vod_class', 'class']);
    if (group.isEmpty) {
      group = classNames[item['type_id']?.toString()] ?? site.name;
    }
    return MediaEntry(
      id: 'site|${site.key}|$vodId|$title',
      title: title,
      url: episodes.isEmpty ? '' : episodes.first.url,
      kind: MediaKind.vod,
      poster: poster.isEmpty ? null : poster,
      group: group,
      sourceId: site.sourceId,
      description: descriptionWithArea(
        _s(item, [
          'vod_content',
          'vod_blurb',
          'content',
        ]).replaceAll(RegExp(r'<[^>]+>'), '').trim(),
        _s(item, ['vod_area', 'area']),
      ),
      year: _s(item, ['vod_year', 'year']),
      // Generic site score and 豆瓣 score stay separate (v0.28):
      // merging them lost which one the number actually was.
      rating: _s(item, ['vod_score', 'score']),
      remarks: _s(item, ['vod_remarks', 'remarks', 'note']),
      area: _s(item, ['vod_area', 'area']),
      language: _s(item, ['vod_lang', 'lang', 'language']),
      director: _s(item, ['vod_director', 'director']),
      actors: _s(item, ['vod_actor', 'actor', 'actors']),
      doubanRating: _s(item, ['vod_douban_score', 'douban_score']),
      updatedAt: _s(item, ['vod_time', 'time', 'updated_at']),
      totalEpisodes: _s(item, ['vod_total', 'total']),
      siteName: site.name,
      episodes: episodes,
      remoteId: vodId,
      siteKey: site.key,
    );
  }

  static List<MacCmsCategory> parseXmlCategories(String text) {
    XmlDocument doc;
    try {
      doc = XmlDocument.parse(_xmlText(text));
    } catch (_) {
      return const [];
    }
    return [
      for (final ty in doc.findAllElements('ty'))
        if ((ty.getAttribute('id') ?? '').isNotEmpty &&
            ty.innerText.trim().isNotEmpty)
          MacCmsCategory(ty.getAttribute('id')!, ty.innerText.trim()),
    ];
  }

  static MacCmsPage parseXmlPage(String text, VodSite site) {
    XmlDocument doc;
    try {
      doc = XmlDocument.parse(_xmlText(text));
    } catch (_) {
      throw const FormatException('站点返回的不是 XML');
    }
    final listEl = doc.findAllElements('list').firstOrNull;
    final page = int.tryParse(listEl?.getAttribute('page') ?? '') ?? 1;
    final pageCount =
        int.tryParse(listEl?.getAttribute('pagecount') ?? '') ?? 1;
    final items = <MediaEntry>[];
    for (final v in doc.findAllElements('video')) {
      String field(String name) =>
          v.findElements(name).firstOrNull?.innerText.trim() ?? '';
      final title = field('name');
      if (title.isEmpty) continue;
      final vodId = field('id');
      // <dl><dd flag="线路名">name$url#…</dd>…</dl>, one dd per play source.
      final dds = v.findAllElements('dd').toList();
      final playUrl = dds.map((d) => d.innerText.trim()).join(r'$$$');
      final playFrom = dds
          .map((d) => d.getAttribute('flag') ?? '')
          .join(r'$$$');
      final episodes = playUrl.replaceAll(r'$$$', '').trim().isEmpty
          ? <Episode>[]
          : JsonCatalogParser.episodesFromPlayUrl(playUrl, playFrom: playFrom);
      // Pan/download lines may sit in a down field instead of <dd>.
      final downUrl = [
        field('vod_down_url'),
        field('down_url'),
        field('download_url'),
      ].firstWhere((t) => t.isNotEmpty, orElse: () => '');
      if (downUrl.isNotEmpty) {
        final seen = {for (final e in episodes) e.url};
        for (final ep in JsonCatalogParser.episodesFromPlayUrl(
          downUrl,
          playFrom: field('vod_down_from'),
        )) {
          if (seen.add(ep.url)) {
            episodes.add(ep.flag.isNotEmpty ? ep : ep.copyWith(flag: '下载线路'));
          }
        }
      }
      // v0.21: scan every XML field (des/remarks/non-standard
      // elements may carry the pan links), poster aliases included.
      final fieldMap = _xmlFieldMap(v);
      final scanned = JsonCatalogParser.scanDetailEpisodes(
        fieldMap,
        existing: episodes,
        baseUrl: JsonCatalogParser.siteBaseUrl(site),
      );
      final poster = JsonCatalogParser.posterFromItem(
        fieldMap,
        baseUrl: JsonCatalogParser.siteBaseUrl(site),
      );
      items.add(
        MediaEntry(
          id: 'site|${site.key}|$vodId|$title',
          title: title,
          url: scanned.isEmpty ? '' : scanned.first.url,
          kind: MediaKind.vod,
          poster: poster.isEmpty ? null : poster,
          group: field('type').isEmpty ? site.name : field('type'),
          sourceId: site.sourceId,
          description: descriptionWithArea(
            field('des').replaceAll(RegExp(r'<[^>]+>'), '').trim(),
            field('area'),
          ),
          year: field('year'),
          // XML collect fields (v0.28): note=备注， lang=语言，
          // actor/director, last=更新时间； vod_* spellings from
          // non-standard installs are read as fallbacks.
          rating: field('vod_score').isNotEmpty
              ? field('vod_score')
              : field('score'),
          remarks: field('note').isNotEmpty
              ? field('note')
              : field('vod_remarks'),
          area: field('area'),
          language: field('lang').isNotEmpty
              ? field('lang')
              : field('vod_lang'),
          director: field('director').isNotEmpty
              ? field('director')
              : field('vod_director'),
          actors: field('actor').isNotEmpty
              ? field('actor')
              : field('vod_actor'),
          doubanRating: field('vod_douban_score'),
          updatedAt: field('last').isNotEmpty
              ? field('last')
              : field('vod_time'),
          totalEpisodes: field('vod_total'),
          siteName: site.name,
          episodes: scanned,
          remoteId: vodId,
          siteKey: site.key,
        ),
      );
    }
    return MacCmsPage(
      items: items,
      page: page,
      pageCount: pageCount,
      categories: parseXmlCategories(text),
    );
  }

  /// Every child element of a `<video>` as a field map (repeated
  /// elements become a list), for the full-field scan and poster
  /// aliases. `<dd flag>` play sources keep their flag as a sibling
  /// map so bare share ids still resolve to a drive.
  static Map<String, dynamic> _xmlFieldMap(XmlElement v) {
    final map = <String, dynamic>{};
    for (final child in v.childElements) {
      final name = child.name.local;
      if (name == 'dl') {
        map['vod_play_url'] = [
          for (final dd in child.findAllElements('dd'))
            {'flag': dd.getAttribute('flag') ?? '', 'url': dd.innerText.trim()},
        ];
        continue;
      }
      final text = child.innerText.trim();
      final existing = map[name];
      if (existing == null) {
        map[name] = text;
      } else if (existing is List) {
        existing.add(text);
      } else {
        map[name] = [existing, text];
      }
    }
    return map;
  }

  /// First `<video>` field map of a detail reply, for the
  /// no-line field-summary error and parse/jx synthesis. With no
  /// `<video>` (parse-type XML reply: `<msg>/<parse>/<jx>/<url>`
  /// at root level, v0.23) the shallow root fields are collected
  /// instead. Empty map when unparseable.
  static Map<String, dynamic> xmlDetailFieldMap(String text) {
    try {
      final doc = XmlDocument.parse(_xmlText(text));
      final v = doc.findAllElements('video').firstOrNull;
      if (v != null) return _xmlFieldMap(v);
      final map = <String, dynamic>{};
      for (final el in doc.descendants.whereType<XmlElement>().take(64)) {
        if (el.childElements.isNotEmpty) continue;
        final name = el.name.local;
        final value = el.innerText.trim();
        if (value.isEmpty || map.containsKey(name)) continue;
        // parse/jx flags arrive as text; numeric form lets the
        // shared parse-type handling read them as flags.
        map[name] = (name == 'parse' || name == 'jx')
            ? (int.tryParse(value) ?? value)
            : value;
      }
      return map;
    } catch (_) {
      return const {};
    }
  }

  static String _xmlText(String text) {
    final start = text.indexOf('<');
    return start > 0 ? text.substring(start) : text;
  }

  static String _s(Map<String, dynamic> m, List<String> keys) {
    for (final k in keys) {
      final v = m[k];
      if (v != null && v.toString().trim().isNotEmpty) {
        return v.toString().trim();
      }
    }
    return '';
  }

  static int _int(dynamic v, int fallback) =>
      v is num ? v.toInt() : int.tryParse(v?.toString() ?? '') ?? fallback;

  /// Encode helper kept for tests/fixtures.
  static String encodeJson(Object o) => jsonEncode(o);
}
