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

  test('checkAll (manual speed test) never executes crash suspect',
      () async {
    final probed = <String>[];
    final service = SiteHealthService(
      probe: (s, depth, onStage) async {
        probed.add(s.key);
        return const SiteHealth(
          status: SiteHealthStatus.ok,
          level: SiteHealthLevel.hasContent,
          depth: SiteCheckDepth.quick,
        );
      },
      loadRaw: () async => null,
      saveRaw: (_) async {},
    );
    await service.checkAll(
      [suspect, normal],
      force: true,
      depth: SiteCheckDepth.quick,
      dnsWarmup: false,
    );
    expect(probed, ['ok']);
    service.dispose();
  });
}
