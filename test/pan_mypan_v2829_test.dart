import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/pages/player_page.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/pan_config_sync.dart';
import 'package:mochiplay/services/store.dart';
import 'package:mochiplay/widgets/cancellable_resolve_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  tearDown(() {
    PanConfigSync.resetForTest();
    PanConfigSync.sessionRefresher = null;
  });

  group('139 分形态 v0.28.29', () {
    const token = 'pc:13800000000:tok123';
    const cookie =
        'Os_SSo_Sid=x; authorization=Basic%20pc%3A13800000000%3Atok123; '
        'RMKEY=y';

    test('形态函数', () {
      expect(mobile139WexCredential(cookie), 'Basic $token;');
      expect(
        mobile139FullCookieCredential(cookie),
        'Os_SSo_Sid=x; authorization=Basic $token; RMKEY=y',
      );
      expect(mobile139SyncCredential(cookie), 'authorization=Basic%20$token');
      expect(mobile139WexCredential('Os_SSo_Sid=x'), '');
      expect(mobile139FullCookieCredential('Os_SSo_Sid=x'), '');
    });

    test('无 authorization 不同步（不再同步邮箱 cookie 充数）', () {
      PanConfigSync.update([
        const CloudAccount(
          kind: CloudKind.mobile139,
          credential: 'Os_SSo_Sid=x; RMKEY=y',
        ),
      ]);
      expect(PanConfigSync.credentialFor('mobile139'), '');
      expect(
        PanConfigSync.preferenceMap().containsKey('Wex_139_cookie'),
        isFalse,
      );
    });

    test('summary/selfCheck 139 长度不含值', () {
      PanConfigSync.update([
        const CloudAccount(kind: CloudKind.mobile139, credential: cookie),
      ]);
      final summary = PanConfigSync.syncSummary();
      expect(summary, contains('mobile139:len='));
      expect(summary, contains('authorization:len=${token.length}'));
      expect(summary, isNot(contains('tok123')));
      final report = PanConfigSync.selfCheckReport();
      expect(report, contains('凭据 mobile139'));
      expect(report, contains('Wex_ydyun_cookie'));
      expect(report, isNot(contains('tok123')));
    });
  });

  group('迅雷 v0.28.29', () {
    test('extra captcha/device/user 合并 + thunderCfg 别名超集', () {
      PanConfigSync.update([
        const CloudAccount(
          kind: CloudKind.xunlei,
          credential: '{"access_token":"at-secret","refresh_token":"rt"}',
          extra: {
            'captchaToken': 'cap-secret',
            'deviceId': 'dev-1',
            'userId': 'user-1',
          },
        ),
      ]);
      final map = PanConfigSync.preferenceMap();
      final cfg = jsonDecode(map['thunderCfg']!) as Map;
      expect(cfg['access_token'], 'at-secret');
      expect(cfg['accessToken'], 'at-secret');
      expect(cfg['token'], 'at-secret');
      expect(cfg['authorization'], 'Bearer at-secret');
      expect(cfg['refreshToken'], 'rt');
      expect(cfg['captcha_token'], 'cap-secret');
      expect(cfg['captchaToken'], 'cap-secret');
      expect(cfg['device_id'], 'dev-1');
      expect(cfg['deviceId'], 'dev-1');
      expect(cfg['deviceid'], 'dev-1');
      expect(cfg['user_id'], 'user-1');
      expect(cfg['userId'], 'user-1');
      expect(cfg['userid'], 'user-1');
      expect(map['Wex_thunder_token'], 'at-secret');
      expect(PanConfigSync.bareCredential('xunlei'), 'at-secret');
      final summary = PanConfigSync.syncSummary();
      expect(summary, contains('access:len=9'));
      expect(summary, contains('captcha:len=10'));
      expect(summary, contains('device:len=5'));
      expect(summary, contains('user:len=6'));
      expect(summary, isNot(contains('at-secret')));
      final report = PanConfigSync.selfCheckReport();
      expect(report, contains('凭据 xunlei'));
      expect(report, contains('thunderCfg'));
      expect(report, isNot(contains('at-secret')));
      expect(report, isNot(contains('cap-secret')));
    });

    test('无 access 无 refresh 不同步', () {
      PanConfigSync.update([
        const CloudAccount(
          kind: CloudKind.xunlei,
          credential: 'sessionid=abc; userid=123',
        ),
      ]);
      expect(PanConfigSync.credentialFor('xunlei'), '');
      expect(PanConfigSync.preferenceMap().containsKey('thunderCfg'), isFalse);
    });

    test('只有 refresh: Wex_thunder_token 留空不写整串 JSON', () {
      PanConfigSync.update([
        const CloudAccount(
          kind: CloudKind.xunlei,
          credential: '{"refresh_token":"rt-only","client_id":"cid"}',
        ),
      ]);
      final map = PanConfigSync.preferenceMap();
      expect(map['Wex_thunder_token'], '');
      final cfg = jsonDecode(map['thunderCfg']!) as Map;
      expect(cfg['refresh_token'], 'rt-only');
      expect(cfg.containsKey('access_token'), isFalse);
      expect(PanConfigSync.bareCredential('xunlei'), '');
    });

    test('credentialWarnings 迅雷字段长度不含值', () {
      final warnings = PanConfigSync.credentialWarnings(
        'xunlei',
        '{"access_token":"at-secret"}',
      );
      expect(warnings, hasLength(1));
      expect(warnings.single, contains('access:len=9'));
      expect(warnings.single, contains('captcha:len=0'));
      expect(warnings.single, isNot(contains('at-secret')));
      expect(
        PanConfigSync.credentialWarnings(
          'xunlei',
          '{"access_token":"a","captcha_token":"c","device_id":"d"}',
        ),
        isEmpty,
      );
    });
  });

  group('123 自举 v0.28.29', () {
    test('有账号密码无 token: canBootstrap + refreshSession 放行', () async {
      PanConfigSync.update([
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '13800000000',
          password: 'pw',
        ),
      ]);
      expect(PanConfigSync.credentialFor('pan123'), '');
      expect(PanConfigSync.canBootstrap('pan123'), isTrue);
      var refreshed = '';
      PanConfigSync.sessionRefresher = (driveId) async {
        refreshed = driveId;
        return true;
      };
      expect(await PanConfigSync.refreshSession('pan123'), isTrue);
      expect(refreshed, 'pan123');
    });

    test('无密码不自举', () async {
      PanConfigSync.update([
        const CloudAccount(kind: CloudKind.pan123, credential: '13800000000'),
      ]);
      expect(PanConfigSync.canBootstrap('pan123'), isFalse);
      PanConfigSync.sessionRefresher = (_) async => true;
      expect(await PanConfigSync.refreshSession('pan123'), isFalse);
    });

    test('summary 123 token 长度不含值', () {
      PanConfigSync.update([
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '13800000000',
          password: 'pw',
          extra: {'token': 'eyJsecret-token'},
        ),
      ]);
      final summary = PanConfigSync.syncSummary();
      expect(summary, contains('pan123:len=15[token:len=15]'));
      expect(summary, isNot(contains('eyJsecret')));
      expect(PanConfigSync.canBootstrap('pan123'), isFalse);
    });

    test('重登保存合并保留旧 extra token', () async {
      const channel = MethodChannel('mochiplay/secure_store');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => 'fake-cipher');
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      SharedPreferences.setMockInitialValues({});
      final state = AppState(Store(await SharedPreferences.getInstance()));
      await state.saveCloudAccount(
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '13800000000',
          password: 'pw',
          extra: {'token': 'eyJold-token'},
        ),
      );
      // Save-before-verify of a fresh password login: no extra.
      await state.saveCloudAccount(
        const CloudAccount(
          kind: CloudKind.pan123,
          credential: '13800000000',
          password: 'pw',
        ),
      );
      expect(state.cloudAccounts.single.extra['token'], 'eyJold-token');
      expect(PanConfigSync.credentialFor('pan123'), 'eyJold-token');
    });
  });

  group('登录同步 nonce v0.28.29', () {
    test('凭据变化 bump nonce，相同不 bump，登出 seed-only', () {
      PanConfigSync.update([
        const CloudAccount(kind: CloudKind.quark, credential: '__pus=a'),
      ]);
      final nonce1 = PanConfigSync.preferenceMap()['_mochi_sync_nonce'];
      expect(nonce1, isNotNull);
      PanConfigSync.update([
        const CloudAccount(kind: CloudKind.quark, credential: '__pus=a'),
      ]);
      expect(PanConfigSync.preferenceMap()['_mochi_sync_nonce'], nonce1);
      PanConfigSync.update([
        const CloudAccount(kind: CloudKind.quark, credential: '__pus=b'),
      ]);
      final nonce2 = PanConfigSync.preferenceMap()['_mochi_sync_nonce'];
      expect(int.parse(nonce2!), greaterThan(int.parse(nonce1!)));
      PanConfigSync.update(const []);
      expect(
        PanConfigSync.preferenceMap(),
        equals({PanConfigSync.seedKey: PanConfigSync.seedValue}),
      );
    });
  });

  group('ANR v0.28.29', () {
    test('resolveSiteEntry 总超时 10s (v0.28.48 首帧优先)', () {
      expect(AppState.resolveSiteEntryTimeout, const Duration(seconds: 10));
    });

    test('ensureBeforeSpiderCallAsync isolate 落盘 + 节流', () async {
      final appDir = await Directory.systemTemp.createTemp('mochi2829');
      addTearDown(() => appDir.delete(recursive: true));
      PanConfigSync.rootsOverrideForTest = PanChannelRoots(
        cacheDir: '${appDir.path}/cache',
        appDir: appDir.path,
      );
      PanConfigSync.setForTest({'quark': '__pus=a; __puus=b'});
      final result = await PanConfigSync.ensureBeforeSpiderCallAsync();
      expect(result, isNotNull);
      expect(
        result!.ok,
        isTrue,
        reason: '${result.summary()} ${result.failures}',
      );
      expect(
        File('${appDir.path}/files/TV/.quarkcookie').readAsStringSync(),
        '__pus=a; __puus=b',
      );
      // Throttled second call returns the cached result.
      final again = await PanConfigSync.ensureBeforeSpiderCallAsync();
      expect(identical(again, PanConfigSync.lastChannelResult), isTrue);
    });

    testWidgets('获取播放地址弹窗可取消，结果丢弃不 pop 底层', (tester) async {
      final completer = Completer<String>();
      String? outcome = 'pending';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  const Text('列表页'),
                  TextButton(
                    onPressed: () async {
                      outcome = await showCancellableResolveDialog<String>(
                        context,
                        label: '正在获取播放地址…',
                        task: () => completer.future,
                      );
                    },
                    child: const Text('打开'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pump();
      await tester.pump();
      expect(find.text('正在获取播放地址…'), findsOneWidget);
      expect(find.text('取消'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('正在获取播放地址…'), findsNothing);
      expect(find.text('列表页'), findsOneWidget);
      expect(outcome, isNull);
      // Late task error after cancel is discarded, not unhandled.
      completer.completeError(Exception('late failure'));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('列表页'), findsOneWidget);
    });

    testWidgets('弹窗返回键取消不 pop 底层', (tester) async {
      final completer = Completer<String>();
      String? outcome = 'pending';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  const Text('搜索页'),
                  TextButton(
                    onPressed: () async {
                      outcome = await showCancellableResolveDialog<String>(
                        context,
                        label: '正在获取播放地址…',
                        task: () => completer.future,
                      );
                    },
                    child: const Text('打开'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pump();
      await tester.pump();
      expect(find.text('正在获取播放地址…'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('正在获取播放地址…'), findsNothing);
      expect(find.text('搜索页'), findsOneWidget);
      expect(outcome, isNull);
      completer.complete('late');
      await tester.pump();
    });

    testWidgets('弹窗正常完成返回结果并关闭', (tester) async {
      String? outcome;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  outcome = await showCancellableResolveDialog<String>(
                    context,
                    label: '正在获取播放地址…',
                    task: () async => 'done',
                  );
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(outcome, 'done');
      expect(find.text('正在获取播放地址…'), findsNothing);
    });

    testWidgets('缓冲 pill 取消按钮', (tester) async {
      var cancelled = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: PlayerBufferingPill(
                label: '正在缓冲…',
                onCancel: () => cancelled = true,
              ),
            ),
          ),
        ),
      );
      expect(find.text('取消'), findsOneWidget);
      await tester.tap(find.text('取消'));
      expect(cancelled, isTrue);
    });
  });
}
