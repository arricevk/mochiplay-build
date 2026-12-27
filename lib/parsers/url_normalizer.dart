import 'dart:convert';

/// Play-URL normalisation for the address formats found in user
/// subscriptions (MacCMS `vod_play_url`, TVBox lives, text lists):
///
/// - `thunder://` / `qqdl://` / `flashget://` download-tool wrappers are
///   base64-decoded back to the inner address;
/// - protocol-relative `//host/path` gets `https:`;
/// - a bare `host/path` that looks like a domain gets `https://`;
/// - spaces / Chinese / other unsafe characters are percent-encoded
///   (existing `%XX` escapes are left alone, never double-encoded);
/// - `http/https/ftp/rtsp/rtmp/srt/udp/mms` (and friends) pass through;
/// - relative paths (`/a/b.m3u8`, `a/b.m3u8`) are kept as-is: without a
///   base URL there is nothing sensible to resolve them against.
///
/// Top-level functions are the contract other pages call; [UrlNormalizer]
/// is a thin static alias for discoverability.

const _passthroughSchemes = {
  'http',
  'https',
  'ftp',
  'rtsp',
  'rtsps',
  'rtmp',
  'rtmps',
  'rtp',
  'srt',
  'udp',
  'mms',
  'mmsh',
  'ws',
  'wss',
};

const _wrapperSchemes = {'thunder', 'qqdl', 'flashget'};

final _schemeRe = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*):(.*)$', dotAll: true);

/// host[:port] where host is a dotted domain or an IPv4 literal.
final _domainLikeRe = RegExp(
  r'^(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}(?::\d{1,5})?(?:[/?#].*)?$',
  dotAll: true,
);
final _ipv4LikeRe = RegExp(
  r'^(?:\d{1,3}\.){3}\d{1,3}(?::\d{1,5})?(?:[/?#].*)?$',
  dotAll: true,
);

/// True when [s] (no scheme) starts with something that looks like a
/// domain / IPv4 host, e.g. `cdn.example.com/a.m3u8`, `1.2.3.4:8080/live`.
/// Plain relative paths (`a/b.m3u8`, `movie.mp4`) return false.
bool looksLikeDomainUrl(String s) {
  final t = s.trim();
  if (t.isEmpty || t.startsWith('/') || t.startsWith('.')) return false;
  if (RegExp(r'^localhost(?::\d{1,5})?(?:[/?#].*)?$', dotAll: true)
      .hasMatch(t)) {
    return true;
  }
  // A file name like `movie.mp4` also matches the domain shape; require
  // a path/query/port or a known TLD-ish tail that is not a media ext.
  if (_ipv4LikeRe.hasMatch(t)) return true;
  if (!_domainLikeRe.hasMatch(t)) return false;
  final hostPart = t.split(RegExp(r'[/?#]')).first;
  final hasPathOrPort = t.length > hostPart.length || hostPart.contains(':');
  if (hasPathOrPort) return true;
  final tld = hostPart.split('.').last.toLowerCase();
  return !_mediaExtensions.contains(tld);
}

String normalizePlayUrl(String raw) => _normalizePlayUrl(raw);

String _normalizePlayUrl(String raw) {
  var url = raw.trim();
  // Surrounding quotes from sloppy copy/paste or JSON-ish text.
  if (url.length >= 2 &&
      ((url.startsWith('"') && url.endsWith('"')) ||
          (url.startsWith("'") && url.endsWith("'")))) {
    url = url.substring(1, url.length - 1).trim();
  }
  if (url.isEmpty) return url;

  // Download-tool wrappers: decode and recurse on the inner address
  // (which may itself be magnet:/https:/another wrapper).
  final schemeMatch = _schemeRe.firstMatch(url);
  final scheme = schemeMatch?.group(1)?.toLowerCase();
  if (scheme != null && _wrapperSchemes.contains(scheme)) {
    final inner = _decodeWrapper(scheme, schemeMatch!.group(2)!);
    if (inner != null && inner.trim().isNotEmpty) {
      return _normalizePlayUrl(inner);
    }
    return url; // undecodable: hand back untouched
  }

  // Protocol-relative.
  if (url.startsWith('//')) {
    return _encodeUnsafe('https:$url');
  }

  if (scheme != null) {
    if (scheme == 'magnet' || scheme == 'ed2k') return url;
    if (_passthroughSchemes.contains(scheme)) {
      var rest = schemeMatch!.group(2)!;
      // Dirty `https:host/path`, `https:/host/path`, `https:\\host\path`.
      rest = rest.replaceAll('\\', '/');
      if (!rest.startsWith('//')) {
        rest = '//${rest.replaceFirst(RegExp(r'^/+'), '')}';
      }
      return _encodeUnsafe('$scheme:$rest');
    }
    // Unknown scheme (intent:, blob:, file:, …): leave untouched.
    return url;
  }

  // No scheme: bare domain gets https://, relative paths stay relative.
  if (looksLikeDomainUrl(url)) {
    return _encodeUnsafe('https://${url.replaceAll('\\', '/')}');
  }
  return _encodeUnsafe(url);
}

/// Human-readable problem for addresses the player cannot open, or
/// null when there is nothing obviously wrong.
String? playUrlProblem(String raw) => _playUrlProblem(raw);

String? _playUrlProblem(String raw) {
  final url = raw.trim();
  if (url.isEmpty) return '播放地址为空';
  final normalized = _normalizePlayUrl(url).toLowerCase();
  if (normalized.startsWith('magnet:')) {
    return '不支持磁力链接（magnet），可复制到下载工具下载后本地播放';
  }
  if (normalized.startsWith('ed2k://')) {
    return '不支持电驴链接（ed2k），可复制到下载工具下载后本地播放';
  }
  return null;
}

const _mediaExtensions = {
  'm3u8',
  'm3u',
  'mpd',
  'ts',
  'm2ts',
  'mts',
  'flv',
  'f4v',
  'mp4',
  'm4v',
  'mkv',
  'mov',
  'wmv',
  'avi',
  'rmvb',
  'rm',
  'webm',
  'mpg',
  'mpeg',
  '3gp',
  'asf',
  'vob',
  'divx',
  'mp3',
  'm4a',
  'aac',
  'ogg',
  'wav',
  'flac',
};

const _streamSchemes = {
  'rtsp',
  'rtsps',
  'rtmp',
  'rtmps',
  'rtp',
  'srt',
  'udp',
  'mms',
  'mmsh',
};

String? _extensionOf(String url) {
  var path = url.trim();
  // Drop query/fragment; an extension hiding in the query is handled
  // separately by looksLikeMediaUrl.
  final cut = path.indexOf(RegExp(r'[?#]'));
  if (cut >= 0) path = path.substring(0, cut);
  final lastSegment = path.split('/').last;
  final dot = lastSegment.lastIndexOf('.');
  if (dot <= 0 || dot == lastSegment.length - 1) return null;
  final ext = lastSegment.substring(dot + 1).toLowerCase();
  // Extensions are short alphanumerics; anything else is not one.
  if (!RegExp(r'^[a-z0-9]{2,5}$').hasMatch(ext)) return null;
  return ext;
}

/// True when the URL itself looks like a direct media/stream address
/// (known extension or a common streaming path shape). Extensionless
/// URLs return false — the player sniffs Content-Type for those.
bool looksLikeMediaUrl(String url) => _looksLikeMediaUrl(url);

bool _looksLikeMediaUrl(String url) {
  final u = _normalizePlayUrl(url);
  if (u.isEmpty) return false;
  final lower = u.toLowerCase();
  final scheme = _schemeRe.firstMatch(lower)?.group(1);
  if (scheme != null && _streamSchemes.contains(scheme)) return true;
  final ext = _extensionOf(u);
  if (ext != null && _mediaExtensions.contains(ext)) return true;
  // Extension buried in the query, e.g. `play.php?type=m3u8&id=1` or
  // `get?file=a.m3u8`.
  if (RegExp(
    r'[?&#](?:(?:type|format)=[^&#]*\b(?:m3u8|mpd|flv|mp4)\b'
    r'|(?:file|url)=[^&#]*\.(?:m3u8|mpd|flv|mp4)\b)',
  ).hasMatch(lower)) {
    return true;
  }
  // Common streaming path shapes without an extension.
  final path = lower.split('?').first.split('#').first;
  if (path.contains('/hls/') ||
      path.contains('/dash/') ||
      path.endsWith('/hls') ||
      path.endsWith('/playlist') ||
      path.contains('/playlist/')) {
    return true;
  }
  return false;
}

/// Short format tag for UI: HLS / DASH / FLV / TS / MP4 / …, or null
/// when the URL gives no hint.
String? mediaKindLabel(String url) => _mediaKindLabel(url);

String? _mediaKindLabel(String url) {
  final u = _normalizePlayUrl(url);
  final lower = u.toLowerCase();
  final scheme = _schemeRe.firstMatch(lower)?.group(1);
  switch (scheme) {
    case 'rtsp':
    case 'rtsps':
      return 'RTSP';
    case 'rtmp':
    case 'rtmps':
      return 'RTMP';
    case 'srt':
      return 'SRT';
    case 'udp':
    case 'rtp':
      return 'UDP';
    case 'mms':
    case 'mmsh':
      return 'MMS';
    case 'ftp':
      break; // fall through to extension
  }
  switch (_extensionOf(u)) {
    case 'm3u8':
    case 'm3u':
      return 'HLS';
    case 'mpd':
      return 'DASH';
    case 'flv':
    case 'f4v':
      return 'FLV';
    case 'ts':
    case 'm2ts':
    case 'mts':
      return 'TS';
    case 'mp4':
    case 'm4v':
      return 'MP4';
    case 'mkv':
      return 'MKV';
    case 'mov':
      return 'MOV';
    case 'webm':
      return 'WEBM';
    case 'wmv':
    case 'asf':
      return 'WMV';
    case 'avi':
      return 'AVI';
    case 'rmvb':
    case 'rm':
      return 'RMVB';
    case 'mp3':
    case 'm4a':
    case 'aac':
    case 'ogg':
    case 'wav':
    case 'flac':
      return '音频';
    case null:
      break;
    default:
      break;
  }
  if (lower.contains('/hls/') || lower.contains('type=m3u8')) return 'HLS';
  if (lower.contains('/dash/')) return 'DASH';
  return null;
}

/// Decode a thunder/qqdl/flashget payload to the inner address.
/// thunder wraps `AA<url>ZZ`, flashget wraps `[FLASHGET]<url>[FLASHGET]`,
/// qqdl is plain base64 of the URL. Tolerates missing padding and the
/// URL-safe alphabet; returns null when undecodable.
String? _decodeWrapper(String scheme, String payload) {
  var body = payload.trim();
  if (body.startsWith('//')) body = body.substring(2);
  // Payload may be percent-encoded or carry a trailing remark.
  try {
    body = Uri.decodeComponent(body);
  } catch (_) {
    // keep as-is
  }
  body = body.trim().split(RegExp(r'\s')).first;
  if (body.isEmpty) return null;
  var b64 = body.replaceAll('-', '+').replaceAll('_', '/');
  // Strip any non-base64 tail (remarks glued on without a separator
  // would corrupt the decode; a clean payload is pure base64).
  final clean = RegExp(r'^[A-Za-z0-9+/=]+').firstMatch(b64)?.group(0);
  if (clean == null || clean.length < 8) return null;
  b64 = clean;
  final rem = b64.length % 4;
  if (rem == 1) return null; // cannot be valid base64
  if (rem != 0) b64 = b64.padRight(b64.length + (4 - rem), '=');
  List<int> bytes;
  try {
    bytes = base64Decode(b64);
  } catch (_) {
    return null;
  }
  String text;
  try {
    text = utf8.decode(bytes);
  } catch (_) {
    text = latin1.decode(bytes);
  }
  text = text.trim();
  // Strip the wrapper markers (case-insensitive for flashget).
  if (scheme == 'thunder') {
    if (text.startsWith('AA')) text = text.substring(2);
    if (text.endsWith('ZZ')) text = text.substring(0, text.length - 2);
  } else if (scheme == 'flashget') {
    text = text
        .replaceFirst(RegExp(r'^\[FLASHGET\]', caseSensitive: false), '')
        .replaceFirst(RegExp(r'\[FLASHGET\]$', caseSensitive: false), '');
  }
  text = text.trim();
  // Sanity: the inner payload must look like an address, otherwise the
  // base64 was probably not a wrapper at all.
  if (text.isEmpty ||
      !(text.contains('://') ||
          text.toLowerCase().startsWith('magnet:') ||
          text.startsWith('//') ||
          looksLikeDomainUrl(text))) {
    return null;
  }
  return text;
}

/// Percent-encode spaces, non-ASCII and unsafe punctuation, leaving
/// URL structure (`:/?#[]@!$&'()*+,;=-._~`) and existing `%XX` escapes
/// untouched so nothing is double-encoded.
String _encodeUnsafe(String url) {
  final out = StringBuffer();
  final runes = url.runes.toList();
  for (var i = 0; i < runes.length; i++) {
    final r = runes[i];
    if (r == 0x25) {
      // '%' — keep a valid escape, encode a bare percent.
      final isEscape =
          i + 2 < runes.length && _isHex(runes[i + 1]) && _isHex(runes[i + 2]);
      out.write(isEscape ? '%' : '%25');
      continue;
    }
    if (r < 0x21 || r == 0x7F || r > 0x7E || _unsafeAscii.contains(r)) {
      for (final b in utf8.encode(String.fromCharCode(r))) {
        out.write('%${b.toRadixString(16).toUpperCase().padLeft(2, '0')}');
      }
      continue;
    }
    out.writeCharCode(r);
  }
  return out.toString();
}

bool _isHex(int r) =>
    (r >= 0x30 && r <= 0x39) ||
    (r >= 0x41 && r <= 0x46) ||
    (r >= 0x61 && r <= 0x66);

/// `"<>\^`{|}` — note `|` is encoded here; callers split `url|Header=…`
/// suffixes (HeaderUtils.splitUrlSuffix) before normalising.
const _unsafeAscii = {0x22, 0x3C, 0x3E, 0x5C, 0x5E, 0x60, 0x7B, 0x7C, 0x7D};

/// Static alias surface mirroring the top-level functions.
class UrlNormalizer {
  static String normalizePlayUrl(String raw) => _normalizePlayUrl(raw);
  static String? playUrlProblem(String raw) => _playUrlProblem(raw);
  static bool looksLikeMediaUrl(String url) => _looksLikeMediaUrl(url);
  static String? mediaKindLabel(String url) => _mediaKindLabel(url);
}
