import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/episode_lines.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/player_page.dart';
import 'package:mochiplay/services/store.dart';
import 'package:mochiplay/theme.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v0.20 detail page (FongMi layout): banner/meta/rating/credits/
/// 继续播放 header, pan-line badge judgement, skip-mark icons, and
/// horizontal-swipe line switching thresholds.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('parseDetailMeta', () {
    test('labelled lines lift out, synopsis remains', () {
      final meta = parseDetailMeta(
        '冷静理智的检察官徐如林重逢昔日徒弟罗迅。\n'
        '主演：王阳、孙千、谢可寅\n'
        '导演：王之\n'
        '地区：大陆',
      );
      expect(meta.director, '王之');
      expect(meta.actors, '王阳、孙千、谢可寅');
      expect(meta.area, '大陆');
      expect(meta.synopsis, '冷静理智的检察官徐如林重逢昔日徒弟罗迅。');
    });

    test('several labels packed into one line', () {
      final meta = parseDetailMeta('导演：王之 主演：王阳、孙千 类型：国产/剧集');
      expect(meta.director, '王之');
      expect(meta.actors, '王阳、孙千');
      expect(meta.type, '国产/剧集');
      expect(meta.synopsis, isEmpty);
    });

    test('remarks-only description is the update state', () {
      final meta = parseDetailMeta('更新至第20集');
      expect(meta.updateLabel, '更新至第20集');
      expect(meta.synopsis, isEmpty);
      expect(parseDetailMeta('全20集').updateLabel, '全20集');
    });

    test('plain synopsis is untouched, nothing invented', () {
      final meta = parseDetailMeta('一段没有标签的简介。\n第二行。');
      expect(meta.hasCredits, isFalse);
      expect(meta.area, isEmpty);
      expect(meta.updateLabel, isEmpty);
      expect(meta.synopsis, '一段没有标签的简介。\n第二行。');
    });

    test('备注 only counts when it reads like an update state', () {
      expect(parseDetailMeta('备注：更新至第5集').updateLabel, '更新至第5集');
      expect(parseDetailMeta('备注：高清修复版').updateLabel, isEmpty);
    });
  });

  group('detailMetaParts / rating', () {
    const entry = MediaEntry(
      id: '1',
      title: '心诉',
      url: 'https://example.com/1.m3u8',
      group: '国产/剧集',
      year: '2026',
      rating: '8.5',
    );

    test('year · area · type · update, FongMi order', () {
      final meta = parseDetailMeta('地区：大陆\n更新至第20集');
      expect(detailMetaParts(entry, meta, countLabel: '共20集'), [
        '2026',
        '大陆',
        '国产/剧集',
        '更新至第20集',
      ]);
    });

    test('missing facts omitted, count is the fallback', () {
      const bare = MediaEntry(
        id: '2',
        title: '无名',
        url: 'https://example.com/x.m3u8',
        group: '未分组',
      );
      expect(detailMetaParts(bare, const DetailMeta(), countLabel: '共12集'), [
        '共12集',
      ]);
      expect(detailMetaParts(bare, const DetailMeta()), isEmpty);
    });

    test('rating labelled 评分 (never 豆瓣）, zero hidden', () {
      expect(detailRatingLabel('8.5'), '评分 8.5');
      expect(detailRatingLabel('0.0'), isNull);
      expect(detailRatingLabel(''), isNull);
    });
  });

  group('resolveContinuePlay', () {
    final episodes = [
      for (var i = 1; i <= 20; i++)
        Episode(
          name: '第${i.toString().padLeft(2, '0')}集',
          url: 'https://example.com/$i.m3u8',
        ),
    ];
    HistoryEntry history(String name, int ms) => HistoryEntry(
      entry: const MediaEntry(id: '1', title: '心诉', url: ''),
      episodeName: name,
      watchedAt: DateTime(2026, 12, 27),
      positionMs: ms,
    );

    test('history progress → 继续播放 at that episode', () {
      final target = resolveContinuePlay(
        episodes: episodes,
        history: history('第05集', 12 * 60 * 1000),
      );
      expect(target.label, '继续播放');
      expect(target.sideLabel, '第05集');
      expect(target.episodeIndex, 4);
      expect(target.resume, isTrue);
    });

    test('history episode gone from list → stay on loaded episode', () {
      final target = resolveContinuePlay(
        episodes: episodes,
        history: history('第99集', 60000),
      );
      expect(target.label, '继续播放');
      expect(target.episodeIndex, -1);
      expect(target.resume, isTrue);
    });

    test('no / trivial progress → 播放 first episode', () {
      final none = resolveContinuePlay(episodes: episodes);
      expect(none.label, '播放');
      expect(none.sideLabel, '第01集');
      expect(none.episodeIndex, 0);
      expect(none.resume, isFalse);
      // Under the 5s resume threshold is not progress.
      expect(
        resolveContinuePlay(
          episodes: episodes,
          history: history('第05集', 3000),
        ).label,
        '播放',
      );
    });

    test('single-episode title shows watched clock', () {
      final target = resolveContinuePlay(
        episodes: const [Episode(name: '播放', url: 'https://e.com/m.mp4')],
        history: history('播放', 754000),
      );
      expect(target.label, '继续播放');
      expect(target.sideLabel, '已看 12:34');
    });
  });

  group('pan line judgement', () {
    test('panDriveId, flag hint and drive host all count', () {
      expect(
        episodeLooksPan(
          const Episode(name: '第1集', url: '', panDriveId: 'quark'),
        ),
        isTrue,
      );
      expect(
        episodeLooksPan(
          const Episode(
            name: '第1集',
            url: 'https://cdn.example.com/1.m3u8',
            flag: '夸克网盘',
          ),
        ),
        isTrue,
      );
      expect(
        episodeLooksPan(
          const Episode(name: '第1集', url: 'https://pan.baidu.com/s/abc'),
        ),
        isTrue,
      );
      expect(
        episodeLooksPan(
          const Episode(name: '第1集', url: 'https://cdn.example.com/1.m3u8'),
        ),
        isFalse,
      );
    });

    test('line badge by name or majority of episodes', () {
      EpisodeLineItem item(Episode e, int i) =>
          EpisodeLineItem(episode: e, index: i, position: i);
      final panLine = EpisodeLine(
        name: '线路1',
        items: [
          item(const Episode(name: '第1集', url: '', panDriveId: 'uc'), 0),
          item(const Episode(name: '第2集', url: 'https://cdn.e.com/2.m3u8'), 1),
          item(const Episode(name: '第3集', url: '', panDriveId: 'uc'), 2),
        ],
      );
      expect(lineLooksPan(panLine), isTrue);
      final named = EpisodeLine(
        name: '阿里网盘',
        items: [
          item(const Episode(name: '第1集', url: 'https://cdn.e.com/1'), 0),
        ],
      );
      expect(lineLooksPan(named), isTrue);
      final plain = EpisodeLine(
        name: '咕噜4K',
        items: [
          item(const Episode(name: '第1集', url: 'https://cdn.e.com/1'), 0),
        ],
      );
      expect(lineLooksPan(plain), isFalse);
    });
  });

  group('detailSwipeLineDelta', () {
    test('deliberate horizontal swipes switch lines', () {
      expect(
        detailSwipeLineDelta(
          dx: -120,
          dy: 10,
          duration: const Duration(milliseconds: 250),
        ),
        1,
        reason: 'swipe left → next line',
      );
      expect(
        detailSwipeLineDelta(
          dx: 120,
          dy: -10,
          duration: const Duration(milliseconds: 250),
        ),
        -1,
        reason: 'swipe right → previous line',
      );
    });

    test('vertical scroll, short and slow drags never switch', () {
      const fast = Duration(milliseconds: 250);
      // Vertical-dominant (detail scrolling).
      expect(detailSwipeLineDelta(dx: -80, dy: 200, duration: fast), isNull);
      // Diagonal fling below the direction ratio.
      expect(detailSwipeLineDelta(dx: -100, dy: 80, duration: fast), isNull);
      // Below displacement threshold (taps, button presses).
      expect(detailSwipeLineDelta(dx: -40, dy: 2, duration: fast), isNull);
      // Slow drag.
      expect(
        detailSwipeLineDelta(
          dx: -160,
          dy: 4,
          duration: const Duration(seconds: 2),
        ),
        isNull,
      );
    });
  });

  group('detail header widget', () {
    Future<AppState> makeState() async {
      SharedPreferences.setMockInitialValues({});
      return AppState(await Store.open());
    }

    testWidgets('banner title, meta, rating, credits, 继续播放', (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = await makeState();
      const entry = MediaEntry(
        id: '1',
        title: '心诉',
        url: 'https://example.com/1.m3u8',
        group: '国产/剧集',
        year: '2026',
        rating: '8.5',
        description: '简介正文。\n主演：王阳、孙千\n导演：王之\n地区：大陆',
      );
      final meta = parseDetailMeta(entry.description);
      var continued = 0;
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: mochiTheme(dark: true),
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: PlayerDetailHeader(
                  entry: entry,
                  meta: meta,
                  metaParts: detailMetaParts(entry, meta, countLabel: '共20集'),
                  continueTarget: const ContinuePlayTarget(
                    label: '继续播放',
                    sideLabel: '第05集',
                    episodeIndex: 4,
                    resume: true,
                  ),
                  onContinue: () => continued++,
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('心诉'), findsOneWidget);
      expect(find.text('2026  ·  大陆  ·  国产/剧集  ·  共20集'), findsOneWidget);
      expect(find.text('评分 8.5'), findsOneWidget);
      expect(find.textContaining('导演  王之'), findsOneWidget);
      expect(find.textContaining('主演  王阳、孙千'), findsOneWidget);
      expect(find.text('继续播放'), findsOneWidget);
      expect(find.text('第05集'), findsOneWidget);
      // Synopsis is not duplicated in the header.
      expect(find.textContaining('简介正文'), findsNothing);
      await tester.tap(find.text('继续播放'));
      expect(continued, 1);
    });

    testWidgets('no rating/credits/history → rows absent, 播放 shown', (
      tester,
    ) async {
      final state = await makeState();
      const entry = MediaEntry(
        id: '2',
        title: '无名片',
        url: 'https://example.com/m.mp4',
        rating: '0.0',
      );
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: mochiTheme(dark: false),
            home: Scaffold(
              body: PlayerDetailHeader(
                entry: entry,
                meta: const DetailMeta(),
                metaParts: const [],
                continueTarget: resolveContinuePlay(
                  episodes: entry.playableEpisodes,
                ),
                onContinue: () {},
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('播放'), findsOneWidget);
      expect(find.textContaining('评分'), findsNothing);
      expect(find.textContaining('导演'), findsNothing);
      expect(find.textContaining('继续播放'), findsNothing);
    });

    testWidgets('skip marks render as distinct icons', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Row(
              children: [
                SkipMarkIcon(intro: true, color: Colors.white),
                SkipMarkIcon(intro: false, color: Colors.white),
              ],
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.byType(SkipMarkIcon), findsNWidgets(2));
      expect(find.bySemanticsLabel('片头标记'), findsOneWidget);
      expect(find.bySemanticsLabel('片尾标记'), findsOneWidget);
    });
  });
}
