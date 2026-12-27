import 'dart:convert';

import '../models.dart';

/// A playable stream candidate with provenance: where it was found
/// ([source] label), which page it came from ([pageUrl]) and the
/// request headers playback should reuse (Referer / User-Agent /
/// Cookie of the page that served it). Richer than [ScrapedCandidate],
/// which stays for compatibility.
class ScrapeHit {
  const ScrapeHit({
    required this.url,
    required this.kindLabel,
    this.title = '',
    this.poster,
    this.source = '',
    this.pageUrl = '',
    this.headers = const {},
  });

  final String url;

  /// e.g. HLS / MP4 / DASH / TS
  final String kindLabel;
  final String title;
  final String? poster;

  /// Human label of how the URL was found, e.g. `og:video`,
  /// `video 标签`, `JSON-LD`, `JSON 内嵌`, `Base64 解码`,
  /// `iframe 内嵌页`, `WebView 嗅探`.
  final String source;

  /// Page the stream was found on (used as Referer fallback).
  final String pageUrl;

  /// Headers to replay when playing (Referer / User-Agent / Cookie).
  final Map<String, String> headers;

  String get host => Uri.tryParse(url)?.host ?? '';

  /// Playlist-like URLs that make sense as a subscription source.
  bool get isPlaylist =>
      kindLabel == 'HLS' || kindLabel == '播放列表' || kindLabel == 'DASH';

  ScrapeHit copyWith({
    String? title,
    String? poster,
    String? source,
    String? pageUrl,
    Map<String, String>? headers,
  }) => ScrapeHit(
    url: url,
    kindLabel: kindLabel,
    title: title ?? this.title,
    poster: poster ?? this.poster,
    source: source ?? this.source,
    pageUrl: pageUrl ?? this.pageUrl,
    headers: headers ?? this.headers,
  );

  ScrapedCandidate toCandidate() => ScrapedCandidate(
    url: url,
    kindLabel: kindLabel,
    title: title,
    poster: poster,
  );
}

/// Extracts playable stream candidates from a public web page the user
/// supplied. Only reads the HTML the server returns to a normal GET —
/// no login/paywall/DRM bypassing of any kind.
///
/// Looks for: og:video / twitter:player:stream meta tags, `<video>` /
/// `<source>` elements, data-* attributes, JSON-LD `VideoObject`
/// contentUrl, media URLs embedded in JSON / inline scripts (including
/// `\/` and `\u002f` escaped forms and relative paths), base64-obfuscated
/// strings that decode to a media URL, and bare media links anywhere in
/// the markup. `<iframe src>` targets are exposed via [iframeUrls] so the
/// caller can recurse into embedded player pages (depth/count limited
/// there). Ad/tracker hosts are filtered out.
class WebScraper {
  /// Media extensions we recognise, best first. `.ts` is a segment
  /// format: kept only as a last resort (see [tidy]).
  static const mediaExtensions = [
    'm3u8',
    'm3u',
    'mpd',
    'mp4',
    'webm',
    'mkv',
    'flv',
    'mov',
    'ts',
  ];

  static final _extRe = RegExp(
    r'\.(m3u8|m3u|mpd|mp4|webm|mkv|flv|mov|ts)(\?|#|$)',
    caseSensitive: false,
  );

  /// Common ad / analytics / tracker hosts (suffix match). The native
  /// WebView sniffer (SniffActivity.kt) keeps the same list — keep the
  /// two in sync.
  static const adHostSuffixes = [
    'doubleclick.net',
    'googlesyndication.com',
    'googleadservices.com',
    'google-analytics.com',
    'googletagmanager.com',
    'adservice.google.com',
    'amazon-adsystem.com',
    'ads.yahoo.com',
    'adnxs.com',
    'criteo.com',
    'criteo.net',
    'taboola.com',
    'outbrain.com',
    'scorecardresearch.com',
    'quantserve.com',
    'moatads.com',
    'adsrvr.org',
    'rubiconproject.com',
    'pubmatic.com',
    'openx.net',
    'smartadserver.com',
    'adform.net',
    'bidswitch.net',
    'casalemedia.com',
    'contextweb.com',
    'lijit.com',
    'sharethrough.com',
    'teads.tv',
    'spotxchange.com',
    'springserve.com',
    'imasdk.googleapis.com',
    'facebook.net',
    'connect.facebook.net',
    'analytics.twitter.com',
    'bat.bing.com',
    'clarity.ms',
    'hotjar.com',
    'fullstory.com',
    'mixpanel.com',
    'segment.io',
    'segment.com',
    'amplitude.com',
    'cnzz.com',
    'umeng.com',
    '51.la',
    'hm.baidu.com',
    'pos.baidu.com',
    'cpro.baidu.com',
    'tanx.com',
    'alimama.com',
    'pangle.io',
    'byteoversea.com',
    'kwai.net',
    'ads.linkedin.com',
    'px.ads.linkedin.com',
  ];

  /// Host-label fragments that mark an ad/tracker endpoint even on an
  /// unknown registrable domain (e.g. `ads.example.com`, `ad-tracker.x`).
  static final _adLabelRe = RegExp(
    r'(^|[.-])(ads?|adserver|adservice|advert|banner|tracker|tracking|'
    r'analytics|telemetry|beacon|pixel|stat[s]?)([.-]|$)',
    caseSensitive: false,
  );

  static bool isAdOrTrackerHost(String host) {
    final h = host.toLowerCase();
    if (h.isEmpty) return false;
    for (final suffix in adHostSuffixes) {
      if (h == suffix || h.endsWith('.$suffix')) return true;
    }
    return _adLabelRe.hasMatch(h);
  }

  /// True when [url] is an http(s) URL whose path ends in a known media
  /// extension (query/fragment ignored) and is not on an ad host.
  static bool isMediaUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return false;
    }
    if (isAdOrTrackerHost(uri.host)) return false;
    return _extRe.hasMatch(uri.path);
  }

  static String kindLabelFor(String url) {
    final path = (Uri.tryParse(url)?.path ?? url).toLowerCase();
    if (path.endsWith('.m3u8')) return 'HLS';
    if (path.endsWith('.m3u')) return '播放列表';
    if (path.endsWith('.mpd')) return 'DASH';
    if (path.endsWith('.mp4')) return 'MP4';
    if (path.endsWith('.webm')) return 'WebM';
    if (path.endsWith('.mkv')) return 'MKV';
    if (path.endsWith('.flv')) return 'FLV';
    if (path.endsWith('.mov')) return 'MOV';
    if (path.endsWith('.ts')) return 'TS';
    return '视频流';
  }

  /// Sort rank: adaptive playlists first, plain files next, raw TS
  /// segments last.
  static int rankOf(ScrapeHit hit) => switch (hit.kindLabel) {
    'HLS' => 0,
    '播放列表' => 1,
    'DASH' => 2,
    'MP4' => 3,
    'WebM' => 4,
    'MKV' => 5,
    'FLV' => 6,
    'MOV' => 7,
    'TS' => 9,
    _ => 8,
  };

  /// Dedupe by URL (keeping the copy with the most headers, then the
  /// earliest), drop ad-host / non-media URLs, suppress TS segments
  /// when a playlist is present (they are just its chunks; otherwise
  /// keep at most [maxTs] of them), and sort best-first.
  static List<ScrapeHit> tidy(
    Iterable<ScrapeHit> hits, {
    int maxTs = 5,
    int maxTotal = 200,
  }) {
    final byUrl = <String, ScrapeHit>{};
    for (final hit in hits) {
      if (!isMediaUrl(hit.url)) continue;
      final existing = byUrl[hit.url];
      if (existing == null || hit.headers.length > existing.headers.length) {
        byUrl[hit.url] = hit;
      }
    }
    var list = byUrl.values.toList();
    final hasPlaylist = list.any(
      (h) => h.kindLabel == 'HLS' || h.kindLabel == '播放列表',
    );
    if (hasPlaylist) {
      list = list.where((h) => h.kindLabel != 'TS').toList();
    } else {
      var tsSeen = 0;
      list = list
          .where((h) => h.kindLabel != 'TS' || ++tsSeen <= maxTs)
          .toList();
    }
    // Stable sort by rank: decorate with original index.
    final indexed = list.asMap().entries.toList()
      ..sort((a, b) {
        final r = rankOf(a.value).compareTo(rankOf(b.value));
        return r != 0 ? r : a.key.compareTo(b.key);
      });
    return indexed.map((e) => e.value).take(maxTotal).toList();
  }

  /// Back-compatible entry point used by older callers/tests.
  static List<ScrapedCandidate> extract(String html, Uri pageUrl) =>
      extractRich(html, pageUrl).map((h) => h.toCandidate()).toList();

  /// Full extraction with source labels and replay headers.
  /// [extraHeaders] (e.g. the User-Agent used to fetch the page) are
  /// merged into every hit; a Referer pointing at [pageUrl] is added
  /// unless one is already present.
  static List<ScrapeHit> extractRich(
    String html,
    Uri pageUrl, {
    Map<String, String> extraHeaders = const {},
  }) {
    final found = <String, ScrapeHit>{};
    final pageTitle =
        _metaContent(html, 'og:title') ??
        RegExp(
          r'<title[^>]*>([^<]+)</title>',
          caseSensitive: false,
        ).firstMatch(html)?.group(1)?.trim() ??
        '';
    final posterRaw = _metaContent(html, 'og:image');
    final poster = posterRaw == null
        ? null
        : pageUrl.resolve(_clean(posterRaw)).toString();
    final headers = <String, String>{
      'Referer': pageUrl.toString(),
      ...extraHeaders,
    };

    void add(String? raw, {required String source, String? title}) {
      if (raw == null) return;
      final cleaned = _clean(raw);
      if (cleaned.isEmpty) return;
      final String resolved;
      try {
        resolved = pageUrl.resolve(cleaned).toString();
      } catch (_) {
        return;
      }
      if (!isMediaUrl(resolved)) return;
      found.putIfAbsent(
        resolved,
        () => ScrapeHit(
          url: resolved,
          kindLabel: kindLabelFor(resolved),
          title: (title == null || title.isEmpty) ? pageTitle : title,
          poster: poster,
          source: source,
          pageUrl: pageUrl.toString(),
          headers: headers,
        ),
      );
    }

    // Open Graph / Twitter player meta tags.
    for (final prop in [
      'og:video',
      'og:video:url',
      'og:video:secure_url',
      'twitter:player:stream',
    ]) {
      add(_metaContent(html, prop), source: prop);
    }

    // <video src>, <source src>, poster-only players with data-* URLs,
    // and plain <a href="….m3u8"> links.
    for (final m in RegExp(
      r'''<(?:video|source)\b[^>]*\bsrc\s*=\s*["']([^"']+)["']''',
      caseSensitive: false,
    ).allMatches(html)) {
      add(m.group(1), source: 'video 标签');
    }
    for (final m in RegExp(
      r'''\bdata-(?:src|url|video|stream|hls|mp4)\s*=\s*["']([^"']+)["']''',
      caseSensitive: false,
    ).allMatches(html)) {
      add(m.group(1), source: 'data 属性');
    }
    for (final m in RegExp(
      r'''<a\b[^>]*\bhref\s*=\s*["']([^"']+\.(?:m3u8|m3u|mpd|mp4|webm|mkv|flv|mov)(?:\?[^"']*)?)["']''',
      caseSensitive: false,
    ).allMatches(html)) {
      add(m.group(1), source: '页面链接');
    }

    // JSON-LD VideoObject.
    for (final m in RegExp(
      r'<script[^>]*type\s*=\s*"application/ld\+json"[^>]*>([\s\S]*?)</script>',
      caseSensitive: false,
    ).allMatches(html)) {
      try {
        final decoded = jsonDecode(m.group(1)!.trim());
        _walkJsonLd(decoded, (raw, {title}) {
          add(raw, source: 'JSON-LD', title: title);
        });
      } catch (_) {
        // Malformed JSON-LD is common; ignore.
      }
    }

    // Media URLs embedded in JSON / inline scripts. Work on a copy with
    // JSON string escapes undone (`\/`, `\u002f`, …) so escaped URLs
    // match the same patterns as plain ones.
    final unescaped = _unescapeJsonish(html);
    for (final url in _absoluteMediaUrls(unescaped)) {
      add(url, source: '页面直链');
    }
    // Quoted relative / protocol-relative media paths, common in JSON
    // configs: "url":"/vod/index.m3u8", 'src':'streams/a.mp4'.
    for (final m in RegExp(
      r'''["']((?:https?:)?//[^\s"'<>]+?\.(?:m3u8|m3u|mpd|mp4|webm|mkv|flv|mov)(?:\?[^\s"'<>]*)?)["']''',
      caseSensitive: false,
    ).allMatches(unescaped)) {
      add(m.group(1), source: 'JSON 内嵌');
    }
    for (final m in RegExp(
      r'''["']((?:/|\./|\.\./|[\w.-]+/)[^\s"'<>]*?\.(?:m3u8|m3u|mpd|mp4|webm|mkv|flv|mov)(?:\?[^\s"'<>]*)?)["']''',
      caseSensitive: false,
    ).allMatches(unescaped)) {
      add(m.group(1), source: 'JSON 内嵌');
    }

    // Base64-obfuscated strings (standard or URL-safe, padded or not)
    // that decode to text containing a media URL.
    for (final url in _base64MediaUrls(html)) {
      add(url, source: 'Base64 解码');
    }

    // Percent-encoded URLs: https%3A%2F%2Fcdn…%2Findex.m3u8
    for (final m in RegExp(
      r'https?%3A%2F%2F[^\s"'
      "'"
      r'<>]+',
      caseSensitive: false,
    ).allMatches(html)) {
      try {
        final decoded = Uri.decodeComponent(m.group(0)!);
        for (final url in _absoluteMediaUrls(decoded)) {
          add(url, source: 'URL 编码解码');
        }
      } catch (_) {
        // Not valid percent-encoding; ignore.
      }
    }

    return tidy(found.values);
  }

  /// `<iframe src>` targets worth recursing into: absolute http(s),
  /// deduped, ad/tracker hosts removed, capped at [limit].
  static List<Uri> iframeUrls(String html, Uri pageUrl, {int limit = 8}) {
    final seen = <String>{};
    final out = <Uri>[];
    for (final m in RegExp(
      r'''<iframe\b[^>]*\bsrc\s*=\s*["']([^"']+)["']''',
      caseSensitive: false,
    ).allMatches(html)) {
      final raw = _clean(m.group(1)!);
      if (raw.isEmpty ||
          raw.startsWith('about:') ||
          raw.startsWith('javascript:') ||
          raw.startsWith('data:')) {
        continue;
      }
      final Uri resolved;
      try {
        resolved = pageUrl.resolve(raw);
      } catch (_) {
        continue;
      }
      if (resolved.scheme != 'http' && resolved.scheme != 'https') continue;
      if (isAdOrTrackerHost(resolved.host)) continue;
      // A media file in an iframe is a hit, not a page to recurse into.
      if (_extRe.hasMatch(resolved.path)) continue;
      if (seen.add(resolved.toString())) out.add(resolved);
      if (out.length >= limit) break;
    }
    return out;
  }

  static final _absoluteUrlRe = RegExp(
    r'''https?://[^\s"'<>\\]+?\.(?:m3u8|m3u|mpd|mp4|webm|mkv|flv|mov|ts)(?:\?[^\s"'<>\\]*)?''',
    caseSensitive: false,
  );

  static Iterable<String> _absoluteMediaUrls(String text) =>
      _absoluteUrlRe.allMatches(text).map((m) => m.group(0)!);

  /// Undo the escapes JSON/inline scripts commonly apply to URLs:
  /// `\/` → `/`, `\u002f` → `/`, `\u003a` → `:` etc. Only ASCII-range
  /// `\u00xx` escapes are decoded; anything else is left alone.
  static String _unescapeJsonish(String text) {
    var out = text.replaceAll(r'\/', '/');
    out = out.replaceAllMapped(RegExp(r'\\u00([0-9a-fA-F]{2})'), (m) {
      final code = int.parse(m.group(1)!, radix: 16);
      return String.fromCharCode(code);
    });
    return out;
  }

  /// Scan for base64-looking tokens and return media URLs found in
  /// their decoded text. Bounded work: at most [_maxBase64Tokens]
  /// candidates, each at most [_maxBase64Length] chars; a token only
  /// counts when the decoded text is printable and contains a media
  /// URL (absolute, or a relative path we can resolve later).
  static const _maxBase64Tokens = 300;
  static const _maxBase64Length = 4096;

  static List<String> _base64MediaUrls(String html) {
    final urls = <String>[];
    final tokenRe = RegExp(r'[A-Za-z0-9+/_-]{24,}={0,2}');
    var scanned = 0;
    for (final m in tokenRe.allMatches(html)) {
      if (scanned >= _maxBase64Tokens) break;
      final token = m.group(0)!;
      if (token.length > _maxBase64Length) continue;
      // Cheap pre-filter: real base64 of a URL mixes cases/digits and
      // its length is a multiple of 4 once padded. Skip plain words,
      // hex ids and CSS class names.
      if (!RegExp(r'[0-9]').hasMatch(token) ||
          !RegExp(r'[A-Z]').hasMatch(token) ||
          !RegExp(r'[a-z]').hasMatch(token)) {
        continue;
      }
      scanned++;
      final decoded = _tryBase64Decode(token);
      if (decoded == null) continue;
      urls.addAll(_absoluteMediaUrls(decoded));
      // Relative path inside the decoded text, e.g. "/vod/index.m3u8"
      // or "play:vod/index.m3u8". The lookbehind keeps the tail of an
      // absolute URL from also matching as a relative path.
      for (final rel in RegExp(
        r'''(?<![\w/.])((?:/|\./|\.\./|[\w.-]+/)[^\s"'<>]*?\.(?:m3u8|m3u|mpd|mp4|webm|mkv|flv|mov)(?:\?[^\s"'<>]*)?)''',
        caseSensitive: false,
      ).allMatches(decoded)) {
        urls.add(rel.group(1)!);
      }
    }
    return urls;
  }

  static String? _tryBase64Decode(String token) {
    var normalized = token.replaceAll('-', '+').replaceAll('_', '/');
    final remainder = normalized.length % 4;
    if (remainder == 1) return null; // never valid base64
    if (remainder != 0) {
      normalized = normalized.padRight(
        normalized.length + (4 - remainder),
        '=',
      );
    }
    try {
      final bytes = base64Decode(normalized);
      // Must look like text: no NULs / control bytes besides tab/newline.
      for (final b in bytes) {
        if (b < 0x09 || (b > 0x0d && b < 0x20) || b == 0x7f) return null;
      }
      return utf8.decode(bytes, allowMalformed: false);
    } catch (_) {
      return null;
    }
  }

  static void _walkJsonLd(
    dynamic node,
    void Function(String?, {String? title}) add,
  ) {
    if (node is Map) {
      final type = node['@type']?.toString() ?? '';
      if (type.contains('VideoObject') || node.containsKey('contentUrl')) {
        add(node['contentUrl']?.toString(), title: node['name']?.toString());
      }
      for (final v in node.values) {
        _walkJsonLd(v, add);
      }
    } else if (node is List) {
      for (final v in node) {
        _walkJsonLd(v, add);
      }
    }
  }

  static String? _metaContent(String html, String property) {
    final patterns = [
      RegExp(
        '<meta[^>]*(?:property|name)\\s*=\\s*"$property"[^>]*content\\s*=\\s*"([^"]+)"',
        caseSensitive: false,
      ),
      RegExp(
        '<meta[^>]*content\\s*=\\s*"([^"]+)"[^>]*(?:property|name)\\s*=\\s*"$property"',
        caseSensitive: false,
      ),
    ];
    for (final re in patterns) {
      final m = re.firstMatch(html);
      if (m != null) return m.group(1);
    }
    return null;
  }

  static String _clean(String raw) => raw
      .trim()
      .replaceAll(r'\/', '/')
      .replaceAll('&amp;', '&')
      .replaceAll('&#38;', '&')
      .replaceAll('&quot;', '"');
}
