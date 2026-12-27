/// Human-readable subscription diagnostics.
///
/// Raw fetch errors (SocketException / FormatException / HTTP …) used
/// to be concatenated verbatim into the source diagnostic and dumped
/// into a SnackBar, producing a full-screen wall of English. This
/// module turns them into:
///  * a one-line summary for SnackBars ([buildSourceSummary]),
///  * a categorised detail text for the card's 查看详情 dialog
///    ([buildDiagnosticDetail]), with the raw errors kept in a
///    copyable section at the end.
/// It also normalises percent-encoded / IDN hosts (e.g.
/// `%E6%88%91%E4%B8%8D%E6%98%AF.%E8%82%A5%E7%8C%AB.live`) to punycode
/// so the system resolver can actually look them up, and detects
/// loopback URLs that should be skipped without a request.
library;

enum FetchFailureKind {
  dns,
  timeout,
  http,
  malformed,
  connectionRefused,
  connection,
  empty,
  localSkipped,
  other,
}

extension FetchFailureKindLabel on FetchFailureKind {
  String get label => switch (this) {
    FetchFailureKind.dns => '域名无法解析',
    FetchFailureKind.timeout => '连接超时',
    FetchFailureKind.http => '服务器返回错误',
    FetchFailureKind.malformed => '地址格式异常',
    FetchFailureKind.connectionRefused => '连接被拒绝',
    FetchFailureKind.connection => '网络连接失败',
    FetchFailureKind.empty => '列表为空',
    FetchFailureKind.localSkipped => '本地地址已跳过',
    FetchFailureKind.other => '其他错误',
  };
}

/// One nested-list fetch that did not expand (or was skipped).
class FetchFailure {
  const FetchFailure({
    required this.title,
    required this.url,
    required this.kind,
    required this.raw,
    this.httpStatus,
  });

  final String title;
  final String url;
  final FetchFailureKind kind;

  /// Original exception text, kept for the copyable detail section.
  final String raw;
  final int? httpStatus;

  bool get isSkipped => kind == FetchFailureKind.localSkipped;

  String get label => kind == FetchFailureKind.http && httpStatus != null
      ? '服务器返回 $httpStatus'
      : kind.label;
}

/// Classify a raw fetch error into a human category.
({FetchFailureKind kind, int? httpStatus}) classifyFetchError(Object error) {
  final text = error.toString();
  final lower = text.toLowerCase();
  final http = RegExp(r'http\s*(\d{3})').firstMatch(lower);
  if (lower.contains('timeoutexception') ||
      lower.contains('timed out') ||
      lower.contains('timeout')) {
    return (kind: FetchFailureKind.timeout, httpStatus: null);
  }
  if (http != null) {
    return (
      kind: FetchFailureKind.http,
      httpStatus: int.tryParse(http.group(1)!),
    );
  }
  if (lower.contains('failed host lookup') ||
      lower.contains('no address associated') ||
      lower.contains('name or service not known') ||
      lower.contains('nodename nor servname') ||
      lower.contains('temporary failure in name resolution')) {
    return (kind: FetchFailureKind.dns, httpStatus: null);
  }
  if (lower.contains('connection refused')) {
    return (kind: FetchFailureKind.connectionRefused, httpStatus: null);
  }
  if (error is FormatException ||
      lower.contains('formatexception') ||
      lower.contains('invalid character') ||
      lower.contains('invalid url') ||
      lower.contains('invalid host') ||
      lower.contains('invalid uri')) {
    return (kind: FetchFailureKind.malformed, httpStatus: null);
  }
  if (lower.contains('socketexception') ||
      lower.contains('connection closed') ||
      lower.contains('connection reset') ||
      lower.contains('handshake') ||
      lower.contains('certificate')) {
    return (kind: FetchFailureKind.connection, httpStatus: null);
  }
  return (kind: FetchFailureKind.other, httpStatus: null);
}

/// Short human sentence for a top-level subscription fetch/parse error.
/// Already-human Chinese messages pass through (trimmed); raw English
/// exceptions become a category sentence. The raw text belongs in the
/// detail view, not the SnackBar.
String humanizeFetchError(Object error) {
  var text = error.toString().trim();
  // Strip the exception-type prefix so already-human Chinese
  // messages (e.g. FormatException: 无法识别订阅格式…) pass through.
  text = text.replaceFirst(
    RegExp(r'^(FormatException|Exception|StateError): '),
    '',
  );
  final hasChinese = RegExp(r'[一-鿿]').hasMatch(text);
  final looksRaw = RegExp(
    r'SocketException|TimeoutException|Failed host lookup',
  ).hasMatch(text);
  if (hasChinese && !looksRaw) {
    // e.g. 无法识别订阅格式… / 服务器返回内容：… — keep, but stay short.
    final firstLine = text.split('\n').first.trim();
    return firstLine.length > 90 ? '${firstLine.substring(0, 90)}…' : firstLine;
  }
  final (kind: kind, httpStatus: status) = classifyFetchError(error);
  return switch (kind) {
    FetchFailureKind.dns => '域名无法解析，请检查订阅地址或网络',
    FetchFailureKind.timeout => '连接超时，请稍后重试',
    FetchFailureKind.http => '服务器返回 ${status ?? '错误'}，订阅地址可能已失效',
    FetchFailureKind.malformed => '订阅地址格式异常，请检查地址',
    FetchFailureKind.connectionRefused => '连接被拒绝，服务器可能未开放',
    FetchFailureKind.connection => '网络连接失败，请检查网络后重试',
    _ => '解析失败，可在订阅卡片「查看详情」里看原因',
  };
}

/// One-line summary shown after adding/refreshing a source, e.g.
/// `解析出 320 条，站点 12 个，3 个嵌套列表抓取失败，已保留原条目`.
String buildSourceSummary({
  required int itemCount,
  int siteCount = 0,
  List<FetchFailure> failures = const [],
}) {
  final failed = failures.where((f) => !f.isSkipped).length;
  final skipped = failures.where((f) => f.isSkipped).length;
  final parts = <String>[
    '解析出 $itemCount 条',
    if (siteCount > 0) '站点 $siteCount 个',
    if (failed > 0) '$failed 个嵌套列表抓取失败，已保留原条目',
    if (skipped > 0) '$skipped 个本地地址已跳过',
  ];
  return parts.join('，');
}

/// Categorised detail for the 查看详情 dialog: header lines, failures
/// grouped by category with counts and entry titles, then the raw
/// exceptions in a copyable trailing section.
String buildDiagnosticDetail({
  required List<String> header,
  List<FetchFailure> failures = const [],
  int maxTitlesPerCategory = 20,
  int maxRawEntries = 50,
}) {
  final buf = StringBuffer(header.join('\n'));
  if (failures.isEmpty) return buf.toString();

  // Group by display label so HTTP 404 / 500 stay separate.
  final groups = <String, List<FetchFailure>>{};
  for (final f in failures) {
    groups.putIfAbsent(f.label, () => []).add(f);
  }
  final ordered = groups.entries.toList()
    ..sort((a, b) {
      // Skipped-local last; otherwise biggest group first.
      final aSkip = a.value.first.isSkipped ? 1 : 0;
      final bSkip = b.value.first.isSkipped ? 1 : 0;
      if (aSkip != bSkip) return aSkip.compareTo(bSkip);
      return b.value.length.compareTo(a.value.length);
    });

  buf.write('\n\n嵌套列表问题（共 ${failures.length} 个）：');
  for (final group in ordered) {
    final titles = group.value.map((f) => f.title).toList();
    final shown = titles.take(maxTitlesPerCategory).join('、');
    final rest = titles.length - maxTitlesPerCategory;
    buf.write(
      '\n· ${group.key} ×${titles.length}：$shown'
      '${rest > 0 ? '…等 $rest 个' : ''}',
    );
  }

  buf.write('\n\n原始异常（可复制反馈）：');
  for (final f in failures.take(maxRawEntries)) {
    buf.write('\n「${f.title}」${f.url}\n  ${f.raw}');
  }
  if (failures.length > maxRawEntries) {
    buf.write('\n…其余 ${failures.length - maxRawEntries} 条原始异常已省略');
  }
  return buf.toString();
}

final _authorityRe = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*://)([^/?#]*)(.*)$');

/// Split a URL into (prefix incl. scheme, userinfo, host, port, rest).
/// Returns null when there is no `scheme://authority` part.
(String, String, String, String, String)? _splitUrl(String url) {
  final m = _authorityRe.firstMatch(url.trim());
  if (m == null) return null;
  var authority = m.group(2)!;
  var userinfo = '';
  final at = authority.lastIndexOf('@');
  if (at >= 0) {
    userinfo = authority.substring(0, at + 1);
    authority = authority.substring(at + 1);
  }
  String host;
  var port = '';
  if (authority.startsWith('[')) {
    final close = authority.indexOf(']');
    if (close < 0) return null;
    host = authority.substring(0, close + 1);
    port = authority.substring(close + 1);
  } else {
    final colon = authority.lastIndexOf(':');
    if (colon >= 0) {
      host = authority.substring(0, colon);
      port = authority.substring(colon);
    } else {
      host = authority;
    }
  }
  if (host.isEmpty) return null;
  return (m.group(1)!, userinfo, host, port, m.group(3)!);
}

/// True for loopback URLs (127.0.0.0/8, localhost, ::1, 0.0.0.0).
/// Nested entries pointing at the publisher's own machine can never
/// work on the user's phone, so they are skipped without a request.
/// LAN addresses (192.168.* etc.) are NOT skipped — they may be the
/// user's own home server.
bool isLoopbackUrl(String url) {
  final parts = _splitUrl(normalizeHostUrl(url));
  if (parts == null) return false;
  var host = parts.$3.toLowerCase();
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.substring(1, host.length - 1);
  }
  if (host == 'localhost' || host.endsWith('.localhost')) return true;
  if (host == '::1' || host == '0.0.0.0') return true;
  return RegExp(r'^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$').hasMatch(host);
}

/// Normalise a URL whose host is percent-encoded or contains raw
/// non-ASCII (IDN): decode each label, then punycode-encode labels
/// that need it, e.g.
/// `http://%E6%88%91%E4%B8%8D%E6%98%AF.%E8%82%A5%E7%8C%AB.live/x.m3u`
/// → `http://xn--ihqu10cn4c.xn--z7x900a.live/x.m3u`.
/// Plain ASCII URLs are returned unchanged; undecodable hosts are
/// returned unchanged too (the fetch then fails as 地址格式异常).
String normalizeHostUrl(String url) {
  final parts = _splitUrl(url);
  if (parts == null) return url;
  final (prefix, userinfo, host, port, rest) = parts;
  if (host.startsWith('[')) return url; // IPv6 literal
  final needsWork = host.contains('%') || host.runes.any((r) => r > 127);
  if (!needsWork) return url;
  final labels = <String>[];
  for (final label in host.split('.')) {
    var decoded = label;
    if (label.contains('%')) {
      try {
        decoded = Uri.decodeComponent(label);
      } catch (_) {
        return url;
      }
    }
    if (decoded.isEmpty || decoded.contains(RegExp(r'[\s/?#@:\[\]]'))) {
      return url;
    }
    labels.add(
      decoded.runes.any((r) => r > 127)
          ? 'xn--${punycodeEncode(decoded)}'
          : decoded,
    );
  }
  return '$prefix$userinfo${labels.join('.')}$port$rest';
}

/// RFC 3492 punycode encoding of one IDN label (without the `xn--`
/// prefix). Dart has no built-in IDNA, and handing the decoded
/// Unicode host to HttpClient just re-percent-encodes it, which the
/// resolver rejects — so encode properly here.
String punycodeEncode(String input) {
  const base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700;
  const initialBias = 72, initialN = 128;
  final runes = input.runes.toList();
  final out = StringBuffer();
  for (final r in runes) {
    if (r < 128) out.writeCharCode(r);
  }
  final basicCount = out.length;
  var handled = basicCount;
  if (basicCount > 0) out.write('-');

  int adapt(int delta, int numPoints, bool first) {
    delta = first ? delta ~/ damp : delta ~/ 2;
    delta += delta ~/ numPoints;
    var k = 0;
    while (delta > ((base - tMin) * tMax) ~/ 2) {
      delta ~/= base - tMin;
      k += base;
    }
    return k + ((base - tMin + 1) * delta) ~/ (delta + skew);
  }

  String digit(int d) => String.fromCharCode(d < 26 ? 0x61 + d : 0x30 + d - 26);

  var n = initialN;
  var delta = 0;
  var bias = initialBias;
  while (handled < runes.length) {
    var m = 0x7fffffff;
    for (final r in runes) {
      if (r >= n && r < m) m = r;
    }
    delta += (m - n) * (handled + 1);
    n = m;
    for (final r in runes) {
      if (r < n) delta++;
      if (r == n) {
        var q = delta;
        for (var k = base; ; k += base) {
          final t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias);
          if (q < t) break;
          out.write(digit(t + (q - t) % (base - t)));
          q = (q - t) ~/ (base - t);
        }
        out.write(digit(q));
        bias = adapt(delta, handled + 1, handled == basicCount);
        delta = 0;
        handled++;
      }
    }
    delta++;
    n++;
  }
  return out.toString();
}
