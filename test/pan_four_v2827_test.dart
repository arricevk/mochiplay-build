import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/cloud_sms.dart';
import 'package:mochiplay/services/pan_config_sync.dart';
import 'package:mochiplay/services/pan_share.dart';

http.Response _json(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json'},
);

void main() {
  tearDown(PanConfigSync.resetForTest);

  group('阿里 v0.28.27', () {
    test('login 空 refresh_token 不覆盖旧凭据，轮换值回写', () async {
      var rotated = '';
      final client = MockClient((req) async {
        if (req.url.path.contains('account/token')) {
          return _json({
            'access_token': 'access-1',
            'refresh_token': rotated,
            'nick_name': '',
          });
        }
        return _json({'default_drive_id': 'drive-1'});
      });
      final driver = AliyunDriver(
        const CloudAccount(kind: CloudKind.aliyun, credential: 'refresh-old'),
        client,
      );
      final kept = await driver.login();
      expect(kept.credential, 'refresh-old');
      rotated = 'refresh-new';
      final updated = await driver.login();
      expect(updated.credential, 'refresh-new');
    });

    test('access 过期 401 刷新重试，PanResolveResult 带回轮换账号', () async {
      var listCalls = 0;
      final client = MockClient((req) async {
        final path = req.url.path;
        if (path.contains('get_share_token')) {
          return _json({'share_token': 'share-tok'});
        }
        if (path.contains('list_by_share')) {
          listCalls++;
          if (listCalls == 1) {
            return _json({'code': 'AccessTokenExpired'}, 401);
          }
          return _json({
            'items': [
              {
                'file_id': 'f1',
                'name': 'movie.mp4',
                'type': 'file',
                'size': 100,
              },
            ],
          });
        }
        if (path.contains('account/token')) {
          return _json({
            'access_token': 'access-fresh',
            'refresh_token': 'refresh-rotated',
          });
        }
        if (path.contains('getDriveInfo')) {
          return _json({'default_drive_id': 'drive-1'});
        }
        if (path.contains('get_share_link_download_url')) {
          return _json({'download_url': 'https://cdn.example/movie.mp4'});
        }
        return _json({}, 404);
      });
      final result = await PanShare.resolve(
        const PanShareInfo(
          driveId: 'aliyun',
          shareId: 'share1',
          url: 'https://www.alipan.com/s/share1',
        ),
        accounts: const [
          CloudAccount(
            kind: CloudKind.aliyun,
            credential: 'refresh-old',
            extra: {'accessToken': 'access-stale', 'driveId': 'drive-1'},
          ),
        ],
        client: client,
      );
      expect(result.isReady, isTrue);
      expect(result.account?.credential, 'refresh-rotated');
      expect(result.account?.extra['accessToken'], 'access-fresh');
      expect(listCalls, 2);
    });

    test('isPanAuthError 补阿里/token', () {
      expect(PanConfigSync.isPanAuthError('阿里云盘 token 已过期'), isTrue);
      expect(
        PanConfigSync.isPanAuthError('aliyun refresh_token invalid'),
        isTrue,
      );
      expect(PanConfigSync.isPanAuthError('[alipan](auth) 未配置'), isTrue);
      expect(PanConfigSync.authDriveId('阿里 token 失效'), 'aliyun');
    });
  });

  group('139 v0.28.27', () {
    const token = 'pc:13800000000:tok123';
    test('normalize 去 %3A 去重复，单段 authorization', () {
      final normalized = normalizeMobile139Credential(
        'ud_id=a; authorization=Basic%20pc%3A13800000000%3Atok123; '
        'other=1; AUTHORIZATION=Basic%20pc%3A13800000000%3Aold; ud_id=b',
      );
      expect(normalized, 'ud_id=a; authorization=Basic%20$token; other=1');
      expect(
        'authorization='.allMatches(normalized.toLowerCase()),
        hasLength(1),
      );
      expect(normalized, isNot(contains('%3A')));
    });

    test('同步按 key 分形态 (v0.28.29)', () {
      PanConfigSync.update([
        const CloudAccount(
          kind: CloudKind.mobile139,
          credential:
              'Os_SSo_Sid=x; authorization=Basic%20pc%3A13800000000%3Atok123; '
              'RMKEY=y',
        ),
      ]);
      final map = PanConfigSync.preferenceMap();
      // Wex_139_cookie: bare Basic value, literal space, no prefix.
      expect(map['Wex_139_cookie'], 'Basic $token;');
      // Wex_ydyun_cookie: complete cookie, literal space.
      expect(
        map['Wex_ydyun_cookie'],
        'Os_SSo_Sid=x; authorization=Basic $token; RMKEY=y',
      );
      // 139_cookie / bare drive key: single %20 segment.
      expect(map['139_cookie'], 'authorization=Basic%20$token');
      expect(map['mobile139'], 'authorization=Basic%20$token');
      expect(
        PanConfigSync.bareCredential('mobile139'),
        'authorization=Basic%20$token',
      );
      expect(
        PanConfigSync.normalizeCredential(
          'mobile139',
          'a=1; authorization=Basic $token; b=2',
        ),
        'authorization=Basic%20$token',
      );
    });

    test('selfCheck 含 139，isPanAuthError 补 139/移动', () {
      PanConfigSync.setForTest({'mobile139': 'authorization=Basic%20$token'});
      final report = PanConfigSync.selfCheckReport();
      expect(report, contains('凭据 mobile139'));
      expect(report, contains('authorization:len='));
      expect(report, contains('.139cookie'));
      expect(report, isNot(contains('tok123')));
      expect(PanConfigSync.isPanAuthError('139 Cookie 已失效'), isTrue);
      expect(PanConfigSync.isPanAuthError('请先登录移动云盘'), isTrue);
      expect(PanConfigSync.authDriveId('移动云盘未登录'), 'mobile139');
    });

    test('宿主 resolveShare 走 AES 信封（v0.28.30 已接通）', () async {
      final driver = Mobile139Driver(
        const CloudAccount(
          kind: CloudKind.mobile139,
          credential: 'authorization=Basic%20$token',
        ),
        MockClient((_) async => _json({})),
      );
      await expectLater(
        driver.resolveShare('link1', 'ab12'),
        throwsA(
          predicate(
            (e) =>
                e.toString().contains('分享列目录失败') &&
                e.toString().contains('code=') &&
                !e.toString().contains('尚未接通'),
          ),
        ),
      );
    });
  });

  group('天翼 v0.28.27', () {
    test('捕获双段、cookieUrls cloud 最后、warnings 分段', () {
      expect(CloudKind.tianyi.autoReturnCookieMarkers, [
        'COOKIE_LOGIN_USER',
        'SSON',
      ]);
      final urls = CloudKind.tianyi.cookieUrls;
      expect(urls.last, contains('cloud.189.cn'));
      expect(
        urls.indexOf('https://cloud.189.cn/'),
        greaterThan(urls.indexOf('https://189.cn/')),
      );
      expect(
        PanConfigSync.credentialWarnings('tianyi', 'COOKIE_LOGIN_USER=a'),
        hasLength(1),
      );
      expect(
        PanConfigSync.credentialWarnings('tianyi', 'COOKIE_LOGIN_USER=a'),
        contains(contains('SSON')),
      );
      expect(
        PanConfigSync.credentialWarnings('tianyi', 'SSON=b'),
        contains(contains('COOKIE_LOGIN_USER')),
      );
      expect(
        PanConfigSync.credentialWarnings(
          'tianyi',
          'COOKIE_LOGIN_USER=a; SSON=b',
        ),
        isEmpty,
      );
      expect(PanConfigSync.isPanAuthError('天翼 Cookie 未配置'), isTrue);
    });

    test('resolveShare: getShareInfoByCodeV2→listShareDir→VLC 直链', () async {
      final seen = <String>[];
      String? sessionKey;
      final client = MockClient((req) async {
        seen.add(req.url.path);
        sessionKey = req.headers['SessionKey'] ?? sessionKey;
        if (req.url.path.contains('getShareInfoByCodeV2')) {
          expect(req.url.queryParameters['key'], 'TyCode1');
          expect(req.url.queryParameters['accessCode'], 'ab12');
          return _json({
            'res_code': 0,
            'shareId': 777,
            'fileId': 'root1',
            'fileName': 'folder',
            'isFolder': true,
          });
        }
        if (req.url.path.contains('listShareDir')) {
          expect(req.url.queryParameters['shareId'], '777');
          return _json({
            'res_code': 0,
            'fileListAO': {
              'folderList': [],
              'fileList': [
                {'id': 'v1', 'name': 'movie.mkv', 'size': 500},
                {'id': 'v2', 'name': 'small.mp4', 'size': 10},
              ],
            },
          });
        }
        if (req.url.path.contains('getNewVlcVideoPlayUrl')) {
          expect(req.url.queryParameters['fileId'], 'v1');
          return _json({
            'res_code': 0,
            'normal': {'url': 'https://cdn.example/movie.mkv'},
          });
        }
        return _json({}, 404);
      });
      final driver = TianyiDriver(
        const CloudAccount(
          kind: CloudKind.tianyi,
          credential: 'COOKIE_LOGIN_USER=session-key-1; SSON=sso-1',
        ),
        client,
      );
      final stream = await driver.resolveShare('TyCode1', 'ab12');
      expect(stream.url, 'https://cdn.example/movie.mkv');
      expect(sessionKey, 'session-key-1');
      expect(seen, hasLength(3));
    });
  });

  group('123 v0.28.27', () {
    test('同步取 extra token 非手机号', () {
      PanConfigSync.update([
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '13800000000',
          password: 'pw',
          extra: {'token': 'eyJtoken123'},
        ),
      ]);
      expect(PanConfigSync.preferenceMap()['Wex_123_Login'], 'eyJtoken123');
      PanConfigSync.update([
        const CloudAccount(kind: CloudKind.pan123, credential: '13800000000'),
      ]);
      expect(
        PanConfigSync.preferenceMap().containsKey('Wex_123_Login'),
        isFalse,
      );
      expect(PanConfigSync.isPanAuthError('123 token 已过期'), isTrue);
      expect(PanConfigSync.isPanAuthError('请先登录123云盘'), isTrue);
    });

    test('业务 code 透传', () async {
      final driver = Pan123Driver(
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '13800000000',
          extra: {'token': 'eyJtoken123'},
        ),
        MockClient(
          (_) async => _json({'code': 5102, 'message': '提取码错误', 'data': null}),
        ),
      );
      await expectLater(
        driver.resolveShare('share1', 'wrong'),
        throwsA(
          predicate(
            (e) =>
                e.toString().contains('code 5102') &&
                e.toString().contains('提取码错误'),
          ),
        ),
      );
    });

    test('token 过期重登重试', () async {
      var listCalls = 0;
      final client = MockClient((req) async {
        if (req.url.path.contains('sign_in')) {
          return _json({
            'code': 0,
            'data': {'token': 'eyJfresh'},
          });
        }
        // v0.28.28: re-login confirms via user/info, not list.
        if (req.url.path.contains('user/info')) {
          return _json({
            'code': 0,
            'data': {'uid': 1},
          });
        }
        listCalls++;
        if (listCalls == 1) {
          return _json({'code': 401, 'message': 'token已过期', 'data': null});
        }
        return _json({
          'code': 0,
          'data': {'InfoList': []},
        });
      });
      final driver = Pan123Driver(
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '13800000000',
          password: 'pw',
          extra: {'token': 'eyJstale'},
        ),
        client,
      );
      expect(await driver.list('0'), isEmpty);
      expect(driver.account.extra['token'], 'eyJfresh');
      expect(listCalls, 2);
    });

    test('share/get 参数对齐 + redirect_url + 302 最后一跳', () async {
      Uri? shareGet;
      final client = MockClient((req) async {
        if (req.url.path.contains('share/get')) {
          shareGet = req.url;
          return _json({
            'code': 0,
            'data': {
              'InfoList': [
                {
                  'FileId': 42,
                  'FileName': 'movie.mp4',
                  'Type': 0,
                  'Size': 100,
                  'Etag': 'etag1',
                  'S3KeyFlag': 's3flag',
                },
              ],
            },
          });
        }
        if (req.url.path.contains('share/download/info')) {
          return _json({
            'code': 0,
            'data': {
              'DownloadUrl': 'https://www.123pan.com/redirector',
              'redirect_url': 'https://download.123pan.com/jump',
            },
          });
        }
        if (req.url.host == 'download.123pan.com') {
          return http.Response(
            '',
            302,
            headers: {'location': 'https://cdn.example/final.mp4'},
          );
        }
        return _json({}, 404);
      });
      final driver = Pan123Driver(
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '',
          extra: {'token': 'eyJtoken123'},
        ),
        client,
      );
      final stream = await driver.resolveShare('share1', 'ab12');
      expect(stream.url, 'https://cdn.example/final.mp4');
      final q = shareGet!.queryParameters;
      expect(q['shareKey'], 'share1');
      expect(q['SharePwd'], 'ab12');
      expect(q['parentFileId'], '0'); // v0.28.30 lowercase-p
      expect(q['event'], 'homeListFile');
      expect(q['operateType'], '1');
      expect(q['inDirectSpace'], 'false');
    });
  });

  group('原生文件通道四盘', () {
    test('Dart 表 + Kotlin/Java 镜像含阿里/139/189/123', () {
      for (final drive in ['aliyun', 'mobile139', 'tianyi', 'pan123']) {
        expect(PanConfigSync.wexFileNames[drive], isNotEmpty);
        expect(PanConfigSync.cloudDriveKeys[drive], isNotEmpty);
        expect(PanConfigSync.tvboxSiteFiles[drive], isNotEmpty);
      }
      for (final drive in ['mobile139', 'tianyi', 'pan123']) {
        expect(PanConfigSync.pizazzFiles[drive], isNotEmpty);
      }
      final kotlin = File(
        'android/app/src/main/kotlin/com/zephyr/mochiplay/SpiderJarEngine.kt',
      ).readAsStringSync();
      final java = File(
        'android/app/src/main/java/com/zephyr/mochiplay/fix/SpiderNativeFix.java',
      ).readAsStringSync();
      for (final marker in [
        '.alitoken',
        '.139cookie',
        '.189cookie',
        '.123cookie',
        'aliyunToken',
        '139Cookie',
        '189Cookie',
        '123Cookie',
        'aliyun_token.txt',
        '139_cookie.txt',
        '189_cookie.txt',
        '123_cookie.txt',
      ]) {
        expect(kotlin, contains(marker), reason: 'Kotlin missing $marker');
        expect(java, contains(marker), reason: 'Java missing $marker');
      }
    });
  });
}
