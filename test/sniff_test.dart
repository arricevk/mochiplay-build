import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/parsers/web_scraper.dart';
import 'package:mochiplay/services/sniff_service.dart';

void main() {
  group('WebScraper.extractRich', () {
    test('labels sources and carries Referer/UA headers', () {
      const html = '''
<html><head><title>页</title>
<meta property="og:video" content="https://cdn.example.com/og.mp4">
</head><body>
<video src="/v/main.m3u8"></video>
<div data-src="https://cdn.example.com/data.webm"></div>
<a href="https://cdn.example.com/link.flv">下载</a>
</body></html>''';
      final hits = WebScraper.extractRich(
        html,
        Uri.parse('https://example.com/watch/1'),
        extraHeaders: const {'User-Agent': 'TestUA/1.0'},
      );
      final byUrl = {for (final h in hits) h.url: h};
      expect(byUrl['https://cdn.example.com/og.mp4']?.source, 'og:video');
      expect(byUrl['https://example.com/v/main.m3u8']?.source, 'video 标签');
      expect(byUrl['https://cdn.example.com/data.webm']?.source, 'data 属性');
      expect(byUrl['https://cdn.example.com/link.flv']?.source, '页面链接');
      // HLS ranks first; every hit replays page Referer + UA.
      expect(hits.first.kindLabel, 'HLS');
      expect(hits.first.headers['Referer'], 'https://example.com/watch/1');
      expect(hits.first.headers['User-Agent'], 'TestUA/1.0');
      expect(hits.first.host, 'example.com');
      expect(hits.first.isPlaylist, isTrue);
    });

    test('extracts JSON-embedded URLs: escaped, unicode, relative', () {
      const html = r'''
<script>
var cfg = {"url":"https:\/\/cdn.example.com\/a\/index.m3u8?tok=1",
           "backup":"https:\u002f\u002fcdn.example.com\u002fb\u002findex.m3u8",
           "rel":"/streams/rel.mp4",
           "proto":"//cdn2.example.com/p.m3u8",
           "dot":"../up/movie.mkv"};
</script>''';
      final hits = WebScraper.extractRich(
        html,
        Uri.parse('https://example.com/watch/1'),
      );
      final urls = hits.map((h) => h.url).toSet();
      expect(urls, contains('https://cdn.example.com/a/index.m3u8?tok=1'));
      expect(urls, contains('https://cdn.example.com/b/index.m3u8'));
      expect(urls, contains('https://example.com/streams/rel.mp4'));
      expect(urls, contains('https://cdn2.example.com/p.m3u8'));
      expect(urls, contains('https://example.com/up/movie.mkv'));
      expect(
        hits.firstWhere((h) => h.url.endsWith('rel.mp4')).source,
        'JSON 内嵌',
      );
    });

    test('decodes base64-obfuscated media URLs (std + urlsafe)', () {
      const target = 'https://cdn.example.com/hidden/index.m3u8?k=Ab3';
      final std = base64Encode(utf8.encode(target));
      final urlSafe = std
          .replaceAll('+', '-')
          .replaceAll('/', '_')
          .replaceAll('=', '');
      const relTarget = '/vod/rel-hidden.m3u8';
      final relB64 = base64Encode(utf8.encode('play:$relTarget'));
      final html =
          '<script>var a="$std";var b="$urlSafe";var c="$relB64";'
          'var junk="aGVsbG8gd29ybGQgdGhpcyBpcyBub3QgYSB1cmw=";</script>';
      final hits = WebScraper.extractRich(
        html,
        Uri.parse('https://example.com/'),
      );
      final urls = hits.map((h) => h.url).toList();
      expect(urls, contains(target));
      expect(urls, contains('https://example.com$relTarget'));
      expect(hits.every((h) => h.source == 'Base64 解码'), isTrue);
    });

    test('decodes percent-encoded URLs', () {
      final encoded = Uri.encodeComponent(
        'https://cdn.example.com/enc/index.m3u8',
      );
      final hits = WebScraper.extractRich(
        '<script>var u="$encoded";</script>',
        Uri.parse('https://example.com/'),
      );
      expect(
        hits.map((h) => h.url),
        contains('https://cdn.example.com/enc/index.m3u8'),
      );
      expect(hits.first.source, 'URL 编码解码');
    });

    test('filters ad/tracker hosts but keeps real CDNs', () {
      const html = '''
<meta property="og:video" content="https://ads.doubleclick.net/ad.mp4">
<video src="https://tracker.example.com/pixel.mp4"></video>
<video src="https://uploads.example.com/real.m3u8"></video>
<script>var x="https://www.google-analytics.com/collect.m3u8";</script>''';
      final hits = WebScraper.extractRich(
        html,
        Uri.parse('https://example.com/'),
      );
      expect(hits.map((h) => h.url), ['https://uploads.example.com/real.m3u8']);
      expect(WebScraper.isAdOrTrackerHost('ads.example.com'), isTrue);
      expect(WebScraper.isAdOrTrackerHost('cdn.example.com'), isFalse);
      expect(WebScraper.isMediaUrl('https://x.example.com/a.jpg'), isFalse);
      expect(WebScraper.isMediaUrl('blob:https://x/a.m3u8'), isFalse);
    });

    test('iframeUrls resolves, dedupes, skips ad/media/about frames', () {
      const html = '''
<iframe src="/player/embed.html"></iframe>
<iframe src="/player/embed.html"></iframe>
<iframe src="//player.example.com/e2"></iframe>
<iframe src="https://ads.doubleclick.net/frame"></iframe>
<iframe src="about:blank"></iframe>
<iframe src="https://cdn.example.com/direct.m3u8"></iframe>''';
      final frames = WebScraper.iframeUrls(
        html,
        Uri.parse('https://example.com/watch'),
      );
      expect(frames.map((u) => u.toString()), [
        'https://example.com/player/embed.html',
        'https://player.example.com/e2',
      ]);
    });
  });

  group('WebScraper.tidy', () {
    ScrapeHit hit(String url, {Map<String, String> headers = const {}}) =>
        ScrapeHit(
          url: url,
          kindLabel: WebScraper.kindLabelFor(url),
          headers: headers,
        );

    test('sorts m3u8 first and suppresses TS segments', () {
      final hits = WebScraper.tidy([
        hit('https://c.example.com/seg1.ts'),
        hit('https://c.example.com/movie.mp4'),
        hit('https://c.example.com/index.m3u8'),
        hit('https://c.example.com/seg2.ts'),
      ]);
      expect(hits.map((h) => h.kindLabel), ['HLS', 'MP4']);
    });

    test('caps bare TS hits and dedupes keeping richer headers', () {
      final hits = WebScraper.tidy([
        for (var i = 0; i < 9; i++) hit('https://c.example.com/s$i.ts'),
        hit('https://c.example.com/a.mp4'),
        hit(
          'https://c.example.com/a.mp4',
          headers: const {'Referer': 'https://example.com/'},
        ),
      ]);
      expect(hits.where((h) => h.kindLabel == 'TS'), hasLength(5));
      expect(
        hits.firstWhere((h) => h.url.endsWith('a.mp4')).headers,
        containsPair('Referer', 'https://example.com/'),
      );
    });
  });

  group('SniffService.staticScrape', () {
    test('recurses into iframes to depth 2 and labels provenance', () async {
      final pages = <String, String>{
        'https://example.com/watch':
            '<iframe src="/embed1"></iframe><video src="/top.mp4"></video>',
        'https://example.com/embed1':
            '<iframe src="/embed2"></iframe>'
            '<script>var u="https://cdn.example.com/e1.m3u8";</script>',
        'https://example.com/embed2':
            '<iframe src="/embed3"></iframe>'
            '<video src="https://cdn.example.com/e2.m3u8"></video>',
        'https://example.com/embed3':
            '<video src="https://cdn.example.com/too-deep.m3u8"></video>',
      };
      final result = await SniffService().staticScrape(
        'https://example.com/watch',
        fetch: (url) async => pages[url] ?? (throw Exception('404 $url')),
      );
      final urls = result.hits.map((h) => h.url).toSet();
      expect(urls, contains('https://example.com/top.mp4'));
      expect(urls, contains('https://cdn.example.com/e1.m3u8'));
      expect(urls, contains('https://cdn.example.com/e2.m3u8'));
      expect(urls, isNot(contains('https://cdn.example.com/too-deep.m3u8')));
      expect(result.pagesFetched, 3);
      final e1 = result.hits.firstWhere((h) => h.url.contains('e1'));
      expect(e1.source, startsWith('iframe 内嵌页'));
      expect(e1.headers['Referer'], 'https://example.com/embed1');
    });

    test('caps iframes per page, survives failures and cycles', () async {
      final frames = [
        for (var i = 0; i < 8; i++) '<iframe src="/f$i"></iframe>',
      ].join();
      var fetches = 0;
      final result = await SniffService().staticScrape(
        'https://example.com/watch',
        fetch: (url) async {
          fetches++;
          if (url.endsWith('/watch')) return frames;
          if (url.endsWith('/f0')) throw Exception('boom');
          // Every frame links back to the top page (cycle).
          return '<iframe src="/watch"></iframe>'
              '<video src="$url.m3u8"></video>';
        },
      );
      // Top + at most 5 frames; the cycle back to /watch is not refetched.
      expect(fetches, 6);
      expect(result.pagesFailed, 1);
      expect(result.hits, hasLength(4));
    });

    test('top-page failure propagates', () async {
      expect(
        () => SniffService().staticScrape(
          'https://example.com/watch',
          fetch: (_) async => throw Exception('HTTP 403'),
        ),
        throwsException,
      );
    });
  });

  group('SniffService.parseWebViewResult', () {
    test('cancelled run parses to null', () {
      expect(SniffService.parseWebViewResult(null), isNull);
    });

    test('builds hits with Referer/UA/Cookie, filters ads, sorts', () {
      final raw = {
        'pageUrl': 'https://example.com/watch',
        'title': '某视频',
        'userAgent': 'Mozilla/5.0 Test',
        'hitsJson': jsonEncode([
          {
            'url': 'https://cdn.example.com/movie.mp4',
            'referer': 'https://example.com/watch',
            'cookie': 'sid=abc',
            'dom': true,
          },
          {
            'url': 'https://cdn.example.com/index.m3u8',
            'referer': '',
            'cookie': '',
            'dom': false,
          },
          {
            'url': 'https://ads.doubleclick.net/ad.m3u8',
            'referer': '',
            'cookie': '',
            'dom': false,
          },
          {
            'url': 'https://cdn.example.com/seg.ts',
            'referer': '',
            'cookie': '',
            'dom': false,
          },
          {'url': 'not a url', 'referer': '', 'cookie': '', 'dom': false},
        ]),
      };
      final result = SniffService.parseWebViewResult(raw)!;
      expect(result.pageTitle, '某视频');
      // m3u8 first, TS suppressed, ad + garbage dropped.
      expect(result.hits.map((h) => h.kindLabel), ['HLS', 'MP4']);
      final mp4 = result.hits.last;
      expect(mp4.source, 'WebView 页面元素');
      expect(mp4.title, '某视频');
      expect(mp4.headers['Referer'], 'https://example.com/watch');
      expect(mp4.headers['User-Agent'], 'Mozilla/5.0 Test');
      expect(mp4.headers['Cookie'], 'sid=abc');
      // Missing per-request referer falls back to the page URL, and no
      // empty Cookie header is invented.
      expect(result.hits.first.headers['Referer'], 'https://example.com/watch');
      expect(result.hits.first.headers.containsKey('Cookie'), isFalse);
    });

    test('mergeHits dedupes across static and WebView runs', () {
      const a = ScrapeHit(
        url: 'https://cdn.example.com/index.m3u8',
        kindLabel: 'HLS',
        source: '页面直链',
      );
      const b = ScrapeHit(
        url: 'https://cdn.example.com/index.m3u8',
        kindLabel: 'HLS',
        source: 'WebView 嗅探',
        headers: {'Referer': 'https://example.com/', 'Cookie': 's=1'},
      );
      final merged = SniffService.mergeHits([a], [b]);
      expect(merged, hasLength(1));
      expect(merged.single.headers, hasLength(2));
    });
  });
}
