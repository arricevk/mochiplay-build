// Regression: (1) 点播分类保留 — opening an entry snapshots the
// browsing context and restores it after playback/resolve ends,
// however it ends; openPlayer's future completes only after the
// player route pops. (2) 梳理砍掉只留测速 — no UI entry or
// automatic trigger starts screening; manual 测速 remains.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/vod_tab.dart';
import 'package:mochiplay/services/maccms.dart';

MediaEntry _e(String id) => MediaEntry(id: id, title: id, url: '');

VodBrowseSnapshot _snapshot({
  List<MacCmsCategory>? categories,
  List<MediaEntry>? items,
}) => VodBrowseSnapshot(
  siteKey: 'site-a',
  loadedSiteKey: 'site-a',
  categoryId: '2',
  categories:
      categories ??
      const [MacCmsCategory('1', '电影'), MacCmsCategory('2', '电视剧')],
  items: items ?? [_e('a'), _e('b')],
  page: 3,
  pageCount: 9,
  keyword: '',
  siteMode: true,
  group: null,
  sourceId: null,
  siteError: null,
);

bool _needs(
  VodBrowseSnapshot s, {
  String? currentSiteKey = 'site-a',
  String? loadedSiteKey = 'site-a',
  String? categoryId = '2',
  String keyword = '',
  bool siteMode = true,
}) => vodBrowseNeedsRestore(
  s,
  currentSiteKey: currentSiteKey,
  loadedSiteKey: loadedSiteKey,
  categoryId: categoryId,
  keyword: keyword,
  siteMode: siteMode,
);

void main() {
  group('vod browse snapshot/restore decision', () {
    test('unchanged context needs no restore', () {
      expect(_needs(_snapshot()), isFalse);
    });

    test('current site moved by cross-source/health fallback', () {
      expect(_needs(_snapshot(), currentSiteKey: 'site-b'), isTrue);
      expect(_needs(_snapshot(), currentSiteKey: null), isTrue);
    });

    test('loaded marker cleared by a reload under the player', () {
      expect(_needs(_snapshot(), loadedSiteKey: null), isTrue);
      expect(_needs(_snapshot(), loadedSiteKey: 'site-b'), isTrue);
    });

    test('category or keyword lost', () {
      expect(_needs(_snapshot(), categoryId: null), isTrue);
      expect(_needs(_snapshot(), categoryId: '1'), isTrue);
      expect(_needs(_snapshot(), keyword: 'x'), isTrue);
    });

    test('site/local mode flipped', () {
      expect(_needs(_snapshot(), siteMode: false), isTrue);
    });

    test('snapshot copies categories/items (later mutation safe)', () {
      final categories = [const MacCmsCategory('2', '电视剧')];
      final items = [_e('a')];
      final s = _snapshot(categories: categories, items: items);
      categories.clear();
      items.clear();
      expect(s.categories.map((c) => c.id), ['2']);
      expect(s.items.map((e) => e.id), ['a']);
      expect(s.page, 3);
      expect(s.pageCount, 9);
    });
  });

  group('openPlayer future semantics (source guard)', () {
    final entryCard = File('lib/widgets/entry_card.dart').readAsStringSync();
    final vod = File('lib/pages/vod_tab.dart').readAsStringSync();

    test('openPlayer is Future<void> and awaits the player route', () {
      expect(entryCard, contains('Future<void> openPlayer('));
      expect(entryCard, contains('await Navigator.of(context).push('));
      expect(entryCard, contains('await _resolveThenOpen('));
    });

    test('vod opens entries through snapshot/restore wrapper', () {
      expect(vod, contains('_openWithBrowseRestore(state, () async {'));
      expect(vod, contains('await openPlayer(context, entry);'));
      expect(vod, contains('await openPlayer(context, full);'));
      // Lazy load must not fire while an entry is open above the tab.
      expect(vod, contains('_entryOpenDepth == 0'));
      // Restore pins the original site without re-persisting it
      // (a noResource verdict would fall back again otherwise).
      expect(vod, contains('selectSite(site, persist: false)'));
    });
  });

  group('梳理 removed, 测速 kept (source guard)', () {
    String read(String path) => File(path).readAsStringSync();
    final pages = {
      'sources': read('lib/pages/sources_tab.dart'),
      'vod': read('lib/pages/vod_tab.dart'),
      'settings': read('lib/pages/settings_page.dart'),
      'home': read('lib/pages/home_tab.dart'),
    };

    test('no screening entry or wording in any page', () {
      for (final e in pages.entries) {
        for (final banned in [
          '梳理源',
          '重新梳理',
          '取消梳理',
          '开始梳理',
          '源梳理速度',
          '梳理速度',
          'startManualScreening',
          'resumeScreening',
          'retryFailedScreening',
          'cancelScreening',
          'screeningNotifier',
          'retestPendingIncrementally',
        ]) {
          expect(e.value, isNot(contains(banned)), reason: '${e.key}: $banned');
        }
      }
    });

    test('manual 测速 entries remain', () {
      expect(pages['sources'], contains('测速'));
      expect(pages['sources'], contains('speedTestSites'));
      expect(pages['vod'], contains('快速测速'));
      expect(pages['vod'], contains('深度验证'));
      expect(pages['vod'], contains('speedTestSites'));
      expect(pages['home'], contains('源测速'));
      expect(pages['home'], contains('probeLiveChannels'));
    });

    test('nothing auto-starts screening on add/startup/refresh', () {
      final appState = read('lib/app_state.dart');
      // Only the legacy definitions may mention the entry points;
      // addSource/startup/refresh bodies must not call them.
      final addSource = appState.substring(
        appState.indexOf('Future<SubscriptionSource> addSource('),
        appState.indexOf('Future<void> removeSource('),
      );
      expect(addSource, isNot(contains('Screening')));
      expect(appState, isNot(contains('resumable: true')));
      expect(pages['sources'], isNot(contains('现在梳理')));
    });
  });
}
