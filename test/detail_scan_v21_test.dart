import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/services/drpy_engine.dart';
import 'package:mochiplay/services/maccms.dart';
import 'package:mochiplay/services/site_engine.dart';
import 'package:mochiplay/services/spider_jar.dart';

// Share-link prefixes, split so fixtures stay plain data.
const _q =
    'https://pan.quark'
    '.cn/s/';
const _ali =
    'https://www.alipan'
    '.com/s/';
const _bd =
    'https://pan.baidu'
    '.com/s/';
const _p115 =
    'https://115cdn'
    '.com/s/';
const _xl =
    'https://pan.xunlei'
    '.com/s/';
const _ty =
    'https://cloud.189'
    '.cn/web/share?code=';
const _p123 =
    'https://www.123pan'
    '.com/s/';
const _m139 =
    'https://yun.139'
    '.com/shareweb/#/w/i/';

/// v0.21 item 1: pan-only sites list films with placeholder posters
/// and detail replies whose share links live outside
/// vod_play_url/vod_down_url. Full-field scan, poster aliases and
/// header/ext repairs are covered here.
void main() {
  group('scanDetailEpisodes', () {
    test('pan link + code inside vod_content HTML', () {
      final eps = JsonCatalogParser.scanDetailEpisodes({
        'vod_name': '片',
        'vod_play_url': '',
        'vod_down_url': '',
        'vod_content':
            '<p>简介</p><p>夸克：<a href="${_q}abc123XYZ">点击</a> 提取码：qwer</p>',
      });
      expect(eps, hasLength(1));
      expect(eps.single.isPanShare, isTrue);
      expect(eps.single.panDriveId, 'quark');
      expect(eps.single.panShareId, 'abc123XYZ');
      expect(eps.single.panCode, 'qwer');
      expect(eps.single.url, contains('abc123XYZ'));
    });

    test('vod_remarks, non-standard fields, bare id under drive key', () {
      final eps = JsonCatalogParser.scanDetailEpisodes({
        'vod_remarks': '阿里 ${_ali}aliShare1 提取码 1234',
        'quark_url': 'quarkShareId9',
        'custom_links': '百度 ${_bd}1baiduShare?pwd=zz99',
      });
      final drives = {for (final e in eps) e.panDriveId: e};
      expect(drives.keys, containsAll(['aliyun', 'quark', 'baidu']));
      expect(drives['aliyun']!.panCode, '1234');
      expect(drives['quark']!.panShareId, 'quarkShareId9');
      expect(drives['baidu']!.panCode, 'zz99');
    });

    test('nested map/list with sibling flag, name and pwd', () {
      final eps = JsonCatalogParser.scanDetailEpisodes({
        'links': [
          {
            'name': '4K原盘',
            'flag': '夸克网盘',
            'url': 'nestedShare1',
            'pwd': 'ab12',
          },
          {
            'source': '115网盘',
            'episodes': [
              {'name': '正片', 'href': '${_p115}share115x'},
            ],
          },
        ],
        'extra': {
          'pan': {'drive': 'xunlei', 'share': '${_xl}xlShare1'},
        },
      });
      final byDrive = {for (final e in eps) e.panDriveId: e};
      expect(byDrive.keys, containsAll(['quark', 'pan115', 'xunlei']));
      expect(byDrive['quark']!.panCode, 'ab12');
      expect(byDrive['quark']!.name, '4K原盘');
      expect(byDrive['pan115']!.name, '正片');
    });

    test('JSON-stringified blob and escaped forms', () {
      final eps = JsonCatalogParser.scanDetailEpisodes({
        'vod_content': jsonEncode({'quark': '${_q}jsonShare1'}),
        'vod_remarks': '天翼 ${_ty.replaceAll('/', r'\/')}tyShare1',
        'note': '123 ${Uri.encodeComponent('${_p123}pan123Share')}',
        'html':
            '移动 &lt;a href=&quot;${_m139}m139Share&amp;pwd=mm11&quot;&gt;'
            '链接&lt;/a&gt;',
        'unicode': '夸克 ${_q}uni\\u0053hare1',
      });
      final drives = eps.map((e) => e.panDriveId).toSet();
      expect(drives, containsAll(['quark', 'tianyi', 'pan123', 'mobile139']));
      expect(
        eps.where((e) => e.panDriveId == 'quark').map((e) => e.panShareId),
        containsAll(['jsonShare1', 'uniShare1']),
      );
    });

    test('direct media + magnet in prose; poster field not a line', () {
      final eps = JsonCatalogParser.scanDetailEpisodes({
        'vod_pic': 'https://img.example/poster.jpg',
        'vod_content':
            '预告 https://cdn.example/trailer.m3u8?token=secret '
            '磁力 magnet:?xt=urn:btih:0123456789abcdef',
      });
      expect(eps, hasLength(2));
      expect(eps.first.url, contains('trailer.m3u8'));
      expect(eps.last.url, startsWith('magnet:'));
    });

    test('opaque line-key value only when nothing else found', () {
      final alone = JsonCatalogParser.scanDetailEpisodes({
        'vod_url': 'opaque-line-id-42',
        'vod_content': '只有简介，没有链接',
      });
      expect(alone, hasLength(1));
      expect(alone.single.url, 'opaque-line-id-42');
      expect(alone.single.needsResolve, isTrue);

      final besidePan = JsonCatalogParser.scanDetailEpisodes({
        'vod_url': 'opaque-line-id-42',
        'vod_content': '${_q}realShare1',
      });
      expect(besidePan, hasLength(1));
      expect(besidePan.single.isPanShare, isTrue);
    });

    test('de-duplicates against existing lines', () {
      final existing = [
        Episode(
          name: '播放',
          url: '${_q}dupShare1',
          flag: '夸克网盘',
          needsResolve: true,
          panDriveId: 'quark',
          panShareId: 'dupShare1',
        ),
      ];
      final eps = JsonCatalogParser.scanDetailEpisodes({
        'vod_content': '夸克 ${_q}dupShare1',
      }, existing: existing);
      expect(eps, hasLength(1));
    });
  });

  group('posterFromItem', () {
    test('aliases, relative and protocol-relative repair', () {
      expect(
        JsonCatalogParser.posterFromItem({
          'vod_img': '/upload/1.jpg',
        }, baseUrl: 'https://site.example/api.php/provide/vod/'),
        'https://site.example/upload/1.jpg',
      );
      expect(
        JsonCatalogParser.posterFromItem({'pic_url': '//cdn.example/p.jpg'}),
        'https://cdn.example/p.jpg',
      );
      expect(
        JsonCatalogParser.posterFromItem({
          'poster': [
            {'url': 'cdn.example/list.jpg'},
          ],
        }),
        'https://cdn.example/list.jpg',
      );
      expect(
        JsonCatalogParser.posterFromItem({
          'vod_pic': '',
          'data': {'cover_url': 'https://img.example/nested.jpg'},
        }),
        'https://img.example/nested.jpg',
      );
    });

    test('placeholder loses to a real alias; content img fallback', () {
      expect(
        JsonCatalogParser.posterFromItem({
          'vod_pic': 'https://site.example/static/nopic.jpg',
          'thumb': 'https://img.example/real.jpg',
        }),
        'https://img.example/real.jpg',
      );
      expect(
        JsonCatalogParser.posterFromItem({
          'vod_pic': null,
          'vod_content': '<p><img data-src="/img/from-content.jpg"></p>',
        }, baseUrl: 'https://site.example/'),
        'https://site.example/img/from-content.jpg',
      );
      expect(JsonCatalogParser.posterFromItem({'vod_pic': 'null'}), '');
    });
  });

  group('headers / ext', () {
    test('siteRequestHeaders merges ext under site headers', () {
      const site = VodSite(
        key: 'k',
        name: 'n',
        api: 'https://site.example/api.php/provide/vod/',
        type: 1,
        headers: {'User-Agent': 'SiteUA/1.0', 'Cookie': 'a=b'},
        ext:
            '{"header":{"Referer":"https://site.example/"},'
            '"ua":"ExtUA/2.0"}',
      );
      final headers = JsonCatalogParser.siteRequestHeaders(site);
      expect(headers['User-Agent'], 'SiteUA/1.0');
      expect(headers['Cookie'], 'a=b');
      expect(headers['Referer'], 'https://site.example/');
    });

    test('TVBox ext as JSON string keeps header/ua on the site', () {
      final result = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'sites': [
            {
              'key': 'pan',
              'name': '网盘站',
              'type': 1,
              'api': 'https://site.example/api.php/provide/vod/',
              'ext': jsonEncode({
                'ua': 'PanUA/3.0',
                'header': {'Cookie': 'token=abc'},
              }),
            },
          ],
        }),
        sourceId: 'src',
      );
      final site = result.sites.single;
      expect(site.headers['User-Agent'], 'PanUA/3.0');
      expect(site.headers['Cookie'], 'token=abc');
    });
  });

  group('MacCMS detail', () {
    const site = VodSite(
      key: 'src|pan',
      name: '网盘站',
      api: 'https://site.example/api.php/provide/vod/',
      type: 1,
      sourceId: 'src',
      headers: {'User-Agent': 'PanUA/3.0'},
      ext:
          '{"header":{"Referer":"https://site.example/"},'
          '"params":{"token":"t123"}}',
    );
    const entry = MediaEntry(
      id: 'site|src|pan|7|片',
      title: '片',
      url: '',
      kind: MediaKind.vod,
      remoteId: '7',
      siteKey: 'src|pan',
    );

    test(
      'detail sends site+ext headers and ext params, scans content',
      () async {
        Uri? seenUri;
        Map<String, String>? seenHeaders;
        final client = MacCmsClient(
          site,
          siteFetch: (uri, {headers = const {}, body}) async {
            seenUri = uri;
            seenHeaders = headers;
            return jsonEncode({
              'code': 1,
              'list': [
                {
                  'vod_id': 7,
                  'vod_name': '片',
                  'vod_img': '/upload/7.jpg',
                  'vod_play_url': '',
                  'vod_down_url': '',
                  'vod_content': '夸克 ${_q}detailShare 提取码 wxyz',
                },
              ],
            });
          },
        );
        final full = await client.detail(entry);
        expect(seenUri!.queryParameters['ac'], 'detail');
        expect(seenUri!.queryParameters['ids'], '7');
        expect(seenUri!.queryParameters['token'], 't123');
        expect(seenHeaders!['User-Agent'], 'PanUA/3.0');
        expect(seenHeaders!['Referer'], 'https://site.example/');
        expect(full.poster, 'https://site.example/upload/7.jpg');
        expect(full.episodes.single.panDriveId, 'quark');
        expect(full.episodes.single.panCode, 'wxyz');
      },
    );

    test('no-line error carries field inventory, never values', () async {
      final client = MacCmsClient(
        site,
        siteFetch: (uri, {headers = const {}, body}) async => jsonEncode({
          'code': 1,
          'list': [
            {
              'vod_id': 7,
              'vod_name': '片',
              'vod_pic': '',
              'vod_play_url': '',
              'vod_down_url': '',
              'vod_content': '简介里有 https://secret.example/x?token=leakme',
              'custom': {'nested_url': ''},
            },
          ],
        }),
      );
      await expectLater(
        client.detail(entry),
        throwsA(
          predicate<Object>((e) {
            final msg = e.toString();
            return msg.contains('vod_play_url:空') &&
                msg.contains('vod_down_url:空') &&
                msg.contains('vod_content:长') &&
                msg.contains('custom.nested_url:空') &&
                !msg.contains('leakme') &&
                !msg.contains('secret.example');
          }),
        ),
      );
    });

    test('XML detail scans des field and poster alias', () {
      final page = MacCmsParser.parseXmlPage(
        '<rss><list page="1" pagecount="1"><video>'
        '<id>9</id><name>XML片</name><pic>/img/9.jpg</pic>'
        '<des>阿里 ${_ali}xmlShare 提取码 9876</des>'
        '<dl></dl></video></list></rss>',
        const VodSite(
          key: 'src|xml',
          name: 'XML站',
          api: 'https://xml.example/api.php/provide/vod/at/xml/',
          type: 0,
          sourceId: 'src',
        ),
      );
      final item = page.items.single;
      expect(item.poster, 'https://xml.example/img/9.jpg');
      expect(item.episodes.single.panDriveId, 'aliyun');
      expect(item.episodes.single.panCode, '9876');
    });
  });

  group('remote / xpath / spider / drpy detail', () {
    test('remote detail carries ext + headers, scans nested links', () async {
      Uri? seenUri;
      Map<String, String>? seenHeaders;
      const site = VodSite(
        key: 'src|remote',
        name: '远程网盘站',
        api: 'https://remote.example/api',
        type: 3,
        sourceId: 'src',
        headers: {'User-Agent': 'RemoteUA/1.0'},
        ext: 'rule-token-1',
      );
      final client = SiteEngine.clientFor(
        site,
        fetch: (uri, {headers = const {}, body}) async {
          seenUri = uri;
          seenHeaders = headers;
          return jsonEncode({
            'list': [
              {
                'vod_id': '9',
                'vod_name': '远程片',
                'cover': '/img/9.jpg',
                'vod_play_url': '',
                'links': [
                  {'flag': '百度网盘', 'url': 'remoteShare1', 'pwd': 'bd12'},
                ],
              },
            ],
          });
        },
      );
      final full = await client.detail(
        const MediaEntry(
          id: 'x',
          title: '远程片',
          url: '',
          kind: MediaKind.vod,
          remoteId: '9',
        ),
      );
      expect(seenUri!.path, endsWith('/detail'));
      expect(seenUri!.queryParameters['ids'], '9');
      expect(seenUri!.queryParameters['ext'], 'rule-token-1');
      expect(seenHeaders!['User-Agent'], 'RemoteUA/1.0');
      expect(full.poster, 'https://remote.example/img/9.jpg');
      expect(full.episodes.single.panDriveId, 'baidu');
      expect(full.episodes.single.panCode, 'bd12');
    });

    test('xpath detail scans whole page for pan anchors + og:image', () async {
      final rule = {
        'homeUrl': 'https://xp.example/',
        'ua': 'XPathUA/1.0',
        'dtUrl': 'https://xp.example/detail/{id}.html',
        'dtName': '//h1/text()',
        'dtImg': "//img[@class='cover']/@src",
        'dtUrlNode': "//ul[@class='eps']",
        'dtUrlSubNode': '/li/a',
        'dtUrlId': '@href',
        'dtUrlName': '/text()',
      };
      Map<String, String>? seenHeaders;
      final site = VodSite(
        key: 'src|xp',
        name: 'XPath网盘站',
        api: 'csp_XPath',
        type: 3,
        sourceId: 'src',
        headers: const {'Cookie': 's=1'},
        ext: jsonEncode(rule),
      );
      final client = SiteEngine.clientFor(
        site,
        fetch: (uri, {headers = const {}, body}) async {
          seenHeaders = headers;
          return '<html><head>'
              '<meta property="og:image" content="/img/og.jpg"></head>'
              '<body><h1>XPath片</h1>'
              '<div class="pan">夸克 '
              '<a href="${_q}xpathShare">下载</a>'
              ' 提取码 xp12</div></body></html>';
        },
      );
      final full = await client.detail(
        const MediaEntry(
          id: 'x',
          title: 'XPath片',
          url: '',
          kind: MediaKind.vod,
          remoteId: '5',
        ),
      );
      expect(seenHeaders!['User-Agent'], 'XPathUA/1.0');
      expect(seenHeaders!['Cookie'], 's=1');
      expect(full.poster, 'https://xp.example/img/og.jpg');
      expect(full.episodes.single.panDriveId, 'quark');
      expect(full.episodes.single.panCode, 'xp12');
    });

    test('spider detail: content pan line + relative poster repaired', () {
      const site = VodSite(
        key: 'src|jar',
        name: 'jar网盘站',
        api: 'csp_Pan',
        type: 3,
        sourceId: 'src',
        ext: '{"host":"https://jar.example"}',
      );
      final full = SpiderJarParser.parseDetail(
        jsonEncode({
          'list': [
            {
              'vod_id': '3',
              'vod_name': 'jar片',
              'vod_pic': '/img/3.jpg',
              'vod_play_url': '',
              'vod_remarks': '115 ${_p115}jarShare115',
            },
          ],
        }),
        site,
      );
      expect(full, isNotNull);
      expect(full!.poster, 'https://jar.example/img/3.jpg');
      expect(full.episodes.single.panDriveId, 'pan115');
    });

    test(
      'drpy detail: ext object forwarded, non-standard field scanned',
      () async {
        final executor = _FakeDrpyExecutor();
        const site = VodSite(
          key: 'src|drpy',
          name: 'drpy网盘站',
          api: 'https://rules.example/pan.js',
          type: 3,
          sourceId: 'src',
          headers: {'User-Agent': 'DrpyUA/1.0'},
          ext: '{"token":"rule-token-2","header":{"Referer":"https://h/"}}',
        );
        final client = DrpyRuleClient(
          site,
          fetch: (uri, {headers = const {}, body}) async =>
              'var rule = {title:"t",host:"https://drpy.example"};',
          executor: executor,
        );
        final full = await client.detail(
          const MediaEntry(
            id: 'x',
            title: 'drpy片',
            url: '',
            kind: MediaKind.vod,
            remoteId: 'https://drpy.example/detail/1.html',
          ),
        );
        expect(executor.scripts.first, contains('rule-token-2'));
        expect(executor.scripts.first, contains('DrpyUA/1.0'));
        expect(full.poster, 'https://drpy.example/img/1.jpg');
        expect(full.episodes.single.panDriveId, 'quark');
        expect(full.episodes.single.panCode, 'dp34');
      },
    );

    test('drpy prelude preserves fields and scans pan links', () {
      expect(drpyPreludeJs, contains('__mochiPanLinks'));
      expect(drpyPreludeJs, contains('Object.keys(item)'));
    });
  });

  group('detailFieldSummary', () {
    test('names + emptiness/length only, capped, safe keys', () {
      final summary = JsonCatalogParser.detailFieldSummary({
        'list': [
          {
            'vod_play_url': '',
            'vod_content': 'x' * 50,
            'https://evil.example/?token=leak': 'value',
            'links': [
              {'url': ''},
            ],
          },
        ],
      });
      expect(summary, contains('vod_play_url:空'));
      expect(summary, contains('vod_content:长50'));
      expect(summary, contains('links:数组1项'));
      expect(summary, contains('links[].url:空'));
      expect(summary, isNot(contains('leak')));
      expect(summary, isNot(contains('evil.example')));
    });
  });
}

class _FakeDrpyExecutor extends DrpyJsExecutor {
  final List<String> scripts = [];

  @override
  Future<String> evaluate({
    required String session,
    required String script,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    scripts.add(script);
    final Map<String, dynamic> result;
    if (script.contains('__mochiDrpy.init')) {
      result = {'title': 't', 'host': 'https://drpy.example'};
    } else {
      result = {
        'list': [
          {
            'vod_id': '1',
            'vod_name': 'drpy片',
            'vod_img': '/img/1.jpg',
            'vod_play_url': '',
            'quark': {'url': 'drpyShare1', 'pwd': 'dp34'},
          },
        ],
      };
    }
    return jsonEncode({'ok': true, 'result': jsonEncode(result)});
  }

  @override
  Future<void> dispose(String session) async {}
}
