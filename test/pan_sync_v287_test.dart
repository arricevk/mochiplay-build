import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/pan_config_sync.dart';

void main() {
  tearDown(PanConfigSync.resetForTest);

  group('v0.28.7 key table', () {
    test('dual-write keys per drive, wrong legacy keys gone', () {
      PanConfigSync.setForTest({
        'quark': '__pus=a; __puus=b',
        'uc': '__puus=c',
        'baidu': 'BDUSS=d; STOKEN=e',
        'pan115': 'UID=f; SEID=g',
        'aliyun': 'refresh-token',
        'pan123': 'token123',
        'tianyi': 'cookie189',
        'mobile139': 'cookie139',
      });
      final map = PanConfigSync.preferenceMap();
      expect(map['Wex_quark_cookie'], '__pus=a; __puus=b');
      expect(map['Wex_ucpan_cookie'], '__puus=c');
      expect(map['Wex_uc_cookie'], '__puus=c');
      expect(map['Wex_baidu_cookie'], 'BDUSS=d; STOKEN=e');
      expect(map['Wex_pan115_cookie'], 'UID=f; SEID=g');
      expect(map['Wex_115_cookie'], 'UID=f; SEID=g');
      expect(map['Wex_ali_token'], 'refresh-token');
      expect(map['Wex_alipan_token'], 'refresh-token');
      expect(map['Wex_123_Login'], 'token123');
      expect(map['Wex_pan123_cookie'], 'token123');
      expect(map['Wex_pan189_cookie'], 'cookie189');
      expect(map['Wex_tianyi_cookie'], 'cookie189');
      expect(map['Wex_139_cookie'], 'cookie139');
      expect(map['Wex_ydyun_cookie'], 'cookie139');
      // Wrong v0.28.5 keys must not be written any more.
      expect(map.containsKey('Wex_aliyun_token'), isFalse);
      expect(map.containsKey('Wex_123_cookie'), isFalse);
      // Seed key always present.
      expect(map[PanConfigSync.seedKey], 'java');
    });

    test('xunlei/guangya JSON: cfg key takes JSON, token key bare', () {
      const thunder = '{"access_token":"at1","refresh_token":"rt1"}';
      const guangya = '{"access_token":"at2","refresh_token":"rt2"}';
      PanConfigSync.setForTest({'xunlei': thunder, 'guangya': guangya});
      final map = PanConfigSync.preferenceMap();
      expect(map['thunderCfg'], thunder);
      expect(map['Wex_thunder_token'], 'at1');
      expect(map['Wex_GuangYa_Cache'], guangya);
      expect(map['Wex_guangya_token'], 'at2');
      expect(map.containsKey('Wex_xunlei_cookie'), isFalse);
      expect(map.containsKey('Wex_guangya_cookie'), isFalse);
    });

    test('knownKeys covers legacy + bare drive ids for cleanup', () {
      final known = PanConfigSync.knownKeys;
      expect(known, contains('Wex_aliyun_token'));
      expect(known, contains('Wex_quark_cookie'));
      expect(known, contains('quark'));
      expect(known, isNot(contains(PanConfigSync.seedKey)));
    });

    test('123 extra token syncs when credential is empty', () {
      PanConfigSync.update([
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '',
          extra: {'token': 'jwt123'},
        ),
      ]);
      expect(PanConfigSync.credentialFor('pan123'), 'jwt123');
      expect(PanConfigSync.preferenceMap()['Wex_123_Login'], 'jwt123');
    });
  });

  group('sync file', () {
    test('atomic write leaves no tmp, content round-trips', () async {
      final dir = await Directory.systemTemp.createTemp('pan_sync_test');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/pan_sync.json');
      PanConfigSync.setForTest({'quark': '__pus=a; __puus=b'});
      PanConfigSync.writeSyncFileTo(file);
      expect(File('${file.path}.tmp').existsSync(), isFalse);
      final decoded = jsonDecode(file.readAsStringSync()) as Map;
      expect(decoded['Wex_quark_cookie'], '__pus=a; __puus=b');
      expect(decoded[PanConfigSync.seedKey], 'java');
    });

    test('logout writes seed-only file (native clear signal)', () async {
      final dir = await Directory.systemTemp.createTemp('pan_sync_test');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/pan_sync.json');
      PanConfigSync.setForTest(const {});
      PanConfigSync.writeSyncFileTo(file);
      final decoded = jsonDecode(file.readAsStringSync()) as Map;
      expect(decoded, {PanConfigSync.seedKey: 'java'});
      expect(PanConfigSync.syncSummary(), '');
    });

    test('summary carries drive + length only', () {
      PanConfigSync.setForTest({'quark': '12345', 'baidu': '123'});
      expect(PanConfigSync.syncSummary(), 'baidu:len=3 quark:len=5');
    });
  });

  group('__puus merge', () {
    test('rotated existing __puus wins over synced', () {
      expect(
        PanConfigSync.mergeRotatedPuus(
          '__pus=a; __puus=old',
          '__pus=a; __puus=new',
        ),
        '__pus=a; __puus=new',
      );
    });

    test('missing segment appended, __pus untouched', () {
      expect(
        PanConfigSync.mergeRotatedPuus('__pus=a', '__puus=new'),
        '__pus=a; __puus=new',
      );
    });

    test('no existing __puus keeps synced verbatim', () {
      expect(
        PanConfigSync.mergeRotatedPuus('__pus=a; __puus=old', ''),
        '__pus=a; __puus=old',
      );
      expect(
        PanConfigSync.mergeRotatedPuus('__pus=a; __puus=same', '__puus=same'),
        '__pus=a; __puus=same',
      );
    });

    test('cookieSegment is segment-exact', () {
      expect(PanConfigSync.cookieSegment('__puus=x', '__pus'), isNull);
      expect(PanConfigSync.cookieSegment('__pus=y; __puus=x', '__pus'), 'y');
    });
  });

  group('paired-field warnings', () {
    test('quark/baidu/115 half cookies warn, complete do not', () {
      expect(
        PanConfigSync.credentialWarnings('quark', '__pus=a'),
        hasLength(1),
      );
      expect(
        PanConfigSync.credentialWarnings('quark', '__pus=a; __puus=b'),
        isEmpty,
      );
      expect(
        PanConfigSync.credentialWarnings('baidu', 'BDUSS=a'),
        hasLength(1),
      );
      expect(
        PanConfigSync.credentialWarnings('baidu', 'BDUSS=a; STOKEN=b'),
        isEmpty,
      );
      expect(PanConfigSync.credentialWarnings('pan115', 'UID=a'), hasLength(1));
      expect(PanConfigSync.credentialWarnings('aliyun', 'token'), isEmpty);
      expect(PanConfigSync.credentialWarnings('quark', ''), isEmpty);
    });
  });

  group('auth guidance', () {
    test('not logged in points at 网盘页 login', () {
      final text = PanConfigSync.authGuidance('[quark](auth) 还没有配置夸克 Cookie');
      expect(text, contains('网盘页登录夸克网盘'));
    });

    test('logged in suggests re-login, names drive', () {
      PanConfigSync.setForTest({'baidu': 'BDUSS=a; STOKEN=b'});
      final text = PanConfigSync.authGuidance('[baidu](auth) 未配置百度 Cookie');
      expect(text, contains('已在网盘页登录'));
      expect(text, contains('重新登录百度网盘'));
    });

    test('139/guangya drives recognised', () {
      expect(PanConfigSync.authDriveId('139 Cookie 未配置'), 'mobile139');
      expect(PanConfigSync.authDriveId('光鸭 token 失效'), 'guangya');
      expect(PanConfigSync.authGuidance('光鸭 Cookie 未配置'), contains('光鸭网盘'));
    });
  });
}
