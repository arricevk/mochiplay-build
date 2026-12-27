import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/services/drpy_engine.dart';
import 'package:mochiplay/services/maccms.dart';
import 'package:mochiplay/services/site_engine.dart';

/// v0.23 子任务B: detail replies that are parse/jx-shaped
/// (`list` empty, parse/jx flags or interface addresses, page
/// address in url/play/data/msg) must become playable lines for
/// the existing parse-interface rotation / page-scrape chain,
/// and empty-detail errors must surface the site msg without a
/// duplicated 「可换个站点」 (vod_tab appends that advice once).
void main() {
  group('parseTypeDetailEpisodes shapes', () {
    test('screenshot shape: list empty, msg carries page, parse/jx flags', () {
      final eps = JsonCatalogParser.parseTypeDetailEpisodes({
        'list': <dynamic>[],
        'msg': 'https://v.example.com/play/1',
        'parse': 1,
        'jx': 1,
      });
      expect(eps, hasLength(1));
      expect(eps.single.url, 'https://v.example.com/play/1');
      expect(eps.single.needsResolve, isTrue);
      expect(eps.single.flag, JsonCatalogParser.parseLineFlag);
    });

    test('parse flag + url page + header blob', () {
      final eps = JsonCatalogParser.parseTypeDetailEpisodes({
        'code': 1,
        'msg': 'ok',
        'parse': 1,
        'jx': 0,
        'url': 'https://v.example.com/watch/9.html',
        'header': {'Referer': 'https://v.example.com/'},
      });
      expect(eps.single.url, 'https://v.example.com/watch/9.html');
      expect(eps.single.needsResolve, isTrue);
      expect(eps.single.headers['Referer'], 'https://v.example.com/');
    });

    test('interface address in parse + page in url -> two lines', () {
      final eps = JsonCatalogParser.parseTypeDetailEpisodes({
        'list': <dynamic>[],
        'parse': 'https://jx.example.com/player/?url=',
        'url': 'https://v.example.com/watch/9.html',
      });
      expect(eps, hasLength(2));
      expect(eps.first.flag, JsonCatalogParser.parseLineFlag);
      expect(eps.first.url, 'https://v.example.com/watch/9.html');
      expect(eps.last.flag, JsonCatalogParser.siteParseLineFlag);
      expect(
        eps.last.url,
        'https://jx.example.com/player/?url='
        '${Uri.encodeComponent('https://v.example.com/watch/9.html')}',
      );
      expect(eps.last.needsResolve, isTrue);
    });

    test('jx interface list + nested data map', () {
      final eps = JsonCatalogParser.parseTypeDetailEpisodes({
        'msg': '解析播放',
        'jx': [
          {'name': '接口1', 'url': 'https://jx1.example/?url='},
          'https://jx2.example/?v=',
        ],
        'data': {'parse': 1, 'url': '/vodplay/7-1.html'},
      }, baseUrl: 'https://site.example/api.php/provide/vod/');
      expect(eps, hasLength(3));
      expect(eps.first.url, 'https://site.example/vodplay/7-1.html');
      expect(eps[1].url, startsWith('https://jx1.example/?url=https%3A'));
      expect(eps[2].url, startsWith('https://jx2.example/?v=https%3A'));
    });

    test('play-string in data becomes normal episodes', () {
      final eps = JsonCatalogParser.parseTypeDetailEpisodes({
        'parse': 1,
        'data':
            r'第1集$https://v.example.com/play/1.html'
            r'#第2集$https://v.example.com/play/2.html',
      });
      expect(eps, hasLength(2));
      expect(eps.first.name, '第1集');
      expect(eps.first.needsResolve, isTrue);
      expect(eps.last.url, 'https://v.example.com/play/2.html');
    });

    test('direct media: parse 0 resolves, parse 1 stays needsResolve', () {
      final direct = JsonCatalogParser.parseTypeDetailEpisodes({
        'parse': 0,
        'url': 'https://cdn.example.com/a.m3u8',
      });
      expect(direct.single.needsResolve, isFalse);
      final flagged = JsonCatalogParser.parseTypeDetailEpisodes({
        'parse': 1,
        'url': 'https://cdn.example.com/a.m3u8',
      });
      expect(flagged.single.needsResolve, isTrue);
    });

    test('urls list: first is target, rest alternates', () {
      final eps = JsonCatalogParser.parseTypeDetailEpisodes({
        'jx': 1,
        'urls': [
          'https://v.example.com/play/1.html',
          {'url': 'https://mirror.example.com/play/1.html'},
        ],
      });
      expect(eps.single.url, 'https://v.example.com/play/1.html');
      expect(eps.single.alternates, ['https://mirror.example.com/play/1.html']);
    });

    test('flags + entry page fallback; no signal never fabricates', () {
      final withSignal = JsonCatalogParser.parseTypeDetailEpisodes({
        'list': <dynamic>[],
        'msg': '请使用解析接口播放',
        'parse': 1,
        'jx': 1,
      }, fallbackPageUrl: 'https://v.example.com/detail/3.html');
      expect(withSignal.single.url, 'https://v.example.com/detail/3.html');
      expect(withSignal.single.needsResolve, isTrue);

      // No parse/jx signal: msg link / fallback must not invent a line.
      expect(
        JsonCatalogParser.parseTypeDetailEpisodes({
          'list': <dynamic>[],
          'msg': '帮助 https://help.example.com/x',
        }, fallbackPageUrl: 'https://v.example.com/detail/3.html'),
        isEmpty,
      );
      // Flags with only a msg and no address anywhere: no line,
      // the caller reports the msg instead.
      expect(
        JsonCatalogParser.parseTypeDetailEpisodes({
          'list': <dynamic>[],
          'msg': '该资源需要解析接口播放，请稍后再试',
          'parse': 1,
          'jx': 1,
        }),
        isEmpty,
      );
    });

    test('interface address inside msg combines with fallback page', () {
      final eps = JsonCatalogParser.parseTypeDetailEpisodes({
        'list': <dynamic>[],
        'msg': 'https://jx.example.com/?url=',
        'jx': 1,
      }, fallbackPageUrl: 'https://v.example.com/detail/3.html');
      expect(eps, hasLength(2));
      expect(eps.first.url, 'https://v.example.com/detail/3.html');
      expect(eps.last.flag, JsonCatalogParser.siteParseLineFlag);
      expect(eps.last.url, startsWith('https://jx.example.com/?url=https%3A'));
    });

    test('pan share address keeps pan marking', () {
      final eps = JsonCatalogParser.parseTypeDetailEpisodes({
        'parse': 1,
        'url': 'https://pan.quark.cn/s/abc123',
      });
      expect(eps.single.isPanShare, isTrue);
      expect(eps.single.needsResolve, isTrue);
    });
  });

  group('msg hint + error wording', () {
    test('flags-only reply: msg surfaced, no duplicated advice', () {
      final root = {
        'list': <dynamic>[],
        'msg': '该资源需要解析接口播放，请稍后再试',
        'parse': 1,
        'jx': 1,
      };
      expect(JsonCatalogParser.isParseTypeDetail(root), isTrue);
      final text = JsonCatalogParser.detailEmptyMessage(
        root,
        head: '站点返回的是解析型响应（parse/jx），但没有给出可播放的页面地址',
      );
      expect(text, contains('站点提示：该资源需要解析接口播放，请稍后再试'));
      expect(text, contains('parse:1'));
      expect(text, contains('jx:1'));
      expect(text, isNot(contains('可换个站点')));
    });

    test('noLineMessage carries msg and drops the suffix', () {
      final text = JsonCatalogParser.noLineMessage({
        'list': [
          {'vod_name': '片', 'vod_play_url': '', 'msg': '资源已下架'},
        ],
      });
      expect(text, contains('没有可播放线路'));
      expect(text, isNot(contains('可换个站点')));
    });

    test('msg sanitising: truncation, html, url query, generic', () {
      final huge = JsonCatalogParser.detailMsgText({
        'msg': '<b>${'长' * 5000}</b>',
      });
      expect(huge.length, lessThanOrEqualTo(81));
      expect(huge, endsWith('…'));
      expect(huge, isNot(contains('<')));

      final withUrl = JsonCatalogParser.detailMsgText({
        'msg': '请访问 https://x.example.com/a?token=secret123 查看',
      });
      expect(withUrl, contains('链接(x.example.com)'));
      expect(withUrl, isNot(contains('secret123')));

      expect(JsonCatalogParser.detailMsgText({'msg': '数据列表'}), '');
      expect(JsonCatalogParser.detailMsgText({'msg': 'success'}), '');
      expect(JsonCatalogParser.detailMsgText({'msg': 200}), '');
      expect(
        JsonCatalogParser.detailMsgText({
          'data': {'message': '  影片   不存在 '},
        }),
        '影片 不存在',
      );
    });
  });

  group('engine detail integration', () {
    const entry = MediaEntry(
      id: 'site|k|7|片',
      title: '片',
      url: '',
      remoteId: '7',
      siteKey: 'k',
    );

    test('MacCMS JSON parse-type detail becomes lines', () async {
      final client = MacCmsClient(
        const VodSite(
          key: 'k',
          name: '蜗牛｜4K',
          api: 'https://site.example/api.php/provide/vod/',
          type: 1,
        ),
        fetch: (_) async => jsonEncode({
          'list': <dynamic>[],
          'msg': '解析播放',
          'parse': 'https://jx.example.com/?url=',
          'jx': 1,
          'url': 'https://v.example.com/watch/7.html',
        }),
      );
      final full = await client.detail(entry);
      expect(full.episodes, hasLength(2));
      expect(full.episodes.first.needsResolve, isTrue);
      expect(full.episodes.last.flag, JsonCatalogParser.siteParseLineFlag);
    });

    test(
      'MacCMS flags+msg only: error shows msg once, no advice dup',
      () async {
        final client = MacCmsClient(
          const VodSite(
            key: 'k',
            name: '蜗牛｜4K',
            api: 'https://site.example/api.php/provide/vod/',
            type: 1,
          ),
          fetch: (_) async => jsonEncode({
            'list': <dynamic>[],
            'msg': '该资源需要解析接口播放，请稍后再试',
            'parse': 1,
            'jx': 1,
          }),
        );
        await expectLater(
          client.detail(entry),
          throwsA(
            predicate<Object>((e) {
              final s = e.toString();
              return s.contains('解析型响应') &&
                  s.contains('该资源需要解析接口播放') &&
                  !s.contains('可换个站点');
            }),
          ),
        );
      },
    );

    test('MacCMS XML parse-type detail becomes a line', () async {
      final client = MacCmsClient(
        const VodSite(
          key: 'k',
          name: 'XML站',
          api: 'https://site.example/api.php/provide/vod/at/xml/',
          type: 0,
        ),
        fetch: (_) async =>
            '<rss><list page="1" pagecount="1"></list>'
            '<msg>解析播放</msg><parse>1</parse><jx>1</jx>'
            '<url>https://v.example.com/watch/7.html</url></rss>',
      );
      final full = await client.detail(entry);
      expect(full.episodes.single.url, 'https://v.example.com/watch/7.html');
      expect(full.episodes.single.needsResolve, isTrue);
    });

    test('remote detail parse-type; site-parse play skips /play', () async {
      final requests = <Uri>[];
      Future<String> fetch(
        Uri uri, {
        Map<String, String> headers = const {},
        String? body,
      }) async {
        requests.add(uri);
        if (uri.path.endsWith('/detail')) {
          return jsonEncode({
            'list': <dynamic>[],
            'msg': '解析播放',
            'parse': 'https://jx.example.com/?url=',
            'url': 'https://v.example.com/watch/7.html',
          });
        }
        throw Exception('unexpected $uri');
      }

      final client = SiteEngine.clientFor(
        const VodSite(
          key: 'k',
          name: '远程站',
          api: 'https://remote.example/spider',
          type: 3,
        ),
        fetch: fetch,
      );
      final full = await client.detail(entry);
      expect(full.episodes, hasLength(2));
      final before = requests.length;
      final played = await client.play(full, full.episodes.last);
      // Already a resolver address: handed back needsResolve for
      // the scrape/parse chain, no /play round-trip.
      expect(played.needsResolve, isTrue);
      expect(played.url, full.episodes.last.url);
      expect(requests.length, before);
    });

    test('drpy detail parse-type becomes lines', () async {
      final client = DrpyRuleClient(
        const VodSite(
          key: 'k',
          name: 'drpy站',
          api: 'https://engine.example/drpy.min.js',
          type: 3,
          ext: 'https://rules.example/site.js',
        ),
        fetch: (uri, {headers = const {}, body}) async =>
            "var rule = {title:'JS站', host:'https://js.example'};",
        executor: _FakeDrpyExecutor(),
      );
      final full = await client.detail(entry);
      expect(full.episodes.single.url, 'https://v.example.com/watch/7.html');
      expect(full.episodes.single.needsResolve, isTrue);
      expect(full.episodes.single.flag, JsonCatalogParser.parseLineFlag);
    });
  });
}

class _FakeDrpyExecutor extends DrpyJsExecutor {
  @override
  Future<String> evaluate({
    required String session,
    required String script,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final action =
        RegExp(r'__mochiDrpy\.action\("(\w+)"').firstMatch(script)?.group(1) ??
        (script.contains('__mochiDrpy.init(') ? 'init' : 'unknown');
    final result = switch (action) {
      'init' => {'title': 'JS站', 'host': 'https://js.example'},
      'detail' => {
        'list': <dynamic>[],
        'msg': '解析播放',
        'parse': 1,
        'jx': 1,
        'url': 'https://v.example.com/watch/7.html',
      },
      _ => {'list': <dynamic>[]},
    };
    return jsonEncode({'ok': true, 'result': jsonEncode(result)});
  }

  @override
  Future<void> dispose(String session) async {}
}
