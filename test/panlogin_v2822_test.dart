import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/cloud_sms.dart';

void main() {
  test('139 base64 and mobile forms accepted', () {
    final b64 = base64Encode(utf8.encode('pc:13800000000:tok'));
    expect(mobile139Authorization('authorization=Basic%20$b64'),
        'pc:13800000000:tok');
    expect(mobile139Authorization('Basic $b64'), 'pc:13800000000:tok');
    expect(mobile139Authorization('mobile:13800000000:tok'),
        'mobile:13800000000:tok');
    expect(normalizeMobile139Credential('Basic $b64'),
        contains('authorization=Basic%20pc:13800000000:tok'));
  });
  test('139 jsExtract full scan, tianyi marker', () {
    expect(CloudKind.mobile139.jsExtract, contains('cGM6'));
    expect(CloudKind.mobile139.cookieUrls,
        contains('https://personal-kd-njs.yun.139.com/'));
    expect(CloudKind.tianyi.autoReturnCookieMarkers,
        contains('COOKIE_LOGIN_USER'));
    expect(CloudKind.tianyi.cookieUrls,
        contains('https://m.cloud.189.cn/'));
  });
}
