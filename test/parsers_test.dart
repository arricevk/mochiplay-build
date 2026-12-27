import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/parsers/m3u_parser.dart';
import 'package:mochiplay/parsers/source_adapter.dart';
import 'package:mochiplay/parsers/web_scraper.dart';
import 'package:mochiplay/parsers/xmltv_parser.dart';

void main() {
  group('M3uParser', () {
    const content = '''
#EXTM3U
#EXTINF:-1 tvg-id="cctv1" tvg-logo="https://example.com/cctv1.png" group-title="央视",CCTV-1 综合
https://example.com/cctv1.m3u8
#EXTINF:-1 group-title="卫视,高清",湖南卫视
#EXTVLCOPT:http-user-agent=MyAgent/1.0
https://example.com/hunan.m3u8
#EXTGRP:地方台
#EXTINF:-1,无分组频道
https://example.com/local.m3u8
''';

    test('parses channels with attributes', () {
      final entries = M3uParser.parse(content, sourceId: 's1');
      expect(entries, hasLength(3));
      expect(entries[0].title, 'CCTV-1 综合');
      expect(entries[0].tvgId, 'cctv1');
      expect(entries[0].poster, 'https://example.com/cctv1.png');
      expect(entries[0].group, '央视');
      expect(entries[0].isLive, isTrue);
    });

    test('handles commas inside quoted group titles', () {
      final entries = M3uParser.parse(content);
      expect(entries[1].title, '湖南卫视');
      expect(entries[1].group, '卫视,高清');
      expect(entries[1].headers['User-Agent'], 'MyAgent/1.0');
    });

    test('uses EXTGRP as fallback group', () {
      final entries = M3uParser.parse(content);
      expect(entries[2].group, '地方台');
    });
  });

  group('JsonCatalogParser', () {
    test('parses canonical schema with episodes', () {
      const content = '''
{"name":"片库","items":[
  {"title":"电影A","poster":"https://x/p.jpg","year":2024,"rating":"8.0",
   "group":"电影","episodes":[{"name":"第1集","url":"https://x/1.m3u8"},
                              {"name":"第2集","url":"https://x/2.m3u8"}]}
]}''';
      final entries = JsonCatalogParser.parse(content);
      expect(entries, hasLength(1));
      expect(entries.first.title, '电影A');
      expect(entries.first.episodes, hasLength(2));
      expect(entries.first.url, 'https://x/1.m3u8');
      expect(entries.first.kind, MediaKind.vod);
    });

    test('accepts bare list and alternate field names', () {
      const content = '''
[{"vod_name":"剧集B","vod_pic":"https://x/b.jpg","type_name":"电视剧",
  "vod_play_url":"第1集\$https://x/b1.m3u8#第2集\$https://x/b2.m3u8"}]''';
      final entries = JsonCatalogParser.parse(content);
      expect(entries, hasLength(1));
      expect(entries.first.title, '剧集B');
      expect(entries.first.group, '电视剧');
      expect(entries.first.episodes.map((e) => e.name), ['第1集', '第2集']);
    });

    test('skips items without playable urls', () {
      const content =
          '{"list":[{"title":"无链接"},{"title":"有链接","url":"https://x/a.mp4"}]}';
      final entries = JsonCatalogParser.parse(content);
      expect(entries, hasLength(1));
      expect(entries.first.title, '有链接');
    });
  });

  group('XmltvParser', () {
    const content = '''
<?xml version="1.0" encoding="UTF-8"?>
<tv>
  <channel id="cctv1"><display-name>CCTV-1</display-name></channel>
  <programme start="20261226190000 +0800" stop="20261226193000 +0800" channel="cctv1">
    <title>新闻联播</title><desc>晚间新闻</desc>
  </programme>
  <programme start="20261226193000 +0800" stop="20261226200000 +0800" channel="cctv1">
    <title>天气预报</title>
  </programme>
</tv>''';

    test('parses programmes keyed by channel', () {
      final epg = XmltvParser.parse(content);
      expect(epg['cctv1'], hasLength(2));
      expect(epg['cctv1']!.first.title, '新闻联播');
      expect(epg['cctv1']!.first.description, '晚间新闻');
    });

    test('converts timezone offsets to local time', () {
      final dt = XmltvParser.parseXmltvTime('20261226190000 +0800');
      expect(dt, isNotNull);
      expect(dt!.toUtc().hour, 11);
    });
  });

  group('WebScraper', () {
    test('extracts og:video, source tags and bare m3u8 links', () {
      const html = '''
<html><head>
<title>示例视频页</title>
<meta property="og:title" content="我的视频">
<meta property="og:image" content="/cover.jpg">
<meta property="og:video" content="https://cdn.example.com/movie.mp4">
</head><body>
<video poster="p.jpg"><source src="/streams/live.m3u8" type="application/x-mpegURL"></video>
<script>var u = "https:\\/\\/cdn.example.com\\/vod\\/index.m3u8?token=1";</script>
</body></html>''';
      final found = WebScraper.extract(
        html,
        Uri.parse('https://example.com/watch/1'),
      );
      final urls = found.map((c) => c.url).toList();
      expect(urls, contains('https://cdn.example.com/movie.mp4'));
      expect(urls, contains('https://example.com/streams/live.m3u8'));
      expect(urls, contains('https://cdn.example.com/vod/index.m3u8?token=1'));
      // HLS candidates rank before MP4.
      expect(found.first.kindLabel, 'HLS');
      expect(found.first.title, '我的视频');
      expect(found.first.poster, 'https://example.com/cover.jpg');
    });

    test('extracts JSON-LD VideoObject contentUrl', () {
      const html = '''
<script type="application/ld+json">
{"@type":"VideoObject","name":"LD视频","contentUrl":"https://cdn.example.com/ld.mp4"}
</script>''';
      final found = WebScraper.extract(html, Uri.parse('https://example.com/'));
      expect(found, hasLength(1));
      expect(found.first.title, 'LD视频');
    });

    test('returns empty for pages without video', () {
      final found = WebScraper.extract(
        '<html><body>纯文本</body></html>',
        Uri.parse('https://example.com/'),
      );
      expect(found, isEmpty);
    });
  });

  group('SourceAdapters', () {
    test('auto-detects format by content', () {
      final m3u = SourceAdapters.parse(
        '#EXTM3U\n#EXTINF:-1,频道\nhttps://x/a.m3u8',
        sourceId: 's',
        url: Uri.parse('https://x/list.txt'),
      );
      expect(m3u.entries, hasLength(1));

      final json = SourceAdapters.parse(
        '[{"title":"片","url":"https://x/a.mp4"}]',
        sourceId: 's',
        url: Uri.parse('https://x/api'),
      );
      expect(json.entries, hasLength(1));
    });

    test('throws on unknown format', () {
      expect(
        () => SourceAdapters.parse(
          'hello world',
          sourceId: 's',
          url: Uri.parse('https://x/'),
        ),
        throwsFormatException,
      );
    });
  });
}
