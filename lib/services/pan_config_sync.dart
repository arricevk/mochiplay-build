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
/// 2. Six credential channels (P0, MisaTV spider_env interface
///    facts, yagami-hue/MisaTV — see THIRD-PARTY-NOTICES.md):
///    jar spiders do not read ext cookies, each shell reads its
///    own fixed location, and a jar may clear/rewrite those files,
///    so every channel is rewritten before every spider call
///    ([ensureBeforeSpiderCall], hooked in SpiderJarService.call)
///    as well as on login/logout ([update]):
///    (a) wex bare-cookie files under `files/TV` candidate roots,
///    (b) `NewWexFnw_preferences` — written natively from
///        [syncFile] (Dart must not edit SharedPreferences XML
///        behind the native in-process cache); Dart verifies the
///        sync file by readback and reports prefs XML state,
///    (c) aowu `files/aowu` candidate roots (only our known
///        credential filenames are written/removed; the jar's own
///        jar/db/auth files there are never touched),
///    (d) Pizazz `cache/tvbox-ext/TVBox/*.txt` JSON,
///    (e) fty `files/tvfan/Cloud-drive.txt` JSON,
///    (f) TVBox site-cookie files `files/TVBox/*.txt` (empty
///        placeholder on logout so the relay `/file` read stays
///        a 200-empty instead of a 404).
///    Channels are exception-isolated: one failing channel/file
///    never blocks the rest. Every write is read back and checked
///    by length + fingerprint; logout (full or per-drive) cleans
///    every channel, not just the preferences.
/// 3. [mergeExt] — pan fields merged into JSON/empty site ext, the
///    channel spiders that parse ext for tokens use.
/// 4. Host-side pan resolve (PanShare) remains the fallback when a
///    spider still returns a share link.
///
/// Credential values are never logged — only drive ids, lengths
/// and field presence.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'cloud_drives.dart';
import 'error_log.dart';

/// Filesystem roots the six credential channels are derived from.
/// On Android `Directory.systemTemp` is the app cache dir
/// (`<appDir>/cache`), so filesDir/shared_prefs/app_TV are its
/// siblings. Tests inject a temp app dir instead.
class PanChannelRoots {
  const PanChannelRoots({required this.cacheDir, required this.appDir});

  final String cacheDir;
  final String appDir;

  String get filesDir => '$appDir/files';
}

/// Outcome of one channel in a [PanConfigSync.syncChannels] run.
/// Counts and failure labels only — failure labels carry the
/// channel, file basename and error type, never a credential
/// value or a full path.
class PanChannelOutcome {
  int written = 0;
  int verified = 0;
  int removed = 0;
  final List<String> failures = [];
  final List<String> notes = [];

  /// Preference keys still present in the prefs XML for drives
  /// that are logged out (key names only). Dart cannot remove
  /// them safely (native SharedPreferences cache); native cleanup
  /// must honour [PanConfigSync.knownKeys] for this to clear.
  final List<String> staleKeys = [];

  bool get ok => failures.isEmpty;

  String summary(String channel) =>
      '$channel:w=$written v=$verified r=$removed f=${failures.length}'
      '${staleKeys.isEmpty ? '' : ' stale=${staleKeys.join(',')}'}'
      // prefs-missing notes were invisible in breadcrumbs, which
      // hid the code_cache/cache sync-file path mismatch for
      // several versions (v0.28.14): surface key names only.
      '${notes.isEmpty ? '' : ' notes=${notes.join(',')}'}';
}

/// Result of one six-channel sync run.
class PanChannelSyncResult {
  PanChannelSyncResult(this.channels);

  /// Channel name -> outcome, in channel order.
  final Map<String, PanChannelOutcome> channels;

  bool get ok => channels.values.every((o) => o.ok);

  List<String> get failures => [
    for (final e in channels.entries) ...e.value.failures,
  ];

  String summary() =>
      channels.entries.map((e) => e.value.summary(e.key)).join(' ');
}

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
    // MisaTV spider_env.dart _wexPrefKeys (yagami-hue/MisaTV):
    // extra Wex 配置中心 slots the shell also reads.
    'bilibili': ['Wex_bili_cookie'],
    'yihaopan': ['Wex_pan1me_cookie'],
    'panlian': ['Wex_panlian_account'],
    'guazai': ['Wex_guanying_cookie'],
    'woniu4k': ['Wex_WoNiu4K_Cookie'],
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

  /// Session refresher installed by AppState (v0.28.10, MisaTV
  /// refreshDriveSession behaviour): probe the drive's member
  /// endpoint, absorb rotated Set-Cookie segments, persist the
  /// refreshed credential and re-sync. Returns true when the
  /// session is alive. Without this, auth retry only rewrote the
  /// same stale/guest cookie and the shell kept answering auth.
  static Future<bool> Function(String driveId)? sessionRefresher;

  /// In-flight refresh per drive (v0.28.11): auth errors can fire
  /// from several sites/lines at once, and each refresh saves the
  /// account + rewrites the sync file, which natively evicts every
  /// spider instance and re-runs every jar Init. Concurrent
  /// refreshes of one drive share a single run instead of
  /// storming that eviction path while other calls execute.
  static final _refreshInFlight = <String, Future<bool>>{};

  /// Drives that can bootstrap a session from stored account +
  /// password with NO synced credential yet (v0.28.29: 123 saved
  /// with 账号密码 but no token — spiders said 账号密码未配置
  /// because nothing ever signed in to mint the token, and the
  /// refresh gate below required an existing credential, so the
  /// bootstrap could never run). Recorded by [update].
  static final _bootstrapDrives = <String>{};

  static bool canBootstrap(String driveId) =>
      _bootstrapDrives.contains(driveId);

  static Future<bool> refreshSession(String driveId) {
    final running = _refreshInFlight[driveId];
    if (running != null) return running;
    final refresher = sessionRefresher;
    if (refresher == null ||
        (credentialFor(driveId).isEmpty && !canBootstrap(driveId))) {
      return Future.value(false);
    }
    final future = () async {
      try {
        return await refresher(driveId).timeout(const Duration(seconds: 25));
      } catch (_) {
        return false;
      } finally {
        _refreshInFlight.remove(driveId);
      }
    }();
    _refreshInFlight[driveId] = future;
    return future;
  }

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
  static int _syncNonce = 0;

  /// Force native to treat the next sync as a credential change
  /// (evict spider instances + re-run Init + rewrite every
  /// channel), used by the auth-retry path in spider_jar.play.
  ///
  /// v0.28.11 throttle: every nonce bump is a full evict+re-Init
  /// storm natively, and auth errors repeat per line/site — bumps
  /// inside [rewriteThrottle] of the last one are coalesced (the
  /// instances were just rebuilt with the current credentials;
  /// bumping again only re-runs Init under in-flight calls).
  /// A credential change via [update] re-arms the throttle.
  /// [force] is for the manual self-check resync.
  static const rewriteThrottle = Duration(seconds: 20);
  static DateTime? _lastRewriteAt;

  static void rewriteSyncFile({bool force = false, DateTime? now}) {
    final at = now ?? DateTime.now();
    final last = _lastRewriteAt;
    if (!force && last != null && at.difference(last) < rewriteThrottle) {
      return;
    }
    _lastRewriteAt = at;
    _lastEnsureAt = null;
    _syncNonce++;
    writeSyncFile();
  }

  static Map<String, String> preferenceMap() {
    final out = <String, String>{seedKey: seedValue};
    // No nonce on a seed-only (logged-out) map: native treats
    // "any key besides the seed" as "has credentials", so a
    // leftover nonce after an auth-retry rewrite used to suppress
    // the native logout cleanup of every preference key.
    if (_syncNonce > 0 && _credentials.isNotEmpty) {
      out['_mochi_sync_nonce'] = '$_syncNonce';
    }
    _credentials.forEach((driveId, credential) {
      // 139 per-key shapes (v0.28.29): each 配置中心 slot parses a
      // different form, and writing the single-segment cookie to
      // all three left MyPan lines answering 请去配置中心登录
      // despite a working app login.
      // - Wex_139_cookie: bare `Basic pc:<账号>:<token>;`
      //   (literal space, no authorization= prefix)
      // - Wex_ydyun_cookie: the complete cookie, literal space
      // - 139_cookie + bare drive key: the single segment
      //   `authorization=Basic%20…` (unchanged)
      if (driveId == 'mobile139') {
        final wex = mobile139WexCredential(credential);
        final full = mobile139FullCookieCredential(credential);
        final single = mobile139SyncCredential(credential);
        if (wex.isNotEmpty) out['Wex_139_cookie'] = wex;
        if (full.isNotEmpty) out['Wex_ydyun_cookie'] = full;
        if (single.isNotEmpty) {
          out['139_cookie'] = single;
          out[driveId] = single;
        }
        return;
      }
      for (final key in prefKeys[driveId] ?? const <String>[]) {
        if (key == 'thunderCfg') {
          // Field-alias superset JSON (v0.28.29, see
          // XunleiCredential.encodeSuperset).
          out[key] = parseXunleiCredential(credential).encodeSuperset();
        } else if (key == 'Wex_thunder_token') {
          // Bare access_token only (v0.28.29): when none can be
          // extracted write EMPTY (clearing any stale prefs
          // value) instead of the whole credential JSON, which
          // spiders took as a token and then judged 未登录.
          out[key] = jsonAccessToken(credential);
        } else if (key == 'Wex_guangya_token') {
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
  /// [authoritative] false = the account list may be incomplete
  /// because the encrypted store could not be read this launch
  /// (v0.28.11 startup race: decrypt failure used to surface as
  /// "无登录", write the seed-only sync file, and natively clear
  /// every credential + evict/re-Init all spiders — then the real
  /// login synced moments later and stormed again). A
  /// non-authoritative empty update keeps the previous registry
  /// and sync file untouched; a real logout stays authoritative.
  static void update(
    Iterable<CloudAccount> accounts, {
    bool authoritative = true,
  }) {
    final accountList = accounts.toList();
    final next = {
      for (final a in accountList)
        if (prefKeys.containsKey(a.kind.name) &&
            _accountCredential(a).isNotEmpty)
          a.kind.name: _accountCredential(a),
    };
    // 123 with 账号+密码 but no token yet can bootstrap (see
    // [_bootstrapDrives]); every other drive needs a credential.
    _bootstrapDrives
      ..clear()
      ..addAll([
        for (final a in accountList)
          if (a.kind.name == 'pan123' &&
              a.credential.trim().isNotEmpty &&
              a.password.isNotEmpty &&
              (a.extra['token']?.trim().isEmpty ?? true) &&
              !a.credential.trim().startsWith('eyJ'))
            'pan123',
      ]);
    if (!authoritative && next.isEmpty && _credentials.isNotEmpty) {
      ErrorLog.breadcrumb('pan-sync', '凭据读取不完整，保留上次同步 ${syncSummary()}');
      return;
    }
    final changed =
        next.length != _credentials.length ||
        next.entries.any((e) => _credentials[e.key] != e.value);
    _credentials = next;
    if (changed) {
      _lastRewriteAt = null;
      _lastEnsureAt = null;
      // Login/logout/rotation (v0.28.29): bump the sync nonce so
      // native evicts spider instances and re-runs Init with the
      // new credential instead of serving the 配置中心 values
      // cached at the previous Init. (A seed-only logout map
      // omits the nonce — see [preferenceMap].)
      _syncNonce++;
    }
    writeSyncFile();
  }

  /// The credential to sync for [a]. 123 web login stores the
  /// token in extra['token'] with an empty credential field —
  /// v0.28.5 skipped those accounts entirely.
  static String _accountCredential(CloudAccount a) {
    final credential = a.credential.trim();
    // 123 (v0.28.27): credential is the account (phone/email),
    // the usable token is extra['token'] — syncing the phone
    // number as Wex_123_Login left spiders with a non-token.
    // A bare JWT-shaped credential (pasted token) still syncs;
    // a phone with no token syncs nothing rather than garbage.
    if (a.kind.name == 'pan123') {
      final token = a.extra['token']?.trim() ?? '';
      if (token.isNotEmpty) return token;
      return credential.startsWith('eyJ') ? credential : '';
    }
    final raw = credential.isNotEmpty
        ? credential
        : a.extra['token']?.trim() ?? '';
    // 迅雷 (v0.28.29): parse + merge the extra captcha/device/
    // user mirrors, then re-encode normalized. A credential with
    // neither access nor refresh token (cookie-only harvest,
    // empty JSON) syncs NOTHING — syncing it left thunderCfg
    // holding a tokenless blob spiders judged 未登录 while the
    // sync summary claimed the drive was synced.
    if (a.kind.name == 'xunlei') {
      final cred = parseXunleiCredential(raw).mergeExtra(a.extra);
      if (cred.accessToken.isEmpty && cred.refreshToken.isEmpty) return '';
      return cred.encode();
    }
    // 139 (v0.28.29): the registry keeps the COMPLETE cookie;
    // [preferenceMap] derives the per-key shapes and
    // [bareCredential] the single segment for file channels.
    // Collapsing to the single segment here (v0.28.27) destroyed
    // the full cookie Wex_ydyun_cookie needs. No authorization
    // segment -> sync nothing rather than a mail-cookie string.
    if (a.kind.name == 'mobile139') {
      return mobile139FullCookieCredential(raw).isEmpty
          ? ''
          : normalizeMobile139Credential(raw);
    }
    return normalizeCredential(a.kind.name, raw);
  }

  /// Drives whose credential is a `a=1; b=2` cookie string (as
  /// opposed to a bare token or a JSON blob).
  static const cookieDrives = <String>{
    'quark',
    'uc',
    'baidu',
    'pan115',
    'pan123',
    'tianyi',
    'mobile139',
    'bilibili',
    'yihaopan',
    'panlian',
    'guazai',
    'woniu4k',
  };

  /// Clean a stored credential before it is written to spider
  /// preferences (v0.28.8). Harvested/pasted cookies can carry a
  /// `Cookie:` prefix, surrounding quotes, CR/LF from a wrapped
  /// paste, or empty segments; spiders that segment-parse the
  /// value then miss `__pus`/`__puus` and report the misleading
  /// “[quark](auth) 还没有配置夸克 Cookie” even though a long
  /// cookie was synced. Cookie drives are rebuilt segment by
  /// segment (`name=value` joined with `; `, first occurrence of
  /// a name wins — WebView harvests can repeat a segment with a
  /// stale value later in the string); token/JSON drives only
  /// get the outer cleanup so their payload stays verbatim.
  static String normalizeCredential(String driveId, String raw) {
    var value = raw.trim();
    if (value.isEmpty) return '';
    if (value.toLowerCase().startsWith('cookie:')) {
      value = value.substring('cookie:'.length).trim();
    }
    if (value.length >= 2 &&
        ((value.startsWith('"') && value.endsWith('"')) ||
            (value.startsWith("'") && value.endsWith("'")))) {
      value = value.substring(1, value.length - 1).trim();
    }
    value = value.replaceAll(RegExp(r'[\r\n\t]+'), ' ').trim();
    // 139 (v0.28.27): sync only the single Basic authorization
    // segment — %3A colons decoded, duplicates dropped, mail/SSO
    // segments left behind. Spiders parse exactly this shape.
    if (driveId == 'mobile139') {
      final single = mobile139SyncCredential(value);
      return single.isNotEmpty ? single : value;
    }
    if (!cookieDrives.contains(driveId) || !value.contains('=')) {
      return value;
    }
    final seen = <String>{};
    final parts = <String>[];
    for (final part in value.split(';')) {
      final segment = part.trim();
      final eq = segment.indexOf('=');
      if (eq <= 0) continue;
      final name = segment.substring(0, eq).trim();
      final segmentValue = segment.substring(eq + 1).trim();
      if (name.isEmpty || segmentValue.isEmpty) continue;
      if (name.contains(r'$')) continue;
      if (!seen.add(name)) continue;
      parts.add('$name=$segmentValue');
    }
    return parts.isEmpty ? value : parts.join('; ');
  }

  static void resetForTest() {
    _credentials = const {};
    _lastSummary = '';
    _lastRewriteAt = null;
    _lastEnsureAt = null;
    _lastEnsureSignature = null;
    _refreshInFlight.clear();
    _bootstrapDrives.clear();
    _ensureInFlight = null;
    rootsOverrideForTest = null;
    lastChannelResult = null;
    _lastChannelSummary = '';
    _removalSignature = null;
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

  /// Paired segments whose presence decides whether a spider
  /// accepts the cookie at all; lengths are reported in
  /// [syncSummary] so a half-harvested cookie is visible in the
  /// breadcrumb instead of surfacing later as an auth error.
  static const summarySegments = <String, List<String>>{
    'quark': ['__pus', '__puus'],
    'uc': ['__pus', '__puus'],
    'baidu': ['BDUSS', 'STOKEN'],
    'pan115': ['UID', 'SEID'],
    'tianyi': ['COOKIE_LOGIN_USER', 'SSON'],
    'mobile139': ['authorization', 'Authorization'],
  };

  /// “quark:len=1488[__pus:len=210,__puus:len=180] baidu:len=1220”
  /// — drive ids + lengths only, never credential material.
  /// Empty when nothing is synced.
  /// Field lengths for the three drives users screenshot when a
  /// line says 未配置/未登录 (v0.28.29): 123 token, 迅雷
  /// access/refresh/captcha/device/user, 139 authorization.
  /// Lengths only — never values.
  static Map<String, int> credentialFieldLengths(
    String driveId,
    String credential,
  ) {
    switch (driveId) {
      case 'pan123':
        return {'token': credential.length};
      case 'xunlei':
        final cred = parseXunleiCredential(credential);
        return {
          'access': cred.accessToken.length,
          'refresh': cred.refreshToken.length,
          'captcha': cred.captchaToken.length,
          'device': cred.deviceId.length,
          'user': cred.userId.length,
        };
      case 'mobile139':
        return {
          'authorization': mobile139Authorization(credential).length,
          'wex': mobile139WexCredential(credential).length,
          'full': mobile139FullCookieCredential(credential).length,
        };
      default:
        return const {};
    }
  }

  static String syncSummary() {
    final ids = _credentials.keys.toList()..sort();
    return ids
        .map((id) {
          final credential = _credentials[id]!;
          final fields = credentialFieldLengths(id, credential);
          if (fields.isNotEmpty) {
            final detail = fields.entries
                .map((e) => '${e.key}:len=${e.value}')
                .join(',');
            return '$id:len=${credential.length}[$detail]';
          }
          final segments = summarySegments[id];
          if (segments == null) return '$id:len=${credential.length}';
          final detail = segments
              .map((name) {
                final segment = cookieSegment(credential, name);
                return segment == null
                    ? '$name:missing'
                    : '$name:len=${segment.length}';
              })
              .join(',');
          return '$id:len=${credential.length}[$detail]';
        })
        .join(' ');
  }

  static PanChannelSyncResult? writeSyncFile() => writeSyncFileTo(syncFile);

  /// Atomic write (temp file + rename in the same directory) so
  /// native never reads a half-written JSON mid-login. Falls back
  /// to a direct write when rename is refused. Afterwards the six
  /// credential channels are (re)written — see [syncChannels].
  /// Channel roots derive from [file]'s directory when it is an
  /// Android cache dir; elsewhere (desktop/tests) file channels
  /// are skipped unless [roots] is given, so a stray sync file in
  /// a temp dir never sprays credential files around it.
  static PanChannelSyncResult? writeSyncFileTo(
    File file, {
    PanChannelRoots? roots,
  }) {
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
      // v0.28.14 ROOT CAUSE: Directory.systemTemp on Android is
      // <appDir>/code_cache, but native syncPanConfig read
      // cacheDir/pan_sync.json (<appDir>/cache) and
      // filesDir/pan_sync.json — never code_cache. The sync file
      // was written correctly every time and native never saw
      // it, so NewWexFnw_preferences was never written and every
      // Wex spider answered 还没有配置夸克 Cookie despite login
      // (wex-prefs v counted only sync-file readback; the XML
      // prefs-missing notes were not logged). Native now reads
      // codeCacheDir first; mirror copies here too so any
      // native build (source or incremental) finds the file.
      final parent = file.parent;
      if (parent.path.endsWith('/code_cache') ||
          parent.path.endsWith('/cache')) {
        final appDir = parent.parent.path;
        for (final dir in ['$appDir/cache', '$appDir/files']) {
          try {
            Directory(dir).createSync(recursive: true);
            File('$dir/pan_sync.json').writeAsStringSync(text, flush: true);
          } catch (_) {}
        }
      }
      final summary = syncSummary();
      if (summary != _lastSummary) {
        _lastSummary = summary;
        // The absolute path is part of the diagnostic: native
        // reads cacheDir/pan_sync.json and breadcrumbs
        // pan-sync-native with the path it checked, so a
        // Dart/native directory mismatch is visible by comparing
        // the two lines instead of guessing.
        ErrorLog.breadcrumb(
          'pan-sync',
          summary.isEmpty
              ? '已清空（无网盘登录） file=${file.path}'
              : '已同步 $summary file=${file.path}',
        );
      }
    } catch (_) {
      // Best effort: ext merge + host pan resolve still apply.
    }
    // File channels run even if the sync-file write failed, and
    // vice versa: a broken channel must not block the others.
    return syncChannels(
      roots: roots ?? rootsOverrideForTest ?? rootsForCacheDir(file.parent),
      syncFile: file,
    );
  }

  /// Rewrite every credential channel before a spider invocation
  /// (hooked in SpiderJarService.call). A jar may have cleared or
  /// rewritten the channel files during the previous call, and
  /// shells cache 配置中心 values at Init, so "written at login"
  /// is not enough — the current login state is re-asserted here,
  /// then native re-asserts the preferences from the sync file
  /// inside the call. Synchronous and best-effort: failures are
  /// recorded in [lastChannelResult], never thrown into the call.
  /// v0.28.23 fluency: the six-channel rewrite + readback verify
  /// ran synchronously before EVERY spider call (dozens of file
  /// reads/writes on the UI isolate per site switch — the
  /// pan-channels breadcrumb in every log). Credentials change
  /// rarely; when the signature is unchanged and the last full
  /// run is fresh, skip. Login/logout/rotation (update),
  /// auth-retry (rewriteSyncFile) and manual resync clear the
  /// stamp, so a real change still re-asserts immediately, and
  /// native still re-asserts prefs from the sync file per call.
  // v0.28.35: 30s was still a full six-channel rewrite every
  // few serial background calls (pan-channels in every log
  // segment). Signature-unchanged credentials now re-assert at
  // most every 5 minutes; any login/logout/rotation clears the
  // stamp via update(), and native re-asserts prefs per call.
  static const ensureThrottle = Duration(minutes: 5);
  static DateTime? _lastEnsureAt;
  static String? _lastEnsureSignature;

  static PanChannelSyncResult? ensureBeforeSpiderCall({
    PanChannelRoots? roots,
    File? file,
    DateTime? now,
  }) {
    final at = now ?? DateTime.now();
    final signature = _credentialSignature();
    final last = _lastEnsureAt;
    if (file == null &&
        roots == null &&
        last != null &&
        _lastEnsureSignature == signature &&
        at.difference(last) < ensureThrottle) {
      return lastChannelResult;
    }
    _lastEnsureAt = at;
    _lastEnsureSignature = signature;
    return writeSyncFileTo(file ?? syncFile, roots: roots);
  }

  /// In-flight async ensure, shared by concurrent spider calls so
  /// a second call cannot slip past the throttle stamp and invoke
  /// native before the sync file lands.
  static Future<PanChannelSyncResult?>? _ensureInFlight;

  /// Async [ensureBeforeSpiderCall] (v0.28.29 ANR fix): the
  /// six-channel rewrite is dozens of synchronous file
  /// reads/writes + readback verifies; running it on the UI
  /// isolate right after the 获取播放地址 dialog showed froze
  /// the first frame (and the whole app when storage was slow).
  /// The work now runs in a background isolate; the caller awaits
  /// it before the native spider invocation, so ordering (sync
  /// file + channels landed before native reads them) is kept.
  /// Throttle semantics match the sync version. Any isolate
  /// failure falls back to the synchronous path — a slow sync
  /// beats a missing one.
  static Future<PanChannelSyncResult?> ensureBeforeSpiderCallAsync({
    DateTime? now,
  }) {
    final running = _ensureInFlight;
    if (running != null) return running;
    final at = now ?? DateTime.now();
    final signature = _credentialSignature();
    final last = _lastEnsureAt;
    if (last != null &&
        _lastEnsureSignature == signature &&
        at.difference(last) < ensureThrottle) {
      return Future.value(lastChannelResult);
    }
    _lastEnsureAt = at;
    _lastEnsureSignature = signature;
    final roots = rootsOverrideForTest ?? rootsForCacheDir(syncFile.parent);
    // Capture locals BEFORE Isolate.run: the closure body runs in
    // the new isolate, where static fields are fresh/empty —
    // reading _credentials/_syncNonce inside it would sync an
    // empty registry (and wipe every channel file).
    final credentialsSnapshot = Map<String, String>.of(_credentials);
    final nonceSnapshot = _syncNonce;
    final syncFilePath = syncFile.path;
    final removalSweep = _removalSignature != signature;
    final future = () async {
      try {
        final reply = await Isolate.run(
          () => _ensureInIsolate((
            credentials: credentialsSnapshot,
            nonce: nonceSnapshot,
            syncFilePath: syncFilePath,
            cacheDir: roots?.cacheDir ?? '',
            appDir: roots?.appDir ?? '',
            removalSweep: removalSweep,
            signature: signature,
          )),
        );
        final result = _resultFromIsolate(reply);
        if (result != null) {
          lastChannelResult = result;
          _removalSignature = signature;
          final summary = '${result.summary()} | ${syncSummary()}';
          if (summary != _lastChannelSummary || !result.ok) {
            _lastChannelSummary = summary;
            ErrorLog.breadcrumb(
              'pan-channels',
              summary.trim().endsWith('|')
                  ? '${result.summary()} | （无网盘登录）'
                  : summary,
            );
          }
        }
        return result;
      } catch (_) {
        // Isolate unavailable/failed: synchronous fallback.
        return writeSyncFileTo(syncFile, roots: roots);
      } finally {
        _ensureInFlight = null;
      }
    }();
    _ensureInFlight = future;
    return future;
  }

  /// Background-isolate body for [ensureBeforeSpiderCallAsync].
  /// Static state is isolate-local: seed the registry/nonce and
  /// suppress the duplicate pan-sync breadcrumb (the main isolate
  /// already logged it at update time).
  static Map<String, Object?> _ensureInIsolate(
    ({
      Map<String, String> credentials,
      int nonce,
      String syncFilePath,
      String cacheDir,
      String appDir,
      bool removalSweep,
      String signature,
    })
    args,
  ) {
    _credentials = args.credentials;
    _syncNonce = args.nonce;
    _lastSummary = syncSummary();
    _removalSignature = args.removalSweep ? null : args.signature;
    final result = writeSyncFileTo(
      File(args.syncFilePath),
      roots: args.cacheDir.isEmpty
          ? null
          : PanChannelRoots(cacheDir: args.cacheDir, appDir: args.appDir),
    );
    if (result == null) return const {};
    return {
      for (final e in result.channels.entries)
        e.key: <String, Object?>{
          'written': e.value.written,
          'verified': e.value.verified,
          'removed': e.value.removed,
          'failures': e.value.failures,
          'notes': e.value.notes,
          'staleKeys': e.value.staleKeys,
        },
    };
  }

  static PanChannelSyncResult? _resultFromIsolate(Map<String, Object?> reply) {
    if (reply.isEmpty) return null;
    final channels = <String, PanChannelOutcome>{};
    for (final name in channelNames) {
      final raw = reply[name];
      final outcome = PanChannelOutcome();
      if (raw is Map) {
        outcome.written = (raw['written'] as num?)?.toInt() ?? 0;
        outcome.verified = (raw['verified'] as num?)?.toInt() ?? 0;
        outcome.removed = (raw['removed'] as num?)?.toInt() ?? 0;
        outcome.failures.addAll(
          (raw['failures'] as List? ?? const []).map((e) => '$e'),
        );
        outcome.notes.addAll(
          (raw['notes'] as List? ?? const []).map((e) => '$e'),
        );
        outcome.staleKeys.addAll(
          (raw['staleKeys'] as List? ?? const []).map((e) => '$e'),
        );
      }
      channels[name] = outcome;
    }
    return PanChannelSyncResult(channels);
  }

  /// Test seam: channel roots to use instead of deriving them
  /// from the sync file location.
  static PanChannelRoots? rootsOverrideForTest;

  /// Most recent six-channel run, for the self-check page.
  static PanChannelSyncResult? lastChannelResult;

  static String _lastChannelSummary = '';

  /// Credential-set signature the last absent-drive removal sweep
  /// ran for (internal only; contains fingerprints, never logged).
  /// Present drives are rewritten on every run; the removal sweep
  /// for absent drives runs whenever the credential set changes
  /// (login/logout/rotation, first run after start), so a jar
  /// that later writes its own config-center login file is not
  /// fought on every call.
  static String? _removalSignature;

  /// Channel names in run order.
  static const channelNames = <String>[
    'wex-files',
    'wex-prefs',
    'aowu',
    'pizazz',
    'fty-cloud-drive',
    'tvbox-site-cookie',
  ];

  /// Bare-cookie candidate filenames per drive for the wex file
  /// channel (and, under its own roots, aowu). Every candidate is
  /// written: shells disagree on the exact name. Drives without
  /// an entry (yihaopan/panlian/guazai/woniu4k slots) are
  /// preferences-only — no file channel is known for them.
  static const wexFileNames = <String, List<String>>{
    'quark': ['.quarkcookie', 'quark_cookie.txt'],
    'uc': ['.ucpancookie', 'uc_cookie.txt'],
    'baidu': ['.baiducookie', 'baidu_cookie.txt', 'baidu.txt'],
    'pan115': ['.115cookie', '115_cookie.txt', '115.txt'],
    // Token files take the bare access_token, not the credential
    // JSON (the JSON form belongs in thunderCfg/Wex_GuangYa_Cache).
    'xunlei': [
      '.xunleitoken',
      '.xunleicookie',
      'xunlei_token.txt',
      'xunlei_cookie.txt',
      'xunlei.txt',
    ],
    'guangya': [
      '.guangyatoken',
      '.guangyacookie',
      'guangya_token.txt',
      'guangya_cookie.txt',
      'guangya.txt',
    ],
    'bilibili': ['bili_cookie.txt', '.bilicookie'],
    'aliyun': ['.alitoken', 'aliyun_token.txt', 'ali_token.txt'],
    'pan123': ['.123cookie', '123_cookie.txt'],
    'tianyi': ['.189cookie', '189_cookie.txt', 'tianyi_cookie.txt'],
    'mobile139': ['.139cookie', '139_cookie.txt'],
  };

  /// aowu `.auth` file stem per drive (native syncPanFiles shape:
  /// `{"cookie":…,"value":…}` carrying the full credential).
  static const aowuAuthStems = <String, String>{
    'quark': 'quark',
    'uc': 'uc',
    'baidu': 'baidu',
    'pan115': '115',
    'xunlei': 'thunder',
    'guangya': 'guangya',
    'bilibili': 'bili',
    'aliyun': 'aliyun',
    'pan123': 'pan123',
    'tianyi': 'tianyi',
    'mobile139': 'mobile139',
  };

  /// Pizazz/太太太硬了 JSON files under `cache/tvbox-ext/TVBox`.
  static const pizazzFiles = <String, String>{
    'quark': 'quark_cookie.txt',
    'uc': 'uc_cookie.txt',
    'baidu': 'baidu.txt',
    'aliyun': 'aliyun.txt',
    // v0.28.27: four-drive file-channel completion (mirrored
    // natively in SpiderJarEngine / SpiderNativeFix).
    'pan123': '123_cookie.txt',
    'tianyi': '189_cookie.txt',
    'mobile139': '139_cookie.txt',
  };

  /// fty `tvfan/Cloud-drive.txt` JSON keys per drive. The first
  /// two are the documented fty keys; the rest mirror the native
  /// syncPanFiles table plus the remaining drives, so a shell
  /// reading any of them sees the current login.
  static const cloudDriveKeys = <String, String>{
    'quark': 'quarkCookie',
    'uc': 'ucCookie',
    'baidu': 'baiduCookie',
    'pan115': '115Cookie',
    'bilibili': 'biliCookie',
    'xunlei': 'xunleiToken',
    'guangya': 'guangyaToken',
    'aliyun': 'aliyunToken',
    'pan123': '123Cookie',
    'tianyi': '189Cookie',
    'mobile139': '139Cookie',
  };

  /// TVBox site-cookie files under `TVBox/` (read back through
  /// the local relay `/file` route as a bare Cookie/token).
  static const tvboxSiteFiles = <String, String>{
    'bilibili': 'bili_cookie.txt',
    'pan115': '115.txt',
    'xunlei': 'xunlei_token.txt',
    'guangya': 'guangya_token.txt',
    // v0.28.27 four-drive completion.
    'aliyun': 'aliyun_token.txt',
    'pan123': '123_cookie.txt',
    'tianyi': '189_cookie.txt',
    'mobile139': '139_cookie.txt',
  };

  /// The bare form of a drive credential for file channels:
  /// cookie/token drives verbatim; JSON-credential drives
  /// （迅雷/光鸭） contribute their bare access_token.
  static String bareCredential(String driveId) {
    final credential = credentialFor(driveId);
    if (credential.isEmpty) return '';
    // 139 file channels keep the single segment (v0.28.29); the
    // registry now holds the complete cookie for preferenceMap.
    if (driveId == 'mobile139') return mobile139SyncCredential(credential);
    if (driveId == 'xunlei') {
      // Bare access only; no whole-JSON fallback (v0.28.29).
      return jsonAccessToken(credential);
    }
    if (driveId == 'guangya') {
      final token = jsonAccessToken(credential);
      return token.isNotEmpty ? token : credential;
    }
    return credential;
  }

  /// Derive channel roots from an Android cache dir
  /// (`<appDir>/cache` or `code_cache`); null anywhere else.
  static PanChannelRoots? rootsForCacheDir(Directory cacheDir) {
    final name = cacheDir.path.split('/').last;
    if (name != 'cache' && name != 'code_cache') return null;
    return PanChannelRoots(
      cacheDir: cacheDir.path,
      appDir: cacheDir.parent.path,
    );
  }

  /// Length+fingerprint identity of [value] for readback checks.
  /// FNV-1a over UTF-8; internal comparison only, never logged.
  static String _fingerprint(String value) {
    var hash = 0xcbf29ce484222325;
    for (final byte in utf8.encode(value)) {
      hash ^= byte;
      hash = (hash * 0x100000001b3) & 0xffffffffffffffff;
    }
    return '${value.length}:${hash.toRadixString(16)}';
  }

  static String _credentialSignature() {
    final ids = _credentials.keys.toList()..sort();
    return ids.map((id) => '$id=${_fingerprint(_credentials[id]!)}').join('|');
  }

  /// Write all six credential channels for the current login
  /// state under [roots], cleaning absent drives from every
  /// channel. Returns null when [roots] is null (no Android app
  /// dir to derive). Each channel — and each file inside it — is
  /// exception-isolated; the outcome is in the returned result
  /// and [lastChannelResult]. Logs drive ids/lengths/field
  /// presence and per-channel counts only, on change or failure.
  static PanChannelSyncResult? syncChannels({
    PanChannelRoots? roots,
    File? syncFile,
  }) {
    final r = roots ?? rootsOverrideForTest;
    if (r == null) return null;
    final signature = _credentialSignature();
    final removalSweep = _removalSignature != signature;
    // Same path+content written by two channels in one run is
    // verified once (wex spray roots overlap the TVBox root).
    final done = <String, String>{};

    bool writeVerified(
      String channel,
      PanChannelOutcome outcome,
      File file,
      String content,
    ) {
      final seen = done[file.path];
      if (seen != null && seen == _fingerprint(content)) {
        outcome.verified++;
        return true;
      }
      try {
        file.parent.createSync(recursive: true);
        String? existing;
        try {
          if (file.existsSync()) existing = file.readAsStringSync();
        } catch (_) {
          existing = null;
        }
        if (existing != content) {
          final tmp = File('${file.path}.mochi.tmp');
          tmp.writeAsStringSync(content, flush: true);
          try {
            tmp.renameSync(file.path);
          } catch (_) {
            file.writeAsStringSync(content, flush: true);
            try {
              tmp.deleteSync();
            } catch (_) {}
          }
          outcome.written++;
        }
        final readback = file.readAsStringSync();
        if (_fingerprint(readback) != _fingerprint(content)) {
          outcome.failures.add(
            '$channel:${file.path.split('/').last}'
            ':readback-mismatch len=${readback.length}/${content.length}',
          );
          return false;
        }
        done[file.path] = _fingerprint(content);
        outcome.verified++;
        return true;
      } catch (e) {
        outcome.failures.add(
          '$channel:${file.path.split('/').last}:${e.runtimeType}',
        );
        return false;
      }
    }

    void removeFile(String channel, PanChannelOutcome outcome, File file) {
      try {
        if (file.existsSync()) {
          file.deleteSync();
          outcome.removed++;
        }
        if (file.existsSync()) {
          outcome.failures.add(
            '$channel:${file.path.split('/').last}:still-present',
          );
        } else {
          outcome.verified++;
        }
      } catch (e) {
        outcome.failures.add(
          '$channel:${file.path.split('/').last}:${e.runtimeType}',
        );
      }
    }

    Map<String, dynamic> readJsonObject(File file) {
      try {
        if (!file.existsSync()) return {};
        final decoded = jsonDecode(file.readAsStringSync());
        if (decoded is Map) return decoded.cast<String, dynamic>();
      } catch (_) {
        // Corrupt/foreign content: start fresh, our keys win.
      }
      return {};
    }

    final outcomes = <String, PanChannelOutcome>{
      for (final name in channelNames) name: PanChannelOutcome(),
    };

    void runChannel(String name, void Function(PanChannelOutcome) body) {
      final outcome = outcomes[name]!;
      try {
        body(outcome);
      } catch (e) {
        // Channel-level isolation: record and let the rest run.
        outcome.failures.add('$name:channel:${e.runtimeType}');
      }
    }

    // (a) wex bare-cookie files. Candidate roots mirror the
    // native spray (filesDir/TV, filesDir/files/TV, getDir("TV")
    // = app_TV, cacheDir/files/TV); external-files roots remain
    // native-only (not derivable from Dart).
    runChannel('wex-files', (outcome) {
      final roots = [
        '${r.filesDir}/TV',
        '${r.filesDir}/files/TV',
        '${r.appDir}/app_TV',
        '${r.cacheDir}/files/TV',
      ];
      wexFileNames.forEach((driveId, names) {
        final value = bareCredential(driveId);
        for (final root in roots) {
          for (final name in names) {
            final file = File('$root/$name');
            if (value.isNotEmpty) {
              writeVerified('wex-files', outcome, file, value);
            } else if (removalSweep) {
              removeFile('wex-files', outcome, file);
            }
          }
        }
      });
    });

    // (b) NewWexFnw_preferences: native writes the real
    // SharedPreferences from the sync file inside every spider
    // call. Dart verifies the sync file by readback and inspects
    // the prefs XML (length/fingerprint/field presence only);
    // editing the XML here would be overwritten by the native
    // in-process cache and is deliberately not attempted.
    runChannel('wex-prefs', (outcome) {
      final expected = preferenceMap();
      if (syncFile != null) {
        try {
          final decoded = jsonDecode(syncFile.readAsStringSync());
          final map = decoded is Map ? decoded : const {};
          expected.forEach((key, value) {
            final got = map[key]?.toString() ?? '';
            if (_fingerprint(got) == _fingerprint(value)) {
              outcome.verified++;
            } else {
              outcome.failures.add(
                'wex-prefs:sync-file:$key len=${got.length}/${value.length}',
              );
            }
          });
        } catch (e) {
          outcome.failures.add('wex-prefs:sync-file:${e.runtimeType}');
        }
      }
      for (final name in const ['NewWexFnw_preferences', 'NewWexFnw']) {
        final xml = File('${r.appDir}/shared_prefs/$name.xml');
        if (!xml.existsSync()) {
          outcome.notes.add('prefs-xml-absent:$name');
          continue;
        }
        final entries = _parsePrefsXml(xml.readAsStringSync());
        expected.forEach((key, value) {
          if (key == seedKey || key == '_mochi_sync_nonce') return;
          final got = entries[key];
          if (got == null) {
            // Native has not run since this login yet; it writes
            // inside the next spider call. Not a failure here.
            outcome.notes.add('prefs-missing:$name:$key');
          } else if (_fingerprint(got) == _fingerprint(value)) {
            outcome.verified++;
          } else {
            outcome.failures.add(
              'wex-prefs:$name:$key len=${got.length}/${value.length}',
            );
          }
        });
        for (final key in knownKeys) {
          final got = entries[key];
          if (!expected.containsKey(key) &&
              got != null &&
              got.isNotEmpty &&
              !outcome.staleKeys.contains(key)) {
            outcome.staleKeys.add(key);
          }
        }
      }
    });

    // (c) aowu: only our known credential filenames are written
    // or removed; everything else in the directory (the jar's
    // own jar/db/auth files) is left alone.
    runChannel('aowu', (outcome) {
      final roots = [
        '${r.filesDir}/aowu',
        '${r.filesDir}/files/aowu',
        '${r.cacheDir}/files/aowu',
      ];
      wexFileNames.forEach((driveId, names) {
        final value = bareCredential(driveId);
        final authName = '${aowuAuthStems[driveId]}.auth';
        for (final root in roots) {
          for (final name in names) {
            final file = File('$root/$name');
            if (value.isNotEmpty) {
              writeVerified('aowu', outcome, file, value);
            } else if (removalSweep) {
              removeFile('aowu', outcome, file);
            }
          }
          final auth = File('$root/$authName');
          if (value.isNotEmpty) {
            final full = credentialFor(driveId);
            writeVerified(
              'aowu',
              outcome,
              auth,
              jsonEncode({'cookie': full, 'value': full}),
            );
          } else if (removalSweep) {
            removeFile('aowu', outcome, auth);
          }
        }
      });
    });

    // (d) Pizazz JSON files. Unknown fields are preserved;
    // quark/UC need nickname/member_type placeholders or the
    // shell judges the account logged out.
    runChannel('pizazz', (outcome) {
      final dir = '${r.cacheDir}/tvbox-ext/TVBox';
      pizazzFiles.forEach((driveId, name) {
        final file = File('$dir/$name');
        final value = bareCredential(driveId);
        if (value.isEmpty) {
          removeFile('pizazz', outcome, file);
          return;
        }
        final obj = readJsonObject(file);
        obj['cookie'] = value;
        if (driveId == 'quark' || driveId == 'uc') {
          if ((obj['nickname']?.toString() ?? '').isEmpty) {
            obj['nickname'] = 'MochiPlay';
          }
          if ((obj['member_type']?.toString() ?? '').isEmpty) {
            obj['member_type'] = '1';
          }
        }
        writeVerified('pizazz', outcome, file, jsonEncode(obj));
      });
    });

    // (e) fty Cloud-drive.txt: one JSON object; our keys are
    // removed for absent drives, unknown keys preserved. An
    // emptied object stays as `{}` when the file already existed
    // (fty init reads it unconditionally in some shells).
    runChannel('fty-cloud-drive', (outcome) {
      final file = File('${r.filesDir}/tvfan/Cloud-drive.txt');
      final existed = file.existsSync();
      final obj = readJsonObject(file);
      cloudDriveKeys.forEach((driveId, key) {
        obj.remove(key);
        final value = bareCredential(driveId);
        if (value.isNotEmpty) obj[key] = value;
      });
      if (obj.isEmpty && !existed) {
        outcome.verified++;
        return;
      }
      writeVerified('fty-cloud-drive', outcome, file, jsonEncode(obj));
    });

    // (f) TVBox site-cookie files: bare cookie/token, read back
    // through the relay `/file` route. Logout writes an empty
    // placeholder instead of deleting, so that read stays a
    // 200-empty rather than a 404 the shell may treat as fatal.
    runChannel('tvbox-site-cookie', (outcome) {
      final roots = ['${r.filesDir}/TVBox', '${r.cacheDir}/TVBox'];
      tvboxSiteFiles.forEach((driveId, name) {
        final value = bareCredential(driveId);
        for (final root in roots) {
          writeVerified(
            'tvbox-site-cookie',
            outcome,
            File('$root/$name'),
            value,
          );
        }
      });
    });

    if (removalSweep) _removalSignature = signature;
    final result = PanChannelSyncResult(outcomes);
    lastChannelResult = result;
    final summary = '${result.summary()} | ${syncSummary()}';
    if (summary != _lastChannelSummary || !result.ok) {
      _lastChannelSummary = summary;
      ErrorLog.breadcrumb(
        'pan-channels',
        summary.trim().endsWith('|')
            ? '${result.summary()} | （无网盘登录）'
            : summary,
      );
    }
    return result;
  }

  /// Parse `<string name="k">v</string>` entries from a
  /// SharedPreferences XML file (values XML-unescaped).
  static Map<String, String> _parsePrefsXml(String text) {
    final out = <String, String>{};
    for (final m in RegExp(
      r'<string name="([^"]*)">(.*?)</string>',
      dotAll: true,
    ).allMatches(text)) {
      out[m.group(1)!] = m
          .group(2)!
          .replaceAll('&lt;', '<')
          .replaceAll('&gt;', '>')
          .replaceAll('&quot;', '"')
          .replaceAll('&apos;', "'")
          .replaceAllMapped(
            RegExp(r'&#(\d+);'),
            (e) => String.fromCharCode(int.parse(e.group(1)!)),
          )
          .replaceAll('&amp;', '&');
    }
    return out;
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
      case 'tianyi':
        // Per-segment (v0.28.27): COOKIE_LOGIN_USER carries the
        // sessionKey, SSON the SSO session — spiders need both,
        // and naming the missing one beats a generic warning.
        if (!has('COOKIE_LOGIN_USER')) {
          warnings.add(
            '天翼 Cookie 缺少 COOKIE_LOGIN_USER 段（sessionKey），'
            '站点线路可能仍报未登录；若播放失败请到网盘页重新登录天翼云盘',
          );
        }
        if (!has('SSON')) {
          warnings.add(
            '天翼 Cookie 缺少 SSON 段，'
            '站点线路可能仍报未登录；若播放失败请到网盘页重新登录天翼云盘',
          );
        }
      case 'mobile139':
        if (!has('authorization') && !has('Authorization')) {
          warnings.add(
            '移动云盘 Cookie 缺少 authorization 段，'
            '站点线路可能仍报未登录；若播放失败请到网盘页重新登录移动云盘',
          );
        } else if (mobile139Authorization(value).isEmpty) {
          warnings.add(
            '移动云盘 authorization 段不是 Basic pc:… 形态，'
            '站点线路可能仍报未登录；若播放失败请到网盘页重新登录移动云盘',
          );
        }
      case 'aliyun':
        if (value.contains('=') && value.contains(';')) {
          warnings.add(
            '阿里云盘凭据不是 refresh_token 形态，'
            '站点线路可能仍报未配置；若播放失败请到网盘页重新登录阿里云盘',
          );
        }
      case 'xunlei':
        final cred = parseXunleiCredential(value);
        final lens =
            'access:len=${cred.accessToken.length} '
            'refresh:len=${cred.refreshToken.length} '
            'captcha:len=${cred.captchaToken.length} '
            'device:len=${cred.deviceId.length} '
            'user:len=${cred.userId.length}';
        if (cred.accessToken.isEmpty && cred.refreshToken.isEmpty) {
          warnings.add(
            '迅雷凭据里没有 access/refresh token（$lens），'
            '站点线路会报未登录；请到网盘页用官方登录页重新登录迅雷云盘',
          );
        } else if (cred.captchaToken.isEmpty || cred.deviceId.isEmpty) {
          warnings.add(
            '迅雷凭据不完整（$lens），站点线路可能仍报未登录；'
            '若播放失败请到网盘页重新登录迅雷云盘',
          );
        }
      case 'pan123':
        if (!value.startsWith('eyJ') && value.length < 16) {
          warnings.add(
            '123 云盘凭据不是 token 形态（可能存的是手机号），'
            '站点线路可能仍报未登录；若播放失败请到网盘页重新登录 123 云盘',
          );
        }
    }
    return warnings;
  }

  /// Merge pan credentials into a site ext (v0.28.10, MisaTV
  /// drive_ext.enrichSpiderExt semantics): only JSON-object ext
  /// is touched — empty ext stays empty (inventing a credential
  /// JSON changes spider init behaviour) and URL/text ext is the
  /// spider's own parameter. Current login credentials OVERWRITE
  /// provider keys: v0.28.9 fill-gaps-only meant a stale cookie
  /// baked into the config ext could never be replaced.
  static String mergeExt(String ext) {
    if (_credentials.isEmpty) return ext;
    final trimmed = ext.trim();
    if (!trimmed.startsWith('{')) return ext;
    Map<String, dynamic> map;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map) return ext;
      map = decoded.cast<String, dynamic>();
    } catch (_) {
      return ext;
    }
    var changed = false;
    _credentials.forEach((driveId, credential) {
      for (final key in extKeys[driveId] ?? const <String>[]) {
        if (map[key]?.toString() != credential) {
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
        m.contains('百度') ||
        // v0.28.27 four-drive completion: 阿里 token, 139/移动,
        // 天翼/189, 123 auth messages must also fail fast to
        // 网盘 login guidance instead of burning parse interfaces.
        m.contains('阿里') ||
        m.contains('aliyun') ||
        m.contains('alipan') ||
        m.contains('token') ||
        m.contains('139') ||
        m.contains('移动') ||
        m.contains('caiyun') ||
        m.contains('天翼') ||
        m.contains('189') ||
        m.contains('123');
    if (!panWord) return false;
    return m.contains('没有配置') ||
        m.contains('未配置') ||
        m.contains('请先') && m.contains('登录') ||
        m.contains('未登录') ||
        m.contains('登录失效') ||
        m.contains('登录过期') ||
        (m.contains('cookie') || m.contains('token')) &&
            (m.contains('失效') ||
                m.contains('过期') ||
                m.contains('无效') ||
                m.contains('expired') ||
                m.contains('invalid'));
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

  /// One-tap resync for the self-check page: rewrite the sync
  /// file with a fresh nonce so native evicts spider instances
  /// and rewrites every channel on its next call.
  static void resyncNow() {
    writeSyncFile();
    rewriteSyncFile(force: true);
    ErrorLog.breadcrumb('pan-sync', '手动重新同步 ${syncSummary()}');
  }

  /// End-to-end sync self-check (v0.28.10): source credentials,
  /// sync file, shared_prefs XML readback and bare-cookie file
  /// channels — lengths and paths only, never values. The user
  /// can screenshot this instead of exporting logs.
  static String selfCheckReport() {
    final b = StringBuffer();
    b.writeln('同步摘要：${syncSummary().isEmpty ? "（无网盘登录）" : syncSummary()}');
    // Four-drive credential presence (v0.28.27): lengths and
    // paired-segment lengths only, so a 139/189/阿里/123 login
    // that synced a half credential is visible in a screenshot.
    for (final driveId in const [
      'aliyun',
      'mobile139',
      'tianyi',
      'pan123',
      'xunlei',
    ]) {
      final credential = credentialFor(driveId);
      if (credential.isEmpty) {
        b.writeln('凭据 $driveId：未登录/未同步');
        continue;
      }
      // 123/139/迅雷 field lengths (v0.28.29) — the three drives
      // whose lines said 未配置/未登录 while the app showed a
      // login. Lengths only, never values.
      final fields = credentialFieldLengths(driveId, credential);
      final segments = summarySegments[driveId];
      final detail = fields.isNotEmpty
          ? ' ${fields.entries.map((e) => '${e.key}:len=${e.value}').join(' ')}'
          : segments == null
          ? ''
          : ' ${segments.map((name) {
              final segment = cookieSegment(credential, name);
              return segment == null ? '$name:缺' : '$name:len=${segment.length}';
            }).join(' ')}';
      b.writeln('凭据 $driveId：len=${credential.length}$detail');
    }
    final file = syncFile;
    b.writeln('同步文件：${file.path}');
    b.writeln(
      '  存在=${file.existsSync()}'
      '${file.existsSync() ? " 大小=${file.lengthSync()} 修改=${file.lastModifiedSync()}" : ""}',
    );
    if (file.existsSync()) {
      try {
        final map = jsonDecode(file.readAsStringSync()) as Map;
        final quark = map['Wex_quark_cookie']?.toString() ?? '';
        b.writeln(
          '  Wex_quark_cookie 长度=${quark.length}'
          ' __pus=${cookieSegment(quark, "__pus")?.length ?? "缺"}'
          ' __puus=${cookieSegment(quark, "__puus")?.length ?? "缺"}',
        );
        for (final key in const [
          'Wex_ali_token',
          'Wex_139_cookie',
          'Wex_ydyun_cookie',
          '139_cookie',
          'Wex_pan189_cookie',
          'Wex_123_Login',
          'thunderCfg',
          'Wex_thunder_token',
        ]) {
          final value = map[key]?.toString() ?? '';
          b.writeln('  $key 长度=${value.length}');
        }
      } catch (e) {
        b.writeln('  同步文件解析失败：$e');
      }
    }
    // cacheDir sibling dirs: ../shared_prefs, ../files
    final appDir = file.parent.parent.path;
    for (final name in const ['NewWexFnw_preferences', 'NewWexFnw']) {
      final xml = File('$appDir/shared_prefs/$name.xml');
      var len = -1;
      if (xml.existsSync()) {
        final text = xml.readAsStringSync();
        final m = RegExp(
          r'<string name="Wex_quark_cookie">(.*?)</string>',
          dotAll: true,
        ).firstMatch(text);
        if (m != null) len = m.group(1)!.length;
      }
      b.writeln('prefs $name.xml：存在=${xml.existsSync()} 夸克键长度=$len');
    }
    for (final rel in const [
      'files/TV/.quarkcookie',
      'files/TV/quark_cookie.txt',
      'files/TV/.ucpancookie',
      'files/TV/.baiducookie',
      'files/TV/.115cookie',
      'files/aowu/quark.auth',
      'files/tvfan/Cloud-drive.txt',
      'files/TVBox/bili_cookie.txt',
      'files/TVBox/115.txt',
      'files/TVBox/xunlei_token.txt',
      'files/TVBox/guangya_token.txt',
      // v0.28.27 four-drive file channels.
      'files/TV/.alitoken',
      'files/TV/.139cookie',
      'files/TV/139_cookie.txt',
      'files/TV/.189cookie',
      'files/TV/189_cookie.txt',
      'files/TV/.123cookie',
      'files/TV/123_cookie.txt',
      'files/TVBox/aliyun_token.txt',
      'files/TVBox/139_cookie.txt',
      'files/TVBox/189_cookie.txt',
      'files/TVBox/123_cookie.txt',
    ]) {
      final f = File('$appDir/$rel');
      b.writeln(
        '文件 $rel：存在=${f.existsSync()}'
        '${f.existsSync() ? " 大小=${f.lengthSync()}" : ""}',
      );
    }
    for (final name in const [
      'quark_cookie.txt',
      'uc_cookie.txt',
      'baidu.txt',
      'aliyun.txt',
      '139_cookie.txt',
      '189_cookie.txt',
      '123_cookie.txt',
    ]) {
      final pizazz = File('${file.parent.path}/tvbox-ext/TVBox/$name');
      b.writeln(
        '文件 cache/tvbox-ext/TVBox/$name：'
        '存在=${pizazz.existsSync()}'
        '${pizazz.existsSync() ? " 大小=${pizazz.lengthSync()}" : ""}',
      );
    }
    final channels = lastChannelResult;
    b.writeln(
      '六通道：${channels == null ? "（尚未运行/无 app 目录）" : channels.summary()}',
    );
    if (channels != null && channels.failures.isNotEmpty) {
      b.writeln('通道失败：${channels.failures.join('；')}');
    }
    return b.toString().trimRight();
  }
}
