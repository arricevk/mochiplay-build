import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/spider_jar.dart';

/// P0-1 action 配置中心链路： Vod action 透传、spider.action()
/// 通道调用、Result web/msg/list 解析。原生反射与真机 WebView
/// 不在此覆盖（需真机 jar 验证）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const site = VodSite(
    key: 'Wexconfig',
    name: '网盘配置',
    api: 'csp_WexconfigGuard',
    type: 3,
    sourceId: 'src',
    jarUrl: 'https://jar.example/spider.jar',
  );

  group('Vod action field', () {
    test('list item action / vod_action carried verbatim', () {
      final page = SpiderJarParser.parsePage(
        jsonEncode({
          'list': [
            {'vod_id': '1', 'vod_name': '配置中心', 'action': 'config'},
            {'vod_id': '2', 'vod_name': '夸克扫码', 'vod_action': 'quark_qr'},
            {'vod_id': '3', 'vod_name': '普通影片'},
            {'vod_id': '4', 'vod_name': '空 action', 'action': '  '},
          ],
        }),
        site,
      );
      expect(page.items[0].action, 'config');
      expect(page.items[0].isAction, isTrue);
      expect(page.items[1].action, 'quark_qr');
      expect(page.items[1].isAction, isTrue);
      expect(page.items[2].action, '');
      expect(page.items[2].isAction, isFalse);
      expect(page.items[3].isAction, isFalse);
    });

    test('nested JSON action re-encoded as string', () {
      final page = SpiderJarParser.parsePage(
        jsonEncode({
          'list': [
            {
              'vod_id': '1',
              'vod_name': '配置中心',
              'action': {'type': 'quark', 'op': 'login'},
            },
          ],
        }),
        site,
      );
      expect(jsonDecode(page.items.single.action), {
        'type': 'quark',
        'op': 'login',
      });
    });

    test('MediaEntry JSON round-trip keeps action, old JSON defaults', () {
      const entry = MediaEntry(
        id: 'x',
        title: '配置中心',
        url: '',
        action: 'config',
      );
      final back = MediaEntry.fromJson(entry.toJson());
      expect(back.action, 'config');
      expect(back.isAction, isTrue);
      expect(entry.copyWith(title: '改名').action, 'config');

      final old = MediaEntry.fromJson({'id': 'y', 'title': '旧条目', 'url': ''});
      expect(old.action, '');
      final vodSpelling = MediaEntry.fromJson({
        'id': 'z',
        'title': '条目',
        'url': '',
        'vod_action': 'login',
      });
      expect(vodSpelling.action, 'login');
    });
  });

  group('parseActionResult', () {
    test('web map: url/mode/cookie/ua', () {
      final r = SpiderJarParser.parseActionResult(
        jsonEncode({
          'web': {
            'url': 'https://pan.quark.cn/login',
            'mode': 1,
            'cookie': 'a=b',
            'header': {'User-Agent': 'UA/1.0'},
          },
          'msg': '请扫码',
        }),
        site,
      );
      expect(r.web?.url, 'https://pan.quark.cn/login');
      expect(r.web?.mode, '1');
      expect(r.web?.cookie, 'a=b');
      expect(r.web?.userAgent, 'UA/1.0');
      expect(r.msg, '请扫码');
      expect(r.hasList, isFalse);
    });

    test('web bare string + msg only + empty default', () {
      final web = SpiderJarParser.parseActionResult(
        '{"web":"https://example.com/qr"}',
        site,
      );
      expect(web.web?.url, 'https://example.com/qr');

      final msg = SpiderJarParser.parseActionResult(
        '{"msg":"已保存夸克 Cookie"}',
        site,
      );
      expect(msg.msg, '已保存夸克 Cookie');
      expect(msg.web, isNull);
      expect(msg.hasList, isFalse);

      expect(SpiderJarParser.parseActionResult('{}', site).isEmpty, isTrue);
      expect(SpiderJarParser.parseActionResult('', site).isEmpty, isTrue);
    });

    test('list refresh: items parsed incl. nested action cards', () {
      final r = SpiderJarParser.parseActionResult(
        jsonEncode({
          'list': [
            {'vod_id': 'q', 'vod_name': '夸克扫码登录', 'action': 'quark_qr'},
            {'vod_id': 'u', 'vod_name': 'UC扫码登录', 'vod_action': 'uc_qr'},
          ],
          'msg': '选择网盘',
        }),
        site,
      );
      expect(r.hasList, isTrue);
      expect(r.items.map((e) => e.title), ['夸克扫码登录', 'UC扫码登录']);
      expect(r.items[0].action, 'quark_qr');
      expect(r.items[1].action, 'uc_qr');
      expect(r.items[0].siteKey, site.key);
      expect(r.msg, '选择网盘');
    });
  });

  group('action channel call', () {
    const channel = MethodChannel('mochiplay/spider_jar_test_action');
    final calls = <MethodCall>[];

    setUp(() {
      calls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return switch (call.method) {
              'ensureJar' => {
                'ok': true,
                'path': '/data/spider_jars/demo.jar',
                'md5Actual': '',
                'cached': true,
              },
              'call' => {'ok': true, 'result': '{"msg":"ok"}'},
              _ => {'ok': true},
            };
          });
    });
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('service.action rides call with method=action + args', () async {
      final service = SpiderJarService(channel);
      final text = await service.action(
        jarPath: '/data/spider_jars/demo.jar',
        api: site.api,
        ext: '',
        actionString: 'config',
        siteKey: site.key,
      );
      expect(text, '{"msg":"ok"}');
      final call = calls.single;
      expect(call.method, 'call');
      final args = (call.arguments as Map).cast<String, Object?>();
      expect(args['method'], 'action');
      expect(args['api'], site.api);
      expect(args['siteKey'], site.key);
      expect((args['args'] as Map)['action'], 'config');
    });

    test('client.action ensures jar then parses Result', () async {
      final client = SpiderJarClient(site, service: SpiderJarService(channel));
      final result = await client.action('config');
      expect(result.msg, 'ok');
      expect(calls.map((c) => c.method), ['ensureJar', 'call']);
    });
  });
}
