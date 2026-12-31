import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/services/playback_fallback.dart';

ParseInterface _p(
  String name,
  String url, {
  int type = 1,
  List<String> flags = const [],
  String sourceId = '',
}) => ParseInterface(
  name: name,
  url: url,
  type: type,
  flags: flags,
  sourceId: sourceId,
);

ParseInterface _normal(
  String name, {
  int type = 1,
  List<String> flags = const [],
}) => _p(name, 'https://$name.example/?url=', type: type, flags: flags);

const _page = 'https://site.example/play/1.html';

void main() {
  setUp(() {
    PlaybackFallbackStats.resetForTest();
    ParseInterfaceStats.shared.resetForTest();
  });

  group('aggregate marker recognition (v0.25)', () {
    test(
      'marker words with uniqueness suffix are aggregates, never callable',
      () {
        // Exact shapes from the user log that used to be requested as
        // URLs and fail with "No host specified in URI".
        final cases = <String, ParseKind>{
          'DemoYlvgiJCkcA4WI4GK9NQh': ParseKind.jsonAggregate,
          'WebYlvgiJCkcA4WI4GK9NQh': ParseKind.webAggregate,
          'ParallelYlvgiJCkcA4WI4GK9NQh': ParseKind.parallel,
          'SequenceYlvgiJCkcA4WI4GK9NQh': ParseKind.sequence,
          'Demo': ParseKind.jsonAggregate,
          'Web': ParseKind.webAggregate,
          'Parallel': ParseKind.parallel,
          'Sequence': ParseKind.sequence,
          'SuperParse': ParseKind.parallel,
        };
        cases.forEach((url, kind) {
          final p = _p('聚合', url, type: 3);
          expect(p.kind, kind, reason: url);
          expect(p.isAggregate, isTrue, reason: url);
          expect(p.isCallable, isFalse, reason: url);
        });
      },
    );

    test('type semantics: 0/1 ordinary, 2 batch, 3 aggregate', () {
      expect(_normal('web0', type: 0).kind, ParseKind.normal);
      expect(_normal('web0', type: 0).isCallable, isTrue);
      // type:1 with a real URL is the ordinary Json interface —
      // it must NOT be misread as a Json aggregate.
      expect(_normal('json1', type: 1).kind, ParseKind.normal);
      expect(_normal('json1', type: 1).isCallable, isTrue);
      expect(_p('并发', 'Parallel', type: 2).kind, ParseKind.parallel);
      expect(_p('轮询', 'Sequence', type: 2).kind, ParseKind.sequence);
      expect(_p('聚合', 'Demo', type: 3).kind, ParseKind.jsonAggregate);
      expect(_p('聚合', 'Web', type: 3).kind, ParseKind.webAggregate);
      // Marker wins even if a fork stamps the wrong type.
      expect(_p('聚合', 'DemoXYZ', type: 0).isAggregate, isTrue);
      // Ambiguous type with a real URL stays callable (some forks
      // use type:2 for a Json-extension interface).
      expect(_normal('ext2', type: 2).isCallable, isTrue);
      // Host-less junk is never callable.
      expect(_p('junk', 'not-a-url', type: 1).isCallable, isFalse);
      expect(_p('junk', '', type: 0).isCallable, isFalse);
    });
  });

  group('dedupe (v0.25)', () {
    test('same URL / same name+host collapse, flags merged', () {
      final out = dedupeParseInterfaces([
        _p(
          '甲',
          'https://a.example/jx?url=',
          flags: const ['qq'],
          sourceId: 's1',
        ),
        // Same URL, other source/name: duplicate, flag merged in.
        _p(
          '甲副本',
          'https://a.example/jx?url=',
          flags: const ['youku'],
          sourceId: 's2',
        ),
        // Same name + host/path, different query key: duplicate.
        _p('甲', 'https://a.example/jx?key=2&url=', sourceId: 's3'),
        // Same name, different host: a mirror, kept.
        _p('甲', 'https://b.example/jx?url=', sourceId: 's4'),
        // Aggregate markers dedupe by kind whatever the suffix.
        _p('聚合', 'DemoAAA', type: 3),
        _p('聚合2', 'DemoBBB', type: 3),
        _p('并发', 'ParallelAAA', type: 2),
        // Junk dropped.
        _p('junk', 'no-host', type: 1),
      ]);
      expect(out.map((p) => p.url), [
        'https://a.example/jx?url=',
        'https://b.example/jx?url=',
        'DemoAAA',
        'ParallelAAA',
      ]);
      expect(out.first.flags, containsAll(['qq', 'youku']));
    });
  });

  group('planParses budget + ordering (v0.25)', () {
    test('120 configured interfaces plan to at most 8, markers expanded', () {
      final parses = <ParseInterface>[
        _p('Json聚合', 'DemoYlvgiJCkcA4WI4GK9NQh', type: 3),
        _p('Web聚合', 'WebYlvgiJCkcA4WI4GK9NQh', type: 3),
        _p('Json并发', 'ParallelYlvgiJCkcA4WI4GK9NQh', type: 2),
        _p('Json轮询', 'SequenceYlvgiJCkcA4WI4GK9NQh', type: 2),
        for (var i = 1; i <= 116; i++) _normal('p$i'),
      ];
      final plan = PlaybackFallbackChain.planParses(parses, '');
      expect(plan.interfaces, hasLength(kParseMaxAttempts));
      expect(plan.interfaces.every((p) => p.isCallable), isTrue);
      expect(plan.aggregateCount, 4);
      expect(plan.callableCount, 116);
      expect(plan.cappedCount, 108);
      expect(plan.strategy, ParseStrategy.parallel);
      expect(plan.summary, contains('聚合标记 4 个已展开'));
    });

    test('Demo pool (type1) ahead of Web (type0); Web marker flips it', () {
      final normals = [_normal('webA', type: 0), _normal('jsonA', type: 1)];
      final demo = PlaybackFallbackChain.planParses([
        _p('聚合', 'Demo', type: 3),
        ...normals,
      ], '');
      expect(demo.interfaces.map((p) => p.name), ['jsonA', 'webA']);
      expect(demo.strategy, ParseStrategy.hedged);
      final web = PlaybackFallbackChain.planParses([
        _p('聚合', 'Web', type: 3),
        ...normals,
      ], '');
      expect(web.interfaces.map((p) => p.name), ['webA', 'jsonA']);
    });

    test('lone Sequence marker plans sequential strategy', () {
      final plan = PlaybackFallbackChain.planParses([
        _p('轮询', 'Sequence', type: 2),
        _normal('a'),
        _normal('b'),
      ], '');
      expect(plan.strategy, ParseStrategy.sequence);
      expect(plan.interfaces, hasLength(2));
    });

    test('flag match + success rate decide who gets the 8 slots', () {
      final stats = ParseInterfaceStats();
      final proven = _normal('proven');
      final bad = _normal('bad');
      for (var i = 0; i < 5; i++) {
        stats.record(proven, ok: true);
        stats.record(bad, ok: false);
      }
      final flagBad = _normal('flagBad', flags: const ['youku']);
      stats.record(flagBad, ok: false);
      final parses = [
        bad,
        for (var i = 1; i <= 10; i++) _normal('u$i'),
        proven,
        flagBad,
      ];
      final plan = PlaybackFallbackChain.planParses(
        parses,
        'youku',
        stats: stats,
      );
      expect(plan.interfaces, hasLength(8));
      // Flag tier first despite its bad record, then proven, then
      // untried; known-bad is squeezed out of the cap entirely.
      expect(plan.interfaces.first.name, 'flagBad');
      expect(plan.interfaces[1].name, 'proven');
      expect(plan.interfaces.map((p) => p.name), isNot(contains('bad')));
    });

    test('defaults are single-digit requests inside ~12s', () {
      final chain = PlaybackFallbackChain();
      expect(chain.parseMaxAttempts, 8);
      expect(chain.parseBudget, const Duration(seconds: 12));
      expect(kParseMaxAttempts, lessThan(10));
      expect(kParseBudget.inSeconds, inInclusiveRange(10, 15));
    });
  });

  group('chain execution (v0.25)', () {
    test('100+ interfaces: exactly 8 requests, no marker requested, '
        'one summary attempt', () async {
      final called = <String>[];
      final chain = PlaybackFallbackChain(
        parses: [
          _p('Json聚合', 'DemoYlvgiJCkcA4WI4GK9NQh', type: 3),
          _p('Web聚合', 'WebYlvgiJCkcA4WI4GK9NQh', type: 3),
          _p('Json并发', 'ParallelYlvgiJCkcA4WI4GK9NQh', type: 2),
          _p('Json轮询', 'SequenceYlvgiJCkcA4WI4GK9NQh', type: 2),
          for (var i = 1; i <= 116; i++) _normal('p$i'),
          // Duplicates of the first few, as nested configs produce.
          for (var i = 1; i <= 10; i++) _normal('p$i'),
        ],
        parseResolver: (parse, target) async {
          called.add(parse.url);
          throw Exception('HTTP 502');
        },
      );
      FallbackFailure? failure;
      try {
        await chain.resolve(rawUrl: _page, needsResolve: true);
      } on FallbackFailure catch (f) {
        failure = f;
      }
      expect(failure, isNotNull);
      expect(called, hasLength(8));
      expect(called.every((u) => u.startsWith('https://')), isTrue);
      expect(called.toSet(), hasLength(8)); // no interface twice
      final parseAttempts = failure!.attempts
          .where((a) => a.stage == FallbackStage.parseInterface)
          .toList();
      expect(parseAttempts, hasLength(1)); // summary only, no刷屏
      expect(parseAttempts.single.detail, contains('试了 8 个接口均未成功'));
      expect(parseAttempts.single.detail, contains('请求失败8'));
      expect(parseAttempts.single.detail, contains('总耗时'));
      // Per-interface detail survives only in rawDetail.
      expect(parseAttempts.single.rawDetail, contains('聚合标记 4 个已展开'));
      expect(failure.summary, isNot(contains('剩余')));
      expect(PlaybackFallbackStats.failureSnapshot()['解析接口'], 1);
    });

    test(
      'only aggregate markers configured: zero requests, clear error',
      () async {
        var calls = 0;
        final chain = PlaybackFallbackChain(
          parses: [
            _p('Json聚合', 'DemoXYZ', type: 3),
            _p('Json并发', 'ParallelXYZ', type: 2),
          ],
          parseResolver: (parse, target) async {
            calls++;
            return (url: 'https://cdn.example/v.m3u8', headers: const <String, String>{});
          },
        );
        await expectLater(
          chain.resolve(rawUrl: _page, needsResolve: true),
          throwsA(
            isA<FallbackFailure>().having(
              (f) => f.summary,
              'summary',
              contains('只有聚合解析标记'),
            ),
          ),
        );
        expect(calls, 0);
      },
    );

    test('Sequence strategy is strictly one at a time', () async {
      var inFlight = 0;
      var maxInFlight = 0;
      final chain = PlaybackFallbackChain(
        parses: [
          _p('轮询', 'Sequence', type: 2),
          _normal('a'),
          _normal('b'),
          _normal('c'),
        ],
        parseHedgeDelay: const Duration(milliseconds: 5),
        parseResolver: (parse, target) async {
          inFlight++;
          maxInFlight = maxInFlight < inFlight ? inFlight : maxInFlight;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          inFlight--;
          throw Exception('HTTP 502');
        },
      );
      await expectLater(
        chain.resolve(rawUrl: _page, needsResolve: true),
        throwsA(isA<FallbackFailure>()),
      );
      expect(maxInFlight, 1);
    });

    test('Parallel strategy bursts instead of hedging', () async {
      final launched = <String>[];
      final gate = Completer<({String url, Map<String, String> headers})>();
      final chain = PlaybackFallbackChain(
        parses: [
          _p('并发', 'Parallel', type: 2),
          for (var i = 1; i <= 6; i++) _normal('p$i'),
        ],
        parseHedgeDelay: const Duration(seconds: 5),
        parseResolver: (parse, target) {
          launched.add(parse.name);
          return gate.future;
        },
      );
      final future = chain.resolve(rawUrl: _page, needsResolve: true);
      // Concurrency cap launched immediately, no hedge wait.
      expect(launched, hasLength(4));
      gate.complete((
        url: 'https://cdn.example/v.m3u8',
        headers: const <String, String>{},
      ));
      final r = await future;
      expect(r.stage, FallbackStage.parseInterface);
    });
  });

  group('config parsing (v0.25)', () {
    test('parses deduped at parse time, markers kept as strategy', () {
      final r = JsonCatalogParser.parseDetailed(
        jsonEncode({
          'sites': [
            {
              'key': 's',
              'name': '站',
              'type': 1,
              'api': 'https://s.example/api/',
            },
          ],
          'parses': [
            {'name': 'Json聚合', 'type': 3, 'url': 'DemoYlvgiJCkcA4WI4GK9NQh'},
            {'name': 'Json聚合副本', 'type': 3, 'url': 'DemoOTHER'},
            {
              'name': 'Json并发',
              'type': 2,
              'url': 'ParallelYlvgiJCkcA4WI4GK9NQh',
            },
            {'name': '甲', 'type': 1, 'url': 'https://a.example/?url='},
            {'name': '甲副本', 'type': 1, 'url': 'https://a.example/?url='},
            {'name': '乙', 'type': 0, 'url': 'https://b.example/?url='},
          ],
        }),
        sourceId: 'src',
      );
      expect(r.parses.map((p) => p.url), [
        'DemoYlvgiJCkcA4WI4GK9NQh',
        'ParallelYlvgiJCkcA4WI4GK9NQh',
        'https://a.example/?url=',
        'https://b.example/?url=',
      ]);
      expect(r.parses.where((p) => p.isCallable), hasLength(2));
      expect(r.notes.join(), contains('2 个聚合标记'));
    });
  });
}
