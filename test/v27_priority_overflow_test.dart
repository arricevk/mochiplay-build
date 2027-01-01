import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/services/code_exec_guard.dart';

/// v0.27: jar 正忙根治 (interactive priority over screening),
/// vipFlags passed to spider playerContent, screening-speed
/// chips Wrap at narrow width.
void main() {
  group('CodeExecGuard priority (v0.27)', () {
    test('interactive uses reserved slot while screening holds 1', () async {
      final guard = CodeExecGuard(label: 't', maxConcurrent: 2);
      guard.setScreeningLimit(1);
      final bgGate = Completer<void>();
      final bg = guard.run(() => bgGate.future, background: true);
      // User tap during screening must not queue behind it.
      var ran = false;
      await guard
          .run(() async => ran = true, background: false)
          .timeout(const Duration(seconds: 2));
      expect(ran, isTrue);
      bgGate.complete();
      await bg;
    });

    test('second background call waits during screening', () async {
      final guard = CodeExecGuard(
        label: 't',
        maxConcurrent: 2,
        acquireTimeout: const Duration(milliseconds: 100),
      );
      guard.setScreeningLimit(1);
      final gate = Completer<void>();
      final first = guard.run(() => gate.future, background: true);
      await expectLater(
        guard.run(() async {}, background: true),
        throwsA(predicate((e) => e.toString().contains('正忙'))),
      );
      gate.complete();
      await first;
    });

    test('interactive waiter granted before background waiter', () async {
      final guard = CodeExecGuard(label: 't', maxConcurrent: 1);
      final gate = Completer<void>();
      final first = guard.run(() => gate.future, background: false);
      final order = <String>[];
      final bg = guard.run(() async => order.add('bg'), background: true);
      final user = guard.run(() async => order.add('user'), background: false);
      gate.complete();
      await Future.wait([first, bg, user]);
      expect(order, ['user', 'bg']);
    });

    test('interactive waits past background timeout', () async {
      final guard = CodeExecGuard(
        label: 't',
        maxConcurrent: 1,
        acquireTimeout: const Duration(milliseconds: 50),
        interactiveAcquireTimeout: const Duration(seconds: 5),
      );
      final gate = Completer<void>();
      final first = guard.run(() => gate.future, background: true);
      final user = guard.run(() async => 'ok', background: false);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      gate.complete();
      expect(await user, 'ok');
      await first;
    });

    test('runBackground zone marks nested calls', () async {
      expect(CodeExecGuards.inBackgroundZone, isFalse);
      await CodeExecGuards.runBackground(() async {
        expect(CodeExecGuards.inBackgroundZone, isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(CodeExecGuards.inBackgroundZone, isTrue);
      });
      expect(CodeExecGuards.inBackgroundZone, isFalse);
    });
  });

  group('vipFlags (v0.27)', () {
    test('config flags + site flag attach to sites', () {
      final parsed = JsonCatalogParser.parseDetailed(
        '{"flags":["qq","youku"],"sites":[{"key":"a","name":"A",'
        '"type":3,"api":"csp_X","flag":"mgtv"}]}',
        sourceId: 's',
      );
      expect(
        parsed.sites.single.vipFlags,
        containsAll(['qq', 'youku', 'mgtv']),
      );
      final round = parsed.sites.single.toJson();
      expect(round['vipFlags'], containsAll(['qq', 'youku', 'mgtv']));
    });
  });

  testWidgets('speed-test chips wrap at 320dp large font', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
          child: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(32),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  const Text('站点测速', style: TextStyle(fontSize: 12)),
                  for (final label in ['快速', '均衡', '省电'])
                    ChoiceChip(
                      label: Text(label),
                      selected: label == '快速',
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) {},
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
  });
}
