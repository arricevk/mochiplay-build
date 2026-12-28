import 'dart:convert';

/// Extraction / normalisation of per-source HTTP headers.
///
/// Anti-hotlink （防盗链） CDNs serve a placeholder video unless the
/// exact User-Agent / Referer / Cookie from the source config is sent.
/// TVBox lives carry `ua` and `header` fields, M3U rows carry
/// EXTVLCOPT/KODIPROP/`url|Key=Value` suffixes — all of these must be
/// preserved on the entry and forwarded on every fetch (playlist,
/// segments, probe, local proxy upstream).
class HeaderUtils {
  /// Canonical header name: `user-agent`/`ua` -> `User-Agent`, etc.
  /// Unknown names are title-cased per dash segment.
  static String canonicalName(String raw) {
    final k = raw.trim().toLowerCase().replaceAll('_', '-');
    switch (k) {
      case 'ua':
      case 'user-agent':
      case 'http-user-agent':
        return 'User-Agent';
      case 'referer':
      case 'referrer':
      case 'http-referer':
      case 'http-referrer':
        return 'Referer';
      case 'cookie':
      case 'http-cookie':
        return 'Cookie';
      case 'origin':
        return 'Origin';
      case 'host':
        return 'Host';
      default:
        return k
            .split('-')
            .map((s) => s.isEmpty ? s : '${s[0].toUpperCase()}${s.substring(1)}')
            .join('-');
    }
  }

  /// Headers safe to hand to mpv / the local proxy (v0.28.6):
  /// pan direct links now actually reach the player, and spider /
  /// parse-interface header blobs can carry CR/LF or other control
  /// characters (multi-line Cookie blobs) that media_kit joins
  /// into mpv's http-header-fields — a native-crash / header-
  /// injection shape. Strip control chars, drop invalid names,
  /// cap value length; normal UA/Referer/Cookie pass through.
  static Map<String, String> sanitizeForPlayback(
    Map<String, String> headers,
  ) {
    final out = <String, String>{};
    final nameRe = RegExp(r"^[!#\$%&'*+\-.^_`|~0-9A-Za-z]+$");
    headers.forEach((k, v) {
      final name = canonicalName(k);
      if (!nameRe.hasMatch(name)) return;
      var value = v.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ').trim();
      if (value.isEmpty) return;
      if (value.length > 4096) value = value.substring(0, 4096);
      out[name] = value;
    });
    return out;
  }

  static Map<String, String> canonicalize(Map<String, String> headers) {
    final out = <String, String>{};
    headers.forEach((k, v) {
      if (k.trim().isEmpty || v.trim().isEmpty) return;
      out[canonicalName(k)] = v.trim();
    });
    return out;
  }

  /// Parse a header blob in any of the shapes seen in configs:
  /// - Map: `{"User-Agent": "...", "Referer": "..."}`
  /// - JSON string of such a map
  /// - `Key=Value&Key2=Value2` (KODIPROP stream_headers, url| suffix)
  /// - `Key: Value` lines separated by \n or ;
  static Map<String, String> parseBlob(dynamic raw) {
    final out = <String, String>{};
    if (raw == null) return out;
    if (raw is Map) {
      raw.forEach((k, v) {
        if (v != null && v.toString().trim().isNotEmpty) {
          out[canonicalName(k.toString())] = v.toString().trim();
        }
      });
      return out;
    }
    var text = raw.toString().trim();
    if (text.isEmpty) return out;
    if (text.startsWith('{')) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) return parseBlob(decoded);
      } catch (_) {
        // fall through to key=value parsing
      }
    }
    // "Key: Value" lines (only when it really looks like that, so a
    // Cookie value containing ':' is not mangled).
    if (text.contains('\n') || RegExp(r'^[A-Za-z-]+:\s').hasMatch(text)) {
      for (final part in text.split(RegExp(r'[\n;]'))) {
        final colon = part.indexOf(':');
        if (colon > 0) {
          final k = part.substring(0, colon).trim();
          final v = part.substring(colon + 1).trim();
          if (k.isNotEmpty && v.isNotEmpty && !k.contains(' ')) {
            out[canonicalName(k)] = v;
          }
        }
      }
      if (out.isNotEmpty) return out;
    }
    for (final part in text.split('&')) {
      final eq = part.indexOf('=');
      if (eq > 0) {
        final k = _decode(part.substring(0, eq).trim());
        final v = _decode(part.substring(eq + 1).trim());
        if (k.isNotEmpty && v.isNotEmpty) out[canonicalName(k)] = v;
      }
    }
    return out;
  }

  static String _decode(String s) {
    try {
      return Uri.decodeComponent(s);
    } catch (_) {
      return s;
    }
  }

  /// Extract headers from a config object (TVBox live/channel/site,
  /// JSON catalog item): `ua`, `header`, `headers`, `referer`,
  /// `cookie`, `userAgent` fields in any combination.
  static Map<String, String> fromConfigMap(Map<String, dynamic> m) {
    final out = <String, String>{};
    for (final key in ['header', 'headers', 'httpHeaders', 'http_headers']) {
      out.addAll(parseBlob(m[key]));
    }
    final ua = m['ua'] ?? m['userAgent'] ?? m['user_agent'];
    if (ua != null && ua.toString().trim().isNotEmpty) {
      out['User-Agent'] = ua.toString().trim();
    }
    final referer = m['referer'] ?? m['referrer'];
    if (referer != null && referer.toString().trim().isNotEmpty) {
      out['Referer'] = referer.toString().trim();
    }
    final cookie = m['cookie'];
    if (cookie != null && cookie.toString().trim().isNotEmpty) {
      out['Cookie'] = cookie.toString().trim();
    }
    return out;
  }

  /// Split a `url|User-Agent=…|Referer=…` (TVBox/FongMi style) or
  /// `url$备注` suffixed stream URL into (cleanUrl, headers).
  static (String, Map<String, String>) splitUrlSuffix(String raw) {
    var url = raw.trim();
    final headers = <String, String>{};
    final pipe = url.indexOf('|');
    if (pipe > 0) {
      for (final part in url.substring(pipe + 1).split('|')) {
        headers.addAll(parseBlob(part.trim()));
      }
      url = url.substring(0, pipe).trim();
    }
    final dollar = url.indexOf(r'$');
    if (dollar > 0 && !url.substring(dollar).contains('://')) {
      url = url.substring(0, dollar).trim();
    }
    return (url, headers);
  }
}
