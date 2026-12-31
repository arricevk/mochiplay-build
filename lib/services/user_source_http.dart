import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// HTTP clients for **user-configured source** requests only:
/// subscription lists, TVBox sites, parses （解析） interfaces, play-page
/// scraping and stream probes — i.e. endpoints the user added
/// themselves, whose servers very often ship expired / self-signed /
/// mismatched certificates (the screenshot case: 解析接口「西瓜」
/// HandshakeException CERTIFICATE_VERIFY_FAILED while the site itself
/// browsed fine).
///
/// These clients therefore accept any certificate
/// (`badCertificateCallback => true`), exactly like the player's
/// long-standing mpv `tls-verify=no` and the HLS proxy's upstream
/// client: the stream itself already plays unverified, so verifying
/// only the resolve step just makes playable sources fail earlier.
///
/// Scope boundary — do NOT use this for anything carrying credentials
/// or account data. Cloud-drive login / SMS login
/// (cloud_drives.dart / cloud_sms.dart) and WebDAV keep the default
/// strict-verification client on purpose.

/// Certificate policy for user-source requests: accept all. Split out
/// as a named function so the policy is unit-testable and greppable.
bool acceptUserSourceCertificate(
  X509Certificate certificate,
  String host,
  int port,
) => true;

/// Raw [HttpClient] for user-source requests (probes etc.).
HttpClient createUserSourceHttpClient({
  Duration? connectionTimeout,
  String? userAgent,
}) {
  final client = HttpClient()
    ..badCertificateCallback = acceptUserSourceCertificate
    // v0.20 connection-reuse tuning. Dart defaults were silently
    // breaking keep-alive: idleTimeout 15s dropped pooled TLS
    // connections between resolve stages / screening batches /
    // detail->play taps, so the next request repaid DNS+TCP+TLS
    // (the "网速够但调用慢" complaint). 90s keeps the pool warm
    // across normal browsing pauses; servers that close earlier
    // are handled by dart:io retrying on a fresh socket.
    ..idleTimeout = const Duration(seconds: 90)
    // Bound per-host sockets: screening runs up to 16 workers and
    // several may hit the same host; an unbounded pool floods it
    // (and the phone's socket table) for no throughput gain.
    ..maxConnectionsPerHost = 8
    ..autoUncompress = true
    ..connectionTimeout = connectionTimeout ?? const Duration(seconds: 10);
  if (userAgent != null) client.userAgent = userAgent;
  return client;
}

/// package:http client for user-source requests, backed by
/// [createUserSourceHttpClient]. Keep one long-lived instance for
/// connection reuse (AppState does).
http.Client createUserSourceClient({
  Duration? connectionTimeout,
  String? userAgent,
}) => IOClient(
  createUserSourceHttpClient(
    connectionTimeout: connectionTimeout,
    userAgent: userAgent,
  ),
);

/// Raw [HttpClient] for **credential-carrying** requests (cloud
/// drives, SMS login, WebDAV): certificate verification stays at
/// the strict dart:io default (no badCertificateCallback), but the
/// pool is tuned like the user-source one. The previous code made
/// a fresh default `http.Client()` per CloudDriver / SMS-login
/// object — and WebDAV `request.send()` made (and closed) one per
/// PROPFIND — so every browse/resolve/search step repaid
/// DNS+TCP+TLS, and the 15s default idleTimeout dropped pooled
/// connections between taps anyway. idleTimeout 15s -> 90s (6x),
/// connectionTimeout none -> 10s (fail a dead host instead of
/// hanging to the caller's 20-30s wrapper), per-host sockets
/// unbounded -> 8 (drive/WebDAV flows are near-sequential; 8 is
/// already generous headroom).
HttpClient createStrictHttpClient() => HttpClient()
  ..idleTimeout = const Duration(seconds: 90)
  ..maxConnectionsPerHost = 8
  ..autoUncompress = true
  ..connectionTimeout = const Duration(seconds: 10);

/// The one shared strict client. Never close it: its pool is the
/// point. Callers that need isolation (tests) inject their own.
final http.Client sharedStrictClient = IOClient(createStrictHttpClient());

/// Shared raw user-source client for stream probes (v0.28.48).
/// Probes used to create + force-close a fresh HttpClient per
/// call, repaying DNS+TCP+TLS every time and never reusing the
/// connection the HLS proxy / next probe could have shared.
/// Never close it. Per-request headers (UA etc.) are set on the
/// request itself.
final HttpClient sharedUserSourceHttpClient = createUserSourceHttpClient(
  connectionTimeout: const Duration(seconds: 8),
);

/// Human-readable (Chinese) description of a user-source request
/// failure, for the error panel. The raw exception is kept separately
/// by callers (expandable 详情 / copy), never shown as the headline.
///
/// Examples:
/// - HandshakeException CERTIFICATE_VERIFY_FAILED → `证书有问题`
/// - TimeoutException → `请求超时`
/// - SocketException Failed host lookup → `域名解析失败（…）`
/// - HTTP 404 → `返回 HTTP 404（地址不存在或已失效）`
String humanizeNetworkError(Object error) {
  if (error is TimeoutException) return '请求超时';
  final raw = error.toString();
  final lower = raw.toLowerCase();

  if (lower.contains('certificate_verify_failed') ||
      lower.contains('handshakeexception') ||
      lower.contains('handshake') ||
      lower.contains('certificate') ||
      lower.contains('tls') ||
      lower.contains('ssl')) {
    return '证书有问题';
  }
  if (lower.contains('timed out') ||
      lower.contains('timeout') ||
      lower.contains('超时')) {
    return '请求超时';
  }
  if (lower.contains('failed host lookup') ||
      lower.contains('failed to resolve') ||
      lower.contains('name or service not known') ||
      lower.contains('nodename nor servname') ||
      lower.contains('no address associated') ||
      lower.contains('dns')) {
    return '域名解析失败（DNS 问题或域名不存在）';
  }
  if (lower.contains('connection refused') ||
      lower.contains('connection reset') ||
      lower.contains('connection closed') ||
      lower.contains('network is unreachable') ||
      lower.contains('socketexception') ||
      lower.contains('socket')) {
    return '连接不上（网络不可达或对方拒绝连接）';
  }
  final httpCode =
      RegExp(r'http(?: error|/| status)?\s*(\d{3})').firstMatch(lower) ??
      RegExp(r'\b(403|404|410|429|5\d\d)\b').firstMatch(lower);
  if (httpCode != null) {
    final code = httpCode.group(1)!;
    return switch (code) {
      '403' => '返回 HTTP 403（被对方拒绝，可能需要特定请求头）',
      '404' || '410' => '返回 HTTP $code（地址不存在或已失效）',
      '429' => '返回 HTTP 429（请求太频繁，被限流）',
      _ when code.startsWith('5') => '对方服务器出错（HTTP $code）',
      _ => '返回 HTTP $code',
    };
  }
  if (lower.contains('没有返回直链') || lower.contains('未返回')) {
    // v0.28.35: keep the interface code/message tail — collapsing
    // to a bare 「没有返回直链」 hid which 139 call failed and why.
    var msg = raw.replaceFirst('Exception: ', '').trim();
    if (msg.length > 160) msg = '${msg.substring(0, 160)}…';
    return msg.isEmpty ? '没有返回直链' : msg;
  }
  if (lower.contains('formatexception') || lower.contains('json')) {
    return '返回内容看不懂（不是有效的解析结果）';
  }
  if (lower.contains('clientexception')) {
    return '网络请求失败（连接中断）';
  }
  var msg = raw;
  if (msg.startsWith('Exception: ')) msg = msg.substring(11);
  msg = msg.trim();
  if (msg.isEmpty) return '未知错误';
  return msg.length > 80 ? '${msg.substring(0, 80)}…' : msg;
}

/// Per-host circuit breaker with TTL (v0.28.36).
///
/// Screening / aggregate search can fire dozens of requests at
/// a dead host, each paying the full connect timeout. After
/// [failureThreshold] consecutive network/5xx failures the host
/// opens for [openTtl]: calls fail fast with a readable reason.
/// After the TTL one half-open probe is allowed; success closes
/// the circuit, failure re-opens it. 4xx answers prove the host
/// is alive and never count as failures.
class HostCircuitBreaker {
  HostCircuitBreaker({
    this.failureThreshold = 5,
    this.openTtl = const Duration(seconds: 60),
  });

  final int failureThreshold;
  final Duration openTtl;
  final Map<String, ({int failures, DateTime? openedAt})> _hosts = {};

  /// Remaining open time for [host], or null when calls may pass.
  Duration? openRemaining(String host, {DateTime? now}) {
    final state = _hosts[host.toLowerCase()];
    final openedAt = state?.openedAt;
    if (openedAt == null) return null;
    final elapsed = (now ?? DateTime.now()).difference(openedAt);
    if (elapsed >= openTtl) return null; // half-open probe allowed
    return openTtl - elapsed;
  }

  bool isOpen(String host, {DateTime? now}) =>
      openRemaining(host, now: now) != null;

  void recordSuccess(String host) => _hosts.remove(host.toLowerCase());

  void recordFailure(String host, {DateTime? now}) {
    final key = host.toLowerCase();
    final at = now ?? DateTime.now();
    final prev = _hosts[key];
    // A failure after the TTL was the half-open probe: re-open.
    if (prev?.openedAt != null && at.difference(prev!.openedAt!) >= openTtl) {
      _hosts[key] = (failures: failureThreshold, openedAt: at);
      return;
    }
    final failures = (prev?.failures ?? 0) + 1;
    _hosts[key] = (
      failures: failures,
      openedAt: failures >= failureThreshold ? at : prev?.openedAt,
    );
    if (_hosts.length > 512) {
      _hosts.removeWhere((_, v) => v.openedAt == null && v.failures < 2);
    }
  }

  void clear() => _hosts.clear();
}

/// Shared breaker for browsing/screening fetches.
final HostCircuitBreaker sharedHostCircuitBreaker = HostCircuitBreaker();

/// Whether an HTTP status counts toward the circuit: 5xx and
/// 429 are host distress; other 4xx prove the host answers.
bool hostFailureStatus(int statusCode) =>
    statusCode >= 500 || statusCode == 429;
