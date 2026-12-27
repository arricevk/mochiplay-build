import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/cloud_login_page.dart';
import 'package:mochiplay/pages/cloud_page.dart';
import 'package:mochiplay/parsers/json_catalog_parser.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/cloud_sms.dart';
import 'package:mochiplay/services/pan_share.dart';
import 'package:mochiplay/services/store.dart';
import 'package:mochiplay/theme.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _slots = [
  CloudKind.yihaopan,
  CloudKind.panlian,
  CloudKind.guazai,
  CloudKind.woniu4k,
];

CloudAccount _slot(CloudKind kind, [String cookie = 'sid=abc; uid=42']) =>
    CloudAccount(kind: kind, credential: cookie);

void main() {
  tearDown(SpiderSlotCredentials.reset);

  group('v0.23 slot kinds', () {
    test('labels, slot flag, paste-only login config', () {
      expect(CloudKind.yihaopan.label, '一号盘');
      expect(CloudKind.panlian.label, '盘链');
      expect(CloudKind.guazai.label, '挂载直链');
      expect(CloudKind.woniu4k.label, '蜗牛4K');
      for (final kind in _slots) {
        expect(kind.isSpiderSlot, isTrue, reason: kind.name);
        expect(kind.credentialLabel, 'Cookie');
        expect(kind.loginHint, contains('蜘蛛源取流账户槽位'));
        expect(kind.loginHint, contains('不联网验证'));
        expect(kind.loginMode, CloudLoginMode.pasteOnly);
        expect(kind.officialLoginUrl, '');
        expect(kind.cookieUrls, isEmpty);
        expect(kind.loginModeNote, contains('仅用于名称匹配的'));
      }
      for (final kind in CloudKind.values.where((k) => !_slots.contains(k))) {
        expect(kind.isSpiderSlot, isFalse, reason: kind.name);
      }
    });

    test('account JSON round-trips; credential excluded by default', () {
      for (final kind in _slots) {
        final account = _slot(kind);
        final exported = account.toJson();
        expect(exported.containsKey('credential'), isFalse);
        final back = CloudAccount.fromJson(
          account.toJson(includeCredential: true),
        );
        expect(back.kind, kind);
        expect(back.credential, 'sid=abc; uid=42');
      }
    });

    test(
      'driver login normalises, rejects junk, never fakes browsing',
      () async {
        final driver = CloudDriver.of(
          _slot(CloudKind.woniu4k, 'Cookie: a=1;b=2'),
        );
        expect(driver, isA<SpiderSlotDriver>());
        final saved = await driver.login();
        expect(saved.credential, 'a=1; b=2');

        // Whole pasted header block: only the Cookie line is kept.
        final fromBlock = await CloudDriver.of(
          _slot(CloudKind.panlian, 'Host: x.example\nCookie: s=9\nUA: z'),
        ).login();
        expect(fromBlock.credential, 's=9');

        for (final junk in ['', '   ', 'no-equals-here', 'a=', '=b', 'a b=c']) {
          expect(
            () => CloudDriver.of(_slot(CloudKind.guazai, junk)).login(),
            throwsA(isA<Exception>()),
            reason: junk,
          );
        }
        expect(() => driver.list('root'), throwsA(isA<Exception>()));
        expect(() => driver.search('x'), throwsA(isA<Exception>()));
        expect(
          () => driver.streamUrl(
            const CloudFile(id: '1', name: 'a.mp4', isDirectory: false),
          ),
          throwsA(isA<Exception>()),
        );
      },
    );

    test('normalizeSlotCookie shape rules', () {
      expect(normalizeSlotCookie('a=1'), 'a=1');
      expect(normalizeSlotCookie(' cookie: a=1 ; b=2 '), 'a=1; b=2');
      expect(normalizeSlotCookie('a=1\nb=2'), ''); // ambiguous lines
      expect(normalizeSlotCookie('User-Agent: x'), '');
      expect(normalizeSlotCookie('a=1; broken'), '');
    });
  });

  group('slot matching (conservative)', () {
    test('site name / key / flag keywords match their slot', () {
      expect(
        SpiderSlotCredentials.matchKind(siteName: '蜗牛4K影视'),
        CloudKind.woniu4k,
      );
      expect(
        SpiderSlotCredentials.matchKind(siteName: '七味｜蜗牛'),
        CloudKind.woniu4k,
      );
      expect(
        SpiderSlotCredentials.matchKind(siteName: '一号盘资源'),
        CloudKind.yihaopan,
      );
      expect(
        SpiderSlotCredentials.matchKind(siteKey: 'panlian_spider'),
        CloudKind.panlian,
      );
      expect(SpiderSlotCredentials.matchKind(flag: '盘链4K'), CloudKind.panlian);
      expect(SpiderSlotCredentials.matchKind(flag: '挂载直链'), CloudKind.guazai);
      expect(SpiderSlotCredentials.matchKind(flag: '挂载'), CloudKind.guazai);
      expect(
        SpiderSlotCredentials.matchKind(siteName: 'Woniu4K'),
        CloudKind.woniu4k,
      );
    });

    test('generic words and unrelated names never match', () {
      for (final name in [
        '直链播放',
        '网盘资源',
        '4K影视',
        '链式代理',
        '一号影视',
        '夸克4K',
        'mywoniu影视', // latin keyword glued to letters
        'woniuabc',
        '',
      ]) {
        expect(
          SpiderSlotCredentials.matchKind(siteName: name, flag: name),
          isNull,
          reason: name,
        );
      }
    });

    test('flag wins over site; ambiguous matches inject nothing', () {
      // 蜗牛 site carrying a 挂载 line: the line decides.
      expect(
        SpiderSlotCredentials.matchKind(siteName: '蜗牛影视', flag: '挂载直链'),
        CloudKind.guazai,
      );
      // One flag naming two slots: ambiguous.
      expect(SpiderSlotCredentials.matchKind(flag: '蜗牛挂载'), isNull);
      // Site naming two slots with no flag: ambiguous.
      expect(SpiderSlotCredentials.matchKind(siteName: '蜗牛盘链合集'), isNull);
      // Ambiguous flag does not fall through to the site match.
      expect(
        SpiderSlotCredentials.matchKind(siteName: '一号盘', flag: '蜗牛挂载'),
        isNull,
      );
    });

    test('host matching is label-anchored', () {
      expect(
        SpiderSlotCredentials.matchKind(hosts: ['woniu4k.com']),
        CloudKind.woniu4k,
      );
      expect(
        SpiderSlotCredentials.matchKind(hosts: ['api.woniu-pan.example']),
        CloudKind.woniu4k,
      );
      expect(
        SpiderSlotCredentials.matchKind(hosts: ['panlian.example']),
        CloudKind.panlian,
      );
      for (final host in [
        'mywoniu.evil.example',
        'woniuabc.example',
        'notpanlian.example',
        'example.com',
      ]) {
        expect(
          SpiderSlotCredentials.matchKind(hosts: [host]),
          isNull,
          reason: host,
        );
      }
    });

    test('hostsForSite reads api/ext hosts, never ext bodies', () {
      final hosts = SpiderSlotCredentials.hostsForSite(
        api: 'csp_Woniu',
        ext: '{"host":"https://woniu4k.example","cookie":"蜗牛盘链"}',
      );
      expect(hosts, contains('woniu4k.example'));
      // Keyword in an ext value that is not a host field: no match.
      final sneaky = SpiderSlotCredentials.hostsForSite(
        api: 'https://plain.example/api',
        ext: '{"note":"蜗牛4K 一号盘 盘链 挂载"}',
      );
      expect(SpiderSlotCredentials.matchKind(hosts: sneaky), isNull);
    });
  });

  group('slot header injection', () {
    setUp(() {
      SpiderSlotCredentials.update([
        _slot(CloudKind.woniu4k, 'wn=secret'),
        _slot(CloudKind.guazai, 'gz=secret'),
        // Non-slot accounts never enter the registry.
        const CloudAccount(kind: CloudKind.quark, credential: 'q=1'),
        // Shape-invalid slot cookie is dropped.
        _slot(CloudKind.panlian, 'junk'),
      ]);
    });

    test('registry keeps only valid slot cookies', () {
      expect(SpiderSlotCredentials.cookieFor(CloudKind.woniu4k), 'wn=secret');
      expect(SpiderSlotCredentials.cookieFor(CloudKind.panlian), '');
      expect(SpiderSlotCredentials.cookieFor(CloudKind.quark), '');
    });

    test('headersFor: match + saved only; config cookie wins', () {
      expect(SpiderSlotCredentials.headersFor(siteName: '蜗牛影视'), {
        'Cookie': 'wn=secret',
      });
      // Matching slot but nothing saved for it.
      expect(SpiderSlotCredentials.headersFor(siteName: '一号盘'), isEmpty);
      // No match at all.
      expect(SpiderSlotCredentials.headersFor(siteName: '普通站点'), isEmpty);
      // Site-declared Cookie is never overridden or appended to.
      expect(
        SpiderSlotCredentials.headersFor(
          siteName: '蜗牛影视',
          existing: {'cookie': 'own=1'},
        ),
        isEmpty,
      );
    });

    test('siteRequestHeaders injects only for matching sites', () {
      const woniu = VodSite(
        key: 'wn',
        name: '蜗牛4K',
        api: 'https://plain.example/api.php/provide/vod/',
        type: 1,
      );
      expect(
        JsonCatalogParser.siteRequestHeaders(woniu)['Cookie'],
        'wn=secret',
      );
      const plain = VodSite(
        key: 'p',
        name: '普通采集站',
        api: 'https://plain.example/api.php/provide/vod/',
        type: 1,
      );
      expect(
        JsonCatalogParser.siteRequestHeaders(plain),
        isNot(contains('Cookie')),
      );
      // Config-declared cookie wins over the slot.
      const declared = VodSite(
        key: 'wn2',
        name: '蜗牛4K',
        api: 'https://plain.example/api',
        type: 1,
        headers: {'Cookie': 'own=1'},
      );
      expect(JsonCatalogParser.siteRequestHeaders(declared)['Cookie'], 'own=1');
    });

    test('proxy headers only for loopback spider/go URLs', () {
      expect(
        SpiderSlotCredentials.isLoopbackProxyUrl(
          'http://127.0.0.1:9978/proxy?do=woniu&id=1',
        ),
        isTrue,
      );
      expect(
        SpiderSlotCredentials.isLoopbackProxyUrl(
          'http://localhost:9978/go/file.mkv',
        ),
        isTrue,
      );
      for (final url in [
        'https://cdn.example/movie.m3u8', // direct CDN: never
        'http://127.0.0.1:8080/movie.mp4', // loopback, not proxy/go
        'https://127.0.0.1.evil.example/proxy', // not loopback host
        'not a url',
      ]) {
        expect(
          SpiderSlotCredentials.isLoopbackProxyUrl(url),
          isFalse,
          reason: url,
        );
        expect(
          SpiderSlotCredentials.proxyHeadersFor(url: url, siteName: '蜗牛影视'),
          isEmpty,
          reason: url,
        );
      }
      // Proxy URL but unrelated site/line: nothing.
      expect(
        SpiderSlotCredentials.proxyHeadersFor(
          url: 'http://127.0.0.1:9978/proxy?id=1',
          siteName: '普通站点',
          flag: '夸克4K',
        ),
        isEmpty,
      );
      // Proxy URL + matching flag on an unrelated site: line decides.
      expect(
        SpiderSlotCredentials.proxyHeadersFor(
          url: 'http://127.0.0.1:9978/proxy?id=1',
          siteName: '普通站点',
          flag: '挂载直链',
        ),
        {'Cookie': 'gz=secret'},
      );
    });

    test('clearing accounts clears the registry', () {
      SpiderSlotCredentials.update(const []);
      expect(SpiderSlotCredentials.hasAny, isFalse);
      expect(SpiderSlotCredentials.headersFor(siteName: '蜗牛影视'), isEmpty);
    });

    test('slots are not pan share lines', () {
      // 蜗牛/挂载 lines must keep resolving through the site engine,
      // not be diverted into pan-share handling.
      expect(PanShare.driveIdForFlag('蜗牛4K'), isNull);
      expect(PanShare.driveIdForFlag('挂载直链'), isNull);
      expect(PanShare.detect('abc12345', flag: '蜗牛4K'), isNull);
      expect(PanShare.driveLabel('woniu4k'), '蜗牛4K');
    });
  });

  group('cloud account page slots', () {
    testWidgets('four slot rows: label, dot, paste/clear, no browse', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final state = AppState(Store(prefs));
      state.cloudAccounts = [_slot(CloudKind.woniu4k)];
      tester.view.physicalSize = const Size(420, 8000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: mochiTheme(dark: false),
            home: const CloudPage(),
          ),
        ),
      );
      await tester.pump();

      for (final label in ['一号盘', '盘链', '挂载直链', '蜗牛4K']) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
      expect(find.textContaining('凭据经本机系统加密后保存，仅用于蜘蛛源取流'), findsOneWidget);
      // Saved slot: green dot + 更换/清除； unsaved: grey + 粘贴.
      final wnDot = tester.widget<Container>(
        find.byKey(const ValueKey('cloud-status-woniu4k')),
      );
      expect(
        (wnDot.decoration as BoxDecoration).color,
        const Color(0xFF2ECC71),
      );
      expect(find.text('蜘蛛源取流账户槽位 · 已保存 Cookie'), findsOneWidget);
      expect(find.text('蜘蛛源取流账户槽位 · 未保存'), findsNWidgets(3));
      expect(find.text('更换 Cookie'), findsOneWidget);
      expect(find.text('清除'), findsOneWidget);

      // 清除 removes the saved slot (and with it the registry entry
      // via AppState.removeCloudAccount).
      SpiderSlotCredentials.update(state.cloudAccounts);
      expect(SpiderSlotCredentials.hasAny, isTrue);
      await tester.tap(find.text('清除'));
      await tester.pump();
      expect(state.cloudAccounts, isEmpty);
      expect(SpiderSlotCredentials.hasAny, isFalse);
    });

    testWidgets('slot login page is paste-only and saves encrypted', (
      tester,
    ) async {
      // Fake Keystore channel: proves the save goes through the
      // encrypted store path, and lets the flow complete in tests.
      const channel = MethodChannel('mochiplay/secure_store');
      var encryptCalls = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'encrypt') encryptCalls++;
        return 'fake-ciphertext';
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final state = AppState(Store(prefs));
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: mochiTheme(dark: false),
            home: const CloudLoginPage(kind: CloudKind.yihaopan),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('一号盘 · 蜘蛛源取流槽位'), findsOneWidget);
      expect(find.textContaining('直达官网登录页'), findsNothing);
      expect(find.textContaining('官网登录（'), findsNothing);
      expect(find.text('保存 Cookie'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'Cookie: sid=xyz');
      await tester.tap(find.text('保存 Cookie'));
      await tester.pumpAndSettle();

      expect(encryptCalls, 1);
      expect(state.cloudAccounts.single.kind, CloudKind.yihaopan);
      expect(state.cloudAccounts.single.credential, 'sid=xyz');
      // Registry picked it up via saveCloudAccount.
      expect(SpiderSlotCredentials.cookieFor(CloudKind.yihaopan), 'sid=xyz');
      // Stored form is ciphertext, not the raw cookie.
      expect(prefs.getString('cloud_accounts_v1'), startsWith('enc:v1:'));
      expect(prefs.getString('cloud_accounts_v1'), isNot(contains('sid=xyz')));
    });
  });
}
