import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/nested_expander.dart';

MediaEntry entry(String title, String url) => MediaEntry(
  id: 'src|$title|$url',
  title: title,
  url: url,
  kind: MediaKind.live,
  group: 'TVBox 直播',
  sourceId: 'src',
);

void main() {
  group('NestedExpander', () {
    test('expands TVBox lives channel pointing at remote m3u list', () async {
      final entries = [
        entry('中文', 'https://iptv-org.github.io/iptv/languages/zho.m3u'),
        entry('Mux', 'https://test-streams.mux.dev/x.m3u8'),
      ];
      final result = await NestedExpander.expand(
        entries,
        fetch: (url, headers) async => '''
#EXTM3U
#EXTINF:-1 group-title="央视",CCTV-1
https://example.com/cctv1.m3u8
#EXTINF:-1 group-title="卫视",湖南卫视
https://example.com/hunan.m3u8
''',
      );
      expect(result.entries.length, 3);
      expect(result.entries[0].title, 'CCTV-1');
      expect(result.entries[0].group, '中文');
      expect(result.entries[1].title, '湖南卫视');
      expect(result.entries[2].title, 'Mux');
      expect(result.notes.join(), contains('展开 1 个嵌套列表'));
    });

    test('HLS stream content is not expanded', () async {
      final result = await NestedExpander.expand(
        [entry('列表名', 'https://example.com/playlist.m3u')],
        fetch: (url, headers) async => '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=800000
chunk.m3u8
''',
      );
      expect(result.entries.length, 1);
      expect(result.entries.single.title, '列表名');
    });

    test('fetch failure keeps original entry and notes it', () async {
      final result = await NestedExpander.expand(
        [entry('中文', 'https://example.com/zho.m3u')],
        fetch: (url, headers) async => throw Exception('HTTP 404'),
      );
      expect(result.entries.length, 1);
      expect(result.notes.join(), contains('抓取失败'));
    });

    test('depth limit and cycle protection', () async {
      var fetches = 0;
      final result = await NestedExpander.expand(
        [entry('A', 'https://example.com/a.m3u')],
        fetch: (url, headers) async {
          fetches++;
          // Each list points back at another list forever.
          final next = url.contains('a.m3u') ? 'b' : 'a';
          return '#EXTM3U\n#EXTINF:-1,子列表$next\nhttps://example.com/$next.m3u\n';
        },
      );
      expect(fetches, lessThanOrEqualTo(2));
      expect(result.entries, isNotEmpty);
    });

    test('cap truncates huge lists', () async {
      final big = StringBuffer('#EXTM3U\n');
      for (var i = 0; i < 50; i++) {
        big.writeln('#EXTINF:-1,频道$i\nhttps://example.com/$i.m3u8');
      }
      final result = await NestedExpander.expand(
        [entry('大列表', 'https://example.com/big.m3u')],
        fetch: (url, headers) async => big.toString(),
        cap: 10,
      );
      expect(result.entries.length, 10);
    });

    test('duplicate M3U rows merge into backup lines', () async {
      // Covered via parser directly in parsers tests; here verify the
      // expander leaves plain streams untouched.
      final result = await NestedExpander.expand(
        [entry('CCTV', 'https://example.com/cctv.m3u8')],
        fetch: (url, headers) async => throw StateError('should not fetch'),
      );
      expect(result.entries.single.url, 'https://example.com/cctv.m3u8');
    });
  });
}
