import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/pages/player_page.dart';
import 'package:mochiplay/settings.dart';

void main() {
  group('per-show skip mark key (v0.21)', () {
    test('site + normalised title; episode/line never in key', () {
      expect(
        AppSettings.skipShowKey(siteKey: 'siteA', title: '  某  剧 '),
        AppSettings.skipShowKey(siteKey: 'siteA', title: '某 剧'),
      );
      expect(
        AppSettings.skipShowKey(siteKey: 'siteA', title: 'Show'),
        AppSettings.skipShowKey(siteKey: 'siteA', title: 'show'),
      );
      // Same show, any episode/line: lookup inputs are only
      // site+title, so ep1/line1 and ep9/line2 share the mark.
      final s = const AppSettings().withSkipMark(
        siteKey: 'siteA',
        title: '某剧',
        introSeconds: 90,
        outroSeconds: 60,
      );
      expect(
        s.effectiveSkipMark(siteKey: 'siteA', title: '某剧'),
        const SkipMark(introSeconds: 90, outroSeconds: 60),
      );
    });

    test('no site info degrades to title only', () {
      final s = const AppSettings().withSkipMark(
        siteKey: '',
        title: '某剧',
        introSeconds: 80,
      );
      expect(s.effectiveSkipMark(siteKey: '', title: '某剧').introSeconds, 80);
      // A title-only mark is honoured when the show later
      // arrives with site info.
      expect(
        s.effectiveSkipMark(siteKey: 'siteA', title: '某剧').introSeconds,
        80,
      );
    });

    test('different shows and different sites are isolated', () {
      var s = const AppSettings().withSkipMark(
        siteKey: 'siteA',
        title: '某剧',
        introSeconds: 90,
        outroSeconds: 60,
      );
      s = s.withSkipMark(siteKey: 'siteB', title: '某剧', introSeconds: 30);
      expect(
        s.effectiveSkipMark(siteKey: 'siteA', title: '某剧'),
        const SkipMark(introSeconds: 90, outroSeconds: 60),
      );
      expect(
        s.effectiveSkipMark(siteKey: 'siteB', title: '某剧').introSeconds,
        30,
      );
      // Another show on the same site: untouched.
      expect(
        s.effectiveSkipMark(siteKey: 'siteA', title: '另一部剧'),
        const SkipMark(),
      );
      // Exact site mark wins over a title-only fallback.
      s = s.withSkipMark(siteKey: '', title: '某剧', introSeconds: 45);
      expect(
        s.effectiveSkipMark(siteKey: 'siteA', title: '某剧').introSeconds,
        90,
      );
      expect(
        s.effectiveSkipMark(siteKey: 'siteC', title: '某剧').introSeconds,
        45,
      );
    });

    test('empty title never stores a mark', () {
      final s = const AppSettings(skipIntroSeconds: 90)
          .withSkipMark(siteKey: 'siteA', title: '  ', introSeconds: 10);
      expect(s.skipMarksByShow, isEmpty);
      expect(s.effectiveSkipMark(siteKey: 'siteA', title: '').introSeconds, 90);
    });
  });

  group('legacy global migration', () {
    test('old global is the default for a new show', () {
      const s = AppSettings(skipIntroSeconds: 90, skipOutroSeconds: 60);
      expect(s.hasOwnSkipMark(siteKey: 'siteA', title: '新剧'), isFalse);
      expect(
        s.effectiveSkipMark(siteKey: 'siteA', title: '新剧'),
        const SkipMark(introSeconds: 90, outroSeconds: 60),
      );
    });

    test('setting one side materialises the inherited other side', () {
      const s = AppSettings(skipIntroSeconds: 90, skipOutroSeconds: 60);
      final next = s.withSkipMark(
        siteKey: 'siteA',
        title: '某剧',
        introSeconds: 100,
      );
      expect(
        next.effectiveSkipMark(siteKey: 'siteA', title: '某剧'),
        const SkipMark(introSeconds: 100, outroSeconds: 60),
      );
      // Legacy global untouched: still the default elsewhere.
      expect(next.skipIntroSeconds, 90);
      expect(
        next.effectiveSkipMark(siteKey: 'siteA', title: '别的剧'),
        const SkipMark(introSeconds: 90, outroSeconds: 60),
      );
    });

    test('clearing stores explicit 0; default does not resurrect', () {
      const s = AppSettings(skipIntroSeconds: 90, skipOutroSeconds: 60);
      final clearedIntro = s.withSkipMark(
        siteKey: 'siteA',
        title: '某剧',
        introSeconds: 0,
      );
      expect(
        clearedIntro.effectiveSkipMark(siteKey: 'siteA', title: '某剧'),
        const SkipMark(introSeconds: 0, outroSeconds: 60),
      );
      final clearedBoth = clearedIntro.withSkipMark(
        siteKey: 'siteA',
        title: '某剧',
        outroSeconds: 0,
      );
      expect(clearedBoth.hasOwnSkipMark(siteKey: 'siteA', title: '某剧'), isTrue);
      expect(
        clearedBoth.effectiveSkipMark(siteKey: 'siteA', title: '某剧'),
        const SkipMark(),
      );
    });

    test('values clamp to 0..600', () {
      final s = const AppSettings().withSkipMark(
        siteKey: 'a',
        title: '某剧',
        introSeconds: 9999,
        outroSeconds: -5,
      );
      expect(
        s.effectiveSkipMark(siteKey: 'a', title: '某剧'),
        const SkipMark(introSeconds: 600, outroSeconds: 0),
      );
    });
  });

  group('persistence', () {
    test('round-trips through settings JSON', () {
      var s = const AppSettings(skipIntroSeconds: 90, skipOutroSeconds: 60)
          .withSkipMark(
            siteKey: 'siteA',
            title: '某剧',
            introSeconds: 95,
            outroSeconds: 55,
          );
      s = s.withSkipMark(siteKey: '', title: '无站剧', introSeconds: 0);
      final back = AppSettings.fromJson(
        (jsonDecode(jsonEncode(s.toJson())) as Map).cast<String, dynamic>(),
      );
      expect(
        back.effectiveSkipMark(siteKey: 'siteA', title: '某剧'),
        const SkipMark(introSeconds: 95, outroSeconds: 55),
      );
      expect(back.hasOwnSkipMark(siteKey: '', title: '无站剧'), isTrue);
      expect(back.skipIntroSeconds, 90);
    });

    test('pre-v0.21 JSON without the map keeps legacy defaults', () {
      final back = AppSettings.fromJson({
        'skipIntroSeconds': 90,
        'skipOutroSeconds': 60,
      });
      expect(back.skipMarksByShow, isEmpty);
      expect(
        back.effectiveSkipMark(siteKey: 'siteA', title: '某剧'),
        const SkipMark(introSeconds: 90, outroSeconds: 60),
      );
    });

    test('malformed map entries are ignored / clamped', () {
      final back = AppSettings.fromJson({
        'skipMarksByShow': {
          'k1': {'intro': 9999, 'outro': -1},
          'k2': 'junk',
          'k3': 42,
        },
      });
      expect(back.skipMarksByShow.length, 1);
      expect(
        back.skipMarksByShow['k1'],
        const SkipMark(introSeconds: 600, outroSeconds: 0),
      );
      expect(
        AppSettings.fromJson({'skipMarksByShow': 'junk'}).skipMarksByShow,
        isEmpty,
      );
    });

    test('cap evicts oldest shows, update refreshes recency', () {
      var s = const AppSettings();
      for (var i = 0; i < 505; i++) {
        s = s.withSkipMark(siteKey: 'a', title: '剧$i', introSeconds: 10);
      }
      expect(s.skipMarksByShow.length, 500);
      expect(s.hasOwnSkipMark(siteKey: 'a', title: '剧0'), isFalse);
      expect(s.hasOwnSkipMark(siteKey: 'a', title: '剧504'), isTrue);
    });
  });

  group('resolveStartAt', () {
    StartAtDecision decide({
      bool isLive = false,
      bool fromStart = false,
      bool resume = false,
      int? historyResumeMs,
      int currentPositionMs = 0,
      int introSeconds = 90,
    }) => resolveStartAt(
      isLive: isLive,
      fromStart: fromStart,
      resume: resume,
      historyResumeMs: historyResumeMs,
      currentPositionMs: currentPositionMs,
      introSeconds: introSeconds,
    );

    test('next episode / manual 选集 (fromStart) skips intro', () {
      final d = decide(fromStart: true, currentPositionMs: 2400000);
      expect(d.startAt, const Duration(seconds: 90));
      expect(d.isIntroSkip, isTrue);
    });

    test('fromStart ignores history of another episode', () {
      // Caller passes history only for the opened episode;
      // even if present, fromStart must not resume into it.
      final d = decide(fromStart: true, historyResumeMs: 1200000);
      expect(d.startAt, const Duration(seconds: 90));
    });

    test('first open: own-episode history wins, else intro', () {
      expect(
        decide(historyResumeMs: 1200000).startAt,
        const Duration(milliseconds: 1200000),
      );
      expect(
        decide(historyResumeMs: null).startAt,
        const Duration(seconds: 90),
      );
      expect(
        decide(historyResumeMs: 3000).startAt,
        const Duration(seconds: 90),
      );
    });

    test('same-episode reopen keeps position, intro only early', () {
      expect(
        decide(resume: true, currentPositionMs: 600000).startAt,
        const Duration(milliseconds: 600000),
      );
      expect(
        decide(resume: true, currentPositionMs: 2000).startAt,
        const Duration(seconds: 90),
      );
    });

    test('live and no-mark never skip', () {
      expect(decide(isLive: true, fromStart: true).startAt, isNull);
      expect(decide(fromStart: true, introSeconds: 0).startAt, isNull);
    });
  });

  group('shouldSkipOutro', () {
    bool check({
      bool isLive = false,
      bool alreadyDone = false,
      bool opening = false,
      int outroSeconds = 60,
      Duration position = const Duration(minutes: 44),
      Duration duration = const Duration(minutes: 45),
    }) => shouldSkipOutro(
      isLive: isLive,
      alreadyDone: alreadyDone,
      opening: opening,
      outroSeconds: outroSeconds,
      position: position,
      duration: duration,
    );

    test('fires inside the outro window', () {
      expect(check(), isTrue);
      expect(
        check(position: const Duration(minutes: 43, seconds: 59)),
        isFalse,
      );
    });

    test('opening guard: stale credits cannot re-fire mid-switch', () {
      expect(check(opening: true), isFalse);
    });

    test('guards: live / done / no mark / unknown duration / early', () {
      expect(check(isLive: true), isFalse);
      expect(check(alreadyDone: true), isFalse);
      expect(check(outroSeconds: 0), isFalse);
      expect(check(duration: Duration.zero), isFalse);
      expect(
        check(
          position: const Duration(seconds: 20),
          duration: const Duration(seconds: 70),
        ),
        isFalse,
      );
    });

    test('stale position past duration does not fire (EOF handles)', () {
      expect(check(position: const Duration(minutes: 46)), isFalse);
    });

    test('rearm after seeking back before the credits', () {
      expect(
        outroShouldRearm(
          outroSeconds: 60,
          position: const Duration(minutes: 10),
          duration: const Duration(minutes: 45),
        ),
        isTrue,
      );
      expect(
        outroShouldRearm(
          outroSeconds: 60,
          position: const Duration(minutes: 44, seconds: 30),
          duration: const Duration(minutes: 45),
        ),
        isFalse,
      );
    });
  });

  group('completed auto-next + start enforcement', () {
    test('EOF advances only when safe', () {
      bool check({
        bool isLive = false,
        bool opening = false,
        bool recovering = false,
        bool hasNext = true,
        bool alreadyHandled = false,
      }) => shouldAutoNextOnCompleted(
        isLive: isLive,
        opening: opening,
        recovering: recovering,
        hasNext: hasNext,
        alreadyHandled: alreadyHandled,
      );
      expect(check(), isTrue);
      expect(check(isLive: true), isFalse);
      expect(check(opening: true), isFalse);
      expect(check(recovering: true), isFalse);
      expect(check(hasNext: false), isFalse);
      expect(check(alreadyHandled: true), isFalse);
    });

    test('dropped start seek is detected once duration known', () {
      bool check({
        Duration? target = const Duration(seconds: 90),
        Duration position = const Duration(seconds: 2),
        Duration duration = const Duration(minutes: 45),
        int attempts = 0,
        Duration sinceOpen = const Duration(seconds: 5),
      }) => startAtNeedsEnforce(
        target: target,
        position: position,
        duration: duration,
        attempts: attempts,
        sinceOpen: sinceOpen,
      );
      expect(check(), isTrue);
      // Landed (within tolerance): no fight.
      expect(check(position: const Duration(seconds: 88)), isFalse);
      expect(check(position: const Duration(seconds: 120)), isFalse);
      // Not loaded yet / episode shorter than the mark.
      expect(check(duration: Duration.zero), isFalse);
      expect(check(duration: const Duration(seconds: 60)), isFalse);
      // Bounded attempts and window.
      expect(check(attempts: 3), isFalse);
      expect(check(sinceOpen: const Duration(seconds: 31)), isFalse);
      expect(check(target: null), isFalse);
      expect(check(target: Duration.zero), isFalse);
    });
  });
}
