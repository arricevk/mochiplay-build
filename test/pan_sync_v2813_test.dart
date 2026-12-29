import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/pan_config_sync.dart';
import 'package:mochiplay/services/spider_jar.dart';

/// P0 six-channel pan credential sync: wex files, wex prefs,
/// aowu, Pizazz, fty Cloud-drive, TVBox site-cookie files.
/// All credentials below are distinctive fakes; summaries/logs
/// must never contain them.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory appDir;
  late Directory cacheDir;
  late File syncFile;

  const quark = '__pus=SECRET-PUS; __puus=SECRET-PUUS';
  const uc = '__pus=SECRET-UC-PUS; __puus=SECRET-UC-PUUS';
  const baidu = 'BDUSS=SECRET-BDUSS; STOKEN=SECRET-STOKEN';
  const pan115 = 'UID=SECRET-UID; SEID=SECRET-SEID';
  const thunder =
      '{"access_token":"SECRET-THUNDER-AT","refresh_token":"SECRET-THUNDER-RT"}';
  const guangya =
      '{"access_token":"SECRET-GUANGYA-AT","refresh_token":"SECRET-GUANGYA-RT"}';

  setUp(() async {
    appDir = await Directory.systemTemp.createTemp('pan_v2813_app');
    cacheDir = Directory('${appDir.path}/cache')..createSync();
    syncFile = File('${cacheDir.path}/pan_sync.json');
    PanConfigSync.rootsOverrideForTest = PanChannelRoots(
      cacheDir: cacheDir.path,
      appDir: appDir.path,
    );
  });

  tearDown(() async {
    PanConfigSync.resetForTest();
    if (appDir.existsSync()) await appDir.delete(recursive: true);
  });

  PanChannelSyncResult sync() =>
      PanConfigSync.ensureBeforeSpiderCall(file: syncFile)!;

  String read(String rel) => File('${appDir.path}/$rel').readAsStringSync();
  bool exists(String rel) => File('${appDir.path}/$rel').existsSync();

  test('six channels all written and readback-verified', () {
    // Foreign content that must survive: aowu's own files, an
    // unknown Pizazz field, an unknown Cloud-drive key.
    Directory('${appDir.path}/files/aowu').createSync(recursive: true);
    File('${appDir.path}/files/aowu/keep.jar').writeAsStringSync('jar');
    File('${appDir.path}/files/aowu/other.auth').writeAsStringSync('own');
    Directory('${cacheDir.path}/tvbox-ext/TVBox').createSync(recursive: true);
    File('${cacheDir.path}/tvbox-ext/TVBox/baidu.txt')
        .writeAsStringSync('{"custom":"keep-me"}');
    Directory('${appDir.path}/files/tvfan').createSync(recursive: true);
    File('${appDir.path}/files/tvfan/Cloud-drive.txt')
        .writeAsStringSync('{"customKey":"keep-me"}');

    PanConfigSync.setForTest({
      'quark': quark,
      'uc': uc,
      'baidu': baidu,
      'pan115': pan115,
      'aliyun': 'SECRET-ALI-REFRESH',
      'xunlei': thunder,
      'guangya': guangya,
      'bilibili': 'SESSDATA=SECRET-BILI',
    });
    final result = sync();

    expect(result.ok, isTrue, reason: result.failures.join(';'));
    for (final name in PanConfigSync.channelNames) {
      expect(result.channels[name]!.verified, greaterThan(0), reason: name);
    }

    // (a) wex bare-cookie files, every candidate root.
    for (final root in [
      'files/TV',
      'files/files/TV',
      'app_TV',
      'cache/files/TV',
    ]) {
      expect(read('$root/.quarkcookie'), quark, reason: root);
      expect(read('$root/.ucpancookie'), uc, reason: root);
      expect(read('$root/.baiducookie'), baidu, reason: root);
      expect(read('$root/.115cookie'), pan115, reason: root);
      // Token files carry the bare access_token, not the JSON.
      expect(read('$root/.xunleitoken'), 'SECRET-THUNDER-AT', reason: root);
      expect(read('$root/xunlei_token.txt'), 'SECRET-THUNDER-AT');
      expect(read('$root/.guangyatoken'), 'SECRET-GUANGYA-AT', reason: root);
      expect(read('$root/aliyun_token.txt'), 'SECRET-ALI-REFRESH');
    }

    // (b) prefs channel: sync file carries every Wex key; the
    // JSON-credential cfg keys keep the JSON, token keys are bare.
    final map = jsonDecode(syncFile.readAsStringSync()) as Map;
    expect(map['Wex_quark_cookie'], quark);
    expect(map['Wex_ucpan_cookie'], uc);
    expect(map['Wex_baidu_cookie'], baidu);
    expect(map['Wex_pan115_cookie'], pan115);
    expect(map['Wex_ali_token'], 'SECRET-ALI-REFRESH');
    // v0.28.29: thunderCfg carries the alias superset, not the
    // raw stored JSON verbatim.
    final thunderCfg = jsonDecode(map['thunderCfg'] as String) as Map;
    expect(thunderCfg['access_token'], 'SECRET-THUNDER-AT');
    expect(thunderCfg['accessToken'], 'SECRET-THUNDER-AT');
    expect(thunderCfg['token'], 'SECRET-THUNDER-AT');
    expect(map['Wex_thunder_token'], 'SECRET-THUNDER-AT');
    expect(map['Wex_GuangYa_Cache'], guangya);
    expect(map['Wex_guangya_token'], 'SECRET-GUANGYA-AT');
    expect(map['Wex_bili_cookie'], 'SESSDATA=SECRET-BILI');

    // (c) aowu: bare files + .auth JSON with the full credential;
    // the jar's own files are untouched.
    expect(read('files/aowu/.quarkcookie'), quark);
    expect(read('cache/files/aowu/quark_cookie.txt'), quark);
    final auth = jsonDecode(read('files/aowu/thunder.auth')) as Map;
    expect(auth['cookie'], thunder);
    expect(read('files/aowu/keep.jar'), 'jar');
    expect(read('files/aowu/other.auth'), 'own');

    // (d) Pizazz JSON; quark/UC placeholders, unknown field kept.
    final pizazzQuark = jsonDecode(
      File('${cacheDir.path}/tvbox-ext/TVBox/quark_cookie.txt')
          .readAsStringSync(),
    ) as Map;
    expect(pizazzQuark['cookie'], quark);
    expect(pizazzQuark['nickname'], isNotEmpty);
    expect(pizazzQuark['member_type'], isNotEmpty);
    final pizazzBaidu = jsonDecode(
      File('${cacheDir.path}/tvbox-ext/TVBox/baidu.txt').readAsStringSync(),
    ) as Map;
    expect(pizazzBaidu['cookie'], baidu);
    expect(pizazzBaidu['custom'], 'keep-me');
    final pizazzAli = jsonDecode(
      File('${cacheDir.path}/tvbox-ext/TVBox/aliyun.txt').readAsStringSync(),
    ) as Map;
    expect(pizazzAli['cookie'], 'SECRET-ALI-REFRESH');

    // (e) fty Cloud-drive.txt; unknown key kept, tokens bare.
    final cloud = jsonDecode(read('files/tvfan/Cloud-drive.txt')) as Map;
    expect(cloud['quarkCookie'], quark);
    expect(cloud['ucCookie'], uc);
    expect(cloud['baiduCookie'], baidu);
    expect(cloud['115Cookie'], pan115);
    expect(cloud['xunleiToken'], 'SECRET-THUNDER-AT');
    expect(cloud['guangyaToken'], 'SECRET-GUANGYA-AT');
    expect(cloud['aliyunToken'], 'SECRET-ALI-REFRESH');
    expect(cloud['customKey'], 'keep-me');

    // (f) TVBox site-cookie files, both roots, bare forms.
    for (final root in ['files/TVBox', 'cache/TVBox']) {
      expect(read('$root/bili_cookie.txt'), 'SESSDATA=SECRET-BILI');
      expect(read('$root/115.txt'), pan115);
      expect(read('$root/xunlei_token.txt'), 'SECRET-THUNDER-AT');
      expect(read('$root/guangya_token.txt'), 'SECRET-GUANGYA-AT');
    }

    // Summary carries drive/length/field presence only.
    final summary = '${result.summary()} ${PanConfigSync.syncSummary()}';
    expect(summary, contains('quark:len=${quark.length}'));
    expect(summary, contains('__pus:len='));
    expect(summary, isNot(contains('SECRET')));
  });

  test('before-call rewrite restores cleared/corrupted channel files', () {
    PanConfigSync.setForTest({'quark': quark, 'xunlei': thunder});
    sync();
    // Simulate a jar clearing/rewriting channels during a call.
    File('${appDir.path}/files/TV/.quarkcookie').deleteSync();
    File('${cacheDir.path}/tvbox-ext/TVBox/quark_cookie.txt')
        .writeAsStringSync('{"cookie":"stale"}');
    File('${appDir.path}/files/TVBox/xunlei_token.txt').writeAsStringSync('');
    File('${appDir.path}/files/tvfan/Cloud-drive.txt').writeAsStringSync('{}');
    File('${appDir.path}/files/aowu/quark.auth').writeAsStringSync('junk');

    final result = sync();
    expect(result.ok, isTrue, reason: result.failures.join(';'));
    expect(read('files/TV/.quarkcookie'), quark);
    final pizazz = jsonDecode(
      File('${cacheDir.path}/tvbox-ext/TVBox/quark_cookie.txt')
          .readAsStringSync(),
    ) as Map;
    expect(pizazz['cookie'], quark);
    expect(read('files/TVBox/xunlei_token.txt'), 'SECRET-THUNDER-AT');
    final cloud = jsonDecode(read('files/tvfan/Cloud-drive.txt')) as Map;
    expect(cloud['quarkCookie'], quark);
    expect(jsonDecode(read('files/aowu/quark.auth'))['cookie'], quark);
  });

  test('channel failure is isolated: pizazz blocked, rest still write', () {
    // tvbox-ext as a regular file makes the Pizazz channel fail.
    File('${cacheDir.path}/tvbox-ext').writeAsStringSync('blocked');
    PanConfigSync.setForTest({
      'quark': quark,
      'baidu': baidu,
      'bilibili': 'SESSDATA=SECRET-BILI',
    });
    final result = sync();

    expect(result.ok, isFalse);
    expect(result.channels['pizazz']!.failures, isNotEmpty);
    // Channels before and after Pizazz all landed.
    expect(read('files/TV/.quarkcookie'), quark);
    expect(read('files/aowu/.baiducookie'), baidu);
    final cloud = jsonDecode(read('files/tvfan/Cloud-drive.txt')) as Map;
    expect(cloud['quarkCookie'], quark);
    expect(read('files/TVBox/bili_cookie.txt'), 'SESSDATA=SECRET-BILI');
    expect(result.summary(), isNot(contains('SECRET')));
  });

  test('per-drive logout cleans that drive from every channel', () {
    Directory('${appDir.path}/files/aowu').createSync(recursive: true);
    File('${appDir.path}/files/aowu/keep.jar').writeAsStringSync('jar');
    PanConfigSync.setForTest({
      'quark': quark,
      'baidu': baidu,
      'xunlei': thunder,
      'bilibili': 'SESSDATA=SECRET-BILI',
    });
    sync();
    expect(exists('files/TV/.quarkcookie'), isTrue);

    // Quark/迅雷/哔哩 log out, baidu stays.
    PanConfigSync.setForTest({'baidu': baidu});
    final result = sync();
    expect(result.ok, isTrue, reason: result.failures.join(';'));

    expect(exists('files/TV/.quarkcookie'), isFalse);
    expect(exists('cache/files/TV/quark_cookie.txt'), isFalse);
    expect(exists('files/aowu/.quarkcookie'), isFalse);
    expect(exists('files/aowu/quark.auth'), isFalse);
    expect(exists('files/aowu/thunder.auth'), isFalse);
    expect(
      File('${cacheDir.path}/tvbox-ext/TVBox/quark_cookie.txt').existsSync(),
      isFalse,
    );
    final cloud = jsonDecode(read('files/tvfan/Cloud-drive.txt')) as Map;
    expect(cloud.containsKey('quarkCookie'), isFalse);
    expect(cloud.containsKey('xunleiToken'), isFalse);
    expect(cloud['baiduCookie'], baidu);
    // TVBox site-cookie: empty placeholder, not a stale cookie.
    expect(read('files/TVBox/xunlei_token.txt'), '');
    expect(read('files/TVBox/bili_cookie.txt'), '');
    // Remaining drive and foreign aowu files untouched.
    expect(read('files/TV/.baiducookie'), baidu);
    expect(read('files/aowu/keep.jar'), 'jar');
    final map = jsonDecode(syncFile.readAsStringSync()) as Map;
    expect(map.containsKey('Wex_quark_cookie'), isFalse);
    expect(map['Wex_baidu_cookie'], baidu);
  });

  test('full logout: seed-only sync file and all channels cleaned', () {
    PanConfigSync.setForTest({'quark': quark, 'pan115': pan115});
    sync();
    // An auth-retry nonce bump must not leak into the logged-out
    // map (native would read it as "has credentials" and skip
    // preference cleanup).
    PanConfigSync.rewriteSyncFile(force: true);
    expect(PanConfigSync.preferenceMap(), contains('_mochi_sync_nonce'));

    PanConfigSync.setForTest(const {});
    expect(PanConfigSync.preferenceMap(), {
      PanConfigSync.seedKey: PanConfigSync.seedValue,
    });
    final result = sync();
    expect(result.ok, isTrue, reason: result.failures.join(';'));
    expect(exists('files/TV/.quarkcookie'), isFalse);
    expect(exists('files/TV/.115cookie'), isFalse);
    expect(exists('files/aowu/quark.auth'), isFalse);
    expect(
      File('${cacheDir.path}/tvbox-ext/TVBox/quark_cookie.txt').existsSync(),
      isFalse,
    );
    expect(jsonDecode(read('files/tvfan/Cloud-drive.txt')), isEmpty);
    expect(read('files/TVBox/115.txt'), '');
    final map = jsonDecode(syncFile.readAsStringSync()) as Map;
    expect(map, {PanConfigSync.seedKey: PanConfigSync.seedValue});
  });

  test('prefs XML readback: mismatch and stale keys reported by name', () {
    Directory('${appDir.path}/shared_prefs').createSync(recursive: true);
    File('${appDir.path}/shared_prefs/NewWexFnw_preferences.xml')
        .writeAsStringSync(
          '<?xml version="1.0" encoding="utf-8"?><map>'
          '<string name="Wex_quark_cookie">$quark</string>'
          '<string name="Wex_ucpan_cookie">stale-short</string>'
          '<string name="Wex_baidu_cookie">$baidu</string>'
          '<string name="Wex_bili_cookie">SESSDATA=SECRET-BILI</string>'
          '</map>',
        );
    PanConfigSync.setForTest({'quark': quark, 'uc': uc});
    final result = sync();
    final prefs = result.channels['wex-prefs']!;

    // Correct quark key verified; wrong-length UC key is a
    // failure labelled by key+lengths only.
    expect(prefs.verified, greaterThan(0));
    expect(
      prefs.failures.any((f) => f.contains('Wex_ucpan_cookie')),
      isTrue,
      reason: prefs.failures.join(';'),
    );
    // Logged-out drives still in prefs are stale (native cleanup
    // must remove knownKeys, incl. the v0.28.9 bili slot).
    expect(prefs.staleKeys, contains('Wex_baidu_cookie'));
    expect(prefs.staleKeys, contains('Wex_bili_cookie'));
    expect(PanConfigSync.knownKeys, contains('Wex_bili_cookie'));
    expect(result.summary(), isNot(contains('SECRET')));
    expect(prefs.failures.join(), isNot(contains('SECRET')));
  });

  test('roots derive only from an Android cache dir', () async {
    final roots = PanConfigSync.rootsForCacheDir(
      Directory('/data/user/0/com.example/cache'),
    );
    expect(roots!.appDir, '/data/user/0/com.example');
    expect(roots.filesDir, '/data/user/0/com.example/files');
    expect(PanConfigSync.rootsForCacheDir(Directory('/tmp/whatever')), isNull);

    // A sync file outside a cache dir sprays no channel files.
    PanConfigSync.rootsOverrideForTest = null;
    final stray = await Directory.systemTemp.createTemp('pan_v2813_stray');
    addTearDown(() => stray.delete(recursive: true));
    PanConfigSync.setForTest({'quark': quark});
    final result = PanConfigSync.writeSyncFileTo(
      File('${stray.path}/pan_sync.json'),
    );
    expect(result, isNull);
    expect(Directory('${stray.path}/files').existsSync(), isFalse);
  });

  test('SpiderJarService.call rewrites channels before invoking', () async {
    const channel = MethodChannel('mochiplay/spider_jar');
    var channelFileReadyAtCall = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          channelFileReadyAtCall =
              exists('files/TV/.quarkcookie') &&
              read('files/TV/.quarkcookie') == quark;
          return {'result': '{}'};
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    PanConfigSync.setForTest({'quark': quark});
    // The service hook writes the real sync file; channel roots
    // come from the test override.
    final service = SpiderJarService(channel);
    final reply = await service.call(
      jarPath: '/data/spider_jars/demo.jar',
      api: 'csp_Demo',
      ext: '',
      method: 'homeContent',
    );
    expect(reply, '{}');
    expect(channelFileReadyAtCall, isTrue);
  });
}
