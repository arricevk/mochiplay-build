import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/services/playback_fallback.dart';
import 'package:mochiplay/services/site_health.dart';

VodSite _site(
  String key, {
  int changeable = 1,
  bool searchable = true,
  bool quickSearch = true,
}) => VodSite(
  key: key,
  name: key,
  api: 'https://$key.example/api',
  type: 1,
  searchable: searchable,
  quickSearch: quickSearch,
  changeable: changeable,
);

ParseInterface _p(String name, String url, {int type = 1}) =>
    ParseInterface(name: name, url: url, type: type);

void main() {
  group('changeable tri-state (P0-5)', () {
    test('model default is 1, quickSearch default is true', () {
      const s = VodSite(key: 'k', name: 'n', api: 'a', type: 1);
      expect(s.changeable, 1);
      expect(s.isChangeable, isTrue);
      expect(s.changeableLocked, isFalse);
      expect(s.quickSearch, isTrue);
    });

    test('parser: Wex 配置中心 searchable/changeable 0, defaults 1', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'sites': [
            {
              'key': 'Wexconfig',
              'name': '配置中心',
              'type': 3,
              'api': 'csp_WexconfigGuard',
              'searchable': 0,
              'changeable': 0,
              'indexs': 0,
            },
            {
              'key': 'plain',
              'name': '普通站',
              'type': 1,
              'api': 'https://a.example',
            },
            {
              'key': 'closed',
              'name': '用户关闭',
              'type': 1,
              'api': 'https://b.example',
              'changeable': 2,
            },
            {
              'key': 'str',
              'name': '字符串形态',
              'type': 1,
              'api': 'https://c.example',
              'changeable': '0',
            },
            {
              'key': 'junk',
              'name': '脏值',
              'type': 1,
              'api': 'https://d.example',
              'changeable': 99,
            },
          ],
        }),
        sourceId: 'src',
      );
      final byKey = {for (final s in r.sites) s.key: s};
      final cfg = byKey['src|Wexconfig']!;
      expect(cfg.searchable, isFalse);
      expect(cfg.changeable, 0);
      expect(cfg.changeableLocked, isTrue);
      expect(cfg.isChangeable, isFalse);
      expect(byKey['src|plain']!.changeable, 1);
      expect(byKey['src|closed']!.changeable, 2);
      expect(byKey['src|closed']!.isChangeable, isFalse);
      expect(byKey['src|str']!.changeable, 0);
      expect(byKey['src|junk']!.changeable, 1);
    });

    test('toJson/fromJson round-trips 2; missing fields default', () {
      final closed = _site('a', changeable: 2);
      final restored = VodSite.fromJson(closed.toJson());
      expect(restored.changeable, 2);
      final legacy = VodSite.fromJson({
        'key': 'k',
        'name': 'n',
        'api': 'a',
        'type': 1,
      });
      expect(legacy.changeable, 1);
      expect(legacy.quickSearch, isTrue);
      expect(
        VodSite.fromJson({'key': 'k', 'quickSearch': 0}).quickSearch,
        isFalse,
      );
    });

    test('mergeUserChangeable: user 2 survives reload, config 0 wins', () {
      final previous = [
        _site('a', changeable: 2),
        _site('b', changeable: 2),
        _site('c', changeable: 0),
        _site('gone', changeable: 2),
      ];
      final fresh = [
        _site('a'), // config back to 1: user close merges back
        _site('b', changeable: 0), // config lock overrides user state
        _site('c'), // config unlocked: 1 stands
        _site('new', changeable: 2),
      ];
      final merged = VodSite.mergeUserChangeable(fresh, previous);
      expect(merged.map((s) => s.changeable), [2, 0, 1, 2]);
      expect(VodSite.mergeUserChangeable(fresh, const []), fresh);
    });

    test('fallbackCandidates skip locked (0) and user-closed (2)', () {
      final picks = fallbackCandidates(
        [
          _site('cur'),
          _site('cfg', changeable: 0, searchable: false),
          _site('closed', changeable: 2),
          _site('real'),
        ],
        excludeKeys: {'cur'},
        healthOf: (_) => SiteHealth.unknown,
        now: DateTime(2026, 12, 28),
      );
      expect(picks.map((s) => s.key), ['real']);
    });
  });

  group('quickSearch default 1 (P0-5)', () {
    test('parser: missing => true, explicit 0 stays 0 (drpy)', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'sites': [
            {'key': 'a', 'name': 'A', 'type': 1, 'api': 'https://a.example'},
            {
              'key': 'drpy',
              'name': 'drpy站',
              'type': 3,
              'api': 'https://x.example/drpy.js',
              'quickSearch': 0,
            },
            {
              'key': 'c',
              'name': 'C',
              'type': 1,
              'api': 'https://c.example',
              'quickSearch': 1,
            },
            {
              'key': 'd',
              'name': 'D',
              'type': 1,
              'api': 'https://d.example',
              'quickSearch': false,
            },
          ],
        }),
        sourceId: 'src',
      );
      final byKey = {for (final s in r.sites) s.key: s};
      expect(byKey['src|a']!.quickSearch, isTrue);
      expect(byKey['src|drpy']!.quickSearch, isFalse);
      expect(byKey['src|c']!.quickSearch, isTrue);
      expect(byKey['src|d']!.quickSearch, isFalse);
    });
  });

  group('parses new semantics by url shape (P0-5)', () {
    test('marker words stay classic aggregates whatever the type', () {
      expect(_p('a', 'DemoXYZ', type: 3).kind, ParseKind.jsonAggregate);
      expect(_p('a', 'WebXYZ', type: 3).kind, ParseKind.webAggregate);
      expect(_p('a', 'ParallelXYZ', type: 2).kind, ParseKind.parallel);
      expect(_p('a', 'SequenceXYZ', type: 2).kind, ParseKind.sequence);
      expect(_p('a', 'Demo', type: 4).kind, ParseKind.jsonAggregate);
    });

    test('type2/3 with a real URL are jarJson/mix, callable', () {
      final jar = _p('jar', 'https://jx.example/?url=', type: 2);
      expect(jar.kind, ParseKind.jarJson);
      expect(jar.isAggregate, isFalse);
      expect(jar.isCallable, isTrue);
      final mix = _p('mix', 'https://mix.example/?url=', type: 3);
      expect(mix.kind, ParseKind.mix);
      expect(mix.isAggregate, isFalse);
      expect(mix.isCallable, isTrue);
    });

    test('type4 is parallel, with or without a URL', () {
      expect(_p('a', '', type: 4).kind, ParseKind.parallel);
      expect(_p('a', 'https://x.example/', type: 4).kind, ParseKind.parallel);
      expect(_p('a', '', type: 4).isCallable, isFalse);
    });

    test('url-less type2/3 keep the classic aggregate reading', () {
      expect(_p('a', '', type: 2).kind, ParseKind.parallel);
      expect(_p('a', '', type: 3).kind, ParseKind.jsonAggregate);
      expect(_p('a', 'junk', type: 3).kind, ParseKind.jsonAggregate);
    });

    test('type0/1 unchanged', () {
      expect(_p('a', 'https://x.example/', type: 0).kind, ParseKind.normal);
      expect(_p('a', 'https://x.example/', type: 1).kind, ParseKind.normal);
    });

    test('parser keeps url-less type4, drops url-less type0', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'sites': [
            {'key': 'a', 'name': 'A', 'type': 1, 'api': 'https://a.example'},
          ],
          'parses': [
            {'name': '并行', 'type': 4},
            {'name': '无地址', 'type': 0},
            {'name': 'Mix', 'type': 3, 'url': 'https://mix.example/?url='},
            {'name': '聚合', 'type': 3, 'url': 'DemoABC'},
          ],
        }),
        sourceId: 'src',
      );
      expect(r.parses.map((p) => p.kind), [
        ParseKind.parallel,
        ParseKind.mix,
        ParseKind.jsonAggregate,
      ]);
    });

    test('planParses: type4 races parallel, mix stays callable', () {
      ParseInterfaceStats.shared.resetForTest();
      final plan = PlaybackFallbackChain.planParses([
        _p('并行', '', type: 4),
        _p('mix', 'https://mix.example/?url=', type: 3),
        _p('jar', 'https://jar.example/?url=', type: 2),
        _p('json', 'https://json.example/?url=', type: 1),
      ], '');
      expect(plan.strategy, ParseStrategy.parallel);
      expect(plan.aggregateCount, 1);
      expect(plan.callableCount, 3);
      expect(
        plan.interfaces.map((p) => p.name),
        containsAll(['mix', 'jar', 'json']),
      );
    });
  });

  group('top-level proxy/rules/doh/headers external refs (P0-5)', () {
    test('inline arrays kept; string forms recorded as pending', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'sites': [
            {'key': 'a', 'name': 'A', 'type': 1, 'api': 'https://a.example'},
          ],
          'proxy': 'https://cfg.example/proxy.json',
          'rules': [
            {
              'name': 'r1',
              'hosts': ['a.example'],
              'regex': ['\\.m3u8'],
            },
            'https://cfg.example/rules2.json',
          ],
          'doh': [
            {'name': 'dns', 'url': 'https://dns.example/dns-query'},
          ],
          'headers': './headers.json',
        }),
        sourceId: 'src',
        baseUrl: 'https://cfg.example/config.json',
      );
      expect(r.extras.rules, hasLength(1));
      expect(r.extras.rules.single['name'], 'r1');
      expect(r.extras.doh, hasLength(1));
      expect(r.extras.proxy, isEmpty);
      expect(r.extras.pendingRefs, [
        const ConfigExternalRef('proxy', 'https://cfg.example/proxy.json'),
        const ConfigExternalRef('rules', 'https://cfg.example/rules2.json'),
        const ConfigExternalRef('headers', 'https://cfg.example/headers.json'),
      ]);
    });

    test('resolvePending fetches and merges; failure does not block', () async {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'sites': [
            {'key': 'a', 'name': 'A', 'type': 1, 'api': 'https://a.example'},
          ],
          'proxy': 'https://cfg.example/proxy.json',
          'rules': 'https://cfg.example/dead.json',
          'doh': [
            {'name': 'inline', 'url': 'https://dns.example/'},
          ],
        }),
        sourceId: 'src',
      );
      final resolved = await r.extras.resolvePending(
        fetch: (uri) async {
          if (uri.path.endsWith('proxy.json')) {
            return jsonEncode([
              {
                'name': 'p1',
                'hosts': ['x.example'],
                'urls': ['socks5://127.0.0.1:1080'],
              },
              // Nested string element: followed one more level.
              'https://cfg.example/proxy2.json',
            ]);
          }
          if (uri.path.endsWith('proxy2.json')) {
            return jsonEncode([
              {'name': 'p2', 'hosts': [], 'urls': []},
            ]);
          }
          throw Exception('HTTP 404');
        },
      );
      expect(resolved.extras.proxy.map((e) => e['name']), ['p1', 'p2']);
      expect(resolved.extras.doh, hasLength(1));
      expect(resolved.extras.rules, isEmpty);
      expect(resolved.extras.pendingRefs, isEmpty);
      expect(resolved.notes.join(), contains('rules 拉取失败'));
      expect(resolved.notes.join(), contains('proxy 已合并 1 条'));
    });

    test('resolvePending: wrong-shape payload dropped with note', () async {
      const extras = TvBoxConfigExtras(
        pendingRefs: [ConfigExternalRef('doh', 'https://cfg.example/doh.json')],
      );
      final resolved = await extras.resolvePending(
        fetch: (_) async => '{"not":"an array of doh"}',
      );
      // A single object is tolerated as a one-element list.
      expect(resolved.extras.doh, hasLength(1));

      const extras2 = TvBoxConfigExtras(
        pendingRefs: [ConfigExternalRef('doh', 'https://cfg.example/doh.json')],
      );
      final resolved2 = await extras2.resolvePending(
        fetch: (_) async => 'not json at all {{{',
      );
      expect(resolved2.extras.doh, isEmpty);
      expect(resolved2.notes, isNotEmpty);
    });

    test('extras-only config parses as TVBox; catalog not hijacked', () {
      final only = JsonCatalogParser.parseDetailed(
        jsonEncode({'proxy': 'https://cfg.example/proxy.json'}),
        sourceId: 'src',
      );
      expect(only.formatLabel, 'TVBox 配置');
      expect(only.extras.pendingRefs, hasLength(1));

      final catalog = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'headers': [
            {
              'host': 'a.example',
              'header': {'User-Agent': 'x'},
            },
          ],
          'list': [
            {
              'vod_name': '影片',
              'vod_play_url': '正片\$https://cdn.example/1.m3u8',
            },
          ],
        }),
        sourceId: 'src',
      );
      expect(catalog.entries, hasLength(1));
      expect(catalog.extras.isEmpty, isTrue);
    });
  });
}
