import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/html_dom.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/parsers/xpath_engine.dart';
import 'package:mochiplay/services/error_log.dart';
import 'package:mochiplay/services/hls_proxy.dart';
import 'package:mochiplay/services/pan139_self.dart';
import 'package:mochiplay/services/playback_manager.dart';
import 'package:mochiplay/services/site_health.dart';
import 'package:mochiplay/services/user_source_http.dart';
import 'package:mochiplay/widgets/glass.dart';

void main() {
  group('fingerprint cache + sort decoration', () {
    test('fingerprint stable and cached per instance', () {
      final site = VodSite(
        key: 'k',
        name: 'n',
        api: 'csp_X',
        type: 3,
        ext: '{"a":1}',
      );
      final first = site.fingerprint;
      expect(site.fingerprint, first);
      expect(first, startsWith('fp:'));
    });

    test('sortSitesByHealth order unchanged', () {
      VodSite s(String key) =>
          VodSite(key: key, name: key, api: 'https://x/$key', type: 1);
      final sites = [s('a'), s('b'), s('c')];
      final health = {
        'a': const SiteHealth(
          level: SiteHealthLevel.noResource,
          checkedAt: null,
        ),
        'b': const SiteHealth(
          level: SiteHealthLevel.playable,
          checkedAt: null,
          latencyMs: 900,
        ),
        'c': const SiteHealth(
          level: SiteHealthLevel.playable,
          checkedAt: null,
          latencyMs: 100,
        ),
      };
      // Freshness: checkedAt null reads pending for all, so this
      // only pins stability, not tiers.
      final sorted = sortSitesByHealth(
        sites,
        favoriteKeys: {'c'},
        healthOf: (site) => health[site.key]!,
        now: DateTime(2026),
      );
      expect(sorted.first.key, 'c');
      expect(sorted.map((e) => e.key).toSet(), {'a', 'b', 'c'});
    });
  });

  group('139 expiry seconds normalisation', () {
    test('10-digit expiry read as seconds', () {
      final auth = pan139ParseAuthorization('pc:13800000000:a|b|c|1893456000')!;
      expect(auth.expiresAtMs, 1893456000000);
      expect(
        pan139RefreshDecision(auth, now: DateTime(2026)),
        Pan139RefreshDecision.notNeeded,
      );
    });
    test('past expiry is expired', () {
      final auth = pan139ParseAuthorization(
        'pc:13800000000:a|b|c|1000000000000',
      )!;
      expect(
        pan139RefreshDecision(auth, now: DateTime(2026)),
        Pan139RefreshDecision.expired,
      );
    });
  });

  group('mpv op queue + acquire serial', () {
    test('coalesces pending seeks, keeps play order', () async {
      final q = MpvOpQueue();
      final log = <String>[];
      final gate = Completer<void>();
      q.enqueue(() async {
        await gate.future;
        log.add('first');
      });
      q.enqueue(() async => log.add('seek1'), coalesceKey: 'seek');
      q.enqueue(() async => log.add('seek2'), coalesceKey: 'seek');
      q.enqueue(() async => log.add('pause'));
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(log, ['first', 'seek2', 'pause']);
    });

    test('failing op does not break queue', () async {
      final q = MpvOpQueue();
      final log = <String>[];
      q.enqueue(() async => throw Exception('x'));
      q.enqueue(() async => log.add('after'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(log, ['after']);
    });

    test('concurrent acquires serialise, last wins', () async {
      final m = PlaybackManager.forTest();
      final order = <String>[];
      final a = m.acquire(
        onStop: () async {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          order.add('stopA');
        },
      );
      final b = m.acquire(onStop: () async => order.add('stopB'));
      final tokenA = await a;
      final tokenB = await b;
      expect(m.isActive(tokenB), isTrue);
      expect(m.isActive(tokenA), isFalse);
      expect(order, ['stopA']);
    });
  });

  group('hls session id', () {
    test('128-bit hex, unique', () {
      final a = HlsProxy.newSessionId();
      final b = HlsProxy.newSessionId();
      expect(a.length, 32);
      expect(RegExp(r'^[0-9a-f]{32}$').hasMatch(a), isTrue);
      expect(a, isNot(b));
    });
  });

  group('host circuit breaker', () {
    test('opens after threshold, half-open after TTL', () {
      final cb = HostCircuitBreaker(
        failureThreshold: 3,
        openTtl: const Duration(seconds: 60),
      );
      final t0 = DateTime(2026);
      for (var i = 0; i < 3; i++) {
        cb.recordFailure('Example.COM', now: t0);
      }
      expect(cb.isOpen('example.com', now: t0), isTrue);
      expect(
        cb.isOpen('example.com', now: t0.add(const Duration(seconds: 61))),
        isFalse,
      );
      cb.recordFailure('example.com', now: t0.add(const Duration(seconds: 61)));
      expect(
        cb.isOpen('example.com', now: t0.add(const Duration(seconds: 62))),
        isTrue,
      );
      cb.recordSuccess('example.com');
      expect(cb.isOpen('example.com', now: t0), isFalse);
    });
    test('4xx is not a host failure, 5xx/429 are', () {
      expect(hostFailureStatus(404), isFalse);
      expect(hostFailureStatus(403), isFalse);
      expect(hostFailureStatus(500), isTrue);
      expect(hostFailureStatus(429), isTrue);
    });
  });

  group('headers extras', () {
    test('host + wildcard matching', () {
      const extras = TvBoxConfigExtras(
        headers: [
          {
            'host': 'example.com',
            'header': {'Referer': 'https://example.com/'},
          },
          {
            'host': '*.cdn.com',
            'header': {'User-Agent': 'UA'},
          },
        ],
      );
      expect(extras.headersForHost('example.com')['Referer'], isNotNull);
      expect(extras.headersForHost('a.cdn.com')['User-Agent'], 'UA');
      expect(extras.headersForHost('other.com'), isEmpty);
    });
  });

  group('xpath paren + axes', () {
    final doc = parseHtml(
      '<html><body>'
      '<div class="a"><span>1</span><span>2</span></div>'
      '<div class="b"><span>3</span></div>'
      '<p>tail</p>'
      '</body></html>',
    );
    test('(//span)[2] is global position', () {
      expect(XPath.stringValue('(//span)[2]', doc), '2');
      expect(XPath.stringValue('(//span)[last()]', doc), '3');
      expect(XPath.stringValue('(//div)[2]/span', doc), '3');
    });
    test('//span[1] stays per-parent', () {
      final values = XPath.evaluate('//span[1]', doc);
      expect(values.length, 2);
    });
    test('ancestor-or-self / following / preceding', () {
      final span = XPath.elements('//div[@class="a"]/span[1]', doc).first;
      expect(XPath.evaluate('ancestor-or-self::div', span).length, 1);
      expect(XPath.stringValue('following::p', span), 'tail');
      final p = XPath.elements('//p', doc).first;
      expect(XPath.evaluate('preceding::span', p).length, 3);
    });
  });

  group('log redaction', () {
    test('cookie/token/bearer/pc/signed-url redacted', () {
      final out = ErrorLog.redactSecrets(
        'Cookie: abc123secret; Authorization=Bearer xyz987654321 '
        'pc:13800000000:tok|a|b|123 https://x/y?token=deadbeef&ok=1',
      );
      expect(out, isNot(contains('abc123secret')));
      expect(out, isNot(contains('xyz987654321')));
      expect(out, isNot(contains('tok|a')));
      expect(out, isNot(contains('deadbeef')));
      expect(out, contains('ok=1'));
    });
  });

  group('poster negative cache', () {
    test('failure remembered within TTL', () {
      final t0 = DateTime(2026);
      notePosterFailure('https://x/dead.jpg', now: t0);
      expect(posterRecentlyFailed('https://x/dead.jpg', now: t0), isTrue);
      expect(
        posterRecentlyFailed(
          'https://x/dead.jpg',
          now: t0.add(const Duration(minutes: 11)),
        ),
        isFalse,
      );
    });
  });
}
