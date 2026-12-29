import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/maccms.dart';
import 'package:mochiplay/services/pan_host_client.dart';

class _FakeInner extends SiteClient {
  @override
  Future<List<MacCmsCategory>> categories() async => const [
    MacCmsCategory('quark', '夸克'),
    MacCmsCategory('a123', '123'),
    MacCmsCategory('xl', '迅雷'),
    MacCmsCategory('yd', '移动'),
    MacCmsCategory('ty', '天翼'),
  ];
  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) async => MacCmsPage(
    items: [
      MediaEntry(
        id: 'inner:$typeId',
        title: 'inner $typeId',
        url: '',
        siteKey: 'mypan',
      ),
    ],
    page: page,
    pageCount: 1,
  );
  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) async =>
      const MacCmsPage(items: [], page: 1, pageCount: 1);
  @override
  Future<MediaEntry> detail(MediaEntry entry) async => entry;
}

void main() {
  const site = VodSite(
    key: 'mypan',
    name: '🐮我的 | 网盘🐮',
    api: 'csp_MyPanGuard',
    type: 3,
  );

  test('MyPan site + category recognition', () {
    expect(isMyPanSite(site), isTrue);
    expect(
      isMyPanSite(
        const VodSite(key: 'x', name: '虎斑', api: 'csp_XGuard', type: 3),
      ),
      isFalse,
    );
    expect(hostPanKindForCategoryName('123'), CloudKind.pan123);
    expect(hostPanKindForCategoryName('迅雷'), CloudKind.xunlei);
    expect(hostPanKindForCategoryName('移动'), CloudKind.mobile139);
    expect(hostPanKindForCategoryName('夸克'), isNull);
    expect(hostPanKindForCategoryName('天翼'), isNull);
  });

  test(
    'categories return host tabs immediately, spider lines merge async',
    () async {
      // v0.28.32 entry-race fix: categories() never waits on
      // the spider (vod_tab caps at 3s, jar can take 8s+).
      MyPanHostClient.clearSpiderCategoryCacheForTest();
      final client = MyPanHostClient(site, _FakeInner(), accounts: () => []);
      final first = await client.categories();
      expect(first.map((c) => c.id).toList(), [
        'hostpan:pan123',
        'hostpan:xunlei',
        'hostpan:mobile139',
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final merged = await client.categories();
      expect(merged.map((c) => c.id).toList(), [
        'quark',
        'hostpan:pan123',
        'hostpan:xunlei',
        'hostpan:mobile139',
        'ty',
      ]);
    },
  );

  test('non-host category delegates to spider', () async {
    final client = MyPanHostClient(site, _FakeInner(), accounts: () => []);
    final page = await client.list(typeId: 'quark');
    expect(page.items.single.id, 'inner:quark');
  });

  test(
    'host line without login gives login guidance, not spider error',
    () async {
      final client = MyPanHostClient(site, _FakeInner(), accounts: () => []);
      expect(
        () => client.list(typeId: 'hostpan:pan123'),
        throwsA(predicate((e) => e.toString().contains('还没有登录123'))),
      );
    },
  );

  test('hostpan episode url round-trips file identity', () {
    const file = CloudFile(
      id: '42',
      name: '电影.mkv',
      isDirectory: false,
      size: 1234,
      pickCode: 'etag|s3',
    );
    final url = hostPanEpisodeUrl(CloudKind.pan123, file);
    final parsed = parseHostPanEpisodeUrl(url);
    expect(parsed?.kind, CloudKind.pan123);
    expect(parsed?.file.id, '42');
    expect(parsed?.file.name, '电影.mkv');
    expect(parsed?.file.size, 1234);
    expect(parsed?.file.pickCode, 'etag|s3');
    expect(parseHostPanEpisodeUrl('https://example.com/a.mp4'), isNull);
  });
}
