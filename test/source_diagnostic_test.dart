import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/parsers/nested_expander.dart';
import 'package:mochiplay/parsers/source_diagnostic.dart';

MediaEntry entry(String title, String url) => MediaEntry(
  id: 'src|$title|$url',
  title: title,
  url: url,
  kind: MediaKind.live,
  group: 'TVBox 直播',
  sourceId: 'src',
);

void main() {
  group('失败分类', () {
    test('DNS / 超时 / 404 / 格式异常 / 连接拒绝', () {
      expect(
        classifyFetchError(
          const SocketException("Failed host lookup: 'x.live'"),
        ).kind,
        FetchFailureKind.dns,
      );
      expect(
        classifyFetchError(TimeoutException('slow')).kind,
        FetchFailureKind.timeout,
      );
      final http = classifyFetchError(Exception('HTTP 404'));
      expect(http.kind, FetchFailureKind.http);
      expect(http.httpStatus, 404);
      expect(
        classifyFetchError(const FormatException('Invalid character in host'))
            .kind,
        FetchFailureKind.malformed,
      );
      expect(
        classifyFetchError(const SocketException('Connection refused')).kind,
        FetchFailureKind.connectionRefused,
      );
    });

    test('humanize 不带原始英文异常', () {
      final msg = humanizeFetchError(
        const SocketException("Failed host lookup: 'x.live'"),
      );
      expect(msg, contains('域名无法解析'));
      expect(msg, isNot(contains('SocketException')));
      expect(humanizeFetchError(Exception('HTTP 404')), contains('404'));
      // Already-human Chinese parse errors pass through.
      expect(
        humanizeFetchError(const FormatException('无法识别订阅格式。内容开头：x')),
        contains('无法识别订阅格式'),
      );
    });
  });

  group('摘要文案', () {
    test('条数/站点/失败/跳过一句话说清，无原始报错', () {
      final summary = buildSourceSummary(
        itemCount: 320,
        siteCount: 12,
        failures: const [
          FetchFailure(
            title: 'A',
            url: 'https://a.example/x.m3u',
            kind: FetchFailureKind.dns,
            raw: "SocketException: Failed host lookup: 'a.example'",
          ),
          FetchFailure(
            title: 'B',
            url: 'https://b.example/x.m3u',
            kind: FetchFailureKind.http,
            httpStatus: 404,
            raw: 'Exception: HTTP 404',
          ),
          FetchFailure(
            title: 'C',
            url: 'http://127.0.0.1:5266/x.m3u',
            kind: FetchFailureKind.localSkipped,
            raw: '本地地址，未发起请求',
          ),
        ],
      );
      expect(summary, '解析出 320 条，站点 12 个，2 个嵌套列表抓取失败，已保留原条目，1 个本地地址已跳过');
      expect(summary, isNot(contains('SocketException')));
    });

    test('无站点无失败时只报条数', () {
      expect(buildSourceSummary(itemCount: 5), '解析出 5 条');
    });

    test('详情按分类汇总计数+条目名，原始异常在末尾', () {
      final detail = buildDiagnosticDetail(
        header: const ['HTTP 200；识别格式：TVBox 配置', '解析出 10 条'],
        failures: const [
          FetchFailure(
            title: '甲台',
            url: 'https://a.example/x.m3u',
            kind: FetchFailureKind.dns,
            raw: "SocketException: Failed host lookup: 'a.example'",
          ),
          FetchFailure(
            title: '乙台',
            url: 'https://b.example/x.m3u',
            kind: FetchFailureKind.dns,
            raw: "SocketException: Failed host lookup: 'b.example'",
          ),
          FetchFailure(
            title: '丙台',
            url: 'https://c.example/x.m3u',
            kind: FetchFailureKind.http,
            httpStatus: 404,
            raw: 'Exception: HTTP 404',
          ),
          FetchFailure(
            title: '本地台',
            url: 'http://127.0.0.1:5266/x.m3u',
            kind: FetchFailureKind.localSkipped,
            raw: '本地地址，未发起请求',
          ),
        ],
      );
      expect(detail, contains('域名无法解析 ×2：甲台、乙台'));
      expect(detail, contains('服务器返回 404 ×1：丙台'));
      expect(detail, contains('本地地址已跳过 ×1：本地台'));
      expect(detail, contains('原始异常（可复制反馈）'));
      expect(detail, contains('Failed host lookup'));
      // Category summary comes before the raw section.
      expect(detail.indexOf('域名无法解析'), lessThan(detail.indexOf('原始异常')));
    });
  });

  group('百分号编码中文域名', () {
    test('decode 后转 punycode', () {
      expect(
        normalizeHostUrl(
          'http://%E6%88%91%E4%B8%8D%E6%98%AF.%E8%82%A5%E7%8C%AB.live/list.m3u',
        ),
        'http://xn--ihqu10cn4c.xn--z7x900a.live/list.m3u',
      );
      // Raw Unicode host and port/path/query are preserved.
      expect(
        normalizeHostUrl('https://我不是.肥猫.live:8443/a/b.m3u?x=1'),
        'https://xn--ihqu10cn4c.xn--z7x900a.live:8443/a/b.m3u?x=1',
      );
      expect(punycodeEncode('bücher'), 'bcher-kva');
      expect(punycodeEncode('münchen'), 'mnchen-3ya');
    });

    test('普通 ASCII / IP / IPv6 地址不变', () {
      expect(
        normalizeHostUrl('https://example.com/list.m3u'),
        'https://example.com/list.m3u',
      );
      expect(
        normalizeHostUrl('http://127.0.0.1:5266/list.m3u'),
        'http://127.0.0.1:5266/list.m3u',
      );
      expect(
        normalizeHostUrl('http://[::1]:5266/list.m3u'),
        'http://[::1]:5266/list.m3u',
      );
      // Undecodable percent host is left alone (classified later).
      expect(
        normalizeHostUrl('http://%ZZ.example/list.m3u'),
        'http://%ZZ.example/list.m3u',
      );
    });

    test('嵌套抓取用解码后的 punycode 地址请求', () async {
      String? fetched;
      final result = await NestedExpander.expand(
        [
          entry(
            '肥猫',
            'http://%E6%88%91%E4%B8%8D%E6%98%AF.%E8%82%A5%E7%8C%AB.live/list.m3u',
          ),
        ],
        fetch: (url, headers) async {
          fetched = url;
          return '#EXTM3U\n#EXTINF:-1,CCTV-1\nhttps://example.com/cctv1.m3u8\n';
        },
      );
      expect(fetched, 'http://xn--ihqu10cn4c.xn--z7x900a.live/list.m3u');
      expect(result.entries.single.title, 'CCTV-1');
      expect(result.failures, isEmpty);
    });
  });

  group('本地地址跳过', () {
    test('isLoopbackUrl 只认回环，不误伤局域网', () {
      expect(isLoopbackUrl('http://127.0.0.1:5266/x.m3u'), isTrue);
      expect(isLoopbackUrl('http://localhost:8080/x.m3u'), isTrue);
      expect(isLoopbackUrl('http://[::1]/x.m3u'), isTrue);
      expect(isLoopbackUrl('http://192.168.1.10:8080/x.m3u'), isFalse);
      expect(isLoopbackUrl('https://example.com/x.m3u'), isFalse);
    });

    test('本地条目不发请求、不报错，计入已跳过并保留原条目', () async {
      var fetches = 0;
      final result = await NestedExpander.expand(
        [
          entry('本地台', 'http://127.0.0.1:5266/list.m3u'),
          entry('本地台2', 'http://localhost:9000/list.txt'),
        ],
        fetch: (url, headers) async {
          fetches++;
          throw StateError('should not fetch local');
        },
      );
      expect(fetches, 0);
      expect(result.entries.length, 2);
      expect(result.failedCount, 0);
      expect(result.skippedLocalCount, 2);
      expect(result.notes.join(), contains('2 个本地地址已跳过'));
      expect(result.notes.join(), isNot(contains('Connection refused')));
    });
  });

  group('嵌套失败结构化', () {
    test('notes 只报计数，原始异常进 failures', () async {
      final result = await NestedExpander.expand(
        [
          entry('甲台', 'https://a.example/x.m3u'),
          entry('乙台', 'https://b.example/y.m3u'),
        ],
        fetch: (url, headers) async => url.contains('a.example')
            ? throw const SocketException("Failed host lookup: 'a.example'")
            : throw Exception('HTTP 404'),
      );
      expect(result.entries.length, 2); // originals kept
      expect(result.failedCount, 2);
      expect(result.notes.join(), contains('2 个嵌套列表抓取失败'));
      expect(result.notes.join(), isNot(contains('SocketException')));
      expect(result.notes.join(), isNot(contains('Failed host lookup')));
      final kinds = result.failures.map((f) => f.label).toSet();
      expect(kinds, containsAll(['域名无法解析', '服务器返回 404']));
    });
  });

  test('SubscriptionSource summary 持久化往返', () {
    const source = SubscriptionSource(
      id: 's1',
      name: '源',
      url: 'https://example.com/x.m3u',
      summary: '解析出 3 条',
      diagnostic: '详情',
    );
    final restored = SubscriptionSource.fromJson(source.toJson());
    expect(restored.summary, '解析出 3 条');
    expect(restored.diagnostic, '详情');
  });
}
