import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/download_service.dart';
import 'package:mochiplay/services/store.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakeHttp implements DownloadHttpClient {
  FakeHttp(this.handler);
  final FutureOr<DownloadResponse> Function(
    Uri uri,
    Map<String, String> headers,
  )
  handler;
  final List<({Uri uri, Map<String, String> headers})> requests = [];

  @override
  Future<DownloadResponse> get(
    Uri uri, {
    Map<String, String> headers = const {},
  }) async {
    requests.add((uri: uri, headers: headers));
    return handler(uri, headers);
  }
}

DownloadResponse resp(
  List<int> bytes, {
  int status = 200,
  Map<String, String> headers = const {},
}) => DownloadResponse(
  statusCode: status,
  headers: headers,
  body: Stream.value(bytes),
);

DownloadResponse textResp(String text, {int status = 200}) =>
    resp(utf8.encode(text), status: status);

class FakeBridge implements DownloadPlatformBridge {
  bool wifi = true;
  int starts = 0;
  int stops = 0;
  void Function(String)? _handler;

  @override
  set onNotificationAction(void Function(String action)? handler) =>
      _handler = handler;
  @override
  set onForegroundStateChanged(void Function(bool)? h) {}
  void fire(String action) => _handler?.call(action);

  @override
  Future<String?> downloadDir() async => null;
  @override
  Future<bool> isWifi() async => wifi;
  @override
  Future<void> requestNotificationPermission() async {}
  @override
  Future<bool> startForeground(String t, String x, int p) async {
    starts++;
    return true;
  }

  @override
  Future<void> updateForeground(String t, String x, int p) async {}
  @override
  Future<void> stopForeground() async => stops++;
}

Future<void> waitFor(bool Function() cond, {String what = ''}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!cond()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late FakeBridge bridge;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('mochi_dl_test');
    bridge = FakeBridge();
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  DownloadService makeService(FakeHttp http) => DownloadService(
    httpClient: http,
    bridge: bridge,
    baseDirProvider: () async => tmp,
  );

  Future<AppState> makeState() async =>
      AppState(Store(await SharedPreferences.getInstance()));

  group('HLS playlist planning', () {
    test('rewrites segments, AES-128 key and init map to local names', () {
      const text = '''
#EXTM3U
#EXT-X-VERSION:6
#EXT-X-TARGETDURATION:6
#EXT-X-MAP:URI="init.mp4"
#EXT-X-KEY:METHOD=AES-128,URI="https://cdn.example.com/k.bin",IV=0x1234
#EXTINF:6.0,
seg-a.ts
#EXT-X-BYTERANGE:4@8
#EXTINF:6.0,
https://cdn.example.com/big.ts
#EXT-X-ENDLIST
''';
      final plan = planMediaPlaylist(
        text,
        Uri.parse('https://cdn.example.com/v/index.m3u8'),
      );
      expect(plan.segments, hasLength(2));
      expect(
        plan.segments[0].remoteUri.toString(),
        'https://cdn.example.com/v/seg-a.ts',
      );
      expect(plan.segments[1].byteRange, 'bytes=8-11');
      expect(
        plan.keysAndMaps.map((r) => r.localName),
        containsAll(['init_0.mp4', 'key_0.bin']),
      );
      final out = plan.rewrittenPlaylist;
      expect(out, contains('#EXT-X-MAP:URI="init_0.mp4"'));
      expect(out, contains('METHOD=AES-128,URI="key_0.bin",IV=0x1234'));
      expect(out, contains('seg_00000.ts'));
      expect(out, contains('seg_00001.ts'));
      expect(out, isNot(contains('EXT-X-BYTERANGE')));
      expect(out, isNot(contains('https://')));
    });

    test('master variants sorted by bandwidth, audio rendition found', () {
      const master = '''
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="a",URI="audio.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=800000,AUDIO="aud"
low.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=4000000,AUDIO="aud"
high.m3u8
''';
      final base = Uri.parse('https://x.example.com/master.m3u8');
      final variants = parseMasterVariants(master, base);
      expect(variants.first.uri.path, '/high.m3u8');
      expect(parseAudioRendition(master, base, 'aud')?.path, '/audio.m3u8');
    });

    test('DRM and live playlists are rejected clearly', () {
      final base = Uri.parse('https://x.example.com/i.m3u8');
      expect(
        () => planMediaPlaylist(
          '#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI="k"\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST\n',
          base,
        ),
        throwsA(
          isA<DownloadException>().having(
            (e) => e.message,
            'message',
            contains('DRM'),
          ),
        ),
      );
      expect(
        () => assertNoDrm(
          '#EXT-X-SESSION-KEY:METHOD=AES-128,URI="k",'
          'KEYFORMAT="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"\n',
        ),
        throwsA(isA<DownloadException>()),
      );
      expect(
        () => planMediaPlaylist('#EXTM3U\n#EXTINF:1,\na.ts\n', base),
        throwsA(
          isA<DownloadException>().having(
            (e) => e.message,
            'message',
            contains('直播'),
          ),
        ),
      );
    });
  });

  group('DownloadService', () {
    test(
      'HLS end-to-end: master, key, map, segments, offline playlist',
      () async {
        final http = FakeHttp((uri, headers) {
          switch (uri.path) {
            case '/master.m3u8':
              return textResp(
                '#EXTM3U\n'
                '#EXT-X-STREAM-INF:BANDWIDTH=100\nlow.m3u8\n'
                '#EXT-X-STREAM-INF:BANDWIDTH=900\nhigh.m3u8\n',
              );
            case '/high.m3u8':
              return textResp(
                '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
                '#EXT-X-MAP:URI="init.mp4"\n'
                '#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n'
                '#EXTINF:6,\ns0.ts\n#EXTINF:6,\ns1.ts\n#EXT-X-ENDLIST\n',
              );
            case '/init.mp4':
              return resp([1, 2, 3]);
            case '/key.bin':
              return resp(List.filled(16, 7));
            case '/s0.ts':
              return resp(List.filled(100, 1));
            case '/s1.ts':
              return resp(List.filled(100, 2));
            default:
              return textResp('not found', status: 404);
          }
        });
        final service = makeService(http);
        final state = await makeState();
        const entry = MediaEntry(
          id: 'e1',
          title: '测试片',
          url: 'https://cdn.example.com/master.m3u8',
          headers: {'Referer': 'https://ref.example.com/'},
        );
        final task = await service.enqueueEpisode(
          entry: entry,
          episode: entry.playableEpisodes.first,
          state: state,
        );
        await waitFor(
          () => task.status == DownloadStatus.completed,
          what: 'hls complete (${task.status} ${task.error})',
        );
        expect(task.kind, DownloadKind.hls);
        expect(task.doneSegments, 2);
        expect(task.localPath, endsWith('index.m3u8'));
        final playlist = await File(task.localPath).readAsString();
        expect(playlist, contains('URI="key_0.bin"'));
        expect(playlist, contains('seg_00000.ts'));
        final dir = File(task.localPath).parent;
        expect(await File('${dir.path}/key_0.bin').length(), 16);
        expect(await File('${dir.path}/init_0.mp4').exists(), isTrue);
        expect(await File('${dir.path}/seg_00001.ts').length(), 100);
        // Anti-hotlink headers travel with every request.
        expect(
          http.requests.every(
            (r) => r.headers['Referer'] == 'https://ref.example.com/',
          ),
          isTrue,
        );
        // Offline entry is directly playable by PlayerPage.
        final offline = task.offlineEntry();
        expect(offline.id, 'e1');
        expect(offline.playableEpisodes.first.url, startsWith('file://'));
        expect(bridge.starts, greaterThan(0));
      },
    );

    test('file download resumes from .part with Range after restart', () async {
      final full = List.generate(1000, (i) => i % 251);
      // Seed a persisted paused task + partial file, as after a kill.
      final dir = Directory('${tmp.path}/task1');
      await dir.create(recursive: true);
      await File('${dir.path}/video.mp4.part')
          .writeAsBytes(full.sublist(0, 400));
      final seeded = DownloadTask(
        id: 'task1',
        entryId: 'e2',
        title: '电影',
        episodeName: '播放',
        episodeIndex: 0,
        sourceUrl: 'https://cdn.example.com/movie.mp4',
        dirName: 'task1',
        resolvedUrl: 'https://cdn.example.com/movie.mp4',
        kind: DownloadKind.file,
        status: DownloadStatus.downloading, // died mid-download
        downloadedBytes: 400,
      );
      SharedPreferences.setMockInitialValues({
        'downloads_v1': jsonEncode([seeded.toJson()]),
      });
      final http = FakeHttp((uri, headers) {
        expect(headers['Range'], 'bytes=400-');
        return resp(
          full.sublist(400),
          status: 206,
          headers: {'content-range': 'bytes 400-999/1000'},
        );
      });
      final service = makeService(http);
      await service.ensureInitialized();
      final task = service.tasks.single;
      // Restored unfinished task is paused, not phantom-downloading.
      expect(task.status, DownloadStatus.paused);
      service.resume(task.id);
      await waitFor(
        () => task.status == DownloadStatus.completed,
        what: 'resume complete (${task.error})',
      );
      expect(await File(task.localPath).readAsBytes(), full);
      expect(task.totalBytes, 1000);
    });

    test('pause keeps .part, resume finishes', () async {
      final controller = StreamController<List<int>>();
      var first = true;
      final http = FakeHttp((uri, headers) {
        if (first) {
          first = false;
          return DownloadResponse(
            statusCode: 200,
            headers: {'content-length': '100'},
            body: controller.stream,
          );
        }
        expect(headers['Range'], 'bytes=40-');
        return resp(
          List.filled(60, 9),
          status: 206,
          headers: {'content-range': 'bytes 40-99/100'},
        );
      });
      final service = makeService(http);
      final state = await makeState();
      const entry = MediaEntry(
        id: 'e3',
        title: '慢片',
        url: 'https://cdn.example.com/slow.mp4',
      );
      final task = await service.enqueueEpisode(
        entry: entry,
        episode: entry.playableEpisodes.first,
        state: state,
      );
      await waitFor(() => task.status == DownloadStatus.downloading);
      controller.add(List.filled(40, 1));
      await waitFor(() => task.downloadedBytes >= 40);
      service.pause(task.id);
      await waitFor(() => task.status == DownloadStatus.paused, what: 'paused');
      service.resume(task.id);
      await waitFor(
        () => task.status == DownloadStatus.completed,
        what: 'completed after resume (${task.error})',
      );
      expect(await File(task.localPath).length(), 100);
      await controller.close();
    });

    test('Wi-Fi-only blocks start until allowed', () async {
      bridge.wifi = false;
      final http = FakeHttp(
        (uri, headers) => resp([1, 2, 3], headers: {'content-length': '3'}),
      );
      final service = makeService(http);
      await service.setWifiOnly(true);
      final state = await makeState();
      const entry = MediaEntry(
        id: 'e4',
        title: '流量片',
        url: 'https://cdn.example.com/a.mp4',
      );
      final task = await service.enqueueEpisode(
        entry: entry,
        episode: entry.playableEpisodes.first,
        state: state,
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(task.status, DownloadStatus.queued);
      expect(task.waitingWifi, isTrue);
      expect(http.requests, isEmpty);
      bridge.wifi = true;
      await service.setWifiOnly(false);
      await waitFor(
        () => task.status == DownloadStatus.completed,
        what: 'wifi download complete',
      );
    });

    test('DRM HLS and live tasks fail with clear errors', () async {
      final http = FakeHttp((uri, headers) {
        if (uri.path == '/drm.m3u8') {
          return textResp(
            '#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI="k"\n'
            '#EXTINF:1,\na.ts\n#EXT-X-ENDLIST\n',
          );
        }
        return textResp('#EXTM3U\n#EXTINF:1,\na.ts\n'); // live
      });
      final service = makeService(http);
      final state = await makeState();
      for (final (id, url, needle) in [
        ('e5', 'https://cdn.example.com/drm.m3u8', 'DRM'),
        ('e6', 'https://cdn.example.com/live.m3u8', '直播'),
      ]) {
        final entry = MediaEntry(id: id, title: id, url: url);
        final task = await service.enqueueEpisode(
          entry: entry,
          episode: entry.playableEpisodes.first,
          state: state,
        );
        await waitFor(
          () => task.status == DownloadStatus.failed,
          what: '$id failed',
        );
        expect(task.error, contains(needle));
      }
    });

    test('completed task with missing file restores as failed', () async {
      final seeded = DownloadTask(
        id: 'gone',
        entryId: 'e7',
        title: '丢了',
        episodeName: '播放',
        episodeIndex: 0,
        sourceUrl: 'https://cdn.example.com/x.mp4',
        dirName: 'gone',
        status: DownloadStatus.completed,
        localPath: '${tmp.path}/gone/video.mp4',
      );
      SharedPreferences.setMockInitialValues({
        'downloads_v1': jsonEncode([seeded.toJson()]),
      });
      final service = makeService(FakeHttp((u, h) => resp([])));
      await service.ensureInitialized();
      expect(service.tasks.single.status, DownloadStatus.failed);
      expect(service.tasks.single.error, contains('丢失'));
    });
  });
}
