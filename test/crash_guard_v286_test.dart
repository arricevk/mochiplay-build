import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/pages/player_page.dart';
import 'package:mochiplay/parsers/header_utils.dart';

void main() {
  group('sanitizeForPlayback v0.28.6', () {
    test('strips CR/LF control chars from cookie blobs', () {
      final out = HeaderUtils.sanitizeForPlayback({
        'Cookie': 'a=1\r\nInjected: x',
        'User-Agent': 'UA/1.0',
      });
      expect(out['Cookie'], isNot(contains('\r')));
      expect(out['Cookie'], isNot(contains('\n')));
      expect(out['User-Agent'], 'UA/1.0');
    });
    test('drops invalid names and empty values, caps length', () {
      final out = HeaderUtils.sanitizeForPlayback({
        'Bad Name!': 'x',
        'Referer': '  ',
        'X-Long': 'y' * 5000,
      });
      expect(out.containsKey('Bad Name!'), isFalse);
      expect(out.containsKey('Referer'), isFalse);
      expect(out['X-Long']!.length, 4096);
    });
  });
  group('local Go proxy stream v0.28.6', () {
    test('detects 127.0.0.1/localhost, not remote', () {
      expect(isLocalProxyPlayUrl('http://127.0.0.1:9978/proxy?x=1'), isTrue);
      expect(isLocalProxyPlayUrl('http://localhost:8080/a.m3u8'), isTrue);
      expect(isLocalProxyPlayUrl('https://cdn.example.com/a.m3u8'), isFalse);
    });
    test('normalises localhost to 127.0.0.1', () {
      expect(
        normalizeLocalProxyPlayUrl('http://localhost:8080/a.m3u8?t=1'),
        'http://127.0.0.1:8080/a.m3u8?t=1',
      );
    });
  });
}
