import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/spider_jar.dart';

const _site = VodSite(
  key: 'src|jar1',
  name: 'Jar站',
  api: 'csp_Demo',
  type: 3,
  sourceId: 'src',
  ext: 'ext-value',
  jarUrl: 'https://example.com/spider.jar',
  jarMd5: '0123456789abcdef0123456789abcdef',
);

const _homeJson = '''
{"class":[{"type_id":"1","type_name":"电影"},{"type_id":2,"type_name":"电视剧"}],
 "list":[{"vod_id":"a1","vod_name":"样片","vod_pic":"https://x/p.jpg",
          "type_id":"1","vod_year":"2026","vod_remarks":"更新至第3集"}],
 "page":1,"pagecount":1}
''';

String _detailJson() => jsonEncode({
  'list': [
    {
      'vod_id': 'a1',
      'vod_name': '样片',
      'vod_pic': 'https://x/p.jpg',
      'vod_content': '<p>简介</p>',
      'vod_play_from': r'线路A$$$线路B',
      'vod_play_url':
          r'第1集$id-a1$$$第1集$id-b1#第2集$id-b2|User-Agent=DemoUA',
    },
  ],
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SpiderJarParser', () {
    test('categories + home page from homeContent JSON', () {
      final cats = SpiderJarParser.parseCategories(_homeJson);
      expect(cats.map((c) => c.name), ['电影', '电视剧']);
      expect(cats[1].id, '2');

      final page = SpiderJarParser.parsePage(_homeJson, _site);
      expect(page.items.single.title, '样片');
      expect(page.items.single.remoteId, 'a1');
      expect(page.items.single.group, '电影');
      expect(page.items.single.description, '更新至第3集');
      expect(page.categories.length, 2);
      expect(page.hasMore, isFalse);
    });

    test('category page keeps pagecount; missing pagecount pages on', () {
      final page = SpiderJarParser.parsePage(
        '{"page":2,"pagecount":5,"list":[{"vod_id":7,"vod_name":"x"}]}',
        _site,
        requestedPage: 2,
      );
      expect(page.page, 2);
      expect(page.pageCount, 5);
      expect(page.items.single.remoteId, '7');

      final noCount = SpiderJarParser.parsePage(
        '{"list":[{"vod_id":"1","vod_name":"x"}]}',
        _site,
        requestedPage: 3,
      );
      expect(noCount.pageCount, 4);
    });

    test('detail episodes keep per-source flags and needsResolve', () {
      final entry = SpiderJarParser.parseDetail(_detailJson(), _site)!;
      expect(entry.description, '简介');
      expect(entry.episodes.length, 3);
      expect(entry.episodes[0].flag, '线路A');
      expect(entry.episodes[0].url, 'id-a1');
      expect(entry.episodes[1].flag, '线路B');
      expect(entry.episodes[2].name, '第2集');
      expect(entry.episodes[2].url, 'id-b2');
      expect(entry.episodes[2].headers['User-Agent'], 'DemoUA');
      expect(entry.episodes.every((e) => e.needsResolve), isTrue);
    });

    test('play parse=0 is a direct stream with headers', () {
      const ep = Episode(
        name: '第1集',
        url: 'id-a1',
        flag: '线路A',
        needsResolve: true,
      );
      final resolved = SpiderJarParser.parsePlay(
        '{"parse":0,"url":"https://cdn.example.com/a.m3u8",'
        '"header":{"Referer":"https://example.com/"}}',
        ep,
      );
      expect(resolved.url, 'https://cdn.example.com/a.m3u8');
      expect(resolved.needsResolve, isFalse);
      expect(resolved.headers['Referer'], 'https://example.com/');
      expect(resolved.flag, '线路A');
    });

    test('play parse=1 stays needsResolve for a parse interface', () {
      const ep = Episode(name: '第1集', url: 'id-a1', needsResolve: true);
      final resolved = SpiderJarParser.parsePlay(
        '{"parse":1,"url":"https://example.com/play/a1.html"}',
        ep,
      );
      expect(resolved.needsResolve, isTrue);
      expect(resolved.url, 'https://example.com/play/a1.html');
    });

    test('play without parse flag: direct media resolves, page does not', () {
      const ep = Episode(name: '第1集', url: 'id-a1', needsResolve: true);
      expect(
        SpiderJarParser.parsePlay(
          '{"url":"https://cdn.example.com/a.mp4?token=1"}',
          ep,
        ).needsResolve,
        isFalse,
      );
      expect(
        SpiderJarParser.parsePlay(
          '{"url":"https://example.com/watch/1"}',
          ep,
        ).needsResolve,
        isTrue,
      );
      // Bare URL reply from a minimal spider.
      final bare = SpiderJarParser.parsePlay(
        'https://cdn.example.com/b.m3u8',
        ep,
      );
      expect(bare.needsResolve, isFalse);
    });

    test('tolerant decoding: empty, bare list, garbage', () {
      expect(SpiderJarParser.parsePage('', _site).items, isEmpty);
      final bare = SpiderJarParser.parsePage(
        '[{"vod_id":"1","vod_name":"x"}]',
        _site,
      );
      expect(bare.items.single.title, 'x');
      expect(
        () => SpiderJarParser.parsePage('<html>nope</html>', _site),
        throwsFormatException,
      );
      expect(
        () => SpiderJarParser.parsePlay(
          '{"parse":0}',
          const Episode(name: 'x', url: 'y', needsResolve: true),
        ),
        throwsException,
      );
    });
  });

  group('SpiderJarService + SpiderJarClient (mock channel)', () {
    const channel = MethodChannel('mochiplay/spider_jar');
    final calls = <MethodCall>[];
    var playerShouldFail = false;

    setUp(() {
      calls.clear();
      playerShouldFail = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            final args = (call.arguments as Map).cast<String, dynamic>();
            switch (call.method) {
              case 'ensureJar':
                expect(args['url'], _site.jarUrl);
                expect(args['md5'], _site.jarMd5);
                return {
                  'ok': true,
                  'path': '/data/spider_jars/demo.jar',
                  'md5Actual': _site.jarMd5,
                  'cached': true,
                };
              case 'jarInfo':
                return {'cached': false, 'path': null, 'md5Actual': null};
              case 'clearCache':
                return {'ok': true};
              case 'proxyInfo':
                return {'url': 'http://127.0.0.1:9978/proxy', 'port': 9978};
              case 'call':
                expect(args['jarPath'], '/data/spider_jars/demo.jar');
                expect(args['api'], 'csp_Demo');
                expect(args['ext'], 'ext-value');
                expect(args['siteKey'], _site.key);
                final methodArgs = (args['args'] as Map)
                    .cast<String, dynamic>();
                switch (args['method']) {
                  case 'homeContent':
                    return {'result': _homeJson};
                  case 'homeVideoContent':
                    return {'result': ''}; // unimplemented spider
                  case 'categoryContent':
                    expect(methodArgs['tid'], '2');
                    expect(methodArgs['pg'], 1);
                    return {
                      'result':
                          '{"page":1,"pagecount":3,"list":'
                          '[{"vod_id":"c1","vod_name":"分类片"}]}',
                    };
                  case 'searchContent':
                    expect(methodArgs['key'], '样');
                    return {
                      'result': '{"list":[{"vod_id":"a1","vod_name":"样片"}]}',
                    };
                  case 'detailContent':
                    expect(methodArgs['ids'], ['a1']);
                    return {'result': _detailJson()};
                  case 'playerContent':
                    if (playerShouldFail) {
                      throw PlatformException(
                        code: 'spider_error',
                        message: 'spider 方法 csp_Demo.playerContent 执行失败',
                      );
                    }
                    expect(methodArgs['flag'], '线路A');
                    expect(methodArgs['id'], 'id-a1');
                    return {
                      'result':
                          '{"parse":0,"url":"https://cdn.example.com/a.m3u8"}',
                    };
                }
            }
            return null;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('service wrappers map replies', () async {
      final service = SpiderJarService(channel);
      final info = await service.ensureJar(_site.jarUrl, _site.jarMd5);
      expect(info.path, '/data/spider_jars/demo.jar');
      expect(info.cached, isTrue);
      expect(await service.jarInfo(_site.jarUrl, _site.jarMd5), isNull);
      await service.clearCache();
      expect(await service.proxyInfo(), 'http://127.0.0.1:9978/proxy');
      expect(calls.map((c) => c.method), [
        'ensureJar',
        'jarInfo',
        'clearCache',
        'proxyInfo',
      ]);
    });

    test('client browses home/category/search/detail/play, jar ensured once',
        () async {
      final client = SpiderJarClient(
        _site,
        service: SpiderJarService(channel),
      );
      final cats = await client.categories();
      expect(cats.map((c) => c.name), ['电影', '电视剧']);

      // homeVideoContent empty -> homeContent list fallback (cached).
      final home = await client.list();
      expect(home.items.single.title, '样片');

      final category = await client.list(typeId: '2');
      expect(category.items.single.title, '分类片');
      expect(category.pageCount, 3);

      final found = await client.search('样');
      expect(found.items.single.remoteId, 'a1');

      final detail = await client.detail(home.items.single);
      expect(detail.episodes.length, 3);
      expect(detail.episodes.first.flag, '线路A');

      final episode = await client.play(detail, detail.episodes.first);
      expect(episode.url, 'https://cdn.example.com/a.m3u8');
      expect(episode.needsResolve, isFalse);

      expect(calls.where((c) => c.method == 'ensureJar').length, 1);
      expect(
        calls
            .where((c) => c.method == 'call')
            .map((c) => (c.arguments as Map)['method']),
        [
          'homeContent',
          'homeVideoContent',
          'categoryContent',
          'searchContent',
          'detailContent',
          'playerContent',
        ],
      );
    });

    test('play falls back to direct URL when playerContent fails', () async {
      playerShouldFail = true;
      final client = SpiderJarClient(
        _site,
        service: SpiderJarService(channel),
      );
      const entry = MediaEntry(id: 'x', title: 't', url: '');
      const episode = Episode(
        name: '第1集',
        url: 'https://cdn.example.com/direct.m3u8',
        flag: '线路A',
        needsResolve: true,
      );
      final resolved = await client.play(entry, episode);
      expect(resolved.needsResolve, isFalse);
      expect(resolved.url, episode.url);
    });

    test('empty jarUrl throws a readable error', () async {
      const noJar = VodSite(
        key: 'k',
        name: '无jar站',
        api: 'csp_Demo',
        type: 3,
      );
      final client = SpiderJarClient(
        noJar,
        service: SpiderJarService(channel),
      );
      await expectLater(
        client.categories(),
        throwsA(
          predicate(
            (e) => e.toString().contains('配置未声明 spider jar 地址'),
          ),
        ),
      );
    });
  });
}
