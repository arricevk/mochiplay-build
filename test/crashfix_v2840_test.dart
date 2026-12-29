import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/site_health.dart';

void main() {
  const suspect = VodSite(
    key: 'AiNewGuanYing',
    name: '观影',
    api: 'csp_AiNewGuanYingGuard',
    type: 3,
    sourceId: 'src',
  );
  const normal = VodSite(
    key: 'ok',
    name: '正常站',
    api: 'csp_AiNewWoggGuard',
    type: 3,
    sourceId: 'src',
  );

  test('known SIGSEGV suspect identified by api', () {
    expect(isKnownCrashSuspectSite(suspect), isTrue);
    expect(isKnownCrashSuspectSite(normal), isFalse);
  });

  test('suspect excluded from fallback and pending retest', () {
    final now = DateTime(2026, 12, 29);
    SiteHealth unknown(VodSite s) => const SiteHealth();
    expect(
      fallbackCandidates(
        [suspect, normal],
        excludeKeys: const {},
        healthOf: unknown,
        now: now,
      ).map((s) => s.key),
      isNot(contains('AiNewGuanYing')),
    );
    expect(
      incrementalRetestTargets(
        [suspect, normal],
        healthOf: unknown,
        now: now,
      ).map((s) => s.key),
      isNot(contains('AiNewGuanYing')),
    );
  });
}
