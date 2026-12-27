import 'dart:convert';
import 'dart:io' show GZipCodec;

import 'package:fast_gbk/fast_gbk.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/content_decoder.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/parsers/m3u_parser.dart';
import 'package:mochiplay/parsers/source_adapter.dart';
import 'package:mochiplay/parsers/text_parser.dart';
import 'package:mochiplay/parsers/xml_catalog_parser.dart';

void main() {
  group('M3uParser dirty data', () {
    test('single quotes, no quotes, missing comma, CRLF, suffixes', () {
      const content =
          "#EXTM3U\r\n"
          "\r\n"
          "#EXTINF:-1 tvg-id='cctv1' group-title=央视 tvg-name='CCTV-1'\r\n"
          "https://x/cctv1.m3u8\r\n"
          '#EXTINF:-1 group-title="卫视",湖南卫视\n'
          'https://x/hunan.m3u8\$HD\n'
          '#EXTINF:-1,浙江卫视\n'
          'https://x/zj.m3u8|User-Agent=MyUA/2.0|Referer=https://ref.example/\n'
          'relative/path.m3u8\n';
      final entries = M3uParser.parse(
        content,
        base: Uri.parse('https://cdn.example.com/list/index.m3u'),
      );
      expect(entries, hasLength(4));
      expect(entries[0].title, 'CCTV-1');
      expect(entries[0].group, '央视');
      expect(entries[0].tvgId, 'cctv1');
      expect(entries[1].url, 'https://x/hunan.m3u8');
      expect(entries[2].headers['User-Agent'], 'MyUA/2.0');
      expect(entries[2].headers['Referer'], 'https://ref.example/');
      expect(entries[3].url, 'https://cdn.example.com/list/relative/path.m3u8');
    });
  });

  group('TextParser', () {
    test('genre headers, comma/dollar/bare-url lines', () {
      const content = '''
央视,#genre#
CCTV-1,https://x/cctv1.m3u8
CCTV-2\$https://x/cctv2.m3u8
卫视,#genre#
湖南卫视 https://x/hunan.m3u8
https://x/standalone.m3u8
''';
      final entries = TextParser.parse(content);
      expect(entries, hasLength(4));
      expect(entries[0].group, '央视');
      expect(entries[1].title, 'CCTV-2');
      expect(entries[2].group, '卫视');
      expect(entries[2].title, '湖南卫视');
      expect(entries[3].group, '卫视');
      expect(TextParser.looksLikeText(content), isTrue);
    });
  });

  group('JsonCatalogParser MacCMS / TVBox / dirty JSON', () {
    test('MacCMS class mapping and multi-source backup lines', () {
      const content = '''
{"code":1,"class":[{"type_id":1,"type_name":"电影"},{"type_id":2,"type_name":"电视剧"}],
 "list":[{"vod_name":"示例剧","vod_pic":"https://x/p.jpg","type_id":2,
   "vod_play_from":"源A\$\$\$源B",
   "vod_play_url":"第1集\$https://a/1.m3u8#第2集\$https://a/2.m3u8\$\$\$第1集\$https://b/1.m3u8#第2集\$https://b/2.m3u8"}]}''';
      final result = JsonCatalogParser.parseDetailed(content);
      expect(result.formatLabel, contains('MacCMS'));
      expect(result.entries, hasLength(1));
      final e = result.entries.first;
      expect(e.group, '电视剧');
      expect(e.episodes, hasLength(2));
      expect(e.episodes.first.lines, ['https://a/1.m3u8', 'https://b/1.m3u8']);
    });

    test('TVBox lives extracted, sites noted, spider declared', () {
      const content = '''
{"spider":"https://x/spider.jar",
 "sites":[{"key":"a","name":"站点A","api":"https://api.example.com","type":1}],
 "lives":[{"name":"直播","channels":[
   {"name":"CCTV-1","urls":["https://x/1.m3u8","https://y/1.m3u8"]}]},
  {"name":"远程列表","url":"https://x/live.m3u"}]}''';
      final result = JsonCatalogParser.parseDetailed(content);
      expect(result.formatLabel, 'TVBox 配置');
      expect(result.entries, hasLength(2));
      expect(result.entries.first.kind, MediaKind.live);
      expect(result.entries.first.episodes.first.alternates, [
        'https://y/1.m3u8',
      ]);
      expect(result.notes.join(), contains('Spider jar 支持'));
    });

    test('tolerates BOM, JSONP junk and trailing commas', () {
      const content =
          '﻿callback({"items":[{"title":"片","url":"https://x/a.mp4",},]});';
      final entries = JsonCatalogParser.parse(content);
      expect(entries, hasLength(1));
      expect(entries.first.title, '片');
    });
  });

  group('XmlCatalogParser', () {
    test('MacCMS XML with backup dd sources', () {
      const content = '''
<?xml version="1.0" encoding="utf-8"?>
<rss version="5.0"><list>
<video><name>示例电影</name><pic>https://x/p.jpg</pic><type>电影</type>
<dl><dd flag="a">正片\$https://a/movie.m3u8</dd>
<dd flag="b">正片\$https://b/movie.m3u8</dd></dl></video>
</list></rss>''';
      final entries = XmlCatalogParser.parse(content);
      expect(entries, hasLength(1));
      expect(entries.first.title, '示例电影');
      expect(entries.first.episodes.first.lines, [
        'https://a/movie.m3u8',
        'https://b/movie.m3u8',
      ]);
    });

    test('RSS enclosure', () {
      const content = '''
<rss version="2.0"><channel><item><title>节目一</title>
<enclosure url="https://x/ep1.mp4" type="video/mp4"/></item></channel></rss>''';
      final entries = XmlCatalogParser.parse(content);
      expect(entries, hasLength(1));
      expect(entries.first.url, 'https://x/ep1.mp4');
    });
  });

  group('ContentDecoder', () {
    test('gzip body', () {
      final bytes = GZipCodec().encode(utf8.encode('#EXTM3U\n频道'));
      expect(ContentDecoder.decode(bytes), contains('#EXTM3U'));
    });

    test('GBK body with wrong/missing content type', () {
      final bytes = gbk.encode('央视,#genre#\nCCTV-1,https://x/1.m3u8');
      expect(ContentDecoder.decode(bytes), contains('央视'));
      expect(
        ContentDecoder.decode(bytes, contentType: 'text/plain; charset=gbk'),
        contains('央视'),
      );
    });

    test('UTF-8 BOM stripped', () {
      expect(ContentDecoder.decode(utf8.encode('﻿{"a":1}')), '{"a":1}');
    });
  });

  group('SourceAdapters v2', () {
    test('auto-detects text list and TVBox, reports format label', () {
      final text = SourceAdapters.parse(
        '央视,#genre#\nCCTV-1,https://x/1.m3u8\nCCTV-2,https://x/2.m3u8',
        sourceId: 's',
        url: Uri.parse('https://x/list.txt?token=1'),
      );
      expect(text.formatLabel, '文本频道列表');
      expect(text.entries, hasLength(2));

      final tvbox = SourceAdapters.parse(
        '{"sites":[],"lives":[{"name":"L","url":"https://x/live.m3u"}]}',
        sourceId: 's',
        url: Uri.parse('https://x/config.json'),
      );
      expect(tvbox.formatLabel, 'TVBox 配置');
      expect(tvbox.entries, hasLength(1));
    });

    test('base64-encoded TVBox config', () {
      final encoded = base64Encode(
        utf8.encode(
          '{"sites":[],"lives":[{"name":"L","url":"https://x/live.m3u"}]}'
          '${' ' * 40}',
        ),
      );
      final result = SourceAdapters.parse(
        encoded,
        sourceId: 's',
        url: Uri.parse('https://x/cfg'),
      );
      expect(result.entries, hasLength(1));
    });

    test('unknown format error includes content preview', () {
      expect(
        () => SourceAdapters.parse(
          '<html><body>404 not found</body></html>',
          sourceId: 's',
          url: Uri.parse('https://x/'),
        ),
        throwsA(
          predicate(
            (e) => e.toString().contains('404 not found'),
            'preview in message',
          ),
        ),
      );
    });
  });
}
