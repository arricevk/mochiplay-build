import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/error_log.dart';

/// v0.24 路C: native crash surface + diagnostics. Dart-side
/// behaviour (ErrorLog throttle / export header) is tested
/// directly; Kotlin guards are source-asserted (no Android
/// runtime in flutter test), same style as other guard tests.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ErrorLog same-kind throttle (v0.24)', () {
    setUp(ErrorLog.resetThrottleForTesting);

    test('one entry per kind per 10s, other kinds unaffected', () {
      final t0 = DateTime(2026, 12, 27, 12);
      expect(ErrorLog.claimRecordSlot('FlutterError', t0), isTrue);
      expect(
        ErrorLog.claimRecordSlot(
          'FlutterError',
          t0.add(const Duration(seconds: 3)),
        ),
        isFalse,
      );
      expect(
        ErrorLog.claimRecordSlot(
          'FlutterError',
          t0.add(const Duration(seconds: 9)),
        ),
        isFalse,
      );
      // Different kind is not throttled by FlutterError's slot.
      expect(
        ErrorLog.claimRecordSlot('Zone', t0.add(const Duration(seconds: 3))),
        isTrue,
      );
      // Window elapsed: records again.
      expect(
        ErrorLog.claimRecordSlot(
          'FlutterError',
          t0.add(const Duration(seconds: 10)),
        ),
        isTrue,
      );
    });
  });

  group('ErrorLog export header (v0.24)', () {
    test('carries app version and device', () {
      final text = ErrorLog.buildExportText(
        log: 'boom',
        version: '0.24.0 (24)',
        device: 'HONOR ABC Android 15 (SDK 35)',
        now: DateTime(2026, 12, 27),
      );
      expect(text, contains('App 版本：0.24.0 (24)'));
      expect(text, contains('机型：HONOR ABC Android 15 (SDK 35)'));
      expect(text, contains('boom'));
    });

    test('missing version/device degrade to 未知, never crash', () {
      final text = ErrorLog.buildExportText(log: '暂无错误记录');
      expect(text, contains('App 版本：未知'));
      expect(text, contains('机型：未知'));
    });
  });

  group('Kotlin crash guards are wired (source assertions)', () {
    String read(String name) =>
        File('android/app/src/main/kotlin/com/zephyr/mochiplay/$name')
            .readAsStringSync();

    test('Sniff/CloudLogin handle renderer death', () {
      for (final name in ['SniffActivity.kt', 'CloudLoginActivity.kt']) {
        final src = read(name);
        expect(src, contains('onRenderProcessGone'), reason: name);
        expect(src, contains('destroyWebView()'), reason: name);
        expect(src, contains('removeView(webView)'), reason: name);
        expect(src, contains('webView.onPause()'), reason: name);
      }
    });

    test('Spider waiter is off the dispatch pool, caches capped', () {
      final src = read('SpiderJarEngine.kt');
      expect(src, contains('waiterScheduler'));
      expect(src, contains('MAX_INSTANCES = 64')); // v0.28.18 raised
      expect(src, contains('MAX_LOADERS = 64')); // v0.28.18 raised
      expect(src, contains('instanceLocks.clear()'));
      expect(src, contains('MAX_PROXY_BODY_BYTES'));
    });

    test('Drpy sessions capped at 3, store capped, current replied', () {
      final src = read('DrpyJsEngine.kt');
      expect(src, contains('MAX_SESSIONS = 3'));
      expect(src, contains('MAX_STORE_CHARS'));
      expect(src, contains('session.current?.error(message)'));
    });

    test('MainActivity: exit info, capped IO pick, launch guard', () {
      final src = read('MainActivity.kt');
      expect(src, contains('getHistoricalProcessExitReasons'));
      expect(src, contains('MAX_PICK_BYTES'));
      expect(src, contains('launchForResult'));
      expect(src, contains('ioExecutor'));
      // No unbounded main-thread readBytes left in pickFile path.
      expect(src, isNot(contains('it.readBytes()')));
    });

    test('DownloadService handles FGS timeout', () {
      final src = read('DownloadService.kt');
      expect(src, contains('onTimeout(startId: Int, fgsType: Int)'));
      expect(src, contains('foregroundRunning = false'));
    });
  });
}
