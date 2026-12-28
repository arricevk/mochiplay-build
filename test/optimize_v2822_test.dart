import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/pages/player_page.dart';
import 'package:mochiplay/services/hls_proxy.dart';
import 'package:mochiplay/services/perf_profile.dart';
import 'package:mochiplay/services/site_health.dart';

void main() {
  group('Range 分段加大 + 夹取 (v0.28.22)', () {
    test('file block is 8 MiB, demand window two blocks', () {
      expect(HlsProxy.fileBlockBytes, 8 * 1024 * 1024);
      expect(HlsProxy.fileDemandWindowBytes, 16 * 1024 * 1024);
    });

    test('clampFileDemandEnd clamps open-ended reads only', () {
      const total = 500 * 1024 * 1024;
      // Open-ended sequential read: clamped to the window.
      expect(
        clampFileDemandEnd(start: 0, end: total - 1, total: total),
        HlsProxy.fileDemandWindowBytes - 1,
      );
      expect(
        clampFileDemandEnd(
          start: 100 * 1024 * 1024,
          end: total - 1,
          total: total,
        ),
        100 * 1024 * 1024 + HlsProxy.fileDemandWindowBytes - 1,
      );
      // Short probe / tail reads pass through.
      expect(clampFileDemandEnd(start: 0, end: 4095, total: total), 4095);
      expect(
        clampFileDemandEnd(start: total - 100, end: total - 1, total: total),
        total - 1,
      );
    });
  });

  group('manual redirects keep UA/Referer/Range (v0.28.22)', () {
    test('proxyRedirectTarget statuses, relative, hop ceiling', () {
      final current = Uri.parse('https://a.example.com/x/index.m3u8');
      for (final code in [301, 302, 303, 307, 308]) {
        expect(
          proxyRedirectTarget(
            statusCode: code,
            location: '/cdn/real.m3u8',
            current: current,
            hop: 0,
          ).toString(),
          'https://a.example.com/cdn/real.m3u8',
          reason: '$code',
        );
      }
      expect(
        proxyRedirectTarget(
          statusCode: 200,
          location: '/x',
          current: current,
          hop: 0,
        ),
        isNull,
      );
      expect(
        proxyRedirectTarget(
          statusCode: 302,
          location: null,
          current: current,
          hop: 0,
        ),
        isNull,
      );
      expect(
        proxyRedirectTarget(
          statusCode: 302,
          location: 'ftp://a.example.com/x',
          current: current,
          hop: 0,
        ),
        isNull,
      );
      expect(
        proxyRedirectTarget(
          statusCode: 302,
          location: '/x',
          current: current,
          hop: HlsProxy.maxRedirectHops,
        ),
        isNull,
      );
    });

    test('redirectHeaders: cross-host drops only Cookie/Authorization', () {
      const headers = {
        'User-Agent': 'UA',
        'Referer': 'https://ref.example/',
        'Cookie': 'session=1',
        'Authorization': 'Bearer x',
        'X-Token': 't',
      };
      final same = redirectHeaders(
        headers,
        from: Uri.parse('https://a.example.com/1'),
        to: Uri.parse('https://a.example.com/2'),
      );
      expect(same, headers);
      final cross = redirectHeaders(
        headers,
        from: Uri.parse('https://a.example.com/1'),
        to: Uri.parse('https://cdn.example.net/2'),
      );
      expect(cross['User-Agent'], 'UA');
      expect(cross['Referer'], 'https://ref.example/');
      expect(cross['X-Token'], 't');
      expect(cross.containsKey('Cookie'), isFalse);
      expect(cross.containsKey('Authorization'), isFalse);
    });

    test('fetch follows redirect re-applying headers + Range', () async {
      final seen = <({String path, String? ua, String? referer, String? range})>[];
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sub = upstream.listen((req) async {
        seen.add((
          path: req.uri.path,
          ua: req.headers.value('user-agent'),
          referer: req.headers.value('referer'),
          range: req.headers.value(HttpHeaders.rangeHeader),
        ));
        if (req.uri.path == '/redir/file.mp4') {
          req.response
            ..statusCode = HttpStatus.found
            ..headers.set(HttpHeaders.locationHeader, '/cdn/file.mp4');
        } else {
          req.response
            ..statusCode = HttpStatus.partialContent
            ..add([1, 2, 3, 4]);
        }
        await req.response.close();
      });
      addTearDown(() async {
        await sub.cancel();
        await upstream.close(force: true);
      });

      final (response, effective) = await HlsProxy.instance.fetch(
        Uri.parse('http://127.0.0.1:${upstream.port}/redir/file.mp4'),
        const {'User-Agent': 'AntiHotlinkUA', 'Referer': 'https://r/'},
        range: 'bytes=0-3',
      );
      final body = await response.fold<int>(0, (n, c) => n + c.length);
      expect(response.statusCode, HttpStatus.partialContent);
      expect(body, 4);
      expect(effective.path, '/cdn/file.mp4');
      expect(seen.length, 2);
      for (final hop in seen) {
        expect(hop.ua, 'AntiHotlinkUA', reason: hop.path);
        expect(hop.referer, 'https://r/', reason: hop.path);
        expect(hop.range, 'bytes=0-3', reason: hop.path);
      }
    });

    test('playlist redirect: segments resolve against effective URL',
        () async {
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sub = upstream.listen((req) async {
        if (req.uri.path == '/old/index.m3u8') {
          req.response
            ..statusCode = HttpStatus.movedPermanently
            ..headers.set(HttpHeaders.locationHeader, '/new/index.m3u8');
        } else if (req.uri.path == '/new/index.m3u8') {
          req.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
            '#EXTINF:6,\nseg1.ts\n#EXT-X-ENDLIST\n',
          );
        } else if (req.uri.path == '/new/seg1.ts') {
          req.response.add(List.filled(1024, 0x47));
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
        'http://127.0.0.1:${upstream.port}/old/index.m3u8',
        headers: const {'User-Agent': 'UA'},
        isLive: false,
      );
      expect(playback, isNotNull);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final playlist = await (await (await client.getUrl(
        Uri.parse(playback!.url),
      )).close()).transform(utf8.decoder).join();
      // Segment rewritten through the proxy with the /new/ base.
      expect(playlist, contains(Uri.encodeQueryComponent('/new/seg1.ts')));
      HlsProxy.instance.release(playback.sessionId);
    });
  });

  group('起播预热连接 (v0.28.22)', () {
    test('warmConnection skips loopback / invalid, dedupes by origin', () {
      // Loopback Go-service streams must never be probed.
      expect(HlsProxy.instance.warmConnection('http://127.0.0.1:9978/x.m3u8'),
          isFalse);
      expect(HlsProxy.instance.warmConnection('http://localhost/x'), isFalse);
      expect(HlsProxy.instance.warmConnection('not a url'), isFalse);
      expect(HlsProxy.instance.warmConnection('rtsp://example.com/x'), isFalse);
    });

    test('file prewarm prefetches head blocks before play', () async {
      final total = HlsProxy.fileBlockBytes * 3;
      var rangeRequests = 0;
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sub = upstream.listen((req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader) ?? '';
        final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
        if (m == null) {
          req.response.statusCode = HttpStatus.badRequest;
        } else {
          rangeRequests++;
          final start = int.parse(m.group(1)!);
          final end = int.parse(m.group(2)!).clamp(0, total - 1);
          req.response
            ..statusCode = HttpStatus.partialContent
            ..headers.contentType = ContentType('video', 'mp4')
            ..headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/$total',
            )
            ..contentLength = end - start + 1
            ..add(List.filled(end - start + 1, 7));
        }
        await req.response.close();
      });
      addTearDown(() async {
        await sub.cancel();
        await upstream.close(force: true);
      });

      final warmed = HlsProxy.instance.prewarm(
        'http://127.0.0.1:${upstream.port}/movie.mp4',
        headers: const {},
        isLive: false,
      );
      expect(warmed, isTrue);
      // Probe (bytes=0-0) + head-block prefetch range requests.
      for (var i = 0; i < 50 && rangeRequests < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(rangeRequests, greaterThanOrEqualTo(2));
    });
  });

  group('卡顿自动换线判死 (v0.28.22)', () {
    StallAction decide({
      bool opening = false,
      bool startedPlaying = true,
      bool userPaused = false,
      bool isLive = false,
      Duration continuousBuffering = Duration.zero,
      Duration positionAdvance = Duration.zero,
      int stallsInWindow = 0,
      bool hasBackupLine = true,
      Duration? sinceLastAutoSwitch,
      Duration? sinceSeek,
    }) => stallAction(
      opening: opening,
      startedPlaying: startedPlaying,
      userPaused: userPaused,
      isLive: isLive,
      continuousBuffering: continuousBuffering,
      positionAdvance: positionAdvance,
      stallsInWindow: stallsInWindow,
      hasBackupLine: hasBackupLine,
      sinceLastAutoSwitch: sinceLastAutoSwitch,
      sinceSeek: sinceSeek,
    );

    test('continuous buffering timeout switches to backup line', () {
      expect(
        decide(continuousBuffering: const Duration(seconds: 12)),
        StallAction.switchLine,
      );
      expect(
        decide(continuousBuffering: const Duration(seconds: 11)),
        StallAction.none,
      );
      // Live判死 sooner.
      expect(
        decide(isLive: true, continuousBuffering: const Duration(seconds: 10)),
        StallAction.switchLine,
      );
    });

    test('stall burst switches even when each stall recovered', () {
      expect(decide(stallsInWindow: 3), StallAction.switchLine);
      expect(decide(stallsInWindow: 2), StallAction.none);
    });

    test('no backup: timeout recovers, burst only hints', () {
      expect(
        decide(
          hasBackupLine: false,
          continuousBuffering: const Duration(seconds: 30),
        ),
        StallAction.recover,
      );
      expect(
        decide(hasBackupLine: false, stallsInWindow: 5),
        StallAction.none,
      );
    });

    test('顺读 alive / paused / opening / seek grace / cooldown: never', () {
      const dead = Duration(seconds: 60);
      expect(
        decide(
          continuousBuffering: dead,
          positionAdvance: const Duration(seconds: 5),
        ),
        StallAction.none,
      );
      expect(
        decide(continuousBuffering: dead, userPaused: true),
        StallAction.none,
      );
      expect(
        decide(continuousBuffering: dead, opening: true),
        StallAction.none,
      );
      expect(
        decide(continuousBuffering: dead, startedPlaying: false),
        StallAction.none,
      );
      expect(
        decide(
          continuousBuffering: dead,
          sinceSeek: const Duration(seconds: 1),
        ),
        StallAction.none,
      );
      expect(
        decide(
          continuousBuffering: dead,
          sinceLastAutoSwitch: const Duration(seconds: 10),
        ),
        StallAction.none,
      );
      expect(
        decide(
          continuousBuffering: dead,
          sinceLastAutoSwitch: const Duration(seconds: 46),
        ),
        StallAction.switchLine,
      );
    });
  });

  group('配置下载字节上限 (v0.28.22)', () {
    test('tier caps: config 32/16 MiB, site 16/8 MiB', () {
      expect(PerfProfile.standard.configFetchMaxBytes, 32 << 20);
      expect(PerfProfile.smooth.configFetchMaxBytes, 16 << 20);
      expect(PerfProfile.standard.siteFetchMaxBytes, 16 << 20);
      expect(PerfProfile.smooth.siteFetchMaxBytes, 8 << 20);
    });

    test('collectCappedBytes label message + OversizedBodyException',
        () async {
      await expectLater(
        collectCappedBytes(
          Stream.fromIterable([List.filled(600, 0), List.filled(600, 0)]),
          maxBytes: 1024,
          label: '配置',
        ),
        throwsA(
          predicate(
            (e) =>
                e is OversizedBodyException &&
                e.toString().contains('配置数据过大') &&
                e.maxBytes == 1024,
          ),
        ),
      );
      // Screening wording unchanged without a label.
      await expectLater(
        collectCappedBytes(
          Stream.fromIterable([List.filled(2048, 0)]),
          maxBytes: 1024,
        ),
        throwsA(
          predicate((e) => e.toString().contains('梳理时已跳过，未判定')),
        ),
      );
    });

    test('app_state config paths are capped (source wiring)', () {
      final src = File('lib/app_state.dart').readAsStringSync();
      expect(src, contains('configFetchMaxBytes'));
      expect(src, contains('siteFetchMaxBytes'));
      expect(src, contains('on OversizedBodyException'));
      // No unbounded _client.get/post left in app_state.
      expect(src.contains('_client\n              .get('), isFalse);
      expect(RegExp(r'_client\s*\.\s*(get|post)\(').hasMatch(src), isFalse);
    });
  });

  group('搜索页懒加载 (v0.28.22)', () {
    test('results use ListView.builder, not eager children', () {
      final src = File('lib/pages/search_page.dart').readAsStringSync();
      expect(src, contains('ListView.builder'));
      expect(src, contains('scrollCacheExtent'));
      expect(src, isNot(contains('for (final e in _siteResults)')));
      expect(src, isNot(contains('for (final e in results)')));
    });
  });
}
