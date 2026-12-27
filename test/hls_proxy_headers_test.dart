import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/header_utils.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/parsers/m3u_parser.dart';
import 'package:mochiplay/parsers/nested_expander.dart';
import 'package:mochiplay/services/hls_proxy.dart';

void main() {
  group('HeaderUtils', () {
    test('canonical names', () {
      expect(HeaderUtils.canonicalName('ua'), 'User-Agent');
      expect(HeaderUtils.canonicalName('http-referrer'), 'Referer');
      expect(HeaderUtils.canonicalName('x-custom-token'), 'X-Custom-Token');
    });

    test('parseBlob map / json / k=v / lines', () {
      expect(HeaderUtils.parseBlob({'ua': 'A', 'referer': 'R'}),
          {'User-Agent': 'A', 'Referer': 'R'});
      expect(HeaderUtils.parseBlob('{"User-Agent":"A"}'),
          {'User-Agent': 'A'});
      expect(
        HeaderUtils.parseBlob('User-Agent=A%20B&Referer=https%3A%2F%2Fx'),
        {'User-Agent': 'A B', 'Referer': 'https://x'},
      );
      expect(HeaderUtils.parseBlob('User-Agent: A\nCookie: c=1'),
          {'User-Agent': 'A', 'Cookie': 'c=1'});
    });

    test('splitUrlSuffix strips pipe headers and dollar note', () {
      final (url, headers) = HeaderUtils.splitUrlSuffix(
          'https://cdn.example.com/a.m3u8|User-Agent=TVBox|Referer=https://r/');
      expect(url, 'https://cdn.example.com/a.m3u8');
      expect(headers, {'User-Agent': 'TVBox', 'Referer': 'https://r/'});
      final (url2, headers2) =
          HeaderUtils.splitUrlSuffix('https://x/a.m3u8\$备注');
      expect(url2, 'https://x/a.m3u8');
      expect(headers2, isEmpty);
    });
  });

  group('TVBox lives headers （防盗链）', () {
    test('live ua/header and channel header are preserved', () {
      final config = jsonEncode({
        'lives': [
          {
            'name': '直播源',
            'ua': 'okhttp/4.9',
            'header': {'Referer': 'https://live.example.com/'},
            'channels': [
              {
                'name': 'CCTV1',
                'urls': ['https://cdn.example.com/cctv1.m3u8'],
              },
              {
                'name': 'CCTV2',
                'header': '{"Cookie":"token=abc"}',
                'urls': [
                  'https://cdn.example.com/cctv2.m3u8|User-Agent=SpecialUA'
                ],
              },
            ],
          },
          {
            'name': '远程列表',
            'type': 0,
            'url': 'https://example.com/list.m3u',
            'ua': 'Dalvik/2.1',
          },
        ],
        'sites': [
          {
            'key': 's1',
            'name': '站1',
            'type': 1,
            'api': 'https://api.example.com/api.php',
            'header': {'User-Agent': 'SiteUA'},
          },
        ],
      });
      final result = JsonCatalogParser.parseDetailed(config, sourceId: 'src');
      final cctv1 = result.entries.firstWhere((e) => e.title == 'CCTV1');
      expect(cctv1.headers['User-Agent'], 'okhttp/4.9');
      expect(cctv1.headers['Referer'], 'https://live.example.com/');
      final cctv2 = result.entries.firstWhere((e) => e.title == 'CCTV2');
      expect(cctv2.url, 'https://cdn.example.com/cctv2.m3u8');
      expect(cctv2.headers['User-Agent'], 'SpecialUA');
      expect(cctv2.headers['Cookie'], 'token=abc');
      expect(cctv2.headers['Referer'], 'https://live.example.com/');
      final list = result.entries.firstWhere((e) => e.title == '远程列表');
      expect(list.headers['User-Agent'], 'Dalvik/2.1');
      expect(result.sites.single.headers['User-Agent'], 'SiteUA');
      // Headers survive persistence round-trip.
      final restored = MediaEntry.fromJson(cctv1.toJson());
      expect(restored.headers, cctv1.headers);
    });

    test('MacCMS vod_play_url pipe headers land on episode', () {
      final eps = JsonCatalogParser.episodesFromPlayUrl(
          r'第1集$https://cdn.example.com/1.m3u8|User-Agent=UA1#第2集$https://cdn.example.com/2.m3u8');
      expect(eps.first.url, 'https://cdn.example.com/1.m3u8');
      expect(eps.first.headers['User-Agent'], 'UA1');
      expect(eps.last.headers, isEmpty);
    });
  });

  group('M3U headers', () {
    test('EXTVLCOPT/KODIPROP/pipe suffix canonicalised', () {
      final entries = M3uParser.parse('''
#EXTM3U
#EXTINF:-1 group-title="央视",CCTV1
#EXTVLCOPT:http-user-agent=MyUA
#EXTVLCOPT:http-referrer=https://ref.example.com/
https://cdn.example.com/cctv1.m3u8
#EXTINF:-1,CCTV2
#KODIPROP:inputstream.adaptive.stream_headers=User-Agent=KodiUA&Cookie=a%3Db
https://cdn.example.com/cctv2.m3u8|Referer=https://r2/
''');
      expect(entries[0].headers['User-Agent'], 'MyUA');
      expect(entries[0].headers['Referer'], 'https://ref.example.com/');
      expect(entries[1].headers['User-Agent'], 'KodiUA');
      expect(entries[1].headers['Cookie'], 'a=b');
      expect(entries[1].headers['Referer'], 'https://r2/');
      expect(entries[1].url, 'https://cdn.example.com/cctv2.m3u8');
    });
  });

  group('Nested expander header inheritance', () {
    test('children inherit parent headers, fetch receives them', () async {
      Map<String, String>? seenHeaders;
      final parent = MediaEntry(
        id: 'p1',
        title: '中文',
        url: 'https://example.com/zho.m3u',
        kind: MediaKind.live,
        headers: const {'User-Agent': 'ParentUA', 'Referer': 'https://r/'},
      );
      final result = await NestedExpander.expand(
        [parent],
        fetch: (url, headers) async {
          seenHeaders = headers;
          return '''
#EXTM3U
#EXTINF:-1,频道A
https://cdn.example.com/a.m3u8
#EXTINF:-1,频道B
#EXTVLCOPT:http-user-agent=ChildUA
https://cdn.example.com/b.m3u8
''';
        },
      );
      expect(seenHeaders?['User-Agent'], 'ParentUA');
      final a = result.entries.firstWhere((e) => e.title == '频道A');
      expect(a.headers['User-Agent'], 'ParentUA');
      expect(a.headers['Referer'], 'https://r/');
      final b = result.entries.firstWhere((e) => e.title == '频道B');
      expect(b.headers['User-Agent'], 'ChildUA'); // child wins
      expect(b.headers['Referer'], 'https://r/');
    });
  });

  group('HLS proxy playlist rewriting', () {
    test('segments, variants, keys, maps rewritten; relatives resolved', () {
      const playlist = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:6
#EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x1234
#EXT-X-MAP:URI="init.mp4"
#EXTINF:6.0,
seg1.ts
#EXTINF:6.0,
https://other.example.com/seg2.ts?token=1
#EXT-X-ENDLIST
''';
      final base = Uri.parse('https://cdn.example.com/live/index.m3u8');
      final rewritten = rewriteHlsPlaylist(
        playlist,
        base,
        (abs) => 'http://127.0.0.1:9999/s/1/r?u=${Uri.encodeQueryComponent(abs.toString())}',
      );
      expect(rewritten, contains('URI="http://127.0.0.1:9999/s/1/r?u='));
      expect(
        rewritten,
        contains(Uri.encodeQueryComponent(
            'https://cdn.example.com/live/key.bin')),
      );
      expect(
        rewritten,
        contains(Uri.encodeQueryComponent(
            'https://cdn.example.com/live/init.mp4')),
      );
      expect(
        rewritten,
        contains(Uri.encodeQueryComponent(
            'https://cdn.example.com/live/seg1.ts')),
      );
      expect(
        rewritten,
        contains(Uri.encodeQueryComponent(
            'https://other.example.com/seg2.ts?token=1')),
      );
      expect(rewritten, contains('#EXT-X-TARGETDURATION:6'));
    });

    test('segment uris extracted only for media playlists', () {
      final base = Uri.parse('https://cdn.example.com/a/index.m3u8');
      expect(
        hlsSegmentUris('#EXTM3U\n#EXTINF:6,\ns1.ts\n#EXTINF:6,\ns2.ts\n', base)
            .map((u) => u.toString()),
        ['https://cdn.example.com/a/s1.ts', 'https://cdn.example.com/a/s2.ts'],
      );
      expect(
        hlsSegmentUris(
            '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nv.m3u8\n', base),
        isEmpty,
      );
      expect(isHlsPlaylist('#EXTM3U\n'), isTrue);
      expect(isHlsPlaylist('<html>'), isFalse);
    });

    test('segment cache LRU evicts by bytes', () {
      final cache = SegmentCache(10);
      cache.put('a', Uint8List(6));
      cache.put('b', Uint8List(6)); // evicts a
      expect(cache.get('a'), isNull);
      expect(cache.get('b'), isNotNull);
      cache.put('c', Uint8List(4));
      expect(cache.bytes, lessThanOrEqualTo(10));
      cache.put('big', Uint8List(11)); // oversized: not stored
      expect(cache.get('big'), isNull);
    });

    test('looksLikeHlsUrl', () {
      expect(HlsProxy.looksLikeHlsUrl('https://x/a.m3u8?t=1'), isTrue);
      expect(HlsProxy.looksLikeHlsUrl('https://x/a.mp4'), isFalse);
      expect(HlsProxy.looksLikeHlsUrl('asset://assets/sample.mp4'), isFalse);
    });
  });
}
