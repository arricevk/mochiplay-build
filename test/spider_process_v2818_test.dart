import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/maccms.dart';
import 'package:mochiplay/services/site_health.dart';

// v0.28.18 spider process isolation + screening hardening:
// code-exec sites stop at home level in quick, deep verification
// of code sites is explicit opt-in, code lane is serial.

VodSite jarSite(String key) => VodSite(
  key: key,
  name: 'jar站$key',
  api: 'csp_Test',
  type: 3,
  sourceId: 'src1',
  jarUrl: 'https://jar.example/spider.jar',
  jarMd5: 'abc123',
);

class CountingClient extends SiteClient {
  CountingClient(this.items);
  final List<MediaEntry> items;
  int listCalls = 0;
  int detailCalls = 0;

  @override
  Future<List<MacCmsCategory>> categories() async => const [];

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) async {
    listCalls++;
    return MacCmsPage(items: items, page: 1, pageCount: 1);
  }

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) =>
      list(page: page);

  @override
  Future<MediaEntry> detail(MediaEntry entry) async {
    detailCalls++;
    return entry;
  }
}

MediaEntry entry(String id) => MediaEntry(
  id: id,
  title: '片$id',
  url: 'https://site.example/$id',
  episodes: [Episode(name: '第1集', url: 'https://cdn.example/$id.m3u8')],
);

SiteContentValidator validatorFor(CountingClient client) =>
    SiteContentValidator(
      clientFor: (_) => client,
      resolveEpisode: (_, _, ep) async => ep,
      probeStream: (_, _) async => const StreamProbeResult.alive(),
    );

void main() {
  test('quick code site: home only, no detail sampling', () async {
    final client = CountingClient([entry('1'), entry('2')]);
    final result = await validatorFor(
      client,
    ).validate(jarSite('j1'), depth: SiteCheckDepth.quick);
    expect(result.effectiveLevel, SiteHealthLevel.hasContent);
    expect(client.listCalls, 1);
    expect(client.detailCalls, 0);
  });

  test('deep code site still walks detail chain when asked', () async {
    final client = CountingClient([entry('1')]);
    final result = await validatorFor(
      client,
    ).validate(jarSite('j1'), depth: SiteCheckDepth.deep);
    expect(result.effectiveLevel, SiteHealthLevel.playable);
  });

  test('checkAll deep: code sites not deep-verified by default', () async {
    final depths = <SiteCheckDepth>[];
    final service = SiteHealthService(
      probe: (site, depth, onStage) async {
        depths.add(depth);
        return SiteHealth(
          status: SiteHealthStatus.partial,
          level: SiteHealthLevel.hasContent,
          stage: SiteCheckStage.list,
          depth: depth,
          checkedAt: DateTime.now(),
        );
      },
      loadRaw: () async => null,
      saveRaw: (_) async {},
    );
    await service.checkAll([jarSite('j1'), jarSite('j2')], force: true);
    expect(depths, everyElement(SiteCheckDepth.quick));
    service.dispose();
  });

  test('checkAll deepCodeSites: explicit opt-in deep-verifies', () async {
    final depths = <SiteCheckDepth>[];
    final service = SiteHealthService(
      probe: (site, depth, onStage) async {
        depths.add(depth);
        return SiteHealth(
          status: depth == SiteCheckDepth.deep
              ? SiteHealthStatus.ok
              : SiteHealthStatus.partial,
          level: depth == SiteCheckDepth.deep
              ? SiteHealthLevel.playable
              : SiteHealthLevel.hasContent,
          stage: SiteCheckStage.list,
          depth: depth,
          checkedAt: DateTime.now(),
        );
      },
      loadRaw: () async => null,
      saveRaw: (_) async {},
    );
    await service.checkAll(
      [jarSite('j1')],
      force: true,
      deepCodeSites: true,
    );
    expect(depths, contains(SiteCheckDepth.deep));
    service.dispose();
  });

  test('code lane runs serially (workers 1)', () async {
    var inFlight = 0;
    var maxInFlight = 0;
    final service = SiteHealthService(
      probe: (site, depth, onStage) async {
        inFlight++;
        if (inFlight > maxInFlight) maxInFlight = inFlight;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        inFlight--;
        return SiteHealth(
          status: SiteHealthStatus.partial,
          level: SiteHealthLevel.hasContent,
          stage: SiteCheckStage.list,
          depth: depth,
          checkedAt: DateTime.now(),
        );
      },
      loadRaw: () async => null,
      saveRaw: (_) async {},
    );
    await service.checkAll(
      [for (var i = 0; i < 4; i++) jarSite('j$i')],
      force: true,
      depth: SiteCheckDepth.quick,
      concurrencyOverride: 12,
    );
    expect(maxInFlight, 1);
    service.dispose();
  });

  test('v0.28.19 timeout circuit: code site not retried', () async {
    var probes = 0;
    final service = SiteHealthService(
      probe: (site, depth, onStage) async {
        probes++;
        return SiteHealth(
          status: SiteHealthStatus.partial,
          level: SiteHealthLevel.pending,
          stage: SiteCheckStage.list,
          depth: depth,
          reason: '检测超时（30s），未判定',
          checkedAt: DateTime.now(),
        );
      },
      loadRaw: () async => null,
      saveRaw: (_) async {},
    );
    await service.check(jarSite('j1'), force: true);
    await service.check(jarSite('j1'), force: true);
    expect(probes, 1);
    service.dispose();
  });
}
