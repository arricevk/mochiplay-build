import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/hls_proxy.dart';
import 'package:mochiplay/services/playback_fallback.dart';
import 'package:mochiplay/services/site_health.dart';
import 'package:mochiplay/services/user_source_http.dart';

// v0.20 network optimization: aggregate-bandwidth adaptation with
// hysteresis, slow-segment stall+retry, master variant sharing,
// playback/screening mutual exclusion, keep-alive pool tuning.

void main() {
  group('aggregateBpsSample', () {
    test('per-connection rate is corrected by concurrency', () {
      // 6 parallel downloads each seeing 512 KiB/s = 3 MiB/s pipe;
      // the old estimator read 512 KiB/s and downshifted.
      final sample = aggregateBpsSample(
        bytes: 512 * 1024,
        elapsedMs: 1000,
        concurrentDownloads: 6,
      );
      expect(sample, closeTo(3 * 1024 * 1024, 1));
    });

    test('tiny / RTT-dominated samples are rejected', () {
      expect(
        aggregateBpsSample(bytes: 4096, elapsedMs: 500, concurrentDownloads: 1),
        isNull,
      );
      expect(
        aggregateBpsSample(
          bytes: 1024 * 1024,
          elapsedMs: 30,
          concurrentDownloads: 1,
        ),
        isNull,
      );
    });

    test('concurrency factor is capped', () {
      final sample = aggregateBpsSample(
        bytes: 100 * 1024,
        elapsedMs: 1000,
        concurrentDownloads: 99,
      );
      expect(sample, closeTo(600 * 1024, 1));
    });
  });

  group('PrefetchAdaptation hysteresis', () {
    test('one borderline sample does not flip the tier, two do', () {
      final a = PrefetchAdaptation(baseWindow: 10, baseConcurrency: 6);
      expect(a.update(3 * 1024 * 1024), isFalse);
      expect((a.window, a.concurrency), (10, 6));
      expect(a.update(3 * 1024 * 1024), isTrue);
      expect((a.window, a.concurrency), (16, 8));
    });

    test('oscillating samples never flip the tier', () {
      final a = PrefetchAdaptation(baseWindow: 10, baseConcurrency: 6);
      for (var i = 0; i < 6; i++) {
        a.update(i.isEven ? 3 * 1024 * 1024 : 400 * 1024);
      }
      expect((a.window, a.concurrency), (10, 6));
    });

    test('decisive fast/slow samples apply immediately', () {
      final a = PrefetchAdaptation(baseWindow: 10, baseConcurrency: 6);
      expect(a.update(20 * 1024 * 1024), isTrue);
      expect((a.window, a.concurrency), (24, 12));
      expect(a.update(100 * 1024), isTrue);
      expect((a.window, a.concurrency), (8, 4));
    });
  });

  group('byte-bounded prefetch (large segments vs cache cap)', () {
    const mib = 1024 * 1024;
    test('typical segments keep the count window', () {
      // 96 MiB cap, 3 MiB segments: (96*3/4)/3 = 24 >= window.
      expect(
        byteBoundedPrefetchWindow(
          window: 16,
          cacheCapBytes: 96 * mib,
          estSegmentBytes: 3 * mib,
        ),
        16,
      );
      expect(
        byteBoundedPrefetchWindow(
          window: 24,
          cacheCapBytes: 96 * mib,
          estSegmentBytes: 2 * mib,
        ),
        24,
      );
      // Unknown size yet: count window stands.
      expect(
        byteBoundedPrefetchWindow(
          window: 16,
          cacheCapBytes: 96 * mib,
          estSegmentBytes: 0,
        ),
        16,
      );
    });

    test('large segments shrink window to fit 3/4 of cap', () {
      // Was: 16 x 8 MiB = 128 MiB into 96 MiB -> LRU evicted the
      // next-needed segment, demand re-download thrash.
      expect(
        byteBoundedPrefetchWindow(
          window: 16,
          cacheCapBytes: 96 * mib,
          estSegmentBytes: 8 * mib,
        ),
        9,
      );
      expect(
        byteBoundedPrefetchWindow(
          window: 24,
          cacheCapBytes: 96 * mib,
          estSegmentBytes: 4 * mib,
        ),
        18,
      );
      // Smooth 32 MiB cap.
      expect(
        byteBoundedPrefetchWindow(
          window: 8,
          cacheCapBytes: 32 * mib,
          estSegmentBytes: 4 * mib,
        ),
        6,
      );
      expect(
        byteBoundedPrefetchWindow(
          window: 8,
          cacheCapBytes: 32 * mib,
          estSegmentBytes: 8 * mib,
        ),
        3,
      );
      // Floor of 3 even for huge segments / secondary cap.
      expect(
        byteBoundedPrefetchWindow(
          window: 16,
          cacheCapBytes: 24 * mib,
          estSegmentBytes: 16 * mib,
        ),
        3,
      );
    });

    test('byte gate reserves one segment for demand', () {
      // Ahead 80 + 1 in flight + 1 new = 96 > 96-8 limit: block.
      expect(
        prefetchByteBudgetAllows(
          aheadBytes: 80 * mib,
          prefetchInFlight: 1,
          estSegmentBytes: 8 * mib,
          cacheCapBytes: 96 * mib,
        ),
        isFalse,
      );
      // Ahead 64 + 2x8 = 80 <= 88: allow.
      expect(
        prefetchByteBudgetAllows(
          aheadBytes: 64 * mib,
          prefetchInFlight: 1,
          estSegmentBytes: 8 * mib,
          cacheCapBytes: 96 * mib,
        ),
        isTrue,
      );
      // Unknown size / tiny cap never hard-blocks the first one.
      expect(
        prefetchByteBudgetAllows(
          aheadBytes: 0,
          prefetchInFlight: 0,
          estSegmentBytes: 0,
          cacheCapBytes: 96 * mib,
        ),
        isTrue,
      );
      expect(
        prefetchByteBudgetAllows(
          aheadBytes: 0,
          prefetchInFlight: 0,
          estSegmentBytes: 16 * mib,
          cacheCapBytes: 8 * mib,
        ),
        isTrue,
      );
    });
  });

  group('shouldRetrySegment', () {
    test('stall/socket/5xx/429 retry once; 4xx and own aborts do not', () {
      expect(shouldRetrySegment(attempt: 0), isTrue);
      expect(shouldRetrySegment(attempt: 0, statusCode: 503), isTrue);
      expect(shouldRetrySegment(attempt: 0, statusCode: 429), isTrue);
      expect(shouldRetrySegment(attempt: 0, statusCode: 404), isFalse);
      expect(shouldRetrySegment(attempt: 0, statusCode: 403), isFalse);
      expect(shouldRetrySegment(attempt: 1), isFalse);
      expect(shouldRetrySegment(attempt: 0, abortedByUs: true), isFalse);
    });
  });

  test('reorderPrefetchQueue puts the needed window first', () {
    Uri u(String n) => Uri.parse('https://cdn.example/$n.ts');
    final queue = [u('far1'), u('far2'), u('next2')];
    final window = [u('next1'), u('next2'), u('next3')];
    expect(reorderPrefetchQueue(queue, window).map((e) => e.path), [
      '/next1.ts',
      '/next2.ts',
      '/next3.ts',
      '/far1.ts',
      '/far2.ts',
    ]);
  });

  test('screeningWorkerCap yields to playback', () {
    expect(
      screeningWorkerCap(workers: 16, playbackActive: false, deep: false),
      16,
    );
    expect(
      screeningWorkerCap(workers: 16, playbackActive: true, deep: false),
      2,
    );
    expect(screeningWorkerCap(workers: 8, playbackActive: true, deep: true), 1);
    expect(
      screeningWorkerCap(workers: 1, playbackActive: true, deep: false),
      1,
    );
  });

  test('user-source client keeps connections alive (pool tuning)', () {
    final client = createUserSourceHttpClient();
    addTearDown(() => client.close(force: true));
    expect(client.idleTimeout, const Duration(seconds: 90));
    expect(client.maxConnectionsPerHost, 8);
    expect(client.connectionTimeout, const Duration(seconds: 10));
    expect(client.autoUncompress, isTrue);
  });

  test('checkAll throttles concurrency while playback is active', () async {
    var running = 0;
    var maxRunning = 0;
    final service = SiteHealthService(
      probe: (s, depth, onStage) async {
        running++;
        if (running > maxRunning) maxRunning = running;
        await Future<void>.delayed(const Duration(milliseconds: 60));
        running--;
        return SiteHealth(
          status: SiteHealthStatus.partial,
          level: SiteHealthLevel.pending,
          stage: SiteCheckStage.list,
          depth: depth,
          checkedAt: DateTime.now(),
        );
      },
      loadRaw: () async => null,
      saveRaw: (_) async {},
      dnsLookup: (_) async {},
    );
    VodSite site(String k) => VodSite(
      key: k,
      name: k,
      api: 'https://$k.example/api.php/provide/vod/',
      type: 1,
      sourceId: 'src1',
    );
    await service.checkAll(
      [for (var i = 0; i < 8; i++) site('s$i')],
      force: true,
      depth: SiteCheckDepth.quick,
      concurrencyOverride: 8,
      playbackActive: () => true,
    );
    expect(maxRunning, lessThanOrEqualTo(2));
  });

  test('master playlist: variant fetched once, segments prefetched '
      'before mpv asks, variant request reuses the fetch', () async {
    var variantHits = 0;
    var segmentHits = 0;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sub = upstream.listen((req) async {
      switch (req.uri.path) {
        case '/master.m3u8':
          req.response.write(
            '#EXTM3U\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360\n'
            'low/index.m3u8\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080\n'
            'high/index.m3u8\n',
          );
        case '/low/index.m3u8':
        case '/high/index.m3u8':
          variantHits++;
          req.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
            '#EXTINF:6,\nseg1.ts\n#EXTINF:6,\nseg2.ts\n#EXT-X-ENDLIST\n',
          );
        default:
          if (req.uri.path.endsWith('.ts')) {
            segmentHits++;
            req.response.add(List.filled(4096, 0x47));
          } else {
            req.response.statusCode = HttpStatus.notFound;
          }
      }
      await req.response.close();
    });
    addTearDown(() async {
      await sub.cancel();
      await upstream.close(force: true);
    });

    final playback = await HlsProxy.instance.prepare(
      'http://127.0.0.1:${upstream.port}/master.m3u8',
      headers: const {},
      isLive: false,
      maxHeight: 720,
    );
    expect(playback, isNotNull);
    addTearDown(() => HlsProxy.instance.release(playback!.sessionId));
    // Clarity cap 720 -> prefetched variant is the 360p tier, and
    // prepare() already waited for it: segments are in flight /
    // cached before mpv opens anything.
    expect(playback!.variants, hasLength(2));
    expect(playback.selectedVariant?.height, 360);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(segmentHits, greaterThanOrEqualTo(1));
    expect(playback.stats().cachedSegments, greaterThanOrEqualTo(1));

    // mpv flow: master -> variant -> segment, all via proxy.
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    Future<String> getText(String url) async {
      final resp = await (await client.getUrl(Uri.parse(url))).close();
      return resp.transform(utf8.decoder).join();
    }

    final master = await getText(playback.url);
    final variantLine = master
        .split('\n')
        .firstWhere((l) => l.contains('/r?u='));
    final variant = await getText(variantLine.trim());
    // The variant playlist came from the init-time fetch.
    expect(variantHits, 1);
    final segLine = variant.split('\n').firstWhere((l) => l.contains('/r?u='));
    final segResp = await (await client.getUrl(Uri.parse(segLine.trim())))
        .close();
    final segBytes = await segResp.fold<int>(0, (n, c) => n + c.length);
    expect(segResp.statusCode, 200);
    expect(segBytes, 4096);
    expect(HlsProxy.instance.playbackDemandActive, isTrue);
  });

  test(
    'stalled segment is aborted and retried on a fresh connection',
    () async {
      var segHits = 0;
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sub = upstream.listen((req) async {
        if (req.uri.path == '/index.m3u8') {
          req.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
            '#EXTINF:6,\nseg1.ts\n#EXT-X-ENDLIST\n',
          );
          await req.response.close();
        } else if (req.uri.path == '/seg1.ts') {
          segHits++;
          if (segHits == 1) {
            // Wedged edge: headers + a trickle, then silence.
            req.response.add(List.filled(128, 0x47));
            await req.response.flush();
            // Never close; the proxy stall timeout must abort us.
          } else {
            req.response.add(List.filled(8192, 0x47));
            await req.response.close();
          }
        } else {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        }
      });
      addTearDown(() async {
        await sub.cancel();
        await upstream.close(force: true);
      });

      final playback = await HlsProxy.instance.prepare(
        'http://127.0.0.1:${upstream.port}/index.m3u8',
        headers: const {},
        isLive: false,
      );
      expect(playback, isNotNull);
      addTearDown(() => HlsProxy.instance.release(playback!.sessionId));

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final playlistResp = await (await client.getUrl(Uri.parse(playback!.url)))
          .close();
      final playlist = await playlistResp.transform(utf8.decoder).join();
      final segLine = playlist
          .split('\n')
          .firstWhere((l) => l.contains('/r?u='));
      // Demand request joins the stalled prefetch; after the 6s
      // stall timeout the retry must deliver the full segment.
      final segResp = await (await client.getUrl(Uri.parse(segLine.trim())))
          .close()
          .timeout(const Duration(seconds: 20));
      final segBytes = await segResp.fold<int>(0, (n, c) => n + c.length);
      expect(segResp.statusCode, 200);
      expect(segBytes, 8192);
      expect(segHits, 2);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test('stale pre-resolve cache hit re-warms DNS + proxy', () async {
    var now = DateTime(2026, 12, 27, 12);
    var parseCalls = 0;
    final dnsHosts = <String>[];
    var proxyWarms = 0;
    final pre = PlaybackPreResolver(
      ttl: const Duration(minutes: 10),
      dnsWarmer: dnsHosts.add,
      proxyWarmer: (url, {required headers, required isLive, maxHeight}) {
        proxyWarms++;
        return true;
      },
      now: () => now,
    );
    PlaybackFallbackChain chain() => PlaybackFallbackChain(
      parses: const [
        ParseInterface(name: 'p1', url: 'https://parse.example/?url='),
      ],
      parseResolver: (_, _) async {
        parseCalls++;
        return (
          url: 'https://cdn.example.com/v.m3u8',
          headers: const <String, String>{},
        );
      },
    );
    const page = 'https://site.example/play/1.html';
    await pre.resolve(chain: chain(), rawUrl: page, needsResolve: true);
    expect(parseCalls, 1);
    expect(proxyWarms, 1);
    // Immediate hit: no redundant re-warm.
    await pre.resolve(chain: chain(), rawUrl: page, needsResolve: true);
    expect(proxyWarms, 1);
    // Hit 2 minutes later: session/DNS may have cooled, re-warm.
    now = now.add(const Duration(minutes: 2));
    dnsHosts.clear();
    await pre.resolve(chain: chain(), rawUrl: page, needsResolve: true);
    expect(parseCalls, 1);
    expect(proxyWarms, 2);
    expect(dnsHosts, contains('cdn.example.com'));
  });
}
