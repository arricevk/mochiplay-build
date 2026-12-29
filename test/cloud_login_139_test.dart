import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/cloud_sms.dart';

http.Response _json(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json'},
);

const _token = 'pc:13800000000:fake-token-value';
const _cookie = 'ud_id=fake-ud; authorization=Basic%20$_token; other=1';

void main() {
  group('139 credential shape', () {
    test('authorization extracted from cookie / header / JSON / bare', () {
      expect(mobile139Authorization(_cookie), _token);
      expect(mobile139Authorization('Authorization: Basic $_token'), _token);
      expect(mobile139Authorization('Basic $_token'), _token);
      expect(mobile139Authorization(_token), _token);
      expect(
        mobile139Authorization(jsonEncode({'authorization': 'Basic $_token'})),
        _token,
      );
      expect(
        mobile139Authorization('AUTHORIZATION=Basic%20pc%3A138%3Ax'),
        'pc:138:x',
      );
      // Mail SSO cookies alone authorize nothing.
      expect(mobile139Authorization('Os_SSo_Sid=a; RMKEY=b'), '');
      expect(mobile139Authorization(''), '');
      expect(mobile139AccountOf(_cookie), '13800000000');
    });

    test('normalize keeps harvested cookie verbatim, appends when missing', () {
      expect(normalizeMobile139Credential(_cookie), _cookie);
      final appended = normalizeMobile139Credential(
        'Os_SSo_Sid=a; authorization=Basic $_token',
      );
      // v0.28.27: rebuilt to the canonical single segment
      // (Basic%20, literal colons) spiders parse.
      expect(appended, contains('authorization=Basic%20$_token'));
      final bare = normalizeMobile139Credential(_token);
      expect(mobile139Authorization(bare), _token);
      expect(bare, startsWith('authorization='));
      expect(normalizeMobile139Credential('Os_SSo_Sid=a'), '');
    });
  });

  group('139 official-page login config', () {
    test('authorization is the success marker, harvest covers /w/ + mail', () {
      expect(CloudKind.mobile139.successCookieMarkers, ['authorization']);
      expect(CloudKind.mobile139.autoReturnCookieMarkers, ['authorization']);
      expect(
        CloudKind.mobile139.cookieUrls,
        containsAll([
          'https://yun.139.com/',
          'https://yun.139.com/w/',
          'https://mail.10086.cn/',
        ]),
      );
      expect(CloudKind.mobile139.jsExtract, contains('cGM6'));
      expect(CloudKind.mobile139.jsExtract, contains('document.cookie'));
    });

    test('accountFromWebResult merges JS authorization into cookie', () {
      final account = accountFromWebResult(
        CloudKind.mobile139,
        const CloudWebLoginResult(
          cookie: 'ud_id=fake-ud; Os_SSo_Sid=a',
          jsValue: 'Basic $_token',
        ),
      );
      expect(mobile139Authorization(account.credential), _token);
      expect(account.credential, contains('ud_id=fake-ud'));
    });

    test('accountFromWebResult rejects cookie without authorization', () {
      expect(
        () => accountFromWebResult(
          CloudKind.mobile139,
          const CloudWebLoginResult(cookie: 'Os_SSo_Sid=a; RMKEY=b'),
        ),
        throwsA(
          predicate(
            (e) => e.toString().contains('authorization'),
            'names the missing segment',
          ),
        ),
      );
    });
  });

  group('paired auto-return markers (other drives)', () {
    test('quark/baidu/115 wait for the paired segment, minimum unchanged', () {
      expect(CloudKind.quark.autoReturnCookieMarkers, ['__pus', '__puus']);
      expect(CloudKind.quark.successCookieMarkers, ['__pus']);
      expect(CloudKind.baidu.autoReturnCookieMarkers, ['BDUSS', 'STOKEN']);
      expect(CloudKind.baidu.successCookieMarkers, ['BDUSS']);
      expect(CloudKind.pan115.autoReturnCookieMarkers, ['UID', 'SEID', 'CID']);
      expect(CloudKind.pan115.successCookieMarkers, ['UID', 'SEID']);
      // Manual 完成 with only the minimum segment still saves.
      final account = accountFromWebResult(
        CloudKind.quark,
        const CloudWebLoginResult(cookie: '__pus=fake'),
      );
      expect(account.credential, '__pus=fake');
    });
  });

  group('Mobile139Driver', () {
    test(
      'login verifies via personal_new list with Authorization header',
      () async {
        Map<String, String>? seenHeaders;
        Map<String, dynamic>? seenBody;
        final client = MockClient((req) async {
          // v0.28.30: route policy first, then signed personal list.
          if (req.url.path.contains('qryRoutePolicy')) {
            return _json({
              'data': {
                'routePolicyList': [
                  {
                    'modName': 'personal',
                    'httpsUrl': 'https://personal-kd-njs.yun.139.com/hcy',
                  },
                ],
              },
            });
          }
          seenHeaders = req.headers;
          seenBody = jsonDecode(req.body) as Map<String, dynamic>;
          expect(req.url.host, 'personal-kd-njs.yun.139.com');
          expect(req.url.path, '/hcy/file/list');
          return _json({
            'code': '0',
            'data': {
              'items': [
                {'fileId': 'f1', 'name': '电影', 'type': 'folder', 'size': 0},
                {'fileId': 'f2', 'name': 'a.mkv', 'type': 'file', 'size': 123},
              ],
              'nextPageCursor': '',
            },
          });
        });
        final driver = Mobile139Driver(
          const CloudAccount(kind: CloudKind.mobile139, credential: _cookie),
          client,
        );
        final account = await driver.login();
        expect(account.credential, _cookie);
        expect(seenHeaders?['Authorization'],
            'Basic ${base64Encode(utf8.encode(_token))}');
        expect(seenHeaders?['Mcloud-Sign'], isNotEmpty);
        expect(seenBody?['parentFileId'], '/');

        final files = await driver.list(driver.rootId);
        expect(files.map((f) => f.name), ['电影', 'a.mkv']);
        expect(files.first.isDirectory, isTrue);
        expect(files.last.size, 123);
      },
    );

    test('login rejects explicit auth rejection, keeps inconclusive', () async {
      final rejected = Mobile139Driver(
        const CloudAccount(kind: CloudKind.mobile139, credential: _cookie),
        MockClient((_) async => _json({'message': 'unauthorized'}, 401)),
      );
      await expectLater(rejected.login(), throwsA(isA<Exception>()));

      // Endpoint drift / 5xx must not discard a fresh official-page
      // login (the original not-persisted bug).
      final drifted = Mobile139Driver(
        const CloudAccount(kind: CloudKind.mobile139, credential: _cookie),
        MockClient((_) async => _json({'code': '9999'}, 500)),
      );
      final account = await drifted.login();
      expect(mobile139Authorization(account.credential), _token);

      final shapeless = Mobile139Driver(
        const CloudAccount(kind: CloudKind.mobile139, credential: _cookie),
        MockClient((_) async => _json({'code': '0', 'data': {}})),
      );
      expect((await shapeless.login()).credential, _cookie);
    });

    test('login without authorization fails before any network call', () async {
      var called = false;
      final driver = Mobile139Driver(
        const CloudAccount(
          kind: CloudKind.mobile139,
          credential: 'Os_SSo_Sid=a; RMKEY=b',
        ),
        MockClient((_) async {
          called = true;
          return _json({});
        }),
      );
      await expectLater(
        driver.login(),
        throwsA(predicate((e) => e.toString().contains('authorization'))),
      );
      expect(called, isFalse);
    });

    test('streamUrl uses getDownloadUrl', () async {
      final client = MockClient((req) async {
        expect(req.url.path, '/hcy/file/getDownloadUrl');
        return _json({
          'code': '0',
          'data': {'cdnUrl': 'https://cdn.example/a.mkv'},
        });
      });
      final driver = Mobile139Driver(
        const CloudAccount(kind: CloudKind.mobile139, credential: _cookie),
        client,
      );
      final stream = await driver.streamUrl(
        const CloudFile(id: 'f2', name: 'a.mkv', isDirectory: false),
      );
      expect(stream.url, 'https://cdn.example/a.mkv');
    });
  });
}
// v0.28.22 shapes appended in main via group below is not possible;
// see panlogin_v2822_test.dart
