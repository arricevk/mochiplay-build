import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/pages/cloud_page.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/cloud_sms.dart';
import 'package:mochiplay/services/pan_share.dart';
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
  group('v0.22 kinds', () {
    test('labels, hints, login config for uc/bilibili/guangya', () {
      expect(CloudKind.uc.label, 'UC 网盘');
      expect(CloudKind.bilibili.label, '哔哩哔哩');
      expect(CloudKind.guangya.label, '光鸭云盘');
      for (final kind in [CloudKind.uc, CloudKind.bilibili]) {
        expect(kind.loginMode, CloudLoginMode.officialPage, reason: kind.name);
        expect(kind.loginHint, isNotEmpty, reason: kind.name);
        expect(kind.loginModeNote, isNotEmpty, reason: kind.name);
        expect(kind.cookieUrls, isNotEmpty, reason: kind.name);
        expect(
          CloudDriver.of(CloudAccount(kind: kind, credential: 'x')),
          isNotNull,
        );
      }
      expect(CloudKind.uc.successCookieMarkers, ['__puus']);
      expect(CloudKind.bilibili.successCookieMarkers, ['SESSDATA']);
      // v0.28.28: guangya is SMS direct (no web login page).
      expect(CloudKind.guangya.loginMode, CloudLoginMode.smsDirect);
      expect(CloudKind.guangya.cookieUrls, isNotEmpty);
      expect(CloudKind.guangya.successCookieMarkers, isEmpty);
      expect(CloudKind.guangya.jsExtract, contains('access_token'));
      expect(CloudKind.guangya.loginHint, contains('实验性'));
    });

    test('account JSON round-trips new kinds without leaking by default', () {
      for (final kind in [
        CloudKind.uc,
        CloudKind.bilibili,
        CloudKind.guangya,
      ]) {
        final account = CloudAccount(kind: kind, credential: 'secret-value');
        expect(jsonEncode(account.toJson()).contains('secret'), isFalse);
        final back = CloudAccount.fromJson(
          account.toJson(includeCredential: true),
        );
        expect(back.kind, kind);
      }
    });
  });

  group('UC driver', () {
    test('login/list/search/stream via pc-api host', () async {
      final seen = <String>[];
      final client = MockClient((req) async {
        seen.add('${req.method} ${req.url.host}${req.url.path}');
        expect(req.headers['cookie'], contains('__puus='));
        if (req.url.path.endsWith('/config')) {
          return _json({
            'status': 200,
            'data': {'nickname': 'uc-user'},
          });
        }
        if (req.url.path.endsWith('/file/sort')) {
          return _json({
            'status': 200,
            'data': {
              'list': [
                {'fid': 'd1', 'file_name': '电影', 'dir': true, 'file_type': 0},
                {
                  'fid': 'f1',
                  'file_name': 'a.mkv',
                  'dir': false,
                  'file_type': 1,
                  'size': 1024,
                },
              ],
            },
          });
        }
        if (req.url.path.endsWith('/file/search')) {
          return _json({
            'status': 200,
            'data': {
              'list': [
                {'fid': 'f1', 'file_name': 'a.mkv', 'file_type': 1},
              ],
            },
          });
        }
        if (req.url.path.endsWith('/file/download')) {
          return _json({
            'status': 200,
            'data': [
              {'download_url': 'https://dl.example/a.mkv'},
            ],
          });
        }
        return _json({'status': 404}, 404);
      });
      final driver = UcDriver(
        const CloudAccount(kind: CloudKind.uc, credential: '__puus=abc'),
        client,
      );
      final account = await driver.login();
      expect(account.displayName, 'uc-user');
      final files = await driver.list(driver.rootId);
      expect(files, hasLength(2));
      expect(files.first.isDirectory, isTrue);
      expect(files.last.isVideo, isTrue);
      expect(await driver.search('a'), hasLength(1));
      final stream = await driver.streamUrl(files.last);
      expect(stream.url, 'https://dl.example/a.mkv');
      expect(seen.every((s) => s.contains('pc-api.uc.cn')), isTrue);
    });

    test('falls back to drive.uc.cn and errors readably when dead', () async {
      final client = MockClient((req) async {
        if (req.url.host == 'pc-api.uc.cn') {
          return _json({'message': 'gone'}, 502);
        }
        return _json({
          'status': 200,
          'data': {'nickname': 'n'},
        });
      });
      final driver = UcDriver(
        const CloudAccount(kind: CloudKind.uc, credential: '__puus=abc'),
        client,
      );
      expect((await driver.login()).displayName, 'n');

      final dead = UcDriver(
        const CloudAccount(kind: CloudKind.uc, credential: '__puus=bad'),
        MockClient((_) async => _json({'message': 'require login'}, 401)),
      );
      await expectLater(
        dead.login(),
        throwsA(predicate((e) => e.toString().contains('Cookie 无效或已过期'))),
      );
    });

    test('web result accepts __pus session, rejects no session', () {
      final ok = accountFromWebResult(
        CloudKind.uc,
        const CloudWebLoginResult(cookie: '__pus=xyz; other=1'),
      );
      expect(ok.credential, contains('__pus='));
      expect(
        () => accountFromWebResult(
          CloudKind.uc,
          const CloudWebLoginResult(cookie: 'other=1'),
        ),
        throwsA(predicate((e) => e.toString().contains('还没登录成功'))),
      );
    });
  });

  group('Bilibili', () {
    test('md5 + wbi signing vectors', () {
      expect(md5Hex(''), 'd41d8cd98f00b204e9800998ecf8427e');
      expect(md5Hex('abc'), '900150983cd24fb0d6963f7d28e17f72');
      final mixin = biliMixinKey(
        '7cd084941338484aae1ad9425b84077c',
        '4932caff0ff746eab6f01bf08b70ac45',
      );
      expect(mixin, hasLength(32));
      final signed = biliWbiSign(
        {'bvid': 'BV1xx411c7mD'},
        mixin,
        wts: 1700000000,
      );
      expect(signed['wts'], '1700000000');
      expect(signed['w_rid'], md5Hex('bvid=BV1xx411c7mD&wts=1700000000$mixin'));
    });

    test('parsers: history/fav/search/playurl', () {
      final history = parseBiliHistory({
        'data': {
          'list': [
            {
              'title': '视频一',
              'history': {
                'bvid': 'BV1aa411c7mD',
                'cid': 123,
                'business': 'archive',
              },
            },
            {
              'title': '番剧',
              'history': {'bvid': '', 'business': 'pgc'},
            },
          ],
        },
      });
      expect(history, hasLength(1));
      expect(history.single.id, 'BV1aa411c7mD:123');

      final folders = parseBiliFavFolders({
        'data': {
          'list': [
            {'id': 42, 'title': '默认收藏夹', 'media_count': 3},
          ],
        },
      });
      expect(folders.single.id, 'fav:42');
      expect(folders.single.isDirectory, isTrue);

      final resources = parseBiliFavResources({
        'data': {
          'medias': [
            {'title': '收藏视频', 'bvid': 'BV1bb411c7mD'},
            {'title': '旧视频', 'id': 170001},
          ],
        },
      });
      expect(resources.map((f) => f.id), ['BV1bb411c7mD', 'av170001']);

      final search = parseBiliSearchResults({
        'data': {
          'result': [
            {'bvid': 'BV1cc411c7mD', 'title': '标题<em class="keyword">关键词</em>'},
          ],
        },
      });
      expect(search.single.name, '标题关键词');

      expect(
        parseBiliPlayUrl({
          'data': {
            'durl': [
              {'url': 'https://cdn.example/v.mp4'},
            ],
          },
        }),
        'https://cdn.example/v.mp4',
      );
      expect(
        parseBiliPlayUrl({
          'data': {'dash': {}},
        }),
        '',
      );
    });

    test('login/root/fav/history/search/stream flow', () async {
      final client = MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/nav')) {
          return _json({
            'code': 0,
            'data': {
              'isLogin': true,
              'uname': 'bili-user',
              'mid': 999,
              'wbi_img': {
                'img_url': 'https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png',
                'sub_url': 'https://i0.hdslb.com/bfs/wbi/4932caff0ff746eab6f01bf08b70ac45.png',
              },
            },
          });
        }
        if (path.endsWith('/fav/folder/created/list-all')) {
          expect(req.url.queryParameters['up_mid'], '999');
          return _json({
            'code': 0,
            'data': {
              'list': [
                {'id': 42, 'title': '默认收藏夹', 'media_count': 1},
              ],
            },
          });
        }
        if (path.endsWith('/fav/resource/list')) {
          return _json({
            'code': 0,
            'data': {
              'medias': [
                {'title': '收藏视频', 'bvid': 'BV1bb411c7mD'},
              ],
            },
          });
        }
        if (path.endsWith('/history/cursor')) {
          return _json({
            'code': 0,
            'data': {
              'list': [
                {
                  'title': '历史视频',
                  'history': {'bvid': 'BV1aa411c7mD', 'cid': 7},
                },
              ],
            },
          });
        }
        if (path.endsWith('/wbi/search/type')) {
          expect(req.url.queryParameters['w_rid'], isNotEmpty);
          return _json({
            'code': 0,
            'data': {
              'result': [
                {'bvid': 'BV1cc411c7mD', 'title': '搜索结果'},
              ],
            },
          });
        }
        if (path.endsWith('/view')) {
          return _json({
            'code': 0,
            'data': {'cid': 555},
          });
        }
        if (path.endsWith('/wbi/playurl')) {
          expect(req.url.queryParameters['cid'], '555');
          expect(req.url.queryParameters['fnval'], '1');
          return _json({
            'code': 0,
            'data': {
              'durl': [
                {'url': 'https://cdn.example/play.mp4'},
              ],
            },
          });
        }
        return _json({'code': -404, 'message': 'not found'}, 404);
      });
      final driver = BilibiliDriver(
        const CloudAccount(
          kind: CloudKind.bilibili,
          credential: 'SESSDATA=abc; DedeUserID=999',
        ),
        client,
      );
      final account = await driver.login();
      expect(account.displayName, 'bili-user');
      expect(account.extra['mid'], '999');

      final root = await driver.list(driver.rootId);
      expect(root.map((f) => f.name), ['我的收藏夹', '历史记录']);
      final folders = await driver.list('fav');
      expect(folders.single.id, 'fav:42');
      final favVideos = await driver.list('fav:42');
      expect(favVideos.single.name, '收藏视频');
      final history = await driver.list('history');
      expect(history.single.id, 'BV1aa411c7mD:7');
      final hits = await driver.search('关键词');
      expect(hits.single.id, 'BV1cc411c7mD');
      final bvHits = await driver.search('BV1dd411c7mD');
      expect(bvHits.single.id, 'BV1dd411c7mD');

      final stream = await driver.streamUrl(favVideos.single);
      expect(stream.url, 'https://cdn.example/play.mp4');
      expect(stream.headers['Referer'], 'https://www.bilibili.com/');
    });

    test('logged-out cookie fails readably', () async {
      final driver = BilibiliDriver(
        const CloudAccount(
          kind: CloudKind.bilibili,
          credential: 'SESSDATA=bad',
        ),
        MockClient(
          (_) async => _json({
            'code': 0,
            'data': {'isLogin': false},
          }),
        ),
      );
      await expectLater(
        driver.login(),
        throwsA(predicate((e) => e.toString().contains('SESSDATA'))),
      );
    });
  });

  group('Guangya (experimental)', () {
    test('credential parsing: JSON / bare token / cookie', () {
      final fromJson = parseGuangyaCredential(
        '{"access_token":"a","refresh_token":"r","client_id":"c"}',
      );
      expect(fromJson.accessToken, 'a');
      expect(fromJson.canRefresh, isTrue);

      final long = 'x' * 120;
      expect(parseGuangyaCredential(long).accessToken, long);
      expect(
        parseGuangyaCredential('short-refresh').refreshToken,
        'short-refresh',
      );

      final fromCookie = parseGuangyaCredential('access_token=tok123; other=1');
      expect(fromCookie.accessToken, 'tok123');
      expect(fromCookie.cookie, contains('other=1'));
    });

    test('file page parsers: web + biz shapes', () {
      final web = parseGuangyaFilePage({
        'code': 0,
        'data': {
          'total': 2,
          'fileList': [
            {'fileId': 'd1', 'name': '电影', 'resType': 2},
            {'fileId': 'f1', 'name': 'a.mkv', 'resType': 1, 'size': 2048},
          ],
        },
      });
      expect(web.total, 2);
      expect(web.files.first.isDirectory, isTrue);
      expect(web.files.last.isVideo, isTrue);

      final biz = parseGuangyaFilePage({
        'code': 0,
        'data': {
          'Total': 1,
          'list': [
            {'FileID': 'd9', 'FileName': '剧集', 'ResType': 2},
          ],
        },
      });
      expect(biz.files.single.isDirectory, isTrue);
      expect(biz.files.single.id, 'd9');

      expect(
        parseGuangyaStreamUrl({
          'data': {'signedURL': 'https://cdn.example/g.mkv'},
        }),
        'https://cdn.example/g.mkv',
      );
    });

    test('login/list/search/stream + refresh on 401', () async {
      var listCalls = 0;
      final client = MockClient((req) async {
        if (req.url.host == 'account.guangyapan.com' &&
            req.url.path.endsWith('/v1/auth/token')) {
          return _json({'access_token': 'fresh-access', 'refresh_token': 'r2'});
        }
        if (req.url.path.endsWith('/introspect')) {
          return _json({
            'data': {'userName': '鸭鸭'},
          });
        }
        if (req.url.path.endsWith('/get_file_list')) {
          listCalls++;
          // First call: expired access token.
          if (req.headers['authorization'] == 'Bearer stale') {
            return _json({'error': 'unauthorized'}, 401);
          }
          final body = jsonDecode(req.body) as Map;
          if (body['parentId'] == 'd1') {
            return _json({
              'code': 0,
              'data': {
                'fileList': [
                  {'fileId': 'f2', 'name': '目标电影.mkv', 'resType': 1},
                ],
              },
            });
          }
          return _json({
            'code': 0,
            'data': {
              'fileList': [
                {'fileId': 'd1', 'name': '电影', 'resType': 2},
                {'fileId': 'f1', 'name': 'a.mkv', 'resType': 1},
              ],
            },
          });
        }
        if (req.url.path.endsWith('/get_res_download_url')) {
          return _json({
            'code': 0,
            'data': {'signedURL': 'https://cdn.example/g.mkv'},
          });
        }
        return _json({'code': 404}, 404);
      });
      final driver = GuangyaDriver(
        const CloudAccount(
          kind: CloudKind.guangya,
          credential:
              '{"access_token":"stale","refresh_token":"r1","client_id":"c1"}',
        ),
        client,
      );
      final account = await driver.login();
      expect(account.displayName, '鸭鸭');
      expect(account.credential, contains('fresh-access'));
      expect(listCalls, greaterThan(1)); // 401 -> refresh -> retry

      final files = await driver.list(driver.rootId);
      expect(files, hasLength(2));
      final hits = await driver.search('目标电影');
      expect(hits.single.id, 'f2');
      final stream = await driver.streamUrl(files.last);
      expect(stream.url, 'https://cdn.example/g.mkv');
    });

    test('dead credential errors readably, never fakes success', () async {
      final driver = GuangyaDriver(
        const CloudAccount(
          kind: CloudKind.guangya,
          credential: '{"access_token":"dead"}',
        ),
        MockClient((_) async => _json({'error': 'unauthorized'}, 401)),
      );
      await expectLater(
        driver.login(),
        throwsA(
          predicate(
            (e) =>
                e.toString().contains('实验性') && e.toString().contains('重新登录'),
          ),
        ),
      );

      final incomplete = GuangyaDriver(
        const CloudAccount(kind: CloudKind.guangya, credential: 'only-refresh'),
        MockClient((_) async => _json({})),
      );
      await expectLater(
        incomplete.login(),
        throwsA(predicate((e) => e.toString().contains('client_id'))),
      );
    });

    test('web result: token JSON + cookie merge, empty rejected', () {
      final ok = accountFromWebResult(
        CloudKind.guangya,
        const CloudWebLoginResult(
          jsValue: '{"access_token":"tok"}',
          cookie: 'session=1',
        ),
      );
      final cred = parseGuangyaCredential(ok.credential);
      expect(cred.accessToken, 'tok');
      expect(cred.cookie, 'session=1');
      expect(
        () => accountFromWebResult(
          CloudKind.guangya,
          const CloudWebLoginResult(),
        ),
        throwsA(predicate((e) => e.toString().contains('实验性'))),
      );
    });
  });

  group('pan share uc/guangya', () {
    test('detect UC and Guangya share links', () {
      final uc = PanShare.detect('https://drive.uc.cn/s/abc123def456?pwd=xy12');
      expect(uc?.driveId, 'uc');
      expect(uc?.shareId, 'abc123def456');
      expect(uc?.code, 'xy12');
      expect(uc?.url, 'https://drive.uc.cn/s/abc123def456?pwd=xy12');
      expect(uc?.kind, CloudKind.uc);

      final gy = PanShare.detect(
        '光鸭云盘链接：https://www.guangyapan.com/s/1910765887069777941_aeWyYGMH80b6bD4M',
      );
      expect(gy?.driveId, 'guangya');
      expect(gy?.shareId, '1910765887069777941_aeWyYGMH80b6bD4M');
      expect(
        gy?.url,
        'https://www.guangyapan.com/s/1910765887069777941_aeWyYGMH80b6bD4M',
      );
      expect(gy?.kind, CloudKind.guangya);
    });

    test('flag + bare id recognition', () {
      expect(PanShare.driveIdForFlag('UC4K'), 'uc');
      expect(PanShare.driveIdForFlag('UC网盘'), 'uc');
      expect(PanShare.driveIdForFlag('光鸭'), 'guangya');
      expect(PanShare.driveIdForFlag('success'), isNull);
      final bare = PanShare.detect(
        '1910765887069777941_aeWyYGMH80b6bD4M',
        flag: '光鸭云盘',
      );
      expect(bare?.driveId, 'guangya');
      expect(
        PanShare.canonicalUrl('uc', 'abc123', ''),
        'https://drive.uc.cn/s/abc123',
      );
    });

    test('resolve routes to login / transfer guidance', () async {
      final info = PanShare.detect('https://drive.uc.cn/s/abc123def456')!;
      final needLogin = await PanShare.resolve(info, accounts: const []);
      expect(needLogin.status, PanResolveStatus.needLogin);
      expect(needLogin.message, contains('UC 网盘'));
      final loggedIn = await PanShare.resolve(
        info,
        accounts: const [
          CloudAccount(kind: CloudKind.uc, credential: '__puus=x'),
        ],
      );
      expect(loggedIn.status, PanResolveStatus.failed);
    });
  });

  group('cloud account page', () {
    testWidgets('status dot + login/paste vs manual-cookie/logout entries', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final state = AppState(Store(prefs));
      state.cloudAccounts = const [
        CloudAccount(
          kind: CloudKind.uc,
          credential: '__puus=x',
          displayName: 'uc-user',
        ),
      ];
      tester.view.physicalSize = const Size(420, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: mochiTheme(dark: false),
            home: const CloudPage(),
          ),
        ),
      );
      await tester.pump();

      // All eleven accounts listed, including the three new ones.
      for (final label in ['UC 网盘', '哔哩哔哩', '光鸭云盘']) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
      // Logged-in UC: green dot, manual-cookie + logout entries.
      final ucDot = tester.widget<Container>(
        find.byKey(const ValueKey('cloud-status-uc')),
      );
      expect(
        (ucDot.decoration as BoxDecoration).color,
        const Color(0xFF2ECC71),
      );
      expect(find.text('已登录 · uc-user'), findsOneWidget);
      expect(find.text('手动 Cookie'), findsOneWidget);
      expect(find.text('退出'), findsOneWidget);
      // Not-logged-in rows: grey dot, login + paste-cookie entries.
      final biliDot = tester.widget<Container>(
        find.byKey(const ValueKey('cloud-status-bilibili')),
      );
      expect(
        (biliDot.decoration as BoxDecoration).color,
        const Color(0xFF9E9E9E),
      );
      expect(find.text('官网登录'), findsWidgets);
      expect(find.text('官网重新登录'), findsOneWidget);
      expect(find.text('粘贴 Cookie'), findsWidgets);
    });
  });
}
