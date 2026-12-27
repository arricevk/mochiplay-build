import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/vod_tab.dart';
import 'package:mochiplay/services/site_health.dart';
import 'package:mochiplay/services/store.dart';
import 'package:mochiplay/theme.dart';
import 'package:mochiplay/widgets/entry_card.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v0.20 名称完整显示: site-picker rows give the name the full
/// row width (chips below it, up to two lines, two extent tiers),
/// long-press shows full name/type/domain/health; current-site
/// header name, poster titles and list titles wrap to two lines
/// instead of truncating to 「…」.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  VodSite site(
    String name, {
    String api = 'https://api.example.com/api.php/provide/vod/',
    int type = 1,
    String ext = '',
    String probedApi = '',
    String jarUrl = '',
  }) => VodSite(
    key: name,
    name: name,
    api: api,
    type: type,
    ext: ext,
    probedApi: probedApi,
    jarUrl: jarUrl,
  );

  group('site row extent tiers', () {
    test('short name stays on the one-line tier', () {
      final extent = siteRowExtent(site('豪华采集'), crossWidth: 390, textScale: 1);
      expect(extent, siteRowExtentOneLine);
    });

    test('screenshot names fit one line once chips move below', () {
      // Previously truncated by the chips beside the name:
      // 「优质资源｜...」「🅱360...」「鸭鸭资源｜...」.
      for (final name in ['优质资源｜高清影视', '🅱360影视大全', '鸭鸭资源｜蓝光专线']) {
        expect(
          siteRowExtent(site(name), crossWidth: 390, textScale: 1),
          siteRowExtentOneLine,
          reason: name,
        );
      }
    });

    test('long name takes the two-line tier', () {
      final extent = siteRowExtent(
        site('优质资源｜高清影视蓝光原盘精选合集专线站点'),
        crossWidth: 390,
        textScale: 1,
      );
      expect(extent, siteRowExtentTwoLines);
    });

    test('narrow width / big trailing buttons / large font push tier up', () {
      final s = site('优质资源｜高清影视站');
      expect(
        siteRowExtent(s, crossWidth: 320, textScale: 1, trailingReserve: 128),
        siteRowExtentTwoLines,
      );
      expect(
        siteRowExtent(s, crossWidth: 390, textScale: 1.4),
        greaterThan(siteRowExtentTwoLines),
      );
    });

    test('width estimate: CJK wider than ASCII', () {
      expect(
        estimateSiteNameWidth('影视大全', 15),
        greaterThan(estimateSiteNameWidth('abcd', 15)),
      );
      expect(estimateSiteNameWidth('', 15), 0);
    });
  });

  group('siteHostLabel (domain only)', () {
    test('api URL reduces to host, path/query dropped', () {
      expect(
        siteHostLabel(
          site(
            'x',
            api: 'https://api.example.com:8443/api.php/provide/vod/?token=secret',
          ),
        ),
        'api.example.com',
      );
    });

    test('probed api wins over declared api', () {
      expect(
        siteHostLabel(
          site(
            'x',
            api: 'csp_Something',
            type: 3,
            probedApi: 'https://probed.example.net/api.php',
          ),
        ),
        'probed.example.net',
      );
    });

    test('ext URL / ext JSON host field', () {
      expect(
        siteHostLabel(
          site(
            'x',
            api: 'csp_XPath',
            type: 3,
            ext: 'https://rule.example.org/r.json',
          ),
        ),
        'rule.example.org',
      );
      expect(
        siteHostLabel(
          site(
            'x',
            api: 'csp_XBiubiu',
            type: 3,
            ext: '{"url":"https://json.example.cn/list","name":"x"}',
          ),
        ),
        'json.example.cn',
      );
      expect(
        siteHostLabel(
          site(
            'x',
            api: 'csp_XBiubiu',
            type: 3,
            ext: '{"host":"bare.example.cn"}',
          ),
        ),
        'bare.example.cn',
      );
    });

    test('pure jar class has no domain', () {
      expect(siteHostLabel(site('x', api: 'csp_Bili', type: 3)), '—');
      expect(
        siteHostLabel(
          site(
            'x',
            api: 'csp_Bili',
            type: 3,
            jarUrl: 'https://jar.example.com/spider.jar;md5;abc',
          ),
        ),
        'jar.example.com',
      );
    });
  });

  group('siteHealthDetailLabel', () {
    test('playable with latency and check time', () {
      final label = siteHealthDetailLabel(
        SiteHealth(
          status: SiteHealthStatus.ok,
          level: SiteHealthLevel.playable,
          latencyMs: 2357,
          checkedAt: DateTime(2026, 12, 26, 22, 31),
        ),
        fresh: true,
      );
      expect(label, contains('已验证能播'));
      expect(label, contains('2357ms'));
      expect(label, contains('12/26 22:31'));
    });

    test('no-resource names the failing stage and reason', () {
      final label = siteHealthDetailLabel(
        SiteHealth(
          status: SiteHealthStatus.fail,
          level: SiteHealthLevel.noResource,
          stage: SiteCheckStage.list,
          reason: '首页无条目',
          checkedAt: DateTime(2026, 12, 26, 22, 31),
        ),
        fresh: true,
      );
      expect(label, contains('无资源已剔除'));
      expect(label, contains('卡在首页列表'));
      expect(label, contains('首页无条目'));
    });

    test('never checked reads 待测', () {
      expect(
        siteHealthDetailLabel(SiteHealth.unknown, fresh: false),
        contains('待测'),
      );
    });
  });

  group('two-line names in widgets', () {
    Widget host(Widget child) => MaterialApp(
      theme: mochiTheme(dark: false),
      home: Scaffold(
        body: Align(alignment: Alignment.topCenter, child: child),
      ),
    );

    Future<AppState> makeState() async {
      SharedPreferences.setMockInitialValues({});
      return AppState(await Store.open());
    }

    testWidgets('header current-site name wraps to two lines', (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      const longName = '优质资源｜高清影视蓝光原盘精选合集专线';
      await tester.pumpWidget(
        host(
          const VodCompactHeader(
            siteMode: true,
            hasSites: true,
            onSiteModeChanged: _noopBool,
            siteName: longName,
            supportedCount: 1414,
            onPickSite: _noop,
            onToggleFavoriteSite: _noop,
            onSearch: _noop,
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final text = tester.widget<Text>(find.text(longName));
      expect(text.maxLines, 2);
      // Two lines rendered: taller than a single 14.5dp line.
      expect(tester.getSize(find.text(longName)).height, greaterThan(30));
    });

    testWidgets('poster + channel titles allow two lines, no overflow', (
      tester,
    ) async {
      final state = await makeState();
      const entry = MediaEntry(
        id: '1',
        title: '一个名字特别特别长的示例剧集标题啊第二季',
        url: 'https://example.com/1.m3u8',
        group: '优质资源｜高清影视蓝光原盘精选合集专线分组',
        year: '2024',
      );
      const cardWidth = (360 - 20 - 16) / 3;
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: host(
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: cardWidth,
                  height: cardWidth / posterCardAspectRatio,
                  child: PosterCard(entry: entry, onTap: () {}),
                ),
                const SizedBox(width: 360, child: ChannelTile(entry: entry)),
              ],
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final titles = tester.widgetList<Text>(find.text(entry.title)).toList();
      expect(titles, hasLength(2));
      for (final t in titles) {
        expect(t.maxLines, 2);
      }
    });
  });

  group('site picker rows (widget)', () {
    testWidgets('long names render in full; long-press shows detail', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      const longName = '优质资源｜高清影视蓝光原盘精选合集专线站点';
      final sites = [
        VodSite(
          key: 'm1',
          name: '豪华采集',
          api: 'https://a.example.com/api.php/provide/vod/',
          type: 1,
        ),
        VodSite(
          key: 'm2',
          name: longName,
          api: 'https://api.example.com/api.php/provide/vod/?token=x',
          type: 1,
        ),
        VodSite(
          key: 'm3',
          name: '🅱360影视大全',
          api: 'https://b.example.com/api.php/provide/vod/',
          type: 1,
        ),
      ];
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
        'settings_v1': jsonEncode({'currentSiteKey': 'm1'}),
      });
      final state = AppState(await Store.open());
      await state.init();
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: mochiTheme(dark: true),
            home: Scaffold(body: VodTab(onGoSources: () {})),
          ),
        ),
      );
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      // Mocked HTTP fails every site; auto-fallback walks
      // m1 → m2 → m3, so the header ends on m3. Tap it to open
      // the picker.
      await tester.tap(find.text('🅱360影视大全').first);
      await tester.pumpAndSettle();
      expect(find.text('选择点播站点'), findsOneWidget);
      // Full names present (no ellipsis truncation in the data),
      // multi-line tier renders without overflow.
      expect(find.text(longName), findsOneWidget);
      // Header (current site) + picker row.
      expect(find.text('🅱360影视大全'), findsNWidgets(2));
      expect(tester.takeException(), isNull);
      final nameText = tester.widget<Text>(find.text(longName));
      expect(nameText.maxLines, 3); // v0.28: three-line tier
      expect(
        tester.getSize(find.text(longName)).height,
        greaterThan(30),
        reason: 'long name wraps to two lines',
      );

      // Long-press: full name + type + domain only + health.
      await tester.longPress(find.text(longName));
      await tester.pumpAndSettle();
      expect(find.text('接口域名'), findsOneWidget);
      expect(find.text('api.example.com'), findsOneWidget);
      expect(find.textContaining('token'), findsNothing);
      expect(find.text('健康状态'), findsOneWidget);
      expect(find.textContaining('采集 ·'), findsWidgets);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(find.text('接口域名'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}

void _noop() {}
void _noopBool(bool _) {}
