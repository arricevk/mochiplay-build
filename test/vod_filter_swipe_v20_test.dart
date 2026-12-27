import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/vod_tab.dart';
import 'package:mochiplay/services/maccms.dart';
import 'package:mochiplay/theme.dart';

MediaEntry _e(
  String title, {
  String group = '电影',
  String year = '',
  String rating = '',
  String description = '',
}) => MediaEntry(
  id: title,
  title: title,
  url: '',
  group: group,
  year: year,
  rating: rating,
  description: description,
);

List<String> _titles(List<MediaEntry> items) => [
  for (final e in items) e.title,
];

void main() {
  group('applyVodContentFilter (local half)', () {
    final items = [
      _e('大陆新片', year: '2026', rating: '7.0', description: '地区：大陆'),
      _e(
        '香港旧片',
        group: '港剧',
        year: '2010',
        rating: '9.0',
        description: '地区：香港',
      ),
      _e('无信息', group: '未分组'),
      _e('国产剧', group: '国产剧', year: '2026', rating: '8.5'),
      _e('美国片', year: '2024', rating: '6.0', description: '地区：美国'),
    ];

    test('inactive filter returns items untouched', () {
      expect(
        applyVodContentFilter(items, const VodContentFilter()),
        same(items),
      );
    });

    test('area: matches first, unknown kept after, contradiction dropped', () {
      final out = applyVodContentFilter(
        items,
        const VodContentFilter(area: '大陆'),
      );
      // 大陆新片 matches; 国产剧 matches via synonym in group;
      // 无信息 has no area info anywhere → kept, after matches;
      // 香港/美国 positively contradict → dropped.
      expect(_titles(out), ['大陆新片', '国产剧', '无信息']);
    });

    test('type matches group, 未分组 kept as unknown', () {
      final out = applyVodContentFilter(
        items,
        const VodContentFilter(type: '港剧'),
      );
      expect(_titles(out), ['香港旧片', '无信息']);
    });

    test('year exact + older bucket, missing year kept last', () {
      expect(
        _titles(
          applyVodContentFilter(
            items,
            const VodContentFilter(year: '2026'),
            currentYear: 2026,
          ),
        ),
        ['大陆新片', '国产剧', '无信息'],
      );
      expect(
        _titles(
          applyVodContentFilter(
            items,
            const VodContentFilter(year: VodContentFilter.olderYearValue),
            currentYear: 2026,
          ),
        ),
        ['香港旧片', '无信息'],
      );
    });

    test('sort by rating desc, unknown rating last, stable', () {
      final out = applyVodContentFilter(
        items,
        const VodContentFilter(sort: VodSort.rating),
      );
      expect(_titles(out), ['香港旧片', '国产剧', '大陆新片', '美国片', '无信息']);
    });

    test('sort by year desc, unknown year last', () {
      final out = applyVodContentFilter(
        items,
        const VodContentFilter(sort: VodSort.year),
      );
      expect(_titles(out), ['大陆新片', '国产剧', '美国片', '香港旧片', '无信息']);
    });

    test('combined dimensions: one contradiction drops', () {
      final out = applyVodContentFilter(
        items,
        const VodContentFilter(area: '大陆', year: '2024'),
        currentYear: 2026,
      );
      // 大陆新片/国产剧 contradict year; 美国片 contradicts area;
      // 香港旧片 contradicts both; only the unknown survives.
      expect(_titles(out), ['无信息']);
    });
  });

  group('VodContentFilter.toExtend', () {
    test('keys and sort mapping; older bucket stays local', () {
      expect(const VodContentFilter().toExtend(), isEmpty);
      expect(
        const VodContentFilter(
          type: '国产剧',
          area: '大陆',
          year: '2026',
          sort: VodSort.rating,
        ).toExtend(),
        {'class': '国产剧', 'area': '大陆', 'year': '2026', 'by': 'score'},
      );
      expect(
        const VodContentFilter(year: VodContentFilter.olderYearValue)
            .toExtend(),
        isEmpty,
      );
      expect(const VodContentFilter(sort: VodSort.year).toExtend(), {
        'by': 'year',
      });
    });

    test('vodTypeOptions by frequency, excludes site name/未分组', () {
      final opts = vodTypeOptions(
        [
          _e('a', group: '国产剧'),
          _e('b', group: '国产剧'),
          _e('c', group: '电影'),
          _e('d', group: '测试站'),
          _e('e', group: '未分组'),
        ],
        exclude: {'测试站'},
      );
      expect(opts, ['国产剧', '电影']);
    });
  });

  group('MacCMS filter passthrough + area capture', () {
    test('listFiltered sends vod_class/vod_area/vod_year, not by', () async {
      final seen = <Uri>[];
      final client = MacCmsClient(
        const VodSite(
          key: 'k',
          name: 'n',
          api: 'https://example.com/api.php/provide/vod/',
          type: 1,
        ),
        fetch: (uri) async {
          seen.add(uri);
          return '{"code":1,"page":1,"pagecount":1,"list":[]}';
        },
      );
      await client.listFiltered(
        typeId: '2',
        page: 1,
        filter: const {
          'class': '国产剧',
          'area': '大陆',
          'year': '2026',
          'by': 'score',
        },
      );
      await client.list(typeId: '2', page: 1);
      expect(seen[0].queryParameters['vod_class'], '国产剧');
      expect(seen[0].queryParameters['vod_area'], '大陆');
      expect(seen[0].queryParameters['vod_year'], '2026');
      expect(seen[0].queryParameters.containsKey('by'), isFalse);
      expect(seen[1].queryParameters.containsKey('vod_area'), isFalse);
    });

    test('vod_area kept as 地区 line in description (JSON + XML)', () {
      const site = VodSite(
        key: 'k',
        name: 'n',
        api: 'https://example.com/api.php/provide/vod/',
        type: 1,
      );
      final page = MacCmsParser.parseJsonPage(
        '{"code":1,"list":[{"vod_id":1,"vod_name":"片","vod_area":"香港",'
        '"vod_content":"简介"}]}',
        site,
      );
      expect(page.items.single.description, '地区：香港\n简介');
      final xmlPage = MacCmsParser.parseXmlPage(
        '<rss><list page="1" pagecount="1"><video><id>2</id>'
        '<name>片2</name><area>日本</area><des></des></video></list></rss>',
        site,
      );
      expect(xmlPage.items.single.description, '地区：日本');
      expect(descriptionWithArea('地区：香港\n简介', '香港'), '地区：香港\n简介');
      expect(descriptionWithArea('简介', ''), '简介');
    });
  });

  group('horizontalSwipeDelta', () {
    test('threshold >60dp and horizontal > 2x vertical', () {
      expect(horizontalSwipeDelta(const Offset(-60, 0)), 0);
      expect(horizontalSwipeDelta(const Offset(-61, 0)), 1);
      expect(horizontalSwipeDelta(const Offset(61, 0)), -1);
      expect(horizontalSwipeDelta(const Offset(-100, 49)), 1);
      expect(horizontalSwipeDelta(const Offset(-100, 50)), 0);
      expect(horizontalSwipeDelta(const Offset(-100, 80)), 0);
      expect(horizontalSwipeDelta(const Offset(0, -200)), 0);
      expect(horizontalSwipeDelta(const Offset(-30, 5)), 0);
    });

    test('category swipe target: edges decline (fall through to tab)', () {
      const ids = <String?>[null, '1', '2'];
      expect(swipeCategoryTarget(ids, null, 1)?.id, '1');
      expect(swipeCategoryTarget(ids, '1', 1)?.id, '2');
      expect(swipeCategoryTarget(ids, '2', 1), isNull);
      expect(swipeCategoryTarget(ids, '1', -1)?.id, isNull);
      expect(swipeCategoryTarget(ids, null, -1), isNull);
      expect(swipeCategoryTarget(ids, 'gone', 1), isNull);
    });
  });

  group('filter widgets', () {
    testWidgets('chips row clears one dimension / all', (tester) async {
      VodContentFilter? changed;
      await tester.pumpWidget(
        MaterialApp(
          theme: mochiTheme(dark: false),
          home: Scaffold(
            body: VodFilterChipsRow(
              filter: const VodContentFilter(
                area: '大陆',
                year: '2026',
                sort: VodSort.rating,
              ),
              currentYear: 2026,
              onChanged: (f) => changed = f,
            ),
          ),
        ),
      );
      expect(find.text('地区：大陆'), findsOneWidget);
      expect(find.text('年份：2026'), findsOneWidget);
      expect(find.text('排序：评分最高'), findsOneWidget);
      await tester.tap(
        find
            .descendant(
              of: find.byType(InputChip).first,
              matching: find.byType(Icon),
            )
            .first,
      );
      expect(changed?.area, isNull);
      expect(changed?.year, '2026');
      await tester.tap(find.text('全部清除'));
      expect(changed?.isActive, isFalse);
    });

    testWidgets('editor emits draft changes per dimension', (tester) async {
      var draft = const VodContentFilter();
      await tester.pumpWidget(
        MaterialApp(
          theme: mochiTheme(dark: false),
          home: Scaffold(
            body: SingleChildScrollView(
              child: StatefulBuilder(
                builder: (context, setState) => VodContentFilterEditor(
                  filter: draft,
                  typeOptions: const ['国产剧', '电影'],
                  currentYear: 2026,
                  onChanged: (f) => setState(() => draft = f),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('国产剧'));
      await tester.pump();
      expect(draft.type, '国产剧');
      await tester.tap(find.text('香港'));
      await tester.pump();
      expect(draft.area, '香港');
      await tester.ensureVisible(find.text('2025'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('2025'));
      await tester.pump();
      expect(draft.year, '2025');
      await tester.ensureVisible(find.text('评分最高'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('评分最高'));
      await tester.pump();
      expect(draft.sort, VodSort.rating);
      expect(find.textContaining('未提供类型/地区/年份'), findsOneWidget);
    });
  });
}
