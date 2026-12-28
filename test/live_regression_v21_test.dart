import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/hls_proxy.dart';

// v0.21 item 5: live regression (v0.19 live worked, v0.20 broke
// it). Root causes were VOD network optimizations applied to
// source-paced live streams:
//  - 6s segment stall abort + 12s header timeout + 45s total cap
//    killed slow-drip live-edge segments (retry hit the same
//    drip, mpv got 502, segment rolled out of the playlist);
//  - aggregate-bandwidth adaptation read live's source-paced
//    bytes/sec as a slow pipe and downshifted;
//  - prefetch queue retained segments that rolled out of the
//    live window, burning slots on expired segments;
//  - demand-yielding capped prefetch starts for the whole
//    duration of a (steady-state) live demand drip;
//  - prepare() blocked up to 4s on the master variant fetch;
//  - an older variant fetch completing last overwrote the newer
//    live variant playlist and stamped it fresh.
// VOD behaviour must stay exactly as v0.20 (also covered by
// network_v20_test.dart).

Future<void> _until(bool Function() condition, String what) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  group('segmentTiming', () {
    test('VOD budgets scale with target duration (v0.24)', () {
      // Was fixed 6s stall / 45s total (v0.20), which false-killed
      // long-segment VOD. Now stall = clamp(1.5x target, 10, 20)s,
      // total = clamp(3x target, 45, 180)s.
      final t = segmentTiming(isLive: false, targetDurationSeconds: 6);
      expect(t.headerTimeout, const Duration(seconds: 12));
      expect(t.stallTimeout, const Duration(seconds: 10));
      expect(t.totalCap, const Duration(seconds: 45));
      final long = segmentTiming(isLive: false, targetDurationSeconds: 20);
      expect(long.stallTimeout, const Duration(seconds: 20));
      expect(long.totalCap, const Duration(seconds: 60));
      final huge = segmentTiming(isLive: false, targetDurationSeconds: 120);
      expect(huge.stallTimeout, const Duration(seconds: 20));
      expect(huge.totalCap, const Duration(seconds: 180));
      final mid = segmentTiming(isLive: false, targetDurationSeconds: 10);
      expect(mid.stallTimeout, const Duration(seconds: 15));
      expect(mid.totalCap, const Duration(seconds: 45));
    });

    test('live stall budget scales with target duration, clamped', () {
      // Normal live drip gaps run to a whole target duration;
      // the budget must sit well above that.
      expect(
        segmentTiming(isLive: true, targetDurationSeconds: 6).stallTimeout,
        const Duration(seconds: 18),
      );
      expect(
        segmentTiming(isLive: true, targetDurationSeconds: 2).stallTimeout,
        const Duration(seconds: 15),
      );
      expect(
        segmentTiming(isLive: true, targetDurationSeconds: 10).stallTimeout,
        const Duration(seconds: 30),
      );
      final t = segmentTiming(isLive: true, targetDurationSeconds: 6);
      expect(t.headerTimeout, const Duration(seconds: 20));
      expect(t.totalCap, const Duration(seconds: 120));
    });
  });

  test('reorderPrefetchQueue dropStale prunes rolled-out live segments', () {
    Uri u(String n) => Uri.parse('https://cdn.example/$n.ts');
    final queue = [u('rolled1'), u('rolled2'), u('edge2')];
    final window = [u('edge1'), u('edge2'), u('edge3')];
    // Live: only the current window survives.
    expect(
      reorderPrefetchQueue(
        queue,
        window,
        dropStale: true,
      ).map((e) => e.path),
      ['/edge1.ts', '/edge2.ts', '/edge3.ts'],
    );
    // VOD (default): far-ahead queued segments are retained.
    expect(reorderPrefetchQueue(queue, window).map((e) => e.path), [
      '/edge1.ts',
      '/edge2.ts',
      '/edge3.ts',
      '/rolled1.ts',
      '/rolled2.ts',
    ]);
  });

  test('prefetchStartLimit yields for VOD demand, not for live', () {
    expect(
      prefetchStartLimit(concurrency: 6, demandInFlight: 1, isLive: false),
      4,
    );
    expect(
      prefetchStartLimit(concurrency: 6, demandInFlight: 0, isLive: false),
      6,
    );
    // Live demand drip is steady state; prefetch must not starve.
    expect(
      prefetchStartLimit(concurrency: 6, demandInFlight: 1, isLive: true),
      6,
    );
  });

  test(
    'live slow-drip segment survives a >6s inter-chunk gap',
    () async {
      // The core v0.20 regression: chunk, silence longer than the
      // VOD 6s stall timeout, rest of the segment. v0.20 aborted,
      // retried into the same drip, aborted again -> 502.
      final segHits = <String, int>{};
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sub = upstream.listen((req) async {
        if (req.uri.path == '/live.m3u8') {
          req.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
            '#EXT-X-MEDIA-SEQUENCE:100\n'
            '#EXTINF:6,\nseg100.ts\n'
            '#EXTINF:6,\nseg101.ts\n'
            '#EXTINF:6,\nseg102.ts\n',
          );
          await req.response.close();
        } else if (req.uri.path.endsWith('.ts')) {
          segHits[req.uri.path] = (segHits[req.uri.path] ?? 0) + 1;
          req.response.add(List.filled(64 * 1024, 0x47));
          await req.response.flush();
          await Future<void>.delayed(const Duration(seconds: 7));
          req.response.add(List.filled(64 * 1024, 0x47));
          await req.response.close();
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
        'http://127.0.0.1:${upstream.port}/live.m3u8',
        headers: const {},
        isLive: true,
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
      final segResp = await (await client.getUrl(Uri.parse(segLine.trim())))
          .close()
          .timeout(const Duration(seconds: 20));
      final segBytes = await segResp.fold<int>(0, (n, c) => n + c.length);
      expect(segResp.statusCode, 200);
      expect(segBytes, 128 * 1024);
      // No abort + retry: exactly one upstream fetch.
      expect(segHits['/seg100.ts'], 1);
      // Live downloads must not feed bandwidth adaptation: this
      // segment measured ~18 KiB/s source-paced, which v0.20 read
      // as a decisively slow pipe.
      expect(playback.stats().speedBps, 0);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test('live rolling playlist: refresh serves the new window', () async {
    var sequence = 1;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sub = upstream.listen((req) async {
      if (req.uri.path == '/live.m3u8') {
        final first = sequence;
        req.response.write(
          '#EXTM3U\n#EXT-X-TARGETDURATION:1\n'
          '#EXT-X-MEDIA-SEQUENCE:$first\n'
          '#EXTINF:1,\na$first.ts\n'
          '#EXTINF:1,\na${first + 1}.ts\n'
          '#EXTINF:1,\na${first + 2}.ts\n',
        );
      } else if (req.uri.path.endsWith('.ts')) {
        req.response.add(List.filled(4096, 0x47));
      } else {
        req.response.statusCode = HttpStatus.notFound;
      }
      await req.response.close();
    });
    addTearDown(() async {
      await sub.cancel();
      await upstream.close(force: true);
    });

    final playback = await HlsProxy.instance.prepare(
      'http://127.0.0.1:${upstream.port}/live.m3u8',
      headers: const {},
      isLive: true,
    );
    expect(playback, isNotNull);
    addTearDown(() => HlsProxy.instance.release(playback!.sessionId));

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    Future<String> getPlaylist() async {
      final resp = await (await client.getUrl(Uri.parse(playback!.url)))
          .close();
      expect(resp.statusCode, 200);
      return resp.transform(utf8.decoder).join();
    }

    final first = await getPlaylist();
    expect(first, contains('a1.ts'));
    // Window rolls: a1 expires, a4 appears at the edge. Past half
    // the (1s) target duration the proxy must refetch, not serve
    // the stale window.
    sequence = 2;
    await Future<void>.delayed(const Duration(milliseconds: 700));
    final rolled = await getPlaylist();
    expect(rolled, contains('a4.ts'));
    expect(rolled, isNot(contains('a1.ts')));

    // The new edge segment is fetchable through the proxy.
    final edgeLine = rolled
        .split('\n')
        .lastWhere((l) => l.contains('/r?u='));
    final segResp = await (await client.getUrl(Uri.parse(edgeLine.trim())))
        .close();
    final segBytes = await segResp.fold<int>(0, (n, c) => n + c.length);
    expect(segResp.statusCode, 200);
    expect(segBytes, 4096);
  });

  test(
    'live master: prepare does not block on variant fetch, and a '
    'superseded variant fetch cannot overwrite the newer playlist',
    () async {
      var variantHits = 0;
      final segHits = <String>[];
      final gateFirstVariant = Completer<void>();
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sub = upstream.listen((req) async {
        switch (req.uri.path) {
          case '/master.m3u8':
            // TARGETDURATION in the master only sets the proxy's
            // staleness clock for this test (stale after 500ms).
            req.response.write(
              '#EXTM3U\n#EXT-X-TARGETDURATION:1\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=1000000\n'
              'variant/index.m3u8\n',
            );
            await req.response.close();
          case '/variant/index.m3u8':
            variantHits++;
            if (variantHits == 1) {
              // First (init-time) fetch: held until the test
              // releases it, then returns the OLD window.
              await gateFirstVariant.future;
              req.response.write(
                '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
                '#EXT-X-MEDIA-SEQUENCE:1\n'
                '#EXTINF:6,\nold1.ts\n#EXTINF:6,\nold2.ts\n',
              );
            } else {
              req.response.write(
                '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
                '#EXT-X-MEDIA-SEQUENCE:2\n'
                '#EXTINF:6,\nnew1.ts\n#EXTINF:6,\nnew2.ts\n',
              );
            }
            await req.response.close();
          default:
            if (req.uri.path.endsWith('.ts')) {
              segHits.add(req.uri.path);
              req.response.add(List.filled(4096, 0x47));
            } else {
              req.response.statusCode = HttpStatus.notFound;
            }
            await req.response.close();
        }
      });
      addTearDown(() async {
        if (!gateFirstVariant.isCompleted) gateFirstVariant.complete();
        await sub.cancel();
        await upstream.close(force: true);
      });

      final sw = Stopwatch()..start();
      final playback = await HlsProxy.instance.prepare(
        'http://127.0.0.1:${upstream.port}/master.m3u8',
        headers: const {},
        isLive: true,
      );
      sw.stop();
      expect(playback, isNotNull);
      addTearDown(() => HlsProxy.instance.release(playback!.sessionId));
      // v0.20 waited up to 4s here; live must not block first frame
      // on the variant fetch.
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)));

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      Future<String> getText(String url) async {
        final resp = await (await client.getUrl(Uri.parse(url))).close();
        expect(resp.statusCode, 200);
        return resp.transform(utf8.decoder).join();
      }

      // Master goes stale -> refresh starts a second variant fetch,
      // which returns the NEW window and prefetches its segments.
      await Future<void>.delayed(const Duration(milliseconds: 700));
      final master = await getText(playback!.url);
      final variantLine = master
          .split('\n')
          .firstWhere((l) => l.contains('/r?u='))
          .trim();
      await _until(
        () => segHits.any((p) => p.endsWith('new1.ts')),
        'new-window segment prefetch',
      );

      // Now the superseded first fetch completes with the old
      // window. It must neither overwrite the stored variant
      // playlist nor prefetch its expired segments.
      gateFirstVariant.complete();
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(segHits.any((p) => p.contains('old')), isFalse);

      final variant = await getText(variantLine);
      expect(variant, contains('new1.ts'));
      expect(variant, isNot(contains('old1.ts')));
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
