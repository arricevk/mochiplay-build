import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/vod_tab.dart';
import 'package:mochiplay/services/maccms.dart';

// v0.13 site picker: grouping/folding logic + category whitelist.
// The sheet itself needs a seeded AppState (sites are private), so
// the picker logic lives in pure helpers and is tested here; the
// sheet is a thin rendering of groupSitesForPicker's result.

VodSite site(
  String key,
  String name, {
  required int type,
  required String api,
  String ext = '',
}) => VodSite(key: key, name: name, api: api, type: type, ext: ext);

final jsonSite = site(
  'json',
  'Alpha 采集',
  type: 1,
  api: 'https://a.example/api.php/provide/vod/',
);
final xmlSite = site(
  'xml',
  'Beta 采集XML',
  type: 0,
  api: 'https://b.example/api.php/provide/vod/at/xml/',
);
final remoteSite = site(
  'remote',
  'Gamma 远程',
  type: 3,
  api: 'https://c.example/spider',
);
final xpathSite = site(
  'xpath',
  'Delta XPath',
  type: 3,
  api: 'csp_XPath',
  ext: 'https://d.example/rule.json',
);
final drpySite = site(
  'drpy',
  'Epsilon JS',
  type: 3,
  api: 'csp_Drpy',
  ext: 'https://e.example/rule.js',
);
final probeSite = site(
  'probe',
  'Zeta 探测',
  type: 3,
  api: 'csp_Something',
  ext: 'https://f.example/',
);
final jarSite = site('jar', 'Eta Jar站', type: 3, api: 'csp_Bili');
final unknownSite = site('unknown', 'Theta 未知', type: 9, api: 'whatever');

final all = [
  jarSite,
  jsonSite,
  unknownSite,
  xmlSite,
  remoteSite,
  xpathSite,
  drpySite,
  probeSite,
];

void main() {
  group('site kind classification (chip labels)', () {
    test('each kind gets its picker label', () {
      expect(jsonSite.kindLabel, '采集');
      expect(xmlSite.kindLabel, '采集XML');
      expect(remoteSite.kindLabel, '远程');
      expect(xpathSite.kindLabel, 'XPath');
      expect(drpySite.kindLabel, 'JS规则');
      expect(probeSite.kindLabel, '探测');
      expect(jarSite.kindLabel, 'jar');
      expect(unknownSite.kindLabel, '未知');
    });
  });

  group('groupSitesForPicker', () {
    test('available first-class, jar/unknown folded to unavailable', () {
      final groups = groupSitesForPicker(all, favoriteKeys: const {});
      expect(groups.available.map((s) => s.key), [
        'json',
        'xml',
        'remote',
        'xpath',
        'drpy',
        'probe',
      ]);
      expect(groups.unavailable.map((s) => s.key), ['jar', 'unknown']);
      // 标题计数：可用 X · 不可用 Y
      expect(groups.available.length, 6);
      expect(groups.unavailable.length, 2);
    });

    test('favorites pinned first inside each group, order stable', () {
      final groups = groupSitesForPicker(
        all,
        favoriteKeys: {'xpath', 'unknown', 'json'},
      );
      expect(groups.available.map((s) => s.key), [
        'json',
        'xpath',
        'xml',
        'remote',
        'drpy',
        'probe',
      ]);
      expect(groups.unavailable.map((s) => s.key), ['unknown', 'jar']);
    });

    test('query filters both groups, case-insensitive', () {
      final groups = groupSitesForPicker(
        all,
        favoriteKeys: const {},
        query: 'ALPHA',
      );
      expect(groups.available.map((s) => s.key), ['json']);
      expect(groups.unavailable, isEmpty);
    });

    test('query hitting only a jar site leaves it in unavailable '
        '(sheet auto-expands that section while searching)', () {
      final groups = groupSitesForPicker(
        all,
        favoriteKeys: const {},
        query: 'jar站',
      );
      expect(groups.available, isEmpty);
      expect(groups.unavailable.map((s) => s.key), ['jar']);
    });

    test('no hits at all gives two empty groups', () {
      final groups = groupSitesForPicker(
        all,
        favoriteKeys: const {},
        query: '不存在的站',
      );
      expect(groups.available, isEmpty);
      expect(groups.unavailable, isEmpty);
    });

    test('does not mutate the input list', () {
      final input = [...all];
      groupSitesForPicker(input, favoriteKeys: {'probe', 'jar'});
      expect(input, all);
    });
  });

  group('visibleSiteCategories', () {
    const cats = [
      MacCmsCategory('1', '电影'),
      MacCmsCategory('2', '电视剧'),
      MacCmsCategory('3', '动漫'),
    ];

    test('empty whitelist shows everything', () {
      expect(visibleSiteCategories(cats, const []), cats);
    });

    test('whitelist by name narrows, fetched order kept', () {
      final visible = visibleSiteCategories(cats, ['动漫', '电影']);
      expect(visible.map((c) => c.name), ['电影', '动漫']);
    });

    test('whitelist by id also matches', () {
      final visible = visibleSiteCategories(cats, ['2']);
      expect(visible.map((c) => c.name), ['电视剧']);
    });

    test('whitelist matching nothing hides all (最新 still shown '
        'by the caller)', () {
      expect(visibleSiteCategories(cats, ['综艺']), isEmpty);
    });
  });
}
