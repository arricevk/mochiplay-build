import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/vod_tab.dart';
import 'package:mochiplay/services/store.dart';
import 'package:mochiplay/theme.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v0.21 site picker positioning: opens at the remembered
/// scroll spot (same current site) or auto-located at the
/// current site (highlighted), 「最近使用」 picks pin above
/// 全部站点， favorites keep their pinned order in the main
/// list. Offset math is exact over the two VariedExtent tiers
/// so a 1339-site list locates without laying out off-screen
/// rows.

VodSite site(String key, String name) => VodSite(
  key: key,
  name: name,
  api: 'https://$key.example/api.php/provide/vod/',
  type: 1,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(SitePickerSession.resetForTest);

  group('pushRecentSiteKey', () {
    test('most-recent first, de-duplicated', () {
      expect(pushRecentSiteKey(['a', 'b', 'c'], 'b'), ['b', 'a', 'c']);
      expect(pushRecentSiteKey(['a', 'b'], 'd'), ['d', 'a', 'b']);
      expect(pushRecentSiteKey(const [], 'a'), ['a']);
    });

    test('capped at sitePickerRecentMax', () {
      var keys = <String>[];
      for (var i = 0; i < 20; i++) {
        keys = pushRecentSiteKey(keys, 'k$i');
      }
      expect(keys.length, sitePickerRecentMax);
      expect(keys.first, 'k19');
      expect(keys.last, 'k${20 - sitePickerRecentMax}');
    });

    test('empty key is a no-op', () {
      expect(pushRecentSiteKey(['a'], ''), ['a']);
    });
  });

  group('recentSitesForPicker', () {
    final available = [site('a', '甲站'), site('b', '乙站'), site('c', '丙站')];

    test('recency order, only still-available sites', () {
      final recents = recentSitesForPicker(available, ['c', 'gone', 'a']);
      expect(recents.map((s) => s.key), ['c', 'a']);
    });

    test('duplicate keys collapse, empty inputs stay empty', () {
      expect(
        recentSitesForPicker(available, ['b', 'b']).map((s) => s.key),
        ['b'],
      );
      expect(recentSitesForPicker(available, const []), isEmpty);
      expect(recentSitesForPicker(const [], ['a']), isEmpty);
    });

    test('favorites keep pinned order in the main list', () {
      final groups = groupSitesForPicker(
        available,
        favoriteKeys: {'c'},
      );
      expect(groups.available.map((s) => s.key), ['c', 'a', 'b']);
      // Recents are a separate pinned copy; main order untouched.
      expect(
        recentSitesForPicker(groups.available, ['b']).map((s) => s.key),
        ['b'],
      );
      expect(groups.available.map((s) => s.key), ['c', 'a', 'b']);
    });
  });

  group('sitePickerOffsetForSite', () {
    double extentOf(VodSite s, bool shielded) =>
        siteRowExtent(s, crossWidth: 390, textScale: 1);

    test('exact cumulative offset deep in a 1339-site list', () {
      final sites = [
        for (var i = 0; i < 1339; i++)
          site(
            's$i',
            i % 3 == 0 ? '优质资源｜高清影视蓝光原盘精选合集专线站点$i' : '采集站$i',
          ),
      ];
      // Both extent tiers really occur.
      final extents = sites.map((s) => extentOf(s, false)).toSet();
      expect(extents, containsAll([siteRowExtentOneLine, siteRowExtentTwoLines]));
      const target = 1000;
      var expected = 0.0;
      for (var i = 0; i < target; i++) {
        expected += extentOf(sites[i], false);
      }
      final offset = sitePickerOffsetForSite(
        recents: const [],
        groups: (available: sites, unavailable: const [], shielded: const []),
        key: 's$target',
        shieldedExpanded: false,
        unavailableExpanded: false,
        extentOf: extentOf,
      );
      expect(offset, expected);
    });

    test('recent copy wins; main-list offset includes the '
        'pinned section', () {
      final a = site('a', '甲站');
      final b = site('b', '乙站');
      final c = site('c', '丙站');
      final groups = (
        available: [a, b, c],
        unavailable: const <VodSite>[],
        shielded: const <VodSite>[],
      );
      // b pinned in recents: label header only above it.
      expect(
        sitePickerOffsetForSite(
          recents: [b],
          groups: groups,
          key: 'b',
          shieldedExpanded: false,
          unavailableExpanded: false,
          extentOf: extentOf,
        ),
        sitePickerLabelHeaderExtent,
      );
      // a only in main list: both labels + recent row + nothing
      // above it inside 全部站点.
      expect(
        sitePickerOffsetForSite(
          recents: [b],
          groups: groups,
          key: 'a',
          shieldedExpanded: false,
          unavailableExpanded: false,
          extentOf: extentOf,
        ),
        sitePickerLabelHeaderExtent * 2 + extentOf(b, false),
      );
    });

    test('collapsed folds return null, expanded folds offset '
        'past their headers', () {
      final a = site('a', '甲站');
      final dead = site('dead', '死站');
      final weird = site('weird', '怪站');
      final groups = (
        available: [a],
        unavailable: [weird],
        shielded: [dead],
      );
      double? offsetFor(
        String key, {
        bool shielded = false,
        bool unavailable = false,
      }) => sitePickerOffsetForSite(
        recents: const [],
        groups: groups,
        key: key,
        shieldedExpanded: shielded,
        unavailableExpanded: unavailable,
        extentOf: extentOf,
      );
      expect(offsetFor('dead'), isNull);
      expect(offsetFor('weird'), isNull);
      expect(offsetFor('absent'), isNull);
      expect(
        offsetFor('dead', shielded: true),
        extentOf(a, false) + sitePickerSectionHeaderExtent,
      );
      expect(
        offsetFor('weird', shielded: true, unavailable: true),
        extentOf(a, false) +
            sitePickerSectionHeaderExtent +
            extentOf(dead, true) +
            sitePickerSectionHeaderExtent,
      );
      // Shielded collapsed: its rows take no space.
      expect(
        offsetFor('weird', unavailable: true),
        extentOf(a, false) + sitePickerSectionHeaderExtent * 2,
      );
    });

    testWidgets('jump with the computed offset lands the target '
        'row in the viewport (1339 sites)', (tester) async {
      final sites = [
        for (var i = 0; i < 1339; i++)
          site(
            's$i',
            i % 3 == 0 ? '优质资源｜高清影视蓝光原盘精选合集专线站点$i' : '采集站$i',
          ),
      ];
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 390,
              height: 600,
              child: CustomScrollView(
                controller: controller,
                slivers: [
                  SliverVariedExtentList.builder(
                    itemExtentBuilder: (i, dims) => siteRowExtent(
                      sites[i],
                      crossWidth: dims.crossAxisExtent,
                      textScale: 1,
                    ),
                    itemCount: sites.length,
                    itemBuilder: (_, i) => Text(sites[i].name),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      const target = 1200;
      final offset = sitePickerOffsetForSite(
        recents: const [],
        groups: (available: sites, unavailable: const [], shielded: const []),
        key: 's$target',
        shieldedExpanded: false,
        unavailableExpanded: false,
        extentOf: extentOf,
      )!;
      controller.jumpTo(offset);
      await tester.pump();
      expect(find.text(sites[target].name), findsOneWidget);
      final rect = tester.getRect(find.text(sites[target].name));
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.top, lessThan(600));
      expect(find.text(sites.first.name), findsNothing);
    });
  });

  group('SitePickerSession persistence', () {
    test('loads recents + remembered scroll from prefs', () async {
      SharedPreferences.setMockInitialValues({
        'site_picker_recent_keys_v1': ['b', 'a'],
        'site_picker_scroll_offset_v1': 4321.0,
        'site_picker_scroll_current_key_v1': 'a',
        'site_picker_shielded_expanded_v1': true,
      });
      await SitePickerSession.ensureLoaded();
      expect(SitePickerSession.recentKeys, ['b', 'a']);
      expect(SitePickerSession.scrollOffset, 4321.0);
      expect(SitePickerSession.scrollCurrentKey, 'a');
      expect(SitePickerSession.shieldedExpanded, isTrue);
      expect(SitePickerSession.unavailableExpanded, isFalse);
    });

    test('recordPick + rememberScroll persist', () async {
      SharedPreferences.setMockInitialValues({});
      await SitePickerSession.ensureLoaded();
      SitePickerSession.recordPick('x');
      SitePickerSession.recordPick('y');
      SitePickerSession.recordPick('x');
      SitePickerSession.rememberScroll(
        offset: 1234.5,
        currentKey: 'x',
        shieldedExpanded: false,
        unavailableExpanded: true,
      );
      // Fire-and-forget writes land on the next microtask turns.
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('site_picker_recent_keys_v1'), ['x', 'y']);
      expect(prefs.getDouble('site_picker_scroll_offset_v1'), 1234.5);
      expect(prefs.getString('site_picker_scroll_current_key_v1'), 'x');
      expect(prefs.getBool('site_picker_unavailable_expanded_v1'), isTrue);
      expect(SitePickerSession.recentKeys, ['x', 'y']);
    });
  });

  group('picker sheet widgets', () {
    String nameOf(int i) => '采集站${i.toString().padLeft(2, '0')}号';

    Future<AppState> seedState({int count = 80}) async {
      final sites = [for (var i = 0; i < count; i++) site('s$i', nameOf(i))];
      SharedPreferences.setMockInitialValues({
        'seeded_v1': true,
        'sources_v1': jsonEncode([
          {
            'id': 'src1',
            'name': '测试源',
            'url': 'https://src.example/config.json',
            'type': 'auto',
            'builtin': false,
            'lastUpdated': DateTime.now().toIso8601String(),
          },
        ]),
        'sites_v1_src1': jsonEncode(sites.map((s) => s.toJson()).toList()),
        'settings_v1': jsonEncode({
          'currentSiteKey': 's0',
          'favoriteSiteKeys': ['s70'],
        }),
      });
      final state = AppState(await Store.open());
      await state.init();
      return state;
    }

    Future<void> pumpVod(WidgetTester tester, AppState state) async {
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: mochiTheme(dark: false),
            home: Scaffold(body: VodTab(onGoSources: () {})),
          ),
        ),
      );
      // Mocked HTTP fails every load; let auto-fallback settle so
      // the current site is stable before opening the picker.
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    Future<void> openPicker(WidgetTester tester, AppState state) async {
      await tester.tap(find.text(state.currentSite!.name).first);
      await tester.pumpAndSettle();
      expect(find.text('选择点播站点'), findsOneWidget);
    }

    testWidgets('最近使用 pinned on top, current highlighted, '
        'favorite still first in 全部站点； picking records recency',
        (tester) async {
      final state = await seedState();
      await pumpVod(tester, state);
      await SitePickerSession.ensureLoaded();
      SitePickerSession.recentKeys = [state.currentSite!.key, 's50'];
      await openPicker(tester, state);
      expect(find.text('最近使用'), findsOneWidget);
      expect(find.text('全部站点'), findsOneWidget);
      // Recent copy of s50 at the top (main copy is deep, unbuilt).
      expect(find.text(nameOf(50)), findsOneWidget);
      // Current site highlighted with its chip.
      expect(find.textContaining('当前 ·'), findsOneWidget);
      // Favorite s70 pinned first inside 全部站点, near the top.
      expect(find.text(nameOf(70)), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('最近使用')).dy,
        lessThan(tester.getTopLeft(find.text(nameOf(70))).dy),
      );

      // Pick the recent s50: it becomes current + most-recent.
      await tester.tap(find.text(nameOf(50)));
      await tester.pumpAndSettle();
      expect(state.currentSite!.key, 's50');
      expect(SitePickerSession.recentKeys.first, 's50');

      // Reopen: s50 now heads 最近使用 and carries the 当前 chip.
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      await openPicker(tester, state);
      expect(find.text('最近使用'), findsOneWidget);
      expect(find.textContaining('当前 ·'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('opens auto-located at a deep current site '
        'when nothing is remembered', (tester) async {
      final state = await seedState();
      await pumpVod(tester, state);
      await openPicker(tester, state);
      // Pick a deep site via search (manual pick: load failure
      // must not auto-switch away from it).
      await tester.enterText(find.byType(TextField), nameOf(55));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      // .last: the search field's EditableText also matches.
      await tester.tap(find.text(nameOf(55)).last);
      await tester.pumpAndSettle();
      expect(state.currentSite!.key, 's55');
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(state.currentSite!.key, 's55');

      // Forget recents + scroll spot: reopening must locate the
      // deep current row in the main list, not open at the top.
      SitePickerSession.recentKeys = [];
      SitePickerSession.scrollOffset = null;
      SitePickerSession.scrollCurrentKey = null;
      await openPicker(tester, state);
      expect(find.text('最近使用'), findsNothing);
      expect(find.textContaining('当前 ·'), findsOneWidget);
      expect(find.text(nameOf(55)), findsWidgets);
      expect(find.text(nameOf(1)), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('remembered scroll position is restored on '
        'reopen while the current site is unchanged', (tester) async {
      final state = await seedState();
      await pumpVod(tester, state);
      await openPicker(tester, state);
      await tester.drag(
        find.byType(CustomScrollView).last,
        const Offset(0, -2400),
      );
      await tester.pumpAndSettle();
      // A deep row is on screen now; remember which.
      final deepNames = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data ?? '')
          .where((d) => RegExp(r'^采集站[3-9]\d号$').hasMatch(d))
          .toList();
      expect(deepNames, isNotEmpty);
      final deepName = deepNames.first;

      // Close without picking, reopen: same spot, not the top.
      Navigator.of(tester.element(find.text('选择点播站点'))).pop();
      await tester.pumpAndSettle();
      expect(find.text('选择点播站点'), findsNothing);
      expect(SitePickerSession.scrollOffset, greaterThan(1000));
      expect(
        SitePickerSession.scrollCurrentKey,
        state.currentSite!.key,
      );

      await openPicker(tester, state);
      expect(find.text(deepName), findsOneWidget);
      expect(find.text(nameOf(1)), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
