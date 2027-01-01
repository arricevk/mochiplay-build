/// Domestic cloud-drive drivers (v0.9; UC / 哔哩哔哩 / 光鸭 v0.22).
///
/// Browsing/streaming talk to each drive's public web API with a
/// refresh_token / Cookie / token credential. Login itself is
/// phone-first (see cloud_sms.dart): Aliyun SMS direct, 123 password
/// direct, the rest via the official login page in a native WebView,
/// with token/Cookie paste kept as an advanced fallback. No developer
/// keys are embedded. Credentials live only in local storage and are
/// excluded from config export by default.
///
/// 哔哩哔哩 is not a drive: its "folders" are 收藏夹 / 历史记录 and its
/// files are videos resolved to a playurl direct link at play time.
///
/// 一号盘 / 盘链 / 挂载直链 / 蜗牛4K (v0.23) are spider-source account
/// slots, not drives: there is no browsing API we can honestly wire,
/// so the user pastes a Cookie, it is stored with the same Keystore
/// encryption as every other credential, and it is injected only
/// into requests that conservatively match that slot (see
/// [SpiderSlotCredentials]) — matching site requests and loopback
/// spider/go proxy play URLs. Nothing else ever sees it.
library;

import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import 'error_log.dart';
import 'pan123_self.dart';
import 'user_source_http.dart' show sharedStrictClient;
import 'pan139_self.dart';
import 'xunlei_self.dart';

enum CloudKind {
  aliyun,
  quark,
  pan115,
  tianyi,
  baidu,
  pan123,
  mobile139,
  xunlei,
  uc,
  bilibili,
  guangya,
  // Spider-source account slots (v0.23): paste-Cookie only, no
  // browsing; see SpiderSlotCredentials.
  yihaopan,
  panlian,
  guazai,
  woniu4k,
}

extension CloudKindInfo on CloudKind {
  String get label => switch (this) {
    CloudKind.aliyun => '阿里云盘',
    CloudKind.quark => '夸克网盘',
    CloudKind.pan115 => '115 网盘',
    CloudKind.tianyi => '天翼云盘',
    CloudKind.baidu => '百度网盘',
    CloudKind.pan123 => '123 云盘',
    CloudKind.mobile139 => '移动云盘',
    CloudKind.xunlei => '迅雷云盘',
    CloudKind.uc => 'UC 网盘',
    CloudKind.bilibili => '哔哩哔哩',
    CloudKind.guangya => '光鸭云盘',
    CloudKind.yihaopan => '一号盘',
    CloudKind.panlian => '盘链',
    CloudKind.guazai => '挂载直链',
    CloudKind.woniu4k => '蜗牛4K',
  };

  /// True for the paste-Cookie spider-source slots (no drive
  /// browsing API; the Cookie only feeds matching spider sources).
  bool get isSpiderSlot => switch (this) {
    CloudKind.yihaopan ||
    CloudKind.panlian ||
    CloudKind.guazai ||
    CloudKind.woniu4k => true,
    _ => false,
  };

  /// What the user pastes in the advanced fallback.
  String get credentialLabel => switch (this) {
    CloudKind.aliyun => 'refresh_token',
    CloudKind.pan123 => '账号（手机号/邮箱）',
    CloudKind.xunlei => 'Cookie / token JSON',
    CloudKind.guangya => 'Cookie / token JSON',
    _ => 'Cookie',
  };

  bool get needsPassword => this == CloudKind.pan123;

  /// Advanced-fallback paste instructions.
  String get loginHint => switch (this) {
    CloudKind.aliyun =>
      '在电脑浏览器登录 aliyundrive.com 后，按 F12 打开控制台，'
          '执行 JSON.parse(localStorage.getItem("token")).refresh_token '
          '复制结果粘贴到这里。扫码登录需官方开放平台应用，暂用 token 方式。',
    CloudKind.quark =>
      '在电脑浏览器登录 pan.quark.cn 后，按 F12 → 网络，'
          '任意请求里复制完整的 Cookie 粘贴到这里。',
    CloudKind.pan115 =>
      '在电脑浏览器登录 115.com 后，按 F12 → 网络，'
          '复制完整 Cookie（需含 UID/CID/SEID）粘贴到这里。',
    CloudKind.tianyi =>
      '在电脑浏览器登录 cloud.189.cn 后，按 F12 → 网络，'
          '复制完整 Cookie 粘贴到这里。',
    CloudKind.baidu =>
      '百度官方开放平台需开发者 app key，本应用不内置；'
          '请粘贴登录 pan.baidu.com 后的完整 Cookie（需含 BDUSS 与 STOKEN）。'
          '原画直链受百度限速策略影响。',
    CloudKind.pan123 =>
      '输入 123 云盘账号与密码，应用直接调用其登录接口换取 token（只存本机）；'
          '也可粘贴 OAuth 授权得到的 access_token（JSON 或裸 token）。',
    CloudKind.mobile139 =>
      '推荐用上方官方登录页。手动粘贴时贴登录 yun.139.com 后的完整 '
          'Cookie（必须含 authorization=Basic… 一段），或只贴 '
          'authorization 的值（Basic 后面的 pc:… 部分也可以）。'
          '邮箱 Cookie（Os_SSo_Sid/RMKEY）会随完整 Cookie 一并保留，'
          '但单独只有邮箱 Cookie 时仍需走上方官方登录页换取 authorization。',
    CloudKind.xunlei =>
      '推荐用上方官方登录页。在电脑浏览器登录 pan.xunlei.com 后，'
          '按 F12 → 网络，复制任意 api-pan 请求的完整 Cookie 与 '
          'Authorization 请求头一起粘贴；或粘贴含 access_token / '
          'refresh_token / captcha_token / device_id 的 JSON。'
          '只有 sessionid 的 Cookie 无法调用云盘接口。',
    CloudKind.uc =>
      '在电脑浏览器登录 drive.uc.cn 后，按 F12 → 网络，'
          '任意 file/sort 请求里复制完整的 Cookie 粘贴到这里。',
    CloudKind.bilibili =>
      '在电脑浏览器登录 bilibili.com 后，按 F12 → 网络，'
          '复制完整 Cookie（需含 SESSDATA）粘贴到这里。'
          '哔哩哔哩不是网盘：登录后可浏览收藏夹/历史记录、搜索视频并播放。',
    CloudKind.guangya =>
      '实验性：推荐用上方手机号 + 短信验证码登录。手动粘贴时可贴含 '
          'access_token / refresh_token / client_id 的 JSON，或单独的 '
          'access_token；只有 Cookie 时光鸭接口可能不认，会给出可读错误。',
    CloudKind.yihaopan =>
      '蜘蛛源取流账户槽位：没有可浏览的网盘接口。在电脑浏览器登录一号盘后，'
          '按 F12 → 网络，复制完整 Cookie 粘贴到这里保存。'
          '之后站点名/线路名含「一号盘」的蜘蛛源取流时会自动带上；'
          '保存时不联网验证，Cookie 是否有效以实际播放为准。',
    CloudKind.panlian =>
      '蜘蛛源取流账户槽位：没有可浏览的网盘接口。在电脑浏览器登录盘链后，'
          '按 F12 → 网络，复制完整 Cookie 粘贴到这里保存。'
          '之后站点名/线路名含「盘链」的蜘蛛源取流时会自动带上；'
          '保存时不联网验证，Cookie 是否有效以实际播放为准。',
    CloudKind.guazai =>
      '蜘蛛源取流账户槽位：没有可浏览的网盘接口。把挂载直链服务登录后的'
          '完整 Cookie 粘贴到这里保存（浏览器 F12 → 网络里复制）。'
          '之后站点名/线路名含「挂载」的蜘蛛源取流时会自动带上；'
          '保存时不联网验证，Cookie 是否有效以实际播放为准。',
    CloudKind.woniu4k =>
      '蜘蛛源取流账户槽位：没有可浏览的网盘接口。在电脑浏览器登录蜗牛4K后，'
          '按 F12 → 网络，复制完整 Cookie 粘贴到这里保存。'
          '之后站点名/线路名含「蜗牛」的蜘蛛源取流时会自动带上；'
          '保存时不联网验证，Cookie 是否有效以实际播放为准。',
  };
}

class CloudAccount {
  const CloudAccount({
    required this.kind,
    required this.credential,
    this.password = '',
    this.displayName = '',
    this.extra = const {},
  });

  final CloudKind kind;

  /// refresh_token / cookie / username, depending on [kind].
  final String credential;
  final String password;
  final String displayName;

  /// Cached session bits (access token, drive id, …), local only.
  final Map<String, String> extra;

  String get id => kind.name;
  String get title =>
      displayName.isEmpty ? kind.label : '${kind.label} · $displayName';

  CloudAccount copyWith({
    String? credential,
    String? password,
    String? displayName,
    Map<String, String>? extra,
  }) => CloudAccount(
    kind: kind,
    credential: credential ?? this.credential,
    password: password ?? this.password,
    displayName: displayName ?? this.displayName,
    extra: extra ?? this.extra,
  );

  Map<String, dynamic> toJson({bool includeCredential = false}) => {
    'kind': kind.name,
    if (includeCredential) 'credential': credential,
    if (includeCredential && password.isNotEmpty) 'password': password,
    'displayName': displayName,
    if (includeCredential) 'extra': extra,
  };

  factory CloudAccount.fromJson(Map<String, dynamic> j) => CloudAccount(
    kind: CloudKind.values.firstWhere(
      (k) => k.name == j['kind'],
      orElse: () => CloudKind.aliyun,
    ),
    credential: j['credential']?.toString() ?? '',
    password: j['password']?.toString() ?? '',
    displayName: j['displayName']?.toString() ?? '',
    extra: j['extra'] is Map
        ? (j['extra'] as Map).map(
            (k, v) => MapEntry(k.toString(), v.toString()),
          )
        : const {},
  );
}

class CloudFile {
  const CloudFile({
    required this.id,
    required this.name,
    required this.isDirectory,
    this.size = 0,
    this.path = '',
    this.pickCode = '',
  });

  final String id;
  final String name;
  final bool isDirectory;
  final int size;

  /// Full path when the drive addresses files by path (Baidu).
  final String path;
  final String pickCode;

  static const _videoExts = [
    '.mp4',
    '.mkv',
    '.avi',
    '.mov',
    '.flv',
    '.wmv',
    '.ts',
    '.m2ts',
    '.webm',
    '.rmvb',
    '.mpg',
    '.mpeg',
    '.m4v',
    '.3gp',
    '.iso',
  ];
  static const _subExts = ['.srt', '.ass', '.ssa', '.vtt'];

  bool get isVideo => _videoExts.any((e) => name.toLowerCase().endsWith(e));
  bool get isSubtitle => _subExts.any((e) => name.toLowerCase().endsWith(e));

  String get sizeLabel {
    if (size <= 0) return '';
    if (size < 1024 * 1024) return '${(size / 1024).toStringAsFixed(0)} KB';
    if (size < 1024 * 1024 * 1024) {
      return '${(size / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(size / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }
}

class CloudStream {
  const CloudStream(this.url, [this.headers = const {}]);
  final String url;
  final Map<String, String> headers;
}

const _ua =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/124.0 Safari/537.36';

/// Quark desktop-client identity (MisaTV quark_native.dart).
const quarkUa =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 '
    'Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch';

/// UC PC identity (MisaTV uc_native.dart).
const ucUa =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/126.0.6478.61 Safari/537.36';

/// Drop cookie segments whose name contains '\$' (historical
/// merge bug left keys like '\$1__puus' that block rotation).
String sanitizeCookieSegments(String cookie) => cookie
    .split(';')
    .map((seg) => seg.trim())
    .where((seg) {
      final eq = seg.indexOf('=');
      return eq > 0 && !seg.substring(0, eq).contains(r'$');
    })
    .join('; ');

/// Merge a Set-Cookie response header into a cookie string:
/// same-name segments are replaced, new ones appended.
String mergeSetCookieHeader(String base, String setCookieHeader) {
  var out = sanitizeCookieSegments(base);
  // Split combined header on commas that start a new cookie.
  final lines = setCookieHeader.split(RegExp(r',(?=[^;,]+=)'));
  for (final line in lines) {
    final pair = line.split(';').first.trim();
    final eq = pair.indexOf('=');
    if (eq <= 0) continue;
    final key = pair.substring(0, eq).trim();
    final value = pair.substring(eq + 1).trim();
    if (key.isEmpty || key.contains(r'$')) continue;
    final parts = out
        .split(';')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    var replaced = false;
    for (var i = 0; i < parts.length; i++) {
      final e = parts[i].indexOf('=');
      if (e > 0 && parts[i].substring(0, e).trim() == key) {
        parts[i] = '$key=$value';
        replaced = true;
      }
    }
    if (!replaced) parts.add('$key=$value');
    out = parts.join('; ');
  }
  return out;
}

/// Second-hop URL from a 200+JSON redirector body
/// (`{data:{redirect_url}}` / `{redirect_url}` / DownloadUrl
/// spellings). '' when absent or not JSON. Pure for tests.
String redirectUrlFromJsonBody(String body) {
  try {
    final decoded = jsonDecode(body);
    if (decoded is! Map) return '';
    final data = decoded['data'] is Map ? decoded['data'] as Map : decoded;
    for (final key in const [
      'redirect_url',
      'redirectUrl',
      'RedirectUrl',
      'DownloadUrl',
      'DownloadURL',
      'downloadUrl',
      'url',
    ]) {
      final v = data[key]?.toString().trim() ?? '';
      if (v.startsWith('http')) return v;
    }
  } catch (_) {}
  return '';
}

/// One driver instance per account. [login] verifies the credential
/// and returns an updated account (fresh tokens cached in extra).
abstract class CloudDriver {
  // Default: the shared strict pool (网络/内存复查) — a fresh
  // http.Client() per driver repaid DNS+TCP+TLS on every
  // browse/resolve because each CloudDriver.of() built a new
  // pool and nothing ever closed/reused it.
  CloudDriver(this.account, [http.Client? client])
    : _client = client ?? sharedStrictClient;

  CloudAccount account;
  final http.Client _client;

  Future<CloudAccount> login();
  Future<List<CloudFile>> list(String parentId);
  Future<List<CloudFile>> search(String keyword);
  Future<CloudStream> streamUrl(CloudFile file);

  /// Resolve a share link to a playable direct stream using the
  /// logged-in account (share token -> list -> transfer/save ->
  /// download URL), the host-side equivalent of what catvod pan
  /// spiders do inside playerContent. Drivers without a wired
  /// share flow throw a readable unsupported error.
  Future<CloudStream> resolveShare(
    String shareId,
    String code, {
    String fileId = '',
    String fileName = '',
  }) async {
    throw Exception('${account.kind.label}分享解析尚未接通');
  }

  String get rootId => 'root';

  /// Per-driver request identity. MisaTV drive/*_native.dart:
  /// quark must present the desktop-client UA or /file/download
  /// answers 23018 and /member 401 with the same cookie.
  String get userAgent => _ua;
  Map<String, String> get extraHeaders => const {};

  Future<http.Response> req(
    String method,
    Uri uri, {
    Map<String, String>? headers,
    Object? body,
  }) async {
    final h = {'User-Agent': userAgent, ...extraHeaders, ...?headers};
    final r = switch (method) {
      'POST' =>
        await _client
            .post(uri, headers: h, body: body)
            .timeout(const Duration(seconds: 20)),
      _ =>
        await _client.get(uri, headers: h).timeout(const Duration(seconds: 20)),
    };
    // Absorb rotated session cookies (__puus etc.): MisaTV
    // quark_session_io mergeSetCookies — without this the host
    // keeps replaying the stale login-time segment.
    final setCookie = r.headers['set-cookie'] ?? '';
    // v0.28.32: JSON credentials （迅雷/光鸭/阿里 token JSON,
    // credential starts with '{') must never go through cookie
    // merging — the JSON contains '=' inside values, so the
    // merge shredded it into pseudo-cookie segments and the
    // next parse found no access_token （登录已失效）.
    if (setCookie.isNotEmpty &&
        account.credential.contains('=') &&
        !account.credential.trimLeft().startsWith('{')) {
      var merged = mergeSetCookieHeader(account.credential, setCookie);
      // 139: a Set-Cookie merge must not drop/mangle the
      // authorization segment (the only segment the drive API
      // accepts). A rotated-but-usable segment is kept; a lost
      // or unusable one is restored from before the merge.
      if (account.kind == CloudKind.mobile139 &&
          mobile139Authorization(merged).isEmpty &&
          mobile139Authorization(account.credential).isNotEmpty) {
        merged = normalizeMobile139Credential(
          '$merged; authorization=Basic%20'
          '${mobile139Authorization(account.credential)}',
        );
      }
      if (merged.isNotEmpty && merged != account.credential) {
        account = account.copyWith(credential: merged);
      }
    }
    return r;
  }

  Map<String, dynamic> jsonOf(http.Response r, String what) {
    if (r.statusCode >= 400) {
      // v0.28.28: an HTTP error is not proof the credential died.
      // 400/404/5xx are interface errors (wrong host/path/params,
      // server fault) — saying 凭据过期 sent the user re-logging
      // in for a bug on our side （天翼 400 / 123 404 screenshots).
      // Only 401 reads as an auth rejection here; drivers with a
      // business-code channel refine further themselves.
      var detail = '';
      try {
        final decoded = jsonDecode(
          utf8.decode(r.bodyBytes, allowMalformed: true),
        );
        if (decoded is Map) {
          detail =
              (decoded['message'] ??
                      decoded['msg'] ??
                      decoded['error_description'] ??
                      decoded['res_message'] ??
                      decoded['error'] ??
                      '')
                  .toString()
                  .trim();
        }
      } catch (_) {}
      final suffix = detail.isEmpty ? '' : '（$detail）';
      if (r.statusCode == 401) {
        throw Exception('$what失败：HTTP 401，登录凭据可能已过期，请重新登录$suffix');
      }
      throw Exception(
        '$what失败：HTTP ${r.statusCode}，接口返回错误'
        '（非凭据过期判定，可能是接口地址/参数变化或服务端异常），'
        '请稍后重试；反复出现请截图反馈$suffix',
      );
    }
    final decoded = jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true));
    if (decoded is! Map) throw Exception('$what失败：返回格式异常');
    return decoded.cast<String, dynamic>();
  }

  Map<String, String> get cookieHeaders => {'Cookie': account.credential};

  /// Follow redirect hops manually (bounded) and return the final
  /// URL. Some drives (123) hand back a redirector URL whose 302
  /// Location is the real CDN link; players that do not follow
  /// redirects on the stream URL then fail on the redirector.
  /// A Range: bytes=0-0 GET is used and the body is cancelled
  /// immediately, so a direct 200 does not download the file.
  /// Any failure returns the last URL seen unchanged (legacy
  /// callers); [resolveRedirectChecked] surfaces the status.
  Future<String> resolveRedirect(
    String url, {
    Map<String, String> headers = const {},
    int maxHops = 3,
  }) async => (await resolveRedirectChecked(
    url,
    headers: headers,
    maxHops: maxHops,
  )).url;

  /// Checked variant (v0.28.32): also follows a 200+JSON second
  /// hop (`{data:{redirect_url:…}}`, the 123 redirector shape
  /// when it answers JSON instead of a 302), and reports the
  /// final HTTP status / error so callers can throw a
  /// diagnosable message instead of handing the player a dead
  /// redirector URL. Host only in [error] — never the query
  /// (signed links carry tokens there).
  Future<({String url, int status, String error, int hops})>
  resolveRedirectChecked(
    String url, {
    Map<String, String> headers = const {},
    int maxHops = 3,
  }) async {
    var current = url;
    var status = 0;
    for (var hop = 0; hop <= maxHops; hop++) {
      final uri = Uri.tryParse(current);
      if (uri == null || !uri.hasScheme) {
        return (url: current, status: status, error: '直链格式异常', hops: hop);
      }
      try {
        final request = http.Request('GET', uri)
          ..followRedirects = false
          ..headers.addAll({
            'User-Agent': userAgent,
            ...extraHeaders,
            ...headers,
            if (!headers.containsKey('Range')) 'Range': 'bytes=0-0',
          });
        final streamed = await _client
            .send(request)
            .timeout(const Duration(seconds: 15));
        status = streamed.statusCode;
        final location = streamed.headers['location'] ?? '';
        if (status >= 300 && status < 400 && location.isNotEmpty) {
          final sub = streamed.stream.listen(null);
          await sub.cancel();
          current = uri.resolve(location).toString();
          continue;
        }
        if (status >= 200 && status < 300) {
          // 200+JSON redirector: read a bounded body and look
          // for the second hop; a video 200 is left untouched.
          final contentType = streamed.headers['content-type'] ?? '';
          if (contentType.contains('json') && hop < maxHops) {
            final bytes = <int>[];
            await for (final chunk in streamed.stream.timeout(
              const Duration(seconds: 10),
            )) {
              bytes.addAll(chunk);
              if (bytes.length > 65536) break;
            }
            final next = redirectUrlFromJsonBody(
              utf8.decode(bytes, allowMalformed: true),
            );
            if (next.isNotEmpty && next != current) {
              current = uri.resolve(next).toString();
              continue;
            }
            return (
              url: current,
              status: status,
              error: '直链接口返回 JSON 但无 redirect_url（host=${uri.host}）',
              hops: hop,
            );
          }
          final sub = streamed.stream.listen(null);
          await sub.cancel();
          return (url: current, status: status, error: '', hops: hop);
        }
        final sub = streamed.stream.listen(null);
        await sub.cancel();
        return (
          url: current,
          status: status,
          error: '直链探测 HTTP $status（host=${uri.host}）',
          hops: hop,
        );
      } catch (e) {
        return (
          url: current,
          status: status,
          error: '直链探测失败（host=${uri.host}）：$e',
          hops: hop,
        );
      }
    }
    return (
      url: current,
      status: status,
      error: '直链跳转次数过多（host=${Uri.tryParse(current)?.host ?? ''}）',
      hops: maxHops,
    );
  }

  static CloudDriver of(CloudAccount account, [http.Client? client]) =>
      switch (account.kind) {
        CloudKind.aliyun => AliyunDriver(account, client),
        CloudKind.quark => QuarkDriver(account, client),
        CloudKind.pan115 => Pan115Driver(account, client),
        CloudKind.tianyi => TianyiDriver(account, client),
        CloudKind.baidu => BaiduDriver(account, client),
        CloudKind.pan123 => Pan123Driver(account, client),
        CloudKind.mobile139 => Mobile139Driver(account, client),
        CloudKind.xunlei => XunleiDriver(account, client),
        CloudKind.uc => UcDriver(account, client),
        CloudKind.bilibili => BilibiliDriver(account, client),
        CloudKind.guangya => GuangyaDriver(account, client),
        CloudKind.yihaopan ||
        CloudKind.panlian ||
        CloudKind.guazai ||
        CloudKind.woniu4k => SpiderSlotDriver(account, client),
      };
}

// ---------------------------------------------------------------- 阿里
class AliyunDriver extends CloudDriver {
  AliyunDriver(super.account, [super.client]);

  String get _access => account.extra['accessToken'] ?? '';
  String get _driveId => account.extra['driveId'] ?? '';

  @override
  Future<CloudAccount> login() async {
    final r = await req(
      'POST',
      Uri.parse('https://auth.aliyundrive.com/v2/account/token'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'grant_type': 'refresh_token',
        'refresh_token': account.credential.trim(),
      }),
    );
    final j = jsonOf(r, '阿里云盘登录');
    final access = j['access_token']?.toString() ?? '';
    if (access.isEmpty) {
      throw Exception('阿里云盘登录失败：${j['message'] ?? 'refresh_token 无效'}');
    }
    // refresh_token rotates on every exchange; an empty/missing
    // rotated value must never overwrite the stored one, or the
    // next launch has no credential at all (v0.28.27).
    final rotated = j['refresh_token']?.toString().trim() ?? '';
    final nick = j['nick_name']?.toString().trim() ?? '';
    account = account.copyWith(
      credential: rotated.isNotEmpty ? rotated : account.credential,
      displayName: nick.isNotEmpty ? nick : account.displayName,
      extra: {...account.extra, 'accessToken': access},
    );
    final info = await req(
      'POST',
      Uri.parse('https://api.aliyundrive.com/adrive/v1.0/user/getDriveInfo'),
      headers: _auth,
      body: '{}',
    );
    final ij = jsonOf(info, '获取云盘信息');
    final driveId = (ij['default_drive_id'] ?? ij['resource_drive_id'] ?? '')
        .toString();
    account = account.copyWith(extra: {...account.extra, 'driveId': driveId});
    return account;
  }

  Map<String, String> get _auth => {
    'Authorization': 'Bearer $_access',
    'Content-Type': 'application/json',
  };

  Future<void> _ensure() async {
    if (_access.isEmpty || _driveId.isEmpty) await login();
  }

  /// Authed Aliyun call. The cached access_token expires (~2h)
  /// while extra keeps replaying it, so a 401/403 (or an
  /// AccessTokenExpired business code) refreshes via login()
  /// once and retries — login() also rotates refresh_token into
  /// [account], which PanResolveResult carries back for
  /// persistence (v0.28.27).
  Future<Map<String, dynamic>> _api(
    String url,
    Object? body,
    String what, {
    String shareToken = '',
  }) async {
    await _ensure();
    for (var attempt = 0; attempt < 2; attempt++) {
      final r = await req(
        'POST',
        Uri.parse(url),
        headers: {
          ..._auth,
          if (shareToken.isNotEmpty) 'x-share-token': shareToken,
        },
        body: body,
      );
      final expired =
          r.statusCode == 401 ||
          r.statusCode == 403 ||
          (r.statusCode < 400 &&
              (r.body.contains('AccessTokenExpired') ||
                  r.body.contains('TokenExpired') ||
                  r.body.contains('access_token expired')));
      if (expired && attempt == 0) {
        await login();
        continue;
      }
      return jsonOf(r, what);
    }
    throw Exception('$what失败：access_token 刷新后仍被拒绝，请重新登录阿里云盘');
  }

  @override
  Future<List<CloudFile>> list(String parentId) async {
    await _ensure();
    final files = <CloudFile>[];
    var marker = '';
    for (var page = 0; page < 10; page++) {
      final j = await _api(
        'https://api.aliyundrive.com/adrive/v3/file/list',
        jsonEncode({
          'drive_id': _driveId,
          'parent_file_id': parentId,
          'limit': 200,
          'order_by': 'name',
          'order_direction': 'ASC',
          if (marker.isNotEmpty) 'marker': marker,
        }),
        '读取目录',
      );
      for (final e in (j['items'] as List? ?? const [])) {
        if (e is! Map) continue;
        files.add(
          CloudFile(
            id: e['file_id'].toString(),
            name: e['name'].toString(),
            isDirectory: e['type'] == 'folder',
            size: (e['size'] as num?)?.toInt() ?? 0,
          ),
        );
      }
      marker = j['next_marker']?.toString() ?? '';
      if (marker.isEmpty) break;
    }
    return files;
  }

  @override
  Future<List<CloudFile>> search(String keyword) async {
    final j = await _api(
      'https://api.aliyundrive.com/adrive/v3/file/search',
      jsonEncode({
        'drive_id': _driveId,
        'query': 'name match "$keyword"',
        'limit': 100,
      }),
      '搜索',
    );
    return [
      for (final e in (j['items'] as List? ?? const []))
        if (e is Map)
          CloudFile(
            id: e['file_id'].toString(),
            name: e['name'].toString(),
            isDirectory: e['type'] == 'folder',
            size: (e['size'] as num?)?.toInt() ?? 0,
          ),
    ];
  }

  @override
  Future<CloudStream> streamUrl(CloudFile file) async {
    final j = await _api(
      'https://api.aliyundrive.com/v2/file/get_download_url',
      jsonEncode({'drive_id': _driveId, 'file_id': file.id}),
      '获取播放地址',
    );
    final url = j['url']?.toString() ?? '';
    if (url.isEmpty) throw Exception('获取播放地址失败：${j['message'] ?? ''}');
    return CloudStream(url, {
      'User-Agent': _ua,
      'Referer': 'https://www.aliyundrive.com/',
    });
  }

  @override
  Future<CloudStream> resolveShare(
    String shareId,
    String code, {
    String fileId = '',
    String fileName = '',
  }) async {
    await _ensure();
    // Share token (anonymous endpoint, code may be empty).
    final tr = await req(
      'POST',
      Uri.parse('https://api.aliyundrive.com/v2/share_link/get_share_token'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'share_id': shareId, 'share_pwd': code}),
    );
    final tj = jsonOf(tr, '阿里云盘分享解析');
    final shareToken = tj['share_token']?.toString() ?? '';
    if (shareToken.isEmpty) {
      throw Exception('阿里云盘分享解析失败：${tj['message'] ?? '分享不存在或提取码错误'}');
    }
    // Walk the share (bounded) for the largest video file.
    CloudFile? best;
    final queue = <String>['root'];
    var visited = 0;
    while (queue.isNotEmpty && visited < 20) {
      final parent = queue.removeAt(0);
      visited++;
      final j = await _api(
        'https://api.aliyundrive.com/adrive/v3/file/list_by_share',
        jsonEncode({
          'share_id': shareId,
          'parent_file_id': parent,
          'limit': 100,
          'order_by': 'name',
          'order_direction': 'ASC',
        }),
        '阿里云盘分享解析',
        shareToken: shareToken,
      );
      for (final e in (j['items'] as List? ?? const [])) {
        if (e is! Map) continue;
        final f = CloudFile(
          id: e['file_id'].toString(),
          name: e['name'].toString(),
          isDirectory: e['type'] == 'folder',
          size: (e['size'] as num?)?.toInt() ?? 0,
        );
        if (f.isDirectory) {
          queue.add(f.id);
        } else if (f.isVideo && (best == null || f.size > best.size)) {
          best = f;
        }
      }
    }
    if (best == null) throw Exception('阿里云盘分享里没有可播放的视频文件');
    // Direct share download first (no transfer needed).
    try {
      final dj = await _api(
        'https://api.aliyundrive.com/v2/file/get_share_link_download_url',
        jsonEncode({
          'file_id': best.id,
          'share_id': shareId,
          'expire_sec': 600,
        }),
        '阿里云盘分享解析',
        shareToken: shareToken,
      );
      final durl = dj['download_url']?.toString() ?? '';
      if (durl.isNotEmpty) {
        return CloudStream(durl, {
          'User-Agent': _ua,
          'Referer': 'https://www.aliyundrive.com/',
        });
      }
    } catch (_) {
      // fall through to transfer
    }
    // Transfer into own drive, then take the direct link.
    final cj = await _api(
      'https://api.aliyundrive.com/adrive/v2/file/copy',
      jsonEncode({
        'file_id': best.id,
        'share_id': shareId,
        'auto_rename': true,
        'to_drive_id': _driveId,
        'to_parent_file_id': 'root',
      }),
      '阿里云盘转存',
    );
    final savedId = cj['file_id']?.toString() ?? '';
    if (savedId.isEmpty) {
      throw Exception('阿里云盘转存失败：${cj['message'] ?? '未知错误'}');
    }
    return streamUrl(
      CloudFile(id: savedId, name: best.name, isDirectory: false),
    );
  }
}

// ---------------------------------------------------------------- 夸克
class QuarkDriver extends CloudDriver {
  QuarkDriver(super.account, [super.client]);

  static const _base = 'https://drive-pc.quark.cn/1/clouddrive';
  static const _q = 'pr=ucpro&fr=pc';

  @override
  String get userAgent => quarkUa;

  @override
  Map<String, String> get extraHeaders => const {
    'Referer': 'https://pan.quark.cn/',
    'Origin': 'https://pan.quark.cn',
    'Accept': 'application/json, text/plain, */*',
  };

  @override
  String get rootId => '0';

  @override
  Future<CloudAccount> login() async {
    // /member is the authoritative login probe (MisaTV
    // quark_session_io.refreshQuarkSession): code 0 = logged in,
    // 31001/401 = guest. It also rotates __puus via Set-Cookie,
    // absorbed by req().
    final r = await req(
      'GET',
      Uri.parse(
        '$_base/member?$_q&uc_param_str=&fetch_subscribe=true'
        '&_ch=home&fetch_identity=true',
      ),
      headers: cookieHeaders,
    );
    final j = jsonOf(r, '夸克网盘登录');
    if (j['code'] != 0) {
      throw Exception('夸克网盘登录失败：Cookie 无效或已过期（code ${j['code']}）');
    }
    final data = j['data'];
    final nick = data is Map
        ? (data['nickname'] ?? data['nick_name'])?.toString() ?? ''
        : '';
    account = account.copyWith(displayName: nick);
    return account;
  }

  CloudFile _file(Map e) => CloudFile(
    id: e['fid'].toString(),
    name: e['file_name'].toString(),
    isDirectory: e['dir'] == true || e['file_type'] == 0,
    size: (e['size'] as num?)?.toInt() ?? 0,
  );

  @override
  Future<List<CloudFile>> list(String parentId) async {
    final files = <CloudFile>[];
    for (var page = 1; page <= 10; page++) {
      final r = await req(
        'GET',
        Uri.parse(
          '$_base/file/sort?$_q&pdir_fid=$parentId&_page=$page&_size=100'
          '&_sort=file_type:asc,updated_at:desc',
        ),
        headers: cookieHeaders,
      );
      final j = jsonOf(r, '读取目录');
      final list = (j['data'] as Map?)?['list'] as List? ?? const [];
      files.addAll(list.whereType<Map>().map(_file));
      if (list.length < 100) break;
    }
    return files;
  }

  @override
  Future<List<CloudFile>> search(String keyword) async {
    final r = await req(
      'GET',
      Uri.parse(
        '$_base/file/search?$_q&q=${Uri.encodeQueryComponent(keyword)}'
        '&_page=1&_size=100',
      ),
      headers: cookieHeaders,
    );
    final j = jsonOf(r, '搜索');
    final list = (j['data'] as Map?)?['list'] as List? ?? const [];
    return list.whereType<Map>().map(_file).toList();
  }

  @override
  Future<CloudStream> streamUrl(CloudFile file) async {
    final r = await req(
      'POST',
      Uri.parse('$_base/file/download?$_q'),
      headers: {...cookieHeaders, 'Content-Type': 'application/json'},
      body: jsonEncode({
        'fids': [file.id],
      }),
    );
    final j = jsonOf(r, '获取播放地址');
    final data = j['data'] as List? ?? const [];
    final url = data.isNotEmpty && data.first is Map
        ? (data.first as Map)['download_url']?.toString() ?? ''
        : '';
    if (url.isEmpty) throw Exception('获取播放地址失败：${j['message'] ?? ''}');
    return CloudStream(url, {
      'User-Agent': quarkUa,
      'Cookie': account.credential,
      'Referer': 'https://pan.quark.cn/',
    });
  }

  @override
  Future<CloudStream> resolveShare(
    String shareId,
    String code, {
    String fileId = '',
    String fileName = '',
  }) async {
    // Share token.
    final tr = await req(
      'POST',
      Uri.parse('$_base/share/sharepage/token?$_q'),
      headers: {...cookieHeaders, 'Content-Type': 'application/json'},
      body: jsonEncode({'pwd_id': shareId, 'passcode': code}),
    );
    final tj = jsonOf(tr, '夸克分享解析');
    final stoken = (tj['data'] as Map?)?['stoken']?.toString() ?? '';
    if (stoken.isEmpty) {
      throw Exception('夸克分享解析失败：${tj['message'] ?? '分享不存在或提取码错误'}');
    }
    // Walk the share (bounded) for the largest video + its token.
    ({CloudFile file, String token, String parent})? best;
    final queue = <String>['0'];
    var visited = 0;
    while (queue.isNotEmpty && visited < 20) {
      final parent = queue.removeAt(0);
      visited++;
      final r = await req(
        'GET',
        Uri.parse(
          '$_base/share/sharepage/detail?$_q&pwd_id=$shareId'
          '&stoken=${Uri.encodeQueryComponent(stoken)}'
          '&pdir_fid=$parent&force=0&_page=1&_size=100'
          '&_sort=file_type:asc,file_name:asc',
        ),
        headers: cookieHeaders,
      );
      final j = jsonOf(r, '夸克分享解析');
      final list = (j['data'] as Map?)?['list'] as List? ?? const [];
      for (final e in list.whereType<Map>()) {
        final f = _file(e);
        if (f.isDirectory) {
          queue.add(f.id);
        } else if (f.isVideo && (best == null || f.size > best.file.size)) {
          best = (
            file: f,
            token: e['share_fid_token']?.toString() ?? '',
            parent: parent,
          );
        }
      }
    }
    if (best == null) throw Exception('夸克分享里没有可播放的视频文件');
    // Direct share download first (small files), transfer as fallback
    // for the 23018 size limit.
    try {
      final dr = await req(
        'POST',
        Uri.parse('$_base/file/download?$_q&entry=ft'),
        headers: {...cookieHeaders, 'Content-Type': 'application/json'},
        body: jsonEncode({
          'fids': [best.file.id],
          'fid_token_list': [best.token],
          'pwd_id': shareId,
          'stoken': stoken,
        }),
      );
      final dj = jsonOf(dr, '夸克分享解析');
      final data = dj['data'] as List? ?? const [];
      final durl = data.isNotEmpty && data.first is Map
          ? (data.first as Map)['download_url']?.toString() ?? ''
          : '';
      if (durl.isNotEmpty) {
        return CloudStream(durl, {
          'User-Agent': _ua,
          'Cookie': account.credential,
          'Referer': 'https://pan.quark.cn/',
        });
      }
    } catch (_) {
      // fall through to transfer
    }
    // Save (transfer) into own drive root.
    final sr = await req(
      'POST',
      Uri.parse('$_base/share/sharepage/save?$_q'),
      headers: {...cookieHeaders, 'Content-Type': 'application/json'},
      body: jsonEncode({
        'fid_list': [best.file.id],
        'fid_token_list': [best.token],
        'to_pdir_fid': '0',
        'pwd_id': shareId,
        'stoken': stoken,
        'pdir_fid': best.parent,
        'scene': 'link',
      }),
    );
    final sj = jsonOf(sr, '夸克转存');
    final taskId = (sj['data'] as Map?)?['task_id']?.toString() ?? '';
    if (taskId.isEmpty) {
      throw Exception('夸克转存失败：${sj['message'] ?? '未知错误'}');
    }
    // Poll the save task for the saved fid.
    String savedId = '';
    for (var i = 0; i < 15 && savedId.isEmpty; i++) {
      final r = await req(
        'GET',
        Uri.parse('$_base/task?$_q&task_id=$taskId&retry_index=$i'),
        headers: cookieHeaders,
      );
      final j = jsonOf(r, '夸克转存');
      final data = j['data'] as Map? ?? const {};
      final saveAs = data['save_as'] as Map? ?? const {};
      final fids = saveAs['save_as_top_fids'] as List? ?? const [];
      if (fids.isNotEmpty) savedId = fids.first.toString();
      if (savedId.isEmpty && data['status'] == 3) {
        throw Exception('夸克转存失败：${j['message'] ?? '任务失败'}');
      }
      if (savedId.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 800));
      }
    }
    if (savedId.isEmpty) throw Exception('夸克转存超时，请稍后到网盘页查看');
    return streamUrl(
      CloudFile(id: savedId, name: best.file.name, isDirectory: false),
    );
  }
}

// ---------------------------------------------------------------- 115
class Pan115Driver extends CloudDriver {
  Pan115Driver(super.account, [super.client]);

  @override
  Map<String, String> get extraHeaders => const {'Referer': 'https://115.com/'};

  @override
  String get rootId => '0';

  @override
  Future<CloudAccount> login() async {
    final r = await req(
      'GET',
      Uri.parse('https://webapi.115.com/files?cid=0&limit=1&offset=0'),
      headers: cookieHeaders,
    );
    final j = jsonOf(r, '115 登录');
    if (j['state'] != true) throw Exception('115 登录失败：Cookie 无效或已过期');
    return account;
  }

  CloudFile _file(Map e) => CloudFile(
    id: (e['cid'] ?? e['fid'] ?? '').toString(),
    name: (e['n'] ?? '').toString(),
    isDirectory: e['cid'] != null && e['fid'] == null,
    size: int.tryParse(e['s']?.toString() ?? '') ?? 0,
    pickCode: (e['pc'] ?? '').toString(),
  );

  @override
  Future<List<CloudFile>> list(String parentId) async {
    final files = <CloudFile>[];
    for (var offset = 0; offset < 1000; offset += 200) {
      final r = await req(
        'GET',
        Uri.parse(
          'https://webapi.115.com/files?cid=$parentId&limit=200&offset=$offset'
          '&show_dir=1&format=json',
        ),
        headers: cookieHeaders,
      );
      final j = jsonOf(r, '读取目录');
      final data = j['data'] as List? ?? const [];
      files.addAll(data.whereType<Map>().map(_file));
      if (data.length < 200) break;
    }
    return files;
  }

  @override
  Future<List<CloudFile>> search(String keyword) async {
    final r = await req(
      'GET',
      Uri.parse(
        'https://webapi.115.com/files/search?search_value='
        '${Uri.encodeQueryComponent(keyword)}&limit=100&offset=0&format=json',
      ),
      headers: cookieHeaders,
    );
    final j = jsonOf(r, '搜索');
    final data = j['data'] as List? ?? const [];
    return data.whereType<Map>().map(_file).toList();
  }

  @override
  Future<CloudStream> streamUrl(CloudFile file) async {
    if (file.pickCode.isEmpty) throw Exception('该文件缺少 pickcode，无法取流');
    // 115's own video endpoint returns an HLS transcode; the file
    // download endpoint returns the original. Prefer original.
    final r = await req(
      'GET',
      Uri.parse(
        'https://webapi.115.com/files/download?pickcode=${file.pickCode}',
      ),
      headers: cookieHeaders,
    );
    final j = jsonOf(r, '获取播放地址');
    final url = (j['file_url'] ?? j['url'] ?? '').toString();
    if (url.isNotEmpty) {
      return CloudStream(url, {
        'User-Agent': _ua,
        'Cookie': account.credential,
      });
    }
    final v = await req(
      'GET',
      Uri.parse('https://webapi.115.com/files/video?pickcode=${file.pickCode}'),
      headers: cookieHeaders,
    );
    final vj = jsonOf(v, '获取播放地址');
    final vurl = (vj['video_url'] ?? '').toString();
    if (vurl.isEmpty) throw Exception('获取播放地址失败，115 可能要求验证');
    return CloudStream(vurl, {'User-Agent': _ua, 'Cookie': account.credential});
  }

  @override
  Future<CloudStream> resolveShare(
    String shareId,
    String code, {
    String fileId = '',
    String fileName = '',
  }) async {
    // Anonymous snap listing; folders recurse by cid.
    CloudFile? best;
    final queue = <String>['0'];
    var visited = 0;
    while (queue.isNotEmpty && visited < 20) {
      final cid = queue.removeAt(0);
      visited++;
      final r = await req(
        'GET',
        Uri.parse(
          'https://webapi.115.com/share/snap?share_code=$shareId'
          '&receive_code=${Uri.encodeQueryComponent(code)}'
          '&cid=$cid&offset=0&limit=100',
        ),
        headers: cookieHeaders,
      );
      final j = jsonOf(r, '115 分享解析');
      final data = j['data'] as Map? ?? const {};
      final list = data['list'] as List? ?? const [];
      for (final e in list.whereType<Map>()) {
        final isDir = e['fid'] == null && e['cid'] != null;
        final f = CloudFile(
          id: (e['fid'] ?? e['cid'] ?? '').toString(),
          name: (e['n'] ?? e['file_name'] ?? '').toString(),
          isDirectory: isDir,
          size: int.tryParse(e['s']?.toString() ?? '') ?? 0,
          pickCode: (e['pc'] ?? e['pick_code'] ?? '').toString(),
        );
        if (f.isDirectory) {
          queue.add(f.id);
        } else if (f.isVideo && (best == null || f.size > best.size)) {
          best = f;
        }
      }
    }
    if (best == null) {
      throw Exception('115 分享里没有可播放的视频文件（或提取码错误）');
    }
    // Shared pickcode sometimes downloads directly with login cookie.
    if (best.pickCode.isNotEmpty) {
      try {
        return await streamUrl(best);
      } catch (_) {
        // fall through to transfer
      }
    }
    // Transfer (receive) into own drive root, then find it by name.
    final rr = await req(
      'POST',
      Uri.parse('https://webapi.115.com/share/receive'),
      headers: {
        ...cookieHeaders,
        'Content-Type': 'application/x-www-form-urlencoded',
      },
      body:
          'share_code=$shareId&receive_code=${Uri.encodeQueryComponent(code)}'
          '&file_id=${best.id}&cid=0',
    );
    final rj = jsonOf(rr, '115 转存');
    if (rj['state'] != true) {
      throw Exception('115 转存失败：${rj['error'] ?? rj['message'] ?? '未知错误'}');
    }
    final found = await search(best.name);
    for (final f in found) {
      if (!f.isDirectory && f.name == best.name && f.pickCode.isNotEmpty) {
        return streamUrl(f);
      }
    }
    throw Exception('115 已转存但未找到文件，请到网盘页播放');
  }
}

// ---------------------------------------------------------------- 天翼
class TianyiDriver extends CloudDriver {
  TianyiDriver(super.account, [super.client]);

  @override
  String get rootId => '-11';

  /// Portal list/search/download headers (v0.28.28): listFiles
  /// answered HTTP 400 to a bare Cookie request; the web file page
  /// also sends the session key (COOKIE_LOGIN_USER value) as a
  /// SessionKey header and itself as Referer. Share calls keep
  /// their own Referer via [_shareHeaders].
  Map<String, String> get _h => {
    ...cookieHeaders,
    'Accept': 'application/json;charset=UTF-8',
    'Referer': 'https://cloud.189.cn/web/main/file/folder/-11',
    if (_sessionKey.isNotEmpty) 'SessionKey': _sessionKey,
  };

  @override
  Future<CloudAccount> login() async {
    await list(rootId);
    return account;
  }

  CloudFile _file(Map e, bool dir) => CloudFile(
    id: e['id'].toString(),
    name: e['name'].toString(),
    isDirectory: dir,
    size: (e['size'] as num?)?.toInt() ?? 0,
  );

  @override
  Future<List<CloudFile>> list(String parentId) async {
    final files = <CloudFile>[];
    for (var page = 1; page <= 10; page++) {
      final r = await req(
        'GET',
        Uri.parse(
          'https://cloud.189.cn/api/portal/listFiles.action'
          '?fileId=$parentId&pageNum=$page&pageSize=100'
          '&mediaType=0&iconOption=5&orderBy=filename&descending=false',
        ),
        headers: _h,
      );
      final j = jsonOf(r, '天翼云盘读取目录');
      final ao = j['fileListAO'] as Map?;
      if (ao == null) {
        // v0.28.28: no fileListAO is not automatically an expired
        // cookie — surface the business code/message, and only
        // call it 登录失效 when the payload actually says so.
        final resCode = j['res_code']?.toString() ?? '';
        final msg = (j['res_message'] ?? j['errorMsg'] ?? j['message'] ?? '')
            .toString()
            .trim();
        final authLike =
            msg.contains('登录') ||
            msg.contains('过期') ||
            msg.toLowerCase().contains('session') ||
            resCode == 'InvalidSessionKey';
        throw Exception(
          authLike
              ? '天翼云盘登录失效：${msg.isEmpty ? 'Cookie 已过期' : msg}，请重新登录'
              : '天翼云盘读取目录失败'
                    '${resCode.isEmpty ? '' : '（res_code $resCode）'}：'
                    '${msg.isEmpty ? '接口未返回文件列表' : msg}'
                    '（接口返回异常，非凭据过期判定）',
        );
      }
      final folders = ao['folderList'] as List? ?? const [];
      final fileList = ao['fileList'] as List? ?? const [];
      files.addAll(folders.whereType<Map>().map((e) => _file(e, true)));
      files.addAll(fileList.whereType<Map>().map((e) => _file(e, false)));
      if (folders.length + fileList.length < 100) break;
    }
    return files;
  }

  @override
  Future<List<CloudFile>> search(String keyword) async {
    final r = await req(
      'GET',
      Uri.parse(
        'https://cloud.189.cn/api/portal/searchFiles.action'
        '?filename=${Uri.encodeQueryComponent(keyword)}&pageNum=1&pageSize=100'
        '&mediaType=0&iconOption=5',
      ),
      headers: _h,
    );
    final j = jsonOf(r, '搜索');
    final ao = j['fileListAO'] as Map?;
    if (ao == null) return const [];
    return [
      ...(ao['folderList'] as List? ?? const []).whereType<Map>().map(
        (e) => _file(e, true),
      ),
      ...(ao['fileList'] as List? ?? const []).whereType<Map>().map(
        (e) => _file(e, false),
      ),
    ];
  }

  @override
  Future<CloudStream> streamUrl(CloudFile file) async {
    final r = await req(
      'GET',
      Uri.parse(
        'https://cloud.189.cn/api/portal/getFileDownloadUrl.action'
        '?fileId=${file.id}&dt=3&flag=1',
      ),
      headers: _h,
    );
    final j = jsonOf(r, '获取播放地址');
    final url = (j['fileDownloadUrl'] ?? '').toString();
    if (url.isEmpty) throw Exception('获取播放地址失败：${j['res_message'] ?? ''}');
    return CloudStream(url, {'User-Agent': _ua, 'Cookie': account.credential});
  }

  /// sessionKey for the open/share APIs: the COOKIE_LOGIN_USER
  /// segment value (web login stores the session key there).
  /// Sent as a header alongside the cookie; absent = cookie only.
  String get _sessionKey {
    for (final part in account.credential.split(';')) {
      final eq = part.indexOf('=');
      if (eq > 0 && part.substring(0, eq).trim() == 'COOKIE_LOGIN_USER') {
        var v = part.substring(eq + 1).trim();
        try {
          v = Uri.decodeComponent(v);
        } catch (_) {}
        return v;
      }
    }
    return '';
  }

  Map<String, String> _shareHeaders(String shareCode) => {
    ..._h,
    'Referer': 'https://cloud.189.cn/web/share?code=$shareCode',
    if (_sessionKey.isNotEmpty) 'SessionKey': _sessionKey,
  };

  Map<String, dynamic> _shareJson(http.Response r, String what) {
    final j = jsonOf(r, what);
    final resCode = j['res_code']?.toString() ?? '';
    if (resCode.isNotEmpty && resCode != '0') {
      throw Exception(
        '$what失败（res_code $resCode）：'
        '${j['res_message'] ?? j['errorMsg'] ?? '分享不存在、提取码错误或登录已失效'}',
      );
    }
    return j;
  }

  /// Host share resolution (v0.28.27), the catvod Pan189 flow:
  /// getShareInfoByCodeV2 (share code -> shareId/root file) ->
  /// listShareDir walk for the largest video ->
  /// getNewVlcVideoPlayUrl, with getFileDownloadUrl as fallback.
  /// [shareId] here is the share code from the link
  /// (/web/share?code=<code> or /t/<code>); [code] is the
  /// extraction/access code.
  @override
  Future<CloudStream> resolveShare(
    String shareId,
    String code, {
    String fileId = '',
    String fileName = '',
  }) async {
    final shareCode = shareId.trim();
    final accessCode = code.trim();
    final noCache = DateTime.now().millisecondsSinceEpoch;
    final infoR = await req(
      'GET',
      Uri.parse(
        'https://cloud.189.cn/api/open/share/getShareInfoByCodeV2.action'
        '?key=${Uri.encodeQueryComponent(shareCode)}'
        '&shareDirFileId=&shareId=&shareMode=3'
        '&accessCode=${Uri.encodeQueryComponent(accessCode)}'
        '&noCache=$noCache',
      ),
      headers: _shareHeaders(shareCode),
    );
    final info = _shareJson(infoR, '天翼云盘分享解析');
    final numericShareId = (info['shareId'] ?? info['share_id'] ?? '')
        .toString();
    if (numericShareId.isEmpty) {
      throw Exception(
        '天翼云盘分享解析失败：${info['res_message'] ?? '未返回 shareId，分享不存在或提取码错误'}',
      );
    }
    final rootFileId = (info['fileId'] ?? info['file_id'] ?? '').toString();
    final rootName = (info['fileName'] ?? info['file_name'] ?? '').toString();
    final rootIsFolder =
        info['isFolder'] == true ||
        info['isFolder']?.toString() == '1' ||
        info['fileType']?.toString() == 'folder';
    CloudFile? best;
    if (!rootIsFolder && rootFileId.isNotEmpty) {
      final f = CloudFile(
        id: rootFileId,
        name: rootName,
        isDirectory: false,
        size:
            (info['fileSize'] as num?)?.toInt() ??
            int.tryParse(info['fileSize']?.toString() ?? '') ??
            0,
      );
      if (f.isVideo || rootName.isEmpty) best = f;
    }
    if (best == null) {
      final queue = <String>[rootFileId];
      var visited = 0;
      while (queue.isNotEmpty && visited < 20) {
        final parent = queue.removeAt(0);
        visited++;
        final r = await req(
          'GET',
          Uri.parse(
            'https://cloud.189.cn/api/open/share/listShareDir.action'
            '?shareId=$numericShareId&fileId=$parent&shareMode=3'
            '&accessCode=${Uri.encodeQueryComponent(accessCode)}'
            '&orderBy=filename&descending=false'
            '&pageNum=1&pageSize=100&noCache=$noCache',
          ),
          headers: _shareHeaders(shareCode),
        );
        final j = _shareJson(r, '天翼云盘分享解析');
        final ao = j['fileListAO'] as Map?;
        if (ao == null) {
          throw Exception('天翼云盘分享解析失败：未返回文件列表，登录可能已失效，请重新登录天翼云盘');
        }
        for (final e
            in (ao['folderList'] as List? ?? const []).whereType<Map>()) {
          queue.add(e['id'].toString());
        }
        for (final e
            in (ao['fileList'] as List? ?? const []).whereType<Map>()) {
          final f = _file(e, false);
          if (f.isVideo && (best == null || f.size > best.size)) best = f;
        }
      }
    }
    if (best == null) throw Exception('天翼云盘分享里没有可播放的视频文件');
    // VLC play URL first (original-quality stream), download URL
    // as fallback.
    try {
      final r = await req(
        'GET',
        Uri.parse(
          'https://cloud.189.cn/api/open/file/getNewVlcVideoPlayUrl.action'
          '?fileId=${best.id}&shareId=$numericShareId&shareMode=3'
          '&dt=1&type=4&noCache=$noCache',
        ),
        headers: _shareHeaders(shareCode),
      );
      final j = _shareJson(r, '天翼云盘分享解析');
      String urlOf(Object? v) =>
          v is Map ? (v['url'] ?? '').toString() : (v ?? '').toString();
      final url = [
        urlOf(j['normal']),
        urlOf(j['high']),
        urlOf(j['low']),
        urlOf(j['url']),
        urlOf(j['playUrl']),
      ].firstWhere((u) => u.startsWith('http'), orElse: () => '');
      if (url.isNotEmpty) {
        return CloudStream(url, {
          'User-Agent': _ua,
          'Cookie': account.credential,
          'Referer': 'https://cloud.189.cn/',
        });
      }
    } catch (_) {
      // fall through to the download URL
    }
    final r = await req(
      'GET',
      Uri.parse(
        'https://cloud.189.cn/api/portal/getFileDownloadUrl.action'
        '?fileId=${best.id}&shareId=$numericShareId&dt=3&flag=1',
      ),
      headers: _shareHeaders(shareCode),
    );
    final j = _shareJson(r, '天翼云盘分享解析');
    final url = (j['fileDownloadUrl'] ?? '').toString();
    if (url.isEmpty) {
      throw Exception('天翼云盘分享解析失败：${j['res_message'] ?? '未返回播放地址，登录可能已失效'}');
    }
    return CloudStream(url, {
      'User-Agent': _ua,
      'Cookie': account.credential,
      'Referer': 'https://cloud.189.cn/',
    });
  }
}

// ---------------------------------------------------------------- 百度
class BaiduDriver extends CloudDriver {
  BaiduDriver(super.account, [super.client]);

  @override
  Map<String, String> get extraHeaders => const {
    'Referer': 'https://pan.baidu.com/',
    'Accept': 'application/json, text/plain, */*',
  };

  @override
  String get rootId => '/';

  @override
  Future<CloudAccount> login() async {
    await list(rootId);
    return account;
  }

  CloudFile _file(Map e) => CloudFile(
    id: e['fs_id'].toString(),
    name: e['server_filename'].toString(),
    isDirectory: e['isdir'] == 1,
    size: (e['size'] as num?)?.toInt() ?? 0,
    path: e['path']?.toString() ?? '',
  );

  @override
  Future<List<CloudFile>> list(String parentId) async {
    final r = await req(
      'GET',
      Uri.parse(
        'https://pan.baidu.com/api/list?dir=${Uri.encodeQueryComponent(parentId)}'
        '&num=500&order=name&desc=0&showempty=0&web=1&page=1',
      ),
      headers: cookieHeaders,
    );
    final j = jsonOf(r, '百度网盘读取目录');
    if (j['errno'] != 0) {
      throw Exception('百度网盘登录失效（errno ${j['errno']}），请退出后重新登录');
    }
    return (j['list'] as List? ?? const [])
        .whereType<Map>()
        .map(_file)
        .toList();
  }

  @override
  Future<List<CloudFile>> search(String keyword) async {
    final r = await req(
      'GET',
      Uri.parse(
        'https://pan.baidu.com/api/search?key=${Uri.encodeQueryComponent(keyword)}'
        '&recursion=1&num=100&page=1&order=time&desc=1&showempty=0&web=1',
      ),
      headers: cookieHeaders,
    );
    final j = jsonOf(r, '搜索');
    if (j['errno'] != 0) throw Exception('搜索失败（errno ${j['errno']}）');
    return (j['list'] as List? ?? const [])
        .whereType<Map>()
        .map(_file)
        .toList();
  }

  @override
  Future<CloudStream> streamUrl(CloudFile file) async {
    // PCS download route with the login cookie. Baidu throttles
    // non-member direct links; the URL itself is the original file.
    final url =
        'https://pcs.baidu.com/rest/2.0/pcs/file?method=download'
        '&app_id=250528&path=${Uri.encodeQueryComponent(file.path)}';
    return CloudStream(url, {
      'User-Agent': 'netdisk;7.0.0;PC;PC-Windows;10.0.19045',
      'Cookie': account.credential,
    });
  }

  @override
  Future<CloudStream> resolveShare(
    String shareId,
    String code, {
    String fileId = '',
    String fileName = '',
  }) async {
    // surl in /s/1xxxx form; verify wants it without the leading 1.
    final surl = shareId.startsWith('1') ? shareId.substring(1) : shareId;
    var cookie = account.credential;
    String sekey = '';
    if (code.isNotEmpty) {
      // verify needs the t token from the share/init page; a
      // fabricated t always answers errno 105 (MisaTV
      // baidu_native._openBaiduShare).
      var t = '';
      try {
        final ir = await req(
          'GET',
          Uri.parse('https://pan.baidu.com/share/init?surl=$surl'),
          headers: cookieHeaders,
        );
        final html = String.fromCharCodes(ir.bodyBytes);
        t =
            RegExp(r'"t"\s*:\s*"?(\d+)"?').firstMatch(html)?.group(1) ??
            RegExp(r'locals\.set\(\x27servertime\x27,\s*(\d{13})')
                .firstMatch(html)
                ?.group(1) ??
            '';
      } catch (_) {}
      final vr = await req(
        'POST',
        Uri.parse(
          'https://pan.baidu.com/share/verify?surl=$surl'
          '${t.isEmpty ? '' : '&t=$t'}'
          '&channel=chunlei&web=1&app_id=250528&bdstoken=null'
          '&logid=&clienttype=0',
        ),
        headers: {
          ...cookieHeaders,
          'Content-Type': 'application/x-www-form-urlencoded',
          'Referer': 'https://pan.baidu.com/share/init?surl=$surl',
        },
        body: 'pwd=${Uri.encodeQueryComponent(code)}&vcode=&vcode_str=',
      );
      final vj = jsonOf(vr, '百度分享解析');
      if (vj['errno'] != 0) {
        throw Exception(
          vj['errno'] == -20
              ? '百度分享解析被风控要求验证码，请先在网页完成验证后重试'
              : '百度分享解析失败：提取码错误或分享已失效（errno ${vj['errno']}）',
        );
      }
      sekey = vj['randsk']?.toString() ?? '';
      final setCookie = vr.headers['set-cookie'] ?? '';
      final bdclnd = RegExp(r'BDCLND=([^;]+)').firstMatch(setCookie)?.group(1);
      if (bdclnd != null && bdclnd.isNotEmpty) {
        sekey = Uri.decodeComponent(bdclnd);
        cookie = '$cookie; BDCLND=$bdclnd';
      }
    }
    final headers = {'Cookie': cookie, 'Referer': 'https://pan.baidu.com/'};
    // List share root + subfolders (bounded), largest video wins.
    CloudFile? best;
    String shareNumericId = '';
    String uk = '';
    final queue = <String?>[null];
    var visited = 0;
    while (queue.isNotEmpty && visited < 20) {
      final dir = queue.removeAt(0);
      visited++;
      final r = await req(
        'GET',
        Uri.parse(
          'https://pan.baidu.com/share/list?shorturl=$shareId'
          '&page=1&num=100&root=${dir == null ? 1 : 0}&web=1'
          '&app_id=250528&channel=chunlei'
          '${dir == null ? '' : '&dir=${Uri.encodeQueryComponent(dir)}'}',
        ),
        headers: headers,
      );
      final j = jsonOf(r, '百度分享解析');
      if (j['errno'] != 0) {
        throw Exception('百度分享解析失败（errno ${j['errno']}）');
      }
      shareNumericId = j['share_id']?.toString() ?? shareNumericId;
      uk = j['uk']?.toString() ?? uk;
      for (final e in (j['list'] as List? ?? const []).whereType<Map>()) {
        final f = _file(e);
        if (f.isDirectory) {
          queue.add(f.path);
        } else if (f.isVideo && (best == null || f.size > best.size)) {
          best = f;
        }
      }
    }
    if (best == null) throw Exception('百度分享里没有可播放的视频文件');
    // Transfer into own drive, then PCS direct link by path.
    final br = await req(
      'GET',
      Uri.parse(
        'https://pan.baidu.com/api/gettemplatevariable'
        '?clienttype=0&app_id=250528&web=1&fields=%5B%22bdstoken%22%5D',
      ),
      headers: headers,
    );
    final bj = jsonOf(br, '百度转存');
    final bdstoken = (bj['result'] as Map?)?['bdstoken']?.toString() ?? '';
    final tr = await req(
      'POST',
      Uri.parse(
        'https://pan.baidu.com/share/transfer?shareid=$shareNumericId'
        '&from=$uk&bdstoken=$bdstoken&channel=chunlei&web=1&app_id=250528',
      ),
      headers: {
        ...headers,
        'Content-Type': 'application/x-www-form-urlencoded',
      },
      body:
          'fsidlist=${Uri.encodeQueryComponent(jsonEncode([int.tryParse(best.id) ?? best.id]))}'
          '&path=${Uri.encodeQueryComponent('/MochiPlayTemp')}'
          '&sekey=${Uri.encodeQueryComponent(sekey)}',
    );
    final tj = jsonOf(tr, '百度转存');
    if (tj['errno'] != 0 && tj['task_id'] == null) {
      throw Exception('百度转存失败（errno ${tj['errno']}）');
    }
    return streamUrl(
      CloudFile(
        id: best.id,
        name: best.name,
        isDirectory: false,
        path: '/MochiPlayTemp/${best.name}',
      ),
    );
  }
}

// ---------------------------------------------------------------- 123
/// CRC-32 (IEEE, reflected poly 0xEDB88320) as an unsigned value —
/// the checksum the 123 web client signs requests with.
int pan123Crc32(List<int> bytes) {
  var crc = 0xFFFFFFFF;
  for (final b in bytes) {
    crc ^= b & 0xFF;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

/// 123 request signing (v0.28.28, interface facts aligned with the
/// OpenList 123 driver `signPath`/`GetApi`, AGPL — re-implemented
/// here, see THIRD-PARTY-NOTICES.md): every API request carries a
/// query pair whose KEY is the time signature and whose value is
/// `timestamp-random-dataSign`, where
/// - timeSign = CRC32 of the CST (UTC+8) `yyyyMMddHHmm` digits each
///   mapped through a fixed letter table,
/// - dataSign = CRC32 of `timestamp|random|path|web|3|timeSign`.
/// Without it (and on the old www host) list answered HTTP 404.
/// [now]/[random] are injectable for tests; production uses the
/// wall clock and a fresh random per request (retries re-sign).
Uri pan123SignedUri(Uri uri, {DateTime? now, int? random}) {
  const table = 'adefghlmyijnopkqrstubcvwsz';
  final instant = (now ?? DateTime.now()).toUtc();
  final timestamp = instant.millisecondsSinceEpoch ~/ 1000;
  final cst = instant.add(const Duration(hours: 8));
  String two(int v) => v.toString().padLeft(2, '0');
  final stamp =
      '${cst.year.toString().padLeft(4, '0')}${two(cst.month)}'
      '${two(cst.day)}${two(cst.hour)}${two(cst.minute)}';
  final mapped = stamp.split('').map((d) => table[int.parse(d)]).join();
  final timeSign = pan123Crc32(mapped.codeUnits).toString();
  final rand = random ?? (Random().nextDouble() * 1e7).round();
  final data = '$timestamp|$rand|${uri.path}|web|3|$timeSign';
  final dataSign = pan123Crc32(data.codeUnits).toString();
  return uri.replace(
    queryParameters: {
      ...uri.queryParameters,
      timeSign: '$timestamp-$rand-$dataSign',
    },
  );
}

class Pan123Driver extends CloudDriver {
  Pan123Driver(super.account, [super.client]);

  String get _token => account.extra['token'] ?? '';

  @override
  String get rootId => '0';

  /// Web-client identity (v0.28.28): API host is yun.123pan.com
  /// (www answered 404), login host login.123pan.com; every
  /// request is signPath-signed via [pan123SignedUri].
  Map<String, String> get _h => {
    'Authorization': 'Bearer $_token',
    'platform': 'web',
    'app-version': '3',
    'Origin': 'https://yun.123pan.com',
    'Referer': 'https://yun.123pan.com/',
    'Content-Type': 'application/json',
  };

  Uri _signed(String url) => pan123SignedUri(Uri.parse(url));

  @override
  Future<CloudAccount> login() async {
    // OAuth2 token channel (v0.28.63): a pasted access_token
    // JSON / bare token from a third-party-mount authorization
    // is stored as the Bearer credential; no embedded client
    // secret is used or copied.
    final oauth = pan123OAuthTokens(account.credential);
    if (oauth != null && account.password.isEmpty) {
      account = account.copyWith(
        extra: {
          ...account.extra,
          'token': oauth.accessToken,
          if (oauth.refreshToken.isNotEmpty)
            'refreshToken': oauth.refreshToken,
          'authChannel': 'oauth',
        },
      );
    }
    if (_token.isNotEmpty && account.password.isEmpty) {
      // Verify a pasted/web token against user/info (v0.28.28),
      // not list: list conflated interface 404s with dead tokens.
      await _api(
        '123 云盘验证登录',
        () => req(
          'GET',
          _signed('https://yun.123pan.com/b/api/user/info'),
          headers: _h,
        ),
      );
      return account;
    }
    final user = account.credential.trim();
    final isEmail = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(user);
    final r = await req(
      'POST',
      _signed('https://login.123pan.com/api/user/sign_in'),
      headers: {
        'Content-Type': 'application/json',
        'platform': 'web',
        'app-version': '3',
        'Origin': 'https://yun.123pan.com',
        'Referer': 'https://yun.123pan.com/',
      },
      body: jsonEncode(
        isEmail
            ? {'mail': user, 'password': account.password, 'type': 2}
            : {
                'passport': user,
                'password': account.password,
                'remember': true,
              },
      ),
    );
    final j = jsonOf(r, '123 云盘登录');
    final token = (j['data'] as Map?)?['token']?.toString() ?? '';
    if (token.isEmpty) {
      final code = j['code']?.toString() ?? '';
      throw Exception(
        '123 云盘登录失败${code.isEmpty ? '' : '（code $code）'}：'
        '${j['message'] ?? '账号或密码错误'}',
      );
    }
    account = account.copyWith(extra: {...account.extra, 'token': token});
    // sign_in success already proves the credential; user/info is
    // a best-effort confirmation here so an interface hiccup on
    // that one endpoint cannot discard a fresh token (the UI also
    // saves before verifying, v0.28.28).
    try {
      await _api(
        '123 云盘验证登录',
        () => req(
          'GET',
          _signed('https://yun.123pan.com/b/api/user/info'),
          headers: _h,
        ),
      );
    } catch (_) {}
    return account;
  }

  Future<void> _ensure() async {
    // Guest share chain (v0.28.36): no credential at all means
    // the caller is trying the guest-readable share endpoints;
    // logging in with empty fields would only mask that.
    if (_token.isEmpty &&
        account.credential.trim().isEmpty &&
        account.password.isEmpty) {
      return;
    }
    if (_token.isEmpty) await login();
  }

  /// True when a 123 payload says the token is dead (business
  /// code 401 / token-expired message), as opposed to a share or
  /// file error that re-login cannot fix.
  static bool _tokenExpired(Map<String, dynamic> j, int status) {
    if (status == 401) return true;
    final code = j['code']?.toString() ?? '';
    final message = (j['message'] ?? '').toString().toLowerCase();
    return code == '401' ||
        // 5112 请登录后下载 (v0.28.32): download_info answers
        // this when the token is dead/guest — re-login fixes it,
        // so it must take the token-expired path, not a generic
        // business error.
        code == '5112' ||
        message.contains('请登录后下载') ||
        message.contains('登录后下载') ||
        message.contains('token') &&
            (message.contains('过期') ||
                message.contains('失效') ||
                message.contains('expired') ||
                message.contains('invalid')) ||
        message.contains('未登录') ||
        message.contains('请先登录') ||
        message.contains('登录已过期');
  }

  /// One authed 123 call with business-code passthrough and
  /// token-expired re-login (v0.28.27): code != 0 used to be
  /// swallowed as an empty list / missing direct link, hiding
  /// the real reason (提取码错误 / 风控 / token 过期). When the
  /// token is dead and a password is stored, sign in again once
  /// and retry; the fresh token lands in [account].extra and is
  /// carried back by PanResolveResult for persistence.
  /// v0.28.28: HTTP errors are decoded for their business
  /// code/message instead of being flattened by jsonOf, and
  /// 400/404 read as interface errors, not expired credentials.
  Future<Map<String, dynamic>> _api(
    String what,
    Future<http.Response> Function() call,
  ) async {
    await _ensure();
    for (var attempt = 0; attempt < 2; attempt++) {
      final r = await call();
      Map<String, dynamic> j = {};
      try {
        final decoded = jsonDecode(
          utf8.decode(r.bodyBytes, allowMalformed: true),
        );
        if (decoded is Map) j = decoded.cast<String, dynamic>();
      } catch (_) {}
      final code = j['code'];
      final okCode = code == 0 || code == '0';
      if (r.statusCode < 400 && okCode) return j;
      // v0.28.32: no code AND no data is not a success — it is
      // an empty/garbled body that used to parse as an empty
      // directory (user saw a blank drive, no error to report).
      if (r.statusCode < 400 && code == null && j['data'] == null) {
        throw Exception(
          '$what失败：123 接口返回异常（HTTP ${r.statusCode}，无 code/data 字段），'
          '请稍后重试；反复出现请到网盘自检页实测截图反馈',
        );
      }
      if (r.statusCode < 400 && code == null && j['data'] != null) {
        return j; // data-bearing payload without a code field
      }
      if (_tokenExpired(j, r.statusCode) &&
          attempt == 0 &&
          account.password.isNotEmpty) {
        await _relogin();
        continue;
      }
      final message = (j['message'] ?? '').toString().trim();
      if (_tokenExpired(j, r.statusCode)) {
        throw Exception(
          '$what失败：123 登录已过期，请重新登录'
          '${message.isEmpty ? '' : '（$message）'}',
        );
      }
      if (r.statusCode >= 400) {
        throw Exception(
          '$what失败：HTTP ${r.statusCode}，123 接口返回错误'
          '（非凭据过期判定，可能是接口地址/签名/参数变化），请稍后重试'
          '${message.isEmpty ? '' : '（$message）'}',
        );
      }
      throw Exception(
        '$what失败（code $code）：${message.isEmpty ? '123 接口返回异常' : message}',
      );
    }
    throw Exception('$what失败：token 重新登录后仍被拒绝，请重新登录 123 云盘');
  }

  Future<void> _relogin() async {
    account = account.copyWith(extra: {...account.extra, 'token': ''});
    await login();
  }

  CloudFile _file(Map e) {
    final entry = Pan123Entry.fromJson(e);
    return CloudFile(
      id: '${entry.fileId}',
      name: entry.name,
      isDirectory: entry.isDirectory,
      size: entry.size,
      // etag/s3keyFlag must round-trip into download_info
      // (v0.28.30); pickCode carries them through episode URLs.
      pickCode: entry.encodePick(),
    );
  }

  @override
  Future<List<CloudFile>> list(String parentId) async {
    final files = <CloudFile>[];
    for (var page = 1; page <= 10; page++) {
      final uri = Uri.parse('https://yun.123pan.com/b/api/file/list/new')
          .replace(
            queryParameters: pan123PersonalListQuery(
              parentFileId: parentId,
              page: page,
            ),
          );
      final j = await _api(
        '读取目录',
        () => req('GET', pan123SignedUri(uri), headers: _h),
      );
      final parsed = pan123ParsePage(j);
      files.addAll(
        parsed.entries.map(
          (e) => _file({
            'FileId': e.fileId,
            'FileName': e.name,
            'Size': e.size,
            'Type': e.type,
            'Etag': e.etag,
            'S3KeyFlag': e.s3keyFlag,
          }),
        ),
      );
      if (!parsed.hasMore) break;
    }
    return files;
  }

  @override
  Future<List<CloudFile>> search(String keyword) async {
    final j = await _api(
      '搜索',
      () => req(
        'GET',
        _signed(
          'https://yun.123pan.com/b/api/file/list/new?driveId=0&limit=100'
          '&next=0&orderBy=file_id&orderDirection=desc&parentFileId=0'
          '&trashed=false&SearchData=${Uri.encodeQueryComponent(keyword)}'
          '&OnlyLookAbnormalFile=0&event=homeListFile&operateType=4'
          '&inDirectSpace=false',
        ),
        headers: _h,
      ),
    );
    final list = (j['data'] as Map?)?['InfoList'] as List? ?? const [];
    return list.whereType<Map>().map(_file).toList();
  }

  /// Direct-link fields across 123 hosts: DownloadUrl may itself
  /// be a redirector, redirect_url (when present) is the last
  /// hop, and params= carries the real URL base64-encoded.
  String _directUrl(Map<String, dynamic> j) {
    final data = j['data'] as Map? ?? const {};
    var url =
        (data['redirect_url'] ??
                data['RedirectUrl'] ??
                data['redirectUrl'] ??
                data['DownloadUrl'] ??
                data['DownloadURL'] ??
                data['downloadUrl'] ??
                '')
            .toString();
    final params = Uri.tryParse(url)?.queryParameters['params'] ?? '';
    if (params.isNotEmpty) {
      try {
        final decoded = utf8.decode(base64Decode(base64.normalize(params)));
        if (decoded.startsWith('http')) url = decoded;
      } catch (_) {}
    }
    return url;
  }

  @override
  Future<CloudStream> streamUrl(CloudFile file) async {
    final j = await _api(
      '获取播放地址',
      () => req(
        'POST',
        _signed('https://yun.123pan.com/b/api/file/download_info'),
        headers: _h,
        body: jsonEncode(
          pan123DownloadInfoBody(
            Pan123Entry.decodePick(file.pickCode) ??
                Pan123Entry(
                  fileId: int.tryParse(file.id) ?? 0,
                  name: file.name,
                  size: file.size,
                  type: 0,
                ),
          ),
        ),
      ),
    );
    var url = _directUrl(j);
    if (url.isEmpty) {
      throw Exception(
        '获取播放地址失败：123 未返回直链'
        '${(j['message'] ?? '').toString().isEmpty ? '' : '（${j['message']}）'}',
      );
    }
    // Last hop: follow the redirector (302 or 200+JSON
    // redirect_url) to the CDN link; a dead hop is diagnosable
    // here instead of a player-side mystery failure.
    final checked = await resolveRedirectChecked(
      url,
      headers: {'Referer': 'https://yun.123pan.com/'},
    );
    // Hard-fail only when no redirect hop was followed (the
    // URL is still the redirector/API endpoint, unplayable).
    // After a hop, a Range-probe rejection must not block the
    // player — some CDNs refuse Range but serve full GETs.
    if (checked.error.isNotEmpty && checked.hops == 0) {
      throw Exception('获取播放地址失败：${checked.error}，请重新登录 123 云盘后重试');
    }
    url = checked.url;
    // Personal-drive CDN checks Referer (v0.28.32: only the
    // share path sent it, personal playback 403'd in-player).
    return CloudStream(url, {
      'User-Agent': _ua,
      'Referer': 'https://yun.123pan.com/',
    });
  }

  @override
  Future<CloudStream> resolveShare(
    String shareId,
    String code, {
    String fileId = '',
    String fileName = '',
  }) async {
    ({CloudFile file, String etag, String s3keyFlag})? best;
    // Episode matching (v0.28.36): a multi-episode share used to
    // always resolve to its largest video, so every 选集 tap
    // played the same file. Exact fileId wins, then exact /
    // contained fileName; largest-video is only the fallback
    // when the line carries neither.
    var bestMatched = false;
    final queue = <String>['0'];
    var visited = 0;
    while (queue.isNotEmpty && visited < 20 && !bestMatched) {
      final parent = queue.removeAt(0);
      visited++;
      // OpenList share shape (v0.28.30): parentFileId lowercase-p,
      // next stays 0, Page increments until Next == -1.
      for (var page = 1; page <= 10; page++) {
        final uri = Uri.parse('https://yun.123pan.com/b/api/share/get').replace(
          queryParameters: {
            ...pan123ShareListQuery(
              shareKey: shareId,
              sharePwd: code,
              parentFileId: parent,
              page: page,
            ),
            'event': 'homeListFile',
            'operateType': '1',
            'inDirectSpace': 'false',
          },
        );
        final j = await _api(
          '123 分享解析',
          () => req('GET', pan123SignedUri(uri), headers: _h),
        );
        final parsed = pan123ParsePage(j);
        for (final e in parsed.entries) {
          final f = _file({
            'FileId': e.fileId,
            'FileName': e.name,
            'Size': e.size,
            'Type': e.type,
            'Etag': e.etag,
            'S3KeyFlag': e.s3keyFlag,
          });
          if (f.isDirectory) {
            queue.add(f.id);
          } else if (fileId.isNotEmpty && f.id == fileId) {
            best = (file: f, etag: e.etag, s3keyFlag: e.s3keyFlag);
            bestMatched = true;
          } else if (!bestMatched &&
              fileName.isNotEmpty &&
              (f.name == fileName || f.name.contains(fileName))) {
            best = (file: f, etag: e.etag, s3keyFlag: e.s3keyFlag);
            bestMatched = true;
          } else if (f.isVideo &&
              !bestMatched &&
              (best == null || f.size > best.file.size)) {
            best = (file: f, etag: e.etag, s3keyFlag: e.s3keyFlag);
          }
        }
        if (!parsed.hasMore) break;
      }
    }
    if (best == null) {
      throw Exception('123 分享里没有可播放的视频文件（或提取码错误）');
    }
    final chosen = best;
    final j = await _api(
      '123 分享解析',
      () => req(
        'POST',
        _signed('https://yun.123pan.com/b/api/share/download/info'),
        headers: _h,
        body: jsonEncode({
          'shareKey': shareId,
          'SharePwd': code,
          'etag': chosen.etag,
          'fileId': int.tryParse(chosen.file.id) ?? chosen.file.id,
          's3keyFlag': chosen.s3keyFlag,
          'size': chosen.file.size,
        }),
      ),
    );
    var url = _directUrl(j);
    if (url.isEmpty) {
      throw Exception('123 分享解析失败：${j['message'] ?? '未返回直链'}');
    }
    final checked = await resolveRedirectChecked(
      url,
      headers: {'Referer': 'https://yun.123pan.com/'},
    );
    if (checked.error.isNotEmpty && checked.hops == 0) {
      throw Exception('123 分享解析失败：${checked.error}');
    }
    url = checked.url;
    return CloudStream(url, {
      'User-Agent': _ua,
      'Referer': 'https://yun.123pan.com/',
    });
  }
}

// ---------------------------------------------------------------- 移动
/// 移动云盘 (yun.139.com) credential shape.
///
/// The web login's usable credential is the `authorization` cookie
/// whose value is `Basic pc:<account>:<token>…` (often URL-encoded
/// as `Basic%20pc%3A…` in the Cookie header). The drive API takes
/// it as the `Authorization: Basic pc:…` request header; the old
/// orchestration endpoints additionally accept it inside the Cookie
/// header. Mail cookies (`Os_SSo_Sid` / `RMKEY` from mail.10086.cn)
/// only bootstrap a fresh login — on their own they authorize
/// nothing, and spider pan139 lines likewise read a bare cookie
/// string that must carry the `authorization` segment (synced to
/// `Wex_139_cookie` / `Wex_ydyun_cookie` by pan_config_sync).
///
/// v0.28.8: the driver previously verified a fresh official-page
/// login only against the legacy `queryContentList` endpoint with a
/// bare Cookie header and an empty account field. Accounts migrated
/// to the new personal cloud fail that check, so `_verifyAndSave`
/// threw and the just-completed login was never persisted — the
/// account page showed 未登录 and spiders reported 请先在配置中心
/// 登录移动云盘. Verification now uses the new personal-cloud list
/// API with the Authorization header, and only an explicit auth
/// rejection discards the credential (see [Mobile139Driver.login]).

/// The `pc:<account>:…` token inside a 139 credential, '' when the
/// credential carries no usable `authorization` segment. Accepts a
/// full Cookie string, an `Authorization:`/`Cookie:` header line, a
/// JSON object (`authorization` / `Authorization` / `cookie`), the
/// `Basic pc:…` value, or the bare `pc:…` token (paste fallback).
String mobile139Authorization(String credential) {
  var text = credential.trim();
  if (text.isEmpty) return '';
  if (text.startsWith('{')) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        for (final key in ['authorization', 'Authorization', 'cookie']) {
          final v = decoded[key]?.toString().trim() ?? '';
          if (v.isNotEmpty) {
            final found = mobile139Authorization(v);
            if (found.isNotEmpty) return found;
          }
        }
        return '';
      }
    } catch (_) {
      // Fall through to the text forms below.
    }
  }
  // Header lines pasted from DevTools.
  text = text
      .split(RegExp(r'[\r\n]+'))
      .map((line) {
        final m = RegExp(
          r'^(authorization|cookie)\s*:\s*',
          caseSensitive: false,
        ).firstMatch(line.trim());
        return m == null ? line.trim() : line.trim().substring(m.end);
      })
      .where((line) => line.isNotEmpty)
      .join('; ');
  // Cookie segments: name match is case-insensitive, value may be
  // URL-encoded (`Basic%20pc%3A…`).
  for (final part in text.split(';')) {
    final eq = part.indexOf('=');
    if (eq <= 0) continue;
    if (part.substring(0, eq).trim().toLowerCase() != 'authorization') {
      continue;
    }
    final token = _mobile139Token(part.substring(eq + 1));
    if (token.isNotEmpty) return token;
  }
  return _mobile139Token(text);
}

/// `Basic pc:…` / `pc:…` (possibly URL-encoded or quoted) -> `pc:…`.
String _mobile139Token(String raw) {
  var v = raw.trim();
  while (v.length >= 2 &&
      ((v.startsWith('"') && v.endsWith('"')) ||
          (v.startsWith("'") && v.endsWith("'")))) {
    v = v.substring(1, v.length - 1).trim();
  }
  try {
    v = Uri.decodeComponent(v);
  } catch (_) {
    // Keep the raw value; the pc: check below still applies.
  }
  if (v.toLowerCase().startsWith('basic ')) v = v.substring(6).trim();
  // v0.28.22: accept mobile: prefix and base64(pc:/mobile:...) form
  // (request-header shape, starts cGM6/bW9iaWxl) — previously a real
  // authorization in either shape was judged missing.
  if ((v.startsWith('pc:') || v.startsWith('mobile:')) && v.length > 7) {
    return v;
  }
  try {
    final decoded = utf8.decode(base64Decode(base64.normalize(v)));
    if ((decoded.startsWith('pc:') || decoded.startsWith('mobile:')) &&
        decoded.length > 7) {
      return decoded;
    }
  } catch (_) {}
  return '';
}

/// Canonical stored credential: the harvested cookie string verbatim
/// when it already carries an `authorization` segment (spiders parse
/// that exact shape), otherwise the cookie string with the segment
/// appended, or a lone `authorization=Basic%20…` segment for a bare
/// pasted token. Returns '' when no authorization token is present.
String normalizeMobile139Credential(String credential) {
  final token = mobile139Authorization(credential);
  if (token.isEmpty) return '';
  // Canonical single authorization segment (v0.28.27): only the
  // space is encoded, matching the web page's own cookie shape
  // (`authorization=Basic%20pc:<account>:…`) that spider pan139
  // parsers expect. A harvested value with %3A-encoded colons
  // (`Basic%20pc%3A…`) or duplicate authorization segments (host
  // harvests merged last-wins can repeat it) is rebuilt: colons
  // literal, exactly one authorization segment, other segments
  // kept first-occurrence. Returning the harvested string
  // verbatim used to sync the %3A/duplicate shape to spiders,
  // which then judged the cookie unconfigured.
  final segment = 'authorization=Basic%20$token';
  final text = credential.trim();
  final looksLikeCookie = text.contains('=') && !text.contains('\n');
  if (!looksLikeCookie) return segment;
  final seen = <String>{};
  final parts = <String>[];
  var placed = false;
  for (final part in text.split(';')) {
    final eq = part.indexOf('=');
    if (eq <= 0) continue;
    final name = part.substring(0, eq).trim();
    final value = part.substring(eq + 1).trim();
    if (name.isEmpty || value.isEmpty) continue;
    if (name.toLowerCase() == 'authorization') {
      if (!placed) {
        parts.add(segment);
        placed = true;
      }
      continue;
    }
    if (!seen.add(name)) continue;
    parts.add('$name=$value');
  }
  if (!placed) parts.add(segment);
  return parts.join('; ');
}

/// The single-segment form synced to spiders (v0.28.27): only
/// `authorization=Basic%20pc:…`, no mail/SSO segments. '' when
/// the credential carries no usable authorization.
String mobile139SyncCredential(String credential) {
  final token = mobile139Authorization(credential);
  return token.isEmpty ? '' : 'authorization=Basic%20$token';
}

/// Wex_139_cookie shape (v0.28.29): the bare `Basic pc:ACCOUNT:
/// TOKEN;` value — literal space, trailing semicolon, NO
/// `authorization=` prefix. MyPan/Wex spiders read this key as an
/// Authorization header value; the single-segment cookie form
/// synced before was judged 未登录/请去配置中心登录 even though
/// the app login was fine. '' when no authorization is present.
String mobile139WexCredential(String credential) {
  final token = mobile139Authorization(credential);
  return token.isEmpty ? '' : 'Basic $token;';
}

/// Wex_ydyun_cookie shape (v0.28.29): the COMPLETE cookie (every
/// harvested segment kept) with the authorization segment in
/// literal-space form `authorization=Basic pc:…` instead of the
/// `%20`-encoded form the web page sets. '' when no authorization
/// segment is present.
String mobile139FullCookieCredential(String credential) {
  final normalized = normalizeMobile139Credential(credential);
  if (normalized.isEmpty) return '';
  return normalized.replaceFirst(
    'authorization=Basic%20',
    'authorization=Basic ',
  );
}

/// Account (phone) embedded in the `pc:<account>:…` token, '' when
/// absent. Used for the legacy endpoints' commonAccountInfo, which
/// the old code always sent empty.
String mobile139AccountOf(String credential) {
  final parts = mobile139Authorization(credential).split(':');
  return parts.length >= 2 ? parts[1] : '';
}

class Mobile139Driver extends CloudDriver {
  Mobile139Driver(super.account, [super.client]);

  /// New personal cloud root id (legacy root was `root`).
  @override
  String get rootId => '/';

  String get _token => mobile139Authorization(account.credential);

  bool _looksLikeAuthRejection(Object e) {
    final s = e.toString().toLowerCase();
    return s.contains('http 401') ||
        s.contains('http 403') ||
        s.contains('unauthorized') ||
        s.contains('未登录') ||
        s.contains('请登录') ||
        s.contains('登录失效') ||
        s.contains('token失效') ||
        s.contains('token过期') ||
        s.contains('invalid token');
  }

  /// Authorization header form that last worked, cached in extra
  /// (OpenList sends base64(pc:...); the web cookie carries plain
  /// pc:... — try the cached form first, then the other).
  // v0.28.36 single-form: only the OpenList base64(pc:...)
  // Authorization form is sent. The dual-form trial doubled
  // every rejected call (personal + share), and a plain-pc
  // attempt against an endpoint that half-accepts it could
  // poison the cached-form choice for the next call. Guest
  // listing remains as the share fallback.
  List<Pan139AuthorizationForm> get _forms => const [
    Pan139AuthorizationForm.openListBase64,
  ];

  void _cacheForm(Pan139AuthorizationForm form) {
    if (account.extra['authForm'] != form.name) {
      account = account.copyWith(
        extra: {...account.extra, 'authForm': form.name},
      );
    }
  }

  /// Refresh the Authorization before it dies (v0.28.30,
  /// OpenList refreshToken): remaining <=15d exchanges for a new
  /// token and rewrites the stored credential, so one official
  /// login stays alive. Best-effort: failure keeps the old token.
  Future<void> _maybeRefresh() async {
    final auth = pan139ParseAuthorization(_token);
    if (auth == null) return;
    final decision = pan139RefreshDecision(auth);
    // Expired gate (v0.28.36): a token past its embedded expiry
    // cannot be refreshed (OpenList falls back to password
    // login); fail fast with re-login guidance instead of
    // burning the whole personal+legacy / share chain on
    // deterministic auth rejections.
    if (decision == Pan139RefreshDecision.expired) {
      throw Exception('移动云盘登录已过期（authorization 过期），请到网盘页重新登录移动云盘');
    }
    if (decision != Pan139RefreshDecision.refresh) return;
    try {
      final r = await req(
        'POST',
        Uri.parse(pan139RefreshUrl),
        headers: pan139RefreshHeaders,
        body: pan139RefreshRequestBody(auth),
      );
      final renewed = pan139ApplyRefresh(
        auth,
        pan139ParseRefreshResponse(utf8.decode(r.bodyBytes)),
      );
      if (renewed != null) {
        account = account.copyWith(
          credential: normalizeMobile139Credential(renewed.rawPc),
        );
      }
    } catch (_) {
      // Keep the existing token; the call below judges it.
    }
  }

  static const _fallbackPersonalHost =
      'https://personal-kd-njs.yun.139.com/hcy';

  /// Personal-cloud host from route policy (v0.28.32): only a
  /// host the route query actually confirmed is cached in
  /// extra. The kd-njs fallback is returned uncached — caching
  /// it (old behavior) pinned accounts whose real host differs
  /// to a wrong host forever, with no re-query ever.
  Future<({String host, bool confirmed})> _personalHost({
    bool forceRefresh = false,
  }) async {
    final cached = account.extra['routeHost'] ?? '';
    if (!forceRefresh && cached.isNotEmpty) {
      return (host: cached, confirmed: true);
    }
    try {
      final body = jsonEncode(
        pan139RouteRequestBody(mobile139AccountOf(account.credential)),
      );
      final r = await req(
        'POST',
        Uri.parse(pan139RouteUrl),
        headers: pan139LegacyHeaders(credential: _token, bodyJson: body),
        body: body,
      );
      final hosts = pan139ParseRouteHosts(
        jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true)),
      );
      if (hosts.hasPersonal) {
        account = account.copyWith(
          extra: {...account.extra, 'routeHost': hosts.personal},
        );
        return (host: hosts.personal, confirmed: true);
      }
    } catch (_) {
      // Fallback below, deliberately not persisted.
    }
    if (forceRefresh && cached.isNotEmpty) {
      // Route re-query failed: drop the stale cached host so a
      // later call re-queries instead of replaying it.
      account = account.copyWith(
        extra: {...account.extra}..remove('routeHost'),
      );
    }
    return (host: _fallbackPersonalHost, confirmed: false);
  }

  /// One signed personal-cloud call (calSign + channel headers).
  /// v0.28.32: Authorization-form retry is not gated on error
  /// wording — any business-code or 4xx rejection tries the
  /// other form (base64(pc:…) vs plain pc:…), because the
  /// server phrases a form rejection many ways and the old
  /// auth-keyword gate rethrew most of them. A cached route
  /// host that fails both forms is invalidated and re-queried
  /// once. Errors carry HTTP/code/message for both forms.
  Future<Map<String, dynamic>> _personalCall(
    String path,
    Map<String, Object?> bodyMap,
    String what,
  ) async {
    await _maybeRefresh();
    final body = jsonEncode(bodyMap);
    var route = await _personalHost();
    for (var hostAttempt = 0; hostAttempt < 2; hostAttempt++) {
      final errors = <String>[];
      var retryable = false;
      for (final form in _forms) {
        try {
          final r = await req(
            'POST',
            Uri.parse('${route.host}$path'),
            headers: {
              ...pan139PersonalHeaders(
                credential: _token,
                bodyJson: body,
                form: form,
              ),
              if (account.credential.contains('='))
                'Cookie': account.credential,
            },
            body: body,
          );
          Map<String, dynamic> j = {};
          try {
            final decoded = jsonDecode(
              utf8.decode(r.bodyBytes, allowMalformed: true),
            );
            if (decoded is Map) j = decoded.cast<String, dynamic>();
          } catch (_) {}
          final code = j['code']?.toString() ?? '';
          final ok =
              r.statusCode < 400 &&
              (code.isEmpty || code == '0' || j['success'] == true);
          if (ok) {
            _cacheForm(form);
            return j;
          }
          final message = (j['message'] ?? '').toString().trim();
          errors.add(
            '${form.name}: HTTP ${r.statusCode}'
            '${code.isEmpty ? '' : ' code $code'}'
            '${message.isEmpty ? '' : ' $message'}',
          );
          // Business-code / 4xx rejection: try the other form.
          // 5xx is a server fault a form swap cannot fix.
          if (r.statusCode >= 500 && code.isEmpty) {
            throw Exception('$what失败：${errors.last}（移动云盘服务端异常）');
          }
          retryable = true;
        } on Exception catch (e) {
          if (e.toString().contains('服务端异常')) rethrow;
          // Network/timeout: a form swap cannot fix it; surface
          // it now instead of doubling the wait.
          throw Exception('$what失败：移动云盘网络请求失败（${form.name}）：$e');
        }
      }
      if (retryable && route.confirmed && hostAttempt == 0) {
        // Cached host may be stale (account migrated): drop it,
        // re-query route, retry once on a different host.
        account = account.copyWith(
          extra: {...account.extra}..remove('routeHost'),
        );
        final fresh = await _personalHost(forceRefresh: true);
        if (fresh.host != route.host) {
          route = fresh;
          continue;
        }
      }
      throw Exception(
        '$what失败：移动云盘个人云接口拒绝（host=${Uri.tryParse(route.host)?.host ?? route.host}'
        '${route.confirmed ? '' : '，route未确认用兜底host'}）：'
        '${errors.join('；')}。请到网盘自检页一键实测确认原因',
      );
    }
    throw Exception('$what失败：移动云盘登录失效，请重新登录');
  }

  @override
  Future<CloudAccount> login() async {
    final normalized = normalizeMobile139Credential(account.credential);
    if (normalized.isEmpty) {
      throw Exception(
        '移动云盘登录未完成：没有取得 authorization 凭据。'
        '请在官方页面完成登录、看到文件列表后再点右上角「完成」；'
        '手动粘贴时需含 authorization 段',
      );
    }
    account = account.copyWith(credential: normalized);
    try {
      await _listPersonalNew(rootId);
    } catch (e) {
      if (_looksLikeAuthRejection(e)) {
        throw Exception('移动云盘登录失效：authorization 已过期或无效，请重新登录');
      }
      // Inconclusive check: keep the freshly issued credential.
    }
    return account;
  }

  Future<List<CloudFile>> _listPersonalNew(String parentId) async {
    final files = <CloudFile>[];
    var cursor = '';
    for (var page = 0; page < 10; page++) {
      final j = await _personalCall(
        pan139PersonalListPath,
        pan139PersonalListBody(
          parentFileId: parentId == 'root' ? '/' : parentId,
          pageCursor: cursor,
        ),
        '移动云盘读取目录',
      );
      final data = j['data'];
      if (data is! Map || data['items'] is! List) {
        throw Exception('移动云盘接口返回异常（code=${j['code']} ${j['message'] ?? ''}）');
      }
      for (final e in (data['items'] as List).whereType<Map>()) {
        files.add(
          CloudFile(
            id: (e['fileId'] ?? e['id'] ?? '').toString(),
            name: (e['name'] ?? '').toString(),
            isDirectory: e['type']?.toString() == 'folder',
            size: int.tryParse(e['size']?.toString() ?? '') ?? 0,
          ),
        );
      }
      cursor = data['nextPageCursor']?.toString() ?? '';
      if (cursor.isEmpty) break;
    }
    return files;
  }

  @override
  Future<List<CloudFile>> list(String parentId) async {
    Object? personalError;
    if (_token.isNotEmpty) {
      try {
        return await _listPersonalNew(parentId);
      } catch (e) {
        personalError = e;
      }
    } else {
      personalError = Exception('凭据缺 authorization 段');
    }
    try {
      return await _listLegacy(parentId == '/' ? 'root' : parentId);
    } catch (e) {
      // v0.28.32: the legacy fallback must not mask the
      // personal-cloud error — report both segments.
      throw Exception('移动云盘读取目录失败：个人云接口：$personalError；旧接口兜底：$e');
    }
  }

  Future<List<CloudFile>> _listLegacy(String parentId) async {
    final bodyMap = {
      'catalogID': parentId,
      'contentSortType': 0,
      'startNumber': 1,
      'endNumber': 200,
      'filterType': 0,
      'catalogSortType': 0,
      'contentType': 0,
      'commonAccountInfo': {
        'account': mobile139AccountOf(account.credential),
        'accountType': 1,
      },
    };
    final body = jsonEncode(bodyMap);
    final r = await req(
      'POST',
      Uri.parse(
        'https://yun.139.com/orchestration/personalCloud/catalog/v1.0/'
        'queryContentList',
      ),
      headers: {
        ...pan139LegacyHeaders(credential: _token, bodyJson: body),
        if (account.credential.contains('=')) 'Cookie': account.credential,
      },
      body: body,
    );
    final j = jsonOf(r, '移动云盘读取目录');
    final data = j['data'] as Map?;
    if (data == null) {
      throw Exception('移动云盘登录失效：Cookie 可能已过期，请重新登录');
    }
    CloudFile f(Map e, bool dir) => CloudFile(
      id: (e['catalogID'] ?? e['contentID'] ?? '').toString(),
      name: (e['catalogName'] ?? e['contentName'] ?? '').toString(),
      isDirectory: dir,
      size: int.tryParse(e['contentSize']?.toString() ?? '') ?? 0,
    );
    return [
      ...(data['getCatalogResult'] as Map?)?['catalogList'] is List
          ? ((data['getCatalogResult'] as Map)['catalogList'] as List)
                .whereType<Map>()
                .map((e) => f(e, true))
          : const <CloudFile>[],
      ...(data['getContentResult'] as Map?)?['contentList'] is List
          ? ((data['getContentResult'] as Map)['contentList'] as List)
                .whereType<Map>()
                .map((e) => f(e, false))
          : const <CloudFile>[],
    ];
  }

  @override
  Future<List<CloudFile>> search(String keyword) async {
    throw Exception('移动云盘暂不支持搜索（接口限制），请逐级浏览目录');
  }

  @override
  Future<CloudStream> streamUrl(CloudFile file) async {
    Object? personalError;
    if (_token.isNotEmpty) {
      try {
        final j = await _personalCall(
          pan139PersonalDownloadPath,
          pan139PersonalDownloadBody(file.id),
          '获取播放地址',
        );
        final url = pan139ParsePersonalDownloadUrl(j);
        if (url.isNotEmpty) {
          // Personal direct link: Referer + the same UA the
          // API call presented (v0.28.32; bare UA-only playback
          // was rejected by the CDN).
          return CloudStream(url, {
            'User-Agent': _ua,
            'Referer': 'https://yun.139.com/',
          });
        }
        personalError = Exception('个人云接口未返回直链（code=${j['code']}）');
      } catch (e) {
        personalError = e;
      }
    } else {
      personalError = Exception('凭据缺 authorization 段');
    }
    final bodyMap = {
      'contentID': file.id,
      'commonAccountInfo': {
        'account': mobile139AccountOf(account.credential),
        'accountType': 1,
      },
    };
    final body = jsonEncode(bodyMap);
    final r = await req(
      'POST',
      Uri.parse(
        'https://yun.139.com/orchestration/personalCloud/uploadAndDownload/'
        'v1.0/downloadRequest',
      ),
      headers: {
        ...pan139LegacyHeaders(credential: _token, bodyJson: body),
        if (account.credential.contains('=')) 'Cookie': account.credential,
      },
      body: body,
    );
    Map<String, dynamic> j;
    try {
      j = jsonOf(r, '获取播放地址');
    } catch (e) {
      throw Exception('获取播放地址失败：个人云接口：$personalError；旧接口兜底：$e');
    }
    final url = ((j['data'] as Map?)?['downloadURL'] ?? '').toString();
    if (url.isEmpty) {
      throw Exception('获取播放地址失败：个人云接口：$personalError；旧接口兜底未返回直链');
    }
    return CloudStream(url, {
      'User-Agent': _ua,
      'Referer': 'https://yun.139.com/',
      'Cookie': account.credential,
    });
  }

  /// Host share resolution (v0.28.30): AES-envelope outlink API.
  /// Guest lists the share; the logged-in account fetches the
  /// original-quality link via dlFromOutLinkV3, preview URL as
  /// fallback. No spider credential involved.
  ///
  /// v0.28.35 （逸动 pan139 已提取分享却没返回直链）: the old
  /// chain sent only the OpenList base64 Authorization form,
  /// let a dlFromOutLinkV3 exception skip the presentURL
  /// fallback entirely, and the friendly-error mapper then
  /// collapsed everything to 「没有返回直链」 with no code.
  /// Now: shareId normalised from URL/fragment/glued forms,
  /// both Authorization forms (+ guest for listing) tried,
  /// download and content-info both attempted with their
  /// code/message collected, and the final error carries
  /// shareId length + every interface code/message.
  static String normalizeShareId(String raw) {
    var v = raw.trim();
    if (v.isEmpty) return '';
    // Glued id|code / id#code: keep the id half.
    final glued = RegExp(r'^([A-Za-z0-9][A-Za-z0-9_-]{3,79})[|#]')
        .firstMatch(v);
    if (glued != null && !v.contains('://')) return glued.group(1)!;
    if (v.contains('139.com') || v.contains('://') || v.contains('#/')) {
      final uri = Uri.tryParse(v.contains('://') ? v : 'https://$v');
      if (uri != null) {
        for (final key in ['linkID', 'linkId', 'shareId', 'share_id', 'surl']) {
          final q = uri.queryParameters[key]?.trim() ?? '';
          if (q.isNotEmpty) return q;
        }
        final frag = uri.fragment.split('?').first;
        final segs = [
          for (final x in [...uri.pathSegments, ...frag.split('/')])
            if (x.trim().isNotEmpty) x.trim(),
        ];
        for (var i = 0; i + 1 < segs.length; i++) {
          if (segs[i] == 'i' || segs[i] == 's' || segs[i] == 'w') {
            final cand = segs[i + 1];
            if (cand.length >= 4 && !cand.contains('.')) return cand;
          }
        }
        for (final seg in segs.reversed) {
          if (seg.length >= 4 &&
              !seg.contains('.') &&
              !const {'shareweb', 'share', 'web', 'list'}.contains(seg)) {
            return seg;
          }
        }
      }
    }
    // Bare id: strip any trailing query/fragment noise.
    return v.split(RegExp(r'[?#\s]')).first;
  }

  Future<Map<String, dynamic>> _shareCall(
    String path,
    Map<String, Object?> bodyMap, {
    required String what,
    bool guestOk = false,
    bool guestOnly = false,
  }) async {
    final errors = <String>[];
    // Single base64 form (v0.28.36); guest last for listing
    // (share list is guest-readable, and an auth rejection must
    // not mask a readable share). guestOnly (no login / expired
    // token) skips the authed attempt entirely.
    final attempts = <(String, Map<String, String>)>[
      if (!guestOnly)
        for (final form in _forms)
          (form.name, pan139ShareHeaders(credential: _token, form: form)),
      if (guestOk || guestOnly) ('guest', pan139ShareHeaders()),
    ];
    for (final (formName, headers) in attempts) {
      try {
        final r = await req(
          'POST',
          Uri.parse('$pan139ShareBaseUrl$path'),
          headers: headers,
          body: pan139ShareEncryptBody(bodyMap),
        );
        final text = utf8.decode(r.bodyBytes, allowMalformed: true).trim();
        if (r.statusCode >= 400) {
          errors.add('$formName: HTTP ${r.statusCode}');
          continue;
        }
        if (text.isEmpty) {
          errors.add('$formName: 空响应');
          continue;
        }
        final String plain;
        try {
          plain = pan139ShareDecryptBody(text);
        } catch (e) {
          errors.add('$formName: 响应解密失败（len=${text.length}）');
          continue;
        }
        final decoded = jsonDecode(plain);
        if (decoded is! Map) {
          errors.add('$formName: 返回格式异常');
          continue;
        }
        final j = decoded.cast<String, dynamic>();
        // A business rejection under one form may succeed
        // under the other; only return early on success or
        // when this is the last attempt.
        final success =
            j['success'] == true ||
            (j['code']?.toString() ?? '') == '0' ||
            (j['code']?.toString() ?? '').isEmpty;
        if (success || formName == attempts.last.$1) {
          if (success && formName != 'guest') {
            _cacheForm(
              formName == Pan139AuthorizationForm.plainPc.name
                  ? Pan139AuthorizationForm.plainPc
                  : Pan139AuthorizationForm.openListBase64,
            );
          }
          return j;
        }
        errors.add('$formName: code=${j['code']} ${j['message'] ?? ''}'.trim());
      } catch (e) {
        errors.add('$formName: $e');
      }
    }
    throw Exception('移动云盘$what失败：${errors.join('；')}');
  }

  static String _shareErr(String what, String code, String message) =>
      '$what code=${code.isEmpty ? '?' : code}'
      '${message.isEmpty ? '' : ' $message'}';

  @override
  Future<CloudStream> resolveShare(
    String shareId,
    String code, {
    String fileId = '',
    String fileName = '',
  }) async {
    final account139 = mobile139AccountOf(account.credential);
    // Guest chain (v0.28.36): no login or an expired token no
    // longer dead-ends the share — listing + contentInfo are
    // guest-readable and presentURL plays without an account.
    // Only the original-quality dlFromOutLinkV3 needs auth.
    var guestOnly = _token.isEmpty || account139.isEmpty;
    if (!guestOnly) {
      try {
        await _maybeRefresh();
      } catch (e) {
        if (!e.toString().contains('已过期')) rethrow;
        guestOnly = true;
      }
    }
    final linkId = normalizeShareId(shareId);
    if (linkId.isEmpty) {
      throw Exception(
        '移动云盘分享解析失败：分享 ID 为空（原始长度 ${shareId.length}），'
        '线路没带可用的分享地址',
      );
    }
    ErrorLog.breadcrumb(
      'pan139-share',
      'resolve shareIdLen=${linkId.length} codeLen=${code.length} '
          'fileIdLen=${fileId.length} fileNameLen=${fileName.length}',
    );
    Pan139ShareEntry? best;
    var bestMatched = false;
    var entryCount = 0;
    final queue = <String>['root'];
    final seenParents = <String>{'root'};
    var visited = 0;
    while (queue.isNotEmpty && visited < 20) {
      final parent = queue.removeAt(0);
      visited++;
      final j = await _shareCall(
        pan139ShareListPath,
        pan139ShareListBody(
          account: account139,
          linkId: linkId,
          passwd: code,
          pCaID: parent,
        ),
        what: '分享列目录',
        guestOk: true,
        guestOnly: guestOnly,
      );
      final list = pan139ParseShareList(j);
      entryCount += list.entries.length;
      if (!list.success && list.entries.isEmpty) {
        throw Exception(
          '移动云盘分享列目录失败：${_shareErr('getOutLinkInfoV6', list.code, list.message)}'
          '（shareIdLen=${linkId.length}，提取码错误或分享已失效）',
        );
      }
      for (final e in list.entries) {
        if (e.isDirectory) {
          if (e.id.isNotEmpty && seenParents.add(e.id)) queue.add(e.id);
        } else {
          final f = CloudFile(
            id: e.id,
            name: e.name,
            isDirectory: false,
            size: e.size,
          );
          final exact = fileId.isNotEmpty && e.id == fileId;
          final named =
              fileName.isNotEmpty &&
              (e.name == fileName || e.name.contains(fileName));
          if (exact) {
            best = e;
            bestMatched = true;
          } else if (named && !bestMatched) {
            best = e;
            bestMatched = true;
          } else if (f.isVideo &&
              !bestMatched &&
              (best == null || e.size > best.size)) {
            best = e;
          }
        }
      }
      if (bestMatched) break;
    }
    if (best == null && fileId.isNotEmpty) {
      best = Pan139ShareEntry(id: fileId, name: fileName, isDirectory: false);
    }
    if (best == null) {
      throw Exception(
        '移动云盘分享里没有可播放的视频文件'
        '（shareIdLen=${linkId.length}，已遍历 $visited 个目录、'
        '条目 $entryCount 个，或提取码错误）',
      );
    }
    final chosen = best;
    const streamHeaders = {
      'User-Agent': pan139ShareUserAgent,
      'Referer': 'https://yun.139.com/',
    };
    if (chosen.downloadUrl.isNotEmpty) {
      return CloudStream(chosen.downloadUrl, streamHeaders);
    }
    // contentInfo first (v0.28.36): it is guest-readable and
    // its cdnDownloadUrl is a full direct link; dlFromOutLinkV3
    // (auth-only, stricter) is the second attempt, and the
    // preview presentURL only the last resort. Every interface
    // code/message is collected into the final error （全回码）.
    final errors = <String>[];
    if (guestOnly) errors.add('未登录/登录过期，仅游客链');
    String? previewUrl = chosen.presentUrl.isEmpty ? null : chosen.presentUrl;
    try {
      final cj = await _shareCall(
        pan139ShareContentInfoPath,
        pan139ShareContentInfoBody(
          account: account139,
          linkId: linkId,
          passwd: code,
          contentId: chosen.id,
        ),
        what: '分享预览链',
        guestOk: true,
        guestOnly: guestOnly,
      );
      final info = pan139ParseShareContentInfo(cj);
      if (info.cdnDownloadUrl.isNotEmpty) {
        return CloudStream(info.cdnDownloadUrl, streamHeaders);
      }
      if (info.presentUrl.isNotEmpty) previewUrl ??= info.presentUrl;
      errors.add(
        _shareErr('getContentInfoFromOutLink', info.code, info.message),
      );
    } catch (e) {
      errors.add('getContentInfoFromOutLink $e');
    }
    if (!guestOnly) {
      try {
        final dj = await _shareCall(
          pan139ShareDownloadPath,
          pan139ShareDownloadBody(
            account: account139,
            linkId: linkId,
            passwd: code,
            coIds: [chosen.id],
          ),
          what: '分享取直链',
        );
        final download = pan139ParseShareDownload(dj);
        if (download.bestUrl.isNotEmpty) {
          return CloudStream(download.bestUrl, streamHeaders);
        }
        errors.add(
          _shareErr('dlFromOutLinkV3', download.code, download.message),
        );
      } catch (e) {
        errors.add('dlFromOutLinkV3 $e');
      }
    }
    if (previewUrl != null && previewUrl.isNotEmpty) {
      return CloudStream(previewUrl, streamHeaders);
    }
    throw Exception(
      '移动云盘分享解析未返回直链（shareIdLen=${linkId.length}，'
      'coIdLen=${chosen.id.length}）：${errors.join('；')}'
      '${guestOnly ? '。登录移动云盘后可取原画直链' : ''}',
    );
  }
}

// ---------------------------------------------------------------- 迅雷
/// 迅雷云盘 (pan.xunlei.com) web API.
///
/// Public shape (web client + AList/OpenList thunder driver docs):
/// - `GET https://api-pan.xunlei.com/drive/v1/files?parent_id=&page_token=`
///   `&limit=&filters={"phase":{"eq":"PHASE_TYPE_COMPLETE"},`
///   `"trashed":{"eq":false}}&with_audit=true`
///   → `{files:[{id,name,kind:"drive#folder|drive#file",size,…}],`
///   `next_page_token}`; root parent_id is empty.
/// - `GET /drive/v1/files/{id}` → file detail with `web_content_link`
///   and/or `links:{"application/octet-stream":{url,…}}`.
/// - `GET /drive/v1/about` → account/quota info.
/// - `POST https://xluser-ssl.xunlei.com/v1/auth/token`
///   `{client_id, grant_type:"refresh_token", refresh_token}` (the web
///   client has no client_secret) rotates access/refresh tokens.
/// Auth headers: `Authorization: Bearer …`, `x-captcha-token`,
/// `x-device-id`. The web page keeps these in localStorage
/// (`credentials_<clientId>`, `captcha_<…>`, `deviceid`), which the
/// official-page login extracts (see cloud_sms.dart); cookies alone
/// (sessionid/userid) do not authorize the drive API unless they carry
/// an `authorization` field. We never mint captcha signs/tokens: when
/// the server answers captcha_required the user re-logs-in on the
/// official page, where any human check is theirs to complete.
class XunleiCredential {
  const XunleiCredential({
    this.accessToken = '',
    this.refreshToken = '',
    this.captchaToken = '',
    this.deviceId = '',
    this.clientId = '',
    this.userId = '',
    this.cookie = '',
  });

  final String accessToken;
  final String refreshToken;
  final String captchaToken;
  final String deviceId;
  final String clientId;
  final String userId;
  final String cookie;

  bool get canCallApi => accessToken.isNotEmpty;
  bool get canRefresh => refreshToken.isNotEmpty && clientId.isNotEmpty;

  XunleiCredential copyWith({
    String? accessToken,
    String? refreshToken,
    String? captchaToken,
    String? deviceId,
    String? clientId,
    String? userId,
    String? cookie,
  }) => XunleiCredential(
    accessToken: accessToken ?? this.accessToken,
    refreshToken: refreshToken ?? this.refreshToken,
    captchaToken: captchaToken ?? this.captchaToken,
    deviceId: deviceId ?? this.deviceId,
    clientId: clientId ?? this.clientId,
    userId: userId ?? this.userId,
    cookie: cookie ?? this.cookie,
  );

  /// Normalized JSON stored as the account credential (local only).
  String encode() => jsonEncode({
    if (accessToken.isNotEmpty) 'access_token': accessToken,
    if (refreshToken.isNotEmpty) 'refresh_token': refreshToken,
    if (captchaToken.isNotEmpty) 'captcha_token': captchaToken,
    if (deviceId.isNotEmpty) 'device_id': deviceId,
    if (clientId.isNotEmpty) 'client_id': clientId,
    if (userId.isNotEmpty) 'user_id': userId,
    if (cookie.isNotEmpty) 'cookie': cookie,
  });

  /// Fill gaps from the account `extra` mirrors (v0.28.29): the
  /// driver persists captcha/device/user there, and a credential
  /// harvested before those mirrors existed (or pasted as a bare
  /// token JSON) syncs to spiders without them — thunder lines
  /// then answer 未登录 despite a working app login. Accepts both
  /// the camelCase extra keys the driver writes and snake_case.
  XunleiCredential mergeExtra(Map<String, String> extra) {
    String pick(List<String> keys) {
      for (final k in keys) {
        final v = extra[k]?.trim() ?? '';
        if (v.isNotEmpty) return v;
      }
      return '';
    }

    return copyWith(
      captchaToken: captchaToken.isNotEmpty
          ? captchaToken
          : pick(const ['captchaToken', 'captcha_token', 'captcha']),
      deviceId: deviceId.isNotEmpty
          ? deviceId
          : pick(const ['deviceId', 'device_id', 'deviceid']),
      clientId: clientId.isNotEmpty
          ? clientId
          : pick(const ['clientId', 'client_id']),
      userId: userId.isNotEmpty
          ? userId
          : pick(const ['userId', 'user_id', 'userid']),
    );
  }

  /// thunderCfg JSON (v0.28.29): field-alias superset. Spider
  /// shells disagree on the key spelling they read from
  /// thunderCfg (snake_case from the web client, camelCase from
  /// 配置中心 forms, bare `token`/`authorization`/`deviceid`/
  /// `userid` from older shells); writing only the normalized
  /// snake_case set left camelCase readers judging the drive
  /// 未登录. Every alias carries the same value; empty fields
  /// are omitted entirely.
  String encodeSuperset() => jsonEncode({
    if (accessToken.isNotEmpty) ...{
      'access_token': accessToken,
      'accessToken': accessToken,
      'token': accessToken,
      'authorization': 'Bearer $accessToken',
    },
    if (refreshToken.isNotEmpty) ...{
      'refresh_token': refreshToken,
      'refreshToken': refreshToken,
    },
    if (captchaToken.isNotEmpty) ...{
      'captcha_token': captchaToken,
      'captchaToken': captchaToken,
      'captcha': captchaToken,
    },
    if (deviceId.isNotEmpty) ...{
      'device_id': deviceId,
      'deviceId': deviceId,
      'deviceid': deviceId,
    },
    if (clientId.isNotEmpty) ...{'client_id': clientId, 'clientId': clientId},
    if (userId.isNotEmpty) ...{
      'user_id': userId,
      'userId': userId,
      'userid': userId,
    },
    if (cookie.isNotEmpty) 'cookie': cookie,
  });
}

String _xlStr(Object? v) => v?.toString().trim() ?? '';

String _xlStripBearer(String v) {
  var t = v.trim().trimQuotes();
  if (t.toLowerCase().startsWith('bearer ')) t = t.substring(7).trim();
  return t.trimQuotes();
}

extension on String {
  String trimQuotes() {
    var t = trim();
    while (t.length >= 2 &&
        ((t.startsWith('"') && t.endsWith('"')) ||
            (t.startsWith("'") && t.endsWith("'")))) {
      t = t.substring(1, t.length - 1).trim();
    }
    return t;
  }
}

/// Parses whatever the user pasted / the official page handed back:
/// our normalized JSON, a raw `credentials` object, a
/// `{credentials, captcha, deviceid}` bundle, a Cookie string
/// (extracting `authorization` / `sessionid` / `userid` / token
/// fields), `Authorization:`/`Cookie:` header lines, or a bare token
/// (JWT-shaped → access token, other opaque → refresh token).
XunleiCredential parseXunleiCredential(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return const XunleiCredential();

  // JSON forms.
  if (text.startsWith('{')) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) return _xunleiFromJson(decoded);
    } catch (_) {
      // Fall through to header/cookie parsing.
    }
  }

  var access = '';
  var cookie = '';
  final rest = <String>[];
  for (final line in text.split(RegExp(r'[\r\n]+'))) {
    final l = line.trim();
    final lower = l.toLowerCase();
    if (lower.startsWith('authorization:')) {
      access = _xlStripBearer(l.substring('authorization:'.length));
    } else if (lower.startsWith('cookie:')) {
      cookie = l.substring('cookie:'.length).trim();
    } else if (l.isNotEmpty) {
      rest.add(l);
    }
  }
  final joined = rest.join(' ');
  if (cookie.isEmpty && joined.contains('=')) cookie = joined;

  if (cookie.isNotEmpty) {
    final fields = parseXunleiCookieFields(cookie);
    return XunleiCredential(
      accessToken: access.isNotEmpty ? access : (fields['authorization'] ?? ''),
      refreshToken: fields['refresh_token'] ?? '',
      captchaToken: fields['captcha_token'] ?? '',
      deviceId: fields['device_id'] ?? '',
      clientId: fields['client_id'] ?? '',
      userId: fields['user_id'] ?? '',
      cookie: cookie,
    );
  }
  if (access.isNotEmpty) return XunleiCredential(accessToken: access);

  // Bare token.
  final token = _xlStripBearer(joined);
  if (token.isEmpty || token.contains(' ')) return const XunleiCredential();
  return token.startsWith('eyJ')
      ? XunleiCredential(accessToken: token)
      : XunleiCredential(refreshToken: token);
}

XunleiCredential _xunleiFromJson(Map j) {
  final cred = j['credentials'] is Map ? j['credentials'] as Map : j;
  final captcha = j['captcha'] is Map ? j['captcha'] as Map : const {};
  var cookie = _xlStr(j['cookie'] ?? cred['cookie']);
  var access = _xlStripBearer(
    _xlStr(
      cred['access_token'] ?? cred['accessToken'] ?? cred['authorization'],
    ),
  );
  var userId = _xlStr(
    cred['user_id'] ?? cred['userId'] ?? cred['userid'] ?? j['user_id'],
  );
  if (cookie.isNotEmpty) {
    final fields = parseXunleiCookieFields(cookie);
    if (access.isEmpty) access = fields['authorization'] ?? '';
    if (userId.isEmpty) userId = fields['user_id'] ?? '';
  }
  return XunleiCredential(
    accessToken: access,
    refreshToken: _xlStr(cred['refresh_token'] ?? cred['refreshToken']),
    captchaToken: _xlStr(
      j['captcha_token'] ??
          j['captchaToken'] ??
          captcha['token'] ??
          cred['captcha_token'],
    ),
    deviceId: _xlStr(
      j['device_id'] ?? j['deviceId'] ?? j['deviceid'] ?? cred['device_id'],
    ),
    clientId: _xlStr(j['client_id'] ?? j['clientId'] ?? cred['client_id']),
    userId: userId,
    cookie: cookie,
  );
}

/// Extracts the fields we care about from a Cookie string, keyed by
/// canonical name. Values are URL-decoded when possible; an
/// `authorization` value has any `Bearer ` prefix stripped.
Map<String, String> parseXunleiCookieFields(String cookie) {
  const aliases = {
    'authorization': 'authorization',
    'access_token': 'authorization',
    'refresh_token': 'refresh_token',
    'captcha_token': 'captcha_token',
    'x-captcha-token': 'captcha_token',
    'device_id': 'device_id',
    'deviceid': 'device_id',
    'client_id': 'client_id',
    'userid': 'user_id',
    'user_id': 'user_id',
    'sessionid': 'session_id',
  };
  final out = <String, String>{};
  for (final part in cookie.split(';')) {
    final eq = part.indexOf('=');
    if (eq <= 0) continue;
    final name = part.substring(0, eq).trim().toLowerCase();
    final canonical = aliases[name];
    if (canonical == null) continue;
    var value = part.substring(eq + 1).trim().trimQuotes();
    try {
      value = Uri.decodeComponent(value);
    } catch (_) {}
    if (canonical == 'authorization') value = _xlStripBearer(value);
    if (value.isNotEmpty) out[canonical] = value;
  }
  return out;
}

/// One page of `GET /drive/v1/files`. Tolerant of field drift:
/// kind `drive#folder`, size as string, missing names/ids skipped.
({List<CloudFile> files, String nextPageToken}) parseXunleiFilePage(
  Map<String, dynamic> j,
) {
  // v0.28.32: some channels wrap the page in `data`
  // ({data:{files:[…],next_page_token}}) — unwrap it instead
  // of reporting an empty drive.
  final data = j['data'];
  final inner = data is Map ? data.cast<String, dynamic>() : j;
  final raw = inner['files'] ?? inner['list'] ?? j['files'] ?? j['list'];
  final files = <CloudFile>[];
  if (raw is List) {
    for (final e in raw) {
      if (e is! Map) continue;
      final id = _xlStr(e['id'] ?? e['file_id']);
      final name = _xlStr(e['name'] ?? e['file_name']);
      if (id.isEmpty || name.isEmpty) continue;
      if (e['trashed'] == true) continue;
      final kind = _xlStr(e['kind'] ?? e['type']);
      files.add(
        CloudFile(
          id: id,
          name: name,
          isDirectory:
              kind == 'drive#folder' || kind == 'folder' || e['is_dir'] == true,
          size: e['size'] is num
              ? (e['size'] as num).toInt()
              : int.tryParse(_xlStr(e['size'])) ?? 0,
          path: _xlStr(e['parent_id']),
        ),
      );
    }
  }
  return (
    files: files,
    nextPageToken: _xlStr(
      inner['next_page_token'] ??
          inner['nextPageToken'] ??
          j['next_page_token'] ??
          j['nextPageToken'],
    ),
  );
}

/// Download URL from a file-detail response: prefer the original
/// `web_content_link`, then `links["application/octet-stream"].url`,
/// then any other link entry with a url. '' when none.
String parseXunleiStreamUrl(Map<String, dynamic> j) {
  // v0.28.32: unwrap `data` and fall back to medias[].link.url
  // (transcoded play link) — personal detail answers in this
  // shape on some channels and used to read as 未返回直链.
  final data = j['data'];
  if (data is Map && j['web_content_link'] == null && j['links'] == null) {
    final nested = parseXunleiStreamUrl(data.cast<String, dynamic>());
    if (nested.isNotEmpty) return nested;
  }
  final direct = _xlStr(j['web_content_link'] ?? j['webContentLink']);
  if (direct.isNotEmpty) return direct;
  final medias = j['medias'];
  if (medias is List) {
    for (final m in medias) {
      if (m is Map && m['link'] is Map) {
        final url = _xlStr((m['link'] as Map)['url']);
        if (url.startsWith('http')) return url;
      }
    }
  }
  final links = j['links'];
  if (links is Map) {
    String urlOf(Object? v) =>
        v is Map ? _xlStr(v['url'] ?? v['link']) : _xlStr(v);
    final octet = urlOf(links['application/octet-stream']);
    if (octet.isNotEmpty) return octet;
    for (final v in links.values) {
      final url = urlOf(v);
      if (url.startsWith('http')) return url;
    }
  }
  return _xlStr(j['url'] ?? j['download_url']);
}

/// True when an error body says the captcha token is missing/expired
/// or a human check is required.
bool xunleiNeedsCaptcha(Map<String, dynamic> j) {
  final text =
      '${j['error'] ?? ''} ${j['error_code'] ?? ''} ${j['code'] ?? ''} '
              '${j['error_description'] ?? ''} ${j['message'] ?? ''}'
          .toLowerCase();
  return text.contains('captcha');
}

String xunleiErrorMessage(Map<String, dynamic> j, int statusCode, String what) {
  if (xunleiNeedsCaptcha(j)) {
    return '$what失败：迅雷要求完成人机验证（captcha），'
        '请退出后重新用官方登录页登录再试';
  }
  final detail = _xlStr(
    j['error_description'] ?? j['message'] ?? j['error'] ?? j['msg'],
  );
  final code = _xlStr(j['error_code'] ?? j['errorCode']);
  final suffix =
      '${code.isEmpty ? '' : ' error_code=$code'}'
      '${detail.isEmpty ? '' : ' $detail'}';
  if (statusCode == 401 || statusCode == 403) {
    return '$what失败：登录凭据已过期，请重新登录迅雷云盘'
        '（HTTP $statusCode$suffix）';
  }
  return '$what失败：HTTP $statusCode$suffix';
}

class XunleiDriver extends CloudDriver {
  XunleiDriver(super.account, [super.client]);

  static const _api = 'https://api-pan.xunlei.com/drive/v1';
  static const _filters =
      '{"phase":{"eq":"PHASE_TYPE_COMPLETE"},"trashed":{"eq":false}}';

  XunleiCredential _cred = const XunleiCredential();
  bool _credLoaded = false;

  @override
  String get rootId => '';

  XunleiCredential get _credential {
    if (!_credLoaded) {
      // extra mirrors (older saves / paste flow) fill gaps:
      // captcha/device/client/user (v0.28.32 full mergeExtra,
      // not just captcha/device).
      _cred = parseXunleiCredential(account.credential)
          .mergeExtra(account.extra);
      if (_cred.deviceId.isEmpty) {
        final rnd = Random.secure();
        _cred = _cred.copyWith(
          deviceId: List.generate(
            32,
            (_) => rnd.nextInt(16).toRadixString(16),
          ).join(),
        );
        // Persist the generated deviceId into account.extra
        // immediately (v0.28.32): captcha_sign is bound to it,
        // and a fresh random id per driver instance made every
        // mint mismatch. Callers persist driver.account
        // (pan_host _persist / PanShare result), so the id now
        // survives restarts via extra + mergeExtra.
        account = account.copyWith(
          extra: {...account.extra, 'deviceId': _cred.deviceId},
        );
      }
      _credLoaded = true;
    }
    return _cred;
  }

  void _persist() {
    account = account.copyWith(
      credential: _credential.encode(),
      extra: {
        ...account.extra,
        'captchaToken': _credential.captchaToken,
        'deviceId': _credential.deviceId,
        if (_credential.userId.isNotEmpty) 'userId': _credential.userId,
      },
    );
  }

  /// Client channel matching the captured credential (v0.28.30):
  /// captcha_sign must be minted with the same client_id/version/
  /// algorithms as the token, or the server answers
  /// client_id not match. Unknown client_id defaults to web
  /// (official-page login is the host's capture path).
  XlClientProfile get _profile =>
      xlProfileForClientId(_credential.clientId) ?? xlWebProfile;

  Map<String, String> get _headers => {
    ...xlPanHeaders(
      profile: _profile,
      deviceId: _credential.deviceId,
      accessToken: _credential.accessToken,
      captchaToken: _credential.captchaToken,
    ),
    if (_credential.cookie.isNotEmpty) 'Cookie': _credential.cookie,
  };

  /// Guest (share) headers still carry the captcha token
  /// (v0.28.32): share listing is captcha-gated on some
  /// channels, and dropping it read as 分享解析失败.
  Map<String, String> get _guestHeaders => xlPanHeaders(
    profile: _profile,
    deviceId: _credential.deviceId,
    captchaToken: _credential.captchaToken,
  );

  Future<Map<String, dynamic>> _callJson(
    String method,
    Uri uri,
    String what, {
    Map<String, String>? headers,
    Object? body,
    bool guest = false,
  }) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      final r = await req(
        method,
        uri,
        headers: headers ?? (guest ? _guestHeaders : _headers),
        body: body,
      );
      Map<String, dynamic> j;
      try {
        final decoded = jsonDecode(
          utf8.decode(r.bodyBytes, allowMalformed: true),
        );
        j = decoded is Map ? decoded.cast<String, dynamic>() : {};
      } catch (_) {
        throw Exception('$what失败：迅雷返回格式异常（HTTP ${r.statusCode}）');
      }
      final info = xlClassifyError(j, httpStatus: r.statusCode);
      if (info.action == XlErrorAction.none) return j;
      // Error-code driven recovery (v0.28.30, OpenList split):
      // captcha expired -> mint a fresh captcha_token by signing;
      // access expired -> refresh_token rotation. Each once.
      if (info.action == XlErrorAction.refreshCaptcha && attempt < 2) {
        await _refreshCaptcha(method, uri);
        continue;
      }
      if (info.action == XlErrorAction.refreshAccessToken &&
          attempt < 2 &&
          _credential.canRefresh) {
        await _refresh();
        continue;
      }
      throw Exception(
        '${info.messageZh.isNotEmpty ? '$what失败：${info.messageZh}' : xunleiErrorMessage(j, r.statusCode, what)}'
        '（HTTP ${r.statusCode}'
        '${info.errorCode != 0 ? ' error_code=${info.errorCode}' : ''}'
        '${info.error.isEmpty ? '' : ' error=${info.error}'}'
        ' action=${info.action.name}'
        '${info.description.isEmpty ? '' : ' ${info.description}'}）',
      );
    }
    throw Exception('$what失败：迅雷登录已失效，请重新登录');
  }

  Future<Map<String, dynamic>> _getJson(Uri uri, String what) =>
      _callJson('GET', uri, what);

  /// Mint a fresh captcha_token (v0.28.30): captcha/init with a
  /// locally signed captcha_sign for this action. A verify url in
  /// the answer means human verification — surface it readably
  /// instead of retrying into a ban.
  Future<void> _refreshCaptcha(String method, Uri uri) async {
    final ts = DateTime.now().millisecondsSinceEpoch;
    final r = await req(
      'POST',
      Uri.parse(xlCaptchaInitUrl),
      headers: {
        'Content-Type': 'application/json',
        'x-device-id': _credential.deviceId,
        'x-client-id': _profile.clientId,
        'x-client-version': _profile.clientVersion,
      },
      body: jsonEncode(
        xlCaptchaInitBody(
          profile: _profile,
          action: xlCaptchaAction(method, uri.toString()),
          deviceId: _credential.deviceId,
          timestampMs: ts,
          captchaToken: _credential.captchaToken,
          userId: _credential.userId,
        ),
      ),
    );
    Map<String, dynamic> j = {};
    try {
      final decoded = jsonDecode(
        utf8.decode(r.bodyBytes, allowMalformed: true),
      );
      if (decoded is Map) j = decoded.cast<String, dynamic>();
    } catch (_) {}
    final result = xlParseCaptchaInit(j);
    if (result.needsHumanVerify) {
      throw Exception('迅雷要求完成人机验证，请重新用官方登录页登录迅雷后再试');
    }
    if (!result.ok) {
      throw Exception(
        '迅雷验证码令牌刷新失败（HTTP ${r.statusCode}'
        '${_xlStr(j['error_code']).isEmpty ? '' : ' error_code=${j['error_code']}'}'
        '${_xlStr(j['error']).isEmpty ? '' : ' error=${j['error']}'}'
        '${_xlStr(j['error_description']).isEmpty ? '' : ' ${j['error_description']}'}'
        '，profile=${_profile.name}），请重新登录迅雷',
      );
    }
    _cred = _credential.copyWith(captchaToken: result.token);
    _persist();
  }

  /// Refresh access token. Double-expiry recovery (v0.28.32):
  /// when access AND captcha are both dead, /v1/auth/token
  /// answers captcha_required — mint a captcha token signed
  /// for POST /v1/auth/token itself, then retry the refresh
  /// once instead of declaring the login dead.
  Future<void> _refresh({bool captchaRetried = false}) async {
    final r = await req(
      'POST',
      Uri.parse('https://xluser-ssl.xunlei.com/v1/auth/token'),
      headers: {
        'Content-Type': 'application/json',
        if (_credential.captchaToken.isNotEmpty)
          'x-captcha-token': _credential.captchaToken,
        'x-device-id': _credential.deviceId,
      },
      body: jsonEncode(
        xlRefreshTokenBody(
          profile: _profile,
          refreshToken: _credential.refreshToken,
          clientId: _credential.clientId,
        ),
      ),
    );
    Map<String, dynamic> j = {};
    try {
      final decoded = jsonDecode(
        utf8.decode(r.bodyBytes, allowMalformed: true),
      );
      if (decoded is Map) j = decoded.cast<String, dynamic>();
    } catch (_) {}
    final access = _xlStr(j['access_token']);
    if (access.isEmpty) {
      if (xunleiNeedsCaptcha(j) && !captchaRetried) {
        await _refreshCaptcha(
          'POST',
          Uri.parse('https://xluser-ssl.xunlei.com/v1/auth/token'),
        );
        return _refresh(captchaRetried: true);
      }
      throw Exception(
        '迅雷登录已过期，刷新 token 失败（HTTP ${r.statusCode}'
        '${_xlStr(j['error_code']).isEmpty ? '' : ' error_code=${j['error_code']}'}'
        '${_xlStr(j['error']).isEmpty ? '' : ' error=${j['error']}'}'
        '${_xlStr(j['error_description']).isEmpty ? '' : ' ${j['error_description']}'}'
        '），请重新用官方登录页登录迅雷',
      );
    }
    _cred = _credential.copyWith(
      accessToken: access,
      refreshToken: _xlStr(j['refresh_token']).isNotEmpty
          ? _xlStr(j['refresh_token'])
          : _credential.refreshToken,
      userId: _xlStr(j['user_id'] ?? j['sub']).isNotEmpty
          ? _xlStr(j['user_id'] ?? j['sub'])
          : _credential.userId,
    );
    _persist();
  }

  Future<void> _ensure() async {
    if (_credential.canCallApi) return;
    if (_credential.canRefresh) {
      await _refresh();
      return;
    }
    throw Exception(
      _credential.cookie.isNotEmpty
          ? '迅雷 Cookie 里没有 authorization，无法调用云盘接口。'
                '请用官方登录页登录，或粘贴完整 Cookie + Authorization 请求头'
          : '迅雷凭据不完整：缺少 access_token（单独粘贴 refresh_token '
                '时还需 client_id，请粘贴完整 JSON 或用官方登录页登录）',
    );
  }

  @override
  Future<CloudAccount> login() async {
    await _ensure();
    // Verify against /about; fall back to listing the root when the
    // about shape/route drifts, but never swallow auth/captcha errors.
    try {
      final j = await _getJson(Uri.parse('$_api/about'), '迅雷云盘登录');
      final name = _xlStr(
        j['nickname'] ?? j['nick_name'] ?? j['name'] ?? j['username'],
      );
      final userId = _xlStr(j['user_id'] ?? j['userid'] ?? j['id']);
      if (userId.isNotEmpty) {
        _cred = _credential.copyWith(userId: userId);
      }
      _persist();
      if (name.isNotEmpty) {
        account = account.copyWith(displayName: name);
      }
      return account;
    } on Exception catch (e) {
      final s = e.toString();
      if (s.contains('人机验证') || s.contains('已过期')) rethrow;
      await list(rootId);
      _persist();
      return account;
    }
  }

  Uri _filesUri({
    required String parentId,
    String pageToken = '',
    String filters = _filters,
    int limit = 100,
  }) => Uri.parse('$_api/files').replace(
    queryParameters: {
      'parent_id': parentId,
      'page_token': pageToken,
      'limit': '$limit',
      'filters': filters,
      'with_audit': 'true',
    },
  );

  Future<List<CloudFile>> _listPage(String parentId, {String? filters}) async {
    final files = <CloudFile>[];
    var pageToken = '';
    for (var page = 0; page < 10; page++) {
      final j = await _getJson(
        _filesUri(
          parentId: parentId,
          pageToken: pageToken,
          filters: filters ?? _filters,
        ),
        '读取目录',
      );
      final parsed = parseXunleiFilePage(j);
      files.addAll(parsed.files);
      pageToken = parsed.nextPageToken;
      if (pageToken.isEmpty) break;
    }
    return files;
  }

  @override
  Future<List<CloudFile>> list(String parentId) async {
    await _ensure();
    return _listPage(parentId);
  }

  @override
  Future<List<CloudFile>> search(String keyword) async {
    await _ensure();
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    // Server-side name filter (same filters grammar as listing);
    // parent_id "*" searches across folders on this API family.
    try {
      final filters = jsonEncode({
        'phase': {'eq': 'PHASE_TYPE_COMPLETE'},
        'trashed': {'eq': false},
        'name': {'contains': kw},
      });
      final hits = await _listPage('*', filters: filters);
      if (hits.isNotEmpty) return hits;
    } catch (_) {
      // Fall through to the bounded local walk.
    }
    // Bounded BFS fallback (depth ≤3, ≤24 folders) filtering locally,
    // so search still works if the name filter is rejected/ignored.
    final lower = kw.toLowerCase();
    final results = <CloudFile>[];
    var queue = <(String, int)>[(rootId, 0)];
    var visited = 0;
    while (queue.isNotEmpty && visited < 24 && results.length < 100) {
      final (dirId, depth) = queue.removeAt(0);
      visited++;
      final entries = await _listPage(dirId);
      for (final f in entries) {
        if (f.name.toLowerCase().contains(lower)) results.add(f);
        if (f.isDirectory && depth < 3) queue.add((f.id, depth + 1));
      }
    }
    return results;
  }

  @override
  Future<CloudStream> streamUrl(CloudFile file) async {
    await _ensure();
    // playUsage detail (v0.28.32): usage=PLAY makes the API
    // return medias transcoded links; bare detail often has
    // no link at all for personal files.
    final j = await _getJson(
      xlFileDetailUri(file.id, playUsage: true),
      '获取播放地址',
    );
    var url = xlParseFileLink(j);
    if (url.isEmpty) url = parseXunleiStreamUrl(j);
    if (url.isEmpty) {
      throw Exception('获取播放地址失败：迅雷未返回直链（文件可能未转存完成或受会员限制）');
    }
    return CloudStream(url, {
      'User-Agent': _ua,
      'Referer': 'https://pan.xunlei.com/',
    });
  }

  /// Host share resolution (v0.28.30): guest-list the share,
  /// prefer an entry's own direct link, else restore (transfer)
  /// the chosen file into the user's drive, take its link, then
  /// batch-delete the temporary copy (signed link survives).
  @override
  Future<CloudStream> resolveShare(
    String shareId,
    String code, {
    String fileId = '',
    String fileName = '',
  }) async {
    // Guest chain (v0.28.36): listing is guest-readable and
    // some shares carry a directUrl; only the transfer step
    // needs an account. No usable credential = try guest
    // instead of dead-ending on the login check.
    final guestOnly = !_credential.canCallApi && !_credential.canRefresh;
    if (!guestOnly) await _ensure();
    XlShareEntry? best;
    var bestMatched = false;
    var passCodeToken = '';
    final queue = <(String, List<String>)>[('', const [])];
    var visited = 0;
    while (queue.isNotEmpty && visited < 20 && !bestMatched) {
      final (parentId, ancestors) = queue.removeAt(0);
      visited++;
      var pageToken = '';
      for (var page = 0; page < 10; page++) {
        final uri = parentId.isEmpty
            ? Uri.parse(xlShareUrl).replace(
                queryParameters: xlShareQuery(
                  shareId: shareId,
                  passCode: code,
                  pageToken: pageToken,
                ),
              )
            : Uri.parse(xlShareDetailUrl).replace(
                queryParameters: xlShareDetailQuery(
                  shareId: shareId,
                  parentId: parentId,
                  passCodeToken: passCodeToken,
                  pageToken: pageToken,
                ),
              );
        // Guest headers for listing: a stale Bearer makes the
        // share endpoint answer unauthenticated.
        final j = await _callJson('GET', uri, '迅雷分享解析', guest: true);
        final parsed = xlParseSharePage(j);
        if (parsed.passCodeToken.isNotEmpty) {
          passCodeToken = parsed.passCodeToken;
        }
        if (parsed.isPassCodeProblem && parsed.entries.isEmpty) {
          throw Exception(
            parsed.status == XlShareStatus.passCodeError
                ? '迅雷分享提取码错误'
                : '迅雷分享需要提取码',
          );
        }
        for (final e in parsed.entries) {
          if (e.isDirectory) {
            queue.add((e.id, [...ancestors, e.id]));
          } else {
            final f = CloudFile(
              id: e.id,
              name: e.name,
              isDirectory: false,
              size: e.size,
            );
            // Episode matching (v0.28.36), same rule as 123:
            // exact fileId > fileName > largest video.
            if (fileId.isNotEmpty && e.id == fileId) {
              best = e;
              bestMatched = true;
              _shareAncestors = ancestors;
            } else if (!bestMatched &&
                fileName.isNotEmpty &&
                (e.name == fileName || e.name.contains(fileName))) {
              best = e;
              bestMatched = true;
              _shareAncestors = ancestors;
            } else if (f.isVideo &&
                !bestMatched &&
                (best == null || e.size > best.size)) {
              best = e;
              _shareAncestors = ancestors;
            }
          }
        }
        pageToken = parsed.nextPageToken;
        if (pageToken.isEmpty) break;
      }
    }
    if (best == null) {
      throw Exception('迅雷分享里没有可播放的视频文件（或提取码错误）');
    }
    final chosen = best;
    if (chosen.directUrl.isNotEmpty) {
      return CloudStream(chosen.directUrl, {
        'User-Agent': _ua,
        'Referer': 'https://pan.xunlei.com/',
      });
    }
    if (guestOnly) {
      throw Exception('迅雷分享需要登录后转存取直链，请到网盘页登录迅雷后重试');
    }
    // Transfer into own drive, then link + cleanup.
    final rj = await _callJson(
      'POST',
      Uri.parse(xlShareRestoreUrl),
      '迅雷分享转存',
      body: jsonEncode(
        xlRestoreBody(
          shareId: shareId,
          passCodeToken: passCodeToken,
          fileIds: [chosen.id],
          ancestorIds: _shareAncestors,
        ),
      ),
    );
    var restored = xlParseRestore(rj);
    var restoredId = restored.restoredIdFor(chosen.id);
    if (restoredId.isEmpty && restored.taskId.isNotEmpty) {
      for (var i = 0; i < 20 && restoredId.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 800));
        final tj = await _callJson('GET', xlTaskUri(restored.taskId), '迅雷分享转存');
        final task = xlParseTask(tj);
        if (task.isFailed) {
          throw Exception(
            '迅雷分享转存失败${task.message.isEmpty ? '' : '：${task.message}'}',
          );
        }
        restoredId =
            task.traceFileIds[chosen.id] ??
            (task.restoredIds.isNotEmpty
                ? task.restoredIds.first
                : task.fileId);
        if (task.isDone && restoredId.isEmpty) break;
      }
    }
    if (restoredId.isEmpty) {
      throw Exception('迅雷分享转存未返回文件（空间不足或分享已失效），请稍后重试');
    }
    try {
      final dj = await _callJson(
        'GET',
        xlFileDetailUri(restoredId, playUsage: true),
        '获取播放地址',
      );
      final url = xlParseFileLink(dj);
      if (url.isEmpty) throw Exception('获取播放地址失败：迅雷未返回直链');
      return CloudStream(url, {
        'User-Agent': _ua,
        'Referer': 'https://pan.xunlei.com/',
      });
    } finally {
      // Temporary transfer cleanup; failure only leaves a copy
      // in the user's drive, never blocks playback.
      try {
        await _callJson(
          'POST',
          Uri.parse(xlBatchDeleteUrl),
          '清理转存文件',
          body: jsonEncode(xlBatchDeleteBody([restoredId])),
        );
      } catch (_) {}
    }
  }

  List<String> _shareAncestors = const [];
}

// ---------------------------------------------------------------- UC
/// UC 网盘 (drive.uc.cn) web API — same clouddrive family as Quark.
///
/// Public shape (PC web client; OpenList/AList uc driver and recent
/// quark-uc tooling): base `https://pc-api.uc.cn/1/clouddrive`
/// (older host `drive.uc.cn/1/clouddrive` kept as fallback), query
/// `pr=UCBrowser&fr=pc`, Cookie auth (`__puus`/`__pus` session).
/// - `GET /config` → `{status:200, data:{nickname,…}}`
/// - `GET /file/sort?pdir_fid=&_page=&_size=&_sort=…`
///   → `{data:{list:[{fid,file_name,dir,file_type,size}]}}`, root `0`
/// - `GET /file/search?q=&_page=&_size=`
/// - `POST /file/download {fids:[…]}` → `{data:[{download_url}]}`
/// Share links: `https://drive.uc.cn/s/<id>` (see pan_share.dart).
/// Unverified against a live account; failures surface readably.
List<CloudFile> parseUcFiles(Map<String, dynamic> j) {
  final list = (j['data'] as Map?)?['list'] as List? ?? const [];
  return [
    for (final e in list.whereType<Map>())
      if (_xlStr(e['fid']).isNotEmpty)
        CloudFile(
          id: _xlStr(e['fid']),
          name: _xlStr(e['file_name']),
          isDirectory: e['dir'] == true || e['file_type'] == 0,
          size: e['size'] is num
              ? (e['size'] as num).toInt()
              : int.tryParse(_xlStr(e['size'])) ?? 0,
        ),
  ];
}

class UcDriver extends CloudDriver {
  UcDriver(super.account, [super.client]);

  static const _bases = [
    'https://pc-api.uc.cn/1/clouddrive',
    'https://drive.uc.cn/1/clouddrive',
  ];
  static const _q = 'pr=UCBrowser&fr=pc';

  @override
  String get rootId => '0';

  @override
  String get userAgent => ucUa;

  Map<String, String> get _h => {
    ...cookieHeaders,
    'Referer': 'https://drive.uc.cn/',
    'Origin': 'https://drive.uc.cn',
  };

  /// Tries the current PC API host, then the older drive host.
  /// A host only falls through on transport/HTTP failure; a parsed
  /// business error from the last host is reported, never hidden.
  Future<Map<String, dynamic>> _call(
    String method,
    String path,
    String what, {
    Object? body,
  }) async {
    Object? lastError;
    for (final base in _bases) {
      try {
        final r = await req(
          method,
          Uri.parse('$base$path'),
          headers: {
            ..._h,
            if (body != null) 'Content-Type': 'application/json',
          },
          body: body,
        );
        Map<String, dynamic> j = {};
        try {
          final decoded = jsonDecode(
            utf8.decode(r.bodyBytes, allowMalformed: true),
          );
          if (decoded is Map) j = decoded.cast<String, dynamic>();
        } catch (_) {}
        if (r.statusCode < 400 && j.isNotEmpty) return j;
        final detail = _xlStr(j['message'] ?? j['msg']);
        lastError = Exception(
          r.statusCode == 401 || r.statusCode == 403
              ? '$what失败：UC 网盘 Cookie 无效或已过期，请重新登录'
                    '${detail.isEmpty ? '' : '（$detail）'}'
              : '$what失败：HTTP ${r.statusCode}'
                    '${detail.isEmpty ? '' : '，$detail'}',
        );
      } catch (e) {
        lastError = e;
      }
    }
    throw lastError ?? Exception('$what失败：UC 网盘接口无响应');
  }

  void _checkOk(Map<String, dynamic> j, String what) {
    if (j['status'] == 200 || j['code'] == 0) return;
    final detail = _xlStr(j['message'] ?? j['msg']);
    throw Exception(
      '$what失败：${detail.isEmpty ? 'UC 网盘 Cookie 无效或已过期，请重新登录' : detail}',
    );
  }

  @override
  Future<CloudAccount> login() async {
    final j = await _call('GET', '/config?$_q', 'UC 网盘登录');
    _checkOk(j, 'UC 网盘登录');
    final data = j['data'];
    final nick = data is Map
        ? _xlStr(data['nickname'] ?? data['nick_name'])
        : '';
    if (nick.isNotEmpty) account = account.copyWith(displayName: nick);
    return account;
  }

  @override
  Future<List<CloudFile>> list(String parentId) async {
    final files = <CloudFile>[];
    for (var page = 1; page <= 10; page++) {
      final j = await _call(
        'GET',
        '/file/sort?$_q&pdir_fid=$parentId&_page=$page&_size=100'
            '&_sort=file_type:asc,updated_at:desc',
        '读取目录',
      );
      _checkOk(j, '读取目录');
      final pageFiles = parseUcFiles(j);
      files.addAll(pageFiles);
      if (pageFiles.length < 100) break;
    }
    return files;
  }

  @override
  Future<List<CloudFile>> search(String keyword) async {
    final j = await _call(
      'GET',
      '/file/search?$_q&q=${Uri.encodeQueryComponent(keyword)}'
          '&_page=1&_size=100',
      '搜索',
    );
    _checkOk(j, '搜索');
    return parseUcFiles(j);
  }

  @override
  Future<CloudStream> streamUrl(CloudFile file) async {
    final j = await _call(
      'POST',
      '/file/download?$_q',
      '获取播放地址',
      body: jsonEncode({
        'fids': [file.id],
      }),
    );
    _checkOk(j, '获取播放地址');
    final data = j['data'] as List? ?? const [];
    final url = data.isNotEmpty && data.first is Map
        ? _xlStr((data.first as Map)['download_url'])
        : '';
    if (url.isEmpty) {
      throw Exception(
        '获取播放地址失败：UC 未返回直链（文件可能受会员/风控限制）'
        '${_xlStr(j['message']).isEmpty ? '' : '：${_xlStr(j['message'])}'}',
      );
    }
    // MisaTV uc_native: direct stream needs Cookie + Referer + UA.
    return CloudStream(url, {
      'User-Agent': ucUa,
      'Cookie': account.credential,
      'Referer': 'https://drive.uc.cn/',
    });
  }

  @override
  Future<CloudStream> resolveShare(
    String shareId,
    String code, {
    String fileId = '',
    String fileName = '',
  }) async {
    final tj = await _call(
      'POST',
      '/share/sharepage/token?$_q',
      'UC 分享解析',
      body: jsonEncode({'pwd_id': shareId, 'passcode': code}),
    );
    final stoken = (tj['data'] as Map?)?['stoken']?.toString() ?? '';
    if (stoken.isEmpty) {
      throw Exception('UC 分享解析失败：${tj['message'] ?? '分享不存在或提取码错误'}');
    }
    ({CloudFile file, String token, String parent})? best;
    final queue = <String>['0'];
    var visited = 0;
    while (queue.isNotEmpty && visited < 20) {
      final parent = queue.removeAt(0);
      visited++;
      final j = await _call(
        'GET',
        '/share/sharepage/detail?$_q&pwd_id=$shareId'
            '&stoken=${Uri.encodeQueryComponent(stoken)}'
            '&pdir_fid=$parent&force=0&_page=1&_size=100'
            '&_sort=file_type:asc,file_name:asc',
        'UC 分享解析',
      );
      final list = (j['data'] as Map?)?['list'] as List? ?? const [];
      for (final e in list.whereType<Map>()) {
        final f = CloudFile(
          id: e['fid'].toString(),
          name: e['file_name'].toString(),
          isDirectory: e['dir'] == true || e['file_type'] == 0,
          size: (e['size'] as num?)?.toInt() ?? 0,
        );
        if (f.isDirectory) {
          queue.add(f.id);
        } else if (f.isVideo && (best == null || f.size > best.file.size)) {
          best = (
            file: f,
            token: e['share_fid_token']?.toString() ?? '',
            parent: parent,
          );
        }
      }
    }
    if (best == null) throw Exception('UC 分享里没有可播放的视频文件');
    // Direct share download first (small files), transfer as fallback.
    try {
      final j = await _call(
        'POST',
        '/file/download?$_q',
        'UC 分享解析',
        body: jsonEncode({
          'fids': [best.file.id],
          'fid_token_list': [best.token],
          'pwd_id': shareId,
          'stoken': stoken,
        }),
      );
      final data = j['data'] as List? ?? const [];
      final url = data.isNotEmpty && data.first is Map
          ? _xlStr((data.first as Map)['download_url'])
          : '';
      if (url.isNotEmpty) {
        return CloudStream(url, {
          'User-Agent': ucUa,
          'Cookie': account.credential,
          'Referer': 'https://drive.uc.cn/',
        });
      }
    } catch (_) {
      // fall through to transfer
    }
    final sj = await _call(
      'POST',
      '/share/sharepage/save?$_q',
      'UC 转存',
      body: jsonEncode({
        'fid_list': [best.file.id],
        'fid_token_list': [best.token],
        'to_pdir_fid': '0',
        'pwd_id': shareId,
        'stoken': stoken,
        'pdir_fid': best.parent,
        'scene': 'link',
      }),
    );
    final taskId = (sj['data'] as Map?)?['task_id']?.toString() ?? '';
    if (taskId.isEmpty) {
      throw Exception('UC 转存失败：${sj['message'] ?? '未知错误'}');
    }
    var savedId = '';
    for (var i = 0; i < 15 && savedId.isEmpty; i++) {
      final j = await _call(
        'GET',
        '/task?$_q&task_id=$taskId&retry_index=$i',
        'UC 转存',
      );
      final data = j['data'] as Map? ?? const {};
      final saveAs = data['save_as'] as Map? ?? const {};
      final fids = saveAs['save_as_top_fids'] as List? ?? const [];
      if (fids.isNotEmpty) savedId = fids.first.toString();
      if (savedId.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 800));
      }
    }
    if (savedId.isEmpty) throw Exception('UC 转存超时，请稍后到网盘页查看');
    return streamUrl(
      CloudFile(id: savedId, name: best.file.name, isDirectory: false),
    );
  }
}

// ---------------------------------------------------------------- 哔哩哔哩
/// 哔哩哔哩 (bilibili.com) — not a drive. Cookie login (SESSDATA),
/// then: root = 收藏夹 / 历史记录 folders, search = video search,
/// streamUrl = playurl direct link (mp4 `durl`, single file).
///
/// Public web API shape (bilibili-API-collect docs):
/// - `GET api.bilibili.com/x/web-interface/nav`
///   → `{code:0,data:{isLogin,uname,mid,wbi_img:{img_url,sub_url}}}`
/// - `GET /x/v3/fav/folder/created/list-all?up_mid=`
///   → `{data:{list:[{id,title,media_count}]}}`
/// - `GET /x/v3/fav/resource/list?media_id=&pn=&ps=&platform=web`
///   → `{data:{medias:[{title,bvid/duration,upper:{name}}]}}`
/// - `GET /x/web-interface/history/cursor?ps=&type=archive`
///   → `{data:{list:[{title,history:{bvid,cid,business}}]}}`
/// - WBI-signed `GET /x/web-interface/wbi/search/type`
///   `?search_type=video&keyword=` → `{data:{result:[{bvid,title}]}}`
/// - `GET /x/web-interface/view?bvid=` → `{data:{cid,pages:[…]}}`
/// - WBI-signed `GET /x/player/wbi/playurl?bvid=&cid=&qn=&fnval=1`
///   → `{data:{durl:[{url,backup_url}]}}` (fnval=1 = mp4 single file;
///   DASH fnval=16 splits audio/video, which we don't mux).
/// Limits, honestly: 番剧/影视 (PGC) not supported; multi-P videos
/// play the recorded/first P only; mp4 quality is whatever the
/// account is entitled to (大会员画质需大会员); search/playurl may
/// hit -412 风控, surfaced as a readable error.

/// Pure-Dart MD5 (no crypto dependency in pubspec), for WBI signing.
String md5Hex(String input) {
  const s = [
    7,
    12,
    17,
    22,
    7,
    12,
    17,
    22,
    7,
    12,
    17,
    22,
    7,
    12,
    17,
    22,
    5,
    9,
    14,
    20,
    5,
    9,
    14,
    20,
    5,
    9,
    14,
    20,
    5,
    9,
    14,
    20,
    4,
    11,
    16,
    23,
    4,
    11,
    16,
    23,
    4,
    11,
    16,
    23,
    4,
    11,
    16,
    23,
    6,
    10,
    15,
    21,
    6,
    10,
    15,
    21,
    6,
    10,
    15,
    21,
    6,
    10,
    15,
    21,
  ];
  const k = [
    0xd76aa478,
    0xe8c7b756,
    0x242070db,
    0xc1bdceee,
    0xf57c0faf,
    0x4787c62a,
    0xa8304613,
    0xfd469501,
    0x698098d8,
    0x8b44f7af,
    0xffff5bb1,
    0x895cd7be,
    0x6b901122,
    0xfd987193,
    0xa679438e,
    0x49b40821,
    0xf61e2562,
    0xc040b340,
    0x265e5a51,
    0xe9b6c7aa,
    0xd62f105d,
    0x02441453,
    0xd8a1e681,
    0xe7d3fbc8,
    0x21e1cde6,
    0xc33707d6,
    0xf4d50d87,
    0x455a14ed,
    0xa9e3e905,
    0xfcefa3f8,
    0x676f02d9,
    0x8d2a4c8a,
    0xfffa3942,
    0x8771f681,
    0x6d9d6122,
    0xfde5380c,
    0xa4beea44,
    0x4bdecfa9,
    0xf6bb4b60,
    0xbebfbc70,
    0x289b7ec6,
    0xeaa127fa,
    0xd4ef3085,
    0x04881d05,
    0xd9d4d039,
    0xe6db99e5,
    0x1fa27cf8,
    0xc4ac5665,
    0xf4292244,
    0x432aff97,
    0xab9423a7,
    0xfc93a039,
    0x655b59c3,
    0x8f0ccc92,
    0xffeff47d,
    0x85845dd1,
    0x6fa87e4f,
    0xfe2ce6e0,
    0xa3014314,
    0x4e0811a1,
    0xf7537e82,
    0xbd3af235,
    0x2ad7d2bb,
    0xeb86d391,
  ];
  final bytes = <int>[...utf8.encode(input), 0x80];
  while (bytes.length % 64 != 56) {
    bytes.add(0);
  }
  final bitLen = utf8.encode(input).length * 8;
  for (var i = 0; i < 8; i++) {
    bytes.add((bitLen >> (8 * i)) & 0xff);
  }
  var a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476;
  int rot(int x, int n) => ((x << n) | (x >> (32 - n))) & 0xffffffff;
  for (var chunk = 0; chunk < bytes.length; chunk += 64) {
    final m = List<int>.generate(16, (i) {
      final o = chunk + i * 4;
      return bytes[o] |
          (bytes[o + 1] << 8) |
          (bytes[o + 2] << 16) |
          (bytes[o + 3] << 24);
    });
    var a = a0, b = b0, c = c0, d = d0;
    for (var i = 0; i < 64; i++) {
      final int f;
      final int g;
      if (i < 16) {
        f = (b & c) | (~b & d);
        g = i;
      } else if (i < 32) {
        f = (d & b) | (~d & c);
        g = (5 * i + 1) % 16;
      } else if (i < 48) {
        f = b ^ c ^ d;
        g = (3 * i + 5) % 16;
      } else {
        f = c ^ (b | ~d);
        g = (7 * i) % 16;
      }
      final tmp = d;
      d = c;
      c = b;
      b = (b + rot((a + f + k[i] + m[g]) & 0xffffffff, s[i])) & 0xffffffff;
      a = tmp;
    }
    a0 = (a0 + a) & 0xffffffff;
    b0 = (b0 + b) & 0xffffffff;
    c0 = (c0 + c) & 0xffffffff;
    d0 = (d0 + d) & 0xffffffff;
  }
  String hex(int v) => [
    for (var i = 0; i < 4; i++)
      ((v >> (8 * i)) & 0xff).toRadixString(16).padLeft(2, '0'),
  ].join();
  return '${hex(a0)}${hex(b0)}${hex(c0)}${hex(d0)}';
}

/// WBI mixin key from nav's img/sub keys (fixed permutation table
/// from the public WBI signing scheme).
String biliMixinKey(String imgKey, String subKey) {
  const perm = [
    46,
    47,
    18,
    2,
    53,
    8,
    23,
    32,
    15,
    50,
    10,
    31,
    58,
    3,
    45,
    35,
    27,
    43,
    5,
    49,
    33,
    9,
    42,
    19,
    29,
    28,
    14,
    39,
    12,
    38,
    41,
    13,
    37,
    48,
    7,
    16,
    24,
    55,
    40,
    61,
    26,
    17,
    0,
    1,
    60,
    51,
    30,
    4,
    22,
    25,
    54,
    21,
    56,
    59,
    6,
    63,
    57,
    62,
    11,
    36,
    20,
    34,
    44,
    52,
  ];
  final raw = imgKey + subKey;
  if (raw.length < 64) return '';
  return [for (final i in perm) raw[i]].join().substring(0, 32);
}

/// Signs [params] per WBI: adds wts, sorts keys, strips `!'()*`
/// from values, md5(query + mixinKey) as w_rid.
Map<String, String> biliWbiSign(
  Map<String, String> params,
  String mixinKey, {
  int? wts,
}) {
  final signed = {
    ...params,
    'wts': '${wts ?? DateTime.now().millisecondsSinceEpoch ~/ 1000}',
  };
  final keys = signed.keys.toList()..sort();
  final query = keys
      .map(
        (key) =>
            '$key=${Uri.encodeQueryComponent(signed[key]!.replaceAll(RegExp(r"[!\'()*]"), ''))}',
      )
      .join('&');
  return {...signed, 'w_rid': md5Hex('$query$mixinKey')};
}

String biliCleanTitle(String raw) => raw
    .replaceAll(RegExp(r'<[^>]+>'), '')
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .trim();

/// Video file id: `BV…` / `BV…:cid` / `av<aid>` / `av<aid>:cid`.
CloudFile _biliVideo(String id, String title) =>
    CloudFile(id: id, name: biliCleanTitle(title), isDirectory: false);

List<CloudFile> parseBiliHistory(Map<String, dynamic> j) {
  final list = (j['data'] as Map?)?['list'] as List? ?? const [];
  final out = <CloudFile>[];
  for (final e in list.whereType<Map>()) {
    final history = e['history'] is Map ? e['history'] as Map : const {};
    final bvid = _xlStr(history['bvid']);
    if (bvid.isEmpty) continue; // 番剧/直播/专栏等非投稿视频跳过
    final cid = _xlStr(history['cid']);
    out.add(_biliVideo(cid.isEmpty ? bvid : '$bvid:$cid', _xlStr(e['title'])));
  }
  return out;
}

List<CloudFile> parseBiliFavFolders(Map<String, dynamic> j) {
  final list = (j['data'] as Map?)?['list'] as List? ?? const [];
  return [
    for (final e in list.whereType<Map>())
      if (_xlStr(e['id']).isNotEmpty)
        CloudFile(
          id: 'fav:${_xlStr(e['id'])}',
          name:
              '${_xlStr(e['title'])}'
              '${e['media_count'] is num ? '（${e['media_count']}）' : ''}',
          isDirectory: true,
        ),
  ];
}

List<CloudFile> parseBiliFavResources(Map<String, dynamic> j) {
  final medias = (j['data'] as Map?)?['medias'] as List? ?? const [];
  final out = <CloudFile>[];
  for (final e in medias.whereType<Map>()) {
    final bvid = _xlStr(e['bvid'] ?? e['bv_id']);
    final id = bvid.isNotEmpty
        ? bvid
        : (_xlStr(e['id']).isNotEmpty ? 'av${_xlStr(e['id'])}' : '');
    if (id.isEmpty) continue;
    out.add(_biliVideo(id, _xlStr(e['title'])));
  }
  return out;
}

List<CloudFile> parseBiliSearchResults(Map<String, dynamic> j) {
  final result = (j['data'] as Map?)?['result'] as List? ?? const [];
  return [
    for (final e in result.whereType<Map>())
      if (_xlStr(e['bvid']).isNotEmpty)
        _biliVideo(_xlStr(e['bvid']), _xlStr(e['title'])),
  ];
}

/// mp4 direct link from a playurl response; '' when only DASH or
/// nothing playable came back.
String parseBiliPlayUrl(Map<String, dynamic> j) {
  final durl = (j['data'] as Map?)?['durl'] as List? ?? const [];
  for (final e in durl.whereType<Map>()) {
    final url = _xlStr(e['url']);
    if (url.startsWith('http')) return url;
    final backup = e['backup_url'] as List? ?? const [];
    for (final b in backup) {
      if (_xlStr(b).startsWith('http')) return _xlStr(b);
    }
  }
  return '';
}

class BilibiliDriver extends CloudDriver {
  BilibiliDriver(super.account, [super.client]);

  static const _api = 'https://api.bilibili.com';

  @override
  String get rootId => 'root';

  Map<String, String> get _h => {
    ...cookieHeaders,
    'Referer': 'https://www.bilibili.com/',
    'Origin': 'https://www.bilibili.com',
  };

  Future<Map<String, dynamic>> _get(
    String path,
    Map<String, String> params,
    String what,
  ) async {
    final uri = Uri.parse('$_api$path').replace(queryParameters: params);
    final r = await req('GET', uri, headers: _h);
    Map<String, dynamic> j = {};
    try {
      final decoded = jsonDecode(
        utf8.decode(r.bodyBytes, allowMalformed: true),
      );
      if (decoded is Map) j = decoded.cast<String, dynamic>();
    } catch (_) {}
    final code = j['code'];
    if (r.statusCode >= 400 || (code is num && code != 0)) {
      final detail = _xlStr(j['message'] ?? j['msg']);
      throw Exception(switch (code) {
        -101 => '$what失败：哔哩哔哩未登录或 Cookie 已过期（需含 SESSDATA），请重新登录',
        -412 => '$what失败：被哔哩哔哩风控拦截（-412），请稍后再试或重新登录',
        -404 => '$what失败：内容不存在或已失效（-404）',
        _ =>
          '$what失败：${detail.isEmpty ? 'HTTP ${r.statusCode}' : detail}'
              '${code is num ? '（code $code）' : ''}',
      });
    }
    return j;
  }

  String get _mid {
    final cached = account.extra['mid'] ?? '';
    if (cached.isNotEmpty) return cached;
    final m = RegExp(r'(?:^|;\s*)DedeUserID=([^;]+)')
        .firstMatch(account.credential);
    return m?.group(1)?.trim() ?? '';
  }

  Future<Map<String, dynamic>> _nav() =>
      _get('/x/web-interface/nav', const {}, '哔哩哔哩登录');

  void _cacheNav(Map<String, dynamic> j) {
    final data = j['data'] is Map ? j['data'] as Map : const {};
    final wbi = data['wbi_img'] is Map ? data['wbi_img'] as Map : const {};
    String keyOf(Object? url) {
      final name = _xlStr(url).split('/').last;
      return name.contains('.') ? name.split('.').first : name;
    }

    account = account.copyWith(
      displayName: _xlStr(data['uname']).isNotEmpty
          ? _xlStr(data['uname'])
          : account.displayName,
      extra: {
        ...account.extra,
        if (_xlStr(data['mid']).isNotEmpty) 'mid': _xlStr(data['mid']),
        if (keyOf(wbi['img_url']).isNotEmpty)
          'wbiImgKey': keyOf(wbi['img_url']),
        if (keyOf(wbi['sub_url']).isNotEmpty)
          'wbiSubKey': keyOf(wbi['sub_url']),
      },
    );
  }

  @override
  Future<CloudAccount> login() async {
    final j = await _nav();
    final data = j['data'] is Map ? j['data'] as Map : const {};
    if (data['isLogin'] != true) {
      throw Exception('哔哩哔哩登录失败：Cookie 无效或已过期（需含 SESSDATA），请重新登录');
    }
    _cacheNav(j);
    return account;
  }

  Future<String> _mixinKey() async {
    var img = account.extra['wbiImgKey'] ?? '';
    var sub = account.extra['wbiSubKey'] ?? '';
    if (img.isEmpty || sub.isEmpty) {
      _cacheNav(await _nav());
      img = account.extra['wbiImgKey'] ?? '';
      sub = account.extra['wbiSubKey'] ?? '';
    }
    return biliMixinKey(img, sub);
  }

  @override
  Future<List<CloudFile>> list(String parentId) async {
    switch (parentId) {
      case 'root':
        return const [
          CloudFile(id: 'fav', name: '我的收藏夹', isDirectory: true),
          CloudFile(id: 'history', name: '历史记录', isDirectory: true),
        ];
      case 'fav':
        if (_mid.isEmpty) await login();
        final j = await _get('/x/v3/fav/folder/created/list-all', {
          'up_mid': _mid,
        }, '读取收藏夹');
        return parseBiliFavFolders(j);
      case 'history':
        final j = await _get('/x/web-interface/history/cursor', {
          'ps': '30',
          'type': 'archive',
        }, '读取历史记录');
        return parseBiliHistory(j);
      default:
        if (parentId.startsWith('fav:')) {
          final mediaId = parentId.substring(4);
          final files = <CloudFile>[];
          for (var pn = 1; pn <= 5; pn++) {
            final j = await _get('/x/v3/fav/resource/list', {
              'media_id': mediaId,
              'pn': '$pn',
              'ps': '20',
              'platform': 'web',
              'order': 'mtime',
              'type': '0',
              'tid': '0',
              'keyword': '',
            }, '读取收藏夹');
            final page = parseBiliFavResources(j);
            files.addAll(page);
            if (page.length < 20) break;
          }
          return files;
        }
        throw Exception('未知的哔哩哔哩目录：$parentId');
    }
  }

  @override
  Future<List<CloudFile>> search(String keyword) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final bv = RegExp(r'BV[0-9A-Za-z]{10}').firstMatch(kw)?.group(0);
    if (bv != null) return [_biliVideo(bv, bv)];
    final av = RegExp(r'^(?:av)?(\d{4,})$').firstMatch(kw)?.group(1);
    if (av != null && kw.toLowerCase().startsWith('av')) {
      return [_biliVideo('av$av', 'av$av')];
    }
    final params = {
      'search_type': 'video',
      'keyword': kw,
      'page': '1',
      'page_size': '30',
    };
    try {
      final mixin = await _mixinKey();
      if (mixin.isEmpty) throw Exception('WBI 密钥获取失败');
      final j = await _get(
        '/x/web-interface/wbi/search/type',
        biliWbiSign(params, mixin),
        '搜索',
      );
      return parseBiliSearchResults(j);
    } catch (wbiError) {
      // Older unsigned route as a fallback; report the WBI error
      // if both fail (it is usually the informative one, e.g. -412).
      try {
        final j = await _get('/x/web-interface/search/type', params, '搜索');
        return parseBiliSearchResults(j);
      } catch (_) {
        throw wbiError;
      }
    }
  }

  @override
  Future<CloudStream> streamUrl(CloudFile file) async {
    final parts = file.id.split(':');
    final vid = parts.first;
    var cid = parts.length > 1 ? parts[1] : '';
    final isAv = vid.toLowerCase().startsWith('av');
    final idParams = isAv ? {'aid': vid.substring(2)} : {'bvid': vid};
    if (cid.isEmpty) {
      final j = await _get('/x/web-interface/view', idParams, '获取视频信息');
      final data = j['data'] is Map ? j['data'] as Map : const {};
      cid = _xlStr(data['cid']);
      if (cid.isEmpty) {
        final pages = data['pages'] as List? ?? const [];
        if (pages.isNotEmpty && pages.first is Map) {
          cid = _xlStr((pages.first as Map)['cid']);
        }
      }
      if (cid.isEmpty) {
        throw Exception('获取播放地址失败：没拿到视频 cid（可能是番剧/付费内容，暂不支持）');
      }
    }
    Object? lastError;
    // WBI playurl at descending quality, then the unsigned route.
    final attempts = <Future<Map<String, dynamic>> Function()>[
      for (final qn in ['80', '64'])
        () async => _get(
          '/x/player/wbi/playurl',
          biliWbiSign({
            ...idParams,
            'cid': cid,
            'qn': qn,
            'fnval': '1',
            'fourk': '1',
            'platform': 'html5',
          }, await _mixinKey()),
          '获取播放地址',
        ),
      () => _get('/x/player/playurl', {
        ...idParams,
        'cid': cid,
        'qn': '80',
        'fnval': '1',
        'platform': 'html5',
      }, '获取播放地址'),
    ];
    for (final attempt in attempts) {
      try {
        final url = parseBiliPlayUrl(await attempt());
        if (url.isNotEmpty) {
          return CloudStream(url, {
            'User-Agent': _ua,
            'Referer': 'https://www.bilibili.com/',
            'Cookie': account.credential,
          });
        }
        lastError = Exception('哔哩哔哩未返回 mp4 直链（可能只有 DASH 或需大会员）');
      } catch (e) {
        lastError = e;
      }
    }
    throw lastError ?? Exception('获取播放地址失败');
  }
}

// ---------------------------------------------------------------- 光鸭
/// 光鸭云盘 (guangyapan.com, 迅雷旗下) — EXPERIMENTAL.
///
/// v0.28.28: login is the two-step SMS flow against
/// account.guangyapan.com (see GuangyaSmsLogin in cloud_sms.dart;
/// interface facts aligned with the OpenList guangyapan driver,
/// AGPL — re-implemented, see THIRD-PARTY-NOTICES.md). There is
/// no device-code authorization and no web login page — the
/// www root is a download-App page, which is where the former
/// device-code attempt landed the user. Token paste stays as an
/// advanced fallback; refresh presents the same X-Device-*
/// identity the SMS login minted.
/// - `POST api.guangyapan.com/userres/v1/file/get_file_list`
///   `{parentId,page,pageSize}` → `{code:0,data:{fileList:[…],total}}`
///   (OpenList's biz identity uses `/nd.bizuserres.s/v1/file/…` with
///   `data.list`; both response shapes are parsed, both paths tried.)
/// - `POST /userres/v1/get_res_download_url {fileId}`
///   → `{data:{signedURL}}`
/// - File item: `{fileId,name,size,resType}` with resType 2 = folder
///   (biz shape capitalises: FileID/FileName/ResType).
/// - No documented search endpoint: bounded local BFS like Xunlei.
/// Share links: `https://www.guangyapan.com/s/<id>_<token>`
/// (see pan_share.dart). Note OpenList's warning that distribution
/// use can get Guangya accounts closed; this is own-account playback.
/// Guangya web client id (the same public client the former
/// device-code attempt used; SMS login in cloud_sms.dart and
/// token refresh both present it).
const guangyaClientId = 'aMe-8VSlkrbQXpUR';

/// account.guangyapan.com request identity (v0.28.28, interface
/// facts aligned with the OpenList guangyapan driver, AGPL —
/// re-implemented here, see THIRD-PARTY-NOTICES.md): the account
/// API expects the X-Device-* / X-Client-* header set with
/// X-Device-Sign `wdi10.<device_id>` (32-hex device id).
Map<String, String> guangyaAccountHeaders({
  required String deviceId,
  String clientId = guangyaClientId,
  String captchaToken = '',
}) => {
  'Accept': 'application/json, text/plain, */*',
  'Content-Type': 'application/json',
  'X-Device-Model': 'chrome%2F147.0.0.0',
  'X-Device-Name': 'PC-Chrome',
  'X-Device-Sign': 'wdi10.$deviceId',
  'X-Net-Work-Type': 'NONE',
  'X-OS-Version': 'MacIntel',
  'X-Platform-Version': '1',
  'X-Protocol-Version': '301',
  'X-Provider-Name': 'NONE',
  'X-SDK-Version': '9.0.2',
  'X-Client-Id': clientId,
  'X-Client-Version': '0.0.1',
  'X-Device-Id': deviceId,
  if (captchaToken.isNotEmpty) 'X-Captcha-Token': captchaToken,
};

class GuangyaCredential {
  const GuangyaCredential({
    this.accessToken = '',
    this.refreshToken = '',
    this.clientId = '',
    this.deviceId = '',
    this.cookie = '',
  });

  final String accessToken;
  final String refreshToken;
  final String clientId;
  final String deviceId;
  final String cookie;

  bool get canCallApi => accessToken.isNotEmpty || cookie.isNotEmpty;
  bool get canRefresh => refreshToken.isNotEmpty && clientId.isNotEmpty;

  GuangyaCredential copyWith({
    String? accessToken,
    String? refreshToken,
    String? clientId,
    String? deviceId,
    String? cookie,
  }) => GuangyaCredential(
    accessToken: accessToken ?? this.accessToken,
    refreshToken: refreshToken ?? this.refreshToken,
    clientId: clientId ?? this.clientId,
    deviceId: deviceId ?? this.deviceId,
    cookie: cookie ?? this.cookie,
  );

  String encode() => jsonEncode({
    if (accessToken.isNotEmpty) 'access_token': accessToken,
    if (refreshToken.isNotEmpty) 'refresh_token': refreshToken,
    if (clientId.isNotEmpty) 'client_id': clientId,
    if (deviceId.isNotEmpty) 'device_id': deviceId,
    if (cookie.isNotEmpty) 'cookie': cookie,
  });
}

/// Parses pasted / page-extracted Guangya credentials: normalized
/// JSON, a raw credentials object, `Authorization:`/`Cookie:` header
/// lines, a Cookie string (token fields extracted when present), or
/// a bare token (≥100 chars = access_token, shorter = refresh_token,
/// matching the Python client's heuristic).
GuangyaCredential parseGuangyaCredential(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return const GuangyaCredential();
  if (text.startsWith('{')) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        String pick(List<String> keys) {
          for (final key in keys) {
            final v = _xlStr(decoded[key]);
            if (v.isNotEmpty) return v;
          }
          return '';
        }

        var access = _xlStripBearer(
          pick(['access_token', 'accessToken', 'authorization']),
        );
        final cookie = pick(['cookie']);
        if (access.isEmpty && cookie.isNotEmpty) {
          access = _guangyaCookieFields(cookie)['access_token'] ?? '';
        }
        return GuangyaCredential(
          accessToken: access,
          refreshToken: pick(['refresh_token', 'refreshToken']),
          clientId: pick(['client_id', 'clientId']),
          deviceId: pick(['device_id', 'deviceId', 'deviceid']),
          cookie: cookie,
        );
      }
    } catch (_) {}
  }
  var access = '';
  var cookie = '';
  final rest = <String>[];
  for (final line in text.split(RegExp(r'[\r\n]+'))) {
    final l = line.trim();
    final lower = l.toLowerCase();
    if (lower.startsWith('authorization:')) {
      access = _xlStripBearer(l.substring('authorization:'.length));
    } else if (lower.startsWith('cookie:')) {
      cookie = l.substring('cookie:'.length).trim();
    } else if (l.isNotEmpty) {
      rest.add(l);
    }
  }
  final joined = rest.join(' ');
  if (cookie.isEmpty && joined.contains('=')) cookie = joined;
  if (cookie.isNotEmpty) {
    final fields = _guangyaCookieFields(cookie);
    return GuangyaCredential(
      accessToken: access.isNotEmpty ? access : (fields['access_token'] ?? ''),
      refreshToken: fields['refresh_token'] ?? '',
      clientId: fields['client_id'] ?? '',
      deviceId: fields['device_id'] ?? '',
      cookie: cookie,
    );
  }
  if (access.isNotEmpty) return GuangyaCredential(accessToken: access);
  final token = _xlStripBearer(joined);
  if (token.isEmpty || token.contains(' ')) return const GuangyaCredential();
  return token.length >= 100
      ? GuangyaCredential(accessToken: token)
      : GuangyaCredential(refreshToken: token);
}

Map<String, String> _guangyaCookieFields(String cookie) {
  const aliases = {
    'access_token': 'access_token',
    'authorization': 'access_token',
    'refresh_token': 'refresh_token',
    'client_id': 'client_id',
    'device_id': 'device_id',
    'deviceid': 'device_id',
  };
  final out = <String, String>{};
  for (final part in cookie.split(';')) {
    final eq = part.indexOf('=');
    if (eq <= 0) continue;
    final canonical = aliases[part.substring(0, eq).trim().toLowerCase()];
    if (canonical == null) continue;
    var value = part.substring(eq + 1).trim().trimQuotes();
    try {
      value = Uri.decodeComponent(value);
    } catch (_) {}
    if (canonical == 'access_token') value = _xlStripBearer(value);
    if (value.isNotEmpty) out[canonical] = value;
  }
  return out;
}

/// One page of get_file_list, tolerant of the web (`data.fileList`,
/// camelCase) and biz (`data.list`, PascalCase) shapes.
({List<CloudFile> files, int total}) parseGuangyaFilePage(
  Map<String, dynamic> j,
) {
  final data = j['data'] is Map ? j['data'] as Map : const {};
  final raw =
      data['fileList'] ?? data['list'] ?? data['List'] ?? j['list'] ?? const [];
  final files = <CloudFile>[];
  if (raw is List) {
    for (final e in raw.whereType<Map>()) {
      final id = _xlStr(e['fileId'] ?? e['FileID'] ?? e['id']);
      final name = _xlStr(e['name'] ?? e['fileName'] ?? e['FileName']);
      if (id.isEmpty || name.isEmpty) continue;
      final resType = e['resType'] ?? e['ResType'];
      files.add(
        CloudFile(
          id: id,
          name: name,
          isDirectory:
              resType == 2 ||
              e['isDir'] == true ||
              e['dir'] == true ||
              e['type'] == 'folder',
          size: e['size'] is num
              ? (e['size'] as num).toInt()
              : int.tryParse(_xlStr(e['size'] ?? e['FileSize'])) ?? 0,
        ),
      );
    }
  }
  final total = data['total'] ?? data['Total'];
  return (
    files: files,
    total: total is num ? total.toInt() : int.tryParse(_xlStr(total)) ?? 0,
  );
}

String parseGuangyaStreamUrl(Map<String, dynamic> j) {
  final data = j['data'] is Map ? j['data'] as Map : const {};
  for (final v in [
    data['signedURL'],
    data['downloadUrl'],
    data['download_url'],
    data['url'],
    j['signedURL'],
  ]) {
    final url = _xlStr(v);
    if (url.startsWith('http')) return url;
  }
  return '';
}

bool _guangyaOk(Map<String, dynamic> j) {
  final code = j['code'];
  if (code is num) return code == 0;
  if (_xlStr(j['error']).isNotEmpty) return false;
  return true;
}

String _guangyaError(Map<String, dynamic> j, int status, String what) {
  final detail = _xlStr(
    j['message'] ?? j['msg'] ?? j['error_description'] ?? j['error'],
  );
  if (status == 401 || status == 403) {
    return '$what失败（实验性支持）：光鸭登录凭据无效或已过期，请重新登录'
        '${detail.isEmpty ? '' : '（$detail）'}';
  }
  return '$what失败（实验性支持）：HTTP $status'
      '${detail.isEmpty ? '' : '，$detail'}';
}

class GuangyaDriver extends CloudDriver {
  GuangyaDriver(super.account, [super.client]);

  static const _api = 'https://api.guangyapan.com';
  static const _listPaths = [
    '/userres/v1/file/get_file_list',
    '/nd.bizuserres.s/v1/file/get_file_list',
  ];
  static const _downloadPaths = [
    '/userres/v1/get_res_download_url',
    '/nd.bizuserres.s/v1/get_res_download_url',
  ];

  GuangyaCredential? _cred;

  @override
  String get rootId => '';

  GuangyaCredential get _credential =>
      _cred ??= parseGuangyaCredential(account.credential);

  void _persist() {
    account = account.copyWith(credential: _credential.encode());
  }

  Map<String, String> get _headers => {
    'Content-Type': 'application/json',
    if (_credential.accessToken.isNotEmpty)
      'Authorization': 'Bearer ${_credential.accessToken}',
    if (_credential.cookie.isNotEmpty) 'Cookie': _credential.cookie,
    if (_credential.deviceId.isNotEmpty) ...{
      'X-Device-Id': _credential.deviceId,
      'Did': _credential.deviceId,
      'Dt': '4',
    },
    'Referer': 'https://www.guangyapan.com/',
    'Origin': 'https://www.guangyapan.com',
  };

  Future<void> _refresh() async {
    final r = await req(
      'POST',
      Uri.parse('https://account.guangyapan.com/v1/auth/token'),
      headers: guangyaAccountHeaders(
        deviceId: _credential.deviceId,
        clientId: _credential.clientId,
      ),
      body: jsonEncode({
        'client_id': _credential.clientId,
        'grant_type': 'refresh_token',
        'refresh_token': _credential.refreshToken,
      }),
    );
    Map<String, dynamic> j = {};
    try {
      final decoded = jsonDecode(
        utf8.decode(r.bodyBytes, allowMalformed: true),
      );
      if (decoded is Map) j = decoded.cast<String, dynamic>();
    } catch (_) {}
    final access = _xlStr(j['access_token']);
    if (access.isEmpty) {
      throw Exception(
        '光鸭登录已过期，刷新 token 失败（实验性支持），请重新用手机号短信登录'
        '${_xlStr(j['error_description'] ?? j['message']).isEmpty ? '' : '（${_xlStr(j['error_description'] ?? j['message'])}）'}',
      );
    }
    _cred = _credential.copyWith(
      accessToken: access,
      refreshToken: _xlStr(j['refresh_token']).isNotEmpty
          ? _xlStr(j['refresh_token'])
          : _credential.refreshToken,
    );
    _persist();
  }

  Future<void> _ensure() async {
    if (_credential.accessToken.isNotEmpty) return;
    if (_credential.canRefresh) {
      await _refresh();
      return;
    }
    if (_credential.cookie.isNotEmpty) return; // let the API judge it
    throw Exception(
      _credential.refreshToken.isNotEmpty
          ? '光鸭凭据不完整：只有 refresh_token 时还需 client_id，'
                '请粘贴完整 token JSON 或用手机号短信登录'
          : '光鸭凭据不完整：缺少 access_token，请用手机号短信登录或粘贴 token JSON',
    );
  }

  /// POSTs [body] to the first of [paths] that answers OK (web
  /// path first, biz path as fallback). 401 with a refreshable
  /// credential refreshes once and retries.
  Future<Map<String, dynamic>> _post(
    List<String> paths,
    Map<String, dynamic> body,
    String what,
  ) async {
    await _ensure();
    Object? lastError;
    for (final path in paths) {
      for (var attempt = 0; attempt < 2; attempt++) {
        final r = await req(
          'POST',
          Uri.parse('$_api$path'),
          headers: _headers,
          body: jsonEncode(body),
        );
        Map<String, dynamic> j = {};
        try {
          final decoded = jsonDecode(
            utf8.decode(r.bodyBytes, allowMalformed: true),
          );
          if (decoded is Map) j = decoded.cast<String, dynamic>();
        } catch (_) {}
        if (r.statusCode < 400 && _guangyaOk(j)) return j;
        if (r.statusCode == 401 && attempt == 0 && _credential.canRefresh) {
          await _refresh();
          continue;
        }
        lastError = Exception(_guangyaError(j, r.statusCode, what));
        break;
      }
    }
    throw lastError ?? Exception('$what失败（实验性支持）：光鸭接口无响应');
  }

  @override
  Future<CloudAccount> login() async {
    await _ensure();
    await list(rootId); // throws readably when the credential is dead
    _persist();
    // Best-effort nickname via token introspect; never blocks login.
    if (_credential.accessToken.isNotEmpty) {
      try {
        final r = await req(
          'GET',
          Uri.parse('https://account.guangyapan.com/v1/auth/token/introspect'),
          headers: _headers,
        );
        final decoded = jsonDecode(
          utf8.decode(r.bodyBytes, allowMalformed: true),
        );
        if (decoded is Map) {
          final data = decoded['data'] is Map
              ? decoded['data'] as Map
              : decoded;
          final name = _xlStr(
            data['userName'] ?? data['nickname'] ?? data['name'],
          );
          if (name.isNotEmpty) {
            account = account.copyWith(displayName: name);
          }
        }
      } catch (_) {}
    }
    return account;
  }

  Future<List<CloudFile>> _listPage(String parentId) async {
    final files = <CloudFile>[];
    for (var page = 0; page < 10; page++) {
      final j = await _post(_listPaths, {
        'parentId': parentId,
        'page': page,
        'pageSize': 100,
        'orderBy': 3,
        'sortType': 1,
      }, '读取目录');
      final parsed = parseGuangyaFilePage(j);
      files.addAll(parsed.files);
      if (parsed.files.length < 100) break;
      if (parsed.total > 0 && files.length >= parsed.total) break;
    }
    return files;
  }

  @override
  Future<List<CloudFile>> list(String parentId) => _listPage(parentId);

  @override
  Future<List<CloudFile>> search(String keyword) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    // No documented search endpoint; bounded BFS (depth ≤3,
    // ≤24 folders) filtering locally, same as the Xunlei fallback.
    final lower = kw.toLowerCase();
    final results = <CloudFile>[];
    final queue = <(String, int)>[(rootId, 0)];
    var visited = 0;
    while (queue.isNotEmpty && visited < 24 && results.length < 100) {
      final (dirId, depth) = queue.removeAt(0);
      visited++;
      for (final f in await _listPage(dirId)) {
        if (f.name.toLowerCase().contains(lower)) results.add(f);
        if (f.isDirectory && depth < 3) queue.add((f.id, depth + 1));
      }
    }
    return results;
  }

  @override
  Future<CloudStream> streamUrl(CloudFile file) async {
    final j = await _post(_downloadPaths, {'fileId': file.id}, '获取播放地址');
    final url = parseGuangyaStreamUrl(j);
    if (url.isEmpty) {
      throw Exception('获取播放地址失败（实验性支持）：光鸭未返回直链（signedURL）');
    }
    return CloudStream(url, {'User-Agent': _ua});
  }
}

// ------------------------------------------------ 蜘蛛源取流槽位
/// Normalises a pasted slot Cookie: accepts a bare `a=b; c=d`
/// string, a `Cookie: a=b; c=d` header line, or a whole pasted
/// header block (only its Cookie line is kept). Returns '' when the
/// text carries no plausible `name=value` pair, so callers can
/// reject it instead of saving garbage. No network verification is
/// possible for slots; this is shape-checking only.
String normalizeSlotCookie(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return '';
  final lines = text
      .split(RegExp(r'[\r\n]+'))
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList();
  final cookieLines = [
    for (final l in lines)
      if (l.toLowerCase().startsWith('cookie:')) l.substring(7).trim(),
  ];
  if (cookieLines.isNotEmpty) {
    text = cookieLines.join('; ');
  } else if (lines.length > 1) {
    // A header block without a Cookie line, or multi-line junk:
    // refuse rather than guess which line is the credential.
    return '';
  }
  final pairs = <String>[];
  for (final part in text.split(';')) {
    final p = part.trim();
    if (p.isEmpty) continue;
    final eq = p.indexOf('=');
    if (eq <= 0) return '';
    final name = p.substring(0, eq).trim();
    final value = p.substring(eq + 1).trim();
    // Cookie names are tokens: no whitespace/control/separators.
    if (name.isEmpty ||
        value.isEmpty ||
        RegExp(r'[\s\x00-\x1f\x7f()<>@,;:\"/\[\]?={}]').hasMatch(name) ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
      return '';
    }
    pairs.add('$name=$value');
  }
  return pairs.isEmpty ? '' : pairs.join('; ');
}

/// Driver for the spider-source slots. [login] only shape-checks
/// and normalises the pasted Cookie (there is no endpoint to verify
/// against, and pretending otherwise would be a fake login);
/// browsing/streaming throw honestly — the Cookie's only job is
/// injection into matching spider-source requests.
class SpiderSlotDriver extends CloudDriver {
  SpiderSlotDriver(super.account, [super.client]);

  @override
  Future<CloudAccount> login() async {
    final cookie = normalizeSlotCookie(account.credential);
    if (cookie.isEmpty) {
      throw Exception(
        '${account.kind.label} Cookie 格式不对：请粘贴完整的 '
        'Cookie（形如 name=value; name2=value2），'
        '可带或不带开头的「Cookie:」',
      );
    }
    account = account.copyWith(credential: cookie);
    return account;
  }

  Never _unsupported() => throw Exception(
    '${account.kind.label}是蜘蛛源取流账户槽位，没有可浏览的网盘接口；'
    '保存的 Cookie 只会在名称匹配的蜘蛛源取流时自动带上',
  );

  @override
  Future<List<CloudFile>> list(String parentId) async => _unsupported();

  @override
  Future<List<CloudFile>> search(String keyword) async => _unsupported();

  @override
  Future<CloudStream> streamUrl(CloudFile file) async => _unsupported();
}

/// Saved slot Cookies + the conservative matching that decides
/// where they may be sent.
///
/// Security bottom line: a slot Cookie is a credential. It is
/// injected only when the request is recognisably *for that slot*:
///
/// - the line flag （线路名） names exactly one slot, else
/// - the site name/key or the site's api/ext host names exactly one
///   slot.
/// Ambiguous matches (two slots named) inject nothing. Generic
/// words never match: bare 「直链」/「盘」/「链」/「4K」 do not name a
/// slot. Host matching is label-anchored (`woniu4k.com` yes,
/// `mywoniu.evil.com` no). Only name/key/flag/host are inspected —
/// never ext bodies, episode URLs, or titles, where a keyword could
/// appear incidentally. A Cookie the site config already declares
/// always wins; the slot never overrides or appends to it.
///
/// The registry is fed by AppState whenever cloud accounts load /
/// save / remove / import, so every request path (site headers,
/// drpy siteHeaders, play-result proxy headers) sees the same set.
class SpiderSlotCredentials {
  SpiderSlotCredentials._();

  static Map<CloudKind, String> _cookies = const {};

  /// Replace the registry from the full account list. Only slot
  /// kinds with a shape-valid Cookie are kept.
  static void update(Iterable<CloudAccount> accounts) {
    _cookies = {
      for (final a in accounts)
        if (a.kind.isSpiderSlot && normalizeSlotCookie(a.credential).isNotEmpty)
          a.kind: normalizeSlotCookie(a.credential),
    };
  }

  static void reset() => _cookies = const {};

  static bool get hasAny => _cookies.isNotEmpty;

  static String cookieFor(CloudKind kind) => _cookies[kind] ?? '';

  /// Name keywords per slot. Chinese keywords match as substrings;
  /// latin keywords must not be glued to other letters on either
  /// side (`woniu4k` matches, `mywoniu` / `woniuabc` do not).
  static const _nameKeywords = <CloudKind, List<String>>{
    CloudKind.yihaopan: ['一号盘', '一号云盘', 'yihaopan', '1haopan'],
    CloudKind.panlian: ['盘链', 'panlian'],
    CloudKind.guazai: ['挂载直链', '直链挂载', '挂载', 'guazai'],
    CloudKind.woniu4k: ['蜗牛', 'woniu'],
  };

  /// Host-label prefixes per slot: a DNS label equal to the token,
  /// or starting with it followed by a digit or '-' (`woniu4k`,
  /// `woniu-pan`), counts; a label merely containing it does not.
  static const _hostTokens = <CloudKind, List<String>>{
    CloudKind.yihaopan: ['yihaopan', '1haopan'],
    CloudKind.panlian: ['panlian'],
    CloudKind.guazai: ['guazai'],
    CloudKind.woniu4k: ['woniu'],
  };

  static bool _nameMatches(String text, CloudKind kind) {
    final t = text.trim().toLowerCase();
    if (t.isEmpty) return false;
    for (final kw in _nameKeywords[kind]!) {
      if (RegExp(r'^[a-z0-9]+$').hasMatch(kw)) {
        if (RegExp('(^|[^a-z])${RegExp.escape(kw)}([^a-z]|\$)').hasMatch(t)) {
          return true;
        }
      } else if (t.contains(kw)) {
        return true;
      }
    }
    return false;
  }

  static bool _hostMatches(String host, CloudKind kind) {
    final h = host.trim().toLowerCase();
    if (h.isEmpty) return false;
    for (final label in h.split('.')) {
      for (final token in _hostTokens[kind]!) {
        if (label == token) return true;
        if (label.startsWith(token) && label.length > token.length) {
          final next = label[token.length];
          if (RegExp(r'[0-9-]').hasMatch(next)) return true;
        }
      }
    }
    return false;
  }

  /// The single slot named by [flag] / site identity, or null when
  /// nothing — or more than one slot — matches. Flag wins over site
  /// identity (a 蜗牛 site can carry a 挂载 line); an ambiguous flag
  /// injects nothing rather than falling through.
  static CloudKind? matchKind({
    String siteName = '',
    String siteKey = '',
    String flag = '',
    Iterable<String> hosts = const [],
  }) {
    final flagMatches = [
      for (final kind in _nameKeywords.keys)
        if (_nameMatches(flag, kind)) kind,
    ];
    if (flagMatches.length == 1) return flagMatches.single;
    if (flagMatches.length > 1) return null;
    final siteMatches = <CloudKind>{
      for (final kind in _nameKeywords.keys)
        if (_nameMatches(siteName, kind) ||
            _nameMatches(siteKey, kind) ||
            hosts.any((h) => _hostMatches(h, kind)))
          kind,
    };
    return siteMatches.length == 1 ? siteMatches.single : null;
  }

  /// Hosts that identify a site: its api/probedApi host and any
  /// host/url the ext JSON declares (same fields siteBaseUrl
  /// trusts). Ext bodies are otherwise never scanned.
  static List<String> hostsForSite({
    String api = '',
    String probedApi = '',
    String ext = '',
  }) {
    final hosts = <String>{};
    void addUrl(String raw) {
      final t = raw.trim();
      if (t.isEmpty) return;
      final uri = Uri.tryParse(t.contains('://') ? t : 'https://$t');
      if (uri != null && uri.host.isNotEmpty) hosts.add(uri.host);
    }

    addUrl(api);
    addUrl(probedApi);
    final extTrim = ext.trim();
    if (extTrim.startsWith('{')) {
      try {
        final decoded = jsonDecode(extTrim);
        if (decoded is Map) {
          for (final key in const [
            'host',
            'url',
            'api',
            'siteUrl',
            'site',
            'domain',
            'baseUrl',
          ]) {
            final v = decoded[key]?.toString().trim() ?? '';
            if (v.startsWith('http') || v.contains('.')) addUrl(v);
          }
        }
      } catch (_) {
        // Unparseable ext: no hosts from it, name matching still works.
      }
    } else if (extTrim.startsWith('http')) {
      addUrl(extTrim);
    }
    return hosts.toList();
  }

  static bool _hasCookie(Map<String, String> headers) =>
      headers.keys.any((k) => k.trim().toLowerCase() == 'cookie');

  /// `{'Cookie': …}` for a matching site request, or `{}` when no
  /// slot matches, no Cookie is saved for it, or [existing] already
  /// declares a Cookie (site config wins, never overridden).
  static Map<String, String> headersFor({
    String siteName = '',
    String siteKey = '',
    String flag = '',
    Iterable<String> hosts = const [],
    Map<String, String> existing = const {},
  }) {
    if (_cookies.isEmpty || _hasCookie(existing)) return const {};
    final kind = matchKind(
      siteName: siteName,
      siteKey: siteKey,
      flag: flag,
      hosts: hosts,
    );
    if (kind == null) return const {};
    final cookie = cookieFor(kind);
    return cookie.isEmpty ? const {} : {'Cookie': cookie};
  }

  /// True for loopback spider/go proxy URLs
  /// (`http://127.0.0.1:9978/proxy?…`, `…/go/…`): the play URL a
  /// spider hands back for the player to fetch through its local
  /// proxy. Other loopback URLs (local file servers etc.) are not
  /// proxy requests and never receive a slot Cookie.
  static bool isLoopbackProxyUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null) return false;
    final host = uri.host.toLowerCase();
    if (host != '127.0.0.1' && host != 'localhost' && host != '::1') {
      return false;
    }
    return uri.pathSegments.any((s) => s == 'proxy' || s == 'go');
  }

  /// Cookie header for a resolved play URL, only when [url] is a
  /// loopback spider/go proxy URL *and* the site/line matches a
  /// saved slot. Direct CDN URLs never get the credential, even on
  /// a matching site — the proxy is the spider's own fetch path.
  static Map<String, String> proxyHeadersFor({
    required String url,
    String siteName = '',
    String siteKey = '',
    String flag = '',
    Iterable<String> hosts = const [],
    Map<String, String> existing = const {},
  }) {
    if (!isLoopbackProxyUrl(url)) return const {};
    return headersFor(
      siteName: siteName,
      siteKey: siteKey,
      flag: flag,
      hosts: hosts,
      existing: existing,
    );
  }
}
