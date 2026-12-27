import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/cloud_sms.dart';

void main() {
  group('xunlei credential parsing', () {
    test('normalized JSON round-trips', () {
      const cred = XunleiCredential(
        accessToken: 'at-1',
        refreshToken: 'rt-1',
        captchaToken: 'cap-1',
        deviceId: 'dev-1',
        clientId: 'cid-1',
        userId: '42',
        cookie: 'sessionid=s1',
      );
      final back = parseXunleiCredential(cred.encode());
      expect(back.accessToken, 'at-1');
      expect(back.refreshToken, 'rt-1');
      expect(back.captchaToken, 'cap-1');
      expect(back.deviceId, 'dev-1');
      expect(back.clientId, 'cid-1');
      expect(back.userId, '42');
      expect(back.cookie, 'sessionid=s1');
      expect(back.canCallApi, isTrue);
      expect(back.canRefresh, isTrue);
    });

    test('web localStorage bundle {credentials, captcha, deviceid}', () {
      final cred = parseXunleiCredential(
        jsonEncode({
          'credentials': {
            'access_token': 'at-2',
            'refresh_token': 'rt-2',
            'token_type': 'Bearer',
          },
          'captcha': {'token': 'cap-2'},
          'deviceid': '0123456789abcdef0123456789abcdef',
          'client_id': 'cid-2',
        }),
      );
      expect(cred.accessToken, 'at-2');
      expect(cred.refreshToken, 'rt-2');
      expect(cred.captchaToken, 'cap-2');
      expect(cred.deviceId, '0123456789abcdef0123456789abcdef');
      expect(cred.clientId, 'cid-2');
    });

    test('cookie with authorization field yields access token', () {
      final cred = parseXunleiCredential(
        'sessionid=abc; userid=12345; '
        'authorization=Bearer%20eyJhbGciOiJIUzI1NiJ9.payload.sig; other=x',
      );
      expect(cred.accessToken, 'eyJhbGciOiJIUzI1NiJ9.payload.sig');
      expect(cred.userId, '12345');
      expect(cred.cookie, contains('sessionid=abc'));
      expect(cred.canCallApi, isTrue);
    });

    test('cookie with only sessionid cannot call the API', () {
      final cred = parseXunleiCredential('sessionid=abc; userid=12345');
      expect(cred.canCallApi, isFalse);
      expect(cred.canRefresh, isFalse);
      expect(cred.userId, '12345');
    });

    test('Authorization + Cookie header lines', () {
      final cred = parseXunleiCredential(
        'Authorization: Bearer at-3\nCookie: sessionid=s3; userid=7',
      );
      expect(cred.accessToken, 'at-3');
      expect(cred.userId, '7');
      expect(cred.cookie, contains('sessionid=s3'));
    });

    test('bare tokens: JWT is access, opaque is refresh', () {
      expect(
        parseXunleiCredential('eyJhbGciOiJIUzI1NiJ9.x.y').accessToken,
        'eyJhbGciOiJIUzI1NiJ9.x.y',
      );
      final opaque = parseXunleiCredential('opaque-refresh-token-value');
      expect(opaque.refreshToken, 'opaque-refresh-token-value');
      expect(opaque.canRefresh, isFalse); // no client_id
    });

    test('garbage parses to empty credential', () {
      expect(parseXunleiCredential('').canCallApi, isFalse);
      expect(
        parseXunleiCredential('not a credential at all').canCallApi,
        isFalse,
      );
    });

    test('cookie field extraction is case/quote tolerant', () {
      final fields = parseXunleiCookieFields(
        'SessionID="s9"; USERID=99; x-captcha-token=cap9',
      );
      expect(fields['session_id'], 's9');
      expect(fields['user_id'], '99');
      expect(fields['captcha_token'], 'cap9');
    });
  });

  group('xunlei file page parsing', () {
    test('folders, files, string size, trashed, next token', () {
      final page = parseXunleiFilePage({
        'files': [
          {'id': 'dir1', 'name': '电影', 'kind': 'drive#folder', 'parent_id': ''},
          {
            'id': 'f1',
            'name': 'Movie.2026.mkv',
            'kind': 'drive#file',
            'size': '1610612736',
            'parent_id': 'dir1',
          },
          {
            'id': 'f2',
            'name': 'Movie.2026.zh.srt',
            'kind': 'drive#file',
            'size': 12345,
            'parent_id': 'dir1',
          },
          {
            'id': 'gone',
            'name': 'old.mkv',
            'kind': 'drive#file',
            'trashed': true,
          },
          {'name': 'no-id.mkv', 'kind': 'drive#file'},
          'junk',
        ],
        'next_page_token': 'tok-2',
      });
      expect(page.nextPageToken, 'tok-2');
      expect(page.files.length, 3);
      expect(page.files[0].isDirectory, isTrue);
      expect(page.files[1].isVideo, isTrue);
      expect(page.files[1].size, 1610612736);
      expect(page.files[2].isSubtitle, isTrue);
    });

    test('empty / drifted shapes do not throw', () {
      expect(parseXunleiFilePage({}).files, isEmpty);
      expect(parseXunleiFilePage({'files': 'nope'}).nextPageToken, '');
    });
  });

  group('xunlei stream url parsing', () {
    test('prefers web_content_link', () {
      expect(
        parseXunleiStreamUrl({
          'web_content_link': 'https://cdn.example/a.mkv',
          'links': {
            'application/octet-stream': {'url': 'https://cdn.example/b'},
          },
        }),
        'https://cdn.example/a.mkv',
      );
    });

    test('falls back to octet-stream link, then any link', () {
      expect(
        parseXunleiStreamUrl({
          'links': {
            'application/octet-stream': {'url': 'https://cdn.example/b'},
          },
        }),
        'https://cdn.example/b',
      );
      expect(
        parseXunleiStreamUrl({
          'links': {
            'video/mp4': {'url': 'https://cdn.example/c.mp4'},
          },
        }),
        'https://cdn.example/c.mp4',
      );
      expect(parseXunleiStreamUrl({}), '');
    });
  });

  group('xunlei errors', () {
    test('captcha_required maps to readable re-login message', () {
      final j = {'error': 'captcha_required', 'error_description': 'verify'};
      expect(xunleiNeedsCaptcha(j), isTrue);
      expect(xunleiErrorMessage(j, 400, '读取目录'), contains('人机验证'));
    });

    test('401 maps to expired message with detail', () {
      expect(
        xunleiErrorMessage({'error_description': 'token expired'}, 401, '搜索'),
        contains('已过期'),
      );
    });
  });

  group('xunlei wiring', () {
    test('kind metadata and driver factory', () {
      expect(CloudKind.xunlei.label, '迅雷云盘');
      expect(CloudKind.xunlei.loginHint, contains('pan.xunlei.com'));
      final driver = CloudDriver.of(
        const CloudAccount(kind: CloudKind.xunlei, credential: '{}'),
      );
      expect(driver, isA<XunleiDriver>());
      expect(driver.rootId, '');
    });

    test('official page config: url, cookies, js extract, no markers', () {
      expect(CloudKind.xunlei.loginMode, CloudLoginMode.officialPage);
      expect(CloudKind.xunlei.officialLoginUrl, 'https://pan.xunlei.com/');
      expect(CloudKind.xunlei.cookieUrls, contains('https://pan.xunlei.com/'));
      expect(CloudKind.xunlei.successCookieMarkers, isEmpty);
      expect(CloudKind.xunlei.jsExtract, contains('credentials_'));
      expect(CloudKind.xunlei.jsExtract, contains('captcha_'));
    });

    test('accountFromWebResult merges js credential + cookie', () {
      final account = accountFromWebResult(
        CloudKind.xunlei,
        CloudWebLoginResult(
          cookie: 'sessionid=s1; userid=5',
          jsValue: jsonEncode({
            'access_token': 'at-web',
            'refresh_token': 'rt-web',
            'captcha_token': 'cap-web',
            'device_id': 'dev-web',
            'client_id': 'cid-web',
          }),
        ),
      );
      final cred = parseXunleiCredential(account.credential);
      expect(cred.accessToken, 'at-web');
      expect(cred.captchaToken, 'cap-web');
      expect(cred.cookie, contains('sessionid=s1'));
    });

    test('accountFromWebResult rejects half-finished login', () {
      expect(
        () => accountFromWebResult(
          CloudKind.xunlei,
          const CloudWebLoginResult(cookie: 'sessionid=s1', jsValue: ''),
        ),
        throwsException,
      );
    });

    test('account JSON round-trips xunlei kind, export hides credential', () {
      const account = CloudAccount(
        kind: CloudKind.xunlei,
        credential: '{"access_token":"secret-at"}',
      );
      expect(jsonEncode(account.toJson()).contains('secret-at'), isFalse);
      final back = CloudAccount.fromJson(
        account.toJson(includeCredential: true),
      );
      expect(back.kind, CloudKind.xunlei);
    });
  });
}
