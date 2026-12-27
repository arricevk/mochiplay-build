import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/web_scraper.dart';
import 'package:mochiplay/services/hls_proxy.dart';
import 'package:mochiplay/services/playback_fallback.dart';

ParseInterface _parse(String name, {List<String> flags = const []}) =>
    ParseInterface(
      name: name,
      url: 'https://parse-$name.example/?url=',
      flags: flags,
    );

ScrapeHit _hit(String url) => ScrapeHit(
  url: url,
  kindLabel: 'HLS',
  source: '页面链接',
  headers: const {'Referer': 'https://site.example/play/1.html'},
);

const _page = 'https://site.example/play/1.html';

void main() {
  setUp(() {
    PlaybackFallbackStats.resetForTest();
    ParseInterfaceStats.shared.resetForTest();
  });

  group('parse race (v0.17)', () {
    test('hanging first interface is hedged: second wins fast', () async {
      final launched = <String>[];
      final hang = Completer<({String url, Map<String, String> headers})>();
      final chain = PlaybackFallbackChain(
        parses: [_parse('slow'), _parse('fast')],
        parseHedgeDelay: const Duration(milliseconds: 30),
        parseResolver: (parse, target) {
          launched.add(parse.name);
          if (parse.name == 'slow') return hang.future;
          return Future.delayed(
            const Duration(milliseconds: 10),
            () => (
              url: 'https://cdn.example.com/fast.m3u8',
              headers: const <String, String>{},
            ),
          );
        },
      );
      final sw = Stopwatch()..start();
      final r = await chain.resolve(rawUrl: _page, needsResolve: true);
      sw.stop();
      expect(r.detail, contains('fast'));
      expect(launched, ['slow', 'fast']);
      // Won via hedge (~40ms), not by waiting out slow's timeout.
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
      // Late loser result is ignored: no stats recorded for it.
      hang.complete((
        url: 'https://cdn.example.com/slow.m3u8',
        headers: const <String, String>{},
      ));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final slow = _parse('slow');
      expect(ParseInterfaceStats.shared.statOf(slow).total, 0);
      expect(ParseInterfaceStats.shared.statOf(_parse('fast')).successes, 1);
    });

    test('fast proven interface wins alone, no wasted launches', () async {
      final launched = <String>[];
      final chain = PlaybackFallbackChain(
        parses: [_parse('a'), _parse('b'), _parse('c')],
        parseHedgeDelay: const Duration(milliseconds: 40),
        parseResolver: (parse, target) async {
          launched.add(parse.name);
          return (
            url: 'https://cdn.example.com/${parse.name}.m3u8',
            headers: const <String, String>{},
          );
        },
      );
      final r = await chain.resolve(rawUrl: _page, needsResolve: true);
      expect(r.detail, contains('a'));
      expect(launched, ['a']);
    });

    test('flag group bursts in parallel before non-flag interfaces', () async {
      final launched = <String>[];
      final hangs =
          <String, Completer<({String url, Map<String, String> headers})>>{};
      final chain = PlaybackFallbackChain(
        parses: [
          _parse('plain'),
          _parse('flag1', flags: const ['youku']),
          _parse('flag2', flags: const ['youku']),
          _parse('flag3', flags: const ['youku']),
        ],
        parseHedgeDelay: const Duration(milliseconds: 200),
        parseTimeout: const Duration(seconds: 2),
        parseResolver: (parse, target) {
          launched.add(parse.name);
          if (parse.name == 'flag2') {
            return Future.delayed(
              const Duration(milliseconds: 20),
              () => (
                url: 'https://cdn.example.com/flag2.m3u8',
                headers: const <String, String>{},
              ),
            );
          }
          return hangs.putIfAbsent(parse.name, Completer.new).future;
        },
      );
      final future = chain.resolve(
        rawUrl: _page,
        flag: 'youku',
        needsResolve: true,
      );
      // All three flag interfaces launched immediately, plain not yet.
      expect(launched, ['flag1', 'flag2', 'flag3']);
      final r = await future;
      expect(r.detail, contains('flag2'));
      expect(launched, isNot(contains('plain')));
      for (final c in hangs.values) {
        c.complete((
          url: 'https://cdn.example.com/late.m3u8',
          headers: const <String, String>{},
        ));
      }
    });

    test(
      'concurrency cap: failure frees a slot for the next interface',
      () async {
        final launched = <String>[];
        final pending =
            <String, Completer<({String url, Map<String, String> headers})>>{};
        final chain = PlaybackFallbackChain(
          parses: [for (var i = 1; i <= 5; i++) _parse('p$i')],
          parseRaceConcurrency: 2,
          parseHedgeDelay: Duration.zero,
          parseTimeout: const Duration(seconds: 2),
          parseResolver: (parse, target) {
            launched.add(parse.name);
            return pending.putIfAbsent(parse.name, Completer.new).future;
          },
        );
        final future = chain.resolve(rawUrl: _page, needsResolve: true);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(launched, ['p1', 'p2']);
        pending['p1']!.completeError(Exception('HTTP 502'));
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(launched, ['p1', 'p2', 'p3']);
        pending['p3']!.complete((
          url: 'https://cdn.example.com/p3.m3u8',
          headers: const <String, String>{},
        ));
        final r = await future;
        expect(r.detail, contains('p3'));
        // p1's failure was observed before the win and recorded.
        expect(ParseInterfaceStats.shared.statOf(_parse('p1')).failures, 1);
        for (final name in ['p2', 'p4', 'p5']) {
          pending[name]?.complete((
            url: 'https://cdn.example.com/late.m3u8',
            headers: const <String, String>{},
          ));
        }
      },
    );

    test('total budget cuts in-flight and queued interfaces', () async {
      final tried = <String>[];
      final chain = PlaybackFallbackChain(
        parses: [for (var i = 1; i <= 6; i++) _parse('slow$i')],
        parseTimeout: const Duration(seconds: 5),
        parseBudget: const Duration(milliseconds: 60),
        parseHedgeDelay: const Duration(milliseconds: 500),
        parseResolver: (parse, target) async {
          tried.add(parse.name);
          await Future<void>.delayed(const Duration(milliseconds: 40));
          throw Exception('HTTP 502');
        },
        scrapePage: (_) async => const [],
      );
      await expectLater(
        chain.resolve(rawUrl: _page, needsResolve: true),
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

    test('all interfaces failing records every failure', () async {
      final chain = PlaybackFallbackChain(
        parses: [_parse('a'), _parse('b')],
        parseHedgeDelay: const Duration(milliseconds: 10),
        parseResolver: (parse, target) async {
          await Future<void>.delayed(const Duration(milliseconds: 15));
          throw Exception('HTTP 502');
        },
      );
      await expectLater(
        chain.resolve(rawUrl: _page, needsResolve: true),
        throwsA(isA<FallbackFailure>()),
      );
      expect(ParseInterfaceStats.shared.statOf(_parse('a')).failures, 1);
      expect(ParseInterfaceStats.shared.statOf(_parse('b')).failures, 1);
    });
  });

  group('scrape races parses (v0.17)', () {
    test('scrape wins over hanging parse; late parse ignored', () async {
      final stages = <FallbackStage>[];
      final hang = Completer<({String url, Map<String, String> headers})>();
      final chain = PlaybackFallbackChain(
        parses: [_parse('p1')],
        parseResolver: (_, _) => hang.future,
        scrapePage: (_) async {
          await Future<void>.delayed(const Duration(milliseconds: 15));
          return [_hit('https://cdn.example.com/scrape.m3u8')];
        },
        onStageStart: stages.add,
      );
      final r = await chain.resolve(rawUrl: _page, needsResolve: true);
      expect(r.stage, FallbackStage.pageScrape);
      // Both stages started together, parse first.
      expect(stages, [FallbackStage.parseInterface, FallbackStage.pageScrape]);
      hang.completeError(Exception('HTTP 502'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ParseInterfaceStats.shared.statOf(_parse('p1')).total, 0);
      expect(PlaybackFallbackStats.failureSnapshot()['解析接口'] ?? 0, 0);
    });

    test('parse wins over slow scrape; late scrape failure ignored', () async {
      final chain = PlaybackFallbackChain(
        parses: [_parse('p1')],
        parseResolver: (_, _) async => (
          url: 'https://cdn.example.com/parse.m3u8',
          headers: const <String, String>{},
        ),
        scrapePage: (_) async {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          throw Exception('抓页挂了');
        },
      );
      final r = await chain.resolve(rawUrl: _page, needsResolve: true);
      expect(r.stage, FallbackStage.parseInterface);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(PlaybackFallbackStats.failureSnapshot()['抓页提取'] ?? 0, 0);
    });

    test(
      'scrape failure + parse success still succeeds, failure kept',
      () async {
        final chain = PlaybackFallbackChain(
          parses: [_parse('p1')],
          parseResolver: (_, _) async {
            await Future<void>.delayed(const Duration(milliseconds: 30));
            return (
              url: 'https://cdn.example.com/parse.m3u8',
              headers: const <String, String>{},
            );
          },
          scrapePage: (_) async => const [],
        );
        final r = await chain.resolve(rawUrl: _page, needsResolve: true);
        expect(r.stage, FallbackStage.parseInterface);
        expect(
          r.attempts.any((a) => a.stage == FallbackStage.pageScrape && !a.ok),
          isTrue,
        );
      },
    );
  });

  group('resolve progress phases (v0.17)', () {
    test('解析地址 → 连接 → 缓冲, ctor and per-call hooks both fire', () async {
      final fromCtor = <ResolvePhase>[];
      final fromCall = <ResolveProgress>[];
      final chain = PlaybackFallbackChain(
        parses: [_parse('p1')],
        parseResolver: (_, _) async => (
          url: 'https://cdn.example.com/v.m3u8',
          headers: const <String, String>{},
        ),
        onProgress: (p) => fromCtor.add(p.phase),
      );
      await chain.resolve(
        rawUrl: _page,
        needsResolve: true,
        onProgress: fromCall.add,
      );
      expect(fromCtor, [
        ResolvePhase.resolving,
        ResolvePhase.connecting,
        ResolvePhase.buffering,
      ]);
      expect(fromCall.map((p) => p.label), ['解析地址', '连接', '缓冲']);
      expect(fromCall.first.stage, FallbackStage.parseInterface);
      expect(ResolvePhase.resolving.hint, contains('解析地址'));
    });

    test('failure emits resolving only, no connecting/buffering', () async {
      final phases = <ResolvePhase>[];
      final chain = PlaybackFallbackChain(
        scrapePage: (_) async => const [],
        onProgress: (p) => phases.add(p.phase),
      );
      await expectLater(
        chain.resolve(rawUrl: _page, needsResolve: true),
        throwsA(isA<FallbackFailure>()),
      );
      expect(phases, everyElement(ResolvePhase.resolving));
    });
  });

  group('PlaybackPreResolver (v0.17)', () {
    PlaybackFallbackChain countingChain(void Function() onParse) =>
        PlaybackFallbackChain(
          parses: [_parse('p1')],
          parseResolver: (_, _) async {
            onParse();
            return (
              url: 'https://cdn.example.com/v.m3u8',
              headers: const {'Referer': 'https://parse.example/'},
            );
          },
        );

    test('first episode pre-resolved, cached, DNS + proxy warmed', () async {
      var parseCalls = 0;
      final dnsHosts = <String>[];
      final warmed = <(String, Map<String, String>, bool)>[];
      final pre = PlaybackPreResolver(
        dnsWarmer: dnsHosts.add,
        proxyWarmer: (url, {required headers, required isLive, maxHeight}) {
          warmed.add((url, headers, isLive));
          return true;
        },
      );
      const entry = MediaEntry(
        id: 'e1',
        title: '某剧',
        url: '',
        siteKey: 'site-a',
        headers: {'User-Agent': 'UA'},
        episodes: [
          Episode(name: '第1集', url: _page, flag: 'youku', needsResolve: true),
          Episode(name: '第2集', url: 'https://site.example/play/2.html'),
        ],
      );
      final progress = <ResolveProgress>[];
      final stream = await pre.preResolveFirstEpisode(
        entry: entry,
        chain: countingChain(() => parseCalls++),
        onProgress: progress.add,
      );
      expect(stream?.url, 'https://cdn.example.com/v.m3u8');
      expect(parseCalls, 1);
      // DNS: play page + parses interface + resolved stream host.
      expect(
        dnsHosts,
        containsAll(['site.example', 'parse-p1.example', 'cdn.example.com']),
      );
      // Proxy warmed once with merged headers.
      expect(warmed, hasLength(1));
      expect(warmed.single.$1, 'https://cdn.example.com/v.m3u8');
      expect(warmed.single.$2['User-Agent'], 'UA');
      expect(warmed.single.$2['Referer'], 'https://parse.example/');
      expect(warmed.single.$3, isFalse);
      // Buffering phase re-emitted after prewarm kick-off.
      expect(progress.last.phase, ResolvePhase.buffering);
      expect(progress.last.detail, contains('代理预热'));

      // Peek + second pre-resolve hit the cache: no new requests.
      final peeked = pre.peekFirstEpisode(entry);
      expect(peeked?.fromCache, isTrue);
      expect(peeked?.stream.url, stream?.url);
      final again = await pre.preResolveFirstEpisode(
        entry: entry,
        chain: countingChain(() => parseCalls++),
      );
      expect(again?.url, stream?.url);
      expect(parseCalls, 1);
      expect(warmed, hasLength(1));
    });

    test('TTL expiry forces a fresh resolve', () async {
      var parseCalls = 0;
      var now = DateTime(2026, 12, 26, 18);
      final pre = PlaybackPreResolver(
        ttl: const Duration(minutes: 3),
        dnsWarmer: (_) {},
        proxyWarmer: (_, {required headers, required isLive, maxHeight}) =>
            true,
        now: () => now,
      );
      Future<ResolvedStream?> run() => pre.preResolve(
        chain: countingChain(() => parseCalls++),
        rawUrl: _page,
        needsResolve: true,
      );
      await run();
      now = now.add(const Duration(minutes: 2));
      expect(pre.peek(rawUrl: _page, needsResolve: true), isNotNull);
      await run();
      expect(parseCalls, 1);
      now = now.add(const Duration(minutes: 2));
      expect(pre.peek(rawUrl: _page, needsResolve: true), isNull);
      await run();
      expect(parseCalls, 2);
    });

    test('concurrent same-fingerprint calls share one chain run', () async {
      var parseCalls = 0;
      final gate = Completer<void>();
      final chain = PlaybackFallbackChain(
        parses: [_parse('p1')],
        parseResolver: (_, _) async {
          parseCalls++;
          await gate.future;
          return (
            url: 'https://cdn.example.com/v.m3u8',
            headers: const <String, String>{},
          );
        },
      );
      final pre = PlaybackPreResolver(
        dnsWarmer: (_) {},
        proxyWarmer: (_, {required headers, required isLive, maxHeight}) =>
            false,
      );
      final a = pre.resolve(chain: chain, rawUrl: _page, needsResolve: true);
      final b = pre.resolve(chain: chain, rawUrl: _page, needsResolve: true);
      gate.complete();
      final results = await Future.wait([a, b]);
      expect(parseCalls, 1);
      expect(results[0].url, results[1].url);
    });

    test(
      'failure is not cached; preResolve returns null, retry works',
      () async {
        var attempts = 0;
        final chain = PlaybackFallbackChain(
          parses: [_parse('p1')],
          parseResolver: (_, _) async {
            attempts++;
            if (attempts == 1) throw Exception('HTTP 502');
            return (
              url: 'https://cdn.example.com/v.m3u8',
              headers: const <String, String>{},
            );
          },
        );
        final pre = PlaybackPreResolver(
          dnsWarmer: (_) {},
          proxyWarmer: (_, {required headers, required isLive, maxHeight}) =>
              false,
        );
        Object? error;
        final failed = await pre.preResolve(
          chain: chain,
          rawUrl: _page,
          needsResolve: true,
          onError: (e) => error = e,
        );
        expect(failed, isNull);
        expect(error, isA<FallbackFailure>());
        expect(pre.cacheSize, 0);
        final retried = await pre.preResolve(
          chain: chain,
          rawUrl: _page,
          needsResolve: true,
        );
        expect(retried?.url, contains('v.m3u8'));
        expect(attempts, 2);
      },
    );

    test(
      'fingerprint separates flag / headers / identity; invalidate',
      () async {
        final base = playbackFingerprint(rawUrl: _page, needsResolve: true);
        expect(playbackFingerprint(rawUrl: _page, needsResolve: true), base);
        expect(
          playbackFingerprint(rawUrl: _page, flag: 'youku', needsResolve: true),
          isNot(base),
        );
        expect(
          playbackFingerprint(
            rawUrl: _page,
            needsResolve: true,
            headers: const {'Referer': 'https://x/'},
          ),
          isNot(base),
        );
        expect(
          playbackFingerprint(
            rawUrl: _page,
            needsResolve: true,
            identity: 'site|e1|第1集',
          ),
          isNot(base),
        );

        var parseCalls = 0;
        final pre = PlaybackPreResolver(
          dnsWarmer: (_) {},
          proxyWarmer: (_, {required headers, required isLive, maxHeight}) =>
              false,
        );
        await pre.preResolve(
          chain: countingChain(() => parseCalls++),
          rawUrl: _page,
          needsResolve: true,
        );
        pre.invalidate(rawUrl: _page, needsResolve: true);
        expect(pre.peek(rawUrl: _page, needsResolve: true), isNull);
        await pre.preResolve(
          chain: countingChain(() => parseCalls++),
          rawUrl: _page,
          needsResolve: true,
        );
        expect(parseCalls, 2);
      },
    );
  });

  group('HlsProxy prewarm dedupe (v0.17)', () {
    test('concurrent prepare shares one session; isWarmed/prewarm', () async {
      var playlistHits = 0;
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sub = upstream.listen((req) async {
        if (req.uri.path == '/index.m3u8') {
          playlistHits++;
          req.response
            ..headers.contentType = ContentType(
              'application',
              'vnd.apple.mpegurl',
            )
            ..write(
              '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
              '#EXTINF:6,\nseg1.ts\n#EXT-X-ENDLIST\n',
            );
        } else if (req.uri.path == '/seg1.ts') {
          req.response.add(List.filled(1024, 0x47));
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });
      addTearDown(() async {
        await sub.cancel();
        await upstream.close(force: true);
      });
      final origin = 'http://127.0.0.1:${upstream.port}/index.m3u8';
      const headers = {'User-Agent': 'UA'};

      // Detail-page prewarm racing the player's prepare().
      final warmed = HlsProxy.instance.prewarm(
        origin,
        headers: headers,
        isLive: false,
      );
      expect(warmed, isTrue);
      expect(HlsProxy.instance.isWarmed(origin, headers: headers), isTrue);
      final results = await Future.wait([
        HlsProxy.instance.prepare(origin, headers: headers, isLive: false),
        HlsProxy.instance.prepare(origin, headers: headers, isLive: false),
      ]);
      expect(results[0], isNotNull);
      expect(results[0]!.sessionId, results[1]!.sessionId);
      expect(playlistHits, 1);
      HlsProxy.instance.release(results[0]!.sessionId);
      expect(HlsProxy.instance.isWarmed(origin, headers: headers), isFalse);

      // Non-proxyable URL: DNS only, reports false.
      expect(
        HlsProxy.instance.prewarm(
          'https://cdn.example.com/token/abc',
          headers: const {},
          isLive: false,
        ),
        isFalse,
      );
      // DNS helpers tolerate junk.
      HlsProxy.instance.warmDnsForUrls(['not a url', '']);
    });
  });
}
