import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/code_exec_guard.dart';
import 'package:mochiplay/services/error_log.dart';

void main() {
  group('global jar serialisation (v0.28.17)', () {
    test('shared jar guard cap is 1, drpy stays 2', () {
      expect(CodeExecGuards.jar.maxConcurrent, 1);
      expect(CodeExecGuards.jar.effectiveMaxConcurrent, 1);
      expect(CodeExecGuards.drpy.maxConcurrent, 2);
    });

    test('different jar keys never overlap at cap 1', () async {
      final guard = CodeExecGuard(label: 'spider jar', maxConcurrent: 1);
      final order = <String>[];
      final gate = Completer<void>();
      final first = guard.run(() async {
        order.add('a-start');
        await gate.future;
        order.add('a-end');
      }, key: 'jar:A');
      final second = guard.run(() async {
        order.add('b-start');
      }, key: 'jar:B');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(order, ['a-start']);
      gate.complete();
      await Future.wait([first, second]);
      expect(order, ['a-start', 'a-end', 'b-start']);
    });

    test('epoch bump drops queued interactive call, body never runs',
        () async {
      final guard = CodeExecGuards.jar;
      final gate = Completer<void>();
      var staleRan = false;
      final running = guard.run(() => gate.future,
          key: 'jar:A', epoch: CodeExecGuards.jarEpoch);
      final queued = guard.run(() async {
        staleRan = true;
      }, key: 'jar:B', epoch: CodeExecGuards.jarEpoch);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      CodeExecGuards.bumpJarEpoch();
      await expectLater(queued, throwsA(isA<StaleSpiderCallException>()));
      expect(staleRan, isFalse);
      gate.complete();
      await running;
    });

    test('background waiter survives epoch bump', () async {
      final guard = CodeExecGuards.jar;
      final gate = Completer<void>();
      var bgRan = false;
      final running = guard.run(() => gate.future, key: 'jar:A');
      final queued = guard.run(() async {
        bgRan = true;
      }, key: 'jar:B', background: true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      CodeExecGuards.bumpJarEpoch();
      gate.complete();
      await Future.wait([running, queued]);
      expect(bgRan, isTrue);
    });
  });

  group('native crash log merge (v0.28.17)', () {
    late Directory dir;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('native_crash_test');
      ErrorLog.debugNativeCrashFileOverride =
          File('${dir.path}/mochiplay_errors.log');
    });
    tearDown(() {
      ErrorLog.debugNativeCrashFileOverride = null;
      dir.deleteSync(recursive: true);
    });

    test('merges and truncates native file, once', () {
      final native = ErrorLog.debugNativeCrashFileOverride!;
      native.writeAsStringSync('NativeCrash thread=main boom\n---\n');
      final merged = ErrorLog.mergeNativeCrashLog();
      expect(merged, contains('NativeCrash'));
      expect(native.readAsStringSync(), isEmpty);
      expect(ErrorLog.mergeNativeCrashLog(), isEmpty);
    });

    test('missing native file is a no-op', () {
      expect(ErrorLog.mergeNativeCrashLog(), isEmpty);
    });
  });

  group('native guards wired (source assertions)', () {
    test('MainActivity crash log writes codeCacheDir', () {
      final src = File(
        'android/app/src/main/kotlin/com/zephyr/mochiplay/MainActivity.kt',
      ).readAsStringSync();
      expect(src, contains('NativeCrashLogHandler(codeCacheDir'));
      expect(src, contains('codeCacheDir,\n                    "PreviousExit"'));
    });

    test('SpiderJarEngine global lock + seed-only stale', () {
      final src = File(
        'android/app/src/main/kotlin/com/zephyr/mochiplay/SpiderJarEngine.kt',
      ).readAsStringSync();
      expect(src, contains('globalSpiderLock'));
      expect(src, contains('panKnownKeys.all'));
      expect(src, contains('values.size > 1'));
    });
  });
}
