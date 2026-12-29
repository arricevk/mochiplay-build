import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/code_exec_guard.dart';
import 'package:mochiplay/services/crash_marker.dart';
import 'package:mochiplay/services/pan_config_sync.dart';

void main() {
  group('CodeExecGuard keyed serialisation (v0.28.11)', () {
    test('same jar key never overlaps, different key may', () async {
      final guard = CodeExecGuard(label: 'spider jar');
      final order = <String>[];
      final gate = Completer<void>();
      final first = guard.run(() async {
        order.add('a1-start');
        await gate.future;
        order.add('a1-end');
      }, key: 'jar:A');
      final second = guard.run(() async {
        order.add('a2-start');
      }, key: 'jar:A');
      final other = guard.run(() async {
        order.add('b-start');
      }, key: 'jar:B');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // B (different jar) ran; A2 still waits for A1.
      expect(order, contains('b-start'));
      expect(order, isNot(contains('a2-start')));
      gate.complete();
      await Future.wait([first, second, other]);
      expect(order.indexOf('a2-start'), greaterThan(order.indexOf('a1-end')));
    });

    test('interactive waiter jumps background queue for same key', () async {
      final guard = CodeExecGuard(label: 'spider jar');
      final order = <String>[];
      final gate = Completer<void>();
      final running = guard.run(() async {
        await gate.future;
        order.add('running-end');
      }, key: 'jar:A', background: true);
      final bg = guard.run(() async {
        order.add('bg');
      }, key: 'jar:A', background: true);
      final user = guard.run(() async {
        order.add('user');
      }, key: 'jar:A');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      gate.complete();
      await Future.wait([running, bg, user]);
      expect(order, ['running-end', 'user', 'bg']);
    });
  });

  group('CrashMarker (v0.28.11)', () {
    late Directory dir;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('crash_marker_test');
      CrashMarker.debugFileOverride = File('${dir.path}/marker.json');
    });
    tearDown(() {
      CrashMarker.debugFileOverride = null;
      dir.deleteSync(recursive: true);
    });

    test('leftover marker survives, end clears only own step', () {
      CrashMarker.begin('site', 'k1', '王二小', 'home');
      CrashMarker.stage('site', 'k1', 'home-list');
      CrashMarker.end('site', 'other');
      final leftover = CrashMarker.takeLeftover();
      expect(leftover?.kind, 'site');
      expect(leftover?.name, '王二小');
      expect(leftover?.stage, 'home-list');
      expect(CrashMarker.peek(), isNull);
    });

    test('finished step leaves no marker', () {
      CrashMarker.begin('source', 's1', '多仓', 'download');
      CrashMarker.end('source', 's1');
      expect(CrashMarker.takeLeftover(), isNull);
    });
  });

  group('PanConfigSync storm guards (v0.28.11)', () {
    tearDown(() {
      PanConfigSync.resetForTest();
      PanConfigSync.sessionRefresher = null;
    });

    test('non-authoritative empty update keeps credentials', () {
      PanConfigSync.setForTest({'quark': '__pus=a; __puus=b'});
      PanConfigSync.update(const [], authoritative: false);
      expect(PanConfigSync.credentialFor('quark'), '__pus=a; __puus=b');
      // Authoritative empty (real logout) still clears.
      PanConfigSync.update(const []);
      expect(PanConfigSync.hasAny, isFalse);
    });

    test('rewriteSyncFile throttles nonce bumps, force bypasses', () {
      PanConfigSync.setForTest({'quark': '__pus=a; __puus=b'});
      final t0 = DateTime(2026, 12, 28, 11, 44);
      PanConfigSync.rewriteSyncFile(now: t0);
      final nonce1 = PanConfigSync.preferenceMap()['_mochi_sync_nonce'];
      PanConfigSync.rewriteSyncFile(now: t0.add(const Duration(seconds: 5)));
      expect(PanConfigSync.preferenceMap()['_mochi_sync_nonce'], nonce1);
      PanConfigSync.rewriteSyncFile(
        now: t0.add(const Duration(seconds: 5)),
        force: true,
      );
      expect(
        PanConfigSync.preferenceMap()['_mochi_sync_nonce'],
        isNot(nonce1),
      );
    });

    test('concurrent session refresh shares one run', () async {
      PanConfigSync.setForTest({'quark': '__pus=a; __puus=b'});
      var calls = 0;
      PanConfigSync.sessionRefresher = (driveId) async {
        calls++;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        return true;
      };
      final results = await Future.wait([
        PanConfigSync.refreshSession('quark'),
        PanConfigSync.refreshSession('quark'),
        PanConfigSync.refreshSession('quark'),
      ]);
      expect(results, [true, true, true]);
      expect(calls, 1);
    });

    test('update with account still syncs (sanity)', () {
      PanConfigSync.update([
        const CloudAccount(kind: CloudKind.quark, credential: '__pus=a'),
      ]);
      expect(PanConfigSync.credentialFor('quark'), '__pus=a');
    });
  });
}
