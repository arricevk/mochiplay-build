import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/services/maccms.dart';

const _jsonSite = VodSite(
  key: 'src|site1',
  name: '测试站',
  api: 'https://example.com/api.php/provide/vod/',
  type: 1,
  sourceId: 'src',
);
const _xmlSite = VodSite(
  key: 'src|site0',
  name: 'XML站',
  api: 'https://example.com/api.php/provide/vod/at/xml/',
  type: 0,
  sourceId: 'src',
);

void main() {
  group('MacCMS JSON API', () {
    test('categories from ac=list', () {
      final cats = MacCmsParser.parseJsonCategories(
        '{"code":1,"class":[{"type_id":1,"type_name":"电影"},'
        '{"type_id":2,"type_name":"电视剧"}]}',
      );
      expect(cats.length, 2);
      expect(cats.first.name, '电影');
    });

    test('list page: poster/group/pagecount, episodes lazy', () {
      final page = MacCmsParser.parseJsonPage(
        '{"code":1,"page":2,"pagecount":9,"class":'
        '[{"type_id":1,"type_name":"电影"}],"list":['
        '{"vod_id":42,"vod_name":"样片","vod_pic":"https://x/p.jpg",'
        '"type_id":1,"vod_year":"2026","vod_score":"8.5"}]}',
        _jsonSite,
      );
      expect(page.page, 2);
      expect(page.pageCount, 9);
      expect(page.hasMore, isTrue);
      final item = page.items.single;
      expect(item.title, '样片');
      expect(item.group, '电影');
      expect(item.poster, 'https://x/p.jpg');
      expect(item.remoteId, '42');
      expect(item.episodes, isEmpty); // detail loads on tap
    });

    test('detail: multi-source play_url aligned into backup lines', () {
      final page = MacCmsParser.parseJsonPage(
        '{"code":1,"page":1,"pagecount":1,"list":[{'
        '"vod_id":7,"vod_name":"剧","type_name":"电视剧",'
        '"vod_play_from":"线路A\$\$\$线路B",'
        '"vod_play_url":"第1集\$https://a/1.m3u8#第2集\$https://a/2.m3u8'
        '\$\$\$第1集\$https://b/1.m3u8#第2集\$https://b/2.m3u8",'
        '"vod_content":"<p>简介</p>"}]}',
        _jsonSite,
      );
      final item = page.items.single;
      expect(item.episodes.length, 2);
      expect(item.episodes.first.url, 'https://a/1.m3u8');
      expect(item.episodes.first.alternates, ['https://b/1.m3u8']);
      expect(item.description, '简介');
    });

    test('client builds ac/t/pg/wd/ids urls preserving base query', () async {
      final seen = <Uri>[];
      final client = MacCmsClient(
        const VodSite(
          key: 'k',
          name: 'n',
          api: 'https://example.com/api.php?from=tvbox',
          type: 1,
        ),
        fetch: (uri) async {
          seen.add(uri);
          return '{"code":1,"page":1,"pagecount":1,"list":[]}';
        },
      );
      await client.list(typeId: '3', page: 2);
      await client.search('功夫', page: 1);
      expect(seen[0].queryParameters['ac'], 'detail');
      expect(seen[0].queryParameters['t'], '3');
      expect(seen[0].queryParameters['pg'], '2');
      expect(seen[0].queryParameters['from'], 'tvbox');
      expect(seen[1].queryParameters['wd'], '功夫');
    });
  });

  group('MacCMS XML API (type=0)', () {
    const xml = '''<?xml version="1.0" encoding="utf-8"?>
<rss version="5.0"><list page="1" pagecount="4">
<video><id>9</id><name>XML片</name><type>动作片</type><pic>https://x/a.jpg</pic>
<year>2025</year><des>描述</des>
<dl><dd flag="线路A">第1集\$https://a/1.m3u8#第2集\$https://a/2.m3u8</dd>
<dd flag="线路B">第1集\$https://b/1.m3u8</dd></dl></video>
</list><class><ty id="5">动作片</ty><ty id="6">喜剧片</ty></class></rss>''';

    test('categories + page + dd backup lines', () {
      final cats = MacCmsParser.parseXmlCategories(xml);
      expect(cats.map((c) => c.name), ['动作片', '喜剧片']);
      final page = MacCmsParser.parseXmlPage(xml, _xmlSite);
      expect(page.pageCount, 4);
      final item = page.items.single;
      expect(item.title, 'XML片');
      expect(item.group, '动作片');
      expect(item.episodes.length, 2);
      expect(item.episodes.first.alternates, ['https://b/1.m3u8']);
    });
  });

  group('TVBox sites extraction', () {
    test('type=1/0 supported, type=3 spider unsupported', () {
      final r = JsonCatalogParser.parseDetailed(
        '{"sites":['
        '{"key":"a","name":"JSON站","type":1,"api":"https://x/api"},'
        '{"key":"b","name":"XML站","type":0,"api":"https://y/api"},'
        '{"key":"c","name":"爬虫站","type":3,"api":"csp_X"}],'
        '"lives":[]}',
        sourceId: 'src',
      );
      expect(r.sites.length, 3);
      expect(r.sites.where((s) => s.supported).length, 2);
      expect(r.sites.last.unsupportedReason, contains('spider'));
      expect(r.notes.join(), contains('已接入点播页'));
    });
  });

  group('malformed site data never crashes', () {
    test('numeric vod_id, missing play_url, relative poster', () {
      final page = MacCmsParser.parseJsonPage(
        '{"page":"1","pagecount":null,"list":['
        '{"vod_id":123,"vod_name":"片A","vod_pic":"/up/a.jpg"},'
        '{"vod_id":null,"vod_name":456,"vod_play_url":null},'
        '"junk",42,null,'
        '{"vod_name":"片B","vod_play_url":"第1集\$https://x/1.m3u8"}]}',
        _jsonSite,
      );
      expect(page.items.length, 3);
      expect(page.items.first.remoteId, '123');
      expect(page.items.first.poster, 'https://example.com/up/a.jpg');
      expect(page.items.last.episodes.length, 1);
    });
    test('list as map / top-level list / garbage', () {
      expect(
        MacCmsParser.parseJsonPage('[{"vod_name":"X"}]', _jsonSite).items.length,
        1,
      );
      expect(
        MacCmsParser.parseJsonPage('{"list":{}}', _jsonSite).items,
        isEmpty,
      );
      expect(
        () => MacCmsParser.parseJsonPage('<html>404</html>', _jsonSite),
        throwsFormatException,
      );
      expect(
        () => MacCmsParser.parseXmlPage('not xml at all', _xmlSite),
        throwsFormatException,
      );
      expect(MacCmsParser.parseXmlCategories('garbage'), isEmpty);
    });
  });
}
