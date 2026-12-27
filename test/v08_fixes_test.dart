import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';


import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/home_tab.dart';
import 'package:mochiplay/pages/mine_tab.dart';
import 'package:mochiplay/pages/settings_page.dart';
import 'package:mochiplay/services/hls_proxy.dart';
import 'package:mochiplay/services/playback_manager.dart';
import 'package:mochiplay/services/store.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('PlaybackManager single-active (anti-串音)', () {
    test('acquire stops previous owner before activating new one', () async {
      final manager = PlaybackManager.forTest();
      final log = <String>[];
      final first = await manager.acquire(
        onStop: () async => log.add('stop-first'),
      );
      expect(manager.isActive(first), isTrue);
      final second = await manager.acquire(
        onStop: () async => log.add('stop-second'),
      );
      expect(log, ['stop-first']);
      expect(manager.isActive(first), isFalse);
      expect(manager.isActive(second), isTrue);
    });

    test('superseded owner release does not unregister successor', () async {
      final manager = PlaybackManager.forTest();
      final first = await manager.acquire(onStop: () async {});
      final second = await manager.acquire(onStop: () async {});
      manager.release(first); // late dispose of the old page
      expect(manager.isActive(second), isTrue);
      manager.release(second);
      expect(manager.hasActive, isFalse);
    });

    test('stopActive stops current owner exactly once', () async {
      final manager = PlaybackManager.forTest();
      var stops = 0;
      await manager.acquire(onStop: () async => stops++);
      await manager.stopActive();
      await manager.stopActive();
      expect(stops, 1);
      expect(manager.hasActive, isFalse);
    });

    test('throwing stop callback does not block new owner', () async {
      final manager = PlaybackManager.forTest();
      await manager.acquire(onStop: () async => throw StateError('wedged'));
      final next = await manager.acquire(onStop: () async {});
      expect(manager.isActive(next), isTrue);
    });
  });

  group('proxy seek window math', () {
    test('EXTINF durations align with segments', () {
      const playlist =
          '#EXTM3U\n#EXT-X-TARGETDURATION:10\n'
          '#EXTINF:6.0,\na.ts\n#EXTINF:4.5,\nb.ts\nc.ts\n';
      expect(hlsSegmentDurations(playlist, fallback: 10), [6.0, 4.5, 10]);
    });

    test('seek index from durations', () {
      final durations = List.filled(30, 6.0);
      expect(
        hlsSeekWindowIndex(
          durations: durations,
          segmentCount: 30,
          positionSeconds: 0,
        ),
        0,
      );
      expect(
        hlsSeekWindowIndex(
          durations: durations,
          segmentCount: 30,
          positionSeconds: 125,
        ),
        20,
      );
      expect(
        hlsSeekWindowIndex(
          durations: durations,
          segmentCount: 30,
          positionSeconds: 99999,
        ),
        29,
      );
    });

    test('seek index falls back to target duration', () {
      expect(
        hlsSeekWindowIndex(
          durations: const [],
          segmentCount: 100,
          positionSeconds: 61,
          targetDuration: 10,
        ),
        6,
      );
    });

    test('range parsing incl. suffix and clamping', () {
      expect(parseHttpRange('bytes=0-99', 1000), (start: 0, end: 99));
      expect(parseHttpRange('bytes=500-', 1000), (start: 500, end: 999));
      expect(parseHttpRange('bytes=-100', 1000), (start: 900, end: 999));
      expect(parseHttpRange('bytes=0-99999', 1000), (start: 0, end: 999));
      expect(parseHttpRange('bytes=2000-', 1000), isNull);
      expect(parseHttpRange(null, 1000), isNull);
      expect(parseHttpRange('garbage', 1000), isNull);
    });

    test('file url detection', () {
      expect(HlsProxy.looksLikeFileUrl('https://x/a.mp4?t=1'), isTrue);
      expect(HlsProxy.looksLikeFileUrl('https://x/a.mkv'), isTrue);
      expect(HlsProxy.looksLikeFileUrl('https://x/a.m3u8'), isFalse);
      expect(HlsProxy.looksLikeFileUrl('https://x/watch?id=1'), isFalse);
    });
  });

  group('proxy integration v0.8', () {
    late HttpServer upstream;
    late List<String> requested;

    setUp(() {
      // Widget tests in this file install a mock HttpClient (400s);
      // proxy integration needs the real one.
      HttpOverrides.global = null;
    });

    Future<void> startUpstream(
      Future<void> Function(HttpRequest) handler,
    ) async {
      requested = [];
      upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((req) async {
        requested.add(req.uri.path);
        await handler(req);
      });
    }

    tearDown(() async => upstream.close(force: true));

    Future<List<int>> getBytes(String url, {String? range}) async {
      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse(url));
        if (range != null) req.headers.set(HttpHeaders.rangeHeader, range);
        final resp = await req.close();
        final builder = BytesBuilder();
        await for (final chunk in resp) {
          builder.add(chunk);
        }
        return builder.takeBytes();
      } finally {
        client.close(force: true);
      }
    }

    test('master playlist prefetches variant segments', () async {
      await startUpstream((req) async {
        final path = req.uri.path;
        if (path == '/master.m3u8') {
          req.response.write(
            '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=800000\nvariant.m3u8\n',
          );
        } else if (path == '/variant.m3u8') {
          req.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
            '${List.generate(15, (i) => '#EXTINF:6,\nseg$i.ts').join('\n')}\n'
            '#EXT-X-ENDLIST\n',
          );
        } else if (path.endsWith('.ts')) {
          req.response.add(List.filled(1024, 7));
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });
      final playback = await HlsProxy.instance.prepare(
        'http://127.0.0.1:${upstream.port}/master.m3u8',
        headers: const {},
        isLive: false,
      );
      expect(playback, isNotNull);
      // Prefetch must happen without mpv ever asking for the variant.
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(requested, contains('/variant.m3u8'));
      expect(requested, contains('/seg0.ts'));
      expect(requested, contains('/seg9.ts')); // window = 10
      expect(playback!.stats().cachedSegments, greaterThanOrEqualTo(10));
      HlsProxy.instance.release(playback.sessionId);
    });

    test('onSeek rebuilds prefetch window at target', () async {
      await startUpstream((req) async {
        final path = req.uri.path;
        if (path == '/vod.m3u8') {
          req.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
            '${List.generate(40, (i) => '#EXTINF:6,\ns$i.ts').join('\n')}\n'
            '#EXT-X-ENDLIST\n',
          );
        } else if (path.endsWith('.ts')) {
          req.response.add(List.filled(512, 3));
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });
      final playback = await HlsProxy.instance.prepare(
        'http://127.0.0.1:${upstream.port}/vod.m3u8',
        headers: const {},
        isLive: false,
      );
      expect(playback, isNotNull);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      requested.clear();
      playback!.onSeek(const Duration(seconds: 150), null); // seg 25
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(requested, contains('/s25.ts'));
      expect(requested, contains('/s34.ts'));
      HlsProxy.instance.release(playback.sessionId);
    });

    test('file range streaming + cache hit on repeat read', () async {
      final data = List.generate(200000, (i) => i % 251);
      var upstreamHits = 0;
      await startUpstream((req) async {
        upstreamHits++;
        final range = parseHttpRange(
          req.headers.value(HttpHeaders.rangeHeader),
          data.length,
        );
        if (range == null) {
          req.response
            ..headers.contentType = ContentType('video', 'mp4')
            ..contentLength = data.length
            ..add(data);
        } else {
          final slice = data.sublist(range.start, range.end + 1);
          req.response
            ..statusCode = HttpStatus.partialContent
            ..headers.contentType = ContentType('video', 'mp4')
            ..headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes ${range.start}-${range.end}/${data.length}',
            )
            ..contentLength = slice.length
            ..add(slice);
        }
        await req.response.close();
      });
      final playback = await HlsProxy.instance.prepareFile(
        'http://127.0.0.1:${upstream.port}/movie.mp4',
        headers: const {},
      );
      expect(playback, isNotNull);
      final all = await getBytes(
        playback!.url,
        range: 'bytes=0-${data.length - 1}',
      );
      expect(all.length, data.length);
      final hitsAfterFirst = upstreamHits;
      final slice = await getBytes(playback.url, range: 'bytes=1000-1999');
      expect(slice, data.sublist(1000, 2000));
      // Second read served from the prefetched/tee'd block cache.
      expect(upstreamHits, hitsAfterFirst);
      expect(playback.stats().hits, greaterThanOrEqualTo(1));
      HlsProxy.instance.release(playback.sessionId);
    });
  });

  group('tolerant JSON (crash review)', () {
    test('wrong-typed fields degrade to defaults', () {
      final entry = MediaEntry.fromJson({
        'id': 123,
        'title': null,
        'url': true,
        'poster': 42,
        'episodes': 'nope',
        'headers': [1, 2],
      });
      expect(entry.id, '123');
      expect(entry.title, '未命名');
      expect(entry.episodes, isEmpty);
      final history = HistoryEntry.fromJson({'entry': 'broken'});
      expect(history.entry.title, '未命名');
      final source = SubscriptionSource.fromJson({
        'lastUpdated': 999,
        'itemCount': 'many',
        'builtin': 'yes',
      });
      expect(source.lastUpdated, isNull);
      expect(source.itemCount, 0);
      expect(source.builtin, isFalse);
    });
  });

  group('content filter switch placement', () {
    Future<AppState> makeState() async {
      SharedPreferences.setMockInitialValues({});
      return AppState(await Store.open());
    }

    testWidgets('not on home or mine, only in settings', (tester) async {
      tester.view.physicalSize = const Size(900, 4200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final state = await makeState();

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: MaterialApp(
            home: Scaffold(
              body: HomeTab(
                onGoVod: () {},
                onGoLive: () {},
                onGoSources: () {},
                onGoMine: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('内容过滤模式'), findsNothing);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: const MaterialApp(home: Scaffold(body: MineTab())),
        ),
      );
      await tester.pump();
      expect(find.text('内容过滤模式'), findsNothing);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: const MaterialApp(home: SettingsPage()),
        ),
      );
      await tester.pump();
      expect(find.text('内容过滤模式'), findsOneWidget);
    });
  });

  test('json sanity for fixtures', () {
    expect(jsonDecode('{"a":1}'), {'a': 1});
  });
}
