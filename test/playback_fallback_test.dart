import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/player_page.dart';
import 'package:mochiplay/parsers/web_scraper.dart';
import 'package:mochiplay/services/maccms.dart';
import 'package:mochiplay/services/playback_fallback.dart';
import 'package:mochiplay/services/site_diagnostics.dart';

ParseInterface _parse(String name, {List<String> flags = const []}) =>
    ParseInterface(
      name: name,
      url: 'https://parse.example/$name?url=',
      flags: flags,
    );

ScrapeHit _hit(String url, {String source = '页面链接'}) => ScrapeHit(
  url: url,
  kindLabel: 'HLS',
  source: source,
  headers: const {'Referer': 'https://site.example/play/1.html'},
);

class _FakeSiteClient extends SiteClient {
  _FakeSiteClient({
    this.searchItems = const [],
    this.detailEpisodes,
    this.hang = false,
  });

  final List<MediaEntry> searchItems;
  final List<Episode>? detailEpisodes;
  final bool hang;
  int searchCalls = 0;

  @override
  Future<List<MacCmsCategory>> categories() async => const [];

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) async =>
      const MacCmsPage(items: [], page: 1, pageCount: 1);

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) async {
    searchCalls++;
    if (hang) return Completer<MacCmsPage>().future;
    return MacCmsPage(items: searchItems, page: 1, pageCount: 1);
  }

  @override
  Future<MediaEntry> detail(MediaEntry entry) async =>
      entry.copyWith(episodes: detailEpisodes ?? const []);
}

VodSite _site(String key, {bool searchable = true}) => VodSite(
  key: key,
  name: '站点$key',
  api: 'https://$key.example/api.php/provide/vod/',
  type: 1,
  searchable: searchable,
);

MediaEntry _entry(String title, {List<Episode> episodes = const []}) =>
    MediaEntry(id: 'id-$title', title: title, url: '', episodes: episodes);

void main() {
  setUp(() {
    PlaybackFallbackStats.resetForTest();
    ParseInterfaceStats.shared.resetForTest();
  });

  group('PlaybackFallbackChain', () {
    test('direct stream short-circuits without calling stages', () async {
      var called = false;
      final chain = PlaybackFallbackChain(
        sitePlay: () async {
          called = true;
          return null;
        },
      );
      final r = await chain.resolve(
        rawUrl: 'https://cdn.example.com/a/index.m3u8',
      );
      expect(r.stage, FallbackStage.direct);
      expect(called, isFalse);
    });

    test('order: site play fails, flag-matched parse goes first', () async {
      final order = <String>[];
      final chain = PlaybackFallbackChain(
        sitePlay: () async {
          order.add('site');
          throw Exception('站点解析挂了');
        },
        parses: [
          _parse('普通解析'),
          _parse('匹配解析', flags: const ['youku']),
        ],
        parseResolver: (parse, target) async {
          order.add(parse.name);
          if (parse.name == '匹配解析') {
            return (
              url: 'https://cdn.example.com/v.m3u8',
              headers: const {'Referer': 'https://parse.example/'},
            );
          }
          throw Exception('不应先调到我');
        },
        scrapePage: (_) async => [_hit('https://cdn.example.com/scrape.m3u8')],
      );
      final r = await chain.resolve(
        rawUrl: 'https://site.example/play/1.html',
        flag: 'youku',
        needsResolve: true,
      );
      expect(order, ['site', '匹配解析']);
      expect(r.stage, FallbackStage.parseInterface);
      expect(r.detail, contains('匹配解析'));
      expect(r.headers['Referer'], 'https://parse.example/');
      expect(r.attempts.first.ok, isFalse);
      expect(r.attempts.first.detail, contains('站点解析挂了'));
    });

    test('site play returning a page feeds that page to parses', () async {
      String? parseTarget;
      final chain = PlaybackFallbackChain(
        sitePlay: () async => const Episode(
          name: '第1集',
          url: 'https://site.example/vodplay/9-1-1.html',
          needsResolve: true,
        ),
        parses: [_parse('p1')],
        parseResolver: (parse, target) async {
          parseTarget = target;
          return (
            url: 'https://cdn.example.com/v.mp4',
            headers: const <String, String>{},
          );
        },
      );
      final r = await chain.resolve(rawUrl: 'vod-id-9', needsResolve: true);
      expect(parseTarget, 'https://site.example/vodplay/9-1-1.html');
      expect(r.stage, FallbackStage.parseInterface);
    });

    test('site play direct result trusted even without extension', () async {
      final chain = PlaybackFallbackChain(
        sitePlay: () async => const Episode(
          name: '第1集',
          url: 'https://cdn.example.com/token/abc123',
          alternates: ['https://cdn2.example.com/a.m3u8'],
        ),
      );
      final r = await chain.resolve(rawUrl: 'id-1', needsResolve: true);
      expect(r.stage, FallbackStage.sitePlay);
      expect(r.alternates, hasLength(1));
    });

    test('stage timeout falls through to scrape', () async {
      final chain = PlaybackFallbackChain(
        sitePlay: () => Completer<Episode?>().future,
        sitePlayTimeout: const Duration(milliseconds: 30),
        scrapePage: (_) async => [_hit('https://cdn.example.com/s.m3u8')],
      );
      final r = await chain.resolve(
        rawUrl: 'https://site.example/play/1.html',
        needsResolve: true,
      );
      expect(r.stage, FallbackStage.pageScrape);
      expect(r.attempts.first.detail, contains('超时'));
    });

    test('parse returning the same URL is rejected, webview is last', () async {
      final stages = <FallbackStage>[];
      final chain = PlaybackFallbackChain(
        parses: [_parse('p1')],
        parseResolver: (parse, target) async =>
            (url: target, headers: const <String, String>{}),
        scrapePage: (_) async => const [],
        webViewSniff: (_) async => [
          _hit('https://cdn.example.com/wv.m3u8', source: 'WebView 嗅探'),
        ],
        onStageStart: stages.add,
      );
      final r = await chain.resolve(
        rawUrl: 'https://site.example/play/1.html',
        needsResolve: true,
      );
      expect(r.stage, FallbackStage.webViewSniff);
      expect(stages, [
        FallbackStage.parseInterface,
        FallbackStage.pageScrape,
        FallbackStage.webViewSniff,
      ]);
    });

    test(
      'all stages fail: summary names every reason, stats counted',
      () async {
        final chain = PlaybackFallbackChain(
          sitePlay: () async => throw Exception('jar 类缺失'),
          parses: [_parse('p1')],
          parseResolver: (_, _) async => throw Exception('HTTP 502'),
          scrapePage: (_) async => const [],
          webViewSniff: (_) async => null, // user cancelled
        );
        await expectLater(
          chain.resolve(
            rawUrl: 'https://site.example/play/1.html',
            needsResolve: true,
          ),
          throwsA(
            isA<FallbackFailure>()
                .having((f) => f.summary, 'summary', contains('站点解析'))
                .having((f) => f.summary, 'summary', contains('jar 类缺失'))
                .having((f) => f.summary, 'summary', contains('解析接口'))
                .having((f) => f.summary, 'summary', contains('试了 1 个接口'))
                .having((f) => f.detailSummary, 'detail', contains('HTTP 502'))
                .having((f) => f.summary, 'summary', contains('抓页提取'))
                .having((f) => f.summary, 'summary', contains('已取消嗅探')),
          ),
        );
        final failures = PlaybackFallbackStats.failureSnapshot();
        expect(failures['站点解析'], 1);
        expect(failures['解析接口'], 1);
        expect(failures['抓页提取'], 1);
        expect(failures['WebView嗅探'], 1);
      },
    );

    test('no parses configured is recorded, not silently skipped', () async {
      final chain = PlaybackFallbackChain(scrapePage: (_) async => const []);
      await expectLater(
        chain.resolve(rawUrl: 'https://site.example/play/1.html'),
        throwsA(
          isA<FallbackFailure>().having(
            (f) => f.summary,
            'summary',
            contains('没有解析接口'),
          ),
        ),
      );
    });

    test('looksLikePlayPageUrl distinguishes pages from token streams', () {
      expect(looksLikePlayPageUrl('https://s.example/vodplay/1.html'), isTrue);
      expect(looksLikePlayPageUrl('https://s.example/play.php?id=1'), isTrue);
      expect(
        looksLikePlayPageUrl('https://cdn.example.com/token/abc'),
        isFalse,
      );
      expect(looksLikePlayPageUrl('https://cdn.example.com/a.m3u8'), isFalse);
      expect(looksLikePlayPageUrl('magnet:?xt=urn:btih:x'), isFalse);
    });
  });

  group('parses rotation (capped, success-rate order)', () {
    test('capped at 8 requests however many interfaces configured', () async {
      final tried = <String>[];
      final parses = [for (var i = 1; i <= 20; i++) _parse('p$i')];
      final chain = PlaybackFallbackChain(
        parses: parses,
        parseResolver: (parse, target) async {
          tried.add(parse.name);
          throw Exception('HTTP 502');
        },
      );
      await expectLater(
        chain.resolve(
          rawUrl: 'https://site.example/play/1.html',
          needsResolve: true,
        ),
        throwsA(
          isA<FallbackFailure>().having(
            (f) => f.summary,
            'summary',
            contains('试了 8 个接口均未成功（请求失败8）'),
          ),
        ),
      );
      expect(tried, [for (var i = 1; i <= 8; i++) 'p$i']);
      // Outcomes still recorded for next-time ordering.
      expect(ParseInterfaceStats.shared.statOf(parses.first).failures, 1);
      expect(ParseInterfaceStats.shared.statOf(parses.last).total, 0);
    });

    test('order: flag first, then success rate, untried in middle', () {
      final stats = ParseInterfaceStats();
      final good = _parse('good');
      final bad = _parse('bad');
      final untried = _parse('untried');
      final flagBad = _parse('flagBad', flags: const ['youku']);
      for (var i = 0; i < 3; i++) {
        stats.record(good, ok: true);
        stats.record(bad, ok: false);
        stats.record(flagBad, ok: false);
      }
      final ordered = PlaybackFallbackChain.orderParses(
        [bad, untried, good, flagBad],
        'youku',
        stats: stats,
      );
      expect(ordered.map((p) => p.name), [
        'flagBad', // flag tier wins despite bad record
        'good',
        'untried',
        'bad',
      ]);
    });

    test('recent success breaks score ties', () {
      final stats = ParseInterfaceStats();
      final older = _parse('older');
      final newer = _parse('newer');
      stats.record(older, ok: true, now: DateTime(2026, 12, 20));
      stats.record(newer, ok: true, now: DateTime(2026, 12, 26));
      final ordered = PlaybackFallbackChain.orderParses(
        [older, newer],
        '',
        stats: stats,
      );
      expect(ordered.first.name, 'newer');
    });

    test('winning interface goes first next resolve', () async {
      final parses = [_parse('first'), _parse('second')];
      Future<ResolvedStream> run(List<String> tried) {
        final chain = PlaybackFallbackChain(
          parses: parses,
          parseResolver: (parse, target) async {
            tried.add(parse.name);
            if (parse.name == 'second') {
              return (
                url: 'https://cdn.example.com/v.m3u8',
                headers: const <String, String>{},
              );
            }
            throw Exception('HTTP 404');
          },
        );
        return chain.resolve(
          rawUrl: 'https://site.example/play/1.html',
          needsResolve: true,
        );
      }

      final firstRun = <String>[];
      await run(firstRun);
      expect(firstRun, ['first', 'second']);
      final secondRun = <String>[];
      await run(secondRun);
      expect(secondRun, ['second']); // proven winner tried first
    });

    test('cert failure is human in summary, raw kept in detail', () async {
      final chain = PlaybackFallbackChain(
        parses: [_parse('西瓜'), _parse('备用')],
        parseResolver: (parse, target) async => throw Exception(
          'HandshakeException: Handshake error in client '
          '(OS Error: CERTIFICATE_VERIFY_FAILED: certificate has expired)',
        ),
        scrapePage: (_) async => const [],
      );
      await expectLater(
        chain.resolve(
          rawUrl: 'https://site.example/play/1.html',
          needsResolve: true,
        ),
        throwsA(
          isA<FallbackFailure>()
              .having(
                (f) => f.summary,
                'summary',
                contains('试了 2 个接口均未成功（请求失败2）'),
              )
              .having(
                (f) => f.summary,
                'summary',
                isNot(contains('CERTIFICATE_VERIFY_FAILED')),
              )
              .having(
                (f) => f.detailSummary,
                'detailSummary',
                contains('「西瓜」证书有问题'),
              )
              .having(
                (f) => f.detailSummary,
                'detailSummary',
                contains('CERTIFICATE_VERIFY_FAILED'),
              ),
        ),
      );
    });

    test('total budget stops a string of slow interfaces', () async {
      final tried = <String>[];
      final chain = PlaybackFallbackChain(
        parses: [for (var i = 1; i <= 6; i++) _parse('slow$i')],
        parseTimeout: const Duration(seconds: 5),
        parseBudget: const Duration(milliseconds: 50),
        parseResolver: (parse, target) async {
          tried.add(parse.name);
          await Future<void>.delayed(const Duration(milliseconds: 30));
          throw Exception('HTTP 502');
        },
        scrapePage: (_) async => const [],
      );
      await expectLater(
        chain.resolve(
          rawUrl: 'https://site.example/play/1.html',
          needsResolve: true,
        ),
        throwsA(
          isA<FallbackFailure>().having(
            (f) => f.summary,
            'summary',
            contains('已达总时长上限'),
          ),
        ),
      );
      expect(tried.length, lessThan(6));
    });

    test('stats encode/decode roundtrip, corrupt input is empty', () {
      final stats = ParseInterfaceStats();
      final p = _parse('p1');
      stats.record(p, ok: true, now: DateTime(2026, 12, 26, 12));
      stats.record(p, ok: false, now: DateTime(2026, 12, 26, 13));
      final restored = ParseInterfaceStats()..decode(stats.encode());
      expect(restored.statOf(p).successes, 1);
      expect(restored.statOf(p).failures, 1);
      expect(restored.statOf(p).lastSuccessAt, DateTime(2026, 12, 26, 12));
      final corrupt = ParseInterfaceStats()..decode('not json');
      expect(corrupt.length, 0);
    });
  });

  group('PlayerErrorPanel layout', () {
    Widget panel(double w, double h) => MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: w,
          height: h,
          child: PlayerErrorPanel(
            message:
                '解析播放地址失败。已尝试：站点解析：站点返回页面地址，需再解析；'
                '解析接口：试了 8 个接口均未成功（超时3、请求失败5），总耗时 18.0秒；'
                '抓页提取：页面里未找到直链；WebView嗅探：未嗅探到视频流\n'
                '可换个站点，或在「更多」里试解析接口',
            probeInfo: '网络探测：证书有问题（源站证书异常）',
            lineInfo: '当前线路 1/3：https://site.example/very/long/play/page.html',
            detail:
                '解析接口：HandshakeException CERTIFICATE_VERIFY_FAILED (12ms)\n'
                '抓页提取：页面里未找到直链 (300ms)',
            maxHeight: h,
            onRetry: () {},
            onSwitchLine: () {},
            onPickEpisode: () {},
            onExitFullscreen: () {},
          ),
        ),
      ),
    );

    testWidgets('portrait small window: no overflow, detail expands', (
      tester,
    ) async {
      await tester.pumpWidget(panel(360, 202));
      expect(tester.takeException(), isNull);
      expect(find.text('重新播放'), findsOneWidget);
      await tester.ensureVisible(find.text('查看原始错误详情'));
      await tester.tap(find.text('查看原始错误详情'));
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.textContaining('CERTIFICATE'));
      expect(find.textContaining('CERTIFICATE'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('fullscreen landscape: no overflow', (tester) async {
      await tester.pumpWidget(panel(800, 360));
      expect(tester.takeException(), isNull);
      expect(find.text('退出全屏'), findsOneWidget);
      expect(find.text('选集'), findsOneWidget);
    });
  });

  group('searchAcrossSites', () {
    test('exact title wins, matching episode picked by number', () async {
      final clients = {
        'a': _FakeSiteClient(
          searchItems: [_entry('庆余年第二季外传')],
          detailEpisodes: const [Episode(name: '第3集', url: 'https://x/3.m3u8')],
        ),
        'b': _FakeSiteClient(
          searchItems: [_entry('庆余年 第二季')],
          detailEpisodes: const [
            Episode(name: '第1集', url: 'https://y/1.m3u8'),
            Episode(name: '第2集', url: 'https://y/2.m3u8'),
            Episode(name: '第3集', url: 'https://y/3.m3u8'),
          ],
        ),
      };
      final match = await searchAcrossSites(
        title: '庆余年第二季',
        episodeName: '第03集',
        episodeIndex: 2,
        sites: [_site('a'), _site('b')],
        clientFactory: (s) => clients[s.key]!,
      );
      expect(match?.site.key, 'b');
      expect(match?.episode.url, 'https://y/3.m3u8');
      expect(match?.episodeIndex, 2);
      // Entry is stamped with its site for the resolve chain.
      expect(match?.entry.siteKey, 'b');
    });

    test(
      'excluded/unsearchable sites skipped; dead site does not block',
      () async {
        final clients = {
          'cur': _FakeSiteClient(searchItems: [_entry('某剧')]),
          'dead': _FakeSiteClient(hang: true),
          'ok': _FakeSiteClient(
            searchItems: [
              _entry(
                '某剧',
                episodes: const [Episode(name: '播放', url: 'https://z/v.m3u8')],
              ),
            ],
          ),
        };
        final match = await searchAcrossSites(
          title: '某剧',
          episodeName: '播放',
          episodeIndex: 0,
          sites: [_site('cur'), _site('dead'), _site('ok')],
          clientFactory: (s) => clients[s.key]!,
          excludeSiteKey: 'cur',
          perSiteTimeout: const Duration(milliseconds: 30),
        );
        expect(clients['cur']!.searchCalls, 0);
        expect(match?.site.key, 'ok');
      },
    );

    test('hit without the wanted episode falls through to next hit', () async {
      final clients = {
        'a': _FakeSiteClient(
          searchItems: [_entry('某剧')],
          detailEpisodes: const [Episode(name: '第1集', url: 'https://x/1.m3u8')],
        ),
        'b': _FakeSiteClient(
          searchItems: [_entry('某剧')],
          detailEpisodes: const [
            Episode(name: '第1集', url: 'https://y/1.m3u8'),
            Episode(name: '第2集', url: 'https://y/2.m3u8'),
          ],
        ),
      };
      final match = await searchAcrossSites(
        title: '某剧',
        episodeName: '第2集',
        episodeIndex: 1,
        sites: [_site('a'), _site('b')],
        clientFactory: (s) => clients[s.key]!,
      );
      expect(match?.site.key, 'b');
      expect(match?.episodeIndex, 1);
    });


    test('rankOf puts proven sites in the capped batch first', () async {
      final clients = {
        'bad': _FakeSiteClient(searchItems: [_entry('某剧')]),
        'good': _FakeSiteClient(
          searchItems: [
            _entry('某剧',
                episodes: const [Episode(name: '播放', url: 'https://g/v.m3u8')]),
          ],
        ),
      };
      final match = await searchAcrossSites(
        title: '某剧',
        episodeName: '播放',
        episodeIndex: 0,
        sites: [_site('bad'), _site('good')],
        clientFactory: (s) => clients[s.key]!,
        maxSites: 1,
        rankOf: (s) => s.key == 'good' ? 0 : 3,
      );
      expect(match?.site.key, 'good');
      expect(clients['bad']!.searchCalls, 0);
    });

    test('no same-title hit returns null', () async {
      final match = await searchAcrossSites(
        title: '不存在的剧',
        episodeName: '第1集',
        episodeIndex: 0,
        sites: [_site('a')],
        clientFactory: (_) =>
            _FakeSiteClient(searchItems: [_entry('完全不同的片子啊')]),
      );
      expect(match, isNull);
    });
  });

  group('SiteDiagnostics', () {
    test('report has counts, kinds, health, failures, jar gaps, filtered', () {
      final report = SiteDiagnostics.buildReport(
        sites: [
          _site('a'),
          _site('b'),
          const VodSite(
            key: 'j',
            name: 'jar站',
            api: 'csp_Xxx',
            type: 3,
            jarUrl: 'https://secret.example/spider.jar',
          ),
        ],
        appVersion: '0.15.0 (15)',
        supportedCount: 2,
        parseCount: 3,
        health: const {'e1': 120, 'e2': 800, 'e3': 3000, 'e4': -1},
        playbackFailureStages: const {'解析接口': 2},
        filteredSites: const [
          FilteredSiteInfo(name: '坏站', reason: '连续测速失败', kindLabel: '采集'),
        ],
        errorLogText: '''
[2026-12-26] playback: stage=跨站兜底 已尝试：备用线路
java.lang.ClassNotFoundException: com.github.catvod.spider.Xxx
java.lang.ClassNotFoundException: com.github.catvod.spider.Xxx
NoSuchMethodError: com.example.Foo.bar(Ljava/lang/String;)V
csp_Yyy 找不到该类
''',
        now: DateTime(2026, 12, 26, 18),
      );
      expect(report, contains('App 版本：0.15.0 (15)'));
      expect(report, contains('站点总数：3'));
      expect(report, contains('采集JSON(maccmsJson) 2'));
      expect(report, contains('jar(jar) 1'));
      expect(report, contains('当前可用：2'));
      expect(report, contains('解析接口（parses）：3 个'));
      expect(report, contains('坏站（采集）：连续测速失败'));
      expect(report, contains('已屏蔽'));
      expect(report, contains('不可达：1'));
      expect(report, contains('解析接口：失败 2 次'));
      expect(report, contains('跨站兜底：失败 1 次'));
      expect(report, contains('缺失类 com.github.catvod.spider.Xxx ×2'));
      expect(report, contains('缺失方法 bar ×1'));
      expect(report, contains('缺失类 csp_Yyy ×1'));
      // No URLs/credentials leak into the report.
      expect(report, isNot(contains('secret.example')));
      expect(report, isNot(contains('https://')));
    });

    test('empty inputs degrade to explicit no-data lines', () {
      final report = SiteDiagnostics.buildReport(
        sites: const [],
        appVersion: '0.15.0',
      );
      expect(report, contains('站点总数：0'));
      expect(report, contains('暂无健康度数据'));
      expect(report, contains('暂无播放失败记录'));
      expect(report, contains('未发现 jar 缺失'));
      expect(report, contains('恢复入口'));
    });
  });
}
