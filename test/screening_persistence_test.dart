import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/site_health.dart';

VodSite site({String api = 'https://a.example.com/api.php', String ext = ''}) =>
    VodSite(
      key: 'src1|k1',
      name: '站A',
      api: api,
      type: 1,
      sourceId: 'src1',
      ext: ext,
    );

SiteHealthService service({
  required Future<String?> Function() load,
  required Future<void> Function(String) save,
  DateTime Function()? now,
}) => SiteHealthService(
  probe: (s, d, onStage) async => SiteHealth(
    status: SiteHealthStatus.ok,
    level: SiteHealthLevel.playable,
    depth: d,
    checkedAt: DateTime.now(),
  ),
  loadRaw: load,
  saveRaw: save,
  now: now,
);

void main() {
  group('v0.16 screening persistence', () {
    test('fingerprint stable for same content, changes with api/ext', () {
      expect(site().fingerprint, site().fingerprint);
      expect(
        site().fingerprint,
        isNot(site(api: 'https://b.example.com/').fingerprint),
      );
      expect(site().fingerprint, isNot(site(ext: 'x').fingerprint));
    });

    test('verdict survives restart far past old 6h TTL', () async {
      String? stored;
      final first = service(
        load: () async => stored,
        save: (r) async => stored = r,
      );
      first.recordResult(
        site(),
        ok: false,
        level: SiteHealthLevel.noResource,
        reason: '首页无条目',
      );
      await first.flushPersistence();
      expect(stored, isNotNull);
      expect(stored, contains(site().fingerprint));

      // "Restart" 30 days later: removal must still apply.
      final later = DateTime.now().add(const Duration(days: 30));
      final second = service(
        load: () async => stored,
        save: (r) async => stored = r,
        now: () => later,
      );
      await second.load();
      final health = second.healthOf(site());
      expect(health.isNoResource, isTrue);
      expect(health.isFresh(later, second.ttl), isTrue);
      expect(
        siteHealthTier(health, later, second.ttl),
        SiteHealthLevel.noResource.index,
      );
    });

    test('changed site content invalidates old verdict (待测)', () async {
      String? stored;
      final svc = service(
        load: () async => stored,
        save: (r) async => stored = r,
      );
      svc.recordResult(site(), ok: false, level: SiteHealthLevel.noResource);
      await svc.flushPersistence();
      final restarted = service(
        load: () async => stored,
        save: (r) async => stored = r,
      );
      await restarted.load();
      // Source updated: same key, new api -> new fingerprint -> pending.
      final changed = restarted.healthOf(site(api: 'https://new.example.com/'));
      expect(changed.effectiveLevel, SiteHealthLevel.pending);
      expect(changed.isNoResource, isFalse);
    });

    test('legacy verdict keyed by site key still honoured', () async {
      final legacy = jsonEncode({
        site().key: SiteHealth(
          status: SiteHealthStatus.fail,
          level: SiteHealthLevel.noResource,
          checkedAt: DateTime.now().subtract(const Duration(days: 2)),
        ).toJson(),
      });
      final svc = service(load: () async => legacy, save: (_) async {});
      await svc.load();
      expect(svc.healthOf(site()).isNoResource, isTrue);
    });

    test('manual restore persists and reads pending until re-screen', () async {
      String? stored;
      final svc = service(
        load: () async => stored,
        save: (r) async => stored = r,
      );
      svc.recordResult(site(), ok: false, level: SiteHealthLevel.noResource);
      svc.restore(site());
      await svc.flushPersistence();

      final restarted = service(
        load: () async => stored,
        save: (r) async => stored = r,
      );
      await restarted.load();
      final health = restarted.healthOf(site());
      expect(health.restored, isTrue);
      expect(health.effectiveLevel, SiteHealthLevel.pending);
      expect(
        siteHealthTier(health, DateTime.now(), restarted.ttl),
        SiteHealthLevel.pending.index,
      );
      expect(
        filteredSiteRecords(
          [site()],
          healthOf: restarted.healthOf,
          now: DateTime.now(),
        ),
        isEmpty,
      );
    });

    test('export/import verdicts roundtrip', () async {
      final svc = service(load: () async => null, save: (_) async {});
      svc.recordResult(site(), ok: true, latencyMs: 42);
      final exported = svc.exportVerdicts();
      final other = service(load: () async => null, save: (_) async {});
      other.importVerdicts(exported);
      expect(other.healthOf(site()).effectiveLevel, SiteHealthLevel.hasContent);
      expect(other.healthOf(site()).latencyMs, 42);
    });

    test('screening record json roundtrip + labels', () {
      final record = ScreeningRecord(
        sourceId: 'src1',
        at: DateTime(2026, 12, 26, 18, 5),
        playable: 10,
        hasContent: 3,
        removed: 7,
        pending: 2,
        cancelled: true,
      );
      final back = ScreeningRecord.fromJson(record.toJson());
      expect(back.playable, 10);
      expect(back.removed, 7);
      expect(back.cancelled, isTrue);
      expect(back.timeLabel, '12/26 18:05');
      expect(back.summary, contains('剔除 7'));
    });
  });
}
