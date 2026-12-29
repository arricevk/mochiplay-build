import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/code_exec_guard.dart';
import 'package:mochiplay/services/pan_config_sync.dart';

/// v0.28.23 fluency: pan-channel ensure throttling and the
/// shortened background queue wait.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory appDir;
  late Directory cacheDir;

  setUp(() async {
    appDir = await Directory.systemTemp.createTemp('smooth_v2823_app');
    cacheDir = Directory('${appDir.path}/cache')..createSync();
    PanConfigSync.rootsOverrideForTest = PanChannelRoots(
      cacheDir: cacheDir.path,
      appDir: appDir.path,
    );
    PanConfigSync.setForTest({'quark': '__pus=A; __puus=B'});
  });

  tearDown(() async {
    PanConfigSync.resetForTest();
    if (appDir.existsSync()) await appDir.delete(recursive: true);
  });

  test('ensure throttles repeat full syncs within 5min (v0.28.35)', () {
    final t0 = DateTime(2026, 12, 28, 23);
    final first = PanConfigSync.ensureBeforeSpiderCall(now: t0);
    expect(first, isNotNull);
    // Corrupt a channel file: a throttled ensure must NOT repair
    // it (proves the full rewrite was skipped), a stale one must.
    final cookie = File('${appDir.path}/files/TV/.quarkcookie');
    expect(cookie.existsSync(), isTrue);
    cookie.writeAsStringSync('corrupted');
    PanConfigSync.ensureBeforeSpiderCall(
      now: t0.add(const Duration(seconds: 5)),
    );
    expect(cookie.readAsStringSync(), 'corrupted');
    PanConfigSync.ensureBeforeSpiderCall(
      now: t0.add(const Duration(seconds: 301)),
    );
    expect(cookie.readAsStringSync(), contains('__pus=A'));
  });

  test('credential change re-arms ensure immediately', () {
    final t0 = DateTime(2026, 12, 28, 23);
    PanConfigSync.ensureBeforeSpiderCall(now: t0);
    final cookie = File('${appDir.path}/files/TV/.quarkcookie');
    cookie.writeAsStringSync('corrupted');
    PanConfigSync.setForTest({'quark': '__pus=C; __puus=D'});
    // Signature differs: even inside the window it re-runs.
    PanConfigSync.ensureBeforeSpiderCall(
      now: t0.add(const Duration(seconds: 5)),
    );
    expect(cookie.readAsStringSync(), contains('__pus=C'));
  });

  test('jar background queue wait is 6s', () {
    expect(CodeExecGuards.jar.acquireTimeout, const Duration(seconds: 6));
    expect(
      CodeExecGuards.jar.interactiveAcquireTimeout,
      const Duration(seconds: 45),
    );
  });
}
