import 'dart:async';
import 'dart:convert';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/code_exec_guard.dart';
import 'package:mochiplay/services/perf_profile.dart';
import 'package:mochiplay/services/site_diagnostics.dart';
import 'package:mochiplay/services/site_health.dart';
import 'package:mochiplay/settings.dart';

// v0.25 梳理闪退审计： screening memory downgrade (image cache,
// jar/JS serialisation, deep cap, fetch byte cap), slim
// checkpoints, progress throttling, previous-exit diagnostics.

SiteHealth verdict(SiteHealthLevel level, {String? reason}) => SiteHealth(
  status: switch (level) {
    SiteHealthLevel.playable => SiteHealthStatus.ok,
    SiteHealthLevel.noResource => SiteHealthStatus.fail,
    _ => SiteHealthStatus.partial,
  },
  level: level,
  reason: reason,
  checkedAt: DateTime(2026, 12, 27),
);

VodSite site(String key) => VodSite(
  key: key,
  name: key,
  api: 'https://$key.example.com/api.php',
  type: 1,
  sourceId: 'src1',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('code exec guard screening limit', () {
    test('tightening to 1 drains, restoring grants waiters', () async {
      final guard = CodeExecGuard(label: 't', maxConcurrent: 2);
      final blockers = [Completer<void>(), Completer<void>()];
      var started = 0;
      Future<void> job(int i) => guard.run(() async {
        started++;
        await blockers[i].future;
      });
      final first = job(0);
      final second = job(1);
      await Future<void>.delayed(Duration.zero);
      expect(started, 2);

      guard.setScreeningLimit(1);
      expect(guard.effectiveMaxConcurrent, 1);
      var thirdStarted = false;
      // v0.27: the waiter is screening (background) work; a user
      // call would use the reserved slot instead.
      final third = guard.run(
        () async => thirdStarted = true,
        background: true,
      );
      // One of the two finishes: still at the tightened cap, so
      // the waiter must NOT be granted the freed slot.
      blockers[0].complete();
      await first;
      await Future<void>.delayed(Duration.zero);
      expect(thirdStarted, isFalse);
      expect(guard.running, 1);
      // Second finishes: now below cap, waiter runs.
      blockers[1].complete();
      await Future.wait([second, third]);
      expect(thirdStarted, isTrue);

      guard.setScreeningLimit(null);
      expect(guard.effectiveMaxConcurrent, 2);
      expect(guard.screeningLimited, isFalse);
    });

    test('shared guards refcount screening depth', () {
      CodeExecGuards.beginScreening();
      CodeExecGuards.beginScreening();
      expect(CodeExecGuards.jar.effectiveMaxConcurrent, 1);
      expect(CodeExecGuards.drpy.effectiveMaxConcurrent, 1);
      CodeExecGuards.endScreening();
      expect(CodeExecGuards.screeningActive, isTrue);
      expect(CodeExecGuards.jar.effectiveMaxConcurrent, 1);
      CodeExecGuards.endScreening();
      expect(CodeExecGuards.screeningActive, isFalse);
      // v0.28.17: jar is globally serial (1) even outside
      // screening; drpy restores to 2.
      expect(CodeExecGuards.jar.effectiveMaxConcurrent, 1);
      expect(CodeExecGuards.drpy.effectiveMaxConcurrent, 2);
    });
  });

  group('perf profile screening budgets', () {
    test('deep cap: standard 4, smooth 1; fetch cap by tier', () {
      expect(PerfProfile.standard.screeningDeepConcurrencyCap, 2);
      expect(PerfProfile.smooth.screeningDeepConcurrencyCap, 1);
      expect(PerfProfile.standard.effectiveScreeningDeepConcurrency(8), 2);
      expect(PerfProfile.standard.effectiveScreeningDeepConcurrency(2), 2);
      expect(PerfProfile.smooth.effectiveScreeningDeepConcurrency(8), 1);
      expect(PerfProfile.standard.screeningFetchMaxBytes, 4 << 20);
      expect(PerfProfile.smooth.screeningFetchMaxBytes, 2 << 20);
      // Fast plan capped the way AppState now builds it.
      final plan = ScreeningSpeedPlan.forSpeed(ScreeningSpeed.fast)
          .cappedByPerf(
            maxQuick: 16,
            maxDeep: PerfProfile.standard.screeningDeepConcurrencyCap,
          );
      expect(plan.quickConcurrency, 16); // capped by maxQuick
      expect(plan.deepConcurrency, 2); // cap trimmed after v0.25
    });

    test('screening downgrade halves then restores image caps', () {
      final service = PerfProfileService.instance..debugReset();
      PerfProfile.standard.applyToImageCache();
      final cache = PaintingBinding.instance.imageCache;
      expect(cache.maximumSize, 100);
      service.beginScreeningDowngrade();
      service.beginScreeningDowngrade();
      expect(cache.maximumSize, 50);
      expect(
        cache.maximumSizeBytes,
        PerfProfile.standard.imageCacheMaxBytes ~/ 2,
      );
      service.endScreeningDowngrade();
      expect(cache.maximumSize, 50, reason: 'refcounted');
      service.endScreeningDowngrade();
      expect(cache.maximumSize, 100);
      expect(cache.maximumSizeBytes, PerfProfile.standard.imageCacheMaxBytes);
    });
  });

  group('collectCappedBytes', () {
    test('passes small bodies through', () async {
      final bytes = await collectCappedBytes(
        Stream.fromIterable([
          [1, 2],
          [3],
        ]),
        maxBytes: 10,
      );
      expect(bytes, [1, 2, 3]);
    });

    test('aborts oversized bodies as inconclusive 待测 error', () async {
      await expectLater(
        collectCappedBytes(
          Stream.fromIterable([List.filled(600, 0), List.filled(600, 0)]),
          maxBytes: 1024,
        ),
        throwsA(
          predicate(
            (e) =>
                e.toString().contains('数据过大') &&
                classifyHealthError(e as Object) == HealthErrorKind.inconclusive,
          ),
        ),
      );
    });

    test('timeout cancels a slow-drip body', () async {
      final controller = StreamController<List<int>>();
      final future = collectCappedBytes(
        controller.stream,
        maxBytes: 1024,
        timeout: const Duration(milliseconds: 30),
      );
      controller.add([1]);
      await expectLater(future, throwsA(isA<TimeoutException>()));
      expect(controller.hasListener, isFalse);
      await controller.close();
    });
  });

  group('slim checkpoint', () {
    test('roundtrip keeps done/failures, drops verdict bodies', () {
      final cp = ScreeningCheckpoint(
        sourceId: 'src1',
        queueFingerprints: ['fp:a', 'fp:b', 'fp:c'],
        updatedAt: DateTime(2026, 12, 27, 16),
        envKey: 'direct|wifi',
      );
      cp.recordCompleted(
        'fp:a',
        verdict(SiteHealthLevel.playable),
        at: DateTime(2026, 12, 27, 16, 1),
      );
      cp.recordCompleted(
        'fp:b',
        verdict(SiteHealthLevel.pending, reason: '检测超时'),
        at: DateTime(2026, 12, 27, 16, 2),
      );
      final encoded = encodeScreeningCheckpoints({'src1': cp});
      expect(encoded.contains('completed'), isFalse);
      final decoded = jsonDecode(encoded) as Map<String, dynamic>;
      final back = ScreeningCheckpoint.fromJson(
        (decoded['src1'] as Map).cast<String, dynamic>(),
      );
      expect(back.done, 2);
      expect(back.total, 3);
      expect(back.isDone('fp:a'), isTrue);
      expect(back.isDone('fp:c'), isFalse);
      expect(back.failureCounts[ScreeningFailureCategory.timeout], 1);
      expect(back.envKey, 'direct|wifi');
      // Slim: no per-verdict JSON bodies.
      expect(encoded.length, lessThan(300));
    });

    test('legacy checkpoint with verdict map still loads', () {
      final back = ScreeningCheckpoint.fromJson({
        'sourceId': 'src1',
        'queue': ['f1', 'f2'],
        'completed': {
          'f1': verdict(SiteHealthLevel.playable).toJson(),
          'f2': verdict(SiteHealthLevel.pending, reason: '检测超时').toJson(),
        },
        'at': 0,
      });
      expect(back.done, 2);
      expect(back.completed['f1']!.isPlayable, isTrue);
      expect(back.failureCounts[ScreeningFailureCategory.timeout], 1);
    });

    test('recordCompleted replaces failure bucket, no double count', () {
      final cp = ScreeningCheckpoint(
        sourceId: 's',
        queueFingerprints: ['f1'],
        updatedAt: DateTime(2026),
      );
      cp.recordCompleted(
        'f1',
        verdict(SiteHealthLevel.pending, reason: '检测超时'),
        at: DateTime(2026),
      );
      cp.recordCompleted(
        'f1',
        verdict(SiteHealthLevel.playable),
        at: DateTime(2026),
      );
      expect(cp.done, 1);
      expect(cp.failureCounts, isEmpty);
      expect(cp.isComplete, isTrue);
    });

    test('1331-site slim checkpoint is far smaller than legacy', () {
      final queue = [
        for (var i = 0; i < 1331; i++)
          'fp:${i.toRadixString(16).padLeft(16, '0')}',
      ];
      final cp = ScreeningCheckpoint(
        sourceId: 'big',
        queueFingerprints: queue,
        updatedAt: DateTime(2026, 12, 27),
      );
      for (final fp in queue) {
        cp.recordCompleted(
          fp,
          verdict(SiteHealthLevel.hasContent, reason: '探活超时未验播'),
          at: DateTime(2026, 12, 27),
        );
      }
      final slim = encodeScreeningCheckpoints({'big': cp}).length;
      final legacy = jsonEncode({
        'big': {
          'sourceId': 'big',
          'queue': queue,
          'completed': {
            for (final fp in queue)
              fp: verdict(
                SiteHealthLevel.hasContent,
                reason: '探活超时未验播',
              ).toJson(),
          },
        },
      }).length;
      expect(slim, lessThan(legacy ~/ 2), reason: 'slim=$slim legacy=$legacy');
    });
  });

  group('runState progress throttle', () {
    test('per-site publishes coalesce, final always lands', () async {
      var tick = DateTime(2026, 12, 27, 16);
      final svc = SiteHealthService(
        probe: (s, d, onStage) async =>
            verdict(SiteHealthLevel.noResource, reason: '无资源'),
        now: () => tick,
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      var publishes = 0;
      svc.runState.addListener(() => publishes++);
      await svc.checkAll(
        [for (var i = 0; i < 20; i++) site('s$i')],
        force: true,
        depth: SiteCheckDepth.quick,
      );
      // Initial force + final force (+ at most a couple), not 20+.
      expect(publishes, lessThan(6));
      expect(svc.runState.value!.running, isFalse);
      expect(svc.runState.value!.done, 20);
      tick = tick.add(const Duration(seconds: 1));
      svc.dispose();
    });
  });

  group('previous exit diagnostics', () {
    const log =
        '[Sun Dec 27] PreviousExit: 上次进程退出：LOW_MEMORY（系统低内存杀进程） '
        '时间=Sun Dec 27 15:00:00 CST 2026 进程=com.zephyr.mochiplay '
        'pid=1234 status=0 重要性=前台 描述=low memory\n---\n'
        '[Sun Dec 27] PreviousExit: 上次进程退出：CRASH_NATIVE（原生崩溃） '
        '时间=Sun Dec 27 16:00:00 CST 2026 进程=com.zephyr.mochiplay '
        'pid=5678 status=11 重要性=前台 描述=segfault\n---\n';

    test('extracts reason + time, no pid/description', () {
      final exits = SiteDiagnostics.extractPreviousExits(log);
      expect(exits, hasLength(2));
      expect(exits.first, contains('LOW_MEMORY（系统低内存杀进程）'));
      expect(exits.last, contains('CRASH_NATIVE（原生崩溃）'));
      expect(exits.join(), isNot(contains('pid')));
      expect(exits.join(), isNot(contains('segfault')));
    });

    test('report includes exit section', () {
      final report = SiteDiagnostics.buildReport(
        sites: const [],
        appVersion: '0.25.0',
        errorLogText: log,
      );
      expect(report, contains('【上次进程退出】'));
      expect(report, contains('LOW_MEMORY'));
      final empty = SiteDiagnostics.buildReport(
        sites: const [],
        appVersion: '0.25.0',
      );
      expect(empty, contains('无异常退出记录'));
    });
  });
}
