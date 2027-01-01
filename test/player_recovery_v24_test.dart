import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/player_page.dart';
import 'package:mochiplay/parsers/web_scraper.dart';
import 'package:mochiplay/services/playback_fallback.dart';

ParseInterface _parse(String name) =>
    ParseInterface(name: name, url: 'https://parse.example/$name?url=');

void main() {
  group('mpv error grading (v0.24)', () {
    test('seek errors are non-fatal, zero ladder attempts', () {
      for (final e in [
        'Cannot seek in this stream',
        'stream is not seekable',
        'Failed to seek',
      ]) {
        expect(isSeekPlaybackError(e), isTrue, reason: e);
        expect(
          playbackErrorIsNonFatal(
            error: e,
            startedPlaying: false,
            lastPositionAdvanceAt: null,
            now: DateTime(2026),
          ),
          isTrue,
          reason: e,
        );
      }
    });

    test('deterministic: 404 / unsupported format / seek', () {
      expect(isDeterministicPlaybackError('HTTP error 404 Not Found'), isTrue);
      expect(isDeterministicPlaybackError('Unrecognized file format'), isTrue);
      expect(isDeterministicPlaybackError('Cannot seek'), isTrue);
      expect(isDeterministicPlaybackError('Connection timed out'), isFalse);
    });

    test('progressing playback: transient error logged only', () {
      final now = DateTime(2026, 12, 27, 16);
      expect(
        playbackErrorIsNonFatal(
          error: 'Connection reset by peer',
          startedPlaying: true,
          lastPositionAdvanceAt: now.subtract(const Duration(seconds: 2)),
          now: now,
        ),
        isTrue,
      );
      // No recent progress: real failure, enters the ladder.
      expect(
        playbackErrorIsNonFatal(
          error: 'Connection reset by peer',
          startedPlaying: true,
          lastPositionAdvanceAt: now.subtract(const Duration(seconds: 30)),
          now: now,
        ),
        isFalse,
      );
      // Deterministic errors recover even while progressing.
      expect(
        playbackErrorIsNonFatal(
          error: 'HTTP error 404',
          startedPlaying: true,
          lastPositionAdvanceAt: now,
          now: now,
        ),
        isFalse,
      );
      // Not started yet: recover.
      expect(
        playbackErrorIsNonFatal(
          error: 'Connection reset by peer',
          startedPlaying: false,
          lastPositionAdvanceAt: now,
          now: now,
        ),
        isFalse,
      );
    });

    test('fingerprint folds numbers/addresses for burst dedupe', () {
      expect(
        playbackErrorFingerprint('Error at 12345 ms (0xDEADBEEF)'),
        playbackErrorFingerprint('error at 999 ms (0x1234)'),
      );
      expect(
        playbackErrorFingerprint('Cannot seek'),
        isNot(playbackErrorFingerprint('HTTP 404')),
      );
    });
  });

  group('stall counting (v0.24)', () {
    bool count({
      bool was = false,
      bool now = true,
      bool opening = false,
      bool started = true,
      Duration? sinceOpen = const Duration(seconds: 30),
      Duration? sinceSeek,
    }) => shouldCountStall(
      wasBuffering: was,
      nowBuffering: now,
      opening: opening,
      startedPlaying: started,
      sinceOpen: sinceOpen,
      sinceSeek: sinceSeek,
    );

    test('only false→true transitions count', () {
      expect(count(), isTrue);
      expect(count(was: true), isFalse); // repeated true event
      expect(count(now: false), isFalse);
    });

    test('opening and 3s after seek/open are ignored', () {
      expect(count(opening: true), isFalse);
      expect(count(started: false), isFalse);
      expect(count(sinceOpen: const Duration(seconds: 1)), isFalse);
      expect(count(sinceSeek: const Duration(seconds: 1)), isFalse);
      expect(count(sinceSeek: const Duration(seconds: 30)), isFalse);
      expect(count(sinceSeek: const Duration(seconds: 61)), isTrue);
    });
  });

  group('mpv cache plan (v0.24)', () {
    test('proxy smooth: forward ≤48, back ≤24 (v0.28.21)', () {
      final plan = mpvCachePlan(
        live: false,
        viaProxy: true,
        smooth: true,
        bufferMb: 64,
        bufferTier: 2,
      );
      expect(plan.forwardMb, lessThanOrEqualTo(48));
      expect(plan.backMb, lessThanOrEqualTo(24));
    });

    test('direct default: 64 forward / 32 back', () {
      final plan = mpvCachePlan(
        live: false,
        viaProxy: false,
        smooth: false,
        bufferMb: 64,
        bufferTier: 1,
      );
      expect(plan.forwardMb, 64);
      expect(plan.backMb, 32);
    });

    test('tier multiplier retained under caps: smooth 64, standard 128', () {
      final smooth = mpvCachePlan(
        live: false,
        viaProxy: false,
        smooth: true,
        bufferMb: 64,
        bufferTier: 2,
      );
      expect(smooth.forwardMb, 96); // 64*2 clamped, not doubled again
      final standard = mpvCachePlan(
        live: false,
        viaProxy: false,
        smooth: false,
        bufferMb: 64,
        bufferTier: 2,
      );
      expect(standard.forwardMb, 128);
      final small = mpvCachePlan(
        live: false,
        viaProxy: false,
        smooth: false,
        bufferMb: 64,
        bufferTier: 0,
      );
      expect(small.forwardMb, 32);
    });

    test('cache-secs follows tier; live stays small', () {
      expect(
        mpvCachePlan(
          live: false,
          viaProxy: false,
          smooth: true,
          bufferMb: 64,
          bufferTier: 0,
        ).cacheSecs,
        20,
      );
      expect(
        mpvCachePlan(
          live: false,
          viaProxy: false,
          smooth: true,
          bufferMb: 64,
          bufferTier: 2,
        ).cacheSecs,
        90,
      );
      final live = mpvCachePlan(
        live: true,
        viaProxy: false,
        smooth: false,
        bufferMb: 64,
        bufferTier: 1,
      );
      expect(live.forwardMb, 32);
      expect(live.cacheSecs, 20);
    });
  });

  group('extensionless live probe (v0.24)', () {
    test('live.php / extensionless live needs probe; known shapes do not', () {
      expect(
        needsExtensionlessLiveProbe(
          'https://tv.example/live.php?id=3',
          isLive: true,
        ),
        isTrue,
      );
      expect(
        needsExtensionlessLiveProbe(
          'https://tv.example/live/123',
          isLive: true,
        ),
        isTrue,
      );
      expect(
        needsExtensionlessLiveProbe(
          'https://tv.example/live.m3u8',
          isLive: true,
        ),
        isFalse,
      );
      expect(
        needsExtensionlessLiveProbe('https://tv.example/a.mp4', isLive: true),
        isFalse,
      );
      expect(
        needsExtensionlessLiveProbe(
          'https://tv.example/live.php?id=3',
          isLive: false,
        ),
        isFalse,
      );
      expect(
        needsExtensionlessLiveProbe('rtsp://tv.example/live', isLive: true),
        isFalse,
      );
    });

    test('head classification: content-type or #EXTM3U body', () {
      expect(
        probeHeadLooksLikeHls(
          contentType: 'application/vnd.apple.mpegurl',
          bodyHead: '',
        ),
        isTrue,
      );
      expect(
        probeHeadLooksLikeHls(
          contentType: 'text/plain',
          bodyHead: '#EXTM3U\n#EXT-X-VERSION:3',
        ),
        isTrue,
      );
      expect(
        probeHeadLooksLikeHls(contentType: 'video/mp2t', bodyHead: 'G@'),
        isFalse,
      );
      expect(
        probeHeadLooksLikeHls(contentType: 'text/html', bodyHead: '<html>'),
        isFalse,
      );
    });
  });

  group('acceptedResolvedUrl (v0.24)', () {
    test('accepts http/https/stream schemes after normalize', () {
      expect(
        acceptedResolvedUrl('https://cdn.example/a.m3u8'),
        'https://cdn.example/a.m3u8',
      );
      expect(
        acceptedResolvedUrl('//cdn.example/a.m3u8'),
        startsWith('https://'),
      );
      expect(
        acceptedResolvedUrl('rtsp://cam.example/live'),
        'rtsp://cam.example/live',
      );
      expect(
        acceptedResolvedUrl('ftp://files.example/a.mp4'),
        'ftp://files.example/a.mp4',
      );
    });

    test('relative result absolutized against page base', () {
      expect(
        acceptedResolvedUrl('/v/a.m3u8', base: 'https://site.example/play/1'),
        'https://site.example/v/a.m3u8',
      );
    });

    test('rejects magnet, opaque without base, and same-as-target', () {
      expect(acceptedResolvedUrl('magnet:?xt=urn:btih:abc'), isNull);
      expect(acceptedResolvedUrl('opaque-id-9'), isNull);
      expect(
        acceptedResolvedUrl(
          'https://site.example/play/1',
          target: 'https://site.example/play/1',
        ),
        isNull,
      );
      expect(acceptedResolvedUrl(''), isNull);
    });
  });

  group('fallback chain gating (v0.24)', () {
    setUp(() {
      PlaybackFallbackStats.resetForTest();
      ParseInterfaceStats.shared.resetForTest();
    });

    test('opaque id target still tries parses interfaces', () async {
      String? seenTarget;
      final chain = PlaybackFallbackChain(
        parses: [_parse('a')],
        parseResolver: (parse, target) async {
          seenTarget = target;
          return (
            url: 'https://cdn.example/a.m3u8',
            headers: const <String, String>{},
          );
        },
      );
      final r = await chain.resolve(rawUrl: 'opaque-id-9', needsResolve: true);
      expect(seenTarget, 'opaque-id-9');
      expect(r.url, 'https://cdn.example/a.m3u8');
      expect(r.stage, FallbackStage.parseInterface);
    });

    test('custom scheme: parse tried, scrape/webview skipped', () async {
      var scrapeCalled = false;
      var webViewCalled = false;
      final chain = PlaybackFallbackChain(
        parses: [_parse('a')],
        parseResolver: (parse, target) async => (
          url: 'https://cdn.example/a.m3u8',
          headers: const <String, String>{},
        ),
        scrapePage: (url) async {
          scrapeCalled = true;
          return const [];
        },
        webViewSniff: (url) async {
          webViewCalled = true;
          return const [];
        },
      );
      final r = await chain.resolve(
        rawUrl: 'iqiyi://video/123',
        needsResolve: true,
      );
      expect(r.stage, FallbackStage.parseInterface);
      expect(scrapeCalled, isFalse);
      expect(webViewCalled, isFalse);
    });

    test('relative path target tries parses interfaces', () async {
      final chain = PlaybackFallbackChain(
        parses: [_parse('a')],
        parseResolver: (parse, target) async => (
          url: 'https://cdn.example/a.m3u8',
          headers: const <String, String>{},
        ),
      );
      final r = await chain.resolve(
        rawUrl: '/play/123.html',
        needsResolve: true,
      );
      expect(r.stage, FallbackStage.parseInterface);
    });

    test('rtsp/ftp direct-tried even when needsResolve', () async {
      var parseCalled = false;
      final chain = PlaybackFallbackChain(
        parses: [_parse('a')],
        parseResolver: (parse, target) async {
          parseCalled = true;
          return (
            url: 'https://cdn.example/a.m3u8',
            headers: const <String, String>{},
          );
        },
      );
      final r = await chain.resolve(
        rawUrl: 'rtsp://cam.example/live',
        needsResolve: true,
      );
      expect(r.stage, FallbackStage.direct);
      expect(r.url, 'rtsp://cam.example/live');
      expect(parseCalled, isFalse);
      final f = await chain.resolve(
        rawUrl: 'ftp://files.example/a.mp4',
        needsResolve: true,
      );
      expect(f.stage, FallbackStage.direct);
    });

    test('site play returning rtsp page target goes direct', () async {
      final chain = PlaybackFallbackChain(
        sitePlay: () async => const Episode(
          name: '第1集',
          url: 'rtsp://cam.example/live',
          needsResolve: true,
        ),
        parses: [_parse('a')],
        parseResolver: (parse, target) async => (
          url: 'https://cdn.example/a.m3u8',
          headers: const <String, String>{},
        ),
      );
      final r = await chain.resolve(
        rawUrl: 'https://site.example/play/1.html',
        needsResolve: true,
      );
      expect(r.stage, FallbackStage.direct);
      expect(r.url, 'rtsp://cam.example/live');
    });

    test('parse returning rtsp / relative result is accepted', () async {
      final rtspChain = PlaybackFallbackChain(
        parses: [_parse('a')],
        parseResolver: (parse, target) async =>
            (url: 'rtsp://cam.example/live', headers: const <String, String>{}),
      );
      final r = await rtspChain.resolve(
        rawUrl: 'https://site.example/play/1.html',
        needsResolve: true,
      );
      expect(r.url, 'rtsp://cam.example/live');

      final relChain = PlaybackFallbackChain(
        parses: [_parse('a')],
        parseResolver: (parse, target) async =>
            (url: '/v/a.m3u8', headers: const <String, String>{}),
      );
      final rel = await relChain.resolve(
        rawUrl: 'https://site.example/play/1.html',
        needsResolve: true,
      );
      expect(rel.url, 'https://site.example/v/a.m3u8');
    });

    test('scrape hit relative to page is absolutized', () async {
      final chain = PlaybackFallbackChain(
        scrapePage: (url) async => [
          const ScrapeHit(
            url: '/v/a.m3u8',
            kindLabel: 'HLS',
            source: '页面链接',
            headers: {},
          ),
        ],
      );
      final r = await chain.resolve(
        rawUrl: 'https://site.example/play/1.html',
        needsResolve: true,
      );
      expect(r.stage, FallbackStage.pageScrape);
      expect(r.url, 'https://site.example/v/a.m3u8');
    });

    test('failure wording never says 地址不是网页无从下手', () async {
      final chain = PlaybackFallbackChain(
        parses: [_parse('a')],
        parseResolver: (parse, target) async => throw Exception('boom'),
      );
      try {
        await chain.resolve(rawUrl: 'opaque-id-9', needsResolve: true);
        fail('should throw');
      } on FallbackFailure catch (f) {
        expect(f.summary, isNot(contains('地址不是网页')));
        expect(f.summary, contains('解析接口'));
      }
    });
  });

  group('PlayerBottomBar narrow widths (v0.24)', () {
    Future<double> pumpBar(
      WidgetTester tester, {
      required double totalWidth,
      required int count,
      bool fullscreen = false,
    }) async {
      var seenWidth = -1.0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: totalWidth,
                child: PlayerBottomBar(
                  progress: const SizedBox.shrink(),
                  buttonCount: count,
                  fullscreen: fullscreen,
                  buttons: (w) {
                    seenWidth = w;
                    return [
                      for (var i = 0; i < count; i++)
                        SizedBox(width: w, height: 38, child: Text('$i')),
                    ];
                  },
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      return seenWidth;
    }

    testWidgets('portrait 180/217/261 total width: no overflow', (
      tester,
    ) async {
      for (final width in [180.0, 217.0, 261.0]) {
        final w = await pumpBar(tester, totalWidth: width, count: 4);
        // Inner width = total - 12 padding; keys must fit it.
        if (width - 12 >= 4 * 44) {
          expect(w * 4, lessThanOrEqualTo(width - 12 + 0.01), reason: '$width');
          expect(w, lessThanOrEqualTo(56));
        }
      }
    });

    testWidgets('inner 180 (the old [176,224) overflow band): w=45', (
      tester,
    ) async {
      // Total 192 => inner maxWidth 180, count 4: pre-v0.24 keys
      // were fixed 56dp (224 total) and overflowed by 44dp.
      final w = await pumpBar(tester, totalWidth: 192, count: 4);
      expect(w, 45);
    });

    testWidgets('fullscreen narrow: keys shrink to fit', (tester) async {
      final w = await pumpBar(
        tester,
        totalWidth: 672,
        count: 15,
        fullscreen: true,
      );
      expect(w * 15, lessThanOrEqualTo(660 + 0.01));
    });
  });
}
