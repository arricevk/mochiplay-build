import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/services/site_health.dart';

void main() {
  siteKindTests();
  group('multi-warehouse names (v0.26)', () {
    test('urls entries keep full names', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'urls': [
            {'name': '甲仓库完整名称', 'url': 'https://a.example.com/c.json'},
            {'name': '乙仓', 'url': 'https://b.example.com/c.json'},
          ],
        }),
      );
      expect(r.warehouses.map((w) => w.name), ['甲仓库完整名称', '乙仓']);
      expect(r.warehouseUrls, [
        'https://a.example.com/c.json',
        'https://b.example.com/c.json',
      ]);
    });

    test('storeHouse and bare list keep names; unnamed falls back to host',
        () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'storeHouse': [
            {'name': '丙仓', 'url': 'https://c.example.com/c.json'},
            'https://d.example.com/c.json',
          ],
        }),
      );
      expect(r.warehouses.map((w) => w.name), ['丙仓', 'd.example.com']);
      final bare = JsonCatalogParser.parseDetailed(
        jsonEncode([
          {'name': '戊仓', 'url': 'https://e.example.com/c.json'},
          {'name': '己仓', 'url': 'https://f.example.com/c.json'},
        ]),
      );
      expect(bare.warehouses.map((w) => w.name), ['戊仓', '己仓']);
    });

    test('duplicate warehouse URLs dedupe, first name wins', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'urls': [
            {'name': '甲仓', 'url': 'https://a.example.com/c.json'},
            {'name': '甲仓副本', 'url': 'https://a.example.com/c.json'},
          ],
        }),
      );
      expect(r.warehouses, hasLength(1));
      expect(r.warehouses.single.name, '甲仓');
    });

    test('single config has no warehouses', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({'sites': []}),
      );
      expect(r.warehouses, isEmpty);
    });
  });

  group('SubscriptionSource warehouse persistence (v0.26)', () {
    const source = SubscriptionSource(
      id: 's1',
      name: '多仓',
      url: 'https://example.com/multi.json',
      warehouses: [
        WarehouseRef(name: '甲仓', url: 'https://a.example.com/c.json'),
        WarehouseRef(name: '乙仓', url: 'https://b.example.com/c.json'),
      ],
      disabledWarehouseUrls: ['https://b.example.com/c.json'],
    );

    test('json roundtrip keeps list and disabled set', () {
      final back = SubscriptionSource.fromJson(
        jsonDecode(jsonEncode(source.toJson())) as Map<String, dynamic>,
      );
      expect(back.warehouses.map((w) => w.name), ['甲仓', '乙仓']);
      expect(back.disabledWarehouseUrls, ['https://b.example.com/c.json']);
      expect(back.isMultiWarehouse, isTrue);
      expect(back.enabledWarehouses.single.name, '甲仓');
    });

    test('old record without warehouse fields loads empty', () {
      final back = SubscriptionSource.fromJson({
        'id': 'old',
        'name': '旧源',
        'url': 'https://example.com/old.json',
      });
      expect(back.warehouses, isEmpty);
      expect(back.disabledWarehouseUrls, isEmpty);
      expect(back.isMultiWarehouse, isFalse);
    });

    test('copyWith preserves selection unless replaced', () {
      final renamed = source.copyWith(itemCount: 3);
      expect(renamed.disabledWarehouseUrls, source.disabledWarehouseUrls);
      final all = source.copyWith(disabledWarehouseUrls: const []);
      expect(all.enabledWarehouses, hasLength(2));
    });
  });
}

void siteKindTests() {
  VodSite site({
    String api = '',
    int type = 3,
    String ext = '',
    String jarUrl = '',
  }) => VodSite(
    key: 'k',
    name: '站',
    api: api,
    type: type,
    ext: ext,
    jarUrl: jarUrl,
  );

  group('site kind variants (v0.26 格式不支持排查）', () {
    test('relative collect api is MacCMS, not unknown', () {
      expect(
        site(api: 'api.php/provide/vod/', type: 1).kind,
        SiteKind.maccmsJson,
      );
      expect(site(api: '/api.php/provide/vod/at/xml/', type: 0).kind,
          SiteKind.maccmsXml);
    });
    test('type3 collect-shaped api stays remote (engine speaks it)', () {
      expect(
        site(api: 'https://x.example.com/api.php/provide/vod/').kind,
        SiteKind.remote,
      );
    });
    test('base64 ext decoding to rule URL is drpy', () {
      final ext = base64Encode(
        utf8.encode('https://x.example.com/rules/a.js'),
      );
      expect(site(api: 'csp_Drpy', ext: ext).kind, SiteKind.drpy);
    });
    test('relative ext rule paths recognised', () {
      expect(site(api: 'csp_Drpy', ext: 'rules/a.js').kind,
          SiteKind.drpy);
      expect(site(api: 'csp_XPath', ext: 'rules/a.json').kind,
          SiteKind.xpath);
    });
    test('empty api and ext is unknown, csp with ext is jar', () {
      expect(site().kind, SiteKind.unknown);
      expect(site(api: 'csp_Foo', ext: 'token123').kind, SiteKind.jar);
    });
    test('relative api resolved against config base URL', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'sites': [
            {'key': 'a', 'name': '甲', 'type': 1, 'api': 'api.php/provide/vod/'},
          ],
        }),
        baseUrl: 'https://cfg.example.com/dir/config.json',
      );
      expect(r.sites.single.api,
          'https://cfg.example.com/dir/api.php/provide/vod/');
      expect(r.sites.single.kind, SiteKind.maccmsJson);
    });
  });

  group('failure subclasses (v0.26)', () {
    SiteHealth verdict(String reason) => SiteHealth(
      status: SiteHealthStatus.partial,
      level: SiteHealthLevel.pending,
      reason: reason,
      checkedAt: DateTime(2026),
    );
    test('unsupported bucket splits by cause', () {
      expect(
        classifyScreeningFailure(
          verdict('jar 站点但配置未声明 spider jar 地址，未探测'),
        ),
        ScreeningFailureCategory.jarNoPackage,
      );
      expect(
        classifyScreeningFailure(verdict('jar 支持已在设置关闭，未探测')),
        ScreeningFailureCategory.jarOff,
      );
      expect(
        classifyScreeningFailure(verdict('未知站点类型 type=2，未探测')),
        ScreeningFailureCategory.unknownType,
      );
      expect(
        classifyScreeningFailure(
          verdict('未探测到采集接口，该站点可能需要 jar 才能使用'),
        ),
        ScreeningFailureCategory.probeMiss,
      );
      expect(
        classifyScreeningFailure(verdict('响应不是预期的 JSON 数据')),
        ScreeningFailureCategory.formatError,
      );
      // jar ran and failed: execution failure, not format.
      expect(
        classifyScreeningFailure(
          verdict('jar 类 com.example.Foo 不存在'),
        ),
        ScreeningFailureCategory.other,
      );
    });
  });
}
