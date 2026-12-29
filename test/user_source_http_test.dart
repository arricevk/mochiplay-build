import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/io_client.dart';
import 'package:mochiplay/services/user_source_http.dart';

class _FakeCert implements X509Certificate {
  @override
  Uint8List get der => Uint8List(0);
  @override
  String get pem => '';
  @override
  Uint8List get sha1 => Uint8List(0);
  @override
  String get subject => 'CN=expired.example';
  @override
  String get issuer => 'CN=self-signed';
  @override
  DateTime get startValidity => DateTime(2020);
  @override
  DateTime get endValidity => DateTime(2021); // long expired
}

void main() {
  group('user-source http client factory', () {
    test('certificate policy accepts any cert/host/port', () {
      // HttpClient.badCertificateCallback is setter-only, so the
      // policy function itself is the testable unit; the factory
      // wires exactly this function (see user_source_http.dart).
      expect(
        acceptUserSourceCertificate(_FakeCert(), 'expired.example', 443),
        isTrue,
      );
      expect(
        acceptUserSourceCertificate(_FakeCert(), 'other.host', 8443),
        isTrue,
      );
    });

    test('raw HttpClient factory applies timeout + UA', () {
      final client = createUserSourceHttpClient(
        connectionTimeout: const Duration(seconds: 8),
        userAgent: 'MochiPlay-test',
      );
      addTearDown(() => client.close(force: true));
      expect(client.connectionTimeout, const Duration(seconds: 8));
      expect(client.userAgent, 'MochiPlay-test');
    });

    test('package:http client is IOClient-backed', () {
      final client = createUserSourceClient();
      addTearDown(client.close);
      expect(client, isA<IOClient>());
    });

    test('strict client pool tuning (credential requests)', () {
      final client = createStrictHttpClient();
      addTearDown(() => client.close(force: true));
      // Was: fresh default http.Client() per CloudDriver/SMS
      // object and per WebDAV PROPFIND (idle 15s, no connect
      // timeout, unbounded per-host sockets, pool discarded).
      expect(client.idleTimeout, const Duration(seconds: 90));
      expect(client.connectionTimeout, const Duration(seconds: 10));
      expect(client.maxConnectionsPerHost, 8);
      expect(client.autoUncompress, isTrue);
    });

    test('shared strict client is one long-lived pool', () {
      expect(identical(sharedStrictClient, sharedStrictClient), isTrue);
      expect(sharedStrictClient, isA<IOClient>());
    });
  });

  group('humanizeNetworkError', () {
    test('certificate / handshake failures', () {
      expect(
        humanizeNetworkError(
          const HandshakeException(
            'Handshake error in client (OS Error: '
            'CERTIFICATE_VERIFY_FAILED: certificate has expired)',
          ),
        ),
        '证书有问题',
      );
      expect(humanizeNetworkError(Exception('TLS handshake failed')), '证书有问题');
    });

    test('timeout', () {
      expect(humanizeNetworkError(TimeoutException('slow')), '请求超时');
      expect(humanizeNetworkError(Exception('Connection timed out')), '请求超时');
    });

    test('DNS failure', () {
      expect(
        humanizeNetworkError(
          const SocketException("Failed host lookup: 'x.example'"),
        ),
        contains('域名解析失败'),
      );
    });

    test('connection refused / reset', () {
      expect(
        humanizeNetworkError(const SocketException('Connection refused')),
        contains('连接不上'),
      );
    });

    test('HTTP status codes', () {
      expect(humanizeNetworkError(Exception('HTTP 404')), contains('404'));
      expect(humanizeNetworkError(Exception('HTTP 404')), contains('不存在'));
      expect(humanizeNetworkError(Exception('HTTP 403')), contains('403'));
      expect(humanizeNetworkError(Exception('HTTP 502')), contains('服务器出错'));
      expect(
        humanizeNetworkError(Exception('站点返回 HTTP 500，可换个站点试试')),
        contains('500'),
      );
    });

    test('no direct link / bad payload / fallback truncation', () {
      expect(humanizeNetworkError(Exception('解析接口没有返回直链')), contains('没有返回直链'));
      expect(
        humanizeNetworkError(const FormatException('bad json')),
        contains('看不懂'),
      );
      final long = humanizeNetworkError(Exception('x' * 200));
      expect(long.length, lessThanOrEqualTo(81));
    });
  });
}
