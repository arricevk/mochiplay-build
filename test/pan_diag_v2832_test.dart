// v0.28.32 regression: MyPan entry race (mine: mapping,
// immediate host tabs, host home), 123 Referer/JSON second
// hop/5112/empty-body, 139 authorization-form retry + route
// cache rules, 迅雷 guest captcha / JSON credential vs
// Set-Cookie / data unwrap / alt profile / deviceId persist.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/maccms.dart';
import 'package:mochiplay/services/pan_host_client.dart';
import 'package:mochiplay/services/xunlei_self.dart';

class _FakeInner extends SiteClient {
  _FakeInner({this.hangCategories = false});
  final bool hangCategories;
  int listCalls = 0;

  @override
  Future<List<MacCmsCategory>> categories() {
    if (hangCategories) return Completer<List<MacCmsCategory>>().future;
    return Future.value(const [
      MacCmsCategory('mine:quark', '夸克'),
      MacCmsCategory('mine:123', '123'),
      MacCmsCategory('mine:xunlei', '迅雷'),
      MacCmsCategory('mine:139', '移动'),
      MacCmsCategory('mine:tianyi', '天翼'),
    ]);
  }

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) async {
    listCalls++;
    return MacCmsPage(
      items: [
        MediaEntry(id: 'inner:$typeId', title: 'inner', url: '', siteKey: 'm'),
      ],
      page: page,
      pageCount: 1,
    );
  }

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) async =>
      const MacCmsPage(items: [], page: 1, pageCount: 1);
  @override
  Future<MediaEntry> detail(MediaEntry entry) async => entry;
}

http.Response _json(
  Object body, {
  int status = 200,
  Map<String, String>? headers,
}) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json', ...?headers},
);

void main() {
  const site = VodSite(
    key: 'mypan2832',
    name: '🐮我的 | 网盘🐮',
    api: 'csp_MyPanGuard',
    type: 3,
  );

  group('entry race', () {
    setUp(MyPanHostClient.clearSpiderCategoryCacheForTest);

    test('mine:<drive> maps to host, other mine: stays spider', () {
      expect(hostPanKindForCategoryId('mine:123'), CloudKind.pan123);
      expect(hostPanKindForCategoryId('mine:139'), CloudKind.mobile139);
      expect(hostPanKindForCategoryId('mine:xunlei'), CloudKind.xunlei);
      expect(hostPanKindForCategoryId('mine:quark'), isNull);
      expect(hostPanKindForCategoryName('139云盘'), CloudKind.mobile139);
      expect(hostPanKindForCategoryName('和彩云'), CloudKind.mobile139);
    });

    test('list(mine:123) is host-served, never delegated', () async {
      final inner = _FakeInner();
      final client = MyPanHostClient(site, inner, accounts: () => []);
      await expectLater(
        client.list(typeId: 'mine:123'),
        throwsA(predicate((e) => '$e'.contains('还没有登录123'))),
      );
      expect(inner.listCalls, 0);
    });

    test('categories return host tabs even if spider hangs', () async {
      final client = MyPanHostClient(
        site,
        _FakeInner(hangCategories: true),
        accounts: () => [],
      );
      final cats = await client.categories().timeout(
        const Duration(seconds: 1),
      );
      expect(cats.map((c) => c.id), [
        'hostpan:pan123',
        'hostpan:xunlei',
        'hostpan:mobile139',
      ]);
    });

    test('home list (typeId null) returns three host entries', () async {
      final inner = _FakeInner();
      final client = MyPanHostClient(site, inner, accounts: () => []);
      final page = await client.list();
      expect(page.items.length, 3);
      expect(page.items.map((e) => e.remoteId), [
        'hostpan:pan123:0',
        'hostpan:xunlei:',
        'hostpan:mobile139:/',
      ]);
      expect(inner.listCalls, 0);
    });

    test('accountUsable judges field completeness', () {
      expect(
        MyPanHostClient.accountUsable(
          const CloudAccount(
            kind: CloudKind.pan123,
            credential: '',
            extra: {'token': 't'},
          ),
        ),
        isTrue,
      );
      expect(
        MyPanHostClient.accountUsable(
          const CloudAccount(kind: CloudKind.pan123, credential: '138'),
        ),
        isFalse,
      );
      expect(
        MyPanHostClient.accountUsable(
          const CloudAccount(
            kind: CloudKind.mobile139,
            credential: 'Os_SSo_Sid=abc; RMKEY=def',
          ),
        ),
        isFalse,
      );
      expect(
        MyPanHostClient.accountUsable(
          const CloudAccount(
            kind: CloudKind.xunlei,
            credential: '{"refresh_token":"r","client_id":"c"}',
          ),
        ),
        isTrue,
      );
    });
  });

  group('123', () {
    test('5112 re-logins, JSON second hop, Referer on stream', () async {
      var downloadCalls = 0;
      final mock = MockClient((req) async {
        final url = req.url;
        if (url.path.contains('download_info')) {
          downloadCalls++;
          if (downloadCalls == 1) {
            return _json({'code': 5112, 'message': '请登录后下载'});
          }
          return _json({
            'code': 0,
            'data': {'DownloadUrl': 'https://redir.example/dl'},
          });
        }
        if (url.path.contains('sign_in')) {
          return _json({
            'code': 0,
            'data': {'token': 'fresh-token'},
          });
        }
        if (url.path.contains('user/info')) {
          return _json({'code': 0, 'data': {}});
        }
        if (url.host == 'redir.example') {
          return _json({
            'data': {'redirect_url': 'https://cdn.example/v.mkv'},
          });
        }
        if (url.host == 'cdn.example') {
          return http.Response('x', 206);
        }
        return _json({'code': 404, 'message': 'nope'}, status: 404);
      });
      final driver = Pan123Driver(
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '13800138000',
          password: 'pw',
          extra: {'token': 'old-token'},
        ),
        mock,
      );
      final stream = await driver.streamUrl(
        const CloudFile(id: '42', name: 'v.mkv', isDirectory: false, size: 10),
      );
      expect(downloadCalls, 2);
      expect(stream.url, 'https://cdn.example/v.mkv');
      expect(stream.headers['Referer'], 'https://yun.123pan.com/');
      expect(driver.account.extra['token'], 'fresh-token');
    });

    test('missing code+data is a failure, not an empty directory', () async {
      final mock = MockClient((req) async => _json({}));
      final driver = Pan123Driver(
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '',
          extra: {'token': 't'},
        ),
        mock,
      );
      await expectLater(
        driver.list('0'),
        throwsA(predicate((e) => '$e'.contains('无 code/data'))),
      );
    });

    test('redirectUrlFromJsonBody shapes', () {
      expect(
        redirectUrlFromJsonBody('{"data":{"redirect_url":"https://a/b"}}'),
        'https://a/b',
      );
      expect(redirectUrlFromJsonBody('{"data":{}}'), '');
      expect(redirectUrlFromJsonBody('not json'), '');
    });
  });

  group('139', () {
    const account = CloudAccount(
      kind: CloudKind.mobile139,
      credential: 'authorization=Basic%20pc:13800138000:tokentoken',
    );

    // v0.28.36: single base64 auth form (OpenList/YunX); a
    // business-code rejection surfaces instead of retrying the
    // plain form and doubling every failure's latency.
    test('business-code rejection surfaces, single auth form', () async {
      final authHeaders = <String>[];
      var personalCalls = 0;
      final mock = MockClient((req) async {
        if (req.url.path.contains('qryRoutePolicy')) {
          return _json({
            'data': {
              'routePolicyList': [
                {
                  'modName': 'personal',
                  'httpsUrl': 'https://personal-test.yun.139.com/hcy',
                },
              ],
            },
          });
        }
        if (req.url.host == 'personal-test.yun.139.com') {
          personalCalls++;
          authHeaders.add(req.headers['Authorization'] ?? '');
          if (personalCalls == 1) {
            // No auth keywords: old wording gate rethrew this.
            return _json({'code': '1001', 'message': '请求不合法'});
          }
          return _json({
            'code': 0,
            'data': {
              'items': [
                {'fileId': 'f1', 'name': 'a.mkv', 'type': 'file', 'size': 10},
              ],
              'nextPageCursor': '',
            },
          });
        }
        return _json({}, status: 404);
      });
      final driver = Mobile139Driver(account, mock);
      await expectLater(
        driver.list('/'),
        throwsA(predicate((e) => '$e'.contains('1001'))),
      );
      expect(personalCalls, 1);
      expect(authHeaders.single, startsWith('Basic '));
      // Confirmed route host is cached.
      expect(
        driver.account.extra['routeHost'],
        'https://personal-test.yun.139.com/hcy',
      );
    });

    test('fallback route host is not persisted', () async {
      final mock = MockClient((req) async {
        if (req.url.path.contains('qryRoutePolicy')) return _json({});
        if (req.url.host == 'personal-kd-njs.yun.139.com') {
          return _json({
            'code': 0,
            'data': {'items': [], 'nextPageCursor': ''},
          });
        }
        return _json({}, status: 404);
      });
      final driver = Mobile139Driver(account, mock);
      expect(await driver.list('/'), isEmpty);
      expect(driver.account.extra.containsKey('routeHost'), isFalse);
    });
  });

  group('xunlei', () {
    const credJson =
        '{"access_token":"acc","refresh_token":"ref",'
        '"captcha_token":"cap","device_id":"dev123",'
        '"client_id":"Xqp0kJBXWhwaTpB6","user_id":"u1"}';

    test('guest share headers carry captcha token', () async {
      Map<String, String>? seen;
      final mock = MockClient((req) async {
        seen = req.headers;
        return _json({'files': [], 'share_status': 'OK'});
      });
      final driver = XunleiDriver(
        const CloudAccount(kind: CloudKind.xunlei, credential: credJson),
        mock,
      );
      await expectLater(driver.resolveShare('share1', ''), throwsException);
      expect(seen?['X-Captcha-Token'], 'cap');
      expect(seen?.containsKey('Authorization'), isFalse);
    });

    test('JSON credential survives Set-Cookie merge', () async {
      final mock = MockClient(
        (req) async => _json(
          {
            'files': [
              {'id': 'f1', 'name': 'a.mkv', 'kind': 'drive#file', 'size': '10'},
            ],
            'next_page_token': '',
          },
          headers: {'set-cookie': 'sessionid=xyz; Path=/'},
        ),
      );
      final driver = XunleiDriver(
        const CloudAccount(kind: CloudKind.xunlei, credential: credJson),
        mock,
      );
      final files = await driver.list('');
      expect(files.single.name, 'a.mkv');
      expect(driver.account.credential.trimLeft().startsWith('{'), isTrue);
      expect(
        parseXunleiCredential(driver.account.credential).accessToken,
        'acc',
      );
    });

    test('data unwrap + medias fallback', () {
      final page = parseXunleiFilePage({
        'data': {
          'files': [
            {'id': 'f1', 'name': 'a.mkv', 'kind': 'drive#file', 'size': 5},
          ],
          'next_page_token': 'next1',
        },
      });
      expect(page.files.single.id, 'f1');
      expect(page.nextPageToken, 'next1');
      expect(
        parseXunleiStreamUrl({
          'data': {
            'medias': [
              {
                'link': {'url': 'https://cdn.example/x.mp4'},
              },
            ],
          },
        }),
        'https://cdn.example/x.mp4',
      );
    });

    test('alt client_id gets its own profile', () {
      final profile = xlProfileForClientId('Xp6pAdwyJv9sQuoN');
      expect(profile?.clientId, 'Xp6pAdwyJv9sQuoN');
      expect(profile?.name, 'web-alt');
    });

    test('generated deviceId persists into account.extra', () async {
      final mock = MockClient(
        (req) async => _json({'files': [], 'next_page_token': ''}),
      );
      final driver = XunleiDriver(
        const CloudAccount(
          kind: CloudKind.xunlei,
          credential: '{"access_token":"acc","client_id":"Xqp0kJBXWhwaTpB6"}',
        ),
        mock,
      );
      await driver.list('');
      expect(driver.account.extra['deviceId']?.length, 32);
    });
  });
}
