import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/html_dom.dart';
import 'package:mochiplay/parsers/xpath_engine.dart';
import 'package:mochiplay/services/site_engine.dart';

typedef _Handler = String Function(
  Uri uri,
  Map<String, String> headers,
  String? body,
);

/// Fake SiteFetch: first route whose needle appears in "uri body"
/// wins; unmatched requests throw like an HTTP 404 would.
class FakeFetch {
  FakeFetch(this.routes);
  final List<(String, _Handler)> routes;
  final List<Uri> requests = [];
  final List<Map<String, String>> requestHeaders = [];
  final List<String?> bodies = [];

  Future<String> call(
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
  }) async {
    requests.add(uri);
    requestHeaders.add(headers);
    bodies.add(body);
    final haystack = '$uri ${body ?? ''}';
    for (final (needle, handler) in routes) {
      if (haystack.contains(needle)) return handler(uri, headers, body);
    }
    throw Exception('HTTP 404 $uri');
  }

  bool requested(String needle) =>
      requests.any((u) => u.toString().contains(needle));
}

(String, _Handler) route(String needle, String body) =>
    (needle, (_, _, _) => body);

String jsonBody(Object value) => jsonEncode(value);

void main() {
  group('XPath subset', () {
    final doc = parseHtml('''
<html><body>
<ul class="nav"><li><a href="/type/1.html">电影</a></li>
<li><a href="/type/2.html">电视剧</a></li></ul>
<div class="vod"><a title="样片" href="/detail/101.html">
<img data-src="/img/101.jpg"><span class="mark">更新至2集</span></a></div>
<div class="vod hot"><a title="热片" href="/detail/102.html">
<img src="/img/102.jpg"></a></div>
<p class="desc">  一段   简介 </p>
</body></html>''');

    test('descendant, attribute terminal, contains predicate', () {
      expect(XPath.evaluate("//a[contains(@href,'detail')]/@title", doc), [
        '样片',
        '热片',
      ]);
      expect(
        XPath.stringValue("//div[contains(@class,'hot')]/a/@href", doc),
        '/detail/102.html',
      );
    });

    test('position predicate is per-parent, last()', () {
      expect(XPath.evaluate('//li[1]/a/text()', doc), ['电影']);
      expect(XPath.evaluate('//li[2]/a/text()', doc), ['电视剧']);
      expect(XPath.evaluate('//li[last()]/a/text()', doc), ['电视剧']);
    });

    test('scoped sub-expression, .., following-sibling, union', () {
      final li = XPath.elements("//ul[@class='nav']/li", doc).first;
      expect(XPath.stringValue('/a/text()', li, scoped: true), '电影');
      expect(XPath.stringValue('//a/@href', li, scoped: true), '/type/1.html');
      final a = XPath.elements("//a[@title='样片']", doc).first;
      expect(XPath.stringValue('../following-sibling::div/a/@title', a), '热片');
      expect(
        XPath.evaluate(
          "//span[@class='mark']/text()|//p/text()",
          doc,
        ).map((e) => e.toString().trim()).toList(),
        ['更新至2集', '一段   简介'],
      );
    });

    test('normalize-space, text equality, and/or predicates', () {
      expect(
        XPath.stringValue("normalize-space(//p[@class='desc'])", doc),
        '一段 简介',
      );
      expect(XPath.evaluate("//a[text()='电影']/@href", doc), ['/type/1.html']);
      expect(
        XPath.evaluate("//a[@title and contains(@href,'102')]/@title", doc),
        ['热片'],
      );
    });

    test('malformed expression returns empty, never throws', () {
      expect(XPath.evaluate('//[', doc), isEmpty);
      expect(XPath.evaluate('', doc), isEmpty);
    });
  });

  group('remote path style (CatVod/drpyS)', () {
    const site = VodSite(
      key: 'src|remote',
      name: '远程站',
      api: 'https://remote.example/spider',
      type: 3,
      sourceId: 'src',
      headers: {'X-Token': 't1'},
    );
    FakeFetch fake() => FakeFetch([
      route(
        '/spider/home',
        jsonBody({
          'class': [
            {'type_id': 1, 'type_name': '电影'},
            {'type_id': 2, 'type_name': '电视剧'},
          ],
          'list': [
            {
              'vod_id': 11,
              'vod_name': '样片',
              'vod_pic': '/p11.jpg',
              'vod_remarks': '更新至2集',
              'type_id': 1,
            },
          ],
          'page': 1,
          'pagecount': 3,
        }),
      ),
      route(
        '/spider/category',
        jsonBody({
          'list': [
            {'vod_id': 12, 'vod_name': '分类片', 'vod_pic': 'https://x/p.jpg'},
          ],
          'page': 2,
          'total': 41,
          'limit': 20,
        }),
      ),
      route(
        '/spider/detail',
        jsonBody({
          'list': [
            {
              'vod_id': 11,
              'vod_name': '样片',
              'vod_play_from': r'线路A$$$线路B',
              'vod_play_url': r'第1集$ep-1#第2集$ep-2#第3集$ep-3$$$第1集$https://cdn.example/a.m3u8',
            },
          ],
        }),
      ),
      route(
        '/spider/search',
        jsonBody({
          'list': [
            {'vod_id': 13, 'vod_name': '搜到的片'},
          ],
          'page': 1,
          'pagecount': 1,
        }),
      ),
      (
        '/spider/play',
        (uri, _, _) => switch (uri.queryParameters['id']) {
          'ep-1' => jsonBody({
            'parse': 0,
            'url': 'https://cdn.example/ep1.m3u8',
            'header': {'Referer': 'https://remote.example/'},
          }),
          'ep-2' => jsonBody({
            'parse': 1,
            'url': 'https://remote.example/watch/ep2',
          }),
          _ => jsonBody({
            'parse': 1,
            'url': 'https://remote.example/watch/ep3',
          }),
        },
      ),
      route(
        '/watch/ep2',
        '<script>var player_aaaa={"url":"https://cdn.example/ep2.m3u8"};</script>',
      ),
      route('/watch/ep3', '<html><body>需要解析</body></html>'),
    ]);

    test('categories/list/search with headers and cached mode', () async {
      final fetch = fake();
      final client = SiteEngine.clientFor(site, fetch: fetch.call);
      final cats = await client.categories();
      expect(cats.map((c) => c.name), ['电影', '电视剧']);
      expect(fetch.requestHeaders.first['X-Token'], 't1');

      final home = await client.list();
      expect(home.items.single.title, '样片');
      expect(home.items.single.poster, 'https://remote.example/p11.jpg');
      expect(home.items.single.group, '电影');
      expect(home.pageCount, 3);

      final page = await client.list(typeId: '1', page: 2);
      expect(page.items.single.title, '分类片');
      expect(page.pageCount, 3); // ceil(41/20)
      expect(fetch.requested('/category?tid=1&pg=2'), isTrue);
      expect(fetch.requested('ac=detail'), isFalse);

      final found = await client.search('样');
      expect(found.items.single.remoteId, '13');
    });

    test('detail keeps opaque episode ids, flag per source', () async {
      final client = SiteEngine.clientFor(site, fetch: fake().call);
      final entry = await client.detail(
        const MediaEntry(
          id: 'x',
          title: '样片',
          url: '',
          remoteId: '11',
          siteKey: 'src|remote',
        ),
      );
      expect(entry.episodes.length, 4);
      expect(entry.episodes.first.url, 'ep-1');
      expect(entry.episodes.first.flag, '线路A');
      expect(entry.episodes.first.needsResolve, isTrue);
      expect(entry.episodes.last.flag, '线路B');
      expect(entry.episodes.last.needsResolve, isFalse); // direct m3u8
    });

    test(
      'play: parse=0 direct, parse=1 extracted, parse=1 page kept',
      () async {
        final client = SiteEngine.clientFor(site, fetch: fake().call);
        const entry = MediaEntry(id: 'x', title: '样片', url: '');
        final direct = await client.play(
          entry,
          const Episode(
            name: '第1集',
            url: 'ep-1',
            flag: '线路A',
            needsResolve: true,
          ),
        );
        expect(direct.url, 'https://cdn.example/ep1.m3u8');
        expect(direct.needsResolve, isFalse);
        expect(direct.headers['Referer'], 'https://remote.example/');

        final extracted = await client.play(
          entry,
          const Episode(
            name: '第2集',
            url: 'ep-2',
            flag: '线路A',
            needsResolve: true,
          ),
        );
        expect(extracted.url, 'https://cdn.example/ep2.m3u8');
        expect(extracted.needsResolve, isFalse);

        final page = await client.play(
          entry,
          const Episode(
            name: '第3集',
            url: 'ep-3',
            flag: '线路A',
            needsResolve: true,
          ),
        );
        expect(page.url, 'https://remote.example/watch/ep3');
        expect(page.needsResolve, isTrue);
      },
    );
  });

  group('remote query style and fallback detection', () {
    test('MacCMS-like query protocol', () async {
      const site = VodSite(
        key: 'src|q',
        name: '查询站',
        api: 'https://q.example/api.php/provide/vod/',
        type: 3,
        sourceId: 'src',
      );
      final fetch = FakeFetch([
        (
          'ac=list',
          (_, _, _) => jsonBody({
            'class': [
              {'type_id': 5, 'type_name': '动漫'},
            ],
          }),
        ),
        (
          'ac=detail',
          (uri, _, _) => uri.queryParameters.containsKey('ids')
              ? jsonBody({
                  'list': [
                    {
                      'vod_id': 51,
                      'vod_name': '动漫片',
                      'vod_play_list': [
                        {
                          'from': '线1',
                          'urls': [
                            {'name': '第1集', 'url': 'play-51-1'},
                          ],
                        },
                      ],
                    },
                  ],
                })
              : jsonBody({
                  'list': [
                    {'vod_id': 51, 'vod_name': '动漫片'},
                  ],
                  'page': 1,
                  'pagecount': 2,
                }),
        ),
        route(
          'ac=play',
          jsonBody({'url': 'https://cdn.example/51.m3u8', 'parse': 0}),
        ),
      ]);
      final client = SiteEngine.clientFor(site, fetch: fetch.call);
      expect((await client.categories()).single.name, '动漫');
      final page = await client.list(typeId: '5');
      expect(page.items.single.title, '动漫片');
      final detail = await client.detail(page.items.single);
      expect(detail.episodes.single.url, 'play-51-1');
      expect(detail.episodes.single.flag, '线1');
      final played = await client.play(detail, detail.episodes.single);
      expect(played.url, 'https://cdn.example/51.m3u8');
      expect(fetch.requested('/home'), isFalse);
    });

    test('path 404 falls back to query shape', () async {
      const site = VodSite(
        key: 'src|fb',
        name: '回退站',
        api: 'https://fb.example/spider',
        type: 3,
        sourceId: 'src',
      );
      final fetch = FakeFetch([
        route(
          'ac=list',
          jsonBody({
            'class': [
              {'type_id': 1, 'type_name': '电影'},
            ],
          }),
        ),
      ]);
      final client = SiteEngine.clientFor(site, fetch: fetch.call);
      expect((await client.categories()).single.name, '电影');
      expect(fetch.requested('/spider/home'), isTrue); // tried path first
    });

    test('POST JSON action protocol', () async {
      const site = VodSite(
        key: 'src|post',
        name: 'POST站',
        api: 'https://post.example/endpoint',
        type: 3,
        sourceId: 'src',
      );
      final fetch = FakeFetch([
        route(
          '"action":"home"',
          jsonBody({
            'class': [
              {'type_id': 1, 'type_name': '电影'},
            ],
            'list': [
              {'vod_id': 1, 'vod_name': 'POST片'},
            ],
          }),
        ),
        route(
          '"action":"detail"',
          jsonBody({
            'list': [
              {
                'vod_id': 1,
                'vod_name': 'POST片',
                'vod_play_from': '线',
                'vod_play_url': r'第1集$p1',
              },
            ],
          }),
        ),
        route(
          '"action":"play"',
          jsonBody({'url': 'https://cdn.example/p1.mp4'}),
        ),
      ]);
      final client = SiteEngine.clientFor(site, fetch: fetch.call);
      expect((await client.categories()).single.name, '电影');
      final detail = await client.detail(
        const MediaEntry(id: 'x', title: 'POST片', url: '', remoteId: '1'),
      );
      final played = await client.play(detail, detail.episodes.single);
      expect(played.url, 'https://cdn.example/p1.mp4');
      expect(played.needsResolve, isFalse);
    });

    test('all shapes failing throws readable Chinese error', () async {
      const site = VodSite(
        key: 'src|dead',
        name: '死站',
        api: 'https://dead.example/spider',
        type: 3,
        sourceId: 'src',
      );
      final client = SiteEngine.clientFor(site, fetch: FakeFetch([]).call);
      await expectLater(
        client.categories(),
        throwsA(predicate((e) => e.toString().contains('远程站点'))),
      );
    });
  });

  group('xpath rule engine', () {
    final rule = {
      'ua': 'TestUA/1.0',
      'homeUrl': 'https://xp.example/',
      'cateNode': "//ul[@class='nav']/li",
      'cateName': '/a/text()',
      'cateId': '/a/@href',
      'cateIdR': r'/type/(\d+)\.html',
      'homeVodNode': "//div[@class='vod']/a",
      'homeVodName': '@title',
      'homeVodId': '@href',
      'homeVodIdR': r'/detail/(\d+)\.html',
      'homeVodImg': '/img/@data-src',
      'homeVodMark': "/span[@class='mark']/text()",
      'cateUrl': 'https://xp.example/type/{cateId}-{catePg}.html',
      'cateVodNode': "//div[@class='vod']/a",
      'cateVodName': '@title',
      'cateVodId': '@href',
      'cateVodIdR': r'/detail/(\d+)\.html',
      'cateVodImg': '/img/@data-src',
      'cateVodMark': "/span[@class='mark']/text()",
      'dtUrl': 'https://xp.example/detail/{id}.html',
      'dtNode': "//div[@class='detail']",
      'dtName': '//h1/text()',
      'dtImg': "//img[@class='cover']/@src",
      'dtCate': "//span[@class='cate']/text()",
      'dtYear': "//span[@class='year']/text()",
      'dtDesc': "//p[@class='desc']/text()",
      'dtFromNode': "//ul[@class='from']/li",
      'dtFromName': '/text()',
      'dtUrlNode': "//ul[@class='eps']",
      'dtUrlSubNode': '/li/a',
      'dtUrlId': '@href',
      'dtUrlIdR': r'/play/(.+)\.html',
      'dtUrlName': '/text()',
      'searchUrl': 'https://xp.example/search/{wd}-{catePg}.html',
      'scVodNode': "//div[@class='vod']/a",
      'scVodName': '@title',
      'scVodId': '@href',
      'scVodIdR': r'/detail/(\d+)\.html',
      'scVodImg': '/img/@data-src',
      'playUrl': 'https://xp.example/play/{playUrl}.html',
      'playUa': 'PlayUA/2.0',
    };
    final site = VodSite(
      key: 'src|xp',
      name: 'XPath站',
      api: 'csp_XPath',
      type: 3,
      sourceId: 'src',
      ext: jsonEncode(rule),
    );

    String vodDiv(int id, String title) =>
        '<div class="vod"><a title="$title" href="/detail/$id.html">'
        '<img data-src="/img/$id.jpg"><span class="mark">更新至2集</span>'
        '</a></div>';

    FakeFetch fake() => FakeFetch([
      route(
        'xp.example/type/1-1.html',
        '<html><body>${vodDiv(102, '分类片')}</body></html>',
      ),
      route(
        'xp.example/search/',
        '<html><body>${vodDiv(103, '搜到的片')}</body></html>',
      ),
      route(
        'xp.example/detail/101.html',
        '''<html><body><div class="detail"><h1>样片</h1>
<img class="cover" src="/img/big101.jpg">
<span class="cate">电影</span><span class="year">2026</span>
<p class="desc">简介文本</p></div>
<ul class="from"><li>线路A</li><li>线路B</li></ul>
<ul class="eps"><li><a href="/play/101-1-1.html">第1集</a></li>
<li><a href="/play/101-1-2.html">第2集</a></li></ul>
<ul class="eps"><li><a href="/play/101-2-1.html">第1集</a></li></ul>
</body></html>''',
      ),
      route(
        'xp.example/play/101-1-1.html',
        r'<script>var player_aaaa={"url":"https:\/\/cdn.example\/101.m3u8","from":"a"};</script>',
      ),
      route('xp.example/play/nope.html', '<html><body>无直链</body></html>'),
      route('xp.example/', '''<html><body><ul class="nav">
<li><a href="/type/1.html">电影</a></li>
<li><a href="/type/2.html">电视剧</a></li></ul>
${vodDiv(101, '样片')}</body></html>'''),
    ]);

    test('categories/home/list/search full flow', () async {
      final fetch = fake();
      final client = SiteEngine.clientFor(site, fetch: fetch.call);
      final cats = await client.categories();
      expect(cats.map((c) => '${c.id}:${c.name}'), ['1:电影', '2:电视剧']);
      expect(fetch.requestHeaders.first['User-Agent'], 'TestUA/1.0');

      final home = await client.list();
      expect(home.items.single.title, '样片');
      expect(home.items.single.remoteId, '101');
      expect(home.items.single.poster, 'https://xp.example/img/101.jpg');
      expect(home.items.single.description, '更新至2集');

      final cate = await client.list(typeId: '1');
      expect(cate.items.single.title, '分类片');
      expect(cate.hasMore, isTrue);

      final found = await client.search('样');
      expect(found.items.single.remoteId, '103');
    });

    test('detail episodes with flags, play extracts m3u8', () async {
      final fetch = fake();
      final client = SiteEngine.clientFor(site, fetch: fetch.call);
      final home = await client.list();
      final detail = await client.detail(home.items.single);
      expect(detail.title, '样片');
      expect(detail.poster, 'https://xp.example/img/big101.jpg');
      expect(detail.group, '电影');
      expect(detail.year, '2026');
      expect(detail.description, contains('简介文本'));
      expect(detail.episodes.length, 3);
      expect(detail.episodes.first.url, '101-1-1');
      expect(detail.episodes.first.flag, '线路A');
      expect(detail.episodes.first.needsResolve, isTrue);
      expect(detail.episodes.last.flag, '线路B');

      final played = await client.play(detail, detail.episodes.first);
      expect(played.url, 'https://cdn.example/101.m3u8');
      expect(played.needsResolve, isFalse);
      expect(played.headers['Referer'], 'https://xp.example/play/101-1-1.html');
      expect(played.headers['User-Agent'], 'PlayUA/2.0');
    });

    test('play without direct link throws readable error', () async {
      final client = SiteEngine.clientFor(site, fetch: fake().call);
      await expectLater(
        client.play(
          const MediaEntry(id: 'x', title: '样片', url: ''),
          const Episode(name: '第1集', url: 'nope', needsResolve: true),
        ),
        throwsA(predicate((e) => e.toString().contains('未能从播放页提取'))),
      );
    });

    test('cateManual and commented rule JSON from URL', () async {
      final manualSite = VodSite(
        key: 'src|manual',
        name: '手动分类',
        api: 'csp_XPath',
        type: 3,
        sourceId: 'src',
        ext: jsonEncode({
          'homeUrl': 'https://xp.example/',
          'cateManual': r'电影$1#电视剧$2',
        }),
      );
      final manualClient = SiteEngine.clientFor(
        manualSite,
        fetch: FakeFetch([]).call,
      );
      expect((await manualClient.categories()).map((c) => c.name), [
        '电影',
        '电视剧',
      ]);

      const urlSite = VodSite(
        key: 'src|ruleurl',
        name: '规则URL站',
        api: 'csp_XPath',
        type: 3,
        sourceId: 'src',
        ext: 'https://xp.example/rule.json',
      );
      final fetch = FakeFetch([
        route(
          'rule.json',
          '// 注释\n{"homeUrl":"https://xp.example/",/*x*/'
              r'"cateManual":"电影$1",}',
        ),
      ]);
      final client = SiteEngine.clientFor(urlSite, fetch: fetch.call);
      expect((await client.categories()).single.name, '电影');
    });
  });

  group('drpy static extraction', () {
    const jsWithHost = '''
var rule = {
  title: '测试',
  host: 'https://drpy.example',
  url: '/vodshow/fyclass--------fypage---.html',
  searchUrl: '/vodsearch/**----------fypage---.html',
  class_name: '电影&电视剧',
  class_url: '1&2',
  headers: {'User-Agent': 'DrpyUA'},
  lazy: 'js:return input'
};
''';
    const site = VodSite(
      key: 'src|drpy',
      name: 'drpy站',
      api: 'https://engine.example/drpy.min.js',
      type: 3,
      sourceId: 'src',
      ext: 'https://rules.example/site.js',
    );

    test('host probed to collect API and delegated', () async {
      final fetch = FakeFetch([
        route('rules.example/site.js', jsWithHost),
        route(
          'drpy.example/api.php/provide/vod/?ac=list',
          jsonBody({
            'class': [
              {'type_id': 1, 'type_name': '电影'},
            ],
            'list': [
              {'vod_id': 1, 'vod_name': '采集片'},
            ],
          }),
        ),
      ]);
      final client = SiteEngine.clientFor(site, fetch: fetch.call);
      expect((await client.categories()).single.name, '电影');
      // drpy headers ride along on probe/collect requests.
      expect(
        fetch.requestHeaders.any((h) => h['User-Agent'] == 'DrpyUA'),
        isTrue,
      );
    });

    test('no collect API: generic XPath scrape from templates', () async {
      final js = jsWithHost.replaceAll('drpy.example', 'gen.example');
      final fetch = FakeFetch([
        route('rules.example/site.js', js),
        route(
          'gen.example/vodshow/1--------1---.html',
          '<html><body><a title="片二" href="/voddetail/201.html">'
              '<img src="/img/201.jpg"></a></body></html>',
        ),
        route(
          'gen.example/voddetail/201.html',
          '<html><head><title>片二</title></head><body><h1>片二</h1>'
              '<a href="/vodplay/201-1.html">第1集</a></body></html>',
        ),
        route(
          'gen.example/vodplay/201-1.html',
          '<video src="https://cdn.example/201.m3u8"></video>',
        ),
      ]);
      final client = SiteEngine.clientFor(site, fetch: fetch.call);
      expect((await client.categories()).map((c) => c.name), ['电影', '电视剧']);
      final page = await client.list(typeId: '1');
      expect(page.items.single.title, '片二');
      final detail = await client.detail(page.items.single);
      expect(detail.episodes.single.name, '第1集');
      final played = await client.play(detail, detail.episodes.single);
      expect(played.url, 'https://cdn.example/201.m3u8');
    });

    test('computed host: refuses to execute JS with readable error', () async {
      const js =
          "var rule={title:'x',host:atob('aHR0cHM6Ly9l'),"
          "url:'/x/fyclass/fypage',lazy:'js:...'};";
      final fetch = FakeFetch([route('rules.example/site.js', js)]);
      final client = SiteEngine.clientFor(site, fetch: fetch.call);
      await expectLater(
        client.categories(),
        throwsA(predicate((e) => e.toString().contains('需要执行脚本'))),
      );
    });
  });

  group('collect probe', () {
    test('probeCollect finds JSON endpoint behind ext host', () async {
      const site = VodSite(
        key: 'src|probe',
        name: '探测站',
        api: 'csp_Something',
        type: 3,
        sourceId: 'src',
        ext: 'https://probe.example/',
      );
      final fetch = FakeFetch([
        route(
          'probe.example/api.php/provide/vod/at/json/?ac=list',
          jsonBody({
            'class': [
              {'type_id': 1, 'type_name': '电影'},
            ],
            'list': [],
          }),
        ),
      ]);
      final found = await SiteEngine.probeCollect(site, fetch: fetch.call);
      expect(found, isNotNull);
      expect(
        found!.probedApi,
        'https://probe.example/api.php/provide/vod/at/json/',
      );
      expect(found.probedType, 1);
      expect(found.kind, SiteKind.maccmsJson);
    });

    test('probeCollect finds XML endpoint, ext JSON host field', () async {
      final site = VodSite(
        key: 'src|xmlprobe',
        name: 'XML探测站',
        api: 'csp_Something',
        type: 3,
        sourceId: 'src',
        ext: jsonEncode({'url': 'https://xml.example'}),
      );
      final fetch = FakeFetch([
        route(
          'xml.example/api.php/provide/vod/at/xml/?ac=list',
          '<?xml version="1.0"?><rss><class><ty id="1">电影</ty></class>'
              '<list page="1" pagecount="1"></list></rss>',
        ),
      ]);
      final found = await SiteEngine.probeCollect(site, fetch: fetch.call);
      expect(found!.probedType, 0);
      expect(found.kind, SiteKind.maccmsXml);
    });

    test('probeCollect returns null when nothing answers', () async {
      const site = VodSite(
        key: 'src|none',
        name: '无接口站',
        api: 'csp_Something',
        type: 3,
        sourceId: 'src',
        ext: 'https://none.example/',
      );
      final found = await SiteEngine.probeCollect(
        site,
        fetch: FakeFetch([]).call,
      );
      expect(found, isNull);
    });

    test('collectProbe client delegates after probing', () async {
      const site = VodSite(
        key: 'src|cp',
        name: '探测客户端站',
        api: 'csp_Something',
        type: 3,
        sourceId: 'src',
        ext: 'https://cp.example/',
      );
      final fetch = FakeFetch([
        route(
          'cp.example/api.php/provide/vod/?ac=list',
          jsonBody({
            'class': [
              {'type_id': 1, 'type_name': '电影'},
            ],
            'list': [],
          }),
        ),
      ]);
      final client = SiteEngine.clientFor(site, fetch: fetch.call);
      expect((await client.categories()).single.name, '电影');
    });

    test('ext rule JSON switches collectProbe to XPath engine', () async {
      const site = VodSite(
        key: 'src|switch',
        name: '切换站',
        api: 'csp_Foo',
        type: 3,
        sourceId: 'src',
        ext: 'https://rules.example/x.json',
      );
      final fetch = FakeFetch([
        route(
          'rules.example/x.json',
          jsonEncode({
            'homeUrl': 'https://xp.example/',
            'cateManual': r'电影$1',
            'cateUrl': 'https://xp.example/type/{cateId}.html',
          }),
        ),
      ]);
      final client = SiteEngine.clientFor(site, fetch: fetch.call);
      expect((await client.categories()).single.name, '电影');
    });
  });

  group('unsupported kinds', () {
    test('jar and unknown throw readable errors', () {
      const jar = VodSite(
        key: 'src|jar',
        name: 'jar站',
        api: 'csp_PureJar',
        type: 3,
        sourceId: 'src',
      );
      expect(
        () => SiteEngine.clientFor(jar, fetch: FakeFetch([]).call),
        throwsA(predicate((e) => e.toString().contains('jar'))),
      );
      const unknown = VodSite(
        key: 'src|u',
        name: '未知站',
        api: 'whatever',
        type: 9,
        sourceId: 'src',
      );
      expect(
        () => SiteEngine.clientFor(unknown, fetch: FakeFetch([]).call),
        throwsA(predicate((e) => e.toString().contains('不支持'))),
      );
    });
  });
}
