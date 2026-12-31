
import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/maccms.dart';
import 'package:mochiplay/services/playback_fallback.dart';

class _Fake extends SiteClient {
  _Fake({this.items = const [], this.delay = Duration.zero, this.episodes});
  final List<MediaEntry> items;
  final Duration delay;
  final List<Episode>? episodes;
  @override
  Future<List<MacCmsCategory>> categories() async => const [];
  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) async =>
      const MacCmsPage(items: [], page: 1, pageCount: 1);
  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) async {
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    return MacCmsPage(items: items, page: 1, pageCount: 1);
  }

  @override
  Future<MediaEntry> detail(MediaEntry entry) async {
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    return entry.copyWith(episodes: episodes ?? const []);
  }
}

VodSite _site(String k) => VodSite(
  key: k,
  name: '站$k',
  api: 'https://$k.example/api',
  type: 1,
  searchable: true,
);

MediaEntry _entry(String t) => MediaEntry(id: 'id-$t', title: t, url: '');

void main() {
  group('跨源网络 v0.28.48', () {
    test('worker池：慢站不阻塞后面快站的精确命中', () async {
      final sw = Stopwatch()..start();
      final match = await searchAcrossSites(
        title: '云初令',
        episodeName: '',
        episodeIndex: 0,
        sites: [_site('slow'), _site('fast')],
        clientFactory: (s) => s.key == 'slow'
            ? _Fake(delay: const Duration(seconds: 3))
            : _Fake(
                items: [_entry('云初令')],
                episodes: const [Episode(name: '第1集', url: 'https://x/1.m3u8')],
              ),
        concurrency: 2,
        perSiteTimeout: const Duration(seconds: 5),
      );
      expect(match?.site.key, 'fast');
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
    });
    test('overallTimeout封顶总等待', () async {
      final sw = Stopwatch()..start();
      final match = await searchAcrossSites(
        title: '云初令',
        episodeName: '',
        episodeIndex: 0,
        sites: [for (var i = 0; i < 6; i++) _site('s$i')],
        clientFactory: (_) => _Fake(delay: const Duration(seconds: 10)),
        concurrency: 2,
        perSiteTimeout: const Duration(seconds: 10),
        overallTimeout: const Duration(milliseconds: 600),
      );
      expect(match, isNull);
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
    });
  });
}
