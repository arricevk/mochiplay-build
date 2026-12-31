import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/maccms.dart';
import 'package:mochiplay/services/site_health.dart';

SiteHealth _h(
  SiteHealthLevel level, {
  SiteCheckDepth? depth,
  required DateTime at,
}) => SiteHealth(
  status: SiteHealthStatus.partial,
  level: level,
  depth: depth,
  checkedAt: at,
);

class _Client extends SiteClient {
  _Client(this.onList);
  final void Function() onList;
  @override
  Future<List<MacCmsCategory>> categories() async => const [];
  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) async {
    onList();
    return MacCmsPage(
      items: [
        MediaEntry(
          id: '1',
          title: '片一',
          url: '',
          episodes: [Episode(name: '第1集', url: 'https://cdn.example.com/a.m3u8')],
        ),
      ],
      page: 1,
      pageCount: 1,
    );
  }

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) async =>
      const MacCmsPage(items: [], page: 1, pageCount: 1);
  @override
  Future<MediaEntry> detail(MediaEntry entry) async => entry;
}

VodSite _site() => VodSite(
  key: 'k1',
  name: '站一',
  api: 'https://k1.example/api',
  type: 1,
  searchable: true,
);

void main() {
  final now = DateTime(2026, 12, 31, 13);

  group('screeningNeedsCheck v0.28.49', () {
    test('hasContent never deep-verified queues for 验播', () {
      expect(
        screeningNeedsCheck(
          _h(SiteHealthLevel.hasContent, depth: SiteCheckDepth.quick, at: now),
          now,
        ),
        isTrue,
      );
      expect(
        screeningNeedsCheck(_h(SiteHealthLevel.hasContent, at: now), now),
        isTrue,
      );
    });
    test('deep-verified hasContent fresh is reused, stale rechecks', () {
      expect(
        screeningNeedsCheck(
          _h(SiteHealthLevel.hasContent, depth: SiteCheckDepth.deep, at: now),
          now,
        ),
        isFalse,
      );
      expect(
        screeningNeedsCheck(
          _h(
            SiteHealthLevel.hasContent,
            depth: SiteCheckDepth.deep,
            at: now.subtract(const Duration(hours: 25)),
          ),
          now,
        ),
        isTrue,
      );
    });
    test('playable fresh reused, 7d stale rechecks; noResource kept', () {
      expect(
        screeningNeedsCheck(_h(SiteHealthLevel.playable, at: now), now),
        isFalse,
      );
      expect(
        screeningNeedsCheck(
          _h(
            SiteHealthLevel.playable,
            at: now.subtract(const Duration(days: 8)),
          ),
          now,
        ),
        isTrue,
      );
      expect(
        screeningNeedsCheck(
          _h(
            SiteHealthLevel.noResource,
            at: now.subtract(const Duration(days: 30)),
          ),
          now,
        ),
        isFalse,
      );
      expect(
        screeningNeedsCheck(
          _h(SiteHealthLevel.noResource, at: now),
          now,
          force: true,
        ),
        isTrue,
      );
    });
  });

  group('validator v0.28.49', () {
    test('deep reuses quick home entries, no second list call', () async {
      var lists = 0;
      final v = SiteContentValidator(
        clientFor: (_) => _Client(() => lists++),
        resolveEpisode: (site, entry, ep) async => ep,
        probeStream: (url, headers) async =>
            const StreamProbeResult.alive(statusCode: 200),
      );
      final quick = await v.validate(_site(), depth: SiteCheckDepth.quick);
      expect(quick.effectiveLevel, SiteHealthLevel.hasContent);
      final deep = await v.validate(_site(), depth: SiteCheckDepth.deep);
      expect(deep.effectiveLevel, SiteHealthLevel.playable);
      expect(lists, 1);
    });

    test('probe timeout is not playable; 403 anti-hotlink is', () async {
      SiteContentValidator make(StreamProbeResult r) => SiteContentValidator(
        clientFor: (_) => _Client(() {}),
        resolveEpisode: (site, entry, ep) async => ep,
        probeStream: (url, headers) async => r,
      );
      final timeout = await make(
        const StreamProbeResult.inconclusive('播放地址探活超时，未验播'),
      ).validate(_site(), depth: SiteCheckDepth.deep);
      expect(timeout.effectiveLevel, SiteHealthLevel.hasContent);
      final forbidden = await make(
        const StreamProbeResult.inconclusive(
          '播放地址 HTTP 403（可能防盗链，未判定）',
          statusCode: 403,
        ),
      ).validate(_site(), depth: SiteCheckDepth.deep);
      expect(forbidden.effectiveLevel, SiteHealthLevel.playable);
    });
  });
}
