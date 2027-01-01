/// 移动云盘 139 宿主自解析协议层（v0.28.30，纯函数，无 IO）。
///
/// 背景：用户已在宿主内登录 139，但 MyPan 蜘蛛读不到同步凭据，
/// 故宿主自己走 139 web 协议列目录/取链/解析分享，不再依赖蜘蛛
/// 凭据格式。本文件只做协议纯函数（签名、渠道头、route host
/// 解析、Authorization 过期/刷新、分享 AES 信封与请求体/响应
/// 解析），HTTP 与凭据存储由集成方（cloud_drives Mobile139Driver）
/// 负责；本文件不 import cloud_drives，避免循环依赖。
///
/// 接口事实来源：OpenListTeam/OpenList `drivers/139`
/// （util.go / types.go / driver.go，main 分支，2026-12-29 核对）。
/// OpenList 为 AGPL-3.0：此处仅借互操作接口事实（端点、字段名、
/// 请求头、签名算法形态与协议常量），代码为自行实现，未复制
/// 上游代码。常量登记见 THIRD-PARTY-NOTICES.md。协议常量
/// （渠道头版本、分享 AES 密钥）可能随官方 web 客户端升级失效，
/// 需跟随上游维护。未用真实账号验证（见集成任务验收）。
library;

import 'dart:convert';
import 'dart:math';

// ---------------------------------------------------------------- 常量
/// 分享接口 AES-128 密钥（ASCII，16 字节）。OpenList drivers/139
/// util.go `shareAesKeyHex = hex("PVGDwmcvfs1uV3d1")`。
const String pan139ShareAesKey = 'PVGDwmcvfs1uV3d1';

/// web 客户端渠道头常量（OpenList util.go request/newRequest）。
const String pan139WebVersion = '7.14.0';
const String pan139McloudChannel = '1000101';
const String pan139McloudClient = '10701';
const String pan139HuaweiChannelSrc = '10000034';
const String pan139M4cSrc = '10002';
const String pan139DeviceInfo =
    '||9|7.14.0|chrome|120.0.0.0|||windows 10||zh-CN|||';

/// X-Yun-Client-Info（web 客户端类型 9；尾段为 base64("undefined")）。
const String pan139YunClientInfo =
    '||9|7.14.0|chrome|120.0.0.0|||windows 10||zh-CN|||dW5kZWZpbmVk||';

/// 分享接口专用头常量（OpenList util.go shareHeaders）。
const String pan139ShareUserAgent =
    'Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0';
const String pan139ShareDeviceInfo =
    '||9|12.27.0|firefox|140.0|||linux unknow|1920X526|zh-CN|||';

/// 端点（OpenList drivers/139）。
const String pan139RouteUrl =
    'https://user-njs.yun.139.com/user/route/qryRoutePolicy';
const String pan139RefreshUrl =
    'https://aas.caiyun.feixin.10086.cn:443/tellin/authTokenRefresh.do';
const String pan139ShareBaseUrl = 'https://share-kd-njs.yun.139.com/yun-share';
const String pan139ShareListPath =
    '/richlifeApp/devapp/IOutLink/getOutLinkInfoV6';
const String pan139ShareContentInfoPath =
    '/richlifeApp/devapp/IOutLink/getContentInfoFromOutLink';
const String pan139ShareDownloadPath =
    '/richlifeApp/devapp/IOutLink/dlFromOutLinkV3';

/// 个人云（personal_new）路径，拼在 route 返回的 personal host 后。
/// host 本身通常已含 `/hcy` 前缀（现行写死 host
/// `personal-kd-njs.yun.139.com/hcy` 与此一致）。
const String pan139PersonalListPath = '/file/list';
const String pan139PersonalDownloadPath = '/file/getDownloadUrl';

/// Authorization 剩余有效期小于此值时刷新（OpenList refreshToken：
/// >15 天不刷，<0 已过期需重登）。
const Duration pan139RefreshThreshold = Duration(days: 15);

/// 刷新请求 clienttype（OpenList refreshToken XML 体）。
const String pan139RefreshClientType = '656';

// ---------------------------------------------------------------- MD5
/// 纯 Dart MD5（pubspec 无 crypto 依赖），返回小写 hex。
/// 与 cloud_drives.md5Hex 同算法，但本文件自包含以免循环 import。
String pan139Md5Hex(List<int> input) {
  const s = <int>[
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, //
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, //
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, //
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
  ];
  const k = <int>[
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, //
    0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be,
    0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa,
    0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed,
    0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c,
    0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05,
    0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039,
    0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1,
    0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
  ];
  int rotl(int x, int c) => ((x << c) | (x >> (32 - c))) & 0xffffffff;

  final msg = List<int>.of(input);
  final bitLen = input.length * 8;
  msg.add(0x80);
  while (msg.length % 64 != 56) {
    msg.add(0);
  }
  for (var i = 0; i < 8; i++) {
    msg.add((bitLen >> (8 * i)) & 0xff);
  }

  var a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476;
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
  String word(int w) => List<String>.generate(
    4,
    (i) => ((w >> (8 * i)) & 0xff).toRadixString(16).padLeft(2, '0'),
  ).join();
  return '${word(a0)}${word(b0)}${word(c0)}${word(d0)}';
}

/// UTF-8 字符串的 MD5 小写 hex。
String pan139Md5HexOfString(String input) => pan139Md5Hex(utf8.encode(input));

// ---------------------------------------------------------------- calSign
/// JS `encodeURIComponent` 语义：保留 `A-Za-z0-9 - _ . ! ~ * ' ( )`，
/// 其余按 UTF-8 字节 `%XX`（大写）。与 OpenList encodeURIComponent
/// （url.QueryEscape 后还原 !'()*）结果一致。
String pan139EncodeUriComponent(String str) {
  const unreserved =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()";
  final out = StringBuffer();
  for (final byte in utf8.encode(str)) {
    final ch = String.fromCharCode(byte);
    if (byte < 0x80 && unreserved.contains(ch)) {
      out.write(ch);
    } else {
      out.write('%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}');
    }
  }
  return out.toString();
}

/// 139 业务签名 calSign（OpenList util.go calSign）：
/// body JSON → encodeURIComponent → 字符排序 → base64 →
/// `MD5(该串) + MD5(ts + ":" + rand)` 再 MD5 取大写。
/// [ts] 形如 `2026-12-29 09:30:00`，[randStr] 为 16 位随机串。
String pan139CalSign(String body, String ts, String randStr) {
  final encoded = pan139EncodeUriComponent(body);
  final chars = encoded.split('')..sort();
  final b64 = base64Encode(utf8.encode(chars.join()));
  final res = pan139Md5HexOfString(b64) + pan139Md5HexOfString('$ts:$randStr');
  return pan139Md5HexOfString(res).toUpperCase();
}

/// 一次签名的三件套，[headerValue] 即 `mcloud-sign` 头值。
class Pan139Sign {
  const Pan139Sign({required this.ts, required this.rand, required this.sign});

  final String ts;
  final String rand;
  final String sign;

  String get headerValue => '$ts,$rand,$sign';
}

/// 对 [bodyJson]（实际发送的 JSON 字符串）生成签名。
/// [now] 默认本地时间（OpenList 用 time.Now() 本地时区格式化；
/// 设备在东八区时与服务端一致，跨时区未验证）。[randStr] 缺省
/// 生成 16 位字母数字随机串（OpenList random.String(16)，
/// 字符集未核对，服务端应只回显校验）。
Pan139Sign pan139SignBody(String bodyJson, {DateTime? now, String? randStr}) {
  final t = now ?? DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final ts =
      '${t.year}-${two(t.month)}-${two(t.day)} '
      '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  final rand = randStr ?? pan139RandomString(16);
  return Pan139Sign(
    ts: ts,
    rand: rand,
    sign: pan139CalSign(bodyJson, ts, rand),
  );
}

/// 字母数字随机串（安全随机）。
String pan139RandomString(int length) {
  const alphabet =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
  final rng = Random.secure();
  return List<String>.generate(
    length,
    (_) => alphabet[rng.nextInt(alphabet.length)],
  ).join();
}

// ---------------------------------------------------------------- 凭据
/// 解析后的 139 Authorization。明文形态 `pc:<account>:<token>`，
/// token 内以 `|` 分段，第 4 段（下标 3）为过期毫秒时间戳
/// （OpenList refreshToken 的拆法）。[rawPc] 为完整明文串，
/// [base64Value] 为 OpenList 形态的 Authorization 值
/// （`Basic ` 后段即 base64(pc:...)）。
class Pan139Authorization {
  const Pan139Authorization({
    required this.prefix,
    required this.account,
    required this.token,
    required this.rawPc,
  });

  /// `pc` 或 `mobile`。
  final String prefix;
  final String account;

  /// 第三个冒号段起的全部内容（通常含 `|` 分段与过期时间）。
  final String token;
  final String rawPc;

  String get base64Value => base64Encode(utf8.encode(rawPc));

  /// token `|` 分段。
  List<String> get tokenParts => token.split('|');

  /// 过期毫秒时间戳；token 无第 4 段或非数字时为 null。
  int? get expiresAtMs {
    final parts = tokenParts;
    if (parts.length < 4) return null;
    final v = int.tryParse(parts[3].trim());
    if (v == null) return null;
    // Some issuances carry epoch seconds, not milliseconds
    // (v0.28.36): a 10-digit value read as ms lands in 1970 and
    // the expired-token gate would block a live login forever.
    return v > 1000000000 && v < 4102444800 ? v * 1000 : v;
  }

  DateTime? get expiresAt {
    final ms = expiresAtMs;
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }
}

/// 解析任意形态的 139 Authorization：`pc:...` 明文、`Basic pc:...`、
/// base64(pc:...)、`Basic <base64>`、URL 编码形态。无法解析返回 null。
/// 注意：完整 Cookie 串请先经 cloud_drives.mobile139Authorization
/// 抽出 pc 串再传入，本函数不处理 Cookie 分段。
Pan139Authorization? pan139ParseAuthorization(String input) {
  var v = input.trim();
  if (v.isEmpty) return null;
  try {
    v = Uri.decodeComponent(v);
  } catch (_) {
    // 保持原值，下面的形态判断仍可进行。
  }
  if (v.toLowerCase().startsWith('basic ')) v = v.substring(6).trim();
  String? plain;
  if (v.startsWith('pc:') || v.startsWith('mobile:')) {
    plain = v;
  } else {
    try {
      final decoded = utf8.decode(base64Decode(base64.normalize(v)));
      if (decoded.startsWith('pc:') || decoded.startsWith('mobile:')) {
        plain = decoded;
      }
    } catch (_) {
      return null;
    }
  }
  if (plain == null) return null;
  final parts = plain.split(':');
  if (parts.length < 3 || parts[1].isEmpty || parts[2].isEmpty) return null;
  return Pan139Authorization(
    prefix: parts[0],
    account: parts[1],
    token: parts.sublist(2).join(':'),
    rawPc: plain,
  );
}

/// Authorization 头值形态。OpenList 发送 `Basic <base64(pc:...)>`；
/// MochiPlay 现行 Mobile139Driver 发送 `Basic pc:...` 明文且列目录
/// 曾可用。两种形态服务端是否都认未用真实账号验证，集成时可切换。
enum Pan139AuthorizationForm { openListBase64, plainPc }

/// 由任意形态凭据生成 `Authorization` 头值；无法解析返回 ''。
String pan139AuthorizationHeader(
  String credential, {
  Pan139AuthorizationForm form = Pan139AuthorizationForm.openListBase64,
}) {
  final auth = pan139ParseAuthorization(credential);
  if (auth == null) return '';
  return switch (form) {
    Pan139AuthorizationForm.openListBase64 => 'Basic ${auth.base64Value}',
    Pan139AuthorizationForm.plainPc => 'Basic ${auth.rawPc}',
  };
}

/// 是否需要刷新 Authorization（OpenList refreshToken 规则）。
enum Pan139RefreshDecision {
  /// 剩余 >15 天，不用刷。
  notNeeded,

  /// 剩余 ≤15 天且未过期，应调刷新接口换新 token。
  refresh,

  /// 已过期，刷新接口也救不了（OpenList 回退账密登录），需重登。
  expired,

  /// token 无可解析过期时间，无法判断。
  unknown,
}

Pan139RefreshDecision pan139RefreshDecision(
  Pan139Authorization auth, {
  DateTime? now,
}) {
  final exp = auth.expiresAtMs;
  if (exp == null) return Pan139RefreshDecision.unknown;
  final remaining = exp - (now ?? DateTime.now()).millisecondsSinceEpoch;
  if (remaining < 0) return Pan139RefreshDecision.expired;
  if (remaining > pan139RefreshThreshold.inMilliseconds) {
    return Pan139RefreshDecision.notNeeded;
  }
  return Pan139RefreshDecision.refresh;
}

// ---------------------------------------------------------------- 渠道头
/// 个人云新接口（personal_new，route host + /file/...）渠道头，
/// 对齐 OpenList util.go newRequest。 [bodyJson] 必须与实际发送
/// 的请求体字符串逐字一致，否则 calSign 不匹配。
/// [credential] 为任意形态 Authorization（见
/// [pan139ParseAuthorization]）；[family] 时 x-SvcType=2。
Map<String, String> pan139PersonalHeaders({
  required String credential,
  required String bodyJson,
  DateTime? now,
  String? randStr,
  bool family = false,
  Pan139AuthorizationForm form = Pan139AuthorizationForm.openListBase64,
  String mcloudClient = pan139McloudClient,
}) {
  final sign = pan139SignBody(bodyJson, now: now, randStr: randStr);
  return <String, String>{
    'Accept': 'application/json, text/plain, */*',
    'Authorization': pan139AuthorizationHeader(credential, form: form),
    'Caller': 'web',
    'Cms-Device': 'default',
    'Content-Type': 'application/json;charset=UTF-8',
    'Mcloud-Channel': pan139McloudChannel,
    'Mcloud-Client': mcloudClient,
    'Mcloud-Route': '001',
    'Mcloud-Sign': sign.headerValue,
    'Mcloud-Version': pan139WebVersion,
    'x-DeviceInfo': pan139DeviceInfo,
    'x-huawei-channelSrc': pan139HuaweiChannelSrc,
    'x-inner-ntwk': '2',
    'x-m4c-caller': 'PC',
    'x-m4c-src': pan139M4cSrc,
    'x-SvcType': family ? '2' : '1',
    'X-Yun-Api-Version': 'v1',
    'X-Yun-App-Channel': pan139HuaweiChannelSrc,
    'X-Yun-Channel-Source': pan139HuaweiChannelSrc,
    'X-Yun-Client-Info': pan139YunClientInfo,
    'X-Yun-Module-Type': '100',
    'X-Yun-Svc-Type': '1',
  };
}

/// 旧编排接口（yun.139.com/orchestration/...）与 route 查询的
/// 渠道头，对齐 OpenList util.go request / requestRoute
/// （小写 mcloud-*、带 Origin/Referer、无 X-Yun-* 一组）。
Map<String, String> pan139LegacyHeaders({
  required String credential,
  required String bodyJson,
  DateTime? now,
  String? randStr,
  bool family = false,
  Pan139AuthorizationForm form = Pan139AuthorizationForm.openListBase64,
  String mcloudClient = pan139McloudClient,
}) {
  final sign = pan139SignBody(bodyJson, now: now, randStr: randStr);
  return <String, String>{
    'Accept': 'application/json, text/plain, */*',
    'CMS-DEVICE': 'default',
    'Authorization': pan139AuthorizationHeader(credential, form: form),
    'Content-Type': 'application/json;charset=UTF-8',
    'mcloud-channel': pan139McloudChannel,
    'mcloud-client': mcloudClient,
    'mcloud-sign': sign.headerValue,
    'mcloud-version': pan139WebVersion,
    'Origin': 'https://yun.139.com',
    'Referer': 'https://yun.139.com/w/',
    'x-DeviceInfo': pan139DeviceInfo,
    'x-huawei-channelSrc': pan139HuaweiChannelSrc,
    'x-inner-ntwk': '2',
    'x-m4c-caller': 'PC',
    'x-m4c-src': pan139M4cSrc,
    'x-SvcType': family ? '2' : '1',
    'Inner-Hcy-Router-Https': '1',
  };
}

/// 分享接口头，对齐 OpenList util.go shareHeaders。
/// [credential] 为空时不带 Authorization（游客列目录）；
/// 非空时按 [form] 生成。分享请求不带 mcloud-sign，
/// 靠 AES 信封（见 [pan139ShareEncryptBody]）。
Map<String, String> pan139ShareHeaders({
  String credential = '',
  Pan139AuthorizationForm form = Pan139AuthorizationForm.openListBase64,
}) {
  final auth = credential.isEmpty
      ? ''
      : pan139AuthorizationHeader(credential, form: form);
  return <String, String>{
    'User-Agent': pan139ShareUserAgent,
    'Accept': 'application/json, text/plain, */*',
    'Content-Type': 'application/json;charset=UTF-8',
    'X-Deviceinfo': pan139ShareDeviceInfo,
    'hcy-cool-flag': '1',
    'CMS-DEVICE': 'default',
    'x-m4c-caller': 'PC',
    'X-Yun-Api-Version': 'v1',
    'Origin': 'https://yun.139.com',
    'Referer': 'https://yun.139.com/',
    if (auth.isNotEmpty) 'Authorization': auth,
  };
}

// ---------------------------------------------------------------- route
/// route 查询请求体（OpenList driver.go Init）：
/// POST [pan139RouteUrl]，头用 [pan139LegacyHeaders]。
Map<String, Object?> pan139RouteRequestBody(String account) =>
    <String, Object?>{
      'userInfo': <String, Object?>{
        'userType': 1,
        'accountType': 1,
        'accountName': account,
      },
      'modAddrType': 1,
    };

/// route 返回的各云 host（httpsUrl 原样，去尾斜杠）。
class Pan139RouteHosts {
  const Pan139RouteHosts({
    this.personal = '',
    this.group = '',
    this.family = '',
  });

  final String personal;
  final String group;
  final String family;

  bool get hasPersonal => personal.isNotEmpty;
}

/// 解析 qryRoutePolicy 响应：`data.routePolicyList[]` 按
/// `modName`（personal/group/family）取 `httpsUrl`
/// （OpenList driver.go Init）。[json] 可为 Map 或 JSON 字符串。
Pan139RouteHosts pan139ParseRouteHosts(Object? json) {
  final root = _asMap(json);
  final data = _asMap(root?['data']);
  final list = data?['routePolicyList'];
  var personal = '', group = '', family = '';
  if (list is List) {
    for (final item in list.whereType<Map>()) {
      final url = (item['httpsUrl'] ?? '').toString().replaceAll(
        RegExp(r'/+$'),
        '',
      );
      if (url.isEmpty) continue;
      switch (item['modName']?.toString()) {
        case 'personal':
          personal = url;
        case 'group':
          group = url;
        case 'family':
          family = url;
      }
    }
  }
  return Pan139RouteHosts(personal: personal, group: group, family: family);
}

// ---------------------------------------------------------------- refresh
/// 刷新请求体（XML，OpenList refreshToken）：
/// POST [pan139RefreshUrl]，Content-Type: application/xml。
/// token/account 做 XML 转义（OpenList 未转义，token 正常不含
/// 特殊字符，转义不改变其语义）。
String pan139RefreshRequestBody(Pan139Authorization auth) =>
    '<root><token>${_xmlEscape(auth.token)}</token>'
    '<account>${_xmlEscape(auth.account)}</account>'
    '<clienttype>$pan139RefreshClientType</clienttype></root>';

const Map<String, String> pan139RefreshHeaders = <String, String>{
  'Content-Type': 'application/xml',
};

/// 刷新响应（OpenList types.go RefreshTokenResp，XML root 下
/// return/token/expiretime/accessToken/desc）。
class Pan139RefreshResult {
  const Pan139RefreshResult({
    this.returnCode = '',
    this.token = '',
    this.expireTime = 0,
    this.accessToken = '',
    this.desc = '',
  });

  final String returnCode;

  /// 新 token（`|` 分段串，替换旧 token 段）。
  final String token;
  final int expireTime;
  final String accessToken;
  final String desc;

  /// OpenList 以 return=="0" 判成功。
  bool get success => returnCode == '0' && token.isNotEmpty;
}

/// 解析刷新 XML 响应（容忍空白与 CDATA）。
Pan139RefreshResult pan139ParseRefreshResponse(String xml) {
  String tag(String name) {
    final m = RegExp(
      '<$name>(?:<!\\[CDATA\\[)?(.*?)(?:\\]\\]>)?</$name>',
      dotAll: true,
    ).firstMatch(xml);
    return m == null ? '' : _xmlUnescape(m.group(1)!.trim());
  }

  return Pan139RefreshResult(
    returnCode: tag('return'),
    token: tag('token'),
    expireTime: int.tryParse(tag('expiretime')) ?? 0,
    accessToken: tag('accessToken'),
    desc: tag('desc'),
  );
}

/// 用刷新结果拼新 Authorization（OpenList：
/// base64(prefix:account:newToken)）。失败返回 null。
Pan139Authorization? pan139ApplyRefresh(
  Pan139Authorization auth,
  Pan139RefreshResult result,
) {
  if (!result.success) return null;
  return Pan139Authorization(
    prefix: auth.prefix,
    account: auth.account,
    token: result.token,
    rawPc: '${auth.prefix}:${auth.account}:${result.token}',
  );
}

String _xmlEscape(String s) =>
    s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

String _xmlUnescape(String s) => s
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'")
    .replaceAll('&amp;', '&');

Map<dynamic, dynamic>? _asMap(Object? json) {
  if (json is Map) return json;
  if (json is String && json.trim().isNotEmpty) {
    try {
      final decoded = jsonDecode(json);
      if (decoded is Map) return decoded;
    } catch (_) {
      return null;
    }
  }
  return null;
}

// ---------------------------------------------------------------- AES
/// 纯 Dart AES（128/192/256），S-box 由 GF(2^8) 求逆+仿射变换
/// 生成，不带大表。供分享信封 CBC 与（未来账密登录）ECB 解密用。
/// 实现按 FIPS-197 自行编写，向量见 test/pan139_self_test.dart。
class Pan139Aes {
  Pan139Aes(List<int> key) : _roundKeys = _expandKey(key) {
    if (key.length != 16 && key.length != 24 && key.length != 32) {
      throw ArgumentError('AES key must be 16/24/32 bytes, got ${key.length}');
    }
  }

  final List<List<int>> _roundKeys;
  int get _rounds => _roundKeys.length - 1;

  static final List<int> _sBox = _buildSBox();
  static final List<int> _invSBox = _buildInvSBox(_sBox);

  static int _gfMul(int a, int b) {
    var r = 0;
    var x = a, y = b;
    while (y != 0) {
      if (y & 1 != 0) r ^= x;
      x = (x << 1) ^ ((x & 0x80) != 0 ? 0x11b : 0);
      x &= 0xff;
      y >>= 1;
    }
    return r;
  }

  static List<int> _buildSBox() {
    int rotl8(int v, int c) => ((v << c) | (v >> (8 - c))) & 0xff;
    return List<int>.generate(256, (i) {
      var inv = 0;
      if (i != 0) {
        // i^254 = i^-1 in GF(2^8).
        var result = 1, base = i, exp = 254;
        while (exp != 0) {
          if (exp & 1 != 0) result = _gfMul(result, base);
          base = _gfMul(base, base);
          exp >>= 1;
        }
        inv = result;
      }
      return (inv ^
              rotl8(inv, 1) ^
              rotl8(inv, 2) ^
              rotl8(inv, 3) ^
              rotl8(inv, 4) ^
              0x63) &
          0xff;
    });
  }

  static List<int> _buildInvSBox(List<int> sBox) {
    final inv = List<int>.filled(256, 0);
    for (var i = 0; i < 256; i++) {
      inv[sBox[i]] = i;
    }
    return inv;
  }

  static List<List<int>> _expandKey(List<int> key) {
    final nk = key.length ~/ 4;
    final nr = nk + 6;
    final w = List<List<int>>.generate(
      nk,
      (i) => key.sublist(i * 4, i * 4 + 4),
    );
    var rcon = 1;
    for (var i = nk; i < 4 * (nr + 1); i++) {
      var temp = List<int>.of(w[i - 1]);
      if (i % nk == 0) {
        temp = <int>[
          _sBox[temp[1]] ^ rcon,
          _sBox[temp[2]],
          _sBox[temp[3]],
          _sBox[temp[0]],
        ];
        rcon = _gfMul(rcon, 2);
      } else if (nk > 6 && i % nk == 4) {
        temp = temp.map((b) => _sBox[b]).toList();
      }
      w.add(List<int>.generate(4, (j) => w[i - nk][j] ^ temp[j]));
    }
    return List<List<int>>.generate(nr + 1, (round) {
      // Round key bytes in state order: [r + 4c] = word c byte r.
      return List<int>.generate(16, (i) => w[round * 4 + (i ~/ 4)][i % 4]);
    });
  }

  void _addRoundKey(List<int> state, int round) {
    final rk = _roundKeys[round];
    for (var i = 0; i < 16; i++) {
      state[i] ^= rk[i];
    }
  }

  static void _shiftRows(List<int> s, {required bool inverse}) {
    final old = List<int>.of(s);
    for (var r = 0; r < 4; r++) {
      for (var c = 0; c < 4; c++) {
        final src = inverse ? (c - r) % 4 : (c + r) % 4;
        s[r + 4 * c] = old[r + 4 * src];
      }
    }
  }

  static void _mixColumns(List<int> s, {required bool inverse}) {
    for (var c = 0; c < 4; c++) {
      final a = s.sublist(4 * c, 4 * c + 4);
      if (!inverse) {
        s[4 * c] = _gfMul(a[0], 2) ^ _gfMul(a[1], 3) ^ a[2] ^ a[3];
        s[4 * c + 1] = a[0] ^ _gfMul(a[1], 2) ^ _gfMul(a[2], 3) ^ a[3];
        s[4 * c + 2] = a[0] ^ a[1] ^ _gfMul(a[2], 2) ^ _gfMul(a[3], 3);
        s[4 * c + 3] = _gfMul(a[0], 3) ^ a[1] ^ a[2] ^ _gfMul(a[3], 2);
      } else {
        s[4 * c] =
            _gfMul(a[0], 14) ^
            _gfMul(a[1], 11) ^
            _gfMul(a[2], 13) ^
            _gfMul(a[3], 9);
        s[4 * c + 1] =
            _gfMul(a[0], 9) ^
            _gfMul(a[1], 14) ^
            _gfMul(a[2], 11) ^
            _gfMul(a[3], 13);
        s[4 * c + 2] =
            _gfMul(a[0], 13) ^
            _gfMul(a[1], 9) ^
            _gfMul(a[2], 14) ^
            _gfMul(a[3], 11);
        s[4 * c + 3] =
            _gfMul(a[0], 11) ^
            _gfMul(a[1], 13) ^
            _gfMul(a[2], 9) ^
            _gfMul(a[3], 14);
      }
    }
  }

  /// 加密单个 16 字节块。
  List<int> encryptBlock(List<int> block) {
    if (block.length != 16) {
      throw ArgumentError('AES block must be 16 bytes');
    }
    final s = List<int>.of(block);
    _addRoundKey(s, 0);
    for (var round = 1; round < _rounds; round++) {
      for (var i = 0; i < 16; i++) {
        s[i] = _sBox[s[i]];
      }
      _shiftRows(s, inverse: false);
      _mixColumns(s, inverse: false);
      _addRoundKey(s, round);
    }
    for (var i = 0; i < 16; i++) {
      s[i] = _sBox[s[i]];
    }
    _shiftRows(s, inverse: false);
    _addRoundKey(s, _rounds);
    return s;
  }

  /// 解密单个 16 字节块。
  List<int> decryptBlock(List<int> block) {
    if (block.length != 16) {
      throw ArgumentError('AES block must be 16 bytes');
    }
    final s = List<int>.of(block);
    _addRoundKey(s, _rounds);
    for (var round = _rounds - 1; round >= 1; round--) {
      _shiftRows(s, inverse: true);
      for (var i = 0; i < 16; i++) {
        s[i] = _invSBox[s[i]];
      }
      _addRoundKey(s, round);
      _mixColumns(s, inverse: true);
    }
    _shiftRows(s, inverse: true);
    for (var i = 0; i < 16; i++) {
      s[i] = _invSBox[s[i]];
    }
    _addRoundKey(s, 0);
    return s;
  }

  /// CBC 加密（PKCS7 填充）。
  List<int> cbcEncrypt(List<int> plaintext, List<int> iv) {
    if (iv.length != 16) throw ArgumentError('IV must be 16 bytes');
    final padded = _pkcs7Pad(plaintext);
    final out = <int>[];
    var prev = List<int>.of(iv);
    for (var o = 0; o < padded.length; o += 16) {
      final block = List<int>.generate(16, (i) => padded[o + i] ^ prev[i]);
      prev = encryptBlock(block);
      out.addAll(prev);
    }
    return out;
  }

  /// CBC 解密（去 PKCS7 填充，填充非法抛 [FormatException]）。
  List<int> cbcDecrypt(List<int> ciphertext, List<int> iv) {
    if (iv.length != 16) throw ArgumentError('IV must be 16 bytes');
    if (ciphertext.isEmpty || ciphertext.length % 16 != 0) {
      throw const FormatException('ciphertext is not a multiple of 16');
    }
    final out = <int>[];
    var prev = List<int>.of(iv);
    for (var o = 0; o < ciphertext.length; o += 16) {
      final block = ciphertext.sublist(o, o + 16);
      final dec = decryptBlock(block);
      out.addAll(List<int>.generate(16, (i) => dec[i] ^ prev[i]));
      prev = block;
    }
    return _pkcs7Unpad(out);
  }

  /// ECB 加密（PKCS7 填充）。
  List<int> ecbEncrypt(List<int> plaintext) {
    final padded = _pkcs7Pad(plaintext);
    final out = <int>[];
    for (var o = 0; o < padded.length; o += 16) {
      out.addAll(encryptBlock(padded.sublist(o, o + 16)));
    }
    return out;
  }

  /// ECB 解密（去 PKCS7 填充）。
  List<int> ecbDecrypt(List<int> ciphertext) {
    if (ciphertext.isEmpty || ciphertext.length % 16 != 0) {
      throw const FormatException('ciphertext is not a multiple of 16');
    }
    final out = <int>[];
    for (var o = 0; o < ciphertext.length; o += 16) {
      out.addAll(decryptBlock(ciphertext.sublist(o, o + 16)));
    }
    return _pkcs7Unpad(out);
  }

  static List<int> _pkcs7Pad(List<int> data) {
    final pad = 16 - data.length % 16;
    return <int>[...data, ...List<int>.filled(pad, pad)];
  }

  static List<int> _pkcs7Unpad(List<int> data) {
    if (data.isEmpty) throw const FormatException('pkcs7: empty');
    final pad = data.last;
    if (pad < 1 || pad > 16 || pad > data.length) {
      throw const FormatException('pkcs7: invalid padding');
    }
    for (var i = data.length - pad; i < data.length; i++) {
      if (data[i] != pad) {
        throw const FormatException('pkcs7: invalid padding');
      }
    }
    return data.sublist(0, data.length - pad);
  }
}

// ---------------------------------------------------------------- 信封
/// 键排序 JSON 字符串化（OpenList sortedJsonStringify 语义）：
/// 对象键按字典序递归排序，数组保序，字符串 JSON 转义，
/// 整数值 double 输出为整数（对齐 Go %v float64）。
/// 分享/加密请求体先经此再 AES-CBC。
String pan139SortedJson(Object? value) {
  if (value == null) return 'null';
  if (value is String) return jsonEncode(value);
  if (value is bool) return value.toString();
  if (value is int) return value.toString();
  if (value is double) {
    if (value.isFinite && value == value.roundToDouble()) {
      return value.toInt().toString();
    }
    return jsonEncode(value);
  }
  if (value is List) {
    return '[${value.map(pan139SortedJson).join(',')}]';
  }
  if (value is Map) {
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    final pairs = keys.map(
      (k) => '${jsonEncode(k)}:${pan139SortedJson(value[k])}',
    );
    return '{${pairs.join(',')}}';
  }
  return jsonEncode(value.toString());
}

/// 139 加密信封（OpenList yun139EncryptedRequest 请求侧）：
/// 键排序 JSON → AES-CBC（PKCS7，随机 IV）→ base64(IV || 密文)。
/// [iv] 仅测试注入，生产缺省安全随机 16 字节。
String pan139EncryptPayload(
  Object? body, {
  required List<int> key,
  List<int>? iv,
}) {
  final useIv =
      iv ?? List<int>.generate(16, (_) => Random.secure().nextInt(256));
  final cipher = Pan139Aes(key)
      .cbcEncrypt(utf8.encode(pan139SortedJson(body)), useIv);
  return base64Encode(<int>[...useIv, ...cipher]);
}

/// 解密 139 加密信封响应：base64 解码 → 前 16 字节 IV →
/// AES-CBC 解密 → 明文 JSON 字符串。响应若为明文 JSON
/// （以 `{` 开头）原样返回（OpenList 同样容忍）。
String pan139DecryptPayload(String payload, {required List<int> key}) {
  final text = payload.trim();
  if (text.startsWith('{')) return text;
  final decoded = base64Decode(base64.normalize(text));
  if (decoded.length <= 16) {
    throw const FormatException('encrypted payload too short');
  }
  final plain = Pan139Aes(key)
      .cbcDecrypt(decoded.sublist(16), decoded.sublist(0, 16));
  return utf8.decode(plain);
}

/// 分享请求体加密（密钥 [pan139ShareAesKey]）。
String pan139ShareEncryptBody(Map<String, Object?> body, {List<int>? iv}) =>
    pan139EncryptPayload(body, key: utf8.encode(pan139ShareAesKey), iv: iv);

/// 分享响应解密，返回明文 JSON 字符串。
String pan139ShareDecryptBody(String payload) =>
    pan139DecryptPayload(payload, key: utf8.encode(pan139ShareAesKey));

// ---------------------------------------------------------------- 分享
/// 分享列目录请求体（getOutLinkInfoV6，OpenList shareGetFilesWithRef）。
/// [account] 为登录账号（手机号），游客传 ''；[pCaID] 根目录为
/// `root`，子目录传目录条目的 caId。POST
/// `$pan139ShareBaseUrl$pan139ShareListPath`，体经
/// [pan139ShareEncryptBody]，头 [pan139ShareHeaders]。
Map<String, Object?> pan139ShareListBody({
  String account = '',
  required String linkId,
  String passwd = '',
  String pCaID = 'root',
}) => <String, Object?>{
  'getOutLinkInfoReq': <String, Object?>{
    'account': account,
    'linkID': linkId,
    'passwd': passwd,
    'pCaID': pCaID,
  },
};

/// 分享文件信息请求体（getContentInfoFromOutLink，
/// OpenList shareGetLinkWithRef 第一步）：拿 presentURL 预览链。
Map<String, Object?> pan139ShareContentInfoBody({
  String account = '',
  required String linkId,
  String passwd = '',
  required String contentId,
}) => <String, Object?>{
  'getContentInfoFromOutLinkReq': <String, Object?>{
    'contentId': contentId,
    'linkID': linkId,
    'passwd': passwd,
    'account': account,
  },
};

/// 分享下载请求体（dlFromOutLinkV3，第二步，需登录 account）：
/// 拿原画 CDN/重定向链。coIDLst.item 为文件 coId 数组。
Map<String, Object?> pan139ShareDownloadBody({
  required String account,
  required String linkId,
  String passwd = '',
  required List<String> coIds,
}) => <String, Object?>{
  'dlFromOutLinkReqV3': <String, Object?>{
    'account': account,
    'linkID': linkId,
    'passwd': passwd,
    'coIDLst': <String, Object?>{'item': coIds},
  },
};

/// 分享条目（目录 caLst / 文件 coLst 统一形态，
/// OpenList types.go ShareCatalog / ShareContent）。
class Pan139ShareEntry {
  const Pan139ShareEntry({
    required this.id,
    required this.name,
    required this.isDirectory,
    this.size = 0,
    this.udTime = '',
    this.coType = 0,
    this.coPath = '',
    this.presentUrl = '',
    this.downloadUrl = '',
  });

  /// 目录 caId / 文件 coId。
  final String id;
  final String name;
  final bool isDirectory;
  final int size;

  /// `yyyyMMddHHmmss` 原始串。
  final String udTime;
  final int coType;
  final String coPath;

  /// 文件条目偶带的预览/下载链（可能为空）。
  final String presentUrl;
  final String downloadUrl;
}

/// getOutLinkInfoV6 响应（OpenList ShareListResp + BaseResp）。
class Pan139ShareList {
  const Pan139ShareList({
    this.success = false,
    this.code = '',
    this.message = '',
    this.lkName = '',
    this.password = '',
    this.entries = const <Pan139ShareEntry>[],
  });

  final bool success;
  final String code;
  final String message;
  final String lkName;
  final String password;
  final List<Pan139ShareEntry> entries;
}

/// 解析分享列目录响应。[json] 可为 Map 或解密后的 JSON 字符串。
Pan139ShareList pan139ParseShareList(Object? json) {
  final root = _asMap(json);
  if (root == null) return const Pan139ShareList();
  final data = _asMap(root['data']);
  final entries = <Pan139ShareEntry>[];
  final caLst = data?['caLst'];
  if (caLst is List) {
    for (final e in caLst.whereType<Map>()) {
      entries.add(
        Pan139ShareEntry(
          id: (e['caId'] ?? '').toString(),
          name: (e['caName'] ?? '').toString(),
          isDirectory: true,
          udTime: (e['udTime'] ?? '').toString(),
        ),
      );
    }
  }
  final coLst = data?['coLst'];
  if (coLst is List) {
    for (final e in coLst.whereType<Map>()) {
      entries.add(
        Pan139ShareEntry(
          id: (e['coId'] ?? '').toString(),
          name: (e['coName'] ?? '').toString(),
          isDirectory: false,
          size: _asInt(e['coSize']),
          udTime: (e['udTime'] ?? '').toString(),
          coType: _asInt(e['coType']),
          coPath: (e['coPath'] ?? '').toString(),
          presentUrl: (e['presentURL'] ?? '').toString(),
          downloadUrl: (e['downloadURL'] ?? '').toString(),
        ),
      );
    }
  }
  return Pan139ShareList(
    success: root['success'] == true,
    code: (root['code'] ?? '').toString(),
    message: (root['message'] ?? '').toString(),
    lkName: (data?['lkName'] ?? '').toString(),
    password: (data?['password'] ?? '').toString(),
    entries: entries,
  );
}

/// getContentInfoFromOutLink 响应（OpenList ShareContentInfoResp）：
/// data.contentInfo.presentURL 为预览链（游客仅此），
/// cdnDownLoadUrl 偶带下载链。
class Pan139ShareContentInfo {
  const Pan139ShareContentInfo({
    this.success = false,
    this.code = '',
    this.message = '',
    this.presentUrl = '',
    this.cdnDownloadUrl = '',
  });

  final bool success;
  final String code;
  final String message;
  final String presentUrl;
  final String cdnDownloadUrl;
}

Pan139ShareContentInfo pan139ParseShareContentInfo(Object? json) {
  final root = _asMap(json);
  if (root == null) return const Pan139ShareContentInfo();
  final info = _asMap(_asMap(root['data'])?['contentInfo']);
  return Pan139ShareContentInfo(
    success: root['success'] == true,
    code: (root['code'] ?? '').toString(),
    message: (root['message'] ?? '').toString(),
    presentUrl: (info?['presentURL'] ?? '').toString(),
    cdnDownloadUrl: (info?['cdnDownLoadUrl'] ?? '').toString(),
  );
}

/// dlFromOutLinkV3 响应（OpenList ShareDownloadResp）：
/// data.extInfo.cdnDownloadUrl / data.redrUrl / data.downloadURL，
/// [bestUrl] 按 OpenList 优先级取链。
class Pan139ShareDownload {
  const Pan139ShareDownload({
    this.success = false,
    this.code = '',
    this.message = '',
    this.downloadUrl = '',
    this.redrUrl = '',
    this.cdnDownloadUrl = '',
  });

  final bool success;
  final String code;
  final String message;
  final String downloadUrl;
  final String redrUrl;
  final String cdnDownloadUrl;

  String get bestUrl {
    if (cdnDownloadUrl.isNotEmpty) return cdnDownloadUrl;
    if (redrUrl.isNotEmpty) return redrUrl;
    return downloadUrl;
  }
}

Pan139ShareDownload pan139ParseShareDownload(Object? json) {
  final root = _asMap(json);
  if (root == null) return const Pan139ShareDownload();
  final data = _asMap(root['data']);
  final ext = _asMap(data?['extInfo']);
  return Pan139ShareDownload(
    success: root['success'] == true,
    code: (root['code'] ?? '').toString(),
    message: (root['message'] ?? '').toString(),
    downloadUrl: (data?['downloadURL'] ?? '').toString(),
    redrUrl: (data?['redrUrl'] ?? '').toString(),
    cdnDownloadUrl: (ext?['cdnDownloadUrl'] ?? '').toString(),
  );
}

// ---------------------------------------------------------------- 个人云
/// personal_new 列目录请求体（OpenList personalGetFiles）：
/// POST `<personalHost>$pan139PersonalListPath`，游标分页
/// （响应 data.nextPageCursor，空为末页），根 parentFileId 为 `/`。
Map<String, Object?> pan139PersonalListBody({
  String parentFileId = '/',
  String pageCursor = '',
  int pageSize = 100,
}) => <String, Object?>{
  'imageThumbnailStyleList': <String>['Small', 'Large'],
  'orderBy': 'updated_at',
  'orderDirection': 'DESC',
  'pageInfo': <String, Object?>{'pageCursor': pageCursor, 'pageSize': pageSize},
  'parentFileId': parentFileId,
};

/// personal_new 取直链请求体（OpenList personalGetLink）：
/// POST `<personalHost>$pan139PersonalDownloadPath`。
Map<String, Object?> pan139PersonalDownloadBody(String fileId) =>
    <String, Object?>{'fileId': fileId};

/// 解析 getDownloadUrl 响应取直链：data.cdnSwitch 为 true 且
/// cdnUrl 非空时优先 cdnUrl，否则 data.url
/// （OpenList personalGetLink；现行驱动另容忍 downloadUrl，
/// 此处一并兜底）。无链返回 ''。
String pan139ParsePersonalDownloadUrl(Object? json) {
  final data = _asMap(_asMap(json)?['data']);
  if (data == null) return '';
  final cdnUrl = (data['cdnUrl'] ?? '').toString();
  if (cdnUrl.isNotEmpty && data['cdnSwitch'] == true) return cdnUrl;
  final url = (data['url'] ?? '').toString();
  if (url.isNotEmpty) return url;
  if (cdnUrl.isNotEmpty) return cdnUrl;
  return (data['downloadUrl'] ?? '').toString();
}

int _asInt(Object? v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  return int.tryParse(v?.toString() ?? '') ?? 0;
}

// ------------------------------------------------------------ 邮箱 Cookie

/// 139 mail-cookie channel (v0.28.63, frontier report):
/// SmartStrm's maintained 139 login is the mail SSO cookie
/// (`RMKEY` + `Os_SSo_Sid` from mail.10086.cn) exchanged for
/// the drive authorization. The exchange itself needs the
/// official login flow, so the host-side step is recognition
/// and preservation: extract the mail pair verbatim from any
/// harvested/pasted cookie string so it is never dropped by
/// normalization, and let callers tell "mail cookie only"
/// (needs official-page exchange) from "no credential".
/// Returns '' when either segment is missing. Values are
/// credentials — log lengths only, never the string.
String pan139MailCookie(String credential) {
  String? rmkey;
  String? sid;
  for (final part in credential.split(';')) {
    final eq = part.indexOf('=');
    if (eq <= 0) continue;
    final name = part.substring(0, eq).trim();
    final value = part.substring(eq + 1).trim();
    if (value.isEmpty) continue;
    if (name == 'RMKEY') rmkey ??= value;
    if (name == 'Os_SSo_Sid') sid ??= value;
  }
  if (rmkey == null || sid == null) return '';
  return 'RMKEY=$rmkey; Os_SSo_Sid=$sid';
}

/// Whether [credential] carries only the mail SSO pair and no
/// drive authorization segment (exchange still required).
bool pan139MailCookieOnly(String credential) =>
    pan139MailCookie(credential).isNotEmpty &&
    !credential.toLowerCase().contains('authorization=');
