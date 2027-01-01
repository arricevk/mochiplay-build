import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/hls_proxy.dart';
import 'package:mochiplay/services/pan123_self.dart';
import 'package:mochiplay/services/pan139_self.dart';

void main() {
  test('2-in-flight pipeline opens only after first byte', () {
    // Before first byte: first segment owns the pipe (v62).
    expect(startupPrefetchLimit(limit: 8, demandServed: 0), 1);
    expect(
      startupPrefetchLimit(limit: 8, demandServed: 0, demandInFlight: 1),
      0,
    );
    // After first byte, demand joined prefetch: one extra.
    expect(
      startupPrefetchLimit(
        limit: 8,
        demandServed: 0,
        demandInFlight: 1,
        firstByteSeen: true,
        demandJoinedPrefetch: true,
      ),
      2,
    );
    // After first byte, demand on its own: one beside it.
    expect(
      startupPrefetchLimit(
        limit: 8,
        demandServed: 0,
        demandInFlight: 1,
        firstByteSeen: true,
      ),
      1,
    );
    // Served: full concurrency.
    expect(
      startupPrefetchLimit(
        limit: 8,
        demandServed: 1,
        firstByteSeen: true,
        demandJoinedPrefetch: true,
      ),
      8,
    );
  });

  test('123 OAuth token channel recognition', () {
    final j = pan123OAuthTokens(
      '{"access_token":"abc123","refresh_token":"r1"}',
    );
    expect(j?.accessToken, 'abc123');
    expect(j?.refreshToken, 'r1');
    expect(pan123OAuthTokens('a' * 40)?.accessToken, 'a' * 40);
    expect(pan123OAuthTokens('13800000000'), isNull);
    expect(pan123OAuthTokens('user@example.com'), isNull);
    expect(pan123OAuthTokens(''), isNull);
  });

  test('139 mail cookie recognition', () {
    const full = 'RMKEY=x; Os_SSo_Sid=y; authorization=<redacted>';
    expect(pan139MailCookie(full), 'RMKEY=x; Os_SSo_Sid=y');
    expect(pan139MailCookieOnly(full), isFalse);
    expect(pan139MailCookieOnly('RMKEY=x; Os_SSo_Sid=y'), isTrue);
    expect(pan139MailCookie('RMKEY=x'), '');
  });
}
