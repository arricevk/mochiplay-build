import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/hls_proxy.dart';

void main() {
  test('proxy rewrites playlist, prefetches segments, forwards headers',
      () async {
    final seenUa = <String?>[];
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sub = upstream.listen((req) async {
      seenUa.add(req.headers.value('user-agent'));
      if (req.uri.path == '/live/index.m3u8') {
        req.response
          ..headers.contentType =
              ContentType('application', 'vnd.apple.mpegurl')
          ..write('#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
              '#EXTINF:6,\nseg1.ts\n#EXTINF:6,\nseg2.ts\n#EXT-X-ENDLIST\n');
      } else if (req.uri.path.startsWith('/live/seg')) {
        req.response.add(List.filled(2048, 0x47));
      } else {
        req.response.statusCode = HttpStatus.notFound;
      }
      await req.response.close();
    });
    addTearDown(() async {
      await sub.cancel();
      await upstream.close(force: true);
    });

    final origin = 'http://127.0.0.1:${upstream.port}/live/index.m3u8';
    final playback = await HlsProxy.instance.prepare(
      origin,
      headers: const {'User-Agent': 'AntiHotlinkUA', 'Referer': 'https://r/'},
      isLive: false,
    );
    expect(playback, isNotNull);
    expect(playback!.url, startsWith('http://127.0.0.1:'));
    expect(playback.url, endsWith('/index.m3u8'));

    // Give prefetch a moment, then fetch playlist + a segment via proxy.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final playlistResp =
        await (await client.getUrl(Uri.parse(playback.url))).close();
    final playlist = await playlistResp.transform(utf8.decoder).join();
    expect(playlist, contains('/r?u='));
    expect(playlist, isNot(contains('\nseg1.ts')));

    final segLine = playlist
        .split('\n')
        .firstWhere((l) => l.contains('seg1.ts') || l.contains('/r?u='));
    final segResp =
        await (await client.getUrl(Uri.parse(segLine.trim()))).close();
    final segBytes = await segResp.fold<int>(0, (n, c) => n + c.length);
    expect(segResp.statusCode, 200);
    expect(segBytes, 2048);

    final stats = playback.stats();
    expect(stats.cachedSegments, greaterThanOrEqualTo(1));
    expect(stats.firstSegmentMs, greaterThanOrEqualTo(0));
    // Every upstream request carried the anti-hotlink UA.
    expect(seenUa, isNotEmpty);
    expect(seenUa.every((ua) => ua == 'AntiHotlinkUA'), isTrue);

    HlsProxy.instance.release(playback.sessionId);
  });

  test('prepare returns null for non-HLS / unreachable (direct fallback)',
      () async {
    final playback = await HlsProxy.instance.prepare(
      'http://127.0.0.1:1/nope.m3u8',
      headers: const {},
      isLive: true,
    );
    expect(playback, isNull);
  });
}
