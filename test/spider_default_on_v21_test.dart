import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/settings_page.dart';
import 'package:mochiplay/services/drpy_engine.dart' show DrpyGateState;
import 'package:mochiplay/services/site_engine.dart';
import 'package:mochiplay/services/store.dart';
import 'package:mochiplay/settings.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v0.21 item 4: jar/JS support defaults ON with no risk
/// confirmation and no per-item approval (user's informed
/// decision). The settings master switches remain, md5
/// integrity checks are untouched, and the unlock banner is
/// gone (covered in site_health/v019 tests).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('settings default-on + v0.21 migration', () {
    test('new install defaults: both on, marker set', () {
      const s = AppSettings();
      expect(s.spiderJarEnabled, isTrue);
      expect(s.spiderJsEnabled, isTrue);
      expect(s.spiderDefaultOnV21, isTrue);
      final back = AppSettings.fromJson(s.toJson());
      expect(back.spiderJarEnabled, isTrue);
      expect(back.spiderJsEnabled, isTrue);
    });

    test('empty/legacy json (no spider fields) defaults on', () {
      final s = AppSettings.fromJson(const {});
      expect(s.spiderJarEnabled, isTrue);
      expect(s.spiderJsEnabled, isTrue);
      expect(s.spiderDefaultOnV21, isTrue);
    });

    test('upgrade: old persisted default false becomes on', () {
      // Pre-v0.21 installs persisted the untouched default false
      // with no approvals and no migration marker.
      final s = AppSettings.fromJson(const {
        'spiderJarEnabled': false,
        'spiderJarApproved': <String>[],
        'spiderJsEnabled': false,
        'spiderJsApproved': <String>[],
      });
      expect(s.spiderJarEnabled, isTrue);
      expect(s.spiderJsEnabled, isTrue);
      expect(s.spiderDefaultOnV21, isTrue);
    });

    test('upgrade: used-then-switched-off stays off', () {
      // Approvals present + false = the user had it on, approved
      // items, then manually switched it off before v0.21.
      final s = AppSettings.fromJson(const {
        'spiderJarEnabled': false,
        'spiderJarApproved': ['md5:abc'],
        'spiderJsEnabled': false,
        'spiderJsApproved': ['https://rules.example/site.js'],
      });
      expect(s.spiderJarEnabled, isFalse);
      expect(s.spiderJsEnabled, isFalse);
    });

    test('upgrade: switches already on stay on', () {
      final s = AppSettings.fromJson(const {
        'spiderJarEnabled': true,
        'spiderJsEnabled': true,
      });
      expect(s.spiderJarEnabled, isTrue);
      expect(s.spiderJsEnabled, isTrue);
    });

    test('migration is per-switch', () {
      final s = AppSettings.fromJson(const {
        'spiderJarEnabled': false,
        'spiderJarApproved': ['md5:abc'],
        'spiderJsEnabled': false,
        'spiderJsApproved': <String>[],
      });
      expect(s.spiderJarEnabled, isFalse);
      expect(s.spiderJsEnabled, isTrue);
    });

    test('after migration, manual off persists across restarts', () {
      // First launch after upgrade migrates to on + marker.
      final migrated = AppSettings.fromJson(const {
        'spiderJarEnabled': false,
        'spiderJsEnabled': false,
      });
      expect(migrated.spiderJarEnabled, isTrue);
      // User then switches both off in settings; the persisted
      // marker makes the off stick on the next launch.
      final off = migrated.copyWith(
        spiderJarEnabled: false,
        spiderJsEnabled: false,
      );
      final relaunched = AppSettings.fromJson(off.toJson());
      expect(relaunched.spiderJarEnabled, isFalse);
      expect(relaunched.spiderJsEnabled, isFalse);
      // And switching back on sticks too.
      final on = relaunched.copyWith(
        spiderJarEnabled: true,
        spiderJsEnabled: true,
      );
      final again = AppSettings.fromJson(on.toJson());
      expect(again.spiderJarEnabled, isTrue);
      expect(again.spiderJsEnabled, isTrue);
    });
  });

  group('app state gating without approval', () {
    const jarSite = VodSite(
      key: 'jar1',
      name: 'jar站',
      api: 'csp_Foo',
      type: 3,
      sourceId: 'src1',
      jarUrl: 'https://jar.example/spider.jar',
      jarMd5: 'abc123',
    );
    const drpySite = VodSite(
      key: 'js1',
      name: 'drpy站',
      api: 'https://engine.example/drpy.min.js',
      type: 3,
      sourceId: 'src1',
      ext: 'https://rules.example/site.js',
    );

    Future<AppState> seedState(Map<String, dynamic> settings) async {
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
        'sites_v1_src1': jsonEncode([jarSite.toJson(), drpySite.toJson()]),
        'settings_v1': jsonEncode(settings),
      });
      final state = AppState(await Store.open());
      await state.init();
      return state;
    }

    test('upgraded install: jar/drpy usable with zero approvals', () async {
      // Old persisted defaults, no approvals ever granted.
      final state = await seedState({
        'spiderJarEnabled': false,
        'spiderJsEnabled': false,
      });
      expect(state.settings.spiderJarApproved, isEmpty);
      expect(state.settings.spiderJsApproved, isEmpty);
      expect(state.siteSupported(jarSite), isTrue);
      expect(state.drpySiteLocked(drpySite), isFalse);
      expect(state.lockedSiteKeys, isEmpty);
      expect(state.supportedSites.map((s) => s.key), contains('jar1'));
      // The drpy execution gate is synced open for every rule
      // source; no per-rule approval stands in the way.
      state.siteClient(drpySite);
      expect(SiteEngine.drpyJsEnabled, isTrue);
      expect(SiteEngine.drpyGate(drpySite), DrpyGateState.approved);
    });

    test(
      'master switches off: jar unsupported, drpy locked/shielded',
      () async {
        final state = await seedState({
          'spiderJarEnabled': false,
          'spiderJsEnabled': false,
          'spiderDefaultOnV21': true,
        });
        expect(state.siteSupported(jarSite), isFalse);
        expect(state.drpySiteLocked(drpySite), isTrue);
        expect(state.lockedSiteKeys, containsAll(['jar1', 'js1']));
        expect(
          () => state.siteClient(jarSite),
          throwsA(
            predicate(
              (e) => e.toString().contains('已在设置关闭'),
              'points at the settings switch',
            ),
          ),
        );
        state.siteClient(drpySite);
        expect(SiteEngine.drpyJsEnabled, isFalse);
        expect(SiteEngine.drpyGate(drpySite), DrpyGateState.disabled);
      },
    );

    test('toggling JS switch in settings re-syncs the gate', () async {
      final state = await seedState(const {});
      state.siteClient(drpySite);
      expect(SiteEngine.drpyGate(drpySite), DrpyGateState.approved);
      await state.updateSettings(
        state.settings.copyWith(spiderJsEnabled: false),
      );
      expect(state.drpySiteLocked(drpySite), isTrue);
      expect(SiteEngine.drpyJsEnabled, isFalse);
      await state.updateSettings(
        state.settings.copyWith(spiderJsEnabled: true),
      );
      expect(state.drpySiteLocked(drpySite), isFalse);
      expect(SiteEngine.drpyGate(drpySite), DrpyGateState.approved);
    });
  });

  group('settings page switches', () {
    testWidgets('direct toggle, no risk dialog, no approval manager', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900, 4200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      final state = AppState(await Store.open());
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: const MaterialApp(home: SettingsPage()),
        ),
      );
      await tester.pump();
      await tester.scrollUntilVisible(
        find.text('Spider jar 支持'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      expect(find.text('Spider jar 支持'), findsOneWidget);
      expect(find.text('JS 规则支持（drpy）'), findsOneWidget);
      expect(find.textContaining('默认开启'), findsWidgets);
      // Cache clearing stays; per-item approval management is gone.
      expect(find.text('清除 jar 缓存'), findsOneWidget);
      expect(find.textContaining('授权管理'), findsNothing);
      expect(find.textContaining('清除 jar 缓存与授权'), findsNothing);

      Finder switchFor(String title) => find.descendant(
        of: find.ancestor(
          of: find.text(title),
          matching: find.byType(SwitchListTile),
        ),
        matching: find.byType(Switch),
      );

      // Default on; toggling off/on never pops a confirmation.
      expect(state.settings.spiderJarEnabled, isTrue);
      await tester.tap(switchFor('Spider jar 支持'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(state.settings.spiderJarEnabled, isFalse);
      await tester.tap(switchFor('Spider jar 支持'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.textContaining('我已了解风险'), findsNothing);
      expect(state.settings.spiderJarEnabled, isTrue);

      expect(state.settings.spiderJsEnabled, isTrue);
      await tester.scrollUntilVisible(
        find.text('JS 规则支持（drpy）'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(switchFor('JS 规则支持（drpy）'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(state.settings.spiderJsEnabled, isFalse);
      await tester.tap(switchFor('JS 规则支持（drpy）'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(state.settings.spiderJsEnabled, isTrue);
    });
  });
}
