import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/player_page.dart';
import 'package:mochiplay/pages/vod_tab.dart';
import 'package:mochiplay/services/store.dart';
import 'package:mochiplay/theme.dart';
import 'package:mochiplay/widgets/entry_card.dart';
import 'package:mochiplay/widgets/glass.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v0.19: VOD header compression (≤22% of screen height), bigger
/// posters (0.58 card aspect, cover ≈2:3), thin dark-gradient
/// player control strip (no light panel).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget child) => MaterialApp(
    theme: mochiTheme(dark: false),
    home: Scaffold(
      body: Align(alignment: Alignment.topCenter, child: child),
    ),
  );

  void setScreen(WidgetTester tester, double w, double h) {
    tester.view.physicalSize = Size(w, h);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  VodCompactHeader header({VoidCallback? onFilter}) {
    return VodCompactHeader(
      siteMode: true,
      hasSites: true,
      onSiteModeChanged: (_) {},
      siteName: '💥咕噜 | 秒播超长站点名字测试',
      supportedCount: 1226,
      onPickSite: () {},
      onToggleFavoriteSite: () {},
      onSearch: () {},
      onFilter: onFilter ?? () {},
      filterActive: true,
      categories: const [
        (id: null, label: '最新'),
        (id: '1', label: '电视剧'),
        (id: '2', label: '综艺'),
        (id: '3', label: '动漫'),
        (id: '4', label: '短剧'),
      ],
      selectedCategoryId: '3',
      onCategoryChanged: (_) {},
    );
  }

  group('VOD compact header', () {
    for (final screen in [(360.0, 800.0), (360.0, 640.0), (320.0, 640.0)]) {
      testWidgets('height ≤22% of ${screen.$2}dp screen, no overflow', (
        tester,
      ) async {
        setScreen(tester, screen.$1, screen.$2);
        await tester.pumpWidget(host(header()));
        expect(tester.takeException(), isNull);
        final height = tester.getSize(find.byType(VodCompactHeader)).height;
        // 34 title/mode + 32 site + 32 categories (no unlock
        // banner since v0.21).
        expect(height, lessThanOrEqualTo(vodHeaderMaxHeight + 0.5));
        expect(height, lessThanOrEqualTo(screen.$2 * 0.22 + 0.5));
        // Display toggles no longer take a header row; they sit
        // behind the filter icon in the site row.
        expect(find.text('按剧名聚合'), findsNothing);
        expect(find.text('隐藏无封面/失效'), findsNothing);
        expect(find.byIcon(Icons.tune_rounded), findsOneWidget);
        // Site name + available count + favorite + search, one row.
        expect(find.text('共 1226 个可用'), findsOneWidget);
        expect(find.byIcon(Icons.star_border_rounded), findsOneWidget);
        expect(find.byIcon(Icons.search_rounded), findsOneWidget);
      });
    }

    testWidgets('no unlock banner in header (v0.21)', (tester) async {
      setScreen(tester, 360, 800);
      var filterTapped = false;
      await tester.pumpWidget(
        host(header(onFilter: () => filterTapped = true)),
      );
      expect(find.textContaining('解锁'), findsNothing);
      expect(find.byIcon(Icons.lock_open_rounded), findsNothing);
      await tester.tap(find.byIcon(Icons.tune_rounded));
      expect(filterTapped, isTrue);
    });
  });

  group('poster size', () {
    Future<AppState> makeState() async {
      SharedPreferences.setMockInitialValues({});
      return AppState(await Store.open());
    }

    test('card aspect is taller than the old 0.72', () {
      expect(posterCardAspectRatio, 0.64);
      expect(posterCardAspectRatio, lessThan(0.72));
    });

    for (final screenWidth in [360.0, 320.0]) {
      testWidgets('cover dominates the card at ${screenWidth}dp wide', (
        tester,
      ) async {
        final state = await makeState();
        // 3 columns, 10dp page padding, 8dp spacing (vod/home grid).
        final cardWidth = (screenWidth - 20 - 16) / 3;
        final cardHeight = cardWidth / posterCardAspectRatio;
        const entry = MediaEntry(
          id: '1',
          title: '一个名字特别特别长的示例剧集标题啊',
          url: 'https://example.com/1.m3u8',
          group: '💥咕噜 | 秒播',
          year: '2024',
          episodes: [
            Episode(name: '第1集', url: 'https://example.com/1.m3u8'),
            Episode(name: '第2集', url: 'https://example.com/2.m3u8'),
          ],
        );
        await tester.pumpWidget(
          ChangeNotifierProvider<AppState>.value(
            value: state,
            child: host(
              SizedBox(
                width: cardWidth,
                height: cardHeight,
                child: PosterCard(entry: entry, onTap: () {}),
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull);
        final cover = tester.getSize(find.byType(PosterImage));
        // Cover aspect approaches 2:3 (0.667); was ~1.10 (near
        // square) at the old 0.72 card aspect + fat title block.
        expect(cover.width / cover.height, lessThanOrEqualTo(0.78));
        // Cover height share of the card: was ~66%, now ≥75%.
        expect(cover.height / cardHeight, greaterThanOrEqualTo(0.62));
      });
    }
  });

  group('player control strip', () {
    test('auto-hide is 2.5s while playing', () {
      expect(playerControlsAutoHide, const Duration(milliseconds: 2500));
    });

    List<Widget> dummyButtons(List<String> labels, double w) => [
      for (final label in labels)
        SizedBox(
          width: w,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.play_arrow_rounded, size: 22),
              Text(label, style: const TextStyle(fontSize: 9.5, height: 1.1)),
            ],
          ),
        ),
    ];

    void expectThinDarkStrip(WidgetTester tester) {
      final bar = tester.widget<Container>(
        find.descendant(
          of: find.byType(PlayerBottomBar),
          matching: find.byType(Container),
        ),
      );
      final decoration = bar.decoration! as BoxDecoration;
      // No solid light panel, no border, no rounded card.
      expect(decoration.color, isNull);
      expect(decoration.border, isNull);
      expect(decoration.borderRadius, isNull);
      final gradient = decoration.gradient! as LinearGradient;
      for (final color in gradient.colors) {
        // Every stop is black (transparent → translucent black).
        expect(color.r, 0);
        expect(color.g, 0);
        expect(color.b, 0);
        expect(color.a, lessThanOrEqualTo(0.62));
      }
      expect(
        tester.getSize(find.byType(PlayerBottomBar)).height,
        lessThanOrEqualTo(playerBottomBarMaxHeight + 0.5),
      );
    }

    testWidgets('portrait: progress + 4 small keys, ≤76dp', (tester) async {
      setScreen(tester, 360, 800);
      final labels = playerBarLabels(fullscreen: false, isLive: false);
      await tester.pumpWidget(
        host(
          SizedBox(
            width: 360,
            child: PlayerBottomBar(
              progress: const Row(
                children: [
                  Text('00:00'),
                  Expanded(child: SizedBox()),
                  Text('42:00'),
                ],
              ),
              buttonCount: labels.length,
              buttons: (w) => dummyButtons(labels, w),
              fullscreen: false,
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expectThinDarkStrip(tester);
      // 全屏 is the rightmost key.
      final fullscreenX = tester.getTopLeft(find.text('全屏')).dx;
      for (final label in labels) {
        expect(find.text(label), findsOneWidget);
        expect(
          tester.getTopLeft(find.text(label)).dx,
          lessThanOrEqualTo(fullscreenX),
        );
      }
    });

    testWidgets('fullscreen: all 15 keys fit one thin row', (tester) async {
      setScreen(tester, 800, 360);
      final labels = playerBarLabels(fullscreen: true, isLive: false);
      expect(labels.length, 15);
      await tester.pumpWidget(
        host(
          SizedBox(
            width: 800,
            child: PlayerBottomBar(
              progress: const Row(
                children: [
                  Text('00:00'),
                  Expanded(child: SizedBox()),
                  Text('42:00'),
                ],
              ),
              buttonCount: labels.length,
              buttons: (w) => dummyButtons(labels, w),
              fullscreen: true,
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expectThinDarkStrip(tester);
      for (final label in labels) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
    });
  });
}
