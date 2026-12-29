import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/maccms.dart';
import 'package:mochiplay/services/site_health.dart';
import 'package:mochiplay/settings.dart';

// v0.19 梳理提速： speed tiers, two-phase screening, tiered
// timeouts, ETA, DNS warmup, batched persistence. Core safety
// semantics unchanged: timeout/403 judge 待测/未验播， never remove.

VodSite site(String key, {String? api}) => VodSite(
  key: key,
  name: key,
  api: api ?? 'https://$key.example.com/api.php',
  type: 1,
  sourceId: 'src1',
);

SiteHealth verdict(
  SiteHealthLevel level, {
  String? reason,
  SiteCheckDepth? depth,
}) => SiteHealth(
  status: switch (level) {
    SiteHealthLevel.playable => SiteHealthStatus.ok,
    SiteHealthLevel.noResource => SiteHealthStatus.fail,
    _ => SiteHealthStatus.partial,
  },
  level: level,
  reason: reason,
  depth: depth,
  checkedAt: DateTime.now(),
);

void main() {
  group('v0.19 speed tier params', () {
    test('plan table: fast 12/8 (v0.27 peak trim), balanced 8/4, eco 3/2', () {
      final fast = ScreeningSpeedPlan.forSpeed(ScreeningSpeed.fast);
      expect(fast.quickConcurrency, 24);
      expect(fast.deepConcurrency, 8);
      expect(fast.firstRequestTimeout, const Duration(seconds: 3));
      expect(fast.deepTimeout, const Duration(seconds: 12));
      final balanced = ScreeningSpeedPlan.forSpeed(ScreeningSpeed.balanced);
      expect(balanced.quickConcurrency, 16);
      expect(balanced.deepConcurrency, 4);
      final eco = ScreeningSpeedPlan.forSpeed(ScreeningSpeed.eco);
      expect(eco.quickConcurrency, 8);
      expect(eco.deepConcurrency, 2);
      expect(eco.deepTimeout, const Duration(seconds: 20));
    });

    test('流畅模式 caps fast tier to perf budget, tier kept', () {
      final capped = ScreeningSpeedPlan.forSpeed(ScreeningSpeed.fast)
          .cappedByPerf(maxQuick: 2, maxDeep: 1);
      expect(capped.quickConcurrency, 2);
      expect(capped.deepConcurrency, 1);
      expect(capped.speed, ScreeningSpeed.fast);
    });

    test('plan inferred from bare concurrency override', () {
      expect(
        ScreeningSpeedPlan.inferredFromConcurrency(16).speed,
        ScreeningSpeed.fast,
      );
      final eight = ScreeningSpeedPlan.inferredFromConcurrency(8);
      expect(eight.speed, ScreeningSpeed.balanced);
      expect(eight.deepConcurrency, 4);
      final six = ScreeningSpeedPlan.inferredFromConcurrency(6);
      expect(six.quickConcurrency, 6);
      final smooth = ScreeningSpeedPlan.inferredFromConcurrency(2);
      expect(smooth.quickConcurrency, 2);
      expect(smooth.deepConcurrency, 1);
    });

    test('clamp widened to 16 for the fast quick phase', () {
      expect(clampScreeningConcurrency(16), 16);
      expect(clampScreeningConcurrency(99), 32);
      expect(clampScreeningConcurrency(0), 1);
    });
  });

  group('v0.19 settings tier + legacy migration', () {
    test('default fast, mirrors synced for legacy readers', () {
      const s = AppSettings();
      expect(s.screeningSpeed, ScreeningSpeed.fast);
      expect(s.screeningConcurrency, 24);
      expect(s.screeningTimeoutSeconds, 6);
    });

    test('copyWith tier change re-syncs mirrors', () {
      final eco = const AppSettings().copyWith(
        screeningSpeed: ScreeningSpeed.eco,
      );
      expect(eco.screeningConcurrency, 8);
      expect(eco.screeningTimeoutSeconds, 12);
      final balanced = eco.copyWith(screeningSpeed: ScreeningSpeed.balanced);
      expect(balanced.screeningConcurrency, 16);
      expect(balanced.screeningTimeoutSeconds, 8);
      // Unrelated copyWith keeps mirrors.
      expect(balanced.copyWith(darkMode: true).screeningConcurrency, 16);
    });

    test('legacy concurrency maps onto a tier', () {
      ScreeningSpeed speedOf(Map<String, dynamic> j) =>
          AppSettings.fromJson(j).screeningSpeed;
      expect(speedOf({}), ScreeningSpeed.fast);
      expect(
        speedOf({'screeningConcurrency': 6}),
        ScreeningSpeed.fast,
        reason: 'old default upgrades to fast',
      );
      expect(speedOf({'screeningConcurrency': 2}), ScreeningSpeed.eco);
      expect(speedOf({'screeningConcurrency': 8}), ScreeningSpeed.balanced);
      expect(speedOf({'screeningConcurrency': 16}), ScreeningSpeed.fast);
      final migrated = AppSettings.fromJson({'screeningConcurrency': 6});
      expect(migrated.screeningConcurrency, 24);
    });

    test('explicit tier wins over stale mirrors; round-trip', () {
      final s = AppSettings.fromJson({
        'screeningSpeed': 'eco',
        'screeningConcurrency': 16,
        'screeningTimeoutSeconds': 12,
      });
      expect(s.screeningSpeed, ScreeningSpeed.eco);
      expect(s.screeningConcurrency, 8);
      expect(s.screeningTimeoutSeconds, 12);
      final back = AppSettings.fromJson(s.toJson());
      expect(back.screeningSpeed, ScreeningSpeed.eco);
      expect(back.screeningConcurrency, 8);
    });

    test('legacy custom timeout preserved through migration', () {
      final s = AppSettings.fromJson({
        'screeningConcurrency': 6,
        'screeningTimeoutSeconds': 25,
      });
      expect(s.screeningSpeed, ScreeningSpeed.fast);
      expect(s.screeningTimeoutSeconds, 25);
    });
  });

  group('v0.19 ETA', () {
    test('rate-based estimate, null until enough data', () {
      expect(
        estimateScreeningEta(
          completedUnits: 1,
          totalUnits: 100,
          elapsed: const Duration(seconds: 10),
        ),
        isNull,
      );
      // 50 units in 25s = 2/s; 50 left → 25s.
      expect(
        estimateScreeningEta(
          completedUnits: 50,
          totalUnits: 100,
          elapsed: const Duration(seconds: 25),
        ),
        const Duration(seconds: 25),
      );
      expect(
        estimateScreeningEta(
          completedUnits: 100,
          totalUnits: 100,
          elapsed: const Duration(seconds: 25),
        ),
        Duration.zero,
      );
    });

    test('format', () {
      expect(formatScreeningEta(null), '');
      expect(formatScreeningEta(const Duration(seconds: 45)), '约 45 秒');
      expect(formatScreeningEta(const Duration(seconds: 130)), '约 3 分钟');
      expect(formatScreeningEta(const Duration(minutes: 65)), '约 1 小时 5 分');
    });
  });

  group('v0.19 failure counter + DNS warmup hosts', () {
    test('counter replace does not double-count deep upgrades', () {
      final counter = ScreeningFailureCounter();
      final quick = verdict(SiteHealthLevel.hasContent, reason: '探活超时，未验播');
      counter.add(quick);
      expect(counter.counts[ScreeningFailureCategory.timeout], 1);
      counter.replace(quick, verdict(SiteHealthLevel.playable));
      expect(counter.counts, isEmpty);
      counter.replace(
        verdict(SiteHealthLevel.playable),
        verdict(SiteHealthLevel.noResource, reason: '首页无条目'),
      );
      expect(counter.label, '失败：无资源 1');
    });

    test('top hosts by frequency, http only, capped', () {
      final sites = [
        site('a', api: 'https://hot.example.com/api'),
        site('b', api: 'https://hot.example.com/other'),
        site('c', api: 'http://cold.example.com/api'),
        site('d', api: 'csp_SomeJar'),
        site('e', api: ''),
      ];
      expect(topScreeningHosts(sites, limit: 48), [
        'hot.example.com',
        'cold.example.com',
      ]);
      expect(topScreeningHosts(sites, limit: 1), ['hot.example.com']);
      expect(topScreeningHosts(sites, limit: 0), isEmpty);
    });
  });

  group('v0.19 two-phase checkAll', () {
    test(
      'quick first for all, deep only for hasContent, playable skipped',
      () async {
        final calls = <(String, SiteCheckDepth)>[];
        final service = SiteHealthService(
          probe: (s, depth, onStage) async {
            calls.add((s.key, depth));
            return switch ((s.key, depth)) {
              ('a', SiteCheckDepth.quick) => verdict(
                SiteHealthLevel.hasContent,
                depth: depth,
              ),
              ('a', SiteCheckDepth.deep) => verdict(
                SiteHealthLevel.playable,
                depth: depth,
              ),
              ('b', _) => verdict(
                SiteHealthLevel.pending,
                reason: '首页加载超时，未判定',
                depth: depth,
              ),
              ('c', _) => verdict(
                SiteHealthLevel.noResource,
                reason: '首页无条目',
                depth: depth,
              ),
              ('e', SiteCheckDepth.deep) => verdict(
                SiteHealthLevel.playable,
                depth: depth,
              ),
              _ => verdict(SiteHealthLevel.pending, depth: depth),
            };
          },
          loadRaw: () async => null,
          saveRaw: (_) async {},
        );
        // d already playable, e already hasContent (interrupted
        // run's quick phase): d skipped, e straight to deep.
        service.importVerdicts({
          site('d').fingerprint: verdict(
            SiteHealthLevel.playable,
            depth: SiteCheckDepth.deep,
          ).toJson(),
          site('e').fingerprint: verdict(
            SiteHealthLevel.hasContent,
            depth: SiteCheckDepth.quick,
          ).toJson(),
        });
        final doneSites = <String>[];
        final progress = <(int, int)>[];
        await service.checkAll(
          [site('a'), site('b'), site('c'), site('d'), site('e')],
          force: true,
          plan: ScreeningSpeedPlan.forSpeed(ScreeningSpeed.fast),
          onSiteDone: (s, h) => doneSites.add(s.key),
          onProgress: (done, total) => progress.add((done, total)),
        );
        // b/c final after quick (no deep), d never probed,
        // e never quick-probed, a quick then deep.
        expect(calls.where((c) => c.$1 == 'b').length, 1);
        expect(calls.where((c) => c.$1 == 'c').length, 1);
        expect(calls.where((c) => c.$1 == 'd'), isEmpty);
        expect(calls.where((c) => c.$1 == 'e'), [('e', SiteCheckDepth.deep)]);
        expect(calls.where((c) => c.$1 == 'a'), [
          ('a', SiteCheckDepth.quick),
          ('a', SiteCheckDepth.deep),
        ]);
        // Checkpoint hook exactly once per site, incl. skipped d.
        expect(doneSites.toSet(), {'a', 'b', 'c', 'd', 'e'});
        expect(doneSites.length, 5);
        expect(progress.last, (5, 5));
        expect(service.healthOf(site('a')).isPlayable, isTrue);
        expect(
          service.healthOf(site('b')).effectiveLevel,
          SiteHealthLevel.pending,
          reason: 'timeout judges 待测, never removed',
        );
        // Run state settled with failure categories retained.
        final run = service.runState.value!;
        expect(run.running, isFalse);
        expect(run.phase, ScreeningPhase.deep);
        expect(run.failureCounts[ScreeningFailureCategory.timeout], 1);
        expect(run.failureCounts[ScreeningFailureCategory.noResource], 1);
        service.dispose();
      },
    );

    test('quick phase runs at tier concurrency', () async {
      var inFlight = 0, peak = 0;
      final service = SiteHealthService(
        probe: (s, depth, onStage) async {
          inFlight++;
          peak = peak < inFlight ? inFlight : peak;
          await Future<void>.delayed(const Duration(milliseconds: 15));
          inFlight--;
          return verdict(SiteHealthLevel.pending, depth: depth);
        },
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      await service.checkAll(
        [for (var i = 0; i < 32; i++) site('s$i')],
        force: true,
        plan: ScreeningSpeedPlan.forSpeed(ScreeningSpeed.fast),
      );
      expect(peak, 24);
      service.dispose();
    });

    test(
      'cancel during deep keeps hasContent; resume goes direct deep',
      () async {
        final calls = <(String, SiteCheckDepth)>[];
        var cancelled = false;
        var cancelArmed = true;
        final service = SiteHealthService(
          probe: (s, depth, onStage) async {
            calls.add((s.key, depth));
            if (depth == SiteCheckDepth.deep && cancelArmed) {
              cancelArmed = false;
              cancelled = true;
            }
            return verdict(
              depth == SiteCheckDepth.quick
                  ? SiteHealthLevel.hasContent
                  : SiteHealthLevel.playable,
              depth: depth,
            );
          },
          loadRaw: () async => null,
          saveRaw: (_) async {},
        );
        final sites = [site('a'), site('b'), site('c')];
        final doneFirst = <String>[];
        await service.checkAll(
          sites,
          force: true,
          // deep concurrency 1 so cancellation is deterministic.
          plan: ScreeningSpeedPlan.forSpeed(ScreeningSpeed.fast)
              .cappedByPerf(maxDeep: 1),
          isCancelled: () => cancelled,
          onSiteDone: (s, h) => doneFirst.add(s.key),
        );
        // One deep finished; the rest keep quick hasContent and are
        // NOT checkpointed as completed.
        expect(doneFirst.length, 1);
        final unfinished = sites
            .where((s) => !doneFirst.contains(s.key))
            .toList();
        expect(
          unfinished.every(
            (s) =>
                service.healthOf(s).effectiveLevel ==
                SiteHealthLevel.hasContent,
          ),
          isTrue,
        );
        // Resume (断点续梳): only unfinished sites, straight to deep.
        calls.clear();
        cancelled = false;
        await service.checkAll(
          unfinished,
          force: true,
          plan: ScreeningSpeedPlan.forSpeed(ScreeningSpeed.fast),
          isCancelled: () => cancelled,
        );
        expect(calls.every((c) => c.$2 == SiteCheckDepth.deep), isTrue);
        expect(unfinished.every((s) => service.healthOf(s).isPlayable), isTrue);
        service.dispose();
      },
    );

    test('quick timeout cap: hung quick probe ends pending, no deep', () async {
      var deepCalls = 0;
      final service = SiteHealthService(
        probe: (s, depth, onStage) {
          if (depth == SiteCheckDepth.deep) deepCalls++;
          return Completer<SiteHealth>().future;
        },
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      await service.checkAll(
        [site('a')],
        force: true,
        plan: const ScreeningSpeedPlan(
          speed: ScreeningSpeed.fast,
          quickConcurrency: 4,
          deepConcurrency: 2,
          firstRequestTimeout: Duration(milliseconds: 30),
          quickTimeout: Duration(milliseconds: 50),
          deepTimeout: Duration(seconds: 5),
          dnsWarmupLimit: 0,
          persistBatchSize: 50,
        ),
      );
      final health = service.healthOf(site('a'));
      expect(health.effectiveLevel, SiteHealthLevel.pending);
      expect(health.reason, contains('超时'));
      expect(deepCalls, 0);
      service.dispose();
    });

    test('DNS warmup fires for frequent hosts, failures ignored', () async {
      final warmed = <String>[];
      final service = SiteHealthService(
        probe: (s, depth, onStage) async =>
            verdict(SiteHealthLevel.pending, depth: depth),
        loadRaw: () async => null,
        saveRaw: (_) async {},
        dnsLookup: (host) async {
          warmed.add(host);
          if (host.startsWith('bad')) throw Exception('dns fail');
        },
      );
      await service.checkAll(
        [
          for (var i = 0; i < 10; i++)
            site('s$i', api: 'https://hot.example.com/$i'),
          site('x', api: 'https://bad.example.com/api'),
        ],
        force: true,
        plan: ScreeningSpeedPlan.forSpeed(ScreeningSpeed.fast),
      );
      // Warmup is fire-and-forget; let it drain.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(warmed, containsAll(['hot.example.com', 'bad.example.com']));
      service.dispose();
    });

    test('persistence flushes in batches, not per site', () async {
      var saves = 0;
      String? lastRaw;
      final service = SiteHealthService(
        probe: (s, depth, onStage) async =>
            verdict(SiteHealthLevel.pending, depth: depth),
        loadRaw: () async => null,
        saveRaw: (raw) async {
          saves++;
          lastRaw = raw;
        },
      );
      await service.checkAll(
        [for (var i = 0; i < 120; i++) site('s$i')],
        force: true,
        plan: ScreeningSpeedPlan.forSpeed(ScreeningSpeed.fast),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(saves, lessThan(10), reason: 'batched, not 120 writes');
      expect(saves, greaterThan(1));
      final decoded = jsonDecode(lastRaw!) as Map<String, dynamic>;
      final envs = decoded['envs'] as Map<String, dynamic>;
      final bucket = envs.values.first as Map<String, dynamic>;
      expect(bucket.length, 120);
      service.dispose();
    });
  });

  group('v0.19 validator tiered timeouts + fast judgement', () {
    MediaEntry entry(String id, {List<Episode> episodes = const []}) =>
        MediaEntry(id: id, title: '片$id', url: '', episodes: episodes);
    const direct = Episode(name: '第1集', url: 'https://cdn.example/a.m3u8');

    SiteContentValidator validator(
      _FakeClient client, {
      EpisodeResolverFn? resolve,
      StreamProbeFn? probe,
      Duration total = const Duration(seconds: 12),
    }) => SiteContentValidator(
      clientFor: (_) => client,
      resolveEpisode:
          resolve ??
          (_, _, ep) async =>
              const Episode(name: '第1集', url: 'https://cdn.example/a.m3u8'),
      probeStream: probe ?? (_, _) async => const StreamProbeResult.alive(),
      stageTimeout: const Duration(seconds: 6),
      probeTimeout: const Duration(milliseconds: 200),
      totalTimeout: total,
    );

    test('first-request cap derives from per-site total (tier)', () {
      Duration firstFor(int totalSeconds) => SiteContentValidator(
        clientFor: (_) => _FakeClient(),
        resolveEpisode: (_, _, ep) async => ep,
        probeStream: (_, _) async => const StreamProbeResult.alive(),
        stageTimeout: const Duration(seconds: 8),
        totalTimeout: Duration(seconds: totalSeconds),
      ).effectiveFirstTimeout;
      expect(firstFor(12).inMilliseconds, closeTo(5000, 100));
      expect(firstFor(15).inMilliseconds, closeTo(6000, 400));
      expect(firstFor(20), const Duration(seconds: 8));
    });

    test('403 at resolve judges hasContent未验播, never removed', () async {
      final client = _FakeClient(
        items: [
          entry(
            '1',
            episodes: const [
              Episode(
                name: '第1集',
                url: 'https://site.example/play/1',
                needsResolve: true,
              ),
            ],
          ),
        ],
      );
      final result = await validator(
        client,
        resolve: (_, _, _) async => throw Exception('站点返回 HTTP 403，可换个站点试试'),
      ).validate(site('s1'));
      expect(result.effectiveLevel, SiteHealthLevel.hasContent);
      expect(result.stage, SiteCheckStage.resolve);
    });

    test(
      'format error on list: pending, no retry, no categories walk',
      () async {
        final client = _FakeClient(
          listError: const FormatException('Unexpected character'),
        );
        final result = await validator(client).validate(site('s1'));
        expect(result.effectiveLevel, SiteHealthLevel.pending);
        expect(client.listCalls, 1);
        expect(client.categoryCalls, 0);
      },
    );

    test('404 on list: removed at once, no categories walk', () async {
      final client = _FakeClient(listError: Exception('站点返回 HTTP 404'));
      final result = await validator(client).validate(site('s1'));
      expect(result.effectiveLevel, SiteHealthLevel.noResource);
      expect(client.listCalls, 1);
      expect(client.categoryCalls, 0);
    });

    test('transient-reset dead stream still retried once', () async {
      var probes = 0;
      final client = _FakeClient(
        items: [
          entry('1', episodes: const [direct]),
        ],
      );
      final result = await validator(
        client,
        probe: (_, _) async {
          probes++;
          return const StreamProbeResult.dead('Connection reset by peer');
        },
      ).validate(site('s1'));
      expect(result.effectiveLevel, SiteHealthLevel.noResource);
      expect(probes, 2);
    });

    test('transient classification', () {
      expect(isTransientHealthError(Exception('HTTP 502')), isTrue);
      expect(isTransientHealthError(Exception('Connection reset')), isTrue);
      expect(isTransientHealthError(TimeoutException('slow')), isFalse);
      expect(isTransientHealthError(Exception('HTTP 404')), isFalse);
      expect(isTransientHealthError(Exception('HTTP 403')), isFalse);
      expect(
        isTransientHealthError(const FormatException('bad json')),
        isFalse,
      );
    });
  });
}

class _FakeClient extends SiteClient {
  _FakeClient({this.items = const [], this.listError});

  final List<MediaEntry> items;
  final Object? listError;
  int listCalls = 0;
  int categoryCalls = 0;

  @override
  Future<List<MacCmsCategory>> categories() async {
    categoryCalls++;
    return const [];
  }

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) async {
    listCalls++;
    if (listError != null) throw listError!;
    return MacCmsPage(items: items, page: 1, pageCount: 1);
  }

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) => list(page: page);

  @override
  Future<MediaEntry> detail(MediaEntry entry) async => entry;
}
