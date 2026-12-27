import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/parsers/m3u_parser.dart';
import 'package:mochiplay/parsers/text_parser.dart';
import 'package:mochiplay/parsers/url_normalizer.dart';

String thunderOf(String url) =>
    'thunder://${base64Encode(utf8.encode('AA${url}ZZ'))}';

void main() {
  group('normalizePlayUrl wrappers', () {
    test('thunder:// base64 AA..ZZ', () {
      expect(
        normalizePlayUrl('thunder://QUFodHRwczovL2V4YW1wbGUuY29tL2EubTN1OFpa'),
        'https://example.com/a.m3u8',
      );
    });
    test('qqdl:// plain base64, missing padding tolerated', () {
      expect(
        normalizePlayUrl('qqdl://aHR0cHM6Ly9leGFtcGxlLmNvbS9hLm0zdTg'),
        'https://example.com/a.m3u8',
      );
    });
    test('flashget:// [FLASHGET] markers', () {
      expect(
        normalizePlayUrl(
          'flashget://W0ZMQVNIR0VUXWh0dHBzOi8vZXhhbXBsZS5jb20vYS5tM3U4W0ZMQVNIR0VUXQ==',
        ),
        'https://example.com/a.m3u8',
      );
    });
    test('url-safe alphabet and inner magnet', () {
      final payload = base64Url
          .encode(utf8.encode('AAhttps://example.com/x?y=1>2ZZ'))
          .replaceAll('=', '');
      expect(
        normalizePlayUrl('thunder://$payload'),
        'https://example.com/x?y=1%3E2',
      );
      expect(
        normalizePlayUrl('thunder://QUFtYWduZXQ6P3h0PXVybjpidGloOkFCQ1pa'),
        'magnet:?xt=urn:btih:ABC',
      );
    });
    test('undecodable wrapper passes through', () {
      expect(normalizePlayUrl('thunder://!!!'), 'thunder://!!!');
    });
  });

  group('normalizePlayUrl shapes', () {
    test('protocol-relative and bare domain get https', () {
      expect(
        normalizePlayUrl('//cdn.example.com/a.m3u8'),
        'https://cdn.example.com/a.m3u8',
      );
      expect(
        normalizePlayUrl('cdn.example.com/a.m3u8'),
        'https://cdn.example.com/a.m3u8',
      );
      expect(
        normalizePlayUrl('1.2.3.4:8080/live'),
        'https://1.2.3.4:8080/live',
      );
    });
    test('relative paths stay relative', () {
      expect(normalizePlayUrl('/play/1.m3u8'), '/play/1.m3u8');
      expect(normalizePlayUrl('a/b.m3u8'), 'a/b.m3u8');
      expect(normalizePlayUrl('movie.mp4'), 'movie.mp4');
    });
    test('stream schemes pass through', () {
      for (final u in [
        'ftp://x/a.mp4',
        'rtsp://x/live',
        'rtmp://x/live/a',
        'srt://x:9000',
        'udp://239.0.0.1:1234',
        'mms://x/a.wmv',
        'http://x/a.m3u8',
      ]) {
        expect(normalizePlayUrl(u), u);
      }
    });
    test('Chinese and spaces percent-encoded, no double-encoding', () {
      expect(
        normalizePlayUrl('https://x.example.com/中文 1.m3u8'),
        'https://x.example.com/%E4%B8%AD%E6%96%87%201.m3u8',
      );
      expect(
        normalizePlayUrl('https://x.example.com/%E4%B8%AD%E6%96%87.m3u8'),
        'https://x.example.com/%E4%B8%AD%E6%96%87.m3u8',
      );
      expect(normalizePlayUrl('  https://x/a b.mp4  '), 'https://x/a%20b.mp4');
    });
    test('dirty scheme separators repaired', () {
      expect(
        normalizePlayUrl('https:cdn.example.com/a.m3u8'),
        'https://cdn.example.com/a.m3u8',
      );
      expect(
        normalizePlayUrl(r'https:\\cdn.example.com\a.m3u8'),
        'https://cdn.example.com/a.m3u8',
      );
    });
  });

  group('playUrlProblem / looksLikeMediaUrl / mediaKindLabel', () {
    test('magnet and ed2k explained, others null', () {
      expect(playUrlProblem('magnet:?xt=urn:btih:ABC'), contains('磁力'));
      expect(playUrlProblem('ed2k://|file|a.mkv|1|ABC|/'), contains('电驴'));
      expect(
        playUrlProblem(thunderOf('magnet:?xt=urn:btih:ABC')),
        contains('磁力'),
      );
      expect(playUrlProblem(''), contains('为空'));
      expect(playUrlProblem('https://x/a.m3u8'), isNull);
      expect(playUrlProblem('rtsp://x/live'), isNull);
    });
    test('media detection by extension and stream path', () {
      expect(looksLikeMediaUrl('https://x/a.m3u8?token=1'), isTrue);
      expect(looksLikeMediaUrl('https://x/a.MP4'), isTrue);
      expect(looksLikeMediaUrl('https://x/hls/channel1'), isTrue);
      expect(looksLikeMediaUrl('https://x/play.php?type=m3u8&id=1'), isTrue);
      expect(looksLikeMediaUrl('rtmp://x/live'), isTrue);
      expect(looksLikeMediaUrl('https://x/play/12345'), isFalse);
      expect(looksLikeMediaUrl('https://x/watch?v=abc'), isFalse);
    });
    test('kind labels', () {
      expect(mediaKindLabel('https://x/a.m3u8'), 'HLS');
      expect(mediaKindLabel('https://x/a.mpd'), 'DASH');
      expect(mediaKindLabel('https://x/a.flv'), 'FLV');
      expect(mediaKindLabel('https://x/a.ts'), 'TS');
      expect(mediaKindLabel('https://x/a.mp4'), 'MP4');
      expect(mediaKindLabel('rtsp://x/live'), 'RTSP');
      expect(mediaKindLabel('https://x/play/1'), isNull);
    });
  });

  group('episodesFromPlayUrl variants', () {
    test('canonical name\$url#name\$url still works', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        r'第1集$https://a/1.m3u8#第2集$https://a/2.m3u8',
      );
      expect(eps.map((e) => e.name), ['第1集', '第2集']);
      expect(eps.map((e) => e.url), ['https://a/1.m3u8', 'https://a/2.m3u8']);
    });
    test('newline separated, name with spaces', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        'Episode 1\$https://a/1.m3u8\nEpisode 2\$https://a/2.m3u8',
      );
      expect(eps.map((e) => e.name), ['Episode 1', 'Episode 2']);
    });
    test('space separated several episodes on one line', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        '第1集 https://a/1.m3u8 第2集 https://a/2.m3u8',
      );
      expect(eps, hasLength(2));
      expect(eps[1].name, '第2集');
      expect(eps[1].url, 'https://a/2.m3u8');
      final dollar = JsonCatalogParser.episodesFromPlayUrl(
        r'第1集$https://a/1.m3u8 第2集$https://a/2.m3u8',
      );
      expect(dollar.map((e) => e.name), ['第1集', '第2集']);
    });
    test('bare URL list gets generated names', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        'https://a/1.m3u8#https://a/2.m3u8\nhttps://a/3.m3u8',
      );
      expect(eps.map((e) => e.name), ['第1集', '第2集', '第3集']);
      final single = JsonCatalogParser.episodesFromPlayUrl(
        'https://a/only.m3u8',
      );
      expect(single.single.name, '播放');
    });
    test('name and URL separated by colon or space', () {
      expect(
        JsonCatalogParser.episodesFromPlayUrl('第1集：https://a/1.m3u8')
            .single
            .name,
        '第1集',
      );
      expect(
        JsonCatalogParser.episodesFromPlayUrl('第1集: https://a/1.m3u8')
            .single
            .url,
        'https://a/1.m3u8',
      );
    });
    test('name on its own line', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        '第1集\nhttps://a/1.m3u8\n第2集\nhttps://a/2.m3u8',
      );
      expect(eps.map((e) => e.name), ['第1集', '第2集']);
    });
    test('thunder, protocol-relative, bare domain, relative, magnet', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        '第1集\$${thunderOf('https://a/1.m3u8')}'
        r'#第2集$//cdn.example.com/2.m3u8'
        r'#第3集$cdn.example.com/3.m3u8'
        r'#第4集$/play/4.m3u8'
        r'#第5集$magnet:?xt=urn:btih:ABC',
      );
      expect(eps[0].url, 'https://a/1.m3u8');
      expect(eps[1].url, 'https://cdn.example.com/2.m3u8');
      expect(eps[2].url, 'https://cdn.example.com/3.m3u8');
      expect(eps[3].url, '/play/4.m3u8');
      expect(eps[4].url, startsWith('magnet:'));
      expect(playUrlProblem(eps[4].url), contains('磁力'));
    });
    test('header suffix kept, referer not mistaken for an episode', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        r'第1集$https://a/1.m3u8|User-Agent=UA1|Referer=https://ref.example/'
        r'#第2集$https://a/2.m3u8',
      );
      expect(eps, hasLength(2));
      expect(eps[0].headers['User-Agent'], 'UA1');
      expect(eps[0].headers['Referer'], 'https://ref.example/');
    });
    test('multi-source \$\$\$ alignment with variants', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        'https://a/1.m3u8\nhttps://a/2.m3u8'
        r'$$$'
        r'第1集$https://b/1.m3u8#第2集$https://b/2.m3u8',
      );
      expect(eps, hasLength(2));
      expect(eps[0].name, '第1集');
      expect(eps[0].alternates, ['https://b/1.m3u8']);
      expect(eps[1].alternates, ['https://b/2.m3u8']);
    });
    test('dollar in query kept, dollar remark dropped', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        r'第1集$https://a/1.m3u8?token=x$y=1#第2集$https://a/2.m3u8$HD',
      );
      expect(eps[0].url, r'https://a/1.m3u8?token=x$y=1');
      expect(eps[1].url, 'https://a/2.m3u8');
    });
    test('fragment after # glued back, Chinese URL encoded', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
        r'正片$https://a/中文 片.mp4#t=10',
      );
      expect(eps.single.url, contains('%E4%B8%AD%E6%96%87%20'));
      expect(eps.single.url, endsWith('#t=10'));
    });
  });

  group('TVBox sites / parses extraction', () {
    test('ext string/object, flags, categories, playerType ignored', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'sites': [
            {
              'key': 'a',
              'name': '采集站',
              'type': 1,
              'api': 'https://api.example.com',
              'searchable': 0,
              'quickSearch': 1,
              'filterable': false,
              'categories': ['电影', '电视剧'],
              'playerType': 2,
            },
            {
              'key': 'b',
              'name': 'XPath站',
              'type': 3,
              'api': 'csp_XPath',
              'ext': {'homeUrl': 'https://x.example.com', 'cateManual': {}},
              'searchable': '1',
              'categories': '电影,电视剧、动漫',
            },
            {
              'key': 'c',
              'name': '远程站',
              'type': 3,
              'api': 'https://remote.example.com/spider',
              'ext': 'https://ext.example.com/rule.json',
            },
            {'key': 'd', 'name': 'jar站', 'type': 3, 'api': 'csp_Demo'},
          ],
          'parses': [
            {
              'name': '解析一',
              'url': 'https://parse.example.com/?url=',
              'type': 0,
              'ext': {
                'header': {'User-Agent': 'ParseUA'},
                'flag': ['qq', 'youku'],
              },
            },
            {
              'name': '解析二',
              'url': 'https://parse2.example.com/?url=',
              'type': '1',
              'ext': '{"flag":"mgtv,bilibili"}',
            },
            {'name': '无地址', 'type': 0},
          ],
          'doh': [
            {'name': 'x', 'url': 'https://dns.example.com'},
          ],
          'proxy': [
            {'host': '127.0.0.1'},
          ],
          'flags': ['qq'],
          'rules': [
            {
              'name': 'r',
              'hosts': ['a'],
              'regex': ['b'],
            },
          ],
          'ads': ['ad.example.com'],
        }),
        sourceId: 'src',
      );
      expect(r.sites, hasLength(4));
      final a = r.sites[0];
      expect(a.searchable, isFalse);
      expect(a.quickSearch, isTrue);
      expect(a.filterable, isFalse);
      expect(a.categories, ['电影', '电视剧']);
      final b = r.sites[1];
      expect(b.kind, SiteKind.xpath);
      expect(b.ext, contains('homeUrl'));
      expect(b.searchable, isTrue);
      expect(b.categories, ['电影', '电视剧', '动漫']);
      expect(r.sites[2].kind, SiteKind.remote);
      expect(r.sites[2].ext, 'https://ext.example.com/rule.json');
      expect(r.sites[3].kind, SiteKind.jar);

      expect(r.parses, hasLength(2));
      expect(r.parses[0].name, '解析一');
      expect(r.parses[0].headers['User-Agent'], 'ParseUA');
      expect(r.parses[0].flags, ['qq', 'youku']);
      expect(r.parses[0].sourceId, 'src');
      expect(r.parses[1].type, 1);
      expect(r.parses[1].flags, ['mgtv', 'bilibili']);

      final notes = r.notes.join();
      expect(notes, contains('4 个点播站点'));
      expect(notes, contains('3 个可用'));
      expect(notes, contains('采集 1'));
      expect(notes, contains('XPath 1'));
      expect(notes, contains('远程 1'));
      expect(notes, contains('jar 站点 1 个（开启 Spider jar 支持后可用）'));
      expect(notes, contains('已接入点播页'));
      expect(notes, contains('2 个解析接口'));
    });
  });

  group('TVBox warehouse / nesting', () {
    test('urls multi-warehouse when no sites', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'urls': [
            {'name': '仓一', 'url': 'https://a.example.com/config.json'},
            {'name': '仓二', 'url': 'https://b.example.com/config.json'},
            {'name': '重复', 'url': 'https://a.example.com/config.json'},
          ],
        }),
      );
      expect(r.formatLabel, 'TVBox 多仓配置');
      expect(r.warehouseUrls, [
        'https://a.example.com/config.json',
        'https://b.example.com/config.json',
      ]);
      expect(r.notes.join(), contains('子仓'));
    });
    test('storeHouse string list and single urls string', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'storeHouse': ['https://a.example.com/c.json'],
        }),
      );
      expect(r.warehouseUrls, ['https://a.example.com/c.json']);
      final single = JsonCatalogParser.parseDetailed(
        '{"urls":"https://only.example.com/c.json"}',
      );
      expect(single.warehouseUrls, ['https://only.example.com/c.json']);
    });
    test('urls alongside sites is not a warehouse', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'sites': [
            {
              'key': 'a',
              'name': '站',
              'type': 1,
              'api': 'https://api.example.com',
            },
          ],
          'urls': [
            {'name': '仓', 'url': 'https://a.example.com/config.json'},
          ],
        }),
      );
      expect(r.sites, hasLength(1));
      expect(r.warehouseUrls, isEmpty);
    });
    test('bare list warehouse vs catalog list', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode([
          {'name': '仓一', 'url': 'https://a.example.com/config.json'},
          {'name': '仓二', 'url': 'https://b.example.com/tvbox'},
        ]),
      );
      expect(r.warehouseUrls, hasLength(2));
      final catalog = JsonCatalogParser.parseDetailed(
        jsonEncode([
          {'name': '片一', 'url': 'https://a.example.com/1.m3u8'},
        ]),
      );
      expect(catalog.warehouseUrls, isEmpty);
      expect(catalog.entries, hasLength(1));
    });
    test('{data:{sites}} and CatVod {video:{sites},live:[...]} unwrap', () {
      final wrapped = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'data': {
            'sites': [
              {
                'key': 'a',
                'name': '站',
                'type': 1,
                'api': 'https://api.example.com',
              },
            ],
          },
        }),
      );
      expect(wrapped.sites, hasLength(1));
      final catvod = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'video': {
            'sites': [
              {
                'key': 'a',
                'name': '站',
                'type': 1,
                'api': 'https://api.example.com',
              },
            ],
          },
          'live': [
            {
              'name': '直播',
              'channels': [
                {
                  'name': 'CCTV-1',
                  'urls': ['https://x/1.m3u8'],
                },
              ],
            },
          ],
        }),
      );
      expect(catvod.sites, hasLength(1));
      expect(catvod.entries.single.title, 'CCTV-1');
    });
  });

  group('TVBox lives epg / logo', () {
    test('epg collected deduped, logo {name} template as poster', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'lives': [
            {
              'name': '直播源',
              'epg': 'https://epg.example.com/epg.xml',
              'logo': 'https://logo.example.com/{name}.png',
              'ua': 'LiveUA',
              'channels': [
                {
                  'name': 'CCTV-1',
                  'urls': ['//cdn.example.com/cctv1.m3u8', 'https://b/1.m3u8'],
                  'epg': 'https://epg.example.com/epg.xml',
                },
                {
                  'name': '湖南卫视',
                  'url': 'https://x/hunan.m3u8',
                  'logo': 'https://logo.example.com/hunan.png',
                  'epg': 'https://epg2.example.com/{name}.xml',
                },
              ],
            },
            {
              'name': '远程列表',
              'url': 'https://x/live.m3u',
              'epg': 'https://epg.example.com/epg.xml',
            },
          ],
        }),
      );
      expect(r.epgUrls, [
        'https://epg.example.com/epg.xml',
        'https://epg2.example.com/{name}.xml',
      ]);
      final cctv = r.entries.firstWhere((e) => e.title == 'CCTV-1');
      expect(cctv.url, 'https://cdn.example.com/cctv1.m3u8');
      expect(cctv.poster, 'https://logo.example.com/CCTV-1.png');
      expect(cctv.headers['User-Agent'], 'LiveUA');
      expect(cctv.episodes.single.alternates, ['https://b/1.m3u8']);
      final hunan = r.entries.firstWhere((e) => e.title == '湖南卫视');
      expect(hunan.poster, 'https://logo.example.com/hunan.png');
      expect(r.notes.join(), contains('EPG'));
    });
  });

  group('TVBox lives map shapes', () {
    test('channels as name->urls map', () {
      final r = JsonCatalogParser.parseDetailed(jsonEncode({
        'lives': [
          {
            'name': '直播',
            'channels': {
              'CCTV-1': ['https://x/1.m3u8'],
              'CCTV-2': 'https://x/2.m3u8',
            },
          },
        ],
      }));
      expect(r.entries.map((e) => e.title), ['CCTV-1', 'CCTV-2']);
    });
  });

  group('m3u / text address formats', () {
    test('m3u thunder and protocol-relative lines', () {
      final entries = M3uParser.parse(
        '#EXTM3U\n'
        '#EXTINF:-1 tvg-logo="//logo.example.com/a.png",频道一\n'
        '${thunderOf('https://cdn.example.com/1.m3u8')}\n'
        '#EXTINF:-1,频道二\n'
        '//cdn.example.com/2.m3u8\n',
      );
      expect(entries[0].url, 'https://cdn.example.com/1.m3u8');
      expect(entries[0].poster, 'https://logo.example.com/a.png');
      expect(entries[1].url, 'https://cdn.example.com/2.m3u8');
    });
    test('text thunder / protocol-relative / magnet lines', () {
      final entries = TextParser.parse(
        '频道一,${thunderOf('https://cdn.example.com/1.m3u8')}\n'
        '频道二,//cdn.example.com/2.m3u8\n'
        '频道三,magnet:?xt=urn:btih:ABC\n',
      );
      expect(entries[0].url, 'https://cdn.example.com/1.m3u8');
      expect(entries[1].url, 'https://cdn.example.com/2.m3u8');
      expect(entries[2].url, startsWith('magnet:'));
      expect(playUrlProblem(entries[2].url), contains('磁力'));
    });
  });
}
