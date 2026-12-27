import 'dart:convert';

import 'package:flutter/services.dart';

import '../parsers/web_scraper.dart';

/// Fetches a public page's HTML. Injected so the recursion logic is
/// unit-testable without network; the app passes `AppState.fetchPage`.
typedef PageFetcher = Future<String> Function(String url);

/// Result of a sniff run: the hits plus how much work was done, so the
/// UI can explain partial results (e.g. some iframes failed to load).
class SniffResult {
  const SniffResult({
    required this.hits,
    this.pagesFetched = 0,
    this.pagesFailed = 0,
    this.pageTitle = '',
  });

  final List<ScrapeHit> hits;
  final int pagesFetched;
  final int pagesFailed;
  final String pageTitle;
}

/// Web sniffing orchestration: static HTML extraction with iframe
/// recursion, and the native WebView sniffer (SniffActivity) that
/// observes media requests a real page makes.
///
/// Compliance boundary: only pages the user explicitly supplies are
/// opened/fetched. Nothing here bypasses login, paywalls or DRM, and
/// no script reads credentials — the WebView side only records media
/// resource URLs plus the public DOM's video/source addresses.
class SniffService {
  SniffService({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('mochiplay/sniff');

  final MethodChannel _channel;

  /// Iframe recursion limits: embedded player pages nest, but unbounded
  /// crawling of a user-supplied page is neither needed nor polite.
  static const maxIframeDepth = 2;
  static const maxIframesPerPage = 5;
  static const maxPagesTotal = 12;

  /// Static scrape of [url]: fetch the page, extract media URLs, then
  /// recurse into `<iframe>` embeds up to [maxIframeDepth] levels.
  /// Individual iframe failures are counted, not fatal; only failure
  /// of the top page itself throws (from [fetch]).
  Future<SniffResult> staticScrape(
    String url, {
    required PageFetcher fetch,
    Map<String, String> extraHeaders = const {},
  }) async {
    final visited = <String>{};
    final hits = <ScrapeHit>[];
    var fetched = 0;
    var failed = 0;

    Future<void> visit(Uri page, int depth, {required bool isTop}) async {
      if (!visited.add(page.toString())) return;
      if (visited.length > maxPagesTotal) return;
      final String html;
      try {
        html = await fetch(page.toString());
      } catch (_) {
        if (isTop) rethrow;
        failed++;
        return;
      }
      fetched++;
      final pageHits = WebScraper.extractRich(
        html,
        page,
        extraHeaders: extraHeaders,
      );
      hits.addAll(
        isTop
            ? pageHits
            : pageHits.map(
                (h) => h.copyWith(source: 'iframe 内嵌页 · ${h.source}'),
              ),
      );
      if (depth >= maxIframeDepth) return;
      final frames = WebScraper.iframeUrls(
        html,
        page,
        limit: maxIframesPerPage,
      ).where((u) => !visited.contains(u.toString())).toList();
      // Sequential on purpose: a handful of pages, and it keeps the
      // request rate against the user's chosen site modest.
      for (final frame in frames) {
        await visit(frame, depth + 1, isTop: false);
      }
    }

    await visit(Uri.parse(url), 0, isTop: true);
    return SniffResult(
      hits: WebScraper.tidy(hits),
      pagesFetched: fetched,
      pagesFailed: failed,
    );
  }

  /// Open [url] in the native WebView sniffer. The user browses the
  /// page (tapping play if needed) while media requests are recorded;
  /// tapping 完成 returns the hits. Returns null when the user cancels.
  ///
  /// Throws [MissingPluginException]/[PlatformException] on platforms
  /// without the native side — the UI turns that into a message.
  Future<SniffResult?> webViewScrape(
    String url, {
    String userAgent = '',
  }) async {
    final raw = await _channel.invokeMethod<Object?>('openSniffPage', {
      'url': url,
      'userAgent': userAgent,
    });
    return parseWebViewResult(raw);
  }

  /// Parse the native result map:
  /// `{hitsJson: "[{url,referer,cookie,dom}]", pageUrl, title,
  /// userAgent}`. Pure and static so it is unit-testable. Returns null
  /// for a cancelled run (native sends null).
  static SniffResult? parseWebViewResult(Object? raw) {
    if (raw == null) return null;
    if (raw is! Map) return const SniffResult(hits: []);
    final pageUrl = raw['pageUrl']?.toString() ?? '';
    final title = raw['title']?.toString() ?? '';
    final userAgent = raw['userAgent']?.toString() ?? '';
    final hits = <ScrapeHit>[];
    Object? decoded;
    try {
      decoded = jsonDecode(raw['hitsJson']?.toString() ?? '[]');
    } catch (_) {
      decoded = const [];
    }
    if (decoded is List) {
      for (final item in decoded) {
        if (item is! Map) continue;
        final url = item['url']?.toString() ?? '';
        if (!WebScraper.isMediaUrl(url)) continue;
        final referer = item['referer']?.toString() ?? '';
        final cookie = item['cookie']?.toString() ?? '';
        hits.add(
          ScrapeHit(
            url: url,
            kindLabel: WebScraper.kindLabelFor(url),
            title: title,
            source: item['dom'] == true ? 'WebView 页面元素' : 'WebView 嗅探',
            pageUrl: pageUrl,
            headers: {
              'Referer': referer.isNotEmpty ? referer : pageUrl,
              if (userAgent.isNotEmpty) 'User-Agent': userAgent,
              if (cookie.isNotEmpty) 'Cookie': cookie,
            },
          ),
        );
      }
    }
    return SniffResult(
      hits: WebScraper.tidy(hits),
      pagesFetched: 1,
      pageTitle: title,
    );
  }

  /// Merge two result lists (e.g. static + WebView runs), deduped and
  /// re-sorted with the same rules as a single run.
  static List<ScrapeHit> mergeHits(
    Iterable<ScrapeHit> a,
    Iterable<ScrapeHit> b,
  ) => WebScraper.tidy([...a, ...b]);
}
