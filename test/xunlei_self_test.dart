import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/xunlei_self.dart';

void main() {
  const deviceId = '0123456789abcdef0123456789abcdef';
  const ts = 1700000000000;

  group('md5/sha1 vectors', () {
    test('md5 standard + utf8 + multi-block', () {
      expect(xlMd5Hex(''), 'd41d8cd98f00b204e9800998ecf8427e');
      expect(xlMd5Hex('abc'), '900150983cd24fb0d6963f7d28e17f72');
      expect(xlMd5Hex('1234567890' * 8), '57edf4a22be3c955ac49da2e2107b67a');
      expect(xlMd5Hex('迅雷云盘'), '95e0a6cf7ab08c255ecd647b5f393de5');
    });

    test('sha1 standard', () {
      expect(xlSha1Hex(''), 'da39a3ee5e6b4b0d3255bfef95601890afd80709');
      expect(xlSha1Hex('abc'), 'a9993e364706816aba3e25717850c26c9cd0d89d');
    });

    test('device id + devicesign fixed vectors', () {
      expect(
        xlDeviceIdFor('user@example.com', 'pw'),
        'c6aeb2f8ad35b2c83218d2c244f878af',
      );
      expect(
        xlDeviceSign(deviceId),
        'div101.${deviceId}65a0eb042c2ee98a299fae0c79607fdd',
      );
    });
  });

  group('captcha sign', () {
    test('app profile 10-salt fixed vector', () {
      expect(xlAppProfile.algorithms.length, 10);
      expect(
        xlCaptchaSign(
          profile: xlAppProfile,
          deviceId: deviceId,
          timestampMs: ts,
        ),
        '1.cc950d448d3aeabc80ad961e2062725e',
      );
    });

    test('web profile 9-salt fixed vector', () {
      expect(xlWebProfile.algorithms.length, 9);
      expect(
        xlCaptchaSign(
          profile: xlWebProfile,
          deviceId: deviceId,
          timestampMs: ts,
        ),
        '1.168c04978b090118cbd5423122645cf5',
      );
    });

    test('profile selection by captured client_id', () {
      expect(xlProfileForClientId(xlAppProfile.clientId), xlAppProfile);
      expect(xlProfileForClientId(xlWebProfile.clientId), xlWebProfile);
      // v0.28.32: alt id gets its own profile (clientId must
      // match the token, not the web profile's different id).
      expect(xlProfileForClientId(xlWebAltClientId), xlWebAltProfile);
      expect(xlProfileForClientId('unknown'), isNull);
      expect(xlProfileForClientId(''), isNull);
    });

    test('action strips host and query', () {
      expect(
        xlCaptchaAction('get', 'https://api-pan.xunlei.com/drive/v1/share?x=1'),
        'GET:/drive/v1/share',
      );
      expect(
        xlCaptchaAction('POST', '/drive/v1/share/restore'),
        'POST:/drive/v1/share/restore',
      );
    });

    test('init body: signed meta + username classification', () {
      final body = xlCaptchaInitBody(
        profile: xlWebProfile,
        action: 'GET:/drive/v1/share',
        deviceId: deviceId,
        timestampMs: ts,
        captchaToken: 'old-cap',
        userId: '42',
        username: '13800000000',
      );
      expect(body['action'], 'GET:/drive/v1/share');
      expect(body['captcha_token'], 'old-cap');
      expect(body['client_id'], xlWebProfile.clientId);
      expect(body['device_id'], deviceId);
      expect(body['redirect_uri'], xlCaptchaRedirectUri);
      final meta = body['meta'] as Map<String, String>;
      expect(meta['client_version'], '1.93.10');
      expect(meta['package_name'], 'pan.xunlei.com');
      expect(meta['timestamp'], '$ts');
      expect(meta['captcha_sign'], '1.168c04978b090118cbd5423122645cf5');
      expect(meta['user_id'], '42');
      expect(meta['phone_number'], '13800000000');

      Map<String, String> metaFor(String username) =>
          xlCaptchaInitBody(
                profile: xlAppProfile,
                action: 'POST:/v1/auth/signin/token',
                deviceId: deviceId,
                timestampMs: ts,
                username: username,
              )['meta']
              as Map<String, String>;
      expect(metaFor('a@b.com')['email'], 'a@b.com');
      expect(metaFor('shortname')['username'], 'shortname');
      expect(metaFor('').containsKey('username'), isFalse);
    });

    test('init response parse: ok / verify url / empty', () {
      final ok = xlParseCaptchaInit({
        'captcha_token': 'cap-1',
        'expires_in': 300,
      });
      expect(ok.ok, isTrue);
      expect(ok.token, 'cap-1');
      expect(ok.expiresInSec, 300);

      final verify = xlParseCaptchaInit({
        'captcha_token': '',
        'url': 'https://example.com/verify',
      });
      expect(verify.needsHumanVerify, isTrue);
      expect(verify.ok, isFalse);
      expect(xlParseCaptchaInit({}).ok, isFalse);
    });
  });

  group('headers and auth bodies', () {
    test('guest headers omit Authorization and captcha', () {
      final h = xlPanHeaders(profile: xlWebProfile, deviceId: deviceId);
      expect(h.containsKey('Authorization'), isFalse);
      expect(h.containsKey('X-Captcha-Token'), isFalse);
      expect(h['x-device-id'], deviceId);
      expect(h['x-client-id'], xlWebProfile.clientId);
    });

    test('logged-in headers carry bearer + captcha', () {
      final h = xlPanHeaders(
        profile: xlAppProfile,
        deviceId: deviceId,
        accessToken: 'at-1',
        captchaToken: 'cap-1',
      );
      expect(h['Authorization'], 'Bearer at-1');
      expect(h['X-Captcha-Token'], 'cap-1');
      expect(h['x-client-version'], '8.31.0.9726');
    });

    test('refresh body: web omits secret, app includes', () {
      final web = xlRefreshTokenBody(
        profile: xlWebProfile,
        refreshToken: 'rt-1',
      );
      expect(web['grant_type'], 'refresh_token');
      expect(web.containsKey('client_secret'), isFalse);
      final app = xlRefreshTokenBody(
        profile: xlAppProfile,
        refreshToken: 'rt-1',
      );
      expect(app['client_secret'], xlAppProfile.clientSecret);
      // 捕获 client_id 覆盖 profile。
      final captured = xlRefreshTokenBody(
        profile: xlWebProfile,
        refreshToken: 'rt-1',
        clientId: xlWebAltClientId,
      );
      expect(captured['client_id'], xlWebAltClientId);
    });

    test('signin + core login bodies', () {
      final signin = xlSigninTokenBody(
        profile: xlAppProfile,
        sessionId: 'sess-1',
      );
      expect(signin['provider'], 'access_end_point_token');
      expect(signin['signin_token'], 'sess-1');

      final core = xlCoreLoginBody(
        username: '13800000000',
        password: 'pw',
        deviceId: deviceId,
        creditKey: 'ck-1',
      );
      expect(core['appid'], '40');
      expect(core['isMd5Pwd'], '0');
      expect(core['creditkey'], 'ck-1');
      expect(core['devicesign'], xlDeviceSign(deviceId));
      expect(core['appName'], 'ANDROID-com.xunlei.downloadprovider');
    });

    test('token + core login response parse', () {
      final token = xlParseTokenResp({
        'token_type': 'Bearer',
        'access_token': 'at-2',
        'refresh_token': 'rt-2',
        'expires_in': 7200,
        'sub': '42',
      });
      expect(token.ok, isTrue);
      expect(token.userId, '42');
      expect(token.expiresInSec, 7200);

      final review = xlParseCoreLogin({
        'error': 'review_panel',
        'errorCode': '1007',
        'creditkey': 'ck-2',
        'reviewurl': 'https://example.com/review?x=1',
      });
      expect(review.ok, isFalse);
      expect(review.needsReview, isTrue);
      expect(
        xlReviewUrlWithDevice(review.reviewUrl, 'div101.abc'),
        'https://example.com/review?x=1&deviceid=div101.abc',
      );

      final ok = xlParseCoreLogin({
        'sessionID': 'sess-2',
        'userID': '42',
        'nickName': 'nick',
      });
      expect(ok.ok, isTrue);
      expect(ok.needsReview, isFalse);
    });
  });

  group('share list', () {
    test('query shapes', () {
      final q = xlShareQuery(shareId: 'sid1', passCode: 'ab12');
      expect(q['share_id'], 'sid1');
      expect(q['pass_code'], 'ab12');
      expect(q['pass_code_token'], '');
      expect(q['limit'], '100');
      final d = xlShareDetailQuery(
        shareId: 'sid1',
        parentId: 'dir1',
        passCodeToken: 'pct-1',
        pageToken: 'tok-2',
      );
      expect(d['parent_id'], 'dir1');
      expect(d['pass_code_token'], 'pct-1');
      expect(d['page_token'], 'tok-2');
    });

    test('page parse: entries, direct link, pass_code_token', () {
      final page = xlParseSharePage({
        'share_status': 'OK',
        'title': '电影合集',
        'file_num': '2',
        'pass_code_token': 'pct-9',
        'next_page_token': 'tok-next',
        'files': [
          {
            'id': 'dir1',
            'name': '第一季',
            'kind': 'drive#folder',
            'parent_id': '',
          },
          {
            'id': 'f1',
            'name': 'Movie.mkv',
            'kind': 'drive#file',
            'size': '1610612736',
            'parent_id': 'dir1',
            'web_content_link': 'https://cdn.example/a.mkv',
            'links': {
              'application/octet-stream': {'url': 'https://cdn.example/b'},
            },
            'medias': [
              {
                'link': {'url': 'https://cdn.example/c.mp4'},
              },
            ],
          },
          {'id': 'gone', 'name': 'old.mkv', 'trashed': true},
          {'name': 'no-id.mkv'},
          'junk',
        ],
      });
      expect(page.status, XlShareStatus.ok);
      expect(page.title, '电影合集');
      expect(page.fileNum, 2);
      expect(page.passCodeToken, 'pct-9');
      expect(page.nextPageToken, 'tok-next');
      expect(page.entries.length, 2);
      expect(page.entries[0].isDirectory, isTrue);
      expect(page.entries[1].size, 1610612736);
      expect(page.entries[1].directUrl, 'https://cdn.example/a.mkv');
      expect(page.entries[1].mediaLink, 'https://cdn.example/c.mp4');
    });

    test('pass code statuses are not empty-dir', () {
      for (final s in [
        'PASS_CODE_EMPTY',
        'PASS_CODE_ERROR',
        'PASS_CODE_NEED',
      ]) {
        final page = xlParseSharePage({'share_status': s, 'files': []});
        expect(page.isPassCodeProblem, isTrue, reason: s);
        expect(page.entries, isEmpty);
      }
      expect(
        xlParseSharePage({'share_status': 'PASS_CODE_ERROR'}).status,
        XlShareStatus.passCodeError,
      );
    });

    test('data-wrapped page unwraps', () {
      final page = xlParseSharePage({
        'data': {
          'files': [
            {'id': 'f1', 'name': 'a.mkv', 'kind': 'drive#file'},
          ],
        },
      });
      expect(page.entries.single.id, 'f1');
    });
  });

  group('restore / task / link / cleanup', () {
    test('restore body', () {
      final body = xlRestoreBody(
        shareId: 'sid1',
        passCodeToken: 'pct-1',
        fileIds: ['f1', 'f2'],
        parentId: 'tmpdir',
      );
      expect(body['share_id'], 'sid1');
      expect(body['pass_code_token'], 'pct-1');
      expect(body['parent_id'], 'tmpdir');
      expect(body['ancestor_ids'], isEmpty);
      expect(body['file_ids'], ['f1', 'f2']);
      expect(body['specify_parent_id'], isTrue);
      expect(xlShareRestoreUrl, endsWith('/drive/v1/share/restore'));
    });

    test('restore sync trace_file_ids JSON string', () {
      final r = xlParseRestore({
        'status': 'RESTORE_COMPLETE',
        'params': {
          'trace_file_ids': jsonEncode({'f1': 'new1', 'f2': 'new2'}),
        },
      });
      expect(r.isComplete, isTrue);
      expect(r.restoredIdFor('f1'), 'new1');
      expect(r.restoredIds, containsAll(['new1', 'new2']));
    });

    test('restore async task id + task poll parse', () {
      final r = xlParseRestore({'restore_task_id': 'task-1'});
      expect(r.taskId, 'task-1');
      expect(r.isComplete, isFalse);
      expect(
        xlTaskUri('task-1').toString(),
        'https://api-pan.xunlei.com/drive/v1/tasks/task-1?type=share',
      );

      final running = xlParseTask({
        'progress': 40,
        'phase': 'PHASE_TYPE_RUNNING',
      });
      expect(running.isDone, isFalse);
      expect(running.isFailed, isFalse);

      final done = xlParseTask({
        'progress': 100,
        'params': {
          'trace_file_ids': jsonEncode({'f1': 'new1'}),
        },
      });
      expect(done.isDone, isTrue);
      expect(done.restoredIds, ['new1']);

      final failed = xlParseTask({'phase': 'PHASE_TYPE_ERROR', 'progress': 0});
      expect(failed.isFailed, isTrue);
    });

    test('file detail uri + link preference', () {
      expect(
        xlFileDetailUri('f1').toString(),
        'https://api-pan.xunlei.com/drive/v1/files/f1',
      );
      expect(
        xlFileDetailUri('f1', playUsage: true).query,
        contains('usage=PLAY'),
      );
      final detail = {
        'web_content_link': 'https://cdn.example/a.mkv',
        'medias': [
          {
            'link': {'url': 'https://cdn.example/c.mp4'},
          },
        ],
      };
      expect(xlParseFileLink(detail), 'https://cdn.example/a.mkv');
      expect(
        xlParseFileLink(detail, preferMedia: true),
        'https://cdn.example/c.mp4',
      );
      expect(xlParseFileLink({}), '');
    });

    test('cleanup bodies and uris', () {
      expect(xlBatchDeleteBody(['new1']), {
        'ids': ['new1'],
        'space': '',
      });
      expect(xlBatchDeleteUrl, endsWith('/files:batchDelete'));
      expect(xlBatchTrashUrl, endsWith('/files:batchTrash'));
      expect(xlTrashUri('new1').path, endsWith('/files/new1/trash'));
      expect(xlCreateFolderBody(name: '临时转存')['kind'], 'drive#folder');
    });
  });

  group('error classification', () {
    test('success / empty is none', () {
      expect(xlClassifyError({}).action, XlErrorAction.none);
      expect(
        xlClassifyError({'error': 'success', 'error_code': 0}).action,
        XlErrorAction.none,
      );
      expect(xlIsErrorBody({'error': 'success'}), isFalse);
    });

    test('openlist codes: 9 captcha, 4122/4121/10/16 access', () {
      expect(
        xlClassifyError({'error_code': 9, 'error': 'captcha_expired'}).action,
        XlErrorAction.refreshCaptcha,
      );
      for (final code in [4122, 4121, 10, 16]) {
        expect(
          xlClassifyError({'error_code': code, 'error': 'x'}).action,
          XlErrorAction.refreshAccessToken,
          reason: '$code',
        );
      }
    });

    test('yunx shapes: captcha_invalid / 401 / unauthenticated', () {
      expect(
        xlClassifyError({'error': 'captcha_invalid'}).action,
        XlErrorAction.refreshCaptcha,
      );
      expect(
        xlClassifyError({'error': 'unauthenticated'}, httpStatus: 401).action,
        XlErrorAction.refreshAccessToken,
      );
      expect(
        xlClassifyError({}, httpStatus: 401).action,
        XlErrorAction.refreshAccessToken,
      );
    });

    test('human verify: review_panel and captcha url', () {
      expect(
        xlClassifyError({'error': 'review_panel', 'errorCode': '1007'}).action,
        XlErrorAction.humanVerify,
      );
      expect(
        xlClassifyError({
          'error': 'captcha_required',
          'url': 'https://example.com/verify',
        }).action,
        XlErrorAction.humanVerify,
      );
    });

    test('pass code and client_id mismatch', () {
      expect(
        xlClassifyError({'share_status': 'PASS_CODE_ERROR'}).action,
        XlErrorAction.passCode,
      );
      expect(
        xlClassifyError({
          'error': 'captcha_invalid',
          'error_details': [
            {'detail': 'client_id not match'},
          ],
        }).action,
        XlErrorAction.fatal,
      );
    });

    test('fatal fallback keeps description', () {
      final info = xlClassifyError({
        'error': 'bad_request',
        'error_description': '参数错误',
      }, httpStatus: 400);
      expect(info.action, XlErrorAction.fatal);
      expect(info.messageZh, contains('参数错误'));
    });
  });
}
