import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/vod_tab.dart';
import 'package:mochiplay/services/maccms.dart';
import 'package:mochiplay/services/site_health.dart';
import 'package:mochiplay/services/store.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

// v0.15: jar zero-detour unlock, site health probing/sorting,
// auto-hide shielding, auto-switch fallback candidates.
// Content-level upgrade: graded verdicts （能播/有资源/待测/无资源）
// from a sampled full chain; timeouts never remove a site.

VodSite site(
  String key,
  String name, {
  int type = 1,
  String api = 'https://a.example/api.php/provide/vod/',
  String jarUrl = '',
  String jarMd5 = '',
}) => VodSite(
  key: key,
  name: name,
  api: api,
  type: type,
  sourceId: 'src1',
  jarUrl: jarUrl,
  jarMd5: jarMd5,
);

final jarSite = site(
  'jar1',
  '秒播 jar站',
  type: 3,
  api: 'csp_Miaobo',
  jarUrl: 'https://jar.example/spider.jar',
  jarMd5: 'abc123',
);

/// Verified-playable verdict (full chain passed).
SiteHealth ok(int ms, DateTime at) => SiteHealth(
  status: SiteHealthStatus.ok,
  level: SiteHealthLevel.playable,
  stage: SiteCheckStage.probe,
  depth: SiteCheckDepth.deep,
  latencyMs: ms,
  checkedAt: at,
);
SiteHealth hasContent(int ms, DateTime at) => SiteHealth(
  status: SiteHealthStatus.partial,
  level: SiteHealthLevel.hasContent,
  stage: SiteCheckStage.probe,
  depth: SiteCheckDepth.deep,
  latencyMs: ms,
  reason: '探活超时',
  checkedAt: at,
);
SiteHealth fail(DateTime at, [String reason = '首页无条目']) => SiteHealth(
  status: SiteHealthStatus.fail,
  level: SiteHealthLevel.noResource,
  stage: SiteCheckStage.list,
  depth: SiteCheckDepth.deep,
  reason: reason,
  checkedAt: at,
);

SiteHealth playableVerdict() => SiteHealth(
  status: SiteHealthStatus.ok,
  level: SiteHealthLevel.playable,
  stage: SiteCheckStage.probe,
  checkedAt: DateTime.now(),
);

void main() {
  final now = DateTime(2026, 12, 26, 18);

  group('sortSitesByHealth', () {
    test('favorites > verified by latency > unknown > failed', () {
      final sites = [
        site('dead', 'Dead'),
        site('slow', 'Slow'),
        site('unknown', 'Unknown'),
        site('fast', 'Fast'),
        site('favDead', 'FavDead'),
        site('favOk', 'FavOk'),
      ];
      final health = {
        'dead': fail(now),
        'slow': ok(900, now),
        'fast': ok(100, now),
        'favDead': fail(now),
        'favOk': ok(500, now),
      };
      final sorted = sortSitesByHealth(
        sites,
        favoriteKeys: {'favDead', 'favOk'},
        healthOf: (s) => health[s.key] ?? SiteHealth.unknown,
        now: now,
      );
      expect(sorted.map((s) => s.key), [
        'favOk', // favorite tier, health order inside
        'favDead',
        'fast',
        'slow',
        'unknown',
        'dead',
      ]);
    });

    test('old verdicts still apply (v0.16: no TTL expiry)', () {
      final stale = now.subtract(const Duration(days: 30));
      final sites = [site('a', 'A'), site('b', 'B')];
      final sorted = sortSitesByHealth(
        sites,
        favoriteKeys: const {},
        healthOf: (s) => s.key == 'a' ? fail(stale) : ok(10, stale),
        now: now,
      );
      // Last screening's verdicts stand until manual re-screen:
      // ok site first, removed site last.
      expect(sorted.map((s) => s.key), ['b', 'a']);
    });
  });

  group('fallbackCandidates', () {
    test('verified-ok fastest first, then unknown, dead excluded', () {
      final sites = [
        site('cur', 'Current'),
        site('u1', 'Unknown1'),
        site('slow', 'Slow'),
        site('dead', 'Dead'),
        site('fast', 'Fast'),
        site('u2', 'Unknown2'),
      ];
      final health = {
        'slow': ok(800, now),
        'dead': fail(now),
        'fast': ok(120, now),
      };
      final picks = fallbackCandidates(
        sites,
        excludeKeys: {'cur'},
        healthOf: (s) => health[s.key] ?? SiteHealth.unknown,
        now: now,
      );
      // v0.28.12: verified sites exist, pending not gambled on
      expect(picks.map((s) => s.key), ['fast', 'slow']);
    });

    test('non-content pseudo-sites never auto-switch targets', () {
      final sites = [
        site('cur', 'Current'),
        site('cfg', '🐮配置|中心🐮', type: 3, api: 'csp_WexconfigGuard'),
        site('date', '🐮【更新日期:20261224】🐮', type: 3, api: 'csp_XGuard'),
        site('real', '💗花卷|4K💗', type: 3, api: 'csp_YGuard'),
      ];
      expect(isNonContentSite(sites[1]), isTrue);
      expect(isNonContentSite(sites[2]), isTrue);
      expect(isNonContentSite(sites[3]), isFalse);
      final picks = fallbackCandidates(
        sites,
        excludeKeys: {'cur'},
        healthOf: (_) => SiteHealth.unknown,
        now: now,
      );
      expect(picks.map((s) => s.key), ['real']);
    });

    test('no verified data: list order, capped', () {
      final sites = [for (var i = 0; i < 6; i++) site('s$i', 'S$i')];
      final picks = fallbackCandidates(
        sites,
        excludeKeys: {'s0'},
        healthOf: (_) => SiteHealth.unknown,
        now: now,
        limit: 2,
      );
      expect(picks.map((s) => s.key), ['s1', 's2']);
    });
  });

  group('groupSitesForPicker v0.15', () {
    final maccms = site('m1', '采集站');
    final dead = site('m2', '死站');
    final unknown = site('u1', '未知站', type: 9, api: 'whatever');
    final health = {'m2': fail(now, 'HTTP 404'), 'm1': ok(200, now)};

    test('jar site with declared jar is available, not unavailable', () {
      final groups = groupSitesForPicker([
        jarSite,
        maccms,
        unknown,
      ], favoriteKeys: const {});
      expect(groups.available.map((s) => s.key), contains('jar1'));
      expect(groups.unavailable.map((s) => s.key), ['u1']);
      expect(groups.shielded, isEmpty);
    });

    test('auto-hide shields switch-off jar + confirmed dead', () {
      final groups = groupSitesForPicker(
        [jarSite, maccms, dead, unknown],
        favoriteKeys: const {},
        healthOf: (s) => health[s.key] ?? SiteHealth.unknown,
        now: now,
        autoHideUnavailable: true,
        lockedKeys: {'jar1'},
      );
      expect(groups.available.map((s) => s.key), ['m1']);
      expect(groups.shielded.map((s) => s.key), ['jar1', 'm2']);
      expect(groups.unavailable.map((s) => s.key), ['u1']);
    });

    test('auto-hide off shows everything in place', () {
      final groups = groupSitesForPicker(
        [jarSite, maccms, dead],
        favoriteKeys: const {},
        healthOf: (s) => health[s.key] ?? SiteHealth.unknown,
        now: now,
        autoHideUnavailable: false,
        lockedKeys: {'jar1'},
      );
      expect(groups.shielded, isEmpty);
      // ok first, unknown (jar) next, dead last.
      expect(groups.available.map((s) => s.key), ['m1', 'jar1', 'm2']);
    });

    test('onlyPlayable keeps fresh ok only, shielded still findable', () {
      final groups = groupSitesForPicker(
        [jarSite, maccms, dead, unknown],
        favoriteKeys: const {},
        healthOf: (s) => health[s.key] ?? SiteHealth.unknown,
        now: now,
        onlyPlayable: true,
        autoHideUnavailable: true,
        lockedKeys: {'jar1'},
      );
      expect(groups.available.map((s) => s.key), ['m1']);
      expect(groups.unavailable, isEmpty);
      expect(groups.shielded.map((s) => s.key), ['jar1', 'm2']);
    });

    test('jar enabled: locked set empty, jar site back in available', () {
      final groups = groupSitesForPicker(
        [jarSite, maccms],
        favoriteKeys: const {},
        jarEnabled: true,
        healthOf: (_) => SiteHealth.unknown,
        now: now,
        autoHideUnavailable: true,
        lockedKeys: const {},
      );
      expect(groups.shielded, isEmpty);
      expect(groups.available.map((s) => s.key), contains('jar1'));
    });
  });

  group('SiteHealthService', () {
    test('concurrency capped, all verdicts recorded', () async {
      var inFlight = 0;
      var maxInFlight = 0;
      final service = SiteHealthService(
        concurrency: 3,
        probe: (s, depth, onStage) async {
          inFlight++;
          maxInFlight = maxInFlight < inFlight ? inFlight : maxInFlight;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          inFlight--;
          return playableVerdict();
        },
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      await service.checkAll([for (var i = 0; i < 10; i++) site('s$i', 'S$i')]);
      expect(maxInFlight, 3);
      expect(service.snapshot.values.every((h) => h.isOk), isTrue);
      service.dispose();
    });

    test('fresh cache skips probe; force re-probes', () async {
      var calls = 0;
      final service = SiteHealthService(
        probe: (_, depth, onStage) async {
          calls++;
          return playableVerdict();
        },
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      final s = site('a', 'A');
      await service.check(s);
      await service.check(s);
      expect(calls, 1);
      await service.check(s, force: true);
      expect(calls, 2);
      service.dispose();
    });

    test('timeout recorded as pending, never removed （防误杀）', () async {
      final service = SiteHealthService(
        timeout: const Duration(milliseconds: 30),
        probe: (_, depth, onStage) => Future<SiteHealth>.delayed(
          const Duration(seconds: 1),
          playableVerdict,
        ),
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      final result = await service.check(site('a', 'A'));
      expect(result.isFail, isFalse);
      expect(result.effectiveLevel, SiteHealthLevel.pending);
      expect(result.reason, contains('超时'));
      service.dispose();
    });

    test('failure retry: transient failure does not kill the site', () async {
      var calls = 0;
      final service = SiteHealthService(
        failureRetries: 1,
        probe: (_, depth, onStage) async {
          if (calls++ == 0) throw Exception('站点返回 HTTP 502，可换个站点试试');
          return playableVerdict();
        },
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      final result = await service.check(site('a', 'A'));
      expect(result.isOk, isTrue);
      expect(calls, 2);
      service.dispose();
    });

    test('persistent failure keeps readable reason', () async {
      final service = SiteHealthService(
        failureRetries: 1,
        probe: (_, depth, onStage) async =>
            throw Exception('站点返回 HTTP 404，可换个站点试试'),
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      final result = await service.check(site('a', 'A'));
      expect(result.isFail, isTrue);
      expect(result.reason, '站点返回 HTTP 404');
      service.dispose();
    });

    test('persistence round-trip keeps verdicts past old TTL', () async {
      String? stored;
      var clock = now;
      SiteHealthService make() => SiteHealthService(
        probe: (_, depth, onStage) async => playableVerdict(),
        now: () => clock,
        loadRaw: () async => stored,
        saveRaw: (raw) async => stored = raw,
      );
      final first = make();
      await first.check(site('a', 'A'));
      await first.flushPersistence();
      first.dispose();

      final second = make();
      await second.load();
      expect(second.healthOf(site('a', 'A')).isOk, isTrue);
      second.dispose();

      clock = now.add(const Duration(days: 30));
      final third = make();
      await third.load();
      // v0.16: no expiry — next launch still applies the verdict.
      expect(third.healthOf(site('a', 'A')).isOk, isTrue);
      third.dispose();
    });

    test('checkAll cancellation leaves the rest unknown （待测）', () async {
      var cancelled = false;
      final service = SiteHealthService(
        concurrency: 1,
        probe: (_, depth, onStage) async {
          cancelled = true; // cancel after the first probe starts
          return playableVerdict();
        },
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      final sites = [for (var i = 0; i < 5; i++) site('s$i', 'S$i')];
      await service.checkAll(sites, isCancelled: () => cancelled);
      expect(service.healthOf(sites[0]).isOk, isTrue);
      expect(
        sites
            .skip(1)
            .every(
              (s) => service.healthOf(s).status == SiteHealthStatus.unknown,
            ),
        isTrue,
      );
      service.dispose();
    });

    test('clear restores a dead site to unknown', () async {
      final service = SiteHealthService(
        probe: (_, depth, onStage) async => throw Exception('HTTP 404'),
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      final s = site('a', 'A');
      await service.check(s);
      expect(service.healthOf(s).isFail, isTrue);
      service.clear(s);
      expect(service.healthOf(s).status, SiteHealthStatus.unknown);
      service.dispose();
    });

    test('screening summary label', () {
      const running = SiteScreeningProgress(
        sourceName: '源',
        done: 3,
        total: 10,
        kept: 2,
        removed: 1,
        pending: 7,
        running: true,
        playable: 1,
        hasContent: 1,
      );
      expect(running.label, contains('正在梳理站点 3/10'));
      expect(running.label, contains('能播 1'));
      const done = SiteScreeningProgress(
        sourceName: '源',
        done: 10,
        total: 10,
        kept: 6,
        removed: 3,
        pending: 1,
        running: false,
        playable: 4,
        hasContent: 2,
        liveSampled: 20,
        liveDead: 5,
      );
      expect(done.label, contains('能播 4'));
      expect(done.label, contains('有资源未验播 2'));
      expect(done.label, contains('无资源剔除 3'));
      expect(done.label, contains('待测 1'));
      expect(done.label, contains('直播抽样 20 条死 5'));
    });
  });

  group('SiteContentValidator full chain', () {
    MediaEntry entry(String id, {List<Episode> episodes = const []}) =>
        MediaEntry(
          id: id,
          title: '片$id',
          url: episodes.isEmpty ? '' : episodes.first.url,
          episodes: episodes,
          siteKey: 's1',
        );
    const direct = Episode(name: '第1集', url: 'https://cdn.example/a.m3u8');
    const needs = Episode(
      name: '第1集',
      url: 'https://site.example/play/1',
      needsResolve: true,
    );

    SiteContentValidator validator(
      FakeSiteClient client, {
      EpisodeResolverFn? resolve,
      StreamProbeFn? probe,
      Duration stageTimeout = const Duration(seconds: 8),
    }) => SiteContentValidator(
      clientFor: (_) => client,
      resolveEpisode:
          resolve ??
          (_, _, ep) async =>
              const Episode(name: '第1集', url: 'https://cdn.example/a.m3u8'),
      probeStream: probe ?? (_, _) async => const StreamProbeResult.alive(),
      stageTimeout: stageTimeout,
      probeTimeout: const Duration(milliseconds: 200),
      totalTimeout: const Duration(seconds: 10),
    );

    test('full chain passes: list→detail→resolve→probe playable', () async {
      final client = FakeSiteClient(
        items: [entry('1')],
        detailEntry: entry('1', episodes: [needs]),
      );
      var probedUrl = '';
      final v = validator(
        client,
        probe: (url, _) async {
          probedUrl = url;
          return const StreamProbeResult.alive();
        },
      );
      final result = await v.validate(site('s1', 'S'));
      expect(result.effectiveLevel, SiteHealthLevel.playable);
      expect(result.stage, SiteCheckStage.probe);
      expect(probedUrl, 'https://cdn.example/a.m3u8');
    });

    test('no categories and no entries: noResource at categories', () async {
      final result = await validator(
        FakeSiteClient(items: const [], cats: const []),
      ).validate(site('s1', 'S'));
      expect(result.effectiveLevel, SiteHealthLevel.noResource);
      expect(result.stage, SiteCheckStage.categories);
    });

    test('categories exist but empty: noResource at list', () async {
      final result = await validator(
        FakeSiteClient(
          items: const [],
          cats: const [MacCmsCategory('1', '电影')],
        ),
      ).validate(site('s1', 'S'));
      expect(result.effectiveLevel, SiteHealthLevel.noResource);
      expect(result.stage, SiteCheckStage.list);
    });

    test('detail without episodes: noResource at episodes', () async {
      final client = FakeSiteClient(
        items: [entry('1')],
        detailEntry: entry('1'),
      );
      final result = await validator(client).validate(site('s1', 'S'));
      expect(result.effectiveLevel, SiteHealthLevel.noResource);
      expect(result.stage, SiteCheckStage.episodes);
    });

    test('resolve yields no address: noResource at resolve', () async {
      final client = FakeSiteClient(
        items: [
          entry('1', episodes: [needs]),
        ],
      );
      final result = await validator(
        client,
        resolve: (_, _, ep) async => ep, // still needsResolve
      ).validate(site('s1', 'S'));
      expect(result.effectiveLevel, SiteHealthLevel.noResource);
      expect(result.stage, SiteCheckStage.resolve);
    });

    test('resolve timeout: hasContent, not removed', () async {
      final client = FakeSiteClient(
        items: [
          entry('1', episodes: [needs]),
        ],
      );
      final result = await validator(
        client,
        resolve: (_, _, _) async => throw TimeoutException('slow'),
      ).validate(site('s1', 'S'));
      expect(result.effectiveLevel, SiteHealthLevel.hasContent);
      expect(result.stage, SiteCheckStage.resolve);
    });

    test('dead stream 404 judged at once, no retry (v0.19)', () async {
      var probes = 0;
      final client = FakeSiteClient(
        items: [
          entry('1', episodes: [direct]),
        ],
      );
      final result = await validator(
        client,
        probe: (_, _) async {
          probes++;
          return const StreamProbeResult.dead('播放地址 HTTP 404');
        },
      ).validate(site('s1', 'S'));
      expect(result.effectiveLevel, SiteHealthLevel.noResource);
      expect(result.stage, SiteCheckStage.probe);
      expect(probes, 1); // explicit 404 is definitive, never retried
    });

    test('probe 403 counts playable, probe timeout does not (v0.28.49)', () async {
      final client = FakeSiteClient(
        items: [
          entry('1', episodes: [direct]),
        ],
      );
      final walled = await validator(
        client,
        probe: (_, _) async => const StreamProbeResult.inconclusive('HTTP 403'),
      ).validate(site('s1', 'S'));
      // Pan CDNs refuse Range probes while mpv plays the same
      // link; a resolved direct address is playable evidence.
      expect(walled.effectiveLevel, SiteHealthLevel.playable);
      final timedOut = await validator(
        client,
        probe: (_, _) async => throw TimeoutException('slow'),
      ).validate(site('s1', 'S'));
      // v0.28.49: a probe timeout is not evidence of playback.
      expect(timedOut.effectiveLevel, SiteHealthLevel.hasContent);
      expect(timedOut.stage, SiteCheckStage.probe);
    });

    test(
      'list timeout: pending at once, no retry, not removed (v0.19)',
      () async {
        final client = FakeSiteClient(
          listDelay: const Duration(seconds: 2),
          items: [
            entry('1', episodes: [direct]),
          ],
        );
        final result = await validator(
          client,
          stageTimeout: const Duration(milliseconds: 60),
        ).validate(site('s1', 'S'));
        expect(result.effectiveLevel, SiteHealthLevel.pending);
        expect(result.stage, SiteCheckStage.list);
        expect(client.listCalls, 1); // slow site judged 待测 immediately
      },
    );

    test('list 404 removes, list 403 stays pending', () async {
      final dead = await validator(
        FakeSiteClient(listError: Exception('站点返回 HTTP 404')),
      ).validate(site('s1', 'S'));
      expect(dead.effectiveLevel, SiteHealthLevel.noResource);
      final walled = await validator(
        FakeSiteClient(listError: Exception('站点返回 HTTP 403')),
      ).validate(site('s1', 'S'));
      expect(walled.effectiveLevel, SiteHealthLevel.pending);
    });

    test('transient list failure then success: playable', () async {
      final client = FakeSiteClient(
        items: [
          entry('1', episodes: [direct]),
        ],
        listFailuresBeforeSuccess: 1,
      );
      final result = await validator(client).validate(site('s1', 'S'));
      expect(result.effectiveLevel, SiteHealthLevel.playable);
    });

    test('sampling rescues: first entry empty, later entry plays', () async {
      final client = FakeSiteClient(
        items: [
          entry('1'), // detail has no episodes
          entry('2', episodes: [direct]),
        ],
        detailEntry: entry('1'),
      );
      final result = await validator(client).validate(site('s1', 'S'));
      expect(result.effectiveLevel, SiteHealthLevel.playable);
    });

    test('quick depth home-only: hasContent, never probes (v0.28.40)', () async {
      var probes = 0;
      final client = FakeSiteClient(
        items: [
          entry('1', episodes: [direct]),
        ],
      );
      final result = await validator(
        client,
        probe: (_, _) async {
          probes++;
          return const StreamProbeResult.alive();
        },
      ).validate(site('s1', 'S'), depth: SiteCheckDepth.quick);
      expect(result.effectiveLevel, SiteHealthLevel.hasContent);
      expect(probes, 0);
    });

    test('jar switch off client: pending, no execution', () async {
      final v = SiteContentValidator(
        clientFor: (_) => throw Exception('Spider jar 支持已在设置关闭'),
        resolveEpisode: (_, _, ep) async => ep,
        probeStream: (_, _) async => const StreamProbeResult.alive(),
      );
      final result = await v.validate(jarSite);
      expect(result.effectiveLevel, SiteHealthLevel.pending);
    });
  });

  group('classifyStreamResponse', () {
    test('m3u8 with segments alive; empty/html playlist dead', () {
      expect(
        classifyStreamResponse(
          url: 'https://c.example/a.m3u8',
          statusCode: 200,
          contentType: 'application/vnd.apple.mpegurl',
          headText: '#EXTM3U\n#EXTINF:6,\nseg1.ts\n',
          byteCount: 30,
        ).isAlive,
        isTrue,
      );
      expect(
        classifyStreamResponse(
          url: 'https://c.example/a.m3u8',
          statusCode: 200,
          headText: '#EXTM3U\n#EXT-X-ENDLIST\n',
          byteCount: 20,
        ).isDead,
        isTrue,
      );
      expect(
        classifyStreamResponse(
          url: 'https://c.example/a.m3u8',
          statusCode: 200,
          contentType: 'text/html',
          headText: '<html>gone</html>',
          byteCount: 17,
        ).isDead,
        isTrue,
      );
    });

    test('mp4 range 206 alive; 404 dead; 403/5xx inconclusive', () {
      expect(
        classifyStreamResponse(
          url: 'https://c.example/a.mp4',
          statusCode: 206,
          contentType: 'video/mp4',
          byteCount: 65536,
        ).isAlive,
        isTrue,
      );
      expect(
        classifyStreamResponse(
          url: 'https://c.example/a.mp4',
          statusCode: 404,
        ).isDead,
        isTrue,
      );
      expect(
        classifyStreamResponse(
          url: 'https://c.example/a.mp4',
          statusCode: 403,
        ).verdict,
        StreamProbeVerdict.inconclusive,
      );
      expect(
        classifyStreamResponse(
          url: 'https://c.example/a.mp4',
          statusCode: 502,
        ).verdict,
        StreamProbeVerdict.inconclusive,
      );
      expect(
        classifyStreamResponse(
          url: 'https://c.example/a.mp4',
          statusCode: 200,
          contentType: 'video/mp4',
          byteCount: 0,
        ).isDead,
        isTrue,
      );
    });
  });

  group('graded verdicts: cache, sorting, records', () {
    test('legacy cache JSON loads with inferred levels', () async {
      final raw = jsonEncode({
        'a': {'s': 'ok', 'ms': 120, 'at': now.millisecondsSinceEpoch},
        'b': {'s': 'fail', 'r': 'HTTP 404', 'at': now.millisecondsSinceEpoch},
      });
      final service = SiteHealthService(
        probe: (_, depth, onStage) async => playableVerdict(),
        now: () => now,
        loadRaw: () async => raw,
        saveRaw: (_) async {},
      );
      await service.load();
      // Old ok only proved home content: hasContent, not playable.
      expect(
        service.healthOf(site('a', 'A')).effectiveLevel,
        SiteHealthLevel.hasContent,
      );
      expect(
        service.healthOf(site('b', 'B')).effectiveLevel,
        SiteHealthLevel.noResource,
      );
      service.dispose();
    });

    test('level/stage/depth round-trip through cache JSON', () {
      final health = SiteHealth(
        status: SiteHealthStatus.fail,
        level: SiteHealthLevel.noResource,
        stage: SiteCheckStage.probe,
        depth: SiteCheckDepth.deep,
        reason: '播放地址 HTTP 404',
        checkedAt: now,
      );
      final back = SiteHealth.fromJson(health.toJson());
      expect(back.effectiveLevel, SiteHealthLevel.noResource);
      expect(back.stage, SiteCheckStage.probe);
      expect(back.depth, SiteCheckDepth.deep);
    });

    test('quick verdict does not satisfy deep; deep satisfies quick', () async {
      final depths = <SiteCheckDepth>[];
      final service = SiteHealthService(
        probe: (_, depth, onStage) async {
          depths.add(depth);
          return SiteHealth(
            status: depth == SiteCheckDepth.deep
                ? SiteHealthStatus.ok
                : SiteHealthStatus.partial,
            level: depth == SiteCheckDepth.deep
                ? SiteHealthLevel.playable
                : SiteHealthLevel.hasContent,
            depth: depth,
            checkedAt: DateTime.now(),
          );
        },
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      final s = site('a', 'A');
      await service.check(s, depth: SiteCheckDepth.quick);
      await service.check(s, depth: SiteCheckDepth.quick);
      await service.check(s); // deep upgrade despite fresh quick
      await service.check(s, depth: SiteCheckDepth.quick);
      expect(depths, [SiteCheckDepth.quick, SiteCheckDepth.deep]);
      service.dispose();
    });

    test('deep checkAll two-phase: quick phase capped by plan', () async {
      var inFlight = 0, maxInFlight = 0;
      final service = SiteHealthService(
        probe: (_, depth, onStage) async {
          inFlight++;
          maxInFlight = maxInFlight < inFlight ? inFlight : maxInFlight;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          inFlight--;
          return playableVerdict();
        },
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      await service.checkAll([for (var i = 0; i < 9; i++) site('s$i', 'S$i')]);
      // v0.19: no override infers 均衡 from the legacy defaults
      // (deep 3 → quick 6); playable quick verdicts are final.
      expect(maxInFlight, 6);
      service.dispose();
    });

    test('recordResult: home ok is hasContent; ambiguous fail pending', () {
      final service = SiteHealthService(
        probe: (_, depth, onStage) async => playableVerdict(),
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      final s = site('a', 'A');
      service.recordResult(s, ok: true, latencyMs: 90);
      expect(service.healthOf(s).effectiveLevel, SiteHealthLevel.hasContent);
      service.recordResult(s, ok: false, reason: '站点返回 HTTP 403');
      expect(service.healthOf(s).effectiveLevel, SiteHealthLevel.pending);
      service.recordResult(s, ok: false, reason: '站点返回 HTTP 404');
      expect(service.healthOf(s).effectiveLevel, SiteHealthLevel.noResource);
      service.dispose();
    });

    test('sort/fallback order: playable > hasContent > pending > removed', () {
      final sites = [
        site('dead', 'Dead'),
        site('pending', 'Pending'),
        site('content', 'Content'),
        site('playable', 'Playable'),
      ];
      final health = {
        'dead': fail(now),
        'content': hasContent(50, now),
        'playable': ok(900, now),
      };
      SiteHealth lookup(VodSite s) => health[s.key] ?? SiteHealth.unknown;
      final sorted = sortSitesByHealth(
        sites,
        favoriteKeys: const {},
        healthOf: lookup,
        now: now,
      );
      expect(sorted.map((s) => s.key), [
        'playable',
        'content',
        'pending',
        'dead',
      ]);
      final picks = fallbackCandidates(
        sites,
        excludeKeys: const {},
        healthOf: lookup,
        now: now,
        limit: 4,
      );
      expect(picks.map((s) => s.key), ['playable', 'content']);
    });

    test('onlyPlayable keeps playable, not hasContent', () {
      final groups = groupSitesForPicker(
        [site('p', 'P'), site('c', 'C')],
        favoriteKeys: const {},
        healthOf: (s) => s.key == 'p' ? ok(10, now) : hasContent(10, now),
        now: now,
        onlyPlayable: true,
      );
      expect(groups.available.map((s) => s.key), ['p']);
    });

    test('filteredSiteRecords carry stage for diagnostics', () {
      final dead = SiteHealth(
        status: SiteHealthStatus.fail,
        level: SiteHealthLevel.noResource,
        stage: SiteCheckStage.probe,
        depth: SiteCheckDepth.deep,
        reason: '播放地址 HTTP 404',
        checkedAt: now,
      );
      final records = filteredSiteRecords(
        [site('a', '甲站'), site('b', '乙站')],
        healthOf: (s) => s.key == 'a' ? dead : ok(10, now),
        now: now,
      );
      expect(records.length, 1);
      expect(records.single.name, '甲站');
      expect(records.single.stage, 'probe');
      expect(records.single.diagnosticReason, contains('stage=probe'));
      expect(records.single.diagnosticReason, contains('播放地址 HTTP 404'));
    });

    test('sampleLiveEntries: cap 20, group round-robin, live http only', () {
      MediaEntry live(String id, String group) => MediaEntry(
        id: id,
        title: id,
        url: 'https://live.example/$id.m3u8',
        kind: MediaKind.live,
        group: group,
      );
      final entries = [
        for (var i = 0; i < 30; i++) live('a$i', 'A'),
        for (var i = 0; i < 30; i++) live('b$i', 'B'),
        const MediaEntry(id: 'v', title: 'vod', url: 'https://x.example/v'),
      ];
      final sample = sampleLiveEntries(entries);
      expect(sample.length, 20);
      expect(sample.where((e) => e.group == 'A').length, 10);
      expect(sample.where((e) => e.group == 'B').length, 10);
      expect(sample.first.id, 'a0');
      expect(sample[1].id, 'b0');
    });
  });

  group('picker widgets', () {
    // v0.22: spider calls carry a Dart-side timeout timer; mock
    // the native channel so jar loads resolve immediately instead
    // of leaving a 135s timer pending at test teardown.
    setUp(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('mochiplay/spider_jar'),
            (call) async => switch (call.method) {
              'ensureJar' => {
                'ok': true,
                'path': '/data/spider_jars/demo.jar',
                'md5Actual': '',
                'cached': true,
              },
              'call' => {'ok': true, 'result': '{}'},
              'proxyInfo' => {'url': '', 'port': 0},
              _ => {'ok': true},
            },
          );
    });
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('mochiplay/spider_jar'),
            null,
          );
    });

    Future<AppState> seedState({
      Map<String, dynamic> settings = const {},
    }) async {
      final sites = [
        site('m1', '采集站甲'),
        site('m2', '采集站乙', api: 'https://b.example/api.php/provide/vod/'),
        jarSite,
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
        'settings_v1': jsonEncode({'currentSiteKey': 'm1', ...settings}),
      });
      final state = AppState(await Store.open());
      await state.init();
      return state;
    }

    Future<void> pumpVod(WidgetTester tester, AppState state) async {
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            home: Scaffold(body: VodTab(onGoSources: () {})),
          ),
        ),
      );
      // Let the (failing, mocked-HTTP) site loads + auto-fallback run.
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    testWidgets('no unlock banner; jar site listed directly (v0.21)', (
      tester,
    ) async {
      // Seeded settings carry no spider fields: the v0.21
      // migration defaults jar/JS support ON.
      final state = await seedState();
      expect(state.settings.spiderJarEnabled, isTrue);
      expect(state.settings.spiderJsEnabled, isTrue);
      await pumpVod(tester, state);
      expect(find.textContaining('解锁'), findsNothing);
      expect(find.textContaining('开启 jar 支持'), findsNothing);

      await tester.tap(find.textContaining('个可用').first);
      // Jar current-site load keeps a spinner alive behind the
      // sheet; pump fixed slices instead of pumpAndSettle.
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(find.text('选择点播站点'), findsOneWidget);
      // Jar site is a plain available row (also the current
      // site in the header behind the sheet): no shielded
      // section, no approval state.
      expect(find.text('秒播 jar站'), findsWidgets);
      expect(find.textContaining('已屏蔽'), findsNothing);
      expect(find.textContaining('授权'), findsNothing);
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
    });

    testWidgets('tapping jar site selects it with no confirmation', (
      tester,
    ) async {
      final state = await seedState();
      await pumpVod(tester, state);
      // Auto-switch notice: m1 failed, switched to m2, both failed.
      expect(find.textContaining('已切换到'), findsWidgets);

      await tester.tap(find.textContaining('个可用').first);
      // Jar current-site load keeps a spinner alive behind the
      // sheet; pump fixed slices instead of pumpAndSettle.
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(find.text('秒播 jar站'), findsWidgets);

      await tester.tap(find.text('秒播 jar站').last);
      // Jar load (mocked HTTP) + fallback keep a spinner alive;
      // pump fixed slices instead of pumpAndSettle.
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      // No risk/approval dialog ever appeared; site is selected.
      expect(find.textContaining('授权'), findsNothing);
      expect(find.textContaining('风险'), findsNothing);
      expect(state.settings.currentSiteKey, 'jar1');
      // Drain snackbar / persist-debounce timers (and the v0.22
      // 135s spider ensureJar timeout timer).
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
    });

    testWidgets('master switch off: jar shielded, tap hints, no banner', (
      tester,
    ) async {
      final state = await seedState(
        settings: {'spiderJarEnabled': false, 'spiderDefaultOnV21': true},
      );
      expect(state.settings.spiderJarEnabled, isFalse);
      await pumpVod(tester, state);
      // Even with the switch off there is no unlock banner.
      expect(find.textContaining('解锁'), findsNothing);

      await tester.tap(find.text('采集站乙').first);
      await tester.pumpAndSettle();
      expect(find.text('选择点播站点'), findsOneWidget);
      expect(find.textContaining('已屏蔽 1'), findsWidgets);
      expect(find.text('秒播 jar站'), findsNothing);

      await tester.enterText(find.byType(TextField), '秒播');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(find.text('秒播 jar站'), findsOneWidget);

      await tester.tap(find.text('秒播 jar站'));
      await tester.pumpAndSettle();
      // No confirmation dialog and no silent re-enable: a hint
      // points at the settings switch, selection unchanged.
      expect(find.textContaining('已在设置关闭'), findsWidgets);
      expect(state.settings.spiderJarEnabled, isFalse);
      expect(state.settings.currentSiteKey, isNot('jar1'));
      await tester.pump(const Duration(seconds: 5));
    });
  });
}

/// Fake SiteClient for validator tests: canned list/categories/
/// detail, optional errors, delays and fail-then-succeed lists.
class FakeSiteClient extends SiteClient {
  FakeSiteClient({
    this.items = const [],
    this.cats = const [],
    this.detailEntry,
    this.listError,
    this.listDelay = Duration.zero,
    this.listFailuresBeforeSuccess = 0,
  });

  final List<MediaEntry> items;
  final List<MacCmsCategory> cats;
  final MediaEntry? detailEntry;
  final Object? listError;
  final Duration listDelay;
  int listFailuresBeforeSuccess;
  int listCalls = 0;

  @override
  Future<List<MacCmsCategory>> categories() async => cats;

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) async {
    listCalls++;
    if (listDelay > Duration.zero) await Future<void>.delayed(listDelay);
    if (listFailuresBeforeSuccess > 0) {
      listFailuresBeforeSuccess--;
      throw Exception('站点返回 HTTP 502');
    }
    if (listError != null) throw listError!;
    return MacCmsPage(items: items, page: 1, pageCount: 1);
  }

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) => list(page: page);

  @override
  Future<MediaEntry> detail(MediaEntry entry) async => detailEntry ?? entry;
}
