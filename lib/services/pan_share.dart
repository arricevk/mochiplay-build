/// Cloud-drive share lines (v0.20): recognition + resolve skeleton.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models.dart';
import 'cloud_drives.dart';
import 'error_log.dart';
import 'pan_host_client.dart' show MyPanHostClient;

/// A recognised cloud-drive share line. [driveId] aligns with
/// `CloudKind.name` / `CloudAccount.id` in cloud_drives.dart:
/// aliyun|quark|pan115|tianyi|baidu|pan123|mobile139|xunlei|uc|guangya.
/// (哔哩哔哩 is not a drive and has no share lines here.)
class PanShareInfo {
  const PanShareInfo({
    required this.driveId,
    required this.shareId,
    this.code = '',
    required this.url,
    this.flag = '',
    this.fileId = '',
    this.fileName = '',
  });

  final String driveId;

  /// Share id from the link, or the bare id the site gave. May be
  /// empty when only the drive host was recognisable.
  final String shareId;

  /// Extraction/access code when the line carried one.
  final String code;

  /// Normalised https share URL for copy/open; not a direct stream.
  final String url;

  /// Original line flag when known.
  final String flag;

  /// File id/name inside the share when the line carried one
  /// (v0.28.33 Base64-JSON pan ids); host resolution prefers that
  /// file over the largest video in the share.
  final String fileId;
  final String fileName;

  CloudKind? get kind {
    for (final k in CloudKind.values) {
      if (k.name == driveId) return k;
    }
    return null;
  }

  String get driveLabel => kind?.label ?? PanShare.driveLabel(driveId);

  @override
  String toString() =>
      'PanShareInfo($driveId, shareId=$shareId, code=$code, url=$url)';
}

enum PanResolveStatus {
  /// Direct stream available in [PanResolveResult.url].
  ready,

  /// No logged-in account for this drive; route UI to cloud login.
  needLogin,

  /// Logged in, but share transfer / direct-link extraction is not
  /// wired yet; offer open/copy of the share link for manual
  /// transfer into the user's own drive, then play from 网盘 page.
  needTransfer,

  /// Not a recognised pan share line.
  unsupported,

  /// Resolution attempted and failed; see message.
  failed,
}

class PanResolveResult {
  const PanResolveResult({
    required this.status,
    required this.message,
    this.info,
    this.url = '',
    this.headers = const {},
    this.account,
  });

  final PanResolveStatus status;

  /// Human-readable, safe to show as-is.
  final String message;
  final PanShareInfo? info;

  /// Direct stream URL when [status] is ready.
  final String url;
  final Map<String, String> headers;

  /// Account as the driver left it (v0.28.27): Aliyun refresh
  /// rotates refresh_token and 123 re-login mints a fresh token
  /// during resolution; without carrying the updated account
  /// back for persistence the rotation was lost and the next
  /// launch replayed the dead credential. Callers persist it
  /// when it differs from the stored account. Set on failure
  /// too — a rotation that happened before the failure is still
  /// the only valid credential.
  final CloudAccount? account;

  bool get isReady => status == PanResolveStatus.ready && url.isNotEmpty;

  /// Share link to open/copy for manual transfer, when known.
  String get shareUrl => info?.url ?? '';
}

class PanShare {
  PanShare._();

  static final _diagSeen = <String>{};

  static const _labels = {
    'aliyun': '阿里云盘',
    'quark': '夸克网盘',
    'pan115': '115 网盘',
    'tianyi': '天翼云盘',
    'baidu': '百度网盘',
    'pan123': '123 云盘',
    'mobile139': '移动云盘',
    'xunlei': '迅雷云盘',
    'uc': 'UC 网盘',
    'guangya': '光鸭云盘',
    // Spider-source slots: labels only. They are not share drives
    // and are deliberately absent from detect()/driveIdForFlag, so
    // their lines keep resolving through the site engine.
    'yihaopan': '一号盘',
    'panlian': '盘链',
    'guazai': '挂载直链',
    'woniu4k': '蜗牛4K',
  };

  static String driveLabel(String driveId) => _labels[driveId] ?? '网盘';

  /// Host suffix -> driveId (host equals suffix or ends with .suffix).
  static const _hostDrives = <String, String>{
    'pan.quark.cn': 'quark',
    'aliyundrive.com': 'aliyun',
    'alipan.com': 'aliyun',
    'pan.baidu.com': 'baidu',
    'yun.baidu.com': 'baidu',
    '115.com': 'pan115',
    '115cdn.com': 'pan115',
    'anxia.com': 'pan115',
    'pan.xunlei.com': 'xunlei',
    'cloud.189.cn': 'tianyi',
    '123pan.com': 'pan123',
    '123pan.cn': 'pan123',
    '123684.com': 'pan123',
    '123865.com': 'pan123',
    '123912.com': 'pan123',
    'yun.139.com': 'mobile139',
    'caiyun.139.com': 'mobile139',
    'cloud.139.com': 'mobile139',
    'drive.uc.cn': 'uc',
    'guangyapan.com': 'guangya',
  };

  /// Drive named by a line flag such as 夸克4K / 阿里云盘 / 115 /
  /// quark / 天翼 / 移动云盘. Null when the flag names no known drive.
  static String? driveIdForFlag(String flag) {
    final f = flag.trim().toLowerCase();
    if (f.isEmpty) return null;
    // Spider pan tokens (v0.28.33): pan139 / panquark / panuc …
    // appear as flags and inside Base64-JSON episode ids; the
    // bounded-uc regex below misses panuc, so match tokens first.
    final token = driveIdForToken(f);
    if (token != null) return token;
    if (f.contains('夸克') || f.contains('quark')) return 'quark';
    if (f.contains('光鸭') || f.contains('guangya')) return 'guangya';
    if (f.contains('uc网盘') || RegExp(r'(^|[^a-z])uc([^a-z]|$)').hasMatch(f)) {
      return 'uc';
    }
    if (f.contains('阿里') || f.contains('aliyun') || f.contains('alipan')) {
      return 'aliyun';
    }
    if (f.contains('百度') || f.contains('baidu')) return 'baidu';
    if (f.contains('115')) return 'pan115';
    if (f.contains('迅雷') || f.contains('xunlei')) return 'xunlei';
    if (f.contains('天翼') || f.contains('189') || f.contains('tianyi')) {
      return 'tianyi';
    }
    if (f.contains('123')) return 'pan123';
    if (f.contains('移动') ||
        f.contains('139') ||
        f.contains('caiyun') ||
        f.contains('和彩云')) {
      return 'mobile139';
    }
    return null;
  }

  /// Drive named by a spider pan token such as pan139 / panquark /
  /// panuc / pan115 / pan123 / pan189, or a bare drive slug.
  /// Only short token-shaped values match, so a file name that
  /// merely contains 139 is never mistaken for a drive marker.
  static String? driveIdForToken(String raw) {
    final t = raw.trim().toLowerCase().replaceAll(RegExp(r'[-_\s]'), '');
    if (t.isEmpty || t.length > 16) return null;
    return switch (t) {
      'pan139' || 'mobile139' || '139' || 'caiyun' || 'yidong' => 'mobile139',
      'panquark' || 'quark' => 'quark',
      'panuc' || 'uc' => 'uc',
      'panali' || 'aliyun' || 'alipan' || 'ali' => 'aliyun',
      'panbaidu' || 'baidu' => 'baidu',
      'pan115' || '115' => 'pan115',
      'pan123' || '123' => 'pan123',
      'panxunlei' || 'xunlei' || 'thunder' => 'xunlei',
      'pan189' || 'tianyi' || '189' => 'tianyi',
      'panguangya' || 'guangya' => 'guangya',
      _ => null,
    };
  }

  static final _codeTextRe = RegExp(
    r'(?:提取码|访问码|提取密碼|访问密碼|密码)\s*[:：]?\s*([A-Za-z0-9]{3,8})',
  );

  /// Extraction code written as text next to the link.
  static String codeFromText(String text) =>
      _codeTextRe.firstMatch(text)?.group(1) ?? '';

  // A pan share URL embedded anywhere in the raw value, with or
  // without scheme. Stops at whitespace / CJK punctuation so a
  // trailing code note is not swallowed into the URL.
  static final _panUrlRe = RegExp(
    r'(?:https?://|//)?(?:[A-Za-z0-9-]+\.)*'
    r'(?:pan\.quark\.cn|aliyundrive\.com|alipan\.com|pan\.baidu\.com|'
    r'yun\.baidu\.com|115cdn\.com|115\.com|anxia\.com|pan\.xunlei\.com|'
    r'cloud\.189\.cn|123pan\.com|123pan\.cn|123684\.com|123865\.com|'
    r'123912\.com|yun\.139\.com|caiyun\.139\.com|cloud\.139\.com|'
    r'drive\.uc\.cn|guangyapan\.com)'
    r'(?::\d{1,5})?(?:/[^\s"<>，。；;、）)]*)?',
    caseSensitive: false,
  );

  /// Recognise a pan share line.
  ///
  /// [raw] is the episode value as the site gave it: a full share
  /// URL, a schemeless share host/path, text embedding the link, or
  /// — when [flag] names a drive — a bare share id. [contextText]
  /// is surrounding segment text used only to recover a code that
  /// sits outside the URL token. Null for ordinary stream/page lines.
  static PanShareInfo? detect(
    String raw, {
    String flag = '',
    String contextText = '',
  }) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    final codeHint = codeFromText(contextText.isNotEmpty ? contextText : text);

    final match = _panUrlRe.firstMatch(text);
    if (match != null) {
      final info = _fromUrlText(match.group(0)!, flag: flag);
      if (info != null) {
        return info.code.isNotEmpty || codeHint.isEmpty
            ? info
            : PanShareInfo(
                driveId: info.driveId,
                shareId: info.shareId,
                code: codeHint,
                url: canonicalUrl(info.driveId, info.shareId, codeHint),
                flag: flag,
              );
      }
    }

    // Base64-JSON / plain-JSON pan id (v0.28.33): Wex-class
    // spiders encode the episode id as
    // base64({"a":"pan139","b":{"shareId":…,"fileId":…}}) — the
    // 逸动4K 跨界人物2 line. It carries no share URL and is far
    // longer than a bare share id, so it used to fall through to
    // "不是网盘分享线路" after the spider demanded 配置中心 login,
    // and the host 139 self-parse never took over.
    final encoded = _fromEncodedId(text, flag: flag, codeHint: codeHint);
    if (encoded != null) return encoded;

    // A non-pan absolute URL is an ordinary line even when the flag
    // happens to mention a drive name.
    if (text.contains('://') || text.startsWith('//')) return null;

    final driveId = driveIdForFlag(flag);
    if (driveId == null) return null;
    return _fromBareId(text, driveId, flag: flag, codeHint: codeHint);
  }

  /// Decode a Base64-JSON (or plain-JSON) pan episode id.
  ///
  /// Shape family: `{"a":"pan139","b":{…}}` where `a` names the
  /// drive and `b` carries the share payload — a share URL, or
  /// shareId/linkId + pwd + fileId/coId + file name under varying
  /// key spellings. Extraction is deliberately generic (recursive
  /// key scan) because the exact `b` spelling differs per shell;
  /// a drive token with no share payload still returns an info
  /// with empty shareId so the failure can name the missing
  /// playback condition instead of "not a pan line".
  static PanShareInfo? _fromEncodedId(
    String text, {
    required String flag,
    required String codeHint,
  }) {
    Object? decoded;
    final trimmed = text.trim();
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      try {
        decoded = jsonDecode(trimmed);
      } catch (_) {
        return null;
      }
    } else {
      if (trimmed.length < 16 ||
          !RegExp(r'^[A-Za-z0-9+/=_-]+$').hasMatch(trimmed)) {
        return null;
      }
      try {
        var normalized = trimmed.replaceAll('-', '+').replaceAll('_', '/');
        while (normalized.length % 4 != 0) {
          normalized += '=';
        }
        final plain = utf8.decode(base64Decode(normalized)).trim();
        if (!plain.startsWith('{') && !plain.startsWith('[')) return null;
        decoded = jsonDecode(plain);
      } catch (_) {
        return null;
      }
    }

    // Flatten every (key, scalar) pair, depth-first.
    // v0.28.34: `b` may be a JSON *string* (double-encoded,
    // {"a":"pan139","b":"{\"shareId\":…}"} — the real 逸动4K
    // shape), so JSON-looking strings are decoded and walked
    // too, bounded to 3 nested decodes against套娃 payloads.
    final pairs = <(String, String)>[];
    var nestedJson = false;
    void walk(Object? node, String key, int jsonDepth) {
      if (node is Map) {
        node.forEach((k, v) => walk(v, k.toString(), jsonDepth));
      } else if (node is List) {
        for (final e in node) {
          walk(e, key, jsonDepth);
        }
      } else if (node is String || node is num) {
        final v = node.toString().trim();
        if (v.isEmpty) return;
        if (node is String &&
            jsonDepth < 3 &&
            (v.startsWith('{') || v.startsWith('['))) {
          try {
            final inner = jsonDecode(v);
            if (inner is Map || inner is List) {
              nestedJson = true;
              walk(inner, key, jsonDepth + 1);
              return;
            }
          } catch (_) {
            // Not JSON after all; fall through as a scalar.
          }
        }
        pairs.add((key.toLowerCase(), v));
      }
    }

    walk(decoded, '', 0);
    if (pairs.isEmpty) return null;

    String pick(List<String> keys) {
      for (final k in keys) {
        for (final (key, v) in pairs) {
          if (key == k) return v;
        }
      }
      return '';
    }

    // Drive: explicit marker keys first, then any token value,
    // then the line flag.
    String? driveId;
    for (final k in [
      'a',
      'type',
      'drive',
      'pan',
      'flag',
      'from',
      'source',
      'kind',
    ]) {
      driveId = driveIdForToken(pick([k]));
      if (driveId != null) break;
    }
    if (driveId == null) {
      for (final (_, v) in pairs) {
        driveId = driveIdForToken(v);
        if (driveId != null) break;
      }
    }
    driveId ??= driveIdForFlag(flag);
    if (driveId == null) return null;

    var code = pick([
      'pwd',
      'passcode',
      'password',
      'passwd',
      'extractcode',
      'accesscode',
      'code2',
    ]);
    if (code.isEmpty) code = codeHint;
    final fileId = pick([
      'fileid',
      'file_id',
      'coid',
      'co_id',
      'contentid',
      'content_id',
      'fid',
    ]);
    final fileName = pick(['filename', 'file_name', 'name', 'title']);

    // A share URL anywhere in the payload wins: it carries the
    // canonical share id (+ code) in a form drivers already take.
    for (final (_, v) in pairs) {
      final m = _panUrlRe.firstMatch(v);
      if (m == null) continue;
      final info = _fromUrlText(m.group(0)!, flag: flag);
      if (info != null && info.shareId.isNotEmpty) {
        return PanShareInfo(
          driveId: info.driveId,
          shareId: info.shareId,
          code: info.code.isNotEmpty ? info.code : code,
          url: info.url,
          flag: flag,
          fileId: fileId,
          fileName: fileName,
        );
      }
    }

    var shareId = pick([
      'shareid',
      'share_id',
      'linkid',
      'link_id',
      'surl',
      'sharecode',
      'share_code',
      'sharekey',
      'share_key',
      'sharelink',
      'share_link',
      'shareurl',
      'share_url',
    ]);
    if (shareId.isEmpty) {
      // `b` as a bare string payload: share id, optionally glued
      // with its code as id|code / id#code.
      final b = pick(['b', 'data', 'share', 'link']);
      final glued = RegExp(
        r'^([A-Za-z0-9][A-Za-z0-9_-]{3,79})[|#]([A-Za-z0-9]{3,8})$',
      ).firstMatch(b);
      if (glued != null) {
        shareId = glued.group(1)!;
        if (code.isEmpty) code = glued.group(2)!;
      } else if (_bareIdRe.hasMatch(b) && driveIdForToken(b) == null) {
        shareId = b;
      }
    }
    // A lone `id` that is not the file id is the share id.
    if (shareId.isEmpty) {
      final id = pick(['id']);
      if (id.isNotEmpty && id != fileId && driveIdForToken(id) == null) {
        shareId = id;
      }
    }
    if (shareId.contains('://')) shareId = '';
    // Diagnostic (v0.28.34): key names + value lengths only,
    // never values, so a real-device log settles the inner key
    // spelling. Deduped per key signature; detect() runs often.
    if (nestedJson || shareId.isEmpty) {
      final sig = pairs.map((p) => '${p.$1}:${p.$2.length}').join(',');
      if (_diagSeen.add('$driveId|$sig')) {
        ErrorLog.breadcrumb(
          'pan-id',
          'drive=$driveId nestedJson=$nestedJson '
              'shareIdLen=${shareId.length} keys=$sig',
        );
      }
    }
    return PanShareInfo(
      driveId: driveId,
      shareId: shareId,
      code: code,
      url: canonicalUrl(driveId, shareId, code),
      flag: flag,
      fileId: fileId,
      fileName: fileName,
    );
  }

  static PanShareInfo? _fromUrlText(String urlText, {required String flag}) {
    var t = urlText.trim().replaceAll(RegExp(r'[,.;，。；]+$'), '');
    if (t.startsWith('//')) t = 'https:$t';
    if (!t.contains('://')) t = 'https://$t';
    final uri = Uri.tryParse(t);
    if (uri == null || uri.host.isEmpty) return null;
    final driveId = _driveForHost(uri.host.toLowerCase());
    if (driveId == null) return null;
    final shareId = _shareIdFromUri(driveId, uri);
    var code = _codeFromUri(uri);
    if (code.isEmpty) code = codeFromText(urlText);
    return PanShareInfo(
      driveId: driveId,
      shareId: shareId,
      code: code,
      // Canonical form when a share id was extracted (drops site
      // tracking params); the site's own link otherwise.
      url: shareId.isEmpty ? t : canonicalUrl(driveId, shareId, code),
      flag: flag,
    );
  }

  static String? _driveForHost(String host) {
    for (final e in _hostDrives.entries) {
      if (host == e.key || host.endsWith('.${e.key}')) return e.value;
    }
    return null;
  }

  static String _shareIdFromUri(String driveId, Uri uri) {
    final q = uri.queryParameters;
    // Baidu share/init surl, mobile linkID style params.
    for (final key in ['surl', 'shareId', 'share_id', 'linkID', 'linkId']) {
      final v = q[key]?.trim() ?? '';
      if (v.isNotEmpty) return v;
    }
    if (driveId == 'tianyi') {
      final code = q['code']?.trim() ?? '';
      if (code.isNotEmpty) return code;
    }
    final segments = [
      for (final s in uri.pathSegments)
        if (s.trim().isNotEmpty) s.trim(),
    ];
    // Canonical /s/<id> form; tianyi also uses /t/<code>.
    for (var i = 0; i + 1 < segments.length; i++) {
      if (segments[i] == 's' || segments[i] == 't') return segments[i + 1];
    }
    // Mobile139 shareweb fragment form: #/w/i/<id>.
    final fragSegments = [
      for (final s in uri.fragment.split('/'))
        if (s.trim().isNotEmpty) s.trim(),
    ];
    for (var i = 0; i + 1 < fragSegments.length; i++) {
      if (fragSegments[i] == 'i' || fragSegments[i] == 's') {
        return fragSegments[i + 1].split('?').first;
      }
    }
    const stop = {'share', 'shareweb', 'web', 's', 't', 'w', 'i', 'list'};
    for (final s in segments.reversed) {
      if (!stop.contains(s.toLowerCase()) && s.length >= 4) return s;
    }
    return '';
  }

  static String _codeFromUri(Uri uri) {
    for (final key in [
      'pwd',
      'passcode',
      'password',
      'extractCode',
      'accessCode',
      'code2',
    ]) {
      final v = uri.queryParameters[key]?.trim() ?? '';
      if (v.isNotEmpty) return v;
    }
    // Fragment may carry its own query.
    final frag = uri.fragment;
    final qAt = frag.indexOf('?');
    if (qAt >= 0) {
      final params = Uri.splitQueryString(frag.substring(qAt + 1));
      for (final key in ['pwd', 'passcode', 'password']) {
        final v = params[key]?.trim() ?? '';
        if (v.isNotEmpty) return v;
      }
    }
    return '';
  }

  static final _bareIdRe = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]{4,79}$');

  /// Bare share id under a drive-naming flag. Tolerates a trailing
  /// code note, a pwd query, glued `id|code` / `id#code`, and a
  /// leading label before the id.
  static PanShareInfo? _fromBareId(
    String text,
    String driveId, {
    required String flag,
    required String codeHint,
  }) {
    var body = text;
    var code = codeHint;
    // Drop the code note so its value is not mistaken for the id.
    body = body.replaceAll(_codeTextRe, ' ').trim();
    final pwdAt = RegExp(r'[?&](?:pwd|passcode|password)=([A-Za-z0-9]{3,8})')
        .firstMatch(body);
    if (pwdAt != null) {
      if (code.isEmpty) code = pwdAt.group(1)!;
      body = body.substring(0, pwdAt.start).trim();
    }
    final glued = RegExp(
      r'^([A-Za-z0-9][A-Za-z0-9_-]{4,79})[|#]([A-Za-z0-9]{3,8})$',
    ).firstMatch(body);
    if (glued != null) {
      if (code.isEmpty) code = glued.group(2)!;
      body = glued.group(1)!;
    }
    // First id-shaped token; labels around it are ignored. A token
    // with a dot/slash is a path or file name, not a share id.
    String? shareId;
    for (final token in body.split(RegExp(r'[\s:：,，;；]+'))) {
      final t = token.trim();
      if (_bareIdRe.hasMatch(t)) {
        shareId = t;
        break;
      }
    }
    if (shareId == null) return null;
    return PanShareInfo(
      driveId: driveId,
      shareId: shareId,
      code: code,
      url: canonicalUrl(driveId, shareId, code),
      flag: flag,
    );
  }

  /// Canonical share URL for a drive + share id (+ code).
  static String canonicalUrl(String driveId, String shareId, String code) {
    if (shareId.isEmpty) return '';
    final id = Uri.encodeComponent(shareId);
    final hostPath = switch (driveId) {
      'quark' => 'pan.quark.cn/s/$id',
      'aliyun' => 'www.alipan.com/s/$id',
      'baidu' => 'pan.baidu.com/s/$id',
      'pan115' => '115cdn.com/s/$id',
      'xunlei' => 'pan.xunlei.com/s/$id',
      'pan123' => 'www.123pan.com/s/$id',
      'tianyi' => 'cloud.189.cn/web/share?code=$id',
      // Mobile139 share path carries the id in the fragment.
      'mobile139' =>
        '${'yun.139'
            '.com'}/shareweb/#/w/i/$id',
      'uc' => 'drive.uc.cn/s/$id',
      // Guangya share ids look like `<digits>_<token>`; the token
      // rides inside the id, a separate pwd is uncommon.
      'guangya' => 'www.guangyapan.com/s/$id',
      _ => '',
    };
    if (hostPath.isEmpty) return '';
    final url = 'https://$hostPath';
    if (driveId == 'tianyi' || driveId == 'mobile139' || code.isEmpty) {
      return url;
    }
    final param = driveId == 'pan115' ? 'password' : 'pwd';
    return '$url?$param=${Uri.encodeComponent(code)}';
  }

  /// Info for an episode: stored pan fields win, otherwise detect
  /// from its url/flag (covers episodes persisted before v0.20).
  static PanShareInfo? fromEpisode(Episode episode) {
    if (episode.panDriveId.isNotEmpty) {
      final detected = detect(episode.url, flag: episode.flag);
      return PanShareInfo(
        driveId: episode.panDriveId,
        shareId: episode.panShareId.isNotEmpty
            ? episode.panShareId
            : (detected?.shareId ?? ''),
        code: episode.panCode.isNotEmpty
            ? episode.panCode
            : (detected?.code ?? ''),
        url: detected?.url.isNotEmpty == true
            ? detected!.url
            : canonicalUrl(
                episode.panDriveId,
                episode.panShareId,
                episode.panCode,
              ),
        flag: episode.flag,
        fileId: episode.panFileId.isNotEmpty
            ? episode.panFileId
            : (detected?.fileId ?? ''),
        fileName: detected?.fileName ?? '',
      );
    }
    return detect(episode.url, flag: episode.flag);
  }

  /// Stamp pan markers onto [episode] when its url/flag is a share
  /// line; returns the episode unchanged otherwise.
  ///
  /// With [canonicalizeUrl] the episode url becomes the normalised
  /// share URL (MacCMS/catalog lines, where the raw value may be a
  /// bare id). Site engines keep the raw value instead, because
  /// their play() may expect the exact id the site issued; the
  /// share link is still recoverable via [fromEpisode].
  static Episode markEpisode(
    Episode episode, {
    String flag = '',
    bool canonicalizeUrl = false,
    String contextText = '',
  }) {
    final effectiveFlag = flag.isNotEmpty ? flag : episode.flag;
    final info = detect(
      episode.url,
      flag: effectiveFlag,
      contextText: contextText,
    );
    if (info == null) return episode;
    return episode.copyWith(
      url: canonicalizeUrl && info.url.isNotEmpty ? info.url : episode.url,
      flag: episode.flag.isNotEmpty
          ? episode.flag
          : (effectiveFlag.isNotEmpty ? effectiveFlag : info.driveLabel),
      needsResolve: true,
      panDriveId: info.driveId,
      panShareId: info.shareId,
      panCode: info.code.isNotEmpty ? info.code : episode.panCode,
      panFileId: info.fileId.isNotEmpty ? info.fileId : episode.panFileId,
    );
  }

  /// Playback entry point for a pan line. Without a logged-in
  /// account for the drive it returns [PanResolveStatus.needLogin];
  /// with one it runs the driver's share resolution (share token
  /// -> list -> direct/transfer -> direct stream), the host-side
  /// equivalent of catvod pan spiders' playerContent. Failures
  /// surface the driver's readable reason instead of a generic
  /// "not wired yet" (the v0.20 skeleton that blocked every pan
  /// line on every drive).
  /// Drives whose share listing/link chain has a guest path
  /// (v0.28.36): 139 contentInfo/presentURL, 123 share list +
  /// download/info, 迅雷 guest list + directUrl. Without a
  /// usable account these still get one guest attempt before
  /// the needLogin guidance.
  static const guestCapableDrives = {'mobile139', 'pan123', 'xunlei'};

  /// Overall resolve deadline (v0.28.36): each driver call has
  /// its own timeout, but a BFS over 20 directories x pages x
  /// retries could stack minutes behind the resolve dialog.
  static const resolveDeadline = Duration(seconds: 40);

  static Future<PanResolveResult> resolve(
    PanShareInfo info, {
    required List<CloudAccount> accounts,
    http.Client? client,
    Duration deadline = resolveDeadline,
  }) async {
    final label = info.driveLabel;
    // Account usability (v0.28.36): first *usable* row wins —
    // a stored-but-incomplete row (token-only 123, 139 cookie
    // without authorization, 迅雷 JSON without access/refresh)
    // used to shadow a later working account and fail vaguely
    // inside the driver.
    CloudAccount? account;
    var storedUnusable = false;
    for (final a in accounts) {
      if (a.kind.name != info.driveId) continue;
      if (MyPanHostClient.accountUsable(a)) {
        account = a;
        break;
      }
      if (a.credential.trim().isNotEmpty ||
          (a.extra['token']?.trim().isNotEmpty ?? false)) {
        storedUnusable = true;
      }
    }
    final codeNote = info.code.isEmpty ? '' : '（提取码 ${info.code}）';
    if (info.shareId.isEmpty) {
      return PanResolveResult(
        status: PanResolveStatus.failed,
        info: info,
        message:
            '这条线路只标记了$label、没带分享链接/分享 ID，'
            '播放条件缺分享地址，宿主无从自解析$codeNote：'
            '站点 spider 又要求配置中心登录时这条线播不了，'
            '请换一条带分享链接的线路或换个站点',
      );
    }
    final guest = account == null && guestCapableDrives.contains(info.driveId);
    if (account == null && !guest) {
      return PanResolveResult(
        status: PanResolveStatus.needLogin,
        info: info,
        message: storedUnusable
            ? '$label登录凭据不完整，无法自解析$codeNote：'
                  '请到网盘页重新登录$label后重试'
            : '这是$label线路，播放条件是先登录$label$codeNote：'
                  '请到网盘页登录$label后重试，宿主会用你的登录凭据自解析，'
                  '不需要去站点配置中心再登一次',
      );
    }
    final kind = info.kind;
    final driver = CloudDriver.of(
      account ?? CloudAccount(kind: kind!, credential: ''),
      client,
    );
    try {
      final stream = await driver
          .resolveShare(
            info.shareId,
            info.code,
            fileId: info.fileId,
            fileName: info.fileName,
          )
          .timeout(
            deadline,
            onTimeout: () => throw TimeoutException(
              '$label分享解析超过${deadline.inSeconds}秒未返回（目录过多或接口慢），'
              '可重试或换一条线路',
            ),
          );
      return PanResolveResult(
        status: PanResolveStatus.ready,
        info: info,
        message: guest ? '$label游客解析成功' : '$label解析成功',
        url: stream.url,
        headers: stream.headers,
        account: guest ? null : driver.account,
      );
    } catch (e) {
      final reason = e.toString().replaceFirst('Exception: ', '');
      if (guest) {
        return PanResolveResult(
          status: PanResolveStatus.needLogin,
          info: info,
          message:
              '游客解析$label分享未成功（$reason）$codeNote：'
              '请到网盘页登录$label后重试，登录一次即可宿主自解析',
        );
      }
      return PanResolveResult(
        status: PanResolveStatus.failed,
        info: info,
        account: driver.account,
        message: reason.contains('尚未接通')
            ? '已登录$label，但该网盘分享解析尚未接通：'
                  '请先打开分享链接转存到自己的$label，再到网盘页播放$codeNote'
            : reason,
      );
    }
  }

  /// [resolve] for an episode; non-pan episodes are unsupported.
  static Future<PanResolveResult> resolveEpisode(
    Episode episode, {
    required List<CloudAccount> accounts,
    http.Client? client,
  }) async {
    final info = fromEpisode(episode);
    if (info == null) {
      return const PanResolveResult(
        status: PanResolveStatus.unsupported,
        message:
            '这条线路没有可识别的网盘分享链接或网盘标记'
            '（如 pan139），宿主无法接管解析，只能靠站点 spider；'
            'spider 报错时请换线路或换站点',
      );
    }
    return resolve(info, accounts: accounts, client: client);
  }
}
