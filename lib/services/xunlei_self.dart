/// 迅雷云盘宿主自解析纯函数层 (v0.28.30)。
///
/// 背景：用户已在宿主官网页登录迅雷，MyPan 蜘蛛仍报登录失效；
/// 决定宿主自解析（个人盘直链 + 分享转存取链），不再依赖蜘蛛
/// 同步。本文件只放纯函数（签名/请求体/响应解析/错误分流），
/// 无 I/O、不 import cloud_drives，避免依赖环；接线方
/// (XunleiDriver.resolveShare / captcha 刷新重试) 后续引用。
///
/// 接口事实核查 2026-12-29（只借事实、自行实现，登记
/// THIRD-PARTY-NOTICES 的事留给接线方）：
/// - OpenListTeam/OpenList `drivers/thunder`（AGPL-3.0，HEAD
///   4df9d8d）：安卓 SDK 通道 client 参数、10 段 algorithms、
///   captcha/init 字段、core login 字段集、devicesign 公式、
///   错误码分流 (4122/4121/10/16 刷 access、9 刷 captcha)、
///   files 列表/详情、trash 删除。
/// - CYQawa/YunX（AGPL-3.0）：网页通道 client_id/版本/9 盐
///   （官网登录的 token 只能配网页 client_id 刷 captcha，
///   配错报 `client_id not match`）、分享三件套
///   GET /drive/v1/share、GET /drive/v1/share/detail、
///   POST /drive/v1/share/restore（注意：不是 files:restore，
///   YunX 与 ctwj/urldb 两处独立实现一致）、转存响应
///   params.trace_file_ids、files:batchDelete 清理、
///   share_status 的 PASS_CODE_* 三态、游客列分享不带
///   Authorization（带失效 Bearer 反被判 unauthenticated）。
/// - ctwj/urldb `common/xunlei_pan.go`：share 查询带
///   pass_code_token=''、restore 后 restore_task_id 轮询
///   GET /drive/v1/tasks/{id} progress==100、batchDelete 体。
///
/// 未用真实账号验证；algorithms/盐/client_version 与官方
/// 客户端版本绑定，官方升级后可能失效，需跟随上游更新常量。
library;

import 'dart:convert';

// ------------------------------------------------------------ 端点
const xlPanApiBase = 'https://api-pan.xunlei.com/drive/v1';
const xlAuthBase = 'https://xluser-ssl.xunlei.com';
const xlCaptchaInitUrl = '$xlAuthBase/v1/shield/captcha/init';
const xlCoreLoginUrl = '$xlAuthBase/xluser.core.login/v3/login';
const xlSigninTokenUrl = '$xlAuthBase/v1/auth/signin/token';
const xlRefreshTokenUrl = '$xlAuthBase/v1/auth/token';
const xlUserMeUrl = '$xlAuthBase/v1/user/me';
const xlFilesUrl = '$xlPanApiBase/files';
const xlShareUrl = '$xlPanApiBase/share';
const xlShareDetailUrl = '$xlPanApiBase/share/detail';
const xlShareRestoreUrl = '$xlPanApiBase/share/restore';
const xlTasksUrl = '$xlPanApiBase/tasks';
const xlAboutUrl = '$xlPanApiBase/about';

/// captcha/init 的 redirect_uri（OpenList/YunX 一致）。
const xlCaptchaRedirectUri = 'xlaccsdk01://xunlei.com/callback?state=harbor';

/// core login 的 appid/appKey（devicesign 公式用，OpenList util.go）。
const xlAppId = '40';
const xlAppKey = '34a062aaa22f906fca4fefe9fb3a3021';

/// signin/token 的 provider（OpenList SignProvider）。
const xlSignProvider = 'access_end_point_token';

/// 另一处公开实现记载的网页 client_id（YunX XunleiConstants
/// CLIENT_ID，与 [xlWebProfile] 的 localStorage 通道 id 不同；
/// 哪个与用户实际捕获凭据匹配以捕获到的 client_id 为准，
/// 见 [xlProfileForClientId]）。未验证。
const xlWebAltClientId = 'Xp6pAdwyJv9sQuoN';

// ------------------------------------------------------------ 通道参数
/// 一套客户端身份：captcha_sign 必须用与 token 同通道的
/// client_id/version/package/algorithms 现签，混用会被服务端
/// 以 `client_id not match` 拒绝（YunX 实测注释）。
class XlClientProfile {
  const XlClientProfile({
    required this.name,
    required this.clientId,
    required this.clientSecret,
    required this.clientVersion,
    required this.packageName,
    required this.algorithms,
    required this.userAgent,
    this.downloadUserAgent = '',
  });

  final String name;
  final String clientId;

  /// 网页通道无公开 secret（现有驱动刷新也不带），为空。
  final String clientSecret;
  final String clientVersion;

  /// captcha_sign 拼接的第三段：安卓是包名，网页是 host。
  final String packageName;

  /// 逐段 MD5 的盐（安卓 10 段 / 网页 9 段）。
  final List<String> algorithms;
  final String userAgent;
  final String downloadUserAgent;
}

/// 安卓 SDK 通道（OpenList thunder 普通版写死参数，
/// 官方 com.xunlei.downloadprovider 8.31.0.9726）。
const xlAppProfile = XlClientProfile(
  name: 'app',
  clientId: 'Xp6vsxz_7IYVw2BB',
  clientSecret: 'Xp6vsy4tN9toTVdMSpomVdXpRmES',
  clientVersion: '8.31.0.9726',
  packageName: 'com.xunlei.downloadprovider',
  algorithms: [
    '9uJNVj/wLmdwKrJaVj/omlQ',
    'Oz64Lp0GigmChHMf/6TNfxx7O9PyopcczMsnf',
    'Eb+L7Ce+Ej48u',
    'jKY0',
    'ASr0zCl6v8W4aidjPK5KHd1Lq3t+vBFf41dqv5+fnOd',
    'wQlozdg6r1qxh0eRmt3QgNXOvSZO6q/GXK',
    'gmirk+ciAvIgA/cxUUCema47jr/YToixTT+Q6O',
    '5IiCoM9B1/788ntB',
    'P07JH0h6qoM6TSUAK2aL9T5s2QBVeY9JWvalf',
    '+oK0AN',
  ],
  userAgent:
      'ANDROID-com.xunlei.downloadprovider/8.31.0.9726 netWorkType/5G '
      'appid/40 deviceName/Xiaomi_M2004j7ac deviceModel/M2004J7AC '
      'OSVersion/12 protocolVersion/301 platformVersion/10 '
      'sdkVersion/512000 Oauth2Client/0.9 (Linux 4_14_186-perf-gddfs8vbb238b) '
      '(JAVA 0)',
  downloadUserAgent:
      'Dalvik/2.1.0 (Linux; U; Android 12; M2004J7AC Build/SP1A.210812.016)',
);

/// 网页通道（pan.xunlei.com 官网登录，YunX XunleiWebCredential：
/// localStorage `credentials_<clientId>` 即此 id；版本 1.93.10
/// 与 9 盐随网页发版轮换，失效表现为 captcha/init 被拒）。
const xlWebProfile = XlClientProfile(
  name: 'web',
  clientId: 'Xqp0kJBXWhwaTpB6',
  clientSecret: '',
  clientVersion: '1.93.10',
  packageName: 'pan.xunlei.com',
  algorithms: [
    'DVM8BRQfJWDsIE0JbH5GCUM0z0jU1yGymBTj4Eyloazv1F+w0G7ig',
    'T',
    'a1fUxfjOO1/dW++DpGupRgw9P93L',
    'aktKbp+/lQc3MvlMHIupt65LjAgJOL6ttMFvTKK+7+WKubSf9rT',
    'SB/ne9FQUnQmWz4Wuv9KqKfGOBOCUubpHpECxOHfD4hNoMclYA2Yq',
    'sOZFBQ8IMFy3OFjAIf/eA65iqFvS9TIKzLyrhiT6',
    'ZhJdLgL7MGh2GanboB0yk',
    'Osf',
    'v',
  ],
  userAgent:
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
);

/// 按捕获凭据的 client_id 选通道；未知/为空返回 null
/// （调用方应回退官网重登或试探顺序由接线方决定，不在此猜）。
/// Alt web channel (v0.28.32): credentials captured with
/// client_id [xlWebAltClientId] get their OWN profile so
/// x-client-id / captcha_sign client_id match the token.
/// Mapping them onto [xlWebProfile] (different clientId) made
/// every signed call answer client_id not match. Version/salts
/// are the web channel's (unverified for this id — a rejection
/// now surfaces as a diagnosable captcha/client error instead
/// of a guaranteed mismatch).
const xlWebAltProfile = XlClientProfile(
  name: 'web-alt',
  clientId: xlWebAltClientId,
  clientSecret: '',
  clientVersion: '1.93.10',
  packageName: 'pan.xunlei.com',
  algorithms: [
    'DVM8BRQfJWDsIE0JbH5GCUM0z0jU1yGymBTj4Eyloazv1F+w0G7ig',
    'T',
    'a1fUxfjOO1/dW++DpGupRgw9P93L',
    'aktKbp+/lQc3MvlMHIupt65LjAgJOL6ttMFvTKK+7+WKubSf9rT',
    'SB/ne9FQUnQmWz4Wuv9KqKfGOBOCUubpHpECxOHfD4hNoMclYA2Yq',
    'sOZFBQ8IMFy3OFjAIf/eA65iqFvS9TIKzLyrhiT6',
    'ZhJdLgL7MGh2GanboB0yk',
    'Osf',
    'v',
  ],
  userAgent:
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
);

XlClientProfile? xlProfileForClientId(String clientId) {
  final id = clientId.trim();
  if (id == xlAppProfile.clientId) return xlAppProfile;
  if (id == xlWebProfile.clientId) return xlWebProfile;
  if (id == xlWebAltClientId) return xlWebAltProfile;
  return null;
}

// ------------------------------------------------------------ MD5 / SHA1
/// 纯 Dart MD5（pubspec 无 crypto 依赖；与 cloud_drives 的
/// md5Hex 同算法，独立一份避免本文件反向 import 驱动层）。
String xlMd5Hex(String input) => _md5HexBytes(utf8.encode(input));

/// 纯 Dart SHA1（devicesign 公式用）。
String xlSha1Hex(String input) => _sha1HexBytes(utf8.encode(input));

String _hex32(int v) => (v & 0xffffffff).toRadixString(16).padLeft(8, '0');

String _md5HexBytes(List<int> input) {
  const s = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, //
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, //
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, //
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
  ];
  const k = [
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, //
    0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501, //
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, //
    0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821, //
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, //
    0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8, //
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, //
    0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a, //
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, //
    0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70, //
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, //
    0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665, //
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, //
    0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1, //
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, //
    0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
  ];
  final msg = <int>[...input, 0x80];
  while (msg.length % 64 != 56) {
    msg.add(0);
  }
  final bitLen = input.length * 8;
  for (var i = 0; i < 8; i++) {
    msg.add((bitLen >> (8 * i)) & 0xff);
  }
  var a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476;
  int rotl(int x, int n) => (((x << n) | (x >> (32 - n))) & 0xffffffff);
  for (var chunk = 0; chunk < msg.length; chunk += 64) {
    final m = List<int>.generate(16, (i) {
      final o = chunk + i * 4;
      return msg[o] |
          (msg[o + 1] << 8) |
          (msg[o + 2] << 16) |
          (msg[o + 3] << 24);
    });
    var a = a0, b = b0, c = c0, d = d0;
    for (var i = 0; i < 64; i++) {
      int f, g;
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
      f = (f + a + k[i] + m[g]) & 0xffffffff;
      a = d;
      d = c;
      c = b;
      b = (b + rotl(f, s[i])) & 0xffffffff;
    }
    a0 = (a0 + a) & 0xffffffff;
    b0 = (b0 + b) & 0xffffffff;
    c0 = (c0 + c) & 0xffffffff;
    d0 = (d0 + d) & 0xffffffff;
  }
  String le(int v) => [
    0,
    8,
    16,
    24,
  ].map((sh) => ((v >> sh) & 0xff).toRadixString(16).padLeft(2, '0')).join();
  return '${le(a0)}${le(b0)}${le(c0)}${le(d0)}';
}

String _sha1HexBytes(List<int> input) {
  final msg = <int>[...input, 0x80];
  while (msg.length % 64 != 56) {
    msg.add(0);
  }
  final bitLen = input.length * 8;
  for (var i = 7; i >= 0; i--) {
    msg.add((bitLen >> (8 * i)) & 0xff);
  }
  var h0 = 0x67452301, h1 = 0xefcdab89, h2 = 0x98badcfe;
  var h3 = 0x10325476, h4 = 0xc3d2e1f0;
  int rotl(int x, int n) => (((x << n) | (x >> (32 - n))) & 0xffffffff);
  for (var chunk = 0; chunk < msg.length; chunk += 64) {
    final w = List<int>.filled(80, 0);
    for (var i = 0; i < 16; i++) {
      final o = chunk + i * 4;
      w[i] =
          (msg[o] << 24) | (msg[o + 1] << 16) | (msg[o + 2] << 8) | msg[o + 3];
    }
    for (var i = 16; i < 80; i++) {
      w[i] = rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }
    var a = h0, b = h1, c = h2, d = h3, e = h4;
    for (var i = 0; i < 80; i++) {
      int f, kk;
      if (i < 20) {
        f = (b & c) | (~b & d);
        kk = 0x5a827999;
      } else if (i < 40) {
        f = b ^ c ^ d;
        kk = 0x6ed9eba1;
      } else if (i < 60) {
        f = (b & c) | (b & d) | (c & d);
        kk = 0x8f1bbcdc;
      } else {
        f = b ^ c ^ d;
        kk = 0xca62c1d6;
      }
      final tmp = (rotl(a, 5) + f + e + kk + w[i]) & 0xffffffff;
      e = d;
      d = c;
      c = rotl(b, 30);
      b = a;
      a = tmp;
    }
    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
  }
  return '${_hex32(h0)}${_hex32(h1)}${_hex32(h2)}${_hex32(h3)}${_hex32(h4)}';
}

// ------------------------------------------------------------ 设备标识
/// OpenList 普通版缺省 device_id = MD5(username+password)。
/// 生成后必须持久化、跨启动稳定，否则反复触发验证。
String xlDeviceIdFor(String username, String password) =>
    xlMd5Hex('$username$password');

/// devicesign = `div101.<deviceId>` + MD5(SHA1(deviceId +
/// packageName + appid + appKey))（OpenList generateDeviceSign；
/// SHA1 先转小写 hex 串再 MD5）。
String xlDeviceSign(
  String deviceId, {
  String packageName = 'com.xunlei.downloadprovider',
}) =>
    'div101.$deviceId'
    '${xlMd5Hex(xlSha1Hex('$deviceId$packageName$xlAppId$xlAppKey'))}';

// ------------------------------------------------------------ captcha
/// captcha_sign：`1.` + 逐段 MD5(clientId+clientVersion+
/// packageName+deviceId+timestampMs 依次拼 algorithms[i])。
/// timestampMs 是毫秒（字符串拼接形态）。
String xlCaptchaSign({
  required XlClientProfile profile,
  required String deviceId,
  required int timestampMs,
}) {
  var h =
      '${profile.clientId}${profile.clientVersion}'
      '${profile.packageName}$deviceId$timestampMs';
  for (final salt in profile.algorithms) {
    h = xlMd5Hex('$h$salt');
  }
  return '1.$h';
}

/// captcha/init 的 action：`METHOD:/path`（去 query/host，
/// OpenList GetAction；url 可传完整 URL 或纯 path）。
String xlCaptchaAction(String method, String url) {
  var path = url.trim();
  final scheme = path.indexOf('://');
  if (scheme >= 0) {
    final slash = path.indexOf('/', scheme + 3);
    path = slash >= 0 ? path.substring(slash) : '/';
  }
  final q = path.indexOf('?');
  if (q >= 0) path = path.substring(0, q);
  if (!path.startsWith('/')) path = '/$path';
  return '${method.toUpperCase()}:$path';
}

/// POST [xlCaptchaInitUrl] 请求体（登录后刷 captcha 的形态，
/// OpenList RefreshCaptchaTokenAtLogin + YunX initPanCaptcha/
/// initWebCaptcha 合并）：
/// meta 恒带 client_version/package_name/timestamp/
/// captcha_sign/user_id —— user_id 为空会拿到降级 token，
/// POST 类接口可能拒绝（YunX 实测），接线方应尽量传真实
/// user_id（凭据 userId 或 access_token JWT 的 sub）。
/// [username] 非空时按邮箱/手机号/用户名分类追加对应 meta
/// 键（OpenList RefreshCaptchaTokenInLogin 的分类规则；
/// 注：OpenList 登录时形态 meta 只有该键、无签名，与 YunX
/// 登录形态不同，此处取 YunX 的带签名形态）。
/// [captchaToken] 传旧 token（刷新时回传，首次为空串）。
Map<String, Object?> xlCaptchaInitBody({
  required XlClientProfile profile,
  required String action,
  required String deviceId,
  required int timestampMs,
  String captchaToken = '',
  String userId = '',
  String username = '',
}) {
  final meta = <String, String>{
    'client_version': profile.clientVersion,
    'package_name': profile.packageName,
    'timestamp': '$timestampMs',
    'captcha_sign': xlCaptchaSign(
      profile: profile,
      deviceId: deviceId,
      timestampMs: timestampMs,
    ),
    'user_id': userId,
  };
  final name = username.trim();
  if (name.isNotEmpty) {
    if (RegExp(r'\w+([-+.]\w+)*@\w+([-.]\w+)*\.\w+([-.]\w+)*').hasMatch(name)) {
      meta['email'] = name;
    } else if (name.length >= 11 && name.length <= 18) {
      meta['phone_number'] = name;
    } else {
      meta['username'] = name;
    }
  }
  return {
    'action': action,
    'captcha_token': captchaToken,
    'client_id': profile.clientId,
    'device_id': deviceId,
    'meta': meta,
    'redirect_uri': xlCaptchaRedirectUri,
  };
}

/// captcha/init 响应：成功 {captcha_token, expires_in}；
/// 带 url = 需人工过验证（图形/短信页，OpenList 直接抛链接）。
class XlCaptchaInitResult {
  const XlCaptchaInitResult({
    this.token = '',
    this.expiresInSec = 0,
    this.verifyUrl = '',
  });

  final String token;

  /// 网页通道约 300s；0 = 响应未给。
  final int expiresInSec;
  final String verifyUrl;

  bool get needsHumanVerify => verifyUrl.isNotEmpty;
  bool get ok => token.isNotEmpty && !needsHumanVerify;
}

XlCaptchaInitResult xlParseCaptchaInit(Map<dynamic, dynamic> body) {
  final j = _unwrapData(body);
  return XlCaptchaInitResult(
    token: _str(j['captcha_token']),
    expiresInSec: _int(j['expires_in']),
    verifyUrl: _str(j['url']),
  );
}

// ------------------------------------------------------------ 请求头
/// pan 业务请求头。accessToken 为空 = 游客：不写
/// Authorization（分享列目录匿名可读，带失效 Bearer 反被
/// 判 unauthenticated，YunX 实测）。captchaToken 为空不写
/// X-Captcha-Token。clientId/clientVersion 缺省取 profile。
Map<String, String> xlPanHeaders({
  required XlClientProfile profile,
  required String deviceId,
  String accessToken = '',
  String captchaToken = '',
  String? userAgent,
}) => {
  'User-Agent': userAgent ?? profile.userAgent,
  'Accept': 'application/json;charset=UTF-8',
  'Content-Type': 'application/json',
  'Origin': 'https://pan.xunlei.com',
  'Referer': 'https://pan.xunlei.com/',
  'x-device-id': deviceId,
  'x-client-id': profile.clientId,
  'x-client-version': profile.clientVersion,
  if (accessToken.isNotEmpty) 'Authorization': 'Bearer $accessToken',
  if (captchaToken.isNotEmpty) 'X-Captcha-Token': captchaToken,
};

// ------------------------------------------------------------ 登录/刷新
/// POST [xlRefreshTokenUrl] 体。网页通道无 secret 不带
/// client_secret（与现有驱动一致）；安卓通道带。
/// [clientId]/[clientSecret] 可覆盖 profile（凭据捕获值优先）。
Map<String, Object?> xlRefreshTokenBody({
  required XlClientProfile profile,
  required String refreshToken,
  String clientId = '',
  String? clientSecret,
}) {
  final secret = clientSecret ?? profile.clientSecret;
  return {
    'grant_type': 'refresh_token',
    'refresh_token': refreshToken,
    'client_id': clientId.isNotEmpty ? clientId : profile.clientId,
    if (secret.isNotEmpty) 'client_secret': secret,
  };
}

/// POST [xlSigninTokenUrl] 体：core login 的 sessionID 换
/// access/refresh token（provider 固定 access_end_point_token）。
Map<String, Object?> xlSigninTokenBody({
  required XlClientProfile profile,
  required String sessionId,
}) => {
  'client_id': profile.clientId,
  'client_secret': profile.clientSecret,
  'provider': xlSignProvider,
  'signin_token': sessionId,
};

/// POST [xlCoreLoginUrl] 体（官方 SDK 字段集，OpenList
/// CoreLoginRequest；明文密码 isMd5Pwd=0，无 RSA）。
/// 首次/新设备大概率返回 review_panel 需短信验证，
/// [creditKey] 是验证后回填的信任密钥。
Map<String, Object?> xlCoreLoginBody({
  required String username,
  required String password,
  required String deviceId,
  String creditKey = '',
  String packageName = 'com.xunlei.downloadprovider',
  String clientVersion = '8.31.0.9726',
  String sequenceNo = '1000012',
  String peerId = '00000000000000000000000000000000',
}) => {
  'protocolVersion': '301',
  'sequenceNo': sequenceNo,
  'platformVersion': '10',
  'isCompressed': '0',
  'appid': xlAppId,
  'clientVersion': clientVersion,
  'peerID': peerId,
  'appName': 'ANDROID-$packageName',
  'sdkVersion': '512000',
  'devicesign': xlDeviceSign(deviceId, packageName: packageName),
  'netWorkType': 'WIFI',
  'providerName': 'NONE',
  'deviceModel': 'M2004J7AC',
  'deviceName': 'Xiaomi_M2004j7ac',
  'OSVersion': '12',
  'creditkey': creditKey,
  'hl': 'zh-CN',
  'userName': username,
  'passWord': password,
  'verifyKey': '',
  'verifyCode': '',
  'isMd5Pwd': '0',
};

/// token 响应（signin/token 与 auth/token 同形）：
/// {token_type, access_token, refresh_token, expires_in,
/// sub, user_id}。refresh_token 轮换，接线方必须回写持久化。
class XlTokenResult {
  const XlTokenResult({
    this.accessToken = '',
    this.refreshToken = '',
    this.tokenType = '',
    this.expiresInSec = 0,
    this.userId = '',
  });

  final String accessToken;
  final String refreshToken;
  final String tokenType;
  final int expiresInSec;
  final String userId;

  bool get ok => accessToken.isNotEmpty;
}

XlTokenResult xlParseTokenResp(Map<dynamic, dynamic> body) {
  final j = _unwrapData(body);
  return XlTokenResult(
    accessToken: _str(j['access_token'] ?? j['accessToken']),
    refreshToken: _str(j['refresh_token'] ?? j['refreshToken']),
    tokenType: _str(j['token_type']),
    expiresInSec: _int(j['expires_in']),
    userId: _str(j['user_id'] ?? j['sub'] ?? j['userId']),
  );
}

/// core login 响应：成功带 sessionID/userID/nickName/
/// creditkey；触发验证时 error=review_panel（errorCode
/// 1007）带 reviewurl/creditkey，需短信验证闭环后带
/// creditkey 重登（OpenList getReviewData / YunX 解析）。
class XlCoreLoginResult {
  const XlCoreLoginResult({
    this.sessionId = '',
    this.userId = '',
    this.nickname = '',
    this.creditKey = '',
    this.reviewUrl = '',
    this.error = '',
    this.errorCode = '',
    this.message = '',
  });

  final String sessionId;
  final String userId;
  final String nickname;
  final String creditKey;
  final String reviewUrl;
  final String error;
  final String errorCode;
  final String message;

  bool get ok => sessionId.isNotEmpty;
  bool get needsReview =>
      !ok &&
      (error == 'review_panel' || errorCode == '1007' || reviewUrl.isNotEmpty);
}

XlCoreLoginResult xlParseCoreLogin(Map<dynamic, dynamic> body) {
  final j = _unwrapData(body);
  return XlCoreLoginResult(
    sessionId: _str(j['sessionID']),
    userId: _str(j['userID'] ?? j['user_id']),
    nickname: _str(j['nickName']),
    creditKey: _str(j['creditkey']),
    reviewUrl: _str(j['reviewurl']),
    error: _str(j['error']),
    errorCode: _str(j['errorCode'] ?? j['error_code']),
    message: _str(j['errorDesc'] ?? j['error_description'] ?? j['message']),
  );
}

/// review 验证链接补 deviceid=devicesign（OpenList 拼法）。
String xlReviewUrlWithDevice(String reviewUrl, String deviceSign) {
  if (reviewUrl.isEmpty) return reviewUrl;
  final sep = reviewUrl.contains('?') ? '&' : '?';
  return '$reviewUrl${sep}deviceid=$deviceSign';
}

// ------------------------------------------------------------ 分享
/// GET [xlShareUrl] 查询：游客可列根目录（不带
/// Authorization），提取码错/未填时 HTTP 200 +
/// share_status=PASS_CODE_*、files 为空。
Map<String, String> xlShareQuery({
  required String shareId,
  String passCode = '',
  String pageToken = '',
  int limit = 100,
}) => {
  'share_id': shareId,
  'pass_code': passCode,
  'limit': '$limit',
  'pass_code_token': '',
  'page_token': pageToken,
  'thumbnail_size': 'SIZE_SMALL',
};

/// GET [xlShareDetailUrl] 查询：分享子目录，靠根目录响应
/// 的 pass_code_token 进子目录。
Map<String, String> xlShareDetailQuery({
  required String shareId,
  required String parentId,
  required String passCodeToken,
  String pageToken = '',
  int limit = 100,
}) => {
  'share_id': shareId,
  'parent_id': parentId,
  'pass_code_token': passCodeToken,
  'limit': '$limit',
  'page_token': pageToken,
  'thumbnail_size': 'SIZE_SMALL',
};

/// 分享/个人盘条目（files[] 元素同形：id/name/kind/size/
/// parent_id/web_content_link/links/medias/thumbnail_link/
/// modified_time/hash）。分享条目偶带直链可免转存。
class XlShareEntry {
  const XlShareEntry({
    required this.id,
    required this.name,
    required this.isDirectory,
    this.size = 0,
    this.parentId = '',
    this.webContentLink = '',
    this.octetLink = '',
    this.mediaLink = '',
    this.thumbnail = '',
    this.modifiedTime = '',
    this.hash = '',
  });

  final String id;
  final String name;
  final bool isDirectory;
  final int size;
  final String parentId;
  final String webContentLink;
  final String octetLink;

  /// medias[].link.url（转码播放链）。
  final String mediaLink;
  final String thumbnail;
  final String modifiedTime;
  final String hash;

  /// 免转存直链：web_content_link > octet-stream > medias。
  String get directUrl => webContentLink.isNotEmpty
      ? webContentLink
      : (octetLink.isNotEmpty ? octetLink : mediaLink);

  factory XlShareEntry.fromJson(Map<dynamic, dynamic> e) {
    var octet = '';
    final links = e['links'];
    if (links is Map) {
      final v = links['application/octet-stream'];
      octet = v is Map ? _str(v['url'] ?? v['link']) : _str(v);
      if (octet.isEmpty) {
        for (final other in links.values) {
          final url = other is Map
              ? _str(other['url'] ?? other['link'])
              : _str(other);
          if (url.startsWith('http')) {
            octet = url;
            break;
          }
        }
      }
    }
    var media = '';
    final medias = e['medias'];
    if (medias is List) {
      for (final m in medias) {
        if (m is Map && m['link'] is Map) {
          media = _str((m['link'] as Map)['url']);
          if (media.isNotEmpty) break;
        }
      }
    }
    return XlShareEntry(
      id: _str(e['id'] ?? e['file_id']),
      name: _str(e['name'] ?? e['file_name']),
      isDirectory:
          _str(e['kind'] ?? e['type']) == 'drive#folder' || e['is_dir'] == true,
      size: _int(e['size']),
      parentId: _str(e['parent_id']),
      webContentLink: _str(e['web_content_link'] ?? e['webContentLink']),
      octetLink: octet,
      mediaLink: media,
      thumbnail: _str(e['thumbnail_link'] ?? e['icon_link']),
      modifiedTime: _str(e['modified_time'] ?? e['updated_time']),
      hash: _str(e['hash']),
    );
  }
}

enum XlShareStatus { ok, passCodeEmpty, passCodeError, passCodeNeed, other }

/// 分享列目录一页。根目录响应另带 title/pass_code_token/
/// share_status/file_num；子目录响应只有 files/
/// next_page_token。
class XlSharePage {
  const XlSharePage({
    this.entries = const [],
    this.nextPageToken = '',
    this.passCodeToken = '',
    this.title = '',
    this.shareStatus = '',
    this.fileNum = 0,
  });

  final List<XlShareEntry> entries;
  final String nextPageToken;
  final String passCodeToken;
  final String title;

  /// 原始 share_status（'OK' / 'PASS_CODE_*' / ''）。
  final String shareStatus;
  final int fileNum;

  XlShareStatus get status => switch (shareStatus) {
    '' || 'OK' => XlShareStatus.ok,
    'PASS_CODE_EMPTY' => XlShareStatus.passCodeEmpty,
    'PASS_CODE_ERROR' => XlShareStatus.passCodeError,
    'PASS_CODE_NEED' => XlShareStatus.passCodeNeed,
    _ => XlShareStatus.other,
  };

  bool get isPassCodeProblem =>
      status == XlShareStatus.passCodeEmpty ||
      status == XlShareStatus.passCodeError ||
      status == XlShareStatus.passCodeNeed;
}

XlSharePage xlParseSharePage(Map<dynamic, dynamic> body) {
  final j = _unwrapData(body);
  final raw = j['files'];
  final entries = <XlShareEntry>[];
  if (raw is List) {
    for (final e in raw) {
      if (e is! Map) continue;
      final entry = XlShareEntry.fromJson(e);
      if (entry.id.isEmpty || entry.name.isEmpty) continue;
      if (e['trashed'] == true) continue;
      entries.add(entry);
    }
  }
  return XlSharePage(
    entries: entries,
    nextPageToken: _str(j['next_page_token'] ?? j['nextPageToken']),
    passCodeToken: _str(j['pass_code_token']),
    title: _str(j['title']),
    shareStatus: _str(j['share_status']),
    fileNum: _int(j['file_num']),
  );
}

// ------------------------------------------------------------ 转存/取链/清理
/// POST [xlShareRestoreUrl] 体：转存到自己盘 [parentId]
/// （空串=根目录；specify_parent_id 恒 true，YunX/urldb
/// 一致）。ancestor_ids 为分享内祖先目录链，根目录条目
/// 传空；子目录条目是否必须带祖先链未验证，留参数。
Map<String, Object?> xlRestoreBody({
  required String shareId,
  required String passCodeToken,
  required List<String> fileIds,
  String parentId = '',
  List<String> ancestorIds = const [],
}) => {
  'share_id': shareId,
  'pass_code_token': passCodeToken,
  'parent_id': parentId,
  'ancestor_ids': ancestorIds,
  'file_ids': fileIds,
  'specify_parent_id': true,
};

/// 转存响应：同步完成时 params.trace_file_ids（JSON 字符串
/// `{"分享id":"转存后新id"}`）直接给映射；异步时给
/// restore_task_id，需轮询 [xlTaskUri] 后在任务响应里取
/// 同样映射（urldb）。两种形态都解析。
class XlRestoreResult {
  const XlRestoreResult({
    this.taskId = '',
    this.traceFileIds = const {},
    this.fileId = '',
    this.status = '',
  });

  final String taskId;

  /// 分享文件 id -> 转存后新文件 id。
  final Map<String, String> traceFileIds;

  /// 顶层 file_id 兜底（单文件形态）。
  final String fileId;

  /// status/phase 原值（如 RESTORE_COMPLETE）。
  final String status;

  List<String> get restoredIds =>
      traceFileIds.values.where((v) => v.isNotEmpty).toList(growable: false);

  bool get isComplete =>
      status.toUpperCase().contains('COMPLETE') || restoredIds.isNotEmpty;

  /// 请求的某个分享 id 转存后的新 id；无映射时回退顶层
  /// file_id（仅单文件请求时才合理，调用方自判）。
  String restoredIdFor(String shareFileId) =>
      traceFileIds[shareFileId] ?? fileId;
}

XlRestoreResult xlParseRestore(Map<dynamic, dynamic> body) {
  final j = _unwrapData(body);
  return XlRestoreResult(
    taskId: _str(j['restore_task_id'] ?? j['task_id'] ?? j['id']),
    traceFileIds: _parseTraceFileIds(j),
    fileId: _str(j['file_id']),
    status: _str(j['status'] ?? j['phase']),
  );
}

Map<String, String> _parseTraceFileIds(Map<dynamic, dynamic> j) {
  Object? raw;
  final params = j['params'];
  if (params is Map) raw = params['trace_file_ids'];
  raw ??= j['trace_file_ids'];
  if (raw is String && raw.trim().isNotEmpty) {
    try {
      raw = jsonDecode(raw);
    } catch (_) {
      return const {};
    }
  }
  if (raw is Map) {
    return {
      for (final e in raw.entries)
        if (_str(e.value).isNotEmpty) '${e.key}': _str(e.value),
    };
  }
  if (raw is List) {
    // 数组形态（urldb 注释提及）：元素为新 id 串或 {from,to} 类对象，
    // 无可靠键时以新 id 自身为键，保证 restoredIds 可用。
    final out = <String, String>{};
    for (final e in raw) {
      if (e is Map) {
        final to = _str(e['to'] ?? e['new_id'] ?? e['file_id'] ?? e['id']);
        final from = _str(e['from'] ?? e['old_id'] ?? e['share_file_id']);
        if (to.isNotEmpty) out[from.isNotEmpty ? from : to] = to;
      } else if (_str(e).isNotEmpty) {
        out[_str(e)] = _str(e);
      }
    }
    return out;
  }
  return const {};
}

/// GET 转存任务轮询 URI（type=share，YunX；urldb 不带
/// type 也可，保留参数开关）。
Uri xlTaskUri(String taskId, {bool shareType = true}) =>
    Uri.parse('$xlTasksUrl/${Uri.encodeComponent(taskId)}')
        .replace(queryParameters: shareType ? {'type': 'share'} : null);

/// 转存任务响应：progress==100 或 status/phase 含 COMPLETE
/// 为完成，trace 映射同 [XlRestoreResult]。
class XlTaskResult {
  const XlTaskResult({
    this.status = '',
    this.phase = '',
    this.progress = 0,
    this.errorCode = 0,
    this.message = '',
    this.traceFileIds = const {},
    this.fileId = '',
  });

  final String status;
  final String phase;
  final int progress;
  final int errorCode;
  final String message;
  final Map<String, String> traceFileIds;
  final String fileId;

  bool get isDone =>
      progress >= 100 ||
      status.toUpperCase().contains('COMPLETE') ||
      phase.toUpperCase().contains('COMPLETE');

  bool get isFailed =>
      status.toUpperCase().contains('ERROR') ||
      phase.toUpperCase().contains('ERROR') ||
      status.toUpperCase().contains('FAIL') ||
      phase.toUpperCase().contains('FAIL');

  List<String> get restoredIds =>
      traceFileIds.values.where((v) => v.isNotEmpty).toList(growable: false);
}

XlTaskResult xlParseTask(Map<dynamic, dynamic> body) {
  final j = _unwrapData(body);
  return XlTaskResult(
    status: _str(j['status']),
    phase: _str(j['phase']),
    progress: _int(j['progress']),
    errorCode: _int(j['error_code']),
    message: _str(j['message'] ?? j['error_description']),
    traceFileIds: _parseTraceFileIds(j),
    fileId: _str(j['file_id']),
  );
}

/// GET 文件详情 URI（转存后取链/个人盘取链同此）。
/// [playUsage] 带 YunX 的播放参数（_magic/usage=PLAY/
/// with=hdr10,subtitle_files,task,public_share_tag），
/// 更可能返回 medias 转码链；默认裸详情（OpenList 形态）。
Uri xlFileDetailUri(String fileId, {bool playUsage = false}) {
  final base = '$xlFilesUrl/${Uri.encodeComponent(fileId)}';
  if (!playUsage) return Uri.parse(base);
  // with 是多值参数，queryParameters Map 表达不了，直接拼串。
  return Uri.parse(
    '$base?_magic=2021&usage=PLAY&thumbnail_size=SIZE_LARGE'
    '&with=hdr10&with=subtitle_files&with=task&with=public_share_tag',
  );
}

/// 文件详情响应取播放链：[preferMedia] 时 medias 转码链
/// 优先（OpenList use_video_url），否则原画
/// web_content_link > octet-stream > medias。
String xlParseFileLink(Map<dynamic, dynamic> body, {bool preferMedia = false}) {
  final entry = XlShareEntry.fromJson(_unwrapData(body));
  if (preferMedia && entry.mediaLink.isNotEmpty) return entry.mediaLink;
  return entry.directUrl;
}

/// POST files:batchDelete 体：永久删除（转存临时文件清理
/// 用这个，不进回收站、直接释放空间；直链已签名，删除
/// 不影响已取到的链，YunX/urldb 一致）。
Map<String, Object?> xlBatchDeleteBody(List<String> ids) => {
  'ids': ids,
  'space': '',
};

const xlBatchDeleteUrl = '$xlFilesUrl:batchDelete';
const xlBatchTrashUrl = '$xlFilesUrl:batchTrash';

/// POST files:batchTrash 体：移入回收站（用户主动删除形态）。
Map<String, Object?> xlBatchTrashBody(List<String> ids) => {
  'ids': ids,
  'space': '',
};

/// PATCH 单文件入回收站 URI（OpenList Remove，体 `{}`）。
Uri xlTrashUri(String fileId) =>
    Uri.parse('$xlFilesUrl/${Uri.encodeComponent(fileId)}/trash');

/// POST files 建目录体（转存临时目录用，OpenList MakeDir）。
Map<String, Object?> xlCreateFolderBody({
  required String name,
  String parentId = '',
}) => {
  'kind': 'drive#folder',
  'name': name,
  'parent_id': parentId,
  'space': '',
};

// ------------------------------------------------------------ 错误分流
enum XlErrorAction {
  /// 无错误。
  none,

  /// access_token 失效：refresh_token 换新后重试一次，
  /// 刷新也失败则转 relogin（OpenList 4122/4121/10/16；
  /// HTTP 401 / unauthenticated 同此，YunX 形态）。
  refreshAccessToken,

  /// captcha_token 过期/无效：captcha/init 现签新 token
  /// 后重试一次（OpenList error_code 9；YunX captcha_invalid）。
  refreshCaptcha,

  /// 需人工验证：review_panel 短信面板 / captcha url 页。
  humanVerify,

  /// 提取码问题（share_status PASS_CODE_*）。
  passCode,

  /// 登录态不可恢复，需重新登录。
  relogin,

  /// 不可重试的失败（如 client_id not match 通道配错）。
  fatal,
}

class XlErrorInfo {
  const XlErrorInfo({
    required this.action,
    this.errorCode = 0,
    this.error = '',
    this.description = '',
    this.httpStatus = 0,
    this.messageZh = '',
  });

  final XlErrorAction action;
  final int errorCode;
  final String error;
  final String description;
  final int httpStatus;

  /// 给用户看的一句话（接线方可直接透出或再加工）。
  final String messageZh;

  bool get isError => action != XlErrorAction.none;
}

/// OpenList ErrResp.IsError 语义：error='success' 不算错；
/// error_code/error/error_description 任一非空算错。
bool xlIsErrorBody(Map<dynamic, dynamic> body) {
  final j = _unwrapData(body);
  final error = _str(j['error']);
  if (error == 'success') return false;
  return _int(j['error_code']) != 0 ||
      error.isNotEmpty ||
      _str(j['error_description']).isNotEmpty;
}

/// 错误响应分流（顺序即优先级）：人工验证 > 提取码 >
/// 通道配错 > captcha 过期 > access 失效 > 其余。
/// [httpStatus] 传 0 表示未知（只看 body）。
XlErrorInfo xlClassifyError(Map<dynamic, dynamic> body, {int httpStatus = 0}) {
  final j = _unwrapData(body);
  final error = _str(j['error']);
  final code = _int(j['error_code'] ?? j['errorCode']);
  final desc = _str(
    j['error_description'] ?? j['errorDesc'] ?? j['message'] ?? j['msg'],
  );
  XlErrorInfo make(XlErrorAction action, String zh) => XlErrorInfo(
    action: action,
    errorCode: code,
    error: error,
    description: desc,
    httpStatus: httpStatus,
    messageZh: zh,
  );

  final shareStatus = _str(j['share_status']);
  if (shareStatus.startsWith('PASS_CODE_')) {
    return make(
      XlErrorAction.passCode,
      shareStatus == 'PASS_CODE_ERROR' ? '迅雷分享提取码错误' : '迅雷分享需要提取码',
    );
  }
  if (error == 'review_panel' ||
      code == 1007 ||
      _str(j['reviewurl']).isNotEmpty) {
    return make(XlErrorAction.humanVerify, '迅雷账号触发安全验证（短信），需完成验证后重试');
  }
  // error_details 里可能藏 client_id not match（YunX 实测）：
  // 通道配错刷什么都救不回来，不要重试轰炸。
  if (jsonEncode(body).contains('client_id not match')) {
    return make(XlErrorAction.fatal, '迅雷凭据通道与签名不匹配（client_id not match），请重新登录');
  }
  if (_str(j['url']).isNotEmpty && error.contains('captcha')) {
    return make(XlErrorAction.humanVerify, '迅雷要求完成人机验证');
  }
  if (code == 9 ||
      error == 'captcha_invalid' ||
      error == 'captcha_required' ||
      error.contains('captcha')) {
    return make(XlErrorAction.refreshCaptcha, '迅雷验证码令牌已过期，正在刷新');
  }
  if (code == 4122 ||
      code == 4121 ||
      code == 10 ||
      code == 16 ||
      httpStatus == 401 ||
      error == 'unauthenticated' ||
      error == 'invalid_token' ||
      error.contains('token_expired') ||
      error.contains('token expired')) {
    return make(XlErrorAction.refreshAccessToken, '迅雷登录令牌已过期，正在刷新');
  }
  if (!xlIsErrorBody(body) && httpStatus < 400) {
    return make(XlErrorAction.none, '');
  }
  if (httpStatus == 403 || error.contains('login') || desc.contains('登录')) {
    return make(XlErrorAction.relogin, '迅雷登录已失效，请重新登录');
  }
  return make(
    XlErrorAction.fatal,
    '迅雷请求失败${desc.isEmpty ? '' : '：$desc'}'
    '${httpStatus > 0 ? '（HTTP $httpStatus）' : ''}',
  );
}

// ------------------------------------------------------------ 内部工具
String _str(Object? v) => v?.toString().trim() ?? '';

int _int(Object? v) => v is num ? v.toInt() : int.tryParse(_str(v)) ?? 0;

/// 部分通道响应包一层 data（YunX panCall 取 data ?? 顶层；
/// about 接口网页通道是顶层、App 通道包 data）。仅当顶层
/// 没有业务键而 data 是 Map 时下钻，避免误剥。
Map<dynamic, dynamic> _unwrapData(Map<dynamic, dynamic> body) {
  final data = body['data'];
  if (data is Map &&
      body['files'] == null &&
      body['error'] == null &&
      body['captcha_token'] == null &&
      body['access_token'] == null &&
      body['share_status'] == null) {
    return data;
  }
  return body;
}
