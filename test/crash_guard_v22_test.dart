import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/episode_lines.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/player_page.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/services/code_exec_guard.dart';
import 'package:mochiplay/services/download_service.dart';
import 'package:mochiplay/services/drpy_engine.dart';
import 'package:mochiplay/services/store.dart';
import 'package:mochiplay/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('detail scan crash guards (v0.22)', () {
    test('deep nesting terminates and still finds the line', () {
      dynamic node = {'url': 'https://cdn.example.com/a.m3u8'};
      for (var i = 0; i < 200; i++) {
        node = {'child': node};
      }
      final eps = JsonCatalogParser.scanDetailEpisodes({
        'vod_name': 'x',
        'deep': node,
      });
      // Depth cap: the buried line is beyond reach, but no crash.
      expect(eps, isEmpty);
      dynamic shallow = {'url': 'https://cdn.example.com/a.m3u8'};
      for (var i = 0; i < 3; i++) {
        shallow = {'child': shallow};
      }
      expect(
        JsonCatalogParser.scanDetailEpisodes(shallow).single.url,
        'https://cdn.example.com/a.m3u8',
      );
    });

    test('cyclic structures do not hang or crash', () {
      final map = <String, dynamic>{'vod_name': 'x'};
      map['self'] = map;
      final list = <dynamic>[map];
      map['list'] = list;
      list.add(list);
      map['quark'] = {'url': 'shareId123', 'pwd': 'ab12'};
      final eps = JsonCatalogParser.scanDetailEpisodes(map);
      expect(eps.any((e) => e.panShareId == 'shareId123'), isTrue);
      // Poster walk over the same cycle.
      expect(JsonCatalogParser.posterFromItem(map), '');
    });

    test('huge fields and match floods are bounded', () {
      final flood = List.filled(
        20000,
        'https://cdn.example.com/v.m3u8',
      ).join(' ');
      final sw = Stopwatch()..start();
      final eps = JsonCatalogParser.scanDetailEpisodes({
        'vod_content': flood,
        'big': 'x' * 2000000,
        'many': [
          for (var i = 0; i < 5000; i++)
            'field$i https://a.example.com/$i.m3u8',
        ],
      });
      sw.stop();
      expect(eps.length, lessThanOrEqualTo(200));
      expect(sw.elapsed, lessThan(const Duration(seconds: 10)));
    });

    test('out-of-range HTML entities do not throw', () {
      final eps = JsonCatalogParser.scanDetailEpisodes({
        'vod_content': '&#999999999; &#x110000; https://cdn.example.com/a.m3u8',
      });
      expect(eps.single.url, 'https://cdn.example.com/a.m3u8');
      expect(
        JsonCatalogParser.unescapeDetailText('&#999999999;'),
        '&#999999999;',
      );
    });

    test('poster value recursion is depth/breadth capped', () {
      dynamic node = 'https://img.example.com/p.jpg';
      for (var i = 0; i < 100; i++) {
        node = [node];
      }
      expect(JsonCatalogParser.posterFromItem({'vod_pic': node}), '');
      expect(
        JsonCatalogParser.posterFromItem({
          'vod_pic': [
            ['https://img.example.com/p.jpg'],
          ],
        }),
        'https://img.example.com/p.jpg',
      );
    });

    test('decodeTolerant rejects absurd nesting, accepts normal', () {
      expect(
        () => JsonCatalogParser.decodeTolerant('[' * 500 + ']' * 500),
        throwsFormatException,
      );
      expect(JsonCatalogParser.decodeTolerant('{"a":[1,{"b":"[[["}]}'), isMap);
    });

    test('detailFieldSummary survives huge/cyclic-ish input', () {
      final summary = JsonCatalogParser.detailFieldSummary({
        'vod_play_url': '',
        'vod_content': 'x' * 1000000,
        for (var i = 0; i < 5000; i++) 'f$i': 'v',
      });
      expect(summary, contains('vod_play_url:空'));
      expect(summary.length, lessThanOrEqualTo(361));
    });
  });

  group('code exec guard (jar/JS isolation)', () {
    test('caps concurrency and queues the rest', () async {
      final guard = CodeExecGuard(label: 'test', maxConcurrent: 2);
      var running = 0;
      var peak = 0;
      Future<void> job() => guard.run(() async {
        running++;
        peak = peak > running ? peak : running;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        running--;
      });
      await Future.wait([for (var i = 0; i < 6; i++) job()]);
      expect(peak, 2);
    });

    test('acquire timeout never runs the body', () async {
      final guard = CodeExecGuard(
        label: 'test',
        maxConcurrent: 1,
        acquireTimeout: const Duration(milliseconds: 50),
      );
      final blocker = Completer<void>();
      final first = guard.run(() => blocker.future);
      var ran = false;
      // v0.27: batch (background) callers keep the short acquire
      // timeout; user calls wait longer and jump the queue.
      await expectLater(
        guard.run(() async => ran = true, background: true),
        throwsA(isA<Exception>()),
      );
      expect(ran, isFalse);
      blocker.complete();
      await first;
    });

    test('queue overflow is a readable error', () async {
      final guard = CodeExecGuard(
        label: 'test',
        maxConcurrent: 1,
        maxQueued: 1,
      );
      final blocker = Completer<void>();
      final first = guard.run(() => blocker.future);
      final second = guard.run(() async {}, background: true);
      await expectLater(
        guard.run(() async {}, background: true),
        throwsA(isA<Exception>()),
      );
      blocker.complete();
      await Future.wait([first, second]);
    });

    test('oversized drpy script rejected before execution', () async {
      final executor = MethodChannelDrpyJsExecutor();
      await expectLater(
        executor.evaluate(
          session: 's',
          script: 'x' * (MethodChannelDrpyJsExecutor.maxScriptChars + 1),
        ),
        throwsA(isA<Exception>()),
      );
    });
  });

  group('片头 tap path guards', () {
    test('candidate rejects stale position past known duration', () {
      expect(
        skipIntroCandidate(
          const Duration(seconds: 90),
          duration: const Duration(seconds: 60),
        ),
        isNull,
      );
      expect(
        skipIntroCandidate(
          const Duration(seconds: 90),
          duration: Duration.zero,
        ),
        90,
      );
      expect(skipIntroCandidate(const Duration(seconds: -5)), isNull);
    });

    test('confirm seek only when safe', () {
      bool seek({
        bool opening = false,
        int intro = 90,
        int before = 0,
        Duration position = const Duration(seconds: 80),
        Duration duration = const Duration(minutes: 40),
      }) => shouldSeekToIntroOnConfirm(
        isLive: false,
        opening: opening,
        introSeconds: intro,
        beforeSeconds: before,
        position: position,
        duration: duration,
      );
      expect(seek(), isTrue);
      expect(seek(opening: true), isFalse);
      expect(seek(duration: Duration.zero), isTrue);
      expect(seek(duration: const Duration(seconds: 91)), isFalse);
      expect(seek(position: const Duration(seconds: 95)), isFalse);
      expect(seek(before: 120), isFalse);
    });

    test('empty title cannot store a mark', () {
      expect(skipMarkTitleUsable('  '), isFalse);
      expect(skipMarkTitleUsable('某剧'), isTrue);
      final s = const AppSettings().withSkipMark(
        siteKey: 'a',
        title: ' ',
        introSeconds: 90,
      );
      expect(s.skipMarksByShow, isEmpty);
    });

    test('record → confirm → store → next episode skips', () {
      // First tap records at 90s; second confirms into per-show
      // storage; the next episode (fromStart) starts at 90s.
      final candidate = skipIntroCandidate(const Duration(seconds: 90));
      expect(candidate, 90);
      final settings = const AppSettings().withSkipMark(
        siteKey: 'siteA',
        title: '某剧',
        introSeconds: candidate,
      );
      final mark = settings.effectiveSkipMark(siteKey: 'siteA', title: '某剧');
      final decision = resolveStartAt(
        isLive: false,
        fromStart: true,
        resume: false,
        historyResumeMs: null,
        currentPositionMs: 0,
        introSeconds: mark.introSeconds,
      );
      expect(decision.startAt, const Duration(seconds: 90));
      expect(decision.isIntroSkip, isTrue);
      // Round-trip through persisted JSON (storage read path).
      final restored = AppSettings.fromJson(
        jsonDecode(jsonEncode(settings.toJson())) as Map<String, dynamic>,
      );
      expect(
        restored.effectiveSkipMark(siteKey: 'siteA', title: '某剧').introSeconds,
        90,
      );
    });

    test('malformed / oversized persisted skip marks are capped', () {
      final restored = AppSettings.fromJson({
        'skipMarksByShow': {
          'bad': 'nope',
          '': {'intro': 10},
          for (var i = 0; i < 2000; i++) 'k$i': {'intro': 99999, 'outro': -5},
        },
      });
      expect(restored.skipMarksByShow.length, lessThanOrEqualTo(500));
      expect(
        restored.skipMarksByShow.values.every(
          (m) => m.introSeconds <= 600 && m.outroSeconds >= 0,
        ),
        isTrue,
      );
    });

    test('line rotation keeps preserved start (progress/intro)', () {
      final decision = resolveStartAt(
        isLive: false,
        fromStart: false,
        resume: true,
        historyResumeMs: null,
        currentPositionMs: 0,
        introSeconds: 90,
        preservedStartMs: 1800000,
      );
      expect(decision.startAt, const Duration(minutes: 30));
    });

    test('auto-advance circuit breaker', () {
      final now = DateTime(2026, 12, 27, 12);
      expect(autoAdvanceAllowed([], now), isTrue);
      expect(
        autoAdvanceAllowed([
          now.subtract(const Duration(seconds: 1)),
          now.subtract(const Duration(seconds: 2)),
          now.subtract(const Duration(seconds: 3)),
        ], now),
        isFalse,
      );
      expect(
        autoAdvanceAllowed([now.subtract(const Duration(minutes: 1))], now),
        isTrue,
      );
    });

    testWidgets('skip mark icon + label render', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Row(
              children: [
                SkipMarkIcon(intro: true, color: Colors.white),
                SkipMarkIcon(intro: false, color: Colors.white),
              ],
            ),
          ),
        ),
      );
      expect(find.byType(SkipMarkIcon), findsNWidgets(2));
      expect(skipMarkLabel('片头', savedSeconds: 90), '片头90s');
      expect(skipMarkLabel('片头', savedSeconds: 0, pendingSeconds: 90), '确认90s');
    });
  });

  group('line auto-rotation targets', () {
    List<Episode> flagEpisodes() => [
      for (final flag in ['线路A', '线路B', '线路C'])
        for (var i = 1; i <= 3; i++)
          Episode(
            name: '第$i集',
            url: 'https://$flag.example.com/$i.m3u8',
            flag: flag,
          ),
    ];

    test('flag lines rotate in order, each once, then stop', () {
      final lines = groupEpisodeLines(flagEpisodes());
      expect(lines, hasLength(3));
      final tried = <int>{0};
      var target = nextUntriedLine(
        lines: lines,
        currentEpisodeIndex: 1, // 线路A 第2集
        triedLineIndexes: tried,
        currentUrl: 'https://线路A.example.com/2.m3u8',
      );
      expect(target?.lineName, '线路B');
      expect(target?.item.episode.name, '第2集');
      tried.add(target!.lineIndex);
      target = nextUntriedLine(
        lines: lines,
        currentEpisodeIndex: target.item.index,
        triedLineIndexes: tried,
      );
      expect(target?.lineName, '线路C');
      tried.add(target!.lineIndex);
      expect(
        nextUntriedLine(
          lines: lines,
          currentEpisodeIndex: target.item.index,
          triedLineIndexes: tried,
        ),
        isNull,
      );
    });

    test('alternates lines rotate by alternate index', () {
      final episodes = [
        const Episode(
          name: '第1集',
          url: 'https://a.example.com/1.m3u8',
          alternates: ['https://b.example.com/1.m3u8'],
        ),
        const Episode(
          name: '第2集',
          url: 'https://a.example.com/2.m3u8',
          alternates: ['https://b.example.com/2.m3u8'],
        ),
      ];
      final lines = groupEpisodeLines(episodes);
      final target = nextUntriedLine(
        lines: lines,
        currentEpisodeIndex: 0,
        currentAlternateIndex: 0,
        triedLineIndexes: {0},
        currentUrl: episodes[0].url,
      );
      expect(target?.line.alternateIndex, 1);
      expect(target?.item.episode.url, 'https://b.example.com/1.m3u8');
    });

    test('single line / same-url lines offer nothing', () {
      final single = groupEpisodeLines([
        const Episode(name: '第1集', url: 'https://a.example.com/1.m3u8'),
      ]);
      expect(
        nextUntriedLine(
          lines: single,
          currentEpisodeIndex: 0,
          triedLineIndexes: const {},
        ),
        isNull,
      );
    });
  });

  group('spider local-proxy download', () {
    test('proxy address shapes recognised', () {
      expect(
        isSpiderLocalProxyUrl('http://127.0.0.1:9978/proxy?do=x&url=y'),
        isTrue,
      );
      expect(isSpiderLocalProxyUrl('http://localhost:9978/proxy'), isTrue);
      expect(isSpiderLocalProxyUrl('http://127.0.0.1:8080/video.mp4'), isFalse);
      expect(
        isSpiderLocalProxyUrl('https://cdn.example.com/proxy/v.mp4'),
        isFalse,
      );
    });

    test('nested direct address extracted (incl. double-encoded)', () {
      expect(
        directUrlFromSpiderProxy(
          'http://127.0.0.1:9978/proxy?url=https%3A%2F%2Fcdn.example.com%2Fv.mp4',
        ),
        'https://cdn.example.com/v.mp4',
      );
      expect(
        directUrlFromSpiderProxy(
          'http://127.0.0.1:9978/proxy?url=https%253A%252F%252Fcdn.example.com%252Fv.mp4',
        ),
        'https://cdn.example.com/v.mp4',
      );
      expect(
        directUrlFromSpiderProxy('http://127.0.0.1:9978/proxy?do=play&id=42'),
        isNull,
      );
    });

    test('failure message is readable with next step', () {
      final msg = spiderProxyFailureMessage(
        const DownloadException('本地代理返回 HTTP 500'),
      );
      expect(msg, contains('本地代理'));
      expect(msg, contains('换一条非代理线路'));
    });
  });

  group('download via proxy integration', () {
    late Directory tmp;
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tmp = await Directory.systemTemp.createTemp('mochi_proxy_dl');
    });
    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    Future<void> waitFor(bool Function() cond) async {
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!cond()) {
        if (DateTime.now().isAfter(deadline)) fail('timeout');
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    DownloadService makeService(
      FutureOr<DownloadResponse> Function(Uri, Map<String, String>) handler,
    ) => DownloadService(
      httpClient: _FakeHttp(handler),
      bridge: _FakeBridge(),
      baseDirProvider: () async => tmp,
    );

    test('proxy unreachable → falls back to nested direct link', () async {
      final service = makeService((uri, headers) {
        if (uri.host == '127.0.0.1') {
          throw const SocketException('Connection refused');
        }
        return DownloadResponse(
          statusCode: 200,
          headers: const {'content-length': '4'},
          body: Stream.value([1, 2, 3, 4]),
        );
      });
      final state = AppState(Store(await SharedPreferences.getInstance()));
      const proxyUrl =
          'http://127.0.0.1:9978/proxy/video.mp4'
          '?url=https%3A%2F%2Fcdn.example.com%2Fvideo.mp4';
      final task = await service.enqueueEpisode(
        entry: const MediaEntry(id: 'e1', title: '片', url: proxyUrl),
        episode: const Episode(name: '第1集', url: proxyUrl),
        state: state,
      );
      await waitFor(() => task.status == DownloadStatus.completed);
      expect(task.resolvedUrl, 'https://cdn.example.com/video.mp4');
      expect(await File(task.localPath).readAsBytes(), [1, 2, 3, 4]);
    });

    test('opaque proxy failure is readable, not a crash', () async {
      final service = makeService((uri, headers) {
        return DownloadResponse(
          statusCode: 500,
          headers: const {},
          body: Stream.value(utf8.encode('spider boom')),
        );
      });
      final state = AppState(Store(await SharedPreferences.getInstance()));
      const proxyUrl = 'http://127.0.0.1:9978/proxy/video.mp4?do=play&id=42';
      final task = await service.enqueueEpisode(
        entry: const MediaEntry(id: 'e2', title: '片', url: proxyUrl),
        episode: const Episode(name: '第1集', url: proxyUrl),
        state: state,
      );
      await waitFor(() => task.status == DownloadStatus.failed);
      expect(task.error, contains('本地代理'));
      expect(task.error, contains('换一条非代理线路'));
    });
  });
}

class _FakeHttp implements DownloadHttpClient {
  _FakeHttp(this.handler);
  final FutureOr<DownloadResponse> Function(Uri, Map<String, String>) handler;
  @override
  Future<DownloadResponse> get(
    Uri uri, {
    Map<String, String> headers = const {},
  }) async => handler(uri, headers);
}

class _FakeBridge implements DownloadPlatformBridge {
  @override
  set onNotificationAction(void Function(String action)? handler) {}
  @override
  set onForegroundStateChanged(void Function(bool)? h) {}
  @override
  Future<String?> downloadDir() async => null;
  @override
  Future<bool> isWifi() async => true;
  @override
  Future<void> requestNotificationPermission() async {}
  @override
  Future<bool> startForeground(String t, String x, int p) async => true;
  @override
  Future<void> updateForeground(String t, String x, int p) async {}
  @override
  Future<void> stopForeground() async {}
}
