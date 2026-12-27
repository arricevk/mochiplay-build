import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/pages/player_page.dart';

void main() {
  group('player top-bar subtitle (FongMi style)', () {
    test('episode · line · resolution', () {
      expect(
        buildPlayerSubtitle(
          episodeName: '第01集',
          lineLabel: '主线路 1/2',
          width: 1920,
          height: 1080,
        ),
        '第01集 · 主线路 1/2 · 1920×1080',
      );
    });

    test('unknown resolution and placeholder episode are omitted', () {
      expect(buildPlayerSubtitle(episodeName: '播放', lineLabel: '主线路'), '主线路');
      expect(
        buildPlayerSubtitle(
          episodeName: '第02集',
          lineLabel: '备用线路 1/3',
          width: 0,
          height: null,
        ),
        '第02集 · 备用线路 1/3',
      );
    });

    test('live subtitle shows group and 直播, not episode name', () {
      expect(
        buildPlayerSubtitle(
          episodeName: '播放',
          lineLabel: '主线路',
          width: 1280,
          height: 720,
          isLive: true,
          group: '央视',
        ),
        '央视 · 直播 · 主线路 · 1280×720',
      );
      expect(
        buildPlayerSubtitle(
          episodeName: '播放',
          lineLabel: '主线路',
          isLive: true,
          group: '未分组',
        ),
        '直播 · 主线路',
      );
    });
  });

  group('bottom bar inventory (de-duplicated)', () {
    test('portrait VOD: play, pick, 片头/片尾, more, fullscreen last', () {
      expect(playerBarLabels(fullscreen: false, isLive: false), [
        '播放/暂停',
        '选集',
        '片头',
        '片尾',
        '更多',
        '全屏',
      ]);
      expect(playerBarLabels(fullscreen: false, isLive: true), [
        '播放/暂停',
        '选台',
        '更多',
        '全屏',
      ]);
      // Nothing that used to be duplicated in the toolbar card.
      final portrait = playerBarLabels(fullscreen: false, isLive: false);
      for (final gone in ['音量', '上一集', '下一集', '画质线路', '锁定', '夜间', '收藏']) {
        expect(portrait, isNot(contains(gone)), reason: gone);
      }
    });

    test('fullscreen carries the full row, exit fixed last', () {
      expect(playerBarLabels(fullscreen: true, isLive: false), [
        '播放/暂停',
        '上一集',
        '下一集',
        '选集',
        '画质线路',
        '片头',
        '片尾',
        '倍速',
        '比例',
        '字幕',
        '音轨',
        '锁定',
        '夜间',
        '更多',
        '退出全屏',
      ]);
      final live = playerBarLabels(fullscreen: true, isLive: true);
      expect(live, containsAllInOrder(['上一台', '下一台', '选台']));
      expect(live.last, '退出全屏');
      expect(live.length, 15);
    });

    test('no button appears twice in either bar', () {
      for (final fs in [false, true]) {
        for (final live in [false, true]) {
          final labels = playerBarLabels(fullscreen: fs, isLive: live);
          expect(labels.toSet().length, labels.length);
        }
      }
    });
  });

  group('skip intro/outro two-tap marking', () {
    test('clamped to 0..600 for steppers and manual input alike', () {
      expect(clampSkipSeconds(-5), 0);
      expect(clampSkipSeconds(0), 0);
      expect(clampSkipSeconds(90), 90);
      expect(clampSkipSeconds(9999), 600);
    });

    test('intro candidate is the current position, within cap', () {
      expect(skipIntroCandidate(const Duration(seconds: 90)), 90);
      expect(skipIntroCandidate(Duration.zero), isNull);
      expect(skipIntroCandidate(const Duration(seconds: 601)), isNull);
      expect(skipIntroCandidate(const Duration(seconds: 600)), 600);
    });

    test('outro candidate is time remaining to the end', () {
      expect(
        skipOutroCandidate(
          const Duration(minutes: 40),
          const Duration(minutes: 42),
        ),
        120,
      );
      // Unknown duration, already over, or too far from the end.
      expect(
        skipOutroCandidate(const Duration(minutes: 1), Duration.zero),
        isNull,
      );
      expect(
        skipOutroCandidate(
          const Duration(minutes: 42),
          const Duration(minutes: 42),
        ),
        isNull,
      );
      expect(
        skipOutroCandidate(
          const Duration(minutes: 1),
          const Duration(minutes: 42),
        ),
        isNull,
      );
    });

    test('confirm only counts inside the window', () {
      final t0 = DateTime(2026, 12, 26, 16);
      expect(
        skipConfirmStillValid(t0, t0.add(const Duration(seconds: 3))),
        isTrue,
      );
      expect(skipConfirmStillValid(t0, t0.add(skipConfirmWindow)), isTrue);
      expect(
        skipConfirmStillValid(
          t0,
          t0.add(skipConfirmWindow + const Duration(seconds: 1)),
        ),
        isFalse,
      );
      expect(skipConfirmStillValid(null, t0), isFalse);
    });

    test('button label shows pending, then saved, then bare name', () {
      expect(skipMarkLabel('片头', savedSeconds: 0), '片头');
      expect(skipMarkLabel('片头', savedSeconds: 90), '片头90s');
      expect(
        skipMarkLabel('片尾', savedSeconds: 60, pendingSeconds: 75),
        '确认75s',
      );
    });
  });

  group('rate cycle button', () {
    test('steps up and wraps to slowest', () {
      expect(nextPlaybackRate(1.0), 1.25);
      expect(nextPlaybackRate(2.0), 3.0);
      expect(nextPlaybackRate(3.0), 0.5);
      expect(nextPlaybackRate(0.5), 0.75);
      // A remembered non-chip rate steps to the next chip above it.
      expect(nextPlaybackRate(1.1), 1.25);
    });
  });
}
