import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/quality.dart';
import 'package:mochiplay/settings.dart';

const master = '''
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="main",URI="audio.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=400000,RESOLUTION=640x360,AUDIO="aud"
360.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=854x480,AUDIO="aud"
480.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720
720.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080
1080.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=15000000,RESOLUTION=3840x2160
2160.m3u8
''';

void main() {
  final base = Uri.parse('https://cdn.example.com/live/master.m3u8');
  final variants = parseHlsVariants(master, base);

  group('v0.16 quality variant selection', () {
    test('parses RESOLUTION/BANDWIDTH/AUDIO', () {
      expect(variants.length, 5);
      expect(variants[2].height, 720);
      expect(variants[0].audioGroup, 'aud');
      expect(variants[4].label, contains('4K'));
    });

    test('cap picks highest not above cap', () {
      expect(selectHlsVariant(variants, 480)!.height, 480);
      expect(selectHlsVariant(variants, 720)!.height, 720);
      expect(selectHlsVariant(variants, 1080)!.height, 1080);
      expect(selectHlsVariant(variants, 2160)!.height, 2160);
      expect(selectHlsVariant(variants, 360)!.height, 360);
    });

    test('nothing fits picks lowest; auto picks highest bandwidth', () {
      expect(selectHlsVariant(variants, 240)!.height, 360);
      expect(selectHlsVariant(variants, null)!.height, 2160);
      expect(selectHlsVariant(const [], 720), isNull);
    });

    test('no RESOLUTION falls back to BANDWIDTH budget', () {
      const noRes = '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=500000
low.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2000000
mid.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=8000000
high.m3u8
''';
      final vs = parseHlsVariants(noRes, base);
      // 480p budget 1.5M -> low; 720p budget 3M -> mid.
      expect(selectHlsVariant(vs, 480)!.uri.path, endsWith('low.m3u8'));
      expect(selectHlsVariant(vs, 720)!.uri.path, endsWith('mid.m3u8'));
    });

    test('filterMasterPlaylist keeps only chosen tier + media lines', () {
      final chosen = selectHlsVariant(variants, 480)!;
      final filtered = filterMasterPlaylist(master, base, chosen);
      expect(filtered, contains('480.m3u8'));
      expect(filtered, isNot(contains('1080.m3u8')));
      expect(filtered, isNot(contains('720.m3u8')));
      expect(filtered, contains('#EXT-X-MEDIA'));
      expect(parseHlsVariants(filtered, base).length, 1);
    });
  });

  group('effective quality', () {
    test('wifi uses global, cellular saver caps, override wins', () {
      expect(
        effectivePlaybackQuality(
          global: PlaybackQuality.p1080,
          mobileSaverEnabled: true,
          mobileCap: PlaybackQuality.p480,
          network: NetworkKind.wifi,
        ),
        PlaybackQuality.p1080,
      );
      expect(
        effectivePlaybackQuality(
          global: PlaybackQuality.p1080,
          mobileSaverEnabled: true,
          mobileCap: PlaybackQuality.p480,
          network: NetworkKind.cellular,
        ),
        PlaybackQuality.p480,
      );
      expect(
        effectivePlaybackQuality(
          global: PlaybackQuality.auto,
          mobileSaverEnabled: true,
          mobileCap: PlaybackQuality.p360,
          network: NetworkKind.cellular,
        ),
        PlaybackQuality.p360,
      );
      // Saver never raises a lower global cap.
      expect(
        effectivePlaybackQuality(
          global: PlaybackQuality.p360,
          mobileSaverEnabled: true,
          mobileCap: PlaybackQuality.p480,
          network: NetworkKind.cellular,
        ),
        PlaybackQuality.p360,
      );
      expect(
        effectivePlaybackQuality(
          global: PlaybackQuality.p1080,
          mobileSaverEnabled: true,
          mobileCap: PlaybackQuality.p480,
          network: NetworkKind.cellular,
          episodeOverride: PlaybackQuality.p720,
        ),
        PlaybackQuality.p720,
      );
      // Saver off: cellular uses global.
      expect(
        effectivePlaybackQuality(
          global: PlaybackQuality.p720,
          mobileSaverEnabled: false,
          mobileCap: PlaybackQuality.p480,
          network: NetworkKind.cellular,
        ),
        PlaybackQuality.p720,
      );
    });

    test('mpv hls-bitrate mapping', () {
      expect(PlaybackQuality.auto.mpvHlsBitrate, 'no');
      expect(PlaybackQuality.p4k.mpvHlsBitrate, 'max');
      expect(PlaybackQuality.p480.mpvHlsBitrate, '1500000');
    });

    test('download quality follow / independent', () {
      expect(
        DownloadQuality.follow.maxHeightFor(PlaybackQuality.p720),
        720,
      );
      expect(DownloadQuality.auto.maxHeightFor(PlaybackQuality.p720), isNull);
      expect(DownloadQuality.p360.maxHeightFor(PlaybackQuality.p4k), 360);
    });
  });

  group('settings persistence + migration', () {
    test('roundtrip', () {
      const s = AppSettings(
        playbackQuality: PlaybackQuality.p720,
        mobileDataSaver: true,
        mobileQualityCap: PlaybackQuality.p360,
        downloadQuality: DownloadQuality.p480,
      );
      final back = AppSettings.fromJson(s.toJson());
      expect(back.playbackQuality, PlaybackQuality.p720);
      expect(back.mobileDataSaver, isTrue);
      expect(back.mobileQualityCap, PlaybackQuality.p360);
      expect(back.downloadQuality, DownloadQuality.p480);
    });

    test('old hlsBitrate migrates', () {
      expect(
        AppSettings.fromJson({'hlsBitrate': 'max'}).playbackQuality,
        PlaybackQuality.p4k,
      );
      expect(
        AppSettings.fromJson({'hlsBitrate': 'min'}).playbackQuality,
        PlaybackQuality.p360,
      );
      expect(
        AppSettings.fromJson({}).playbackQuality,
        PlaybackQuality.auto,
      );
      expect(
        AppSettings.fromJson({}).downloadQuality,
        DownloadQuality.follow,
      );
    });
  });
}
