import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/player_page.dart';
import 'package:mochiplay/services/store.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v0.25 player-page fixes:
/// 1. mpv seek refusals arrive as two error events; both fragments
///    (and every seek-semantic variant) are non-fatal, zero retries.
/// 2. RenderFlex right-overflow audit: every presentational row of
///    the player page pumped at narrow widths (PiP / split-screen /
///    320-360dp) must not overflow.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('seek error family is non-fatal (v0.25)', () {
    // The exact two fragments mpv emits for one refused seek on an
    // unseekable live stream (user log 2026-12-27 16:32). The
    // second fragment alone triggered a soft-decode retry pre-v0.25.
    const fragments = [
      'Cannot seek in this stream.',
      "You can force it with '--force-seekable=yes'.",
      // Combined / prefixed shapes the error stream may deliver.
      "Cannot seek in this stream. You can force it with "
          "'--force-seekable=yes'.",
      'mpv: Cannot seek in this stream.',
      // Other seek-semantic wordings.
      'stream is not seekable',
      'unseekable stream',
      'force-seekable is disabled',
      'seeking is not supported',
      'Failed to seek',
      'error seeking to 120.0',
      'seek failed',
      "can't seek",
    ];

    test('every fragment classifies as a seek error', () {
      for (final e in fragments) {
        expect(isSeekPlaybackError(e), isTrue, reason: e);
        expect(isDeterministicPlaybackError(e), isTrue, reason: e);
      }
    });

    test('non-fatal even before first frame: zero ladder attempts', () {
      for (final e in fragments) {
        expect(
          playbackErrorIsNonFatal(
            error: e,
            startedPlaying: false,
            lastPositionAdvanceAt: null,
            now: DateTime(2026, 12, 27, 16, 32),
          ),
          isTrue,
          reason: e,
        );
      }
    });

    test('real failures are not seek errors', () {
      for (final e in [
        'Connection timed out',
        'HTTP error 404 Not Found',
        'Failed to open https://example.com/live.m3u8',
        'Unrecognized file format',
      ]) {
        expect(isSeekPlaybackError(e), isFalse, reason: e);
      }
    });
  });

  group('narrow-width rows do not overflow (v0.25)', () {
    Future<void> pumpAt(
      WidgetTester tester,
      double width,
      Widget child, {
      double textScaler = 1.0,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: MediaQuery(
                  data: MediaQueryData(
                    textScaler: TextScaler.linear(textScaler),
                  ),
                  child: child,
                ),
              ),
            ),
          ),
        ),
      );
      expect(
        tester.takeException(),
        isNull,
        reason: 'width=$width textScaler=$textScaler',
      );
    }

    testWidgets('PlayerBottomBar portrait: PiP/split/320/360 widths', (
      tester,
    ) async {
      for (final width in [
        80.0,
        100.0,
        108.0,
        140.0,
        180.0,
        217.0,
        261.0,
        320.0,
        360.0,
      ]) {
        await pumpAt(
          tester,
          width,
          PlayerBottomBar(
            progress: const SizedBox.shrink(),
            buttonCount: 4,
            fullscreen: false,
            buttons: (w) => [
              for (final label in ['播放', '选台', '更多', '全屏'])
                SizedBox(
                  width: w,
                  height: 38,
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
          ),
        );
      }
    });

    testWidgets('PlayerBottomBar fullscreen 15 keys: narrow to wide', (
      tester,
    ) async {
      for (final width in [100.0, 180.0, 240.0, 320.0, 480.0, 660.0, 800.0]) {
        await pumpAt(
          tester,
          width,
          PlayerBottomBar(
            progress: const SizedBox.shrink(),
            buttonCount: 15,
            fullscreen: true,
            buttons: (w) => [
              for (var i = 0; i < 15; i++)
                SizedBox(
                  width: w,
                  height: 38,
                  child: Text(
                    '键$i',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
          ),
        );
      }
    });

    testWidgets('PlayerBufferingPill: long label in a tiny window', (
      tester,
    ) async {
      for (final width in [100.0, 120.0, 160.0, 240.0, 320.0]) {
        await pumpAt(
          tester,
          width,
          const Align(child: PlayerBufferingPill(label: '正在通过解析接口获取播放地址，请稍候…')),
        );
      }
    });

    testWidgets('PlayerEpisodePickerHeading: long 网盘 line name', (
      tester,
    ) async {
      for (final width in [240.0, 288.0, 320.0, 360.0]) {
        await pumpAt(
          tester,
          width,
          const PlayerEpisodePickerHeading(
            heading: '选集',
            count: 128,
            muted: Colors.grey,
            panLineName: '夸克网盘【4K原盘·杜比视界】线路一（备用）',
          ),
        );
        // Heading-less (sheet) shape with the same long name.
        await pumpAt(
          tester,
          width,
          const PlayerEpisodePickerHeading(
            count: 128,
            muted: Colors.grey,
            panLineName: '夸克网盘【4K原盘·杜比视界】线路一（备用）',
          ),
        );
      }
    });

    testWidgets('PlayerProgressRow live: long programme title', (tester) async {
      for (final width in [140.0, 180.0, 240.0, 320.0, 360.0]) {
        await pumpAt(
          tester,
          width,
          PlayerProgressRow(
            isLive: true,
            programTitle: '新闻联播特别节目：2026年度重大工程巡礼（上集）',
            fg: Colors.white,
            accent: Colors.green,
            position: ValueNotifier(Duration.zero),
            duration: ValueNotifier(Duration.zero),
            scrub: ValueNotifier<double?>(null),
            formatTime: (d) => '$d',
          ),
        );
      }
    });

    testWidgets('PlayerProgressRow VOD: long times, narrow widths', (
      tester,
    ) async {
      String fmt(Duration d) {
        final h = d.inHours;
        final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
        final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
        return h > 0 ? '$h:$m:$s' : '$m:$s';
      }

      for (final width in [140.0, 180.0, 240.0, 320.0, 360.0]) {
        for (final scaler in [1.0, 1.3]) {
          await pumpAt(
            tester,
            width,
            PlayerProgressRow(
              isLive: false,
              fg: Colors.white,
              accent: Colors.green,
              position: ValueNotifier(
                const Duration(hours: 12, minutes: 34, seconds: 56),
              ),
              duration: ValueNotifier(
                const Duration(hours: 23, minutes: 59, seconds: 59),
              ),
              scrub: ValueNotifier<double?>(null),
              formatTime: fmt,
              onScrubChanged: (_) {},
              onScrubEnd: (_) {},
            ),
            textScaler: scaler,
          );
        }
      }
    });

    testWidgets('PlayerErrorPanel: narrow portrait window', (tester) async {
      for (final width in [240.0, 288.0, 320.0, 360.0]) {
        await pumpAt(
          tester,
          width,
          PlayerErrorPanel(
            message: '播放失败：服务器返回 HTTP 403（线路可能失效或需要特定请求头）',
            probeInfo: '探测：连接超时（网络慢或该域名在当前网络不可达）',
            lineInfo: '当前线路 2/5：https://example.com/very/long/path/live.m3u8',
            detail: "You can force it with '--force-seekable=yes'.",
            maxHeight: 300,
            onRetry: () {},
            onSwitchLine: () {},
            onPickEpisode: () {},
            pickLabel: '选台',
            onExitFullscreen: () {},
            copyableUrl: 'https://example.com/live.m3u8',
          ),
        );
      }
    });

    testWidgets('PlayerDetailHeader: long title/credits/continue row', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState(await Store.open());
      const entry = MediaEntry(
        id: '1',
        title: '一部名字非常非常长的电视剧·特别篇（2026）',
        url: 'https://example.com/1.m3u8',
        group: '国产/剧集',
        year: '2026',
        rating: '8.5',
        description: '主演：王阳、孙千、谢可寅、张若昀、李沁、陈道明\n导演：王之\n地区：大陆',
      );
      final meta = parseDetailMeta(entry.description);
      for (final width in [240.0, 288.0, 320.0, 360.0]) {
        for (final scaler in [1.0, 1.3]) {
          await tester.pumpWidget(
            ChangeNotifierProvider<AppState>.value(
              value: state,
              child: MaterialApp(
                home: Scaffold(
                  body: Align(
                    alignment: Alignment.topLeft,
                    child: SizedBox(
                      width: width,
                      child: MediaQuery(
                        data: MediaQueryData(
                          textScaler: TextScaler.linear(scaler),
                        ),
                        child: SingleChildScrollView(
                          child: PlayerDetailHeader(
                            entry: entry,
                            meta: meta,
                            metaParts: detailMetaParts(
                              entry,
                              meta,
                              countLabel: '共128集',
                            ),
                            continueTarget: const ContinuePlayTarget(
                              label: '继续播放',
                              sideLabel: '第128集·大结局（下）',
                              episodeIndex: 127,
                              resume: true,
                            ),
                            onContinue: () {},
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          expect(
            tester.takeException(),
            isNull,
            reason: 'width=$width textScaler=$scaler',
          );
        }
      }
    });
  });
}
