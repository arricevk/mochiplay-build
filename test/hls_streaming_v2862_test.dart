import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/hls_proxy.dart';
import 'package:mochiplay/services/startup_trace.dart';

/// v0.28.62: demand segment streams to mpv as bytes land
/// （流式直通）, first segment owns the pipe, startup trace.
void main() {
  Future<String> segUrlViaProxy(HttpClient client, String playlistUrl) async {
    final resp = await (await client.getUrl(Uri.parse(playlistUrl))).close();
    final playlist = await resp.transform(utf8.decoder).join();
    return playlist.split('\n').firstWhere((l) => l.contains('/r?u=')).trim();
  }

  test(
    'demand receives first chunk before upstream segment completes',
    () async {
      final gate = Completer<void>();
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
          req.response.bufferOutput = false;
          req.response.contentLength = 4096;
          req.response.add(List.filled(1024, 0x47));
          await req.response.flush();
          await gate.future; // hold the rest of the segment
          req.response.add(List.filled(3072, 0x47));
          await req.response.close();
        } else {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        }
      });
      addTearDown(() async {
        if (!gate.isCompleted) gate.complete();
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
      final segUrl = await segUrlViaProxy(client, playback!.url);

      // Demand joins the in-flight prefetch: first chunk must
      // arrive while upstream still holds the rest.
      final resp = await (await client.getUrl(Uri.parse(segUrl))).close();
      expect(resp.statusCode, 200);
      final received = <int>[];
      final firstChunk = Completer<void>();
      final done = Completer<void>();
      resp.listen(
        (chunk) {
          received.addAll(chunk);
          if (!firstChunk.isCompleted) firstChunk.complete();
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        onError: (Object e) {
          if (!done.isCompleted) done.completeError(e);
        },
      );
      await firstChunk.future.timeout(const Duration(seconds: 5));
      expect(received.length, greaterThanOrEqualTo(1024));
      expect(done.isCompleted, isFalse, reason: 'still streaming');

      gate.complete();
      await done.future.timeout(const Duration(seconds: 5));
      expect(received.length, 4096);
      expect(segHits, 1, reason: 'demand joined prefetch, no re-download');

      // Cache hit: second demand does not hit upstream again.
      final resp2 = await (await client.getUrl(Uri.parse(segUrl))).close();
      final bytes2 = await resp2.fold<int>(0, (n, c) => n + c.length);
      expect(bytes2, 4096);
      expect(segHits, 1);
    },
  );

  test('403 before any byte refreshes and retries to 200', () async {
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
          req.response.statusCode = HttpStatus.forbidden;
        } else {
          req.response.add(List.filled(2048, 0x47));
        }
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
      'http://127.0.0.1:${upstream.port}/index.m3u8',
      headers: const {},
      isLive: false,
    );
    expect(playback, isNotNull);
    addTearDown(() => HlsProxy.instance.release(playback!.sessionId));

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final segUrl = await segUrlViaProxy(client, playback!.url);
    final resp = await (await client.getUrl(Uri.parse(segUrl))).close();
    final bytes = await resp.fold<int>(0, (n, c) => n + c.length);
    expect(resp.statusCode, 200);
    expect(bytes, 2048);
    expect(segHits, greaterThanOrEqualTo(2));
  });

  test('startup trace marks each stage once with elapsed', () {
    final lines = <String>[];
    StartupTrace.resetForTesting();
    StartupTrace.debugSink = lines.add;
    StartupTrace.begin(7);
    StartupTrace.mark('prepare-done', detail: 'proxy');
    StartupTrace.mark('prepare-done', detail: 'proxy'); // dup dropped
    StartupTrace.mark('first-frame');
    expect(lines.length, 3);
    expect(lines[0], contains('seq=7 stage=tap t='));
    expect(lines[1], contains('stage=prepare-done'));
    expect(lines[2], contains('stage=first-frame'));
    StartupTrace.resetForTesting();
  });
}
