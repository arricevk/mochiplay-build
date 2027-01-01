import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/hls_proxy.dart';
import 'package:mochiplay/services/perf_profile.dart';

// v0.24 路A (memory/proxy audit): global cache budget + session
// ceiling, download byte ceilings, playlist fallback/refresh,
// prefetch no-retry, trim protecting the current session,
// diagnostics export.

Future<void> _until(bool Function() condition, String what) async {
  final deadline = DateTime.now().add(const Duration(seconds: 8));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  final released = <String>[];

  tearDown(() {
    for (final id in released) {
      HlsProxy.instance.release(id);
    }
    released.clear();
    HlsProxy.instance.debugCacheCapOverrideBytes = null;
    PerfProfileService.instance.profile.value = PerfProfile.standard;
    HlsProxy.instance.applyPerfProfile(PerfProfile.standard);
  });

  Future<ProxyPlayback> prep(
    String url, {
    bool isLive = false,
    bool prewarm = false,
  }) async {
    final playback = await HlsProxy.instance.prepare(
      url,
      headers: const {},
      isLive: isLive,
      prewarm: prewarm,
    );
    expect(playback, isNotNull);
    released.add(playback!.sessionId);
    return playback;
  }

  Future<(int, List<int>)> getBytes(HttpClient client, String url) async {
    final resp = await (await client.getUrl(Uri.parse(url))).close();
    final bytes = await resp.fold<List<int>>([], (a, c) => a..addAll(c));
    return (resp.statusCode, bytes);
  }

  Future<String> getText(HttpClient client, String url) async {
    final (code, bytes) = await getBytes(client, url);
    expect(code, 200);
    return utf8.decode(bytes);
  }

  String firstSegLine(String playlist) =>
      playlist.split('\n').firstWhere((l) => l.contains('/r?u=')).trim();

  test('retry policy: prefetch and oversized never retry', () {
    expect(shouldRetrySegment(attempt: 0, statusCode: 503), isTrue);
    expect(
      shouldRetrySegment(attempt: 0, statusCode: 503, isPrefetch: true),
      isFalse,
    );
    expect(shouldRetrySegment(attempt: 0, isPrefetch: true), isFalse);
    expect(
      shouldRetrySegment(attempt: 0, statusCode: 429, isPrefetch: true),
      isFalse,
    );
    expect(shouldRetrySegment(attempt: 0, oversized: true), isFalse);
    expect(segmentDownloadCapBytes(isSmooth: false), 32 << 20);
    expect(segmentDownloadCapBytes(isSmooth: true), 16 << 20);
    expect(HlsProxy.playlistCapBytes, 4 << 20);
    expect(HlsProxy.maxSessions, 3);
    expect(HlsProxy.cacheCapBytes, 64 << 20);
  });

  test('session ceiling: fourth session evicts the oldest', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sub = upstream.listen((req) async {
      if (req.uri.path.endsWith('.m3u8')) {
        req.response.write(
          '#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nseg.ts\n',
        );
      } else {
        req.response.add(List.filled(4096, 0x47));
      }
      await req.response.close();
    });
    addTearDown(() async {
      await sub.cancel();
      await upstream.close(force: true);
    });

    final urls = [
      for (var i = 1; i <= 4; i++) 'http://127.0.0.1:${upstream.port}/s$i.m3u8',
    ];
    for (final url in urls) {
      await prep(url);
    }
    final diag = HlsProxy.instance.diagnostics;
    expect(diag.sessionCount, HlsProxy.maxSessions);
    expect(HlsProxy.instance.isWarmed(urls.first, headers: const {}), isFalse);
    expect(HlsProxy.instance.isWarmed(urls.last, headers: const {}), isTrue);
  });

  test('global budget: current gets full cap, older a quarter; '
      'trim severity2 clears older, only halves current', () async {
    HlsProxy.instance.debugCacheCapOverrideBytes = 1 << 20;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sub = upstream.listen((req) async {
      switch (req.uri.path) {
        case '/b.m3u8':
          req.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nb1.ts\n',
          );
        case '/a.m3u8':
          req.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
            '#EXTINF:6,\na1.ts\n#EXTINF:6,\na2.ts\n',
          );
        case '/b1.ts':
          req.response.add(List.filled(100 * 1024, 0x47));
        default:
          req.response.add(List.filled(400 * 1024, 0x47));
      }
      await req.response.close();
    });
    addTearDown(() async {
      await sub.cancel();
      await upstream.close(force: true);
    });
    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    // B plays first (demand), then A takes over.
    final b = await prep('http://127.0.0.1:${upstream.port}/b.m3u8');
    final bPlaylist = await getText(client, b.url);
    await getBytes(client, firstSegLine(bPlaylist));
    final a = await prep('http://127.0.0.1:${upstream.port}/a.m3u8');
    final aPlaylist = await getText(client, a.url);
    await getBytes(client, firstSegLine(aPlaylist));

    ProxySessionDiagnostics diagOf(String id) =>
        HlsProxy.instance.diagnostics.sessions.firstWhere((s) => s.id == id);
    await _until(
      () => diagOf(a.sessionId).cacheBytes >= 800 * 1024,
      'A prefetch fills cache',
    );
    final diag = HlsProxy.instance.diagnostics;
    expect(diag.globalCacheBytes, lessThanOrEqualTo(1 << 20));
    expect(diag.globalCacheCapBytes, 1 << 20);
    expect(diagOf(a.sessionId).cacheCapBytes, 1 << 20);
    expect(diagOf(b.sessionId).cacheCapBytes, 256 * 1024);
    expect(diag.toMap()['sessionCount'], 2);
    expect(diag.summary, contains('proxy sessions 2/3'));

    // Severity 2: B (non-current) cleared, A only halved.
    HlsProxy.instance.trimCaches(TrimLevel.complete);
    expect(diagOf(b.sessionId).cacheBytes, 0);
    expect(diagOf(a.sessionId).cacheBytes, greaterThan(0));
    expect(diagOf(a.sessionId).cacheBytes, lessThanOrEqualTo(512 * 1024));
  });

  test('prefetch failure does not retry; demand retries once', () async {
    var segHits = 0;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sub = upstream.listen((req) async {
      if (req.uri.path.endsWith('.m3u8')) {
        req.response.write(
          '#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nseg.ts\n',
        );
      } else {
        segHits++;
        req.response.statusCode = HttpStatus.internalServerError;
      }
      await req.response.close();
    });
    addTearDown(() async {
      await sub.cancel();
      await upstream.close(force: true);
    });
    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    final playback = await prep('http://127.0.0.1:${upstream.port}/vod.m3u8');
    await _until(() => segHits >= 1, 'prefetch attempt');
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(segHits, 1, reason: 'prefetch must not retry immediately');

    final playlist = await getText(client, playback.url);
    final (code, _) = await getBytes(client, firstSegLine(playlist));
    expect(code, HttpStatus.badGateway);
    expect(segHits, 3, reason: 'demand keeps exactly one retry');
  });

  test('segment 403 refreshes playlist and retries fresh URL', () async {
    var playlistHits = 0;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sub = upstream.listen((req) async {
      if (req.uri.path.endsWith('.m3u8')) {
        playlistHits++;
        final tok = playlistHits == 1 ? 1 : 2;
        req.response.write(
          '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
          '#EXTINF:6,\nseg.ts?tok=$tok\n',
        );
      } else if (req.uri.queryParameters['tok'] == '2') {
        req.response.add(List.filled(4096, 0x47));
      } else {
        req.response.statusCode = HttpStatus.forbidden;
      }
      await req.response.close();
    });
    addTearDown(() async {
      await sub.cancel();
      await upstream.close(force: true);
    });
    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    final playback = await prep('http://127.0.0.1:${upstream.port}/vod.m3u8');
    // Prefetch hits the expired URL and kicks a background refresh.
    await _until(() => playlistHits >= 2, 'background playlist refresh');
    final playlist = await getText(client, playback.url);
    final (code, bytes) = await getBytes(client, firstSegLine(playlist));
    expect(code, 200);
    expect(bytes.length, 4096);
  });

  test('live playlist refresh failure serves cached table', () async {
    var fail = false;
    var playlistHits = 0;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sub = upstream.listen((req) async {
      if (req.uri.path.endsWith('.m3u8')) {
        playlistHits++;
        if (fail) {
          req.response.statusCode = HttpStatus.internalServerError;
        } else {
          req.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:1\n'
            '#EXT-X-MEDIA-SEQUENCE:1\n#EXTINF:1,\na1.ts\n',
          );
        }
      } else {
        req.response.add(List.filled(4096, 0x47));
      }
      await req.response.close();
    });
    addTearDown(() async {
      await sub.cancel();
      await upstream.close(force: true);
    });
    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    final playback = await prep(
      'http://127.0.0.1:${upstream.port}/live.m3u8',
      isLive: true,
    );
    expect(await getText(client, playback.url), contains('a1.ts'));
    fail = true;
    await Future<void>.delayed(const Duration(milliseconds: 700));
    // Origin now 500s (retried once on a fresh connection), but
    // mpv still gets the last good table instead of a 502.
    expect(await getText(client, playback.url), contains('a1.ts'));
    expect(playlistHits, greaterThanOrEqualTo(3));
  });

  test('oversized segment aborts without retry (smooth 16 MiB)', () async {
    PerfProfileService.instance.profile.value = PerfProfile.smooth;
    HlsProxy.instance.applyPerfProfile(PerfProfile.smooth);
    var segHits = 0;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sub = upstream.listen((req) async {
      try {
        if (req.uri.path.endsWith('.m3u8')) {
          req.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nbig.ts\n',
          );
        } else {
          segHits++;
          req.response.add(List.filled(17 << 20, 0x47));
        }
        await req.response.close();
      } catch (_) {}
    });
    addTearDown(() async {
      await sub.cancel();
      await upstream.close(force: true);
    });
    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    final playback = await prep('http://127.0.0.1:${upstream.port}/vod.m3u8');
    await _until(() => segHits >= 1, 'prefetch oversized attempt');
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(segHits, 1);
    final playlist = await getText(client, playback.url);
    final (code, _) = await getBytes(client, firstSegLine(playlist));
    expect(code, HttpStatus.badGateway);
    expect(
      segHits,
      1,
      reason: 'known oversized: demand 502s without re-download (v62)',
    );
  });

  test('oversized playlist is rejected without retry', () async {
    var playlistHits = 0;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sub = upstream.listen((req) async {
      playlistHits++;
      req.response.write('#EXTM3U\n#${'x' * (5 << 20)}\n#EXTINF:6,\nseg.ts\n');
      await req.response.close();
    });
    addTearDown(() async {
      await sub.cancel();
      await upstream.close(force: true);
    });

    final playback = await HlsProxy.instance.prepare(
      'http://127.0.0.1:${upstream.port}/vod.m3u8',
      headers: const {},
      isLive: false,
    );
    expect(playback, isNull);
    expect(playlistHits, 1);
  });

  test('forceRefresh public entry refreshes reused VOD session', () async {
    var segName = 'old.ts';
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sub = upstream.listen((req) async {
      if (req.uri.path.endsWith('.m3u8')) {
        req.response.write(
          '#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\n$segName\n',
        );
      } else {
        req.response.add(List.filled(4096, 0x47));
      }
      await req.response.close();
    });
    addTearDown(() async {
      await sub.cancel();
      await upstream.close(force: true);
    });
    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    final playback = await prep('http://127.0.0.1:${upstream.port}/vod.m3u8');
    expect(await getText(client, playback.url), contains('old.ts'));
    segName = 'new.ts';
    expect(await playback.forceRefresh(), isTrue);
    expect(await getText(client, playback.url), contains('new.ts'));
    expect(
      await HlsProxy.instance.forceRefreshPlaylist(playback.sessionId),
      isTrue,
    );
    expect(await HlsProxy.instance.forceRefreshPlaylist('nope'), isFalse);
  });
}
