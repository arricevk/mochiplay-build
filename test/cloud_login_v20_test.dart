import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/pages/cloud_login_page.dart';
import 'package:mochiplay/services/cloud_drives.dart';

void main() {
  group('official cloud login URLs (v0.20 direct-to-login)', () {
    test('every drive has an https URL on an official host', () {
      const officialSuffixes = [
        'aliyundrive.com',
        'quark.cn',
        '115.com',
        '189.cn',
        'baidu.com',
        '123pan.com',
        '139.com',
        'xunlei.com',
        'uc.cn',
        'bilibili.com',
        'guangyapan.com',
      ];
      for (final kind in CloudKind.values) {
        if (kind.isSpiderSlot || kind == CloudKind.guangya) {
          // v0.28.28: guangya has no web login page (SMS direct).
          // v0.23 slots are paste-only: no official login page.
          expect(officialCloudLoginUrl(kind), '', reason: kind.name);
          continue;
        }
        final uri = Uri.parse(officialCloudLoginUrl(kind));
        expect(uri.scheme, 'https', reason: kind.name);
        expect(
          officialSuffixes.any(
            (s) => uri.host == s || uri.host.endsWith('.$s'),
          ),
          isTrue,
          reason: '${kind.name}: ${uri.host}',
        );
      }
    });

    test('drives with a dedicated login page go straight there', () {
      expect(
        officialCloudLoginUrl(CloudKind.aliyun),
        'https://www.aliyundrive.com/sign/in',
      );
      expect(
        officialCloudLoginUrl(CloudKind.tianyi),
        'https://cloud.189.cn/web/login.html',
      );
      expect(
        officialCloudLoginUrl(CloudKind.pan123),
        'https://www.123pan.com/login',
      );
      final baidu = Uri.parse(officialCloudLoginUrl(CloudKind.baidu));
      expect(baidu.host, 'passport.baidu.com');
      expect(baidu.queryParameters['tpl'], 'netdisk');
      expect(baidu.queryParameters['u'], 'https://pan.baidu.com/disk/main');
    });

    test('SPA drives land on the official root login surface', () {
      expect(officialCloudLoginUrl(CloudKind.quark), 'https://pan.quark.cn/');
      expect(officialCloudLoginUrl(CloudKind.pan115), 'https://115.com/');
      expect(
        officialCloudLoginUrl(CloudKind.mobile139),
        'https://yun.139.com/',
      );
      expect(
        officialCloudLoginUrl(CloudKind.xunlei),
        'https://pan.xunlei.com/',
      );
      expect(officialCloudLoginUrl(CloudKind.uc), 'https://drive.uc.cn/');
      // v0.28.28: guangya www root is a download-App page, never a
      // login page — SMS direct, URL empty.
      expect(officialCloudLoginUrl(CloudKind.guangya), '');
      expect(
        officialCloudLoginUrl(CloudKind.bilibili),
        'https://passport.bilibili.com/login',
      );
    });
  });
}
