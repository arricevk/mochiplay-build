import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/episode_lines.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/player_page.dart';
import 'package:mochiplay/services/playback_fallback.dart';

/// v0.23 regression tests:
/// * 片头/片尾 tap path hardening (safe seek, pending binding,
///   gesture shielding) — the still-crashing-after-v0.22 path;
/// * automatic source switching finite termination — every
///   line/interface/site tried once per round, then stop.
void main() {
  group('clampSeekTarget', () {
    test('never negative, never exact-EOF', () {
      expect(
        clampSeekTarget(
          const Duration(seconds: -5),
          const Duration(minutes: 40),
        ),
        Duration.zero,
      );
      expect(
        clampSeekTarget(
          const Duration(minutes: 40),
          const Duration(minutes: 40),
        ),
        const Duration(minutes: 40) - const Duration(milliseconds: 500),
      );
      expect(
        clampSeekTarget(
          const Duration(minutes: 90),
          const Duration(minutes: 40),
        ),
        const Duration(minutes: 40) - const Duration(milliseconds: 500),
      );
      expect(
        clampSeekTarget(const Duration(seconds: 90), Duration.zero),
        const Duration(seconds: 90),
      );
      expect(
        clampSeekTarget(
          const Duration(seconds: 90),
          const Duration(minutes: 40),
        ),
        const Duration(seconds: 90),
      );
    });
  });

  group('safeIntroSeekTarget', () {
    Duration? target({
      bool isLive = false,
      bool opening = false,
      bool started = true,
      int intro = 90,
      Duration position = const Duration(seconds: 10),
      Duration duration = const Duration(minutes: 40),
    }) => safeIntroSeekTarget(
      isLive: isLive,
      opening: opening,
      startedPlaying: started,
      introSeconds: intro,
      position: position,
      duration: duration,
    );

    test('seeks only in a started, settled stream', () {
      expect(target(), const Duration(seconds: 90));
      expect(target(isLive: true), isNull);
      expect(target(opening: true), isNull);
      // Stream not started yet: seek would race mpv load.
      expect(target(started: false), isNull);
      expect(target(intro: 0), isNull);
      expect(target(intro: 9999), const Duration(seconds: 600));
    });

    test('never seeks backwards or into the credits', () {
      expect(target(position: const Duration(seconds: 90)), isNull);
      expect(target(position: const Duration(seconds: 120)), isNull);
      expect(target(duration: const Duration(seconds: 91)), isNull);
      expect(target(duration: const Duration(seconds: 92)), isNull);
      expect(
        target(duration: const Duration(seconds: 93)),
        const Duration(seconds: 90),
      );
      // Unknown duration (still loading metadata) is allowed
      // once started; target is clamped to the 600s mark cap.
      expect(target(duration: Duration.zero), const Duration(seconds: 90));
    });
  });

  group('skipPendingStillApplies', () {
    final now = DateTime(2026, 12, 27, 15);

    test('pending point is bound to its open', () {
      expect(
        skipPendingStillApplies(
          pendingOpenSeq: 3,
          currentOpenSeq: 3,
          recordedAt: now,
          now: now,
        ),
        isTrue,
      );
      // Line rotation / refresh / recovery reopen meanwhile:
      // confirming the stale point must not seek the new stream.
      expect(
        skipPendingStillApplies(
          pendingOpenSeq: 3,
          currentOpenSeq: 4,
          recordedAt: now,
          now: now,
        ),
        isFalse,
      );
      expect(
        skipPendingStillApplies(
          pendingOpenSeq: null,
          currentOpenSeq: 3,
          recordedAt: now,
          now: now,
        ),
        isFalse,
      );
      expect(
        skipPendingStillApplies(
          pendingOpenSeq: 3,
          currentOpenSeq: 3,
          recordedAt: now.subtract(skipConfirmWindow),
          now: now.add(const Duration(seconds: 1)),
        ),
        isFalse,
      );
    });
  });

  group('controlsGestureShielded', () {
    test('bottom bar and fullscreen top bar are shielded', () {
      // 400dp-tall video area: bottom 92dp is chrome.
      expect(
        controlsGestureShielded(dy: 390, height: 400, fullscreen: false),
        isTrue,
      );
      expect(
        controlsGestureShielded(dy: 320, height: 400, fullscreen: false),
        isTrue,
      );
      expect(
        controlsGestureShielded(dy: 200, height: 400, fullscreen: false),
        isFalse,
      );
      // Portrait top area is video (page top bar is outside).
      expect(
        controlsGestureShielded(dy: 10, height: 400, fullscreen: false),
        isFalse,
      );
      // Fullscreen top bar is chrome.
      expect(
        controlsGestureShielded(dy: 10, height: 400, fullscreen: true),
        isTrue,
      );
      expect(
        controlsGestureShielded(dy: 100, height: 400, fullscreen: true),
        isFalse,
      );
      expect(
        controlsGestureShielded(dy: 10, height: 0, fullscreen: true),
        isFalse,
      );
    });

    test('skip seek spacing', () {
      final now = DateTime(2026, 12, 27, 15);
      expect(skipSeekTooSoon(null, now), isFalse);
      expect(
        skipSeekTooSoon(now.subtract(const Duration(milliseconds: 100)), now),
        isTrue,
      );
      expect(
        skipSeekTooSoon(now.subtract(const Duration(seconds: 1)), now),
        isFalse,
      );
    });
  });

  group('RecoverySession claims', () {
    test('each line once per entry; other entries are distinct', () {
      final s = RecoverySession();
      expect(s.isFresh, isTrue);
      expect(s.markLineTried('entryA', 0), isTrue);
      expect(s.markLineTried('entryA', 0), isFalse);
      expect(s.markLineTried('entryA', 1), isTrue);
      // Cross-site entry B has its own lines to try once.
      expect(s.markLineTried('entryB', 0), isTrue);
      expect(s.triedLineIndexesFor('entryA'), {0, 1});
      expect(s.triedLineIndexesFor('entryB'), {0});
      expect(s.triedLineIndexesFor('entryC'), isEmpty);
      expect(s.isFresh, isFalse);
    });

    test('parses interfaces once per round, across lines', () {
      final s = RecoverySession();
      expect(s.claimParse('西瓜|https://x'), isTrue);
      expect(s.claimParse('西瓜|https://x'), isFalse);
      expect(s.parseTried('西瓜|https://x'), isTrue);
      expect(s.parseTried('other|https://y'), isFalse);
    });

    test('soft decode + reconnect bounded per entry', () {
      final s = RecoverySession();
      expect(s.claimSoftDecode('a'), isTrue);
      expect(s.claimSoftDecode('a'), isFalse);
      expect(s.claimSoftDecode('b'), isTrue);
      expect(s.claimReconnect('a'), isTrue);
      expect(s.claimReconnect('a'), isTrue);
      expect(s.claimReconnect('a'), isFalse);
      expect(s.reconnectCount('a'), 2);
      expect(s.claimReconnect('b'), isTrue);
    });

    test('cross-site: visited never revisited, switches capped', () {
      final s = RecoverySession(maxCrossSiteSwitches: 3);
      expect(s.claimCrossSiteSwitch(fromSiteKey: 'A', toSiteKey: 'B'), isTrue);
      // A→B→A ping-pong refused.
      expect(s.claimCrossSiteSwitch(fromSiteKey: 'B', toSiteKey: 'A'), isFalse);
      expect(s.claimCrossSiteSwitch(fromSiteKey: 'B', toSiteKey: 'C'), isTrue);
      expect(s.claimCrossSiteSwitch(fromSiteKey: 'C', toSiteKey: 'D'), isTrue);
      // Cap reached.
      expect(s.crossSiteAllowed, isFalse);
      expect(s.claimCrossSiteSwitch(fromSiteKey: 'D', toSiteKey: 'E'), isFalse);
      expect(s.crossSiteSwitches, 3);
    });

    test('attempt budget latches exhausted', () {
      final s = RecoverySession();
      expect(s.claimAttempt(3), isTrue);
      expect(s.claimAttempt(3), isTrue);
      expect(s.claimAttempt(3), isTrue);
      expect(s.claimAttempt(3), isFalse);
      expect(s.exhausted, isTrue);
      // Late errors keep being refused.
      expect(s.claimAttempt(100), isFalse);
      expect(s.crossSiteAllowed, isFalse);
    });

    test('budget covers all lines once but is hard-capped', () {
      expect(
        recoveryAttemptBudget(lineCount: 3, parseCount: 0),
        greaterThanOrEqualTo(3 * 4 + 12),
      );
      expect(
        recoveryAttemptBudget(lineCount: 10000, parseCount: 10000),
        lessThanOrEqualTo(96),
      );
      expect(
        recoveryAttemptBudget(lineCount: 1, parseCount: 0),
        greaterThanOrEqualTo(16),
      );
    });

    test('reset only after sustained playback', () {
      expect(
        recoveryResetEarned(
          playedFor: const Duration(seconds: 5),
          positionAdvance: const Duration(seconds: 5),
        ),
        isFalse,
      );
      // Seeked far but did not really play: no reset.
      expect(
        recoveryResetEarned(
          playedFor: const Duration(seconds: 5),
          positionAdvance: const Duration(minutes: 10),
        ),
        isFalse,
      );
      // Buffered long without advancing: no reset.
      expect(
        recoveryResetEarned(
          playedFor: const Duration(minutes: 5),
          positionAdvance: const Duration(seconds: 2),
        ),
        isFalse,
      );
      expect(
        recoveryResetEarned(
          playedFor: const Duration(minutes: 2),
          positionAdvance: const Duration(minutes: 2),
        ),
        isTrue,
      );
    });
  });

  group('finite termination of automatic source switching', () {
    // The v0.22 loop: the same episode is named differently on
    // each line （第2集 / 02 / EP2). The old tried-set was keyed
    // by episode name and reset on every rotation, and
    // open-time failures bypassed the attempt cap, so rotation
    // cycled A→B→C→A forever.
    List<Episode> differingNameLines() => [
      for (var i = 1; i <= 3; i++)
        Episode(
          name: '第$i集',
          url: 'https://a.example.com/$i.m3u8',
          flag: '线路A',
        ),
      for (var i = 1; i <= 3; i++)
        Episode(name: '0$i', url: 'https://b.example.com/$i.m3u8', flag: '线路B'),
      for (var i = 1; i <= 3; i++)
        Episode(
          name: 'EP$i',
          url: 'https://c.example.com/$i.m3u8',
          flag: '线路C',
        ),
    ];

    test('rotation over differing-name lines ends after one lap', () {
      final episodes = differingNameLines();
      final lines = groupEpisodeLines(episodes);
      expect(lines, hasLength(3));
      final session = RecoverySession();
      const entryId = 'entry-1';
      var episodeIndex = 1; // 线路A 第2集
      final visitedLines = <String>[];
      // Simulate repeated open-time failures (the path that
      // used to bypass the cap): each claims budget, marks the
      // current line, rotates to the next untried one.
      var steps = 0;
      while (true) {
        steps++;
        expect(steps, lessThan(20), reason: 'rotation must terminate');
        expect(
          session.claimAttempt(
            recoveryAttemptBudget(lineCount: lines.length, parseCount: 0),
          ),
          isTrue,
        );
        final currentTab = episodeLineIndexFor(
          lines,
          episodeIndex: episodeIndex,
        );
        visitedLines.add(lines[currentTab].name);
        session.markLineTried(entryId, currentTab);
        final target = nextUntriedLine(
          lines: lines,
          currentEpisodeIndex: episodeIndex,
          triedLineIndexes: session.triedLineIndexesFor(entryId),
          currentUrl: episodes[episodeIndex].url,
        );
        if (target == null) break;
        session.markLineTried(entryId, target.lineIndex);
        episodeIndex = target.item.index;
      }
      // Each line exactly once, in order, then stop.
      expect(visitedLines, ['线路A', '线路B', '线路C']);
      expect(session.triedLineIndexesFor(entryId), {0, 1, 2});
    });

    test('full ladder simulation terminates exhausted, bounded steps', () {
      // Mirror the player's stage order with claim-once
      // semantics: lines → parses → soft → reconnect×2 →
      // cross-site (new entry, its lines once) → give up.
      final session = RecoverySession(maxCrossSiteSwitches: 3);
      final budget = recoveryAttemptBudget(lineCount: 3, parseCount: 4);
      var entryId = 'entry-A';
      var siteKey = 'siteA';
      final lineCounts = {
        'entry-A': 3,
        'entry-B': 2,
        'entry-C': 2,
        'entry-D': 1,
      };
      var currentLine = 0;
      final triedOrder = <String>[];
      var steps = 0;
      var gaveUp = false;
      while (!gaveUp) {
        steps++;
        expect(steps, lessThan(200), reason: 'ladder must terminate');
        if (!session.claimAttempt(budget)) {
          gaveUp = true;
          break;
        }
        // 1) rotate lines of this entry, each once
        session.markLineTried(entryId, currentLine);
        final untried = [
          for (var i = 0; i < lineCounts[entryId]!; i++)
            if (!session.lineTried(entryId, i)) i,
        ];
        if (untried.isNotEmpty) {
          currentLine = untried.first;
          session.markLineTried(entryId, currentLine);
          triedOrder.add('line:$entryId/$currentLine');
          continue;
        }
        // 2) parses interfaces, each once per round
        final untriedParses = [
          for (var i = 0; i < 4; i++)
            if (!session.parseTried('parse$i')) i,
        ];
        if (untriedParses.isNotEmpty) {
          for (final i in untriedParses) {
            session.claimParse('parse$i');
            triedOrder.add('parse$i');
          }
          continue;
        }
        // 3) soft decode once per entry
        if (session.claimSoftDecode(entryId)) {
          triedOrder.add('soft:$entryId');
          continue;
        }
        // 4) reconnect twice per entry
        if (session.claimReconnect(entryId)) {
          triedOrder.add('reconnect:$entryId');
          continue;
        }
        // 5) cross-site once per site, capped switches
        if (session.crossSiteAllowed) {
          final nextSite =
              'site${String.fromCharCode(siteKey.codeUnitAt(4) + 1)}';
          final claimed = session.claimCrossSiteSwitch(
            fromSiteKey: siteKey,
            toSiteKey: nextSite,
          );
          // Searched sites are marked visited, as in the player:
          // a second search round only sees unsearched sites.
          session.visitedSiteKeys.addAll([
            'siteA',
            'siteB',
            'siteC',
            'siteD',
            'siteE',
          ]);
          if (claimed) {
            siteKey = nextSite;
            entryId = 'entry-${nextSite.substring(4)}';
            currentLine = 0;
            triedOrder.add('cross:$nextSite');
            continue;
          }
        }
        // 6) stop
        session.markExhausted();
        gaveUp = true;
      }
      expect(session.exhausted, isTrue);
      expect(session.attempts, lessThanOrEqualTo(budget + 1));
      // No line/interface was ever tried twice.
      final linesAndParses = triedOrder
          .where((t) => t.startsWith('line:') || t.startsWith('parse'))
          .toList();
      expect(linesAndParses.toSet(), hasLength(linesAndParses.length));
      // Cross-site switches within cap.
      expect(session.crossSiteSwitches, lessThanOrEqualTo(3));
    });

    test('budget alone stops a pathological failure source', () {
      // Even if some unforeseen path keeps failing without
      // claiming stages, claimAttempt ends the round.
      final session = RecoverySession();
      final budget = recoveryAttemptBudget(lineCount: 3, parseCount: 2);
      var claims = 0;
      while (session.claimAttempt(budget)) {
        claims++;
        expect(claims, lessThanOrEqualTo(budget));
      }
      expect(session.exhausted, isTrue);
      expect(claims, budget);
    });
  });
}
