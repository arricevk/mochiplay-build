import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/site_health.dart';

VodSite site(String key, {String sourceId = 'src1'}) => VodSite(
  key: key,
  name: key,
  api: 'https://$key.example.com/api.php',
  type: 1,
  sourceId: sourceId,
);

SiteHealth verdict(SiteHealthLevel level, {String? reason, DateTime? at}) =>
    SiteHealth(
      status: switch (level) {
        SiteHealthLevel.playable => SiteHealthStatus.ok,
        SiteHealthLevel.noResource => SiteHealthStatus.fail,
        _ => SiteHealthStatus.partial,
      },
      level: level,
      reason: reason,
      checkedAt: at ?? DateTime(2026, 12, 26, 20),
    );

MediaEntry entry(
  String id,
  String title, {
  String sourceId = 'src1',
  String? poster,
  MediaKind kind = MediaKind.vod,
  int episodes = 0,
}) => MediaEntry(
  id: id,
  title: title,
  url: 'https://example.com/$id.m3u8',
  kind: kind,
  poster: poster,
  group: '国产剧',
  sourceId: sourceId,
  episodes: [
    for (var i = 0; i < episodes; i++)
      Episode(name: '第${i + 1}集', url: 'https://example.com/$id/$i.m3u8'),
  ],
);

void main() {
  group('v0.18 screening clamps + env key', () {
    test('concurrency/timeout clamped to sane ranges', () {
      expect(clampScreeningConcurrency(0), 1);
      expect(clampScreeningConcurrency(6), 6);
      expect(clampScreeningConcurrency(24), 24); // v0.28.40 快速梳理
      expect(clampScreeningTimeoutSeconds(1), 3);
      expect(clampScreeningTimeoutSeconds(12), 12);
      expect(clampScreeningTimeoutSeconds(60), 30);
    });

    test('env key folds non wifi/cellular into other', () {
      expect(
        screeningEnvKey(viaProxy: false, networkKind: 'wifi'),
        'direct|wifi',
      );
      expect(
        screeningEnvKey(viaProxy: true, networkKind: 'cellular'),
        'proxy|cellular',
      );
      expect(
        screeningEnvKey(viaProxy: true, networkKind: 'vpn'),
        'proxy|other',
      );
      expect(screeningEnvLabel('proxy|wifi'), '代理 · Wi-Fi');
      expect(screeningEnvLabel('direct|cellular'), '直连 · 蜂窝');
    });
  });

  group('v0.18 failure classification', () {
    test('each category from reason/level', () {
      expect(
        classifyScreeningFailure(
          verdict(SiteHealthLevel.pending, reason: '首页加载超时，未判定'),
        ),
        ScreeningFailureCategory.timeout,
      );
      expect(
        classifyScreeningFailure(
          verdict(SiteHealthLevel.pending, reason: '站点返回 HTTP 403'),
        ),
        ScreeningFailureCategory.forbidden,
      );
      expect(
        classifyScreeningFailure(
          verdict(SiteHealthLevel.pending, reason: '该 jar 尚未确认'),
        ),
        ScreeningFailureCategory.unsupported,
      );
      expect(
        classifyScreeningFailure(
          verdict(SiteHealthLevel.noResource, reason: '首页无条目'),
        ),
        ScreeningFailureCategory.noResource,
      );
      expect(
        classifyScreeningFailure(
          verdict(
            SiteHealthLevel.noResource,
            reason: 'Failed host lookup: x.example.com',
          ),
        ),
        ScreeningFailureCategory.dns,
      );
      expect(
        classifyScreeningFailure(
          verdict(SiteHealthLevel.pending, reason: '连接被重置'),
        ),
        ScreeningFailureCategory.other,
      );
    });

    test('failure definition excludes playable/clean/untested', () {
      expect(isScreeningFailure(verdict(SiteHealthLevel.playable)), isFalse);
      expect(isScreeningFailure(verdict(SiteHealthLevel.hasContent)), isFalse);
      expect(
        isScreeningFailure(
          verdict(SiteHealthLevel.hasContent, reason: '探活超时，未验播'),
        ),
        isTrue,
      );
      expect(isScreeningFailure(SiteHealth.unknown), isFalse);
      expect(
        isScreeningFailure(
          const SiteHealth(
            status: SiteHealthStatus.partial,
            level: SiteHealthLevel.pending,
          ),
        ),
        isFalse,
        reason: 'never-tested pending has no timestamp',
      );
    });

    test('counts + label over sites', () {
      final sites = [site('a'), site('b'), site('c'), site('d')];
      final health = {
        'a': verdict(SiteHealthLevel.pending, reason: '检测超时'),
        'b': verdict(SiteHealthLevel.pending, reason: 'HTTP 403'),
        'c': verdict(SiteHealthLevel.playable),
        'd': verdict(SiteHealthLevel.noResource, reason: '无条目'),
      };
      final counts = screeningFailureCounts(
        sites,
        healthOf: (s) => health[s.key]!,
      );
      expect(counts[ScreeningFailureCategory.timeout], 1);
      expect(counts[ScreeningFailureCategory.forbidden], 1);
      expect(counts[ScreeningFailureCategory.noResource], 1);
      expect(screeningFailureLabel(counts), '失败：超时 1 · 403 1 · 无资源 1');
    });

    test('progress/record carry failure counts through json', () {
      const progress = SiteScreeningProgress(
        sourceName: '源A',
        done: 3,
        total: 10,
        kept: 1,
        removed: 1,
        pending: 8,
        running: true,
        failureCounts: {ScreeningFailureCategory.timeout: 2},
      );
      expect(progress.label, contains('失败：超时 2'));
      final record = ScreeningRecord(
        sourceId: 'src1',
        at: DateTime(2026, 12, 26, 20, 5),
        playable: 1,
        hasContent: 0,
        removed: 1,
        pending: 8,
        failureCounts: const {ScreeningFailureCategory.dns: 3},
        envKey: 'proxy|wifi',
      );
      final back = ScreeningRecord.fromJson(record.toJson());
      expect(back.failureCounts[ScreeningFailureCategory.dns], 3);
      expect(back.envKey, 'proxy|wifi');
      expect(back.summary, contains('失败：DNS 3'));
      expect(back.summary, contains('代理 · Wi-Fi'));
    });
  });

  group('v0.18 checkpoint', () {
    test('roundtrip keeps queue, completed verdicts, failures', () {
      final checkpoint = ScreeningCheckpoint(
        sourceId: 'src1',
        queueFingerprints: const ['f1', 'f2', 'f3'],
        completed: {
          'f1': verdict(SiteHealthLevel.playable),
          'f2': verdict(SiteHealthLevel.pending, reason: '检测超时'),
        },
        updatedAt: DateTime(2026, 12, 26, 20, 10),
        envKey: 'direct|wifi',
      );
      final back = ScreeningCheckpoint.fromJson(
        jsonDecode(jsonEncode(checkpoint.toJson())) as Map<String, dynamic>,
      );
      expect(back.done, 2);
      expect(back.total, 3);
      expect(back.isComplete, isFalse);
      // v0.25 slim format: verdict bodies persist separately,
      // the checkpoint carries done fingerprints + failures.
      expect(back.isDone('f1'), isTrue);
      expect(back.isDone('f3'), isFalse);
      expect(back.failureCounts[ScreeningFailureCategory.timeout], 1);
      expect(back.envKey, 'direct|wifi');
    });
  });

  group('v0.18 env-bucketed verdicts', () {
    SiteHealthService service({
      required Future<String?> Function() load,
      required Future<void> Function(String) save,
    }) => SiteHealthService(
      probe: (s, d, onStage) async => verdict(SiteHealthLevel.playable),
      loadRaw: load,
      saveRaw: save,
    );

    test('switching env reads its own bucket, timestamps kept', () async {
      String? stored;
      final svc = service(
        load: () async => stored,
        save: (r) async => stored = r,
      );
      svc.setEnvironment('direct|wifi');
      svc.recordResult(site('a'), ok: true, latencyMs: 120);
      final measuredAt = svc.healthOf(site('a')).checkedAt;
      expect(measuredAt, isNotNull);

      svc.setEnvironment('proxy|cellular');
      expect(
        svc.healthOf(site('a')).effectiveLevel,
        SiteHealthLevel.pending,
        reason: 'other env must not inherit direct/wifi verdict',
      );
      svc.recordResult(
        site('a'),
        ok: false,
        level: SiteHealthLevel.noResource,
        reason: '首页无条目',
      );
      await svc.flushPersistence();

      // Restart: both buckets survive, each with its verdict.
      final restarted = service(
        load: () async => stored,
        save: (r) async => stored = r,
      );
      await restarted.load();
      restarted.setEnvironment('direct|wifi');
      expect(restarted.healthOf(site('a')).latencyMs, 120);
      expect(
        restarted.healthOf(site('a')).checkedAt!.millisecondsSinceEpoch,
        measuredAt!.millisecondsSinceEpoch,
      );
      restarted.setEnvironment('proxy|cellular');
      expect(restarted.healthOf(site('a')).isNoResource, isTrue);
    });

    test('legacy flat verdicts load into the default bucket', () async {
      final legacy = jsonEncode({
        site('a').fingerprint: verdict(SiteHealthLevel.noResource).toJson(),
      });
      final svc = service(load: () async => legacy, save: (_) async {});
      await svc.load();
      expect(svc.envKey, SiteHealthService.defaultEnvKey);
      expect(svc.healthOf(site('a')).isNoResource, isTrue);
    });
  });

  group('v0.18 checkAll overrides', () {
    test('concurrency override is clamped to 16 workers (v0.19)', () async {
      var running = 0;
      var peak = 0;
      final svc = SiteHealthService(
        probe: (s, d, onStage) async {
          running++;
          peak = peak < running ? running : peak;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          running--;
          return verdict(SiteHealthLevel.playable);
        },
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      await svc.checkAll(
        [for (var i = 0; i < 24; i++) site('s$i')],
        force: true,
        concurrencyOverride: 24,
      );
      expect(peak, lessThanOrEqualTo(32));
      expect(peak, greaterThan(1));
    });

    test('timeout override caps a stuck probe as pending', () async {
      final svc = SiteHealthService(
        probe: (s, d, onStage) => Completer<SiteHealth>().future,
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      final done = <String>[];
      await svc.checkAll(
        [site('a')],
        force: true,
        timeoutOverride: const Duration(milliseconds: 50),
        onSiteDone: (s, h) => done.add(s.key),
      );
      final health = svc.healthOf(site('a'));
      expect(health.effectiveLevel, SiteHealthLevel.pending);
      expect(health.reason, contains('超时'));
      expect(done, ['a'], reason: 'checkpoint hook fires per site');
    });
  });

  group('v0.18 aggregate by title', () {
    test('same title merges, best source first, count shown', () {
      final cards = aggregateEntriesByTitle(
        [
          entry('1', '庆余年', sourceId: 'src1'),
          entry('2', '庆余年 高清', sourceId: 'src2', poster: 'p.jpg', episodes: 3),
          entry('3', '繁花', sourceId: 'src1', poster: 'p.jpg'),
        ],
        health: const {'1': -1, '2': 80},
      );
      expect(cards.length, 2);
      expect(cards.first.entries.length, 2);
      expect(cards.first.sourceCount, 2);
      expect(cards.first.representative.id, '2');
      expect(cards.first.cardEntry.group, contains('2 个源'));
      expect(cards.last.isAggregated, isFalse);
    });

    test('live channels never merge; sequels stay apart', () {
      final cards = aggregateEntriesByTitle([
        entry('1', 'CCTV-1', kind: MediaKind.live),
        entry('2', 'CCTV-1', kind: MediaKind.live, sourceId: 'src2'),
        entry('3', '庆余年第一季'),
        entry('4', '庆余年第二季'),
      ]);
      expect(cards.length, 4);
    });

    test('title normalization strips tags and punctuation', () {
      expect(normalizeTitleForAggregation(' 庆余年 · 国语 '), '庆余年');
      expect(normalizeTitleForAggregation('繁花（更新至12集）'), '繁花');
    });
  });
}
