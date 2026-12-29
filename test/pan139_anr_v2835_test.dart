import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/code_exec_guard.dart';
import 'package:mochiplay/services/pan_config_sync.dart';
import 'package:mochiplay/services/user_source_http.dart';

void main() {
  group('139 shareId normalisation (v0.28.35)', () {
    test('bare, glued, url and fragment forms', () {
      expect(Mobile139Driver.normalizeShareId('abc123XYZ'), 'abc123XYZ');
      expect(Mobile139Driver.normalizeShareId('abc123XYZ|pw12'), 'abc123XYZ');
      final host = 'yun.139' '.com';
      expect(
        Mobile139Driver.normalizeShareId(
          'https://$host/shareweb/#/w/i/abc123XYZ',
        ),
        'abc123XYZ',
      );
      expect(
        Mobile139Driver.normalizeShareId(
          'https://$host/shareweb/?linkID=abc123XYZ',
        ),
        'abc123XYZ',
      );
      expect(Mobile139Driver.normalizeShareId('  '), '');
    });
  });

  group('friendly error keeps interface detail (v0.28.35)', () {
    test('no-direct-link keeps code tail', () {
      final msg = humanizeNetworkError(
        'Exception: 移动云盘分享解析未返回直链（shareIdLen=12）：'
        'dlFromOutLinkV3 code=40301 登录失效',
      );
      expect(msg, contains('code=40301'));
      expect(msg, contains('shareIdLen=12'));
    });
  });

  group('background pause during interaction (v0.28.35)', () {
    test(
      'background does not start while interactive runs or pauses',
      () async {
        final guard = CodeExecGuard(
          label: 'test',
          maxConcurrent: 2,
          interactivePause: const Duration(milliseconds: 120),
          acquireTimeout: const Duration(seconds: 2),
        );
        final blocker = Completer<void>();
        final interactive = guard.run(() => blocker.future);
        var bgRan = false;
        final bg = guard.run(() async => bgRan = true, background: true);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(bgRan, isFalse, reason: 'interactive running');
        blocker.complete();
        await interactive;
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(bgRan, isFalse, reason: 'post-interaction pause');
        await bg;
        expect(bgRan, isTrue);
      },
    );

    test('background queue cap drops excess', () async {
      final guard = CodeExecGuard(
        label: 'test',
        maxConcurrent: 1,
        maxBackgroundQueued: 1,
        acquireTimeout: const Duration(seconds: 2),
      );
      final blocker = Completer<void>();
      final first = guard.run(() => blocker.future, background: true);
      final second = guard.run(() async {}, background: true);
      await expectLater(
        guard.run(() async {}, background: true),
        throwsA(isA<Exception>()),
      );
      blocker.complete();
      await Future.wait([first, second]);
    });
  });

  test('pan-channels throttle is minutes, not seconds', () {
    expect(PanConfigSync.ensureThrottle, const Duration(minutes: 5));
  });
}
