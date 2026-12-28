import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/pages/cloud_login_page.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/cloud_sms.dart';
import 'package:mochiplay/services/store.dart';
import 'package:mochiplay/theme.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response _json(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json'},
);

void main() {
  group('123 v0.28.28 签名', () {
    test('CRC32 IEEE 已知向量', () {
      expect(pan123Crc32('123456789'.codeUnits), 0xCBF43926);
      expect(pan123Crc32(const []), 0);
    });

    test('signPath: CST 字母表映射 + timestamp-random-dataSign', () {
      final uri = pan123SignedUri(
        Uri.parse('https://yun.123pan.com/b/api/user/info'),
        now: DateTime.utc(2026, 12, 29),
        random: 1234567,
      );
      // CST 202612290800 -> eaeldeeiayaa -> crc32 138061644 (key);
      // data 1798502400|1234567|/b/api/user/info|web|3|138061644
      // -> crc32 1245277118.
      expect(uri.queryParameters, {
        '138061644': '1798502400-1234567-1245277118',
      });
    });

    test('签名保留原 query 参数', () {
      final uri = pan123SignedUri(
        Uri.parse(
          'https://yun.123pan.com/b/api/file/list/new?driveId=0&Page=1',
        ),
        now: DateTime.utc(2026, 12, 29),
        random: 42,
      );
      expect(uri.queryParameters['driveId'], '0');
      expect(uri.queryParameters['Page'], '1');
      expect(uri.queryParameters.length, 3);
    });
  });

  group('123 v0.28.28 域名/验证', () {
    test('密码登录走 login 域名签名 + user/info 验证（非 list）', () async {
      final seen = <http.Request>[];
      final client = MockClient((req) async {
        seen.add(req);
        if (req.url.path == '/api/user/sign_in') {
          return _json({
            'code': 200,
            'data': {'token': 'eyJfresh'},
          });
        }
        if (req.url.path == '/b/api/user/info') {
          return _json({
            'code': 0,
            'data': {'uid': 1},
          });
        }
        return _json({'code': 404, 'message': 'not found'}, 404);
      });
      final driver = Pan123Driver(
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '13800000000',
          password: 'pw',
        ),
        client,
      );
      final account = await driver.login();
      expect(account.extra['token'], 'eyJfresh');
      expect(seen.map((r) => r.url.host), [
        'login.123pan.com',
        'yun.123pan.com',
      ]);
      expect(seen.any((r) => r.url.path.contains('list')), isFalse);
      for (final r in seen) {
        // Every request carries exactly one signature pair whose
        // value is timestamp-random-dataSign.
        final sig = r.url.queryParameters.entries.where(
          (e) => RegExp(r'^\d+-\d+-\d+$').hasMatch(e.value),
        );
        expect(sig, hasLength(1), reason: r.url.toString());
        expect(r.headers['platform'], 'web');
        expect(r.headers['app-version'], '3');
        expect(r.headers['origin'], 'https://yun.123pan.com');
      }
      final body = jsonDecode(seen.first.body) as Map;
      expect(body, {
        'passport': '13800000000',
        'password': 'pw',
        'remember': true,
      });
      expect(seen.last.headers['authorization'], 'Bearer eyJfresh');
    });

    test('邮箱登录用 mail/type=2 字段', () async {
      Map? body;
      final client = MockClient((req) async {
        if (req.url.path == '/api/user/sign_in') {
          body = jsonDecode(req.body) as Map;
          return _json({
            'code': 200,
            'data': {'token': 'eyJmail'},
          });
        }
        return _json({'code': 0, 'data': {}});
      });
      await Pan123Driver(
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: 'a@b.com',
          password: 'pw',
        ),
        client,
      ).login();
      expect(body, {'mail': 'a@b.com', 'password': 'pw', 'type': 2});
    });

    test('粘贴 token 验证走 user/info；list 走 yun 签名', () async {
      final seen = <Uri>[];
      final client = MockClient((req) async {
        seen.add(req.url);
        if (req.url.path == '/b/api/user/info') {
          return _json({
            'code': 0,
            'data': {'uid': 1},
          });
        }
        return _json({
          'code': 0,
          'data': {'InfoList': []},
        });
      });
      final driver = Pan123Driver(
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '',
          extra: {'token': 'eyJtok'},
        ),
        client,
      );
      await driver.login();
      expect(seen.single.host, 'yun.123pan.com');
      expect(seen.single.path, '/b/api/user/info');
      await driver.list('0');
      final listUri = seen.last;
      expect(listUri.host, 'yun.123pan.com');
      expect(listUri.path, '/b/api/file/list/new');
      expect(listUri.queryParameters['event'], 'homeListFile');
      expect(listUri.queryParameters['operateType'], '4');
      expect(
        listUri.queryParameters.values.any(
          (v) => RegExp(r'^\d+-\d+-\d+$').hasMatch(v),
        ),
        isTrue,
      );
    });

    test('HTTP 404 是接口错误不误报过期；401 才报过期', () async {
      final driver404 = Pan123Driver(
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '',
          extra: {'token': 'eyJtok'},
        ),
        MockClient((_) async => _json({'code': 404, 'message': 'x'}, 404)),
      );
      await expectLater(
        driver404.list('0'),
        throwsA(
          predicate(
            (e) =>
                e.toString().contains('HTTP 404') &&
                e.toString().contains('接口返回错误') &&
                e.toString().contains('非凭据过期判定') &&
                !e.toString().contains('请重新登录'),
          ),
        ),
      );
      final driver401 = Pan123Driver(
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '',
          extra: {'token': 'eyJtok'},
        ),
        MockClient((_) async => _json({'code': 401, 'message': 'x'}, 401)),
      );
      await expectLater(
        driver401.list('0'),
        throwsA(predicate((e) => e.toString().contains('登录已过期'))),
      );
    });
  });

  group('光鸭 v0.28.28 短信登录', () {
    test('loginMode 短信直连、无官网登录页 URL（不再开下载页）', () {
      expect(CloudKind.guangya.loginMode, CloudLoginMode.smsDirect);
      expect(CloudKind.guangya.officialLoginUrl, '');
      expect(officialCloudLoginUrl(CloudKind.guangya), '');
      expect(CloudKind.guangya.loginModeNote, contains('短信验证码'));
      expect(GuangyaSmsLogin.normalizePhone('13800000000'), '+86 13800000000');
      expect(
        GuangyaSmsLogin.normalizePhone('+8613800000000'),
        '+86 13800000000',
      );
    });

    test('captcha→verification→verify→signin 全流程字段/头', () async {
      final seen = <http.Request>[];
      final client = MockClient((req) async {
        seen.add(req);
        return switch (req.url.path) {
          '/v1/shield/captcha/init' => _json({'captcha_token': 'cap-1'}),
          '/v1/auth/verification' => _json({'verification_id': 'vid-1'}),
          '/v1/auth/verification/verify' => _json({
            'verification_token': 'vtok-1',
          }),
          '/v1/auth/signin' => _json({
            'access_token': 'access-1',
            'refresh_token': 'refresh-1',
          }),
          _ => _json({'error': 'not_found'}, 404),
        };
      });
      final sms = GuangyaSmsLogin(client, '0123456789abcdef0123456789abcdef');
      await sms.sendCode('13800000000');
      final credential = await sms.loginWithCode('13800000000', '123456');

      expect(seen.map((r) => r.url.path), [
        '/v1/shield/captcha/init',
        '/v1/auth/verification',
        '/v1/auth/verification/verify',
        '/v1/auth/signin',
      ]);
      expect(seen.every((r) => r.url.host == 'account.guangyapan.com'), isTrue);
      final bodies = [
        for (final r in seen) jsonDecode(r.body) as Map<String, dynamic>,
      ];
      expect(bodies[0]['action'], 'POST:/v1/auth/verification');
      expect(bodies[0]['device_id'], '0123456789abcdef0123456789abcdef');
      expect(bodies[0]['client_id'], guangyaClientId);
      expect((bodies[0]['meta'] as Map)['phone_number'], '+86 13800000000');
      expect(bodies[1], {
        'phone_number': '+86 13800000000',
        'target': 'ANY',
        'client_id': guangyaClientId,
      });
      expect(seen[1].headers['x-captcha-token'], 'cap-1');
      expect(bodies[2], {
        'verification_id': 'vid-1',
        'verification_code': '123456',
        'client_id': guangyaClientId,
      });
      expect(bodies[3], {
        'verification_code': '123456',
        'verification_token': 'vtok-1',
        'username': '+86 13800000000',
        'client_id': guangyaClientId,
      });
      for (final r in seen) {
        expect(
          r.headers['x-device-sign'],
          'wdi10.0123456789abcdef0123456789abcdef',
        );
        expect(r.headers['x-device-id'], '0123456789abcdef0123456789abcdef');
        expect(r.headers['x-client-id'], guangyaClientId);
        expect(r.headers['x-protocol-version'], '301');
      }
      final cred = parseGuangyaCredential(credential);
      expect(cred.accessToken, 'access-1');
      expect(cred.refreshToken, 'refresh-1');
      expect(cred.clientId, guangyaClientId);
      expect(cred.deviceId, '0123456789abcdef0123456789abcdef');
      expect(cred.canRefresh, isTrue);
    });

    test('captcha_invalid 时刷新 captcha 重试一次', () async {
      var captchaCalls = 0;
      var verificationCalls = 0;
      final client = MockClient((req) async {
        if (req.url.path == '/v1/shield/captcha/init') {
          captchaCalls++;
          return _json({'captcha_token': 'cap-$captchaCalls'});
        }
        verificationCalls++;
        if (verificationCalls == 1) {
          return _json({
            'error': 'captcha_invalid',
            'error_description': 'captcha_token expired',
          }, 400);
        }
        expect(req.headers['x-captcha-token'], 'cap-2');
        return _json({'verification_id': 'vid-2'});
      });
      final sms = GuangyaSmsLogin(client);
      expect(sms.deviceId, matches(RegExp(r'^[0-9a-f]{32}$')));
      await sms.sendCode('13800000000');
      expect(captchaCalls, 2);
      expect(verificationCalls, 2);
    });

    test('未发码先登录给出可读错误；验证码错误透传', () async {
      final sms = GuangyaSmsLogin(MockClient((_) async => _json({})));
      await expectLater(
        sms.loginWithCode('13800000000', '123456'),
        throwsA(predicate((e) => e.toString().contains('获取验证码'))),
      );

      final client = MockClient((req) async {
        return switch (req.url.path) {
          '/v1/shield/captcha/init' => _json({'captcha_token': 'cap'}),
          '/v1/auth/verification' => _json({'verification_id': 'vid'}),
          _ => _json({
            'error': 'invalid_code',
            'error_description': '验证码不正确',
          }, 400),
        };
      });
      final sms2 = GuangyaSmsLogin(client);
      await sms2.sendCode('13800000000');
      await expectLater(
        sms2.loginWithCode('13800000000', '000000'),
        throwsA(predicate((e) => e.toString().contains('验证码不正确'))),
      );
    });
  });

  group('天翼 v0.28.28', () {
    const cookie = 'COOKIE_LOGIN_USER=session-key-1; SSON=sso-1';

    test('listFiles 带 SessionKey 头 + 文件页 Referer', () async {
      http.Request? seen;
      final driver = TianyiDriver(
        const CloudAccount(kind: CloudKind.tianyi, credential: cookie),
        MockClient((req) async {
          seen = req;
          return _json({
            'fileListAO': {'folderList': [], 'fileList': []},
          });
        }),
      );
      expect(await driver.list('-11'), isEmpty);
      expect(seen!.headers['sessionkey'], 'session-key-1');
      expect(
        seen!.headers['referer'],
        'https://cloud.189.cn/web/main/file/folder/-11',
      );
      expect(seen!.headers['cookie'], cookie);
    });

    test('HTTP 400 是接口错误不误报凭据过期', () async {
      final driver = TianyiDriver(
        const CloudAccount(kind: CloudKind.tianyi, credential: cookie),
        MockClient((_) async => _json({'res_message': 'bad request'}, 400)),
      );
      await expectLater(
        driver.login(),
        throwsA(
          predicate(
            (e) =>
                e.toString().contains('HTTP 400') &&
                e.toString().contains('接口返回错误') &&
                e.toString().contains('非凭据过期判定') &&
                !e.toString().contains('请重新登录'),
          ),
        ),
      );
    });

    test('无 fileListAO 透传 res_code，不直接判过期', () async {
      final driver = TianyiDriver(
        const CloudAccount(kind: CloudKind.tianyi, credential: cookie),
        MockClient(
          (_) async => _json({'res_code': '99', 'res_message': '系统繁忙'}),
        ),
      );
      await expectLater(
        driver.list('-11'),
        throwsA(
          predicate(
            (e) =>
                e.toString().contains('res_code 99') &&
                e.toString().contains('系统繁忙') &&
                e.toString().contains('非凭据过期判定'),
          ),
        ),
      );
    });
  });

  group('先保存后验证 v0.28.28', () {
    testWidgets('验证失败凭据仍保留并提示', (tester) async {
      const channel = MethodChannel('mochiplay/secure_store');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async => 'fake-ciphertext',
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final state = AppState(Store(prefs));
      tester.view.physicalSize = const Size(420, 3000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: mochiTheme(dark: false),
            home: const CloudLoginPage(
              kind: CloudKind.guangya,
              initialPasteOpen: true,
            ),
          ),
        ),
      );
      await tester.pump();
      // Guangya page is SMS direct: phone+code form, no official
      // page / download page entry anywhere.
      expect(find.text('获取验证码'), findsOneWidget);
      expect(find.textContaining('官网登录'), findsNothing);
      expect(find.textContaining('直达官网'), findsNothing);

      // Paste a token; the test HttpClient answers 400, so driver
      // verification fails — the credential must stay saved.
      await tester.enterText(
        find.byType(TextField).last,
        '{"access_token":"tok-keep-me"}',
      );
      await tester.tap(find.text('用粘贴的凭据登录'));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        if (find.textContaining('凭据已保存，但验证未通过').evaluate().isNotEmpty) {
          break;
        }
      }
      expect(find.textContaining('凭据已保存，但验证未通过'), findsOneWidget);
      expect(state.cloudAccounts.single.kind, CloudKind.guangya);
      expect(state.cloudAccounts.single.credential, contains('tok-keep-me'));
    });
  });
}
