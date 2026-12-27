import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/settings.dart';
import 'package:mochiplay/webdav.dart';

void main() {
  group('WebDavClient.parseMultistatus', () {
    const xml = '''<?xml version="1.0"?>
<d:multistatus xmlns:d="DAV:">
  <d:response>
    <d:href>/dav/movies/</d:href>
    <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/dav/movies/Big%20Buck%20Bunny.mkv</d:href>
    <d:propstat><d:prop>
      <d:displayname>Big Buck Bunny.mkv</d:displayname>
      <d:getcontentlength>734003200</d:getcontentlength>
      <d:resourcetype/>
    </d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/dav/movies/Big%20Buck%20Bunny.zh.srt</d:href>
    <d:propstat><d:prop><d:resourcetype/></d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/dav/movies/sub/</d:href>
    <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat>
  </d:response>
</d:multistatus>''';

    test('parses entries, skips self, sorts dirs first', () {
      final entries = WebDavClient.parseMultistatus(
        xml,
        Uri.parse('https://example.com/dav/movies/'),
      );
      expect(entries, hasLength(3));
      expect(entries.first.isDirectory, isTrue);
      final video = entries.firstWhere((e) => e.isVideo);
      expect(video.name, 'Big Buck Bunny.mkv');
      expect(video.size, 734003200);
      expect(
        video.href,
        'https://example.com/dav/movies/Big%20Buck%20Bunny.mkv',
      );
    });

    test('matches same-name subtitle loosely', () {
      final entries = WebDavClient.parseMultistatus(
        xml,
        Uri.parse('https://example.com/dav/movies/'),
      );
      final video = entries.firstWhere((e) => e.isVideo);
      final sub = WebDavClient.matchSubtitle(video, entries);
      expect(sub, isNotNull);
      expect(sub!.ext, 'srt');
    });
  });

  group('content filter', () {
    test('hides preset and custom words only when enabled', () {
      const off = AppSettings();
      expect(isFilteredOut(title: '成人频道', group: '直播', settings: off), isFalse);
      const on = AppSettings(filterEnabled: true, customFilterWords: ['购物']);
      expect(isFilteredOut(title: '成人频道', group: '直播', settings: on), isTrue);
      expect(isFilteredOut(title: '新闻', group: '购物台', settings: on), isTrue);
      expect(isFilteredOut(title: '新闻联播', group: '央视', settings: on), isFalse);
    });
  });

  group('AppSettings json round-trip', () {
    test('preserves values', () {
      const s = AppSettings(
        themeStyle: ThemeStyle.cute,
        darkMode: true,
        accentIndex: 3,
        filterEnabled: true,
        customFilterWords: ['a', 'b'],
        skipIntroSeconds: 90,
        hwdec: 'no',
      );
      final back = AppSettings.fromJson(s.toJson());
      expect(back.themeStyle, ThemeStyle.cute);
      expect(back.darkMode, isTrue);
      expect(back.accentIndex, 3);
      expect(back.customFilterWords, ['a', 'b']);
      expect(back.skipIntroSeconds, 90);
      expect(back.hwdec, 'no');
    });
  });
}
