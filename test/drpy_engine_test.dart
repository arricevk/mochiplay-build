import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/drpy_engine.dart';
import 'package:mochiplay/services/site_engine.dart';
import 'package:mochiplay/settings.dart';

/// Fake JS executor: records scripts and replies with canned spider
/// JSON per action, standing in for the Android WebView engine.
class FakeDrpyExecutor extends DrpyJsExecutor {
  FakeDrpyExecutor({this.failWith, this.results = const {}});

  /// When set, every evaluate throws this.
  final Object? failWith;

  /// Action name (or 'init') -> result map override.
  final Map<String, Map<String, dynamic>> results;

  final List<String> scripts = [];
  final List<String> disposed = [];

  static const _defaults = <String, Map<String, dynamic>>{
    'init': {
      'title': 'JS站',
      'host': 'https://js.example',
      'searchable': 2,
      'playParse': 1,
      'hasLazy': true,
    },
    'home': {
      'class': [
        {'type_id': '1', 'type_name': 'JS电影'},
        {'type_id': '2', 'type_name': 'JS电视剧'},
      ],
      'list': [
        {
          'vod_id': 'https://js.example/voddetail/11.html',
          'vod_name': '推荐片',
          'vod_pic': 'https://js.example/img/11.jpg',
          'vod_remarks': 'HD',
        },
      ],
      'page': 1,
      'pagecount': 1,
    },
    'category': {
      'list': [
        {
          'vod_id': 'https://js.example/voddetail/101.html',
          'vod_name': '电影一',
          'vod_pic': 'https://cdn.example/101.jpg',
          'vod_remarks': '1080P',
        },
      ],
      'page': 1,
      'pagecount': 2,
    },
    'search': {
      'list': [
        {'vod_id': '201', 'vod_name': '搜到的'},
      ],
      'page': 1,
      'pagecount': 1,
    },
    'detail': {
      'list': [
        {
          'vod_id': 'https://js.example/voddetail/101.html',
          'vod_name': '电影一',
          'vod_pic': 'https://js.example/img/101.jpg',
          'type_name': '电影',
          'vod_content': '简介',
          'vod_play_from': r'线路A$$$线路B',
          'vod_play_url':
              '第1集\$https://js.example/vodplay/101-1.html#'
              '第2集\$https://js.example/vodplay/101-2.html'
              '\$\$\$正片\$https://cdn.example/101.m3u8',
        },
      ],
    },
    'play': {
      'parse': 0,
      'url': 'https://cdn.example/101.m3u8',
      'header': {'Referer': 'https://js.example/'},
    },
  };

  @override
  Future<String> evaluate({
    required String session,
    required String script,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    scripts.add(script);
    if (failWith != null) throw failWith!;
    final action =
        RegExp(r'__mochiDrpy\.action\("(\w+)"').firstMatch(script)?.group(1) ??
        (script.contains('__mochiDrpy.init(') ? 'init' : 'unknown');
    final result = results[action] ?? _defaults[action];
    if (result == null) {
      return jsonEncode({'ok': false, 'error': 'no canned $action'});
    }
    return jsonEncode({'ok': true, 'result': jsonEncode(result)});
  }

  @override
  Future<void> dispose(String session) async => disposed.add(session);
}

class FakeFetch {
  FakeFetch(this.routes);
  final Map<String, String> routes;
  final List<String> urls = [];

  Future<String> call(
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
  }) async {
    urls.add(uri.toString());
    for (final entry in routes.entries) {
      if (uri.toString().contains(entry.key)) return entry.value;
    }
    throw Exception('HTTP 404 $uri');
  }
}

const ruleJs = '''
var rule = {
  title: 'JS站',
  host: 'https://js.example',
  url: '/vodshow/fyclass--------fypage---.html',
  class_name: '电影&电视剧',
  class_url: '1&2',
  lazy: 'js:return input'
};
''';

VodSite drpySite(String key, {String ext = 'https://rules.example/site.js'}) =>
    VodSite(
      key: key,
      name: 'drpy站',
      api: 'https://engine.example/drpy.min.js',
      type: 3,
      sourceId: 'src',
      ext: ext,
    );

void main() {
  group('DrpyRuleClient with fake executor', () {
    late FakeDrpyExecutor executor;
    late FakeFetch fetch;
    late DrpyRuleClient client;

    setUp(() {
      executor = FakeDrpyExecutor();
      fetch = FakeFetch({'rules.example/site.js': ruleJs});
      client = DrpyRuleClient(
        drpySite('src|js'),
        fetch: fetch.call,
        executor: executor,
      );
    });

    test('categories/list/search parse spider JSON', () async {
      final cats = await client.categories();
      expect(cats.map((c) => c.name), ['JS电影', 'JS电视剧']);
      // Init script carries the runtime prelude + the rule source.
      expect(executor.scripts.first, contains('function pdfh'));
      expect(executor.scripts.first, contains('var muban'));
      expect(executor.scripts.first, contains("host: 'https://js.example'"));
      expect(client.meta['host'], 'https://js.example');

      final home = await client.list();
      expect(home.items.single.title, '推荐片');

      final page = await client.list(typeId: '1', page: 1);
      expect(page.items.single.title, '电影一');
      expect(page.items.single.remoteId, contains('voddetail/101'));
      expect(page.hasMore, isTrue);

      final found = await client.search('搜');
      expect(found.items.single.title, '搜到的');
      // Rule fetched once; init ran once.
      expect(fetch.urls, hasLength(1));
      expect(
        executor.scripts.where((s) => s.contains('__mochiDrpy.init(')),
        hasLength(1),
      );
    });

    test('detail episodes keep flags and resolve state', () async {
      final entry = (await client.list(typeId: '1')).items.single;
      final detail = await client.detail(entry);
      expect(detail.episodes, hasLength(3));
      expect(detail.episodes.first.flag, '线路A');
      expect(detail.episodes.first.needsResolve, isTrue);
      expect(detail.episodes.last.flag, '线路B');
      // Direct media episode needs no resolve.
      expect(detail.episodes.last.needsResolve, isFalse);
      expect(detail.description, '简介');
    });

    test('play lazy result resolves with headers', () async {
      final entry = (await client.list(typeId: '1')).items.single;
      final detail = await client.detail(entry);
      final played = await client.play(detail, detail.episodes.first);
      expect(played.url, 'https://cdn.example/101.m3u8');
      expect(played.needsResolve, isFalse);
      expect(played.headers['Referer'], 'https://js.example/');
      expect(executor.scripts.last, contains('__mochiDrpy.action("play"'));
    });

    test('play parse=1 hands back needsResolve page', () async {
      final parseExecutor = FakeDrpyExecutor(
        results: {
          'play': {'parse': 1, 'url': 'https://parse.example/?url=x'},
        },
      );
      final c = DrpyRuleClient(
        drpySite('src|js2'),
        fetch: fetch.call,
        executor: parseExecutor,
      );
      final entry = (await c.list(typeId: '1')).items.single;
      final detail = await c.detail(entry);
      final played = await c.play(detail, detail.episodes.first);
      expect(played.needsResolve, isTrue);
      expect(played.url, 'https://parse.example/?url=x');
    });

    test('init JS error names the stage', () async {
      final bad = FakeDrpyExecutor(failWith: Exception('boom'));
      final c = DrpyRuleClient(
        drpySite('src|js3'),
        fetch: fetch.call,
        executor: bad,
      );
      await expectLater(
        c.categories(),
        throwsA(predicate((e) => e.toString().contains('boom'))),
      );
    });

    test('ext params after \$\$\$ reach init', () async {
      final c = DrpyRuleClient(
        drpySite(
          'src|js4',
          ext: 'https://rules.example/site.js\$\$\$token=abc',
        ),
        fetch: fetch.call,
        executor: executor,
      );
      await c.categories();
      expect(executor.scripts.first, contains('token=abc'));
      expect(drpyApprovalKeyOf(c.site), 'https://rules.example/site.js');
    });

    test('sanitize module-style rules', () {
      final out = DrpyRuleClient.sanitizeDrpyRuleSource(
        "import cheerio from 'cheerio';\n"
        'export default { title: "x", host: "https://h.example" };\n'
        'export { rule };\n',
      );
      expect(out, contains('var rule = {'));
      expect(out, isNot(contains('import')));
      expect(out, isNot(contains('export')));
    });
  });

  group('gate helpers', () {
    test('gate states', () {
      final site = drpySite('src|gate');
      expect(
        drpyGateState(site, enabled: false, approved: const []),
        DrpyGateState.disabled,
      );
      expect(
        drpyGateState(site, enabled: true, approved: const []),
        DrpyGateState.needsApproval,
      );
      expect(
        drpyGateState(
          site,
          enabled: true,
          approved: const ['https://rules.example/site.js'],
        ),
        DrpyGateState.approved,
      );
      const other = VodSite(
        key: 'src|m',
        name: '采集',
        api: 'https://api.example/api.php/provide/vod/',
        type: 1,
      );
      expect(
        drpyGateState(other, enabled: true, approved: const []),
        DrpyGateState.notDrpy,
      );
    });

    test('settings default on (v0.21) and round-trip', () {
      const defaults = AppSettings();
      expect(defaults.spiderJsEnabled, isTrue);
      expect(defaults.spiderJsApproved, isEmpty);
      final restored = AppSettings.fromJson(
        defaults
            .copyWith(
              spiderJsEnabled: false,
              spiderJsApproved: const ['https://rules.example/site.js'],
            )
            .toJson(),
      );
      // Marker persisted: a manual off after v0.21 stays off.
      expect(restored.spiderJsEnabled, isFalse);
      expect(restored.spiderJsApproved, ['https://rules.example/site.js']);
    });

    test('prelude carries the drpy runtime surface', () {
      for (final marker in [
        'function pdfh',
        'function pdfa',
        'function pd(',
        'function req(',
        'function setResult',
        'function urljoin',
        'var muban',
        'mxpro',
        '采集1',
        'localStorage',
        '__mochiDrpy',
      ]) {
        expect(drpyPreludeJs, contains(marker), reason: marker);
      }
    });
  });

  group('SiteEngine drpy gate + static fallback', () {
    // Static path fixture: generic XPath scrape from templates
    // (no collect API behind the host).
    FakeFetch staticFetch() => FakeFetch({
      'rules.example/site.js': ruleJs.replaceAll('js.example', 'gen.example'),
      'gen.example/vodshow/1--------1---.html':
          '<html><body><a title="静态片" href="/voddetail/201.html">'
          '<img src="/img/201.jpg"></a></body></html>',
    });

    setUp(() {
      SiteEngine.drpyJsEnabled = false;
      SiteEngine.drpyJsApproved = const [];
      SiteEngine.drpyJsExecutorOverride = null;
      SiteEngine.resetDrpyClients();
    });
    tearDown(() {
      SiteEngine.drpyJsEnabled = false;
      SiteEngine.drpyJsApproved = const [];
      SiteEngine.drpyJsExecutorOverride = null;
      SiteEngine.resetDrpyClients();
    });

    test('disabled: static path, JS never executed', () async {
      final executor = FakeDrpyExecutor();
      SiteEngine.drpyJsExecutorOverride = executor;
      final client = SiteEngine.clientFor(
        drpySite('src|off'),
        fetch: staticFetch().call,
      );
      expect((await client.categories()).map((c) => c.name), ['电影', '电视剧']);
      expect(executor.scripts, isEmpty);
    });

    test('enabled but unapproved: static path', () async {
      final executor = FakeDrpyExecutor();
      SiteEngine.drpyJsEnabled = true;
      SiteEngine.drpyJsExecutorOverride = executor;
      final client = SiteEngine.clientFor(
        drpySite('src|unapproved'),
        fetch: staticFetch().call,
      );
      expect((await client.categories()).map((c) => c.name), ['电影', '电视剧']);
      expect(executor.scripts, isEmpty);
    });

    test('enabled and approved: rule truly executes', () async {
      final executor = FakeDrpyExecutor();
      SiteEngine.drpyJsEnabled = true;
      SiteEngine.drpyJsApproved = const ['https://rules.example/site.js'];
      SiteEngine.drpyJsExecutorOverride = executor;
      final fetch = staticFetch();
      final client = SiteEngine.clientFor(
        drpySite('src|on'),
        fetch: fetch.call,
      );
      expect((await client.categories()).map((c) => c.name), ['JS电影', 'JS电视剧']);
      expect(executor.scripts, isNotEmpty);
      final page = await client.list(typeId: '1');
      expect(page.items.single.title, '电影一');
    });

    test('execution failure falls back to static', () async {
      final executor = FakeDrpyExecutor(failWith: Exception('engine down'));
      SiteEngine.drpyJsEnabled = true;
      SiteEngine.drpyJsApproved = const ['https://rules.example/site.js'];
      SiteEngine.drpyJsExecutorOverride = executor;
      final client = SiteEngine.clientFor(
        drpySite('src|fallback'),
        fetch: staticFetch().call,
      );
      expect((await client.categories()).map((c) => c.name), ['电影', '电视剧']);
      final page = await client.list(typeId: '1');
      expect(page.items.single.title, '静态片');
    });

    test('both failing names the drpy stage', () async {
      final executor = FakeDrpyExecutor(failWith: Exception('engine down'));
      SiteEngine.drpyJsEnabled = true;
      SiteEngine.drpyJsApproved = const ['https://rules.example/site.js'];
      SiteEngine.drpyJsExecutorOverride = executor;
      // Computed host: static extraction finds nothing usable.
      final fetch = FakeFetch({
        'rules.example/site.js':
            "var rule={title:'x',host:atob('aHR0cHM6Ly9l'),"
            "url:'/x/fyclass/fypage',lazy:'js:...'};",
      });
      final client = SiteEngine.clientFor(
        drpySite('src|bothfail'),
        fetch: fetch.call,
      );
      await expectLater(
        client.categories(),
        throwsA(
          predicate(
            (e) =>
                e.toString().contains('drpy JS 执行失败（分类(home) 阶段）') &&
                e.toString().contains('静态兜底也失败'),
          ),
        ),
      );
    });
  });
}
