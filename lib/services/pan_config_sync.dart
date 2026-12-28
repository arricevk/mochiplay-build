/// Pan credential sync to spider 配置中心 (v0.28.5, fixed v0.28.7).
///
/// Guard pan spiders do not read the host's cloud-login store.
/// They read the 配置中心 parameters from SharedPreferences —
/// Wex Guard spiders from the hardcoded file
/// `NewWexFnw_preferences`, catvod generic `Prefers` from
/// `<package>_preferences` — under keys like `Wex_quark_cookie`.
/// Other players write the login cookie into those preferences at
/// login time, so 登录一次就能播； MochiPlay kept the credential
/// only in its own cloud store (v0.28.5 wrote it to a made-up
/// `spider_jar_prefers` file the spiders never open), so every jar
/// pan line answered “[quark](auth) 还没有配置夸克 Cookie，请先去
/// 配置中心登录夸克” even though the user was logged in in the
/// 网盘 page.
///
/// This module is the bridge, fed from AppState whenever cloud
/// accounts load/change (startup included, so existing logins sync
/// without re-login):
/// 1. [syncFile] in the app cache dir — the native spider layer
///    (SpiderNativeFix.syncPanConfig in the incremental package,
///    SpiderJarEngine.syncPanConfig in source) reads it before
///    every spider invocation / instance creation and writes the
///    keys into `NewWexFnw_preferences` (+ fallbacks). Logout
///    writes a seed-only file; native then removes every known
///    credential key from those preference files.
/// 2. [mergeExt] — pan fields merged into JSON/empty site ext, the
///    channel spiders that parse ext for tokens use.
/// 3. Host-side pan resolve (PanShare) remains the fallback when a
///    spider still returns a share link.
///
/// Credential values are never logged — only drive ids and lengths.
library;

import 'dart:convert';
import 'dart:io';

import 'cloud_drives.dart';
import 'error_log.dart';

class PanConfigSync {
  PanConfigSync._();

  /// driveId (CloudKind.name) -> credential, only non-empty.
  static Map<String, String> _credentials = const {};

  /// Spider-preference keys per drive (v0.28.7, cross-checked
  /// against several host sources). The first keys are the ones
  /// Wex Guard spiders actually read; trailing generic spellings
  /// are kept for non-Wex jars. Wrong v0.28.5 keys
  /// (`Wex_aliyun_token`, `Wex_123_cookie`, `Wex_xunlei_cookie`,
  /// `Wex_guangya_cookie`) are gone from the write table but stay
  /// in [legacyKeys] so native cleanup removes stale copies.
  static const prefKeys = <String, List<String>>{
    // Bare cookie; must carry __pus + __puus. __puus is rotated by
    // the spider and written back to prefs — native merge keeps
    // the rotated segment instead of clobbering it.
    'quark': ['Wex_quark_cookie', 'Wex_Quark_Cookie', 'quark_cookie'],
    'uc': ['Wex_ucpan_cookie', 'Wex_uc_cookie', 'uc_cookie'],
    // Bare cookie; must carry BDUSS + STOKEN.
    'baidu': ['Wex_baidu_cookie', 'baidu_cookie'],
    'pan115': ['Wex_pan115_cookie', 'Wex_115_cookie', '115_cookie'],
    // refresh_token itself.
    'aliyun': ['Wex_ali_token', 'Wex_alipan_token', 'aliyun_token'],
    'pan123': ['Wex_123_Login', 'Wex_pan123_cookie', '123_cookie'],
    // thunderCfg takes the credential JSON; Wex_thunder_token the
    // bare access_token (see [preferenceMap]).
    'xunlei': ['thunderCfg', 'Wex_thunder_token'],
    'tianyi': ['Wex_pan189_cookie', 'Wex_tianyi_cookie', 'tianyi_cookie'],
    'mobile139': ['Wex_139_cookie', 'Wex_ydyun_cookie', '139_cookie'],
    // Wex_GuangYa_Cache takes the credential JSON;
    // Wex_guangya_token the bare access_token.
    'guangya': ['Wex_GuangYa_Cache', 'Wex_guangya_token'],
  };

  /// Keys written by older versions; native removes them on
  /// logout/clear so a stale wrong-key copy cannot linger.
  static const legacyKeys = <String>[
    'Wex_aliyun_token',
    'alitoken',
    'Wex_123_cookie',
    'Wex_xunlei_cookie',
    'xunlei_cookie',
    'Wex_guangya_cookie',
    'guangya_cookie',
  ];

  /// Seed key: forces the pan thread-proxy into java mode, which
  /// avoids the Go multi-thread proxy crash. Always written, even
  /// with no login (native treats a seed-only file as “clear all
  /// credential keys”).
  static const seedKey = 'pan.thread_proxy_mode';
  static const seedValue = 'java';

  /// Every key native may remove when credentials are cleared:
  /// current table + legacy + bare drive-id keys.
  static List<String> get knownKeys => [
    for (final keys in prefKeys.values) ...keys,
    ...legacyKeys,
    ...prefKeys.keys,
  ];

  /// ext JSON field names per drive (spiders that take the token
  /// from ext instead of preferences).
  static const extKeys = <String, List<String>>{
    'quark': ['quark', 'quark_cookie', 'quarkCookie'],
    'uc': ['uc', 'uc_cookie', 'ucCookie'],
    'baidu': ['baidu', 'baidu_cookie', 'baiduCookie'],
    'pan115': ['pan115', '115', '115_cookie'],
    'aliyun': ['aliyun', 'aliyun_token', 'token', 'refresh_token'],
    'pan123': ['pan123', '123', '123_cookie'],
    'xunlei': ['xunlei', 'xunlei_cookie'],
    'tianyi': ['tianyi', 'tianyi_cookie'],
    'mobile139': ['mobile139', '139', '139_cookie'],
    'guangya': ['guangya', 'guangya_cookie'],
  };

  static bool get hasAny => _credentials.isNotEmpty;

  static String credentialFor(String driveId) => _credentials[driveId] ?? '';

  /// access_token inside a JSON credential (迅雷/光鸭), '' when the
  /// credential is not JSON or carries no token.
  static String jsonAccessToken(String credential) {
    try {
      final decoded = jsonDecode(credential);
      if (decoded is Map) {
        return decoded['access_token']?.toString().trim() ?? '';
      }
    } catch (_) {
      // Not JSON: caller falls back to the raw credential.
    }
    return '';
  }

  /// Flat preference map the native side writes verbatim.
  static Map<String, String> preferenceMap() {
    final out = <String, String>{seedKey: seedValue};
    _credentials.forEach((driveId, credential) {
      for (final key in prefKeys[driveId] ?? const <String>[]) {
        // JSON-credential drives: the *Cfg/*Cache key takes the
        // whole JSON, the *_token key the bare access_token.
        if (key == 'Wex_thunder_token' || key == 'Wex_guangya_token') {
          final token = jsonAccessToken(credential);
          out[key] = token.isNotEmpty ? token : credential;
        } else {
          out[key] = credential;
        }
      }
      out[driveId] = credential;
    });
    return out;
  }

  /// Replace the registry from the full account list and persist
  /// the sync file for the native spider layer. Fire-and-forget
  /// safe: file errors never break login/startup. An empty account
  /// list (logout) writes the seed-only file, which is native's
  /// signal to remove every known credential key.
  static void update(Iterable<CloudAccount> accounts) {
    _credentials = {
      for (final a in accounts)
        if (prefKeys.containsKey(a.kind.name) &&
            _accountCredential(a).isNotEmpty)
          a.kind.name: _accountCredential(a),
    };
    writeSyncFile();
  }

  /// The credential to sync for [a]. 123 web login stores the
  /// token in extra['token'] with an empty credential field —
  /// v0.28.5 skipped those accounts entirely.
  static String _accountCredential(CloudAccount a) {
    final credential = a.credential.trim();
    if (credential.isNotEmpty) return credential;
    return a.extra['token']?.trim() ?? '';
  }

  static void resetForTest() {
    _credentials = const {};
    _lastSummary = '';
  }

  static void setForTest(Map<String, String> credentials) =>
      _credentials = Map.of(credentials);

  /// Cache-dir file the native layer reads. Directory.systemTemp is
  /// the app-private cache dir on Android, which the native side
  /// reaches as context.cacheDir — same file, no channel needed
  /// (the incremental package cannot add channel methods to the
  /// obfuscated engine).
  static File get syncFile =>
      File('${Directory.systemTemp.path}/pan_sync.json');

  static String _lastSummary = '';

  /// “quark:len=321 baidu:len=210” — drive ids + lengths only,
  /// never credential material. Empty when nothing is synced.
  static String syncSummary() {
    final ids = _credentials.keys.toList()..sort();
    return ids.map((id) => '$id:len=${_credentials[id]!.length}').join(' ');
  }

  static void writeSyncFile() => writeSyncFileTo(syncFile);

  /// Atomic write (temp file + rename in the same directory) so
  /// native never reads a half-written JSON mid-login. Falls back
  /// to a direct write when rename is refused.
  static void writeSyncFileTo(File file) {
    try {
      final text = jsonEncode(preferenceMap());
      final tmp = File('${file.path}.tmp');
      tmp.writeAsStringSync(text, flush: true);
      try {
        tmp.renameSync(file.path);
      } catch (_) {
        file.writeAsStringSync(text, flush: true);
        try {
          tmp.deleteSync();
        } catch (_) {}
      }
      final summary = syncSummary();
      if (summary != _lastSummary) {
        _lastSummary = summary;
        ErrorLog.breadcrumb(
          'pan-sync',
          summary.isEmpty ? '已清空（无网盘登录）' : '已同步 $summary',
        );
      }
    } catch (_) {
      // Best effort: ext merge + host pan resolve still apply.
    }
  }

  /// Cookie segment value for [name] in a `a=1; b=2` cookie, or
  /// null when absent. Segment-exact: `__pus` must not match the
  /// `__puus` segment and vice versa.
  static String? cookieSegment(String cookie, String name) {
    for (final part in cookie.split(';')) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      if (part.substring(0, eq).trim() == name) {
        return part.substring(eq + 1).trim();
      }
    }
    return null;
  }

  /// Merge the spider-rotated `__puus` segment from [existing]
  /// (what is already in prefs) into [synced] (the login cookie
  /// being written). Quark/UC spiders rotate __puus and write it
  /// back; overwriting it with the stale login-time value breaks
  /// the session, so a differing existing __puus wins. Mirrored
  /// natively in SpiderNativeFix / SpiderJarEngine.
  static String mergeRotatedPuus(String synced, String existing) {
    final rotated = cookieSegment(existing, '__puus');
    if (rotated == null || rotated.isEmpty) return synced;
    if (cookieSegment(synced, '__puus') == rotated) return synced;
    final parts = synced
        .split(';')
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList();
    var replaced = false;
    for (var i = 0; i < parts.length; i++) {
      final eq = parts[i].indexOf('=');
      if (eq > 0 && parts[i].substring(0, eq).trim() == '__puus') {
        parts[i] = '__puus=$rotated';
        replaced = true;
      }
    }
    if (!replaced) parts.add('__puus=$rotated');
    return parts.join('; ');
  }

  /// Paired-field completeness check run at save time. Login
  /// collection markers watch a single field （夸克 __pus、百度
  /// BDUSS), so a half-harvested cookie can be stored and then
  /// fail inside the spider with a misleading auth error. Returns
  /// human warnings; saving is never blocked (existing logins keep
  /// working, the user is just told to re-login if playback fails).
  static List<String> credentialWarnings(String driveId, String credential) {
    final value = credential.trim();
    if (value.isEmpty) return const [];
    bool has(String name) {
      final segment = cookieSegment(value, name);
      return segment != null && segment.isNotEmpty;
    }

    final warnings = <String>[];
    switch (driveId) {
      case 'quark':
        if (!has('__pus') || !has('__puus')) {
          warnings.add(
            '夸克 Cookie 不完整（需要 __pus 和 __puus 两段），'
            '站点线路可能仍报未配置；若播放失败请到网盘页重新登录夸克',
          );
        }
      case 'uc':
        if (!has('__puus') && !has('__pus')) {
          warnings.add(
            'UC Cookie 缺少 __puus 段，站点线路可能仍报未配置；'
            '若播放失败请到网盘页重新登录 UC',
          );
        }
      case 'baidu':
        if (!has('BDUSS') || !has('STOKEN')) {
          warnings.add(
            '百度 Cookie 不完整（需要 BDUSS 和 STOKEN 两段），'
            '站点线路可能仍报未配置；若播放失败请到网盘页重新登录百度网盘',
          );
        }
      case 'pan115':
        if (!has('UID') || !has('SEID')) {
          warnings.add(
            '115 Cookie 不完整（需要 UID 和 SEID 两段），'
            '站点线路可能仍报未配置；若播放失败请到网盘页重新登录 115',
          );
        }
    }
    return warnings;
  }

  /// Merge pan credentials into a site ext. Only empty or
  /// JSON-object ext is touched — URL/text ext is the spider's own
  /// parameter and must reach it verbatim. Existing non-empty
  /// fields in the config win; we only fill gaps.
  static String mergeExt(String ext) {
    if (_credentials.isEmpty) return ext;
    final trimmed = ext.trim();
    Map<String, dynamic> map;
    if (trimmed.isEmpty) {
      map = <String, dynamic>{};
    } else if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is! Map) return ext;
        map = decoded.cast<String, dynamic>();
      } catch (_) {
        return ext;
      }
    } else {
      return ext;
    }
    var changed = false;
    _credentials.forEach((driveId, credential) {
      for (final key in extKeys[driveId] ?? const <String>[]) {
        final existing = map[key]?.toString().trim() ?? '';
        if (existing.isEmpty) {
          map[key] = credential;
          changed = true;
        }
      }
    });
    return changed ? jsonEncode(map) : ext;
  }

  /// Spider auth msg: the pan cookie is missing/expired in 配置中心
  /// (“[quark](auth) 还没有配置夸克 Cookie…”, “未配置百度网盘
  /// Cookie”, “Cookie 已失效”…). External parse interfaces cannot
  /// fix this; the chain must stop and point at 网盘 login instead
  /// of burning 8.5–35s on interfaces.
  static bool isPanAuthError(String message) {
    final m = message.toLowerCase();
    if (m.contains('(auth)') || m.contains('（auth）')) return true;
    final panWord =
        m.contains('cookie') ||
        m.contains('配置中心') ||
        m.contains('网盘') ||
        m.contains('quark') ||
        m.contains('baidu') ||
        m.contains('夸克') ||
        m.contains('百度');
    if (!panWord) return false;
    return m.contains('没有配置') ||
        m.contains('未配置') ||
        m.contains('请先') && m.contains('登录') ||
        m.contains('cookie') &&
            (m.contains('失效') || m.contains('过期') || m.contains('无效'));
  }

  /// Drive named by an auth msg, for the guidance text.
  static String? authDriveId(String message) {
    final m = message.toLowerCase();
    if (m.contains('quark') || m.contains('夸克')) return 'quark';
    if (m.contains('baidu') || m.contains('百度')) return 'baidu';
    if (m.contains('uc')) return 'uc';
    if (m.contains('115')) return 'pan115';
    if (m.contains('阿里') || m.contains('aliyun') || m.contains('alipan')) {
      return 'aliyun';
    }
    if (m.contains('123')) return 'pan123';
    if (m.contains('迅雷') || m.contains('xunlei') || m.contains('thunder')) {
      return 'xunlei';
    }
    if (m.contains('天翼') || m.contains('189')) return 'tianyi';
    if (m.contains('139') || m.contains('移动')) return 'mobile139';
    if (m.contains('光鸭') || m.contains('guangya')) return 'guangya';
    return null;
  }

  static String authGuidance(String message) {
    final driveId = authDriveId(message);
    final label = switch (driveId) {
      'quark' => '夸克网盘',
      'baidu' => '百度网盘',
      'uc' => 'UC 网盘',
      'pan115' => '115 网盘',
      'aliyun' => '阿里云盘',
      'pan123' => '123 云盘',
      'xunlei' => '迅雷网盘',
      'tianyi' => '天翼云盘',
      'mobile139' => '移动云盘（139）',
      'guangya' => '光鸭网盘',
      _ => '对应网盘',
    };
    final loggedIn = driveId != null && credentialFor(driveId).isNotEmpty;
    return loggedIn
        ? '站点说$label Cookie 未配置，但你已在网盘页登录——'
              '凭据会自动同步到站点配置中心；若仍出现，'
              '多半是登录已失效或 Cookie 不完整，请到网盘页重新登录$label后重试'
        : '这条线路需要$label登录：请到网盘页登录$label后重试'
              '（登录一次即可，凭据会自动同步给站点，无需再去配置中心填 Cookie）';
  }
}
