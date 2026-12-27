import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/episode_lines.dart';
import 'package:mochiplay/models.dart';

Episode ep(
  String name, {
  String url = '',
  List<String> alternates = const [],
  String flag = '',
}) => Episode(
  name: name,
  url: url.isEmpty ? 'https://cdn.example/$name.m3u8' : url,
  alternates: alternates,
  flag: flag,
);

List<Episode> numbered(
  int count,
  String Function(int) name, {
  String flag = '',
}) => [for (var i = 1; i <= count; i++) ep(name(i), flag: flag)];

void main() {
  group('episodeNumberOf', () {
    test('parses common episode name shapes', () {
      expect(episodeNumberOf('第01集'), 1);
      expect(episodeNumberOf('第1话'), 1);
      expect(episodeNumberOf('第十二集'), 12);
      expect(episodeNumberOf('第一百零八集'), 108);
      expect(episodeNumberOf('EP03'), 3);
      expect(episodeNumberOf('01'), 1);
      expect(episodeNumberOf('1'), 1);
      expect(episodeNumberOf('０７'), 7);
      expect(episodeNumberOf('第05集 上'), 5);
    });

    test('unnumbered names yield null', () {
      expect(episodeNumberOf('播放'), isNull);
      expect(episodeNumberOf('正片'), isNull);
      expect(episodeNumberOf('特别篇'), isNull);
      expect(episodeNumberOf(''), isNull);
    });
  });

  group('groupEpisodeLines by flag', () {
    test('stacked flag lines split in first-appearance order', () {
      final episodes = [
        ...numbered(
          12,
          (i) => '第${i.toString().padLeft(2, '0')}集',
          flag: '线路A',
        ),
        ...numbered(
          12,
          (i) => '第${i.toString().padLeft(2, '0')}集',
          flag: '线路B',
        ),
        ...numbered(10, (i) => '$i', flag: '线路C'),
      ];
      final lines = groupEpisodeLines(episodes);
      expect(lines.map((l) => l.name), ['线路A', '线路B', '线路C']);
      expect(lines.map((l) => l.count), [12, 12, 10]);
      expect(lines.first.tabLabel, '线路A·12集');
      // Items keep global indices and original episode objects.
      expect(lines[1].items.first.index, 12);
      expect(identical(lines[1].items.first.episode, episodes[12]), isTrue);
      expect(lines.every((l) => !l.isAlternateLine), isTrue);
    });

    test('empty-flag episodes form their own line beside flagged ones', () {
      final episodes = [
        ...numbered(3, (i) => '第$i集'),
        ...numbered(3, (i) => '第$i集', flag: 'ffm3u8'),
      ];
      final lines = groupEpisodeLines(episodes);
      expect(lines.map((l) => l.name), ['未命名线路', 'ffm3u8']);
      expect(lines.map((l) => l.count), [3, 3]);
    });

    test('unique per-episode flags are not treated as lines', () {
      final episodes = [
        for (var i = 1; i <= 6; i++) ep('第$i集', flag: 'parse$i'),
      ];
      final lines = groupEpisodeLines(episodes);
      expect(lines, hasLength(1));
      expect(lines.single.count, 6);
    });
  });

  group('groupEpisodeLines by repeated name sequence (no flags)', () {
    test('screenshot shape: 第01-12, 01-12, 1-12 splits into 3 lines', () {
      final episodes = [
        ...numbered(12, (i) => '第${i.toString().padLeft(2, '0')}集'),
        ...numbered(12, (i) => i.toString().padLeft(2, '0')),
        ...numbered(12, (i) => '$i'),
      ];
      final lines = groupEpisodeLines(episodes);
      expect(lines.map((l) => l.name), ['线路1', '线路2', '线路3']);
      expect(lines.map((l) => l.count), [12, 12, 12]);
      expect(lines[2].items.first.index, 24);
    });

    test('shorter later line still splits', () {
      final episodes = [
        ...numbered(12, (i) => '第$i集'),
        ...numbered(5, (i) => '第$i集'),
      ];
      final lines = groupEpisodeLines(episodes);
      expect(lines.map((l) => l.count), [12, 5]);
    });

    test('plain single sequence stays one line', () {
      final lines = groupEpisodeLines(numbered(12, (i) => '第$i集'));
      expect(lines, hasLength(1));
      expect(lines.single.count, 12);
    });

    test('lone trailing repeat (recap) does not split', () {
      final episodes = [...numbered(12, (i) => '第$i集'), ep('第1集')];
      final lines = groupEpisodeLines(episodes);
      expect(lines, hasLength(1));
      expect(lines.single.count, 13);
    });

    test('unnumbered episodes stay in one line', () {
      final lines = groupEpisodeLines([ep('正片'), ep('预告'), ep('花絮')]);
      expect(lines, hasLength(1));
      expect(lines.single.count, 3);
    });
  });

  group('groupEpisodeLines with alternates (already merged)', () {
    test('main + backup tabs, backup list built from alternates', () {
      final episodes = [
        for (var i = 1; i <= 12; i++)
          ep(
            '第$i集',
            url: 'https://a.example/$i.m3u8',
            alternates: ['https://b.example/$i.m3u8'],
          ),
      ];
      final lines = groupEpisodeLines(episodes);
      expect(lines.map((l) => l.name), ['主线路', '备用线路 1']);
      expect(lines.map((l) => l.count), [12, 12]);
      expect(lines.map((l) => l.alternateIndex), [0, 1]);
      final backup = lines[1].items[2];
      expect(backup.index, 2);
      expect(backup.episode.url, 'https://b.example/3.m3u8');
      expect(backup.episode.alternates, ['https://a.example/3.m3u8']);
      // Main line keeps the original episode objects.
      expect(identical(lines[0].items[2].episode, episodes[2]), isTrue);
    });

    test('partial alternates only list episodes that have that line', () {
      final episodes = [
        ep('第1集', url: 'a1', alternates: ['b1', 'c1']),
        ep('第2集', url: 'a2'),
        ep('第3集', url: 'a3', alternates: ['b3']),
      ];
      final lines = groupEpisodeLines(episodes);
      expect(lines.map((l) => l.count), [3, 2, 1]);
      expect(lines[1].items.map((i) => i.index), [0, 2]);
      expect(lines[2].items.single.episode.url, 'c1');
    });

    test('alternate equal to main url is not a separate line', () {
      final episodes = [
        ep('第1集', url: 'a1', alternates: ['a1']),
        ep('第2集', url: 'a2', alternates: ['a2']),
      ];
      expect(groupEpisodeLines(episodes), hasLength(1));
    });

    test('single flag names the main line', () {
      final episodes = [
        ep('第1集', url: 'a1', alternates: ['b1'], flag: 'ffm3u8'),
        ep('第2集', url: 'a2', alternates: ['b2'], flag: 'ffm3u8'),
      ];
      final lines = groupEpisodeLines(episodes);
      expect(lines.map((l) => l.name), ['ffm3u8', '备用线路 1']);
    });

    test('empty list groups to no lines', () {
      expect(groupEpisodeLines(const []), isEmpty);
    });
  });

  group('line switching keeps the current episode', () {
    final episodes = [
      ...numbered(12, (i) => '第${i.toString().padLeft(2, '0')}集', flag: 'A'),
      ...numbered(12, (i) => '$i', flag: 'B'),
    ];
    final lines = groupEpisodeLines(episodes);

    test('episodeLineIndexFor finds the playing line', () {
      expect(episodeLineIndexFor(lines, episodeIndex: 4), 0);
      expect(episodeLineIndexFor(lines, episodeIndex: 16), 1);
    });

    test('matchedItemInLine matches by episode number across name shapes', () {
      final matched = matchedItemInLine(
        lines[1],
        current: episodes[4], // 第05集 on line A
        currentPosition: 4,
      );
      expect(matched?.index, 16); // "5" on line B
      expect(matched?.position, 4);
    });

    test('match falls back to clamped position when number is absent', () {
      final short = groupEpisodeLines([
        ...numbered(12, (i) => '第$i集', flag: 'A'),
        ...numbered(3, (i) => '第$i集', flag: 'B'),
      ]);
      final matched = matchedItemInLine(
        short[1],
        current: ep('第12集'),
        currentPosition: 11,
      );
      expect(matched?.position, 2);
    });

    test('alternates mode uses the per-episode line index', () {
      final merged = groupEpisodeLines([
        ep('第1集', url: 'a1', alternates: ['b1']),
        ep('第2集', url: 'a2', alternates: ['b2']),
      ]);
      expect(
        episodeLineIndexFor(merged, episodeIndex: 1, alternateIndex: 1),
        1,
      );
      expect(
        episodeLineIndexFor(merged, episodeIndex: 1, alternateIndex: 9),
        1,
      );
    });
  });

  group('episode ranges', () {
    test('long lines fold into 1-50 / 51-100 / … tabs', () {
      final ranges = episodeRanges(120);
      expect(ranges.map((r) => r.label), ['1-50', '51-100', '101-120']);
      expect(ranges[1].start, 50);
      expect(ranges[1].end, 100);
    });

    test('exactly 50 or fewer is a single range', () {
      expect(episodeRanges(50).map((r) => r.label), ['1-50']);
      expect(episodeRanges(12).map((r) => r.label), ['1-12']);
    });

    test('rangeStartForPosition finds the containing tab', () {
      expect(rangeStartForPosition(0), 0);
      expect(rangeStartForPosition(49), 0);
      expect(rangeStartForPosition(50), 50);
      expect(rangeStartForPosition(119), 100);
    });
  });
}
