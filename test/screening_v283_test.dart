import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/site_health.dart';

void main() {
  group('screening code-exec lane', () {
    test('jar/drpy sites are code-exec, maccms is not', () {
      const jar = VodSite(
        key: 'k1',
        name: '韩剧秒播',
        api: 'csp_WexAiHanXiaoQuanGuard',
        type: 3,
        jarUrl: 'https://example.com/spider.jar',
      );
      const cms = VodSite(
        key: 'k2',
        name: '采集站',
        api: 'https://example.com/api.php/provide/vod/',
        type: 1,
      );
      expect(isCodeExecSite(jar), isTrue);
      expect(isCodeExecSite(cms), isFalse);
    });

    test('busy/queue verdicts bucket as 排队未测， not 其他', () {
      final health = SiteHealth(
        status: SiteHealthStatus.partial,
        level: SiteHealthLevel.pending,
        reason: 'spider jar 正忙（其它站点执行中），请稍后再试',
        checkedAt: DateTime(2026, 12, 28),
      );
      expect(classifyScreeningFailure(health), ScreeningFailureCategory.busy);
      expect(ScreeningFailureCategory.busy.label, '排队未测');
    });

    test('playback success records playable verdict', () async {
      final service = SiteHealthService(
        probe: (site, depth, onStage) async => SiteHealth.unknown,
        loadRaw: () async => null,
        saveRaw: (_) async {},
      );
      const jar = VodSite(
        key: 'k1',
        name: '文才秒播',
        api: 'csp_WenCaiGuard',
        type: 3,
        jarUrl: 'https://example.com/spider.jar',
      );
      service.recordPlaybackSuccess(jar);
      final health = service.healthOf(jar);
      expect(health.effectiveLevel, SiteHealthLevel.playable);
      expect(health.successCount, 1);
      expect(isScreeningFailure(health), isFalse);
    });
  });
}
