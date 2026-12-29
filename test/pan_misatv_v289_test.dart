import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/pan_config_sync.dart';

void main() {
  group('MisaTV interface alignment v0.28.9', () {
    test('quark desktop UA identity', () {
      expect(quarkUa, contains('quark-cloud-drive/'));
      final driver = QuarkDriver(
        const CloudAccount(kind: CloudKind.quark, credential: 'a=1'),
      );
      expect(driver.userAgent, quarkUa);
      expect(driver.extraHeaders['Referer'], 'https://pan.quark.cn/');
    });

    test('uc identity and referer', () {
      final driver = UcDriver(
        const CloudAccount(kind: CloudKind.uc, credential: 'a=1'),
      );
      expect(driver.userAgent, ucUa);
    });

    test('set-cookie merge rotates __puus and drops bad keys', () {
      final merged = mergeSetCookieHeader(
        '__pus=old; __puus=stale; \$1__puus=bad',
        '__puus=fresh; Path=/; HttpOnly, __pus=new; Path=/',
      );
      expect(merged, contains('__puus=fresh'));
      expect(merged, contains('__pus=new'));
      expect(merged, isNot(contains('stale')));
      expect(merged, isNot(contains(r'$1__puus')));
    });

    test('sanitize drops dollar segments', () {
      expect(
        sanitizeCookieSegments('a=1; \$x=2; b=3'),
        'a=1; b=3',
      );
    });

    test('extra Wex slots from MisaTV spider_env', () {
      expect(PanConfigSync.prefKeys['bilibili'], ['Wex_bili_cookie']);
      expect(PanConfigSync.prefKeys['woniu4k'], ['Wex_WoNiu4K_Cookie']);
      expect(PanConfigSync.prefKeys['panlian'], ['Wex_panlian_account']);
    });

    test('normalize drops dollar segments', () {
      expect(
        PanConfigSync.normalizeCredential('quark', '__pus=a; \$1__puus=x; __puus=b'),
        '__pus=a; __puus=b',
      );
    });

    test('rewrite nonce changes preference map', () {
      PanConfigSync.setForTest({'quark': '__pus=a; __puus=b'});
      final before = PanConfigSync.preferenceMap();
      PanConfigSync.rewriteSyncFile();
      final after = PanConfigSync.preferenceMap();
      expect(after['_mochi_sync_nonce'], isNot(before['_mochi_sync_nonce']));
      PanConfigSync.resetForTest();
    });
  });
}
