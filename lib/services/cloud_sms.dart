/// Phone/SMS login for domestic cloud drives.
///
/// Per-drive reality check (2026-12, public web login flows):
/// - 阿里云盘: passport.aliyundrive.com exposes the web SMS endpoints
///   `/newlogin/sms/send.do` + `/newlogin/sms/login.do` (same paths the
///   open-source aligo client documents). They may still be gated by
///   Aliyun risk control (bx-umidtoken / slider) depending on IP/device;
///   when that happens we surface a readable error and offer the
///   official-page route instead of pretending it worked.
/// - 光鸭云盘: two-step SMS against account.guangyapan.com
///   (captcha/init -> verification -> verify -> signin, v0.28.28);
///   no web login page (www root is a download-App page) and no
///   device-code authorization.
/// - 123 云盘: no publicly documented SMS endpoint we could verify;
///   account+password sign-in already works direct, SMS/QR go through
///   the official page.
/// - 夸克 / 115 / 天翼 / 百度 / 移动: web SMS login is bound to slider
///   captcha / device fingerprint / signed requests (e.g. 天翼 web login
///   switched to slider verification; 百度 passport requires captcha
///   tokens). Re-implementing those would mean bypassing human checks,
///   which we don't do. Instead the user completes SMS login on the
///   drive's own official page inside a native WebView Activity
///   (android/.../CloudLoginActivity.kt, channel `mochiplay/cloud_login`)
///   and the resulting Cookie/token is handed back to Dart and stored
///   in the existing [CloudAccount] shape, local only.
///
/// Nothing here embeds any account credential; only the user's own
/// login, against official endpoints/pages.
library;

import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'cloud_drives.dart';
import 'user_source_http.dart' show sharedStrictClient;

enum CloudLoginMode {
  /// In-app phone + SMS code form talking to the official endpoint.
  smsDirect,

  /// In-app phone/account + password form (123).
  passwordDirect,

  /// Official login page in a native WebView; user does SMS there.
  officialPage,

  /// Spider-source slot （一号盘/盘链/挂载直链/蜗牛4K): no official
  /// login page or browsing API — paste a Cookie, stored encrypted,
  /// injected only into matching spider-source requests.
  pasteOnly,
}

extension CloudLoginInfo on CloudKind {
  CloudLoginMode get loginMode => switch (this) {
    CloudKind.aliyun || CloudKind.guangya => CloudLoginMode.smsDirect,
    CloudKind.pan123 => CloudLoginMode.passwordDirect,
    CloudKind.yihaopan ||
    CloudKind.panlian ||
    CloudKind.guazai ||
    CloudKind.woniu4k => CloudLoginMode.pasteOnly,
    _ => CloudLoginMode.officialPage,
  };

  /// Short, honest explanation shown on the login page.
  String get loginModeNote => switch (this) {
    CloudKind.aliyun =>
      '手机号 + 短信验证码直接登录阿里云盘官方接口。'
          '若被官方风控拦截（滑块验证等），可改用下方「打开官方登录页」。',
    CloudKind.pan123 => '手机号 + 密码直接登录。想用短信验证码或扫码，点下方「打开官方登录页」在 123 官方页面完成。',
    CloudKind.quark =>
      '夸克短信登录带滑块/风控校验，无法在本应用内直连。'
          '点下方按钮打开夸克官方登录页，在官方页面用手机号 + 短信验证码登录，成功后自动返回。',
    CloudKind.pan115 =>
      '115 短信登录带验证码/风控校验，无法在本应用内直连。'
          '点下方按钮打开 115 官方登录页，在官方页面用手机号 + 短信验证码（或扫码）登录，成功后自动返回。',
    CloudKind.tianyi =>
      '天翼网页登录已改为滑块验证，短信接口无法在本应用内直连。'
          '点下方按钮打开天翼官方登录页，在官方页面用手机号 + 短信验证码登录，成功后自动返回。',
    CloudKind.baidu =>
      '百度 passport 短信登录带图形/滑块验证码与风控，无法在本应用内直连。'
          '点下方按钮打开百度网盘官方登录页，在官方页面用手机号 + 短信验证码登录，成功后自动返回。',
    CloudKind.mobile139 =>
      '移动云盘短信登录带验证码/风控校验（实验性支持）。'
          '点下方按钮打开移动云盘官方登录页，在官方页面用手机号 + 短信验证码登录，成功后自动返回。',
    CloudKind.xunlei =>
      '迅雷短信登录带滑块/风控校验，无法在本应用内直连。'
          '点下方按钮打开迅雷云盘官方登录页，在官方页面用手机号 + 短信验证码（或扫码）登录，'
          '看到文件列表后自动返回；若没自动返回，点右上角「完成」。',
    CloudKind.uc =>
      'UC 短信登录带滑块/风控校验，无法在本应用内直连。'
          '点下方按钮打开 UC 网盘官方登录页，在官方页面用手机号 + 短信验证码（或扫码）登录，'
          '成功后自动返回；若没自动返回，点右上角「完成」。',
    CloudKind.bilibili =>
      '哔哩哔哩不是网盘：点下方按钮打开哔哩哔哩官方登录页，'
          '在官方页面用扫码/短信/密码登录，成功后自动返回。'
          '登录后可浏览收藏夹与历史记录、搜索视频并播放。',
    CloudKind.guangya =>
      '手机号 + 短信验证码直接登录光鸭官方接口（实验性支持）。'
          '光鸭官网首页是下载 App 页、没有网页登录，不要去官网找登录入口；'
          '若短信被风控拦截，可用下方高级选项粘贴 token JSON。',
    CloudKind.yihaopan ||
    CloudKind.panlian ||
    CloudKind.guazai ||
    CloudKind.woniu4k =>
      '蜘蛛源取流账户槽位：没有可浏览的网盘接口，也没有官网登录页可直达。'
          '粘贴 Cookie 保存后，凭据经本机系统加密后保存，仅用于名称匹配的'
          '蜘蛛源取流；保存时不联网验证。',
  };

  /// Official login page opened in the native WebView. All hosts are
  /// also allow-listed natively in CloudLoginActivity.
  String get officialLoginUrl => switch (this) {
    CloudKind.aliyun => 'https://www.aliyundrive.com/sign/in',
    CloudKind.quark => 'https://pan.quark.cn/',
    CloudKind.pan115 => 'https://115.com/',
    CloudKind.tianyi => 'https://cloud.189.cn/web/login.html',
    CloudKind.baidu => 'https://passport.baidu.com/v2/?login&tpl=netdisk&u=https%3A%2F%2Fpan.baidu.com%2Fdisk%2Fmain',
    CloudKind.pan123 => 'https://www.123pan.com/login',
    CloudKind.mobile139 => 'https://yun.139.com/',
    CloudKind.xunlei => 'https://pan.xunlei.com/',
    CloudKind.uc => 'https://drive.uc.cn/',
    CloudKind.bilibili => 'https://passport.bilibili.com/login',
    // 光鸭 (v0.28.28): no web login page exists — the www root
    // is a download-App page. SMS direct only; '' so no route
    // can open the download page as a "login" page again.
    CloudKind.guangya => '',
    // Slots have no official login page; '' = paste-only, the UI
    // must not offer a WebView login for them.
    CloudKind.yihaopan ||
    CloudKind.panlian ||
    CloudKind.guazai ||
    CloudKind.woniu4k => '',
  };

  /// Origins whose cookies are harvested after official-page login.
  /// CookieManager only returns cookies visible to each URL, so list
  /// every host the driver talks to.
  List<String> get cookieUrls => switch (this) {
    CloudKind.aliyun => const ['https://www.aliyundrive.com/'],
    CloudKind.quark => const [
      'https://pan.quark.cn/',
      'https://drive-pc.quark.cn/',
      'https://quark.cn/',
    ],
    CloudKind.pan115 => const [
      'https://115.com/',
      'https://webapi.115.com/',
      'https://passport.115.com/',
    ],
    // Parent/SSO hosts first, cloud.189.cn last (v0.28.27):
    // harvest merges last-wins, so the freshest host-only
    // COOKIE_LOGIN_USER/SSON pair must come from cloud itself,
    // not be overwritten by a stale parent-domain segment.
    CloudKind.tianyi => const [
      'https://189.cn/',
      'https://m.cloud.189.cn/',
      'https://open.e.189.cn/',
      'https://cloud.189.cn/',
      'https://cloud.189.cn/web/',
    ],
    CloudKind.baidu => const [
      'https://pan.baidu.com/',
      'https://passport.baidu.com/',
      'https://baidu.com/',
    ],
    CloudKind.pan123 => const [
      'https://www.123pan.com/',
      'https://login.123pan.com/',
      'https://yun.123pan.com/',
    ],
    // Parent domains first, specific hosts last: harvest merges
    // last-wins, so the freshest host-only value must come last.
    CloudKind.mobile139 => const [
      'https://139.com/',
      'https://10086.cn/',
      'https://mail.10086.cn/',
      'https://caiyun.139.com/',
      'https://personal-kd-njs.yun.139.com/',
      'https://user-njs.yun.139.com/',
      'https://yun.139.com/',
      'https://yun.139.com/w/',
    ],
    CloudKind.xunlei => const [
      'https://pan.xunlei.com/',
      'https://i.xunlei.com/',
      'https://xunlei.com/',
    ],
    CloudKind.uc => const [
      'https://drive.uc.cn/',
      'https://pc-api.uc.cn/',
      'https://uc.cn/',
    ],
    CloudKind.bilibili => const [
      'https://www.bilibili.com/',
      'https://passport.bilibili.com/',
      'https://api.bilibili.com/',
      'https://bilibili.com/',
    ],
    CloudKind.guangya => const [
      'https://www.guangyapan.com/',
      'https://api.guangyapan.com/',
      'https://account.guangyapan.com/',
      'https://guangyapan.com/',
    ],
    CloudKind.yihaopan ||
    CloudKind.panlian ||
    CloudKind.guazai ||
    CloudKind.woniu4k => const [],
  };

  /// Cookie names that only exist once logged in; used for automatic
  /// return from the WebView. Empty = rely on the manual
  /// 「已登录，完成」button (marker names not reliably known).
  List<String> get successCookieMarkers => switch (this) {
    // 迅雷: sessionid/userid cookies are not proof of a usable drive
    // session; auto-return relies on jsExtract finding credentials.
    CloudKind.xunlei => const [],
    // 光鸭: token lives in page storage (jsExtract), cookies alone
    // are not proof of a usable session.
    CloudKind.guangya => const [],
    CloudKind.quark => const ['__pus'],
    CloudKind.uc => const ['__puus'],
    CloudKind.pan115 => const ['UID', 'SEID'],
    CloudKind.baidu => const ['BDUSS'],
    CloudKind.bilibili => const ['SESSDATA'],
    // 139: the authorization cookie is the credential itself
    // (Basic pc:…). Without it the harvested cookie string is
    // useless to the driver and to spider pan139 lines, so it is
    // both the auto-return marker and a hard requirement in
    // accountFromWebResult. Previously this was empty: no
    // auto-return, and any pre-login cookie was accepted, then
    // verification failed and nothing was saved.
    CloudKind.mobile139 => const ['authorization'],
    _ => const [],
  };

  /// Markers the native WebView waits for before auto-returning.
  /// Stricter than [successCookieMarkers] where a paired cookie is
  /// set a beat later （夸克 __puus, 百度 STOKEN, 115 CID): returning
  /// on the first segment alone harvested a half credential that
  /// spiders then rejected as 未配置. Manual 「完成」 still returns
  /// whatever exists and Dart only requires the minimum markers,
  /// so a drive that never sets the paired segment is not blocked.
  List<String> get autoReturnCookieMarkers => switch (this) {
    CloudKind.quark => const ['__pus', '__puus'],
    CloudKind.baidu => const ['BDUSS', 'STOKEN'],
    CloudKind.pan115 => const ['UID', 'SEID', 'CID'],
    // Tianyi (v0.28.27): auto-return only once BOTH segments
    // land — COOKIE_LOGIN_USER (sessionKey) and SSON (SSO
    // session); returning on the first alone harvested a half
    // credential spiders rejected. Manual 完成 is not
    // hard-blocked (successCookieMarkers stays empty) in case a
    // segment name drifts — driver login() verifies.
    CloudKind.tianyi => const ['COOKIE_LOGIN_USER', 'SSON'],
    _ => successCookieMarkers,
  };

  /// JS evaluated in the official page to extract a token that is not
  /// in cookies (Aliyun/123 keep it in localStorage). Must return a
  /// string; '' means "not logged in yet". Read-only, same-origin page.
  String get jsExtract => switch (this) {
    CloudKind.aliyun =>
      "(function(){try{var t=localStorage.getItem('token');"
          "if(!t)return '';var j=JSON.parse(t);"
          "return j.refresh_token||j.refreshToken||'';}catch(e){return '';}})()",
    CloudKind.pan123 =>
      // 123 web token key name is not publicly documented; scan
      // localStorage values for a JWT-shaped string. Uncertain —
      // password login remains the reliable route.
      "(function(){try{for(var i=0;i<localStorage.length;i++){"
          "var v=localStorage.getItem(localStorage.key(i))||'';"
          "var m=v.match(/eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+/);"
          "if(m)return m[0];}return '';}catch(e){return '';}})()",
    CloudKind.xunlei =>
      // Web pan keeps auth in localStorage: credentials_<clientId>
      // {access_token,refresh_token,…}, captcha_<…> {token}, and
      // deviceid (32 hex chars, possibly comma-suffixed). Return a
      // normalized JSON string; '' until access_token exists.
      "(function(){try{var cred=null,cid='',cap='';"
          "for(var i=0;i<localStorage.length;i++){var k=localStorage.key(i)||'';"
          "if(k.indexOf('credentials_')===0){try{var v=JSON.parse(localStorage.getItem(k));"
          "if(v&&v.access_token){cred=v;cid=k.substring(12);}}catch(e){}}"
          "else if(k.indexOf('captcha_')===0){try{var c=JSON.parse(localStorage.getItem(k));"
          "if(c&&c.token)cap=c.token;}catch(e){}}}"
          "if(!cred)return '';"
          "var dev='',raw=localStorage.getItem('deviceid')||'';"
          "var m=/[0-9a-fA-F]{32}/.exec(raw);if(m)dev=m[0];"
          "return JSON.stringify({access_token:cred.access_token||'',"
          "refresh_token:cred.refresh_token||'',captcha_token:cap,"
          "device_id:dev,client_id:cid,"
          "user_id:cred.user_id||cred.userid||''});"
          "}catch(e){return '';}})()",
    CloudKind.mobile139 =>
      // v0.28.22 full scan: document.cookie every segment + all
      // storage keys/values, matching plain pc:/mobile:, Basic+plain
      // and Basic+base64(cGM6...) shapes. Previously only storage
      // keys named *authorization* were scanned and only plain pc:
      // accepted, so a real login was judged missing authorization.
      "(function(){try{function pick(t){if(!t)return '';"
          "var m=/(?:Basic\\s+|Basic%20)?((?:pc|mobile):[^\\\"'\\s;]+)/.exec(t);"
          "if(m)return 'Basic '+m[1];"
          "var b=/(?:Basic\\s+|Basic%20)?(cGM6[A-Za-z0-9+/=_-]+|bW9iaWxl[A-Za-z0-9+/=_-]+)/.exec(t);"
          "if(b){try{var d=atob(b[1].replace(/-/g,'+').replace(/_/g,'/'));"
          "if(d.indexOf('pc:')===0||d.indexOf('mobile:')===0)return 'Basic '+d;}catch(e){}}"
          "return '';}"
          "var r=pick(document.cookie||'');if(r)return r;"
          "try{r=pick(decodeURIComponent(document.cookie||''));if(r)return r;}catch(e){}"
          "var stores=[localStorage,sessionStorage];"
          "for(var s=0;s<stores.length;s++){var st=stores[s];"
          "for(var i=0;i<st.length;i++){var k=st.key(i)||'';"
          "var v=st.getItem(k)||'';if(v.length>65536)continue;"
          "r=pick(k)||pick(v);if(r)return r;"
          "try{r=pick(decodeURIComponent(v));if(r)return r;}catch(e){}}}"
          "return '';}catch(e){return '';}})()",
    CloudKind.guangya =>
      // Guangya web storage shape is not publicly documented;
      // scan local+session storage (JSON values recursively) for
      // token-ish keys. Returns normalized JSON; '' until an
      // access_token is found. Uncertain — paste stays as fallback.
      "(function(){try{var out={};"
          "function grab(o,d){if(!o||typeof o!=='object'||d>4)return;"
          "for(var k in o){var v=o[k];var lk=k.toLowerCase();"
          "if(typeof v==='string'&&v){"
          "if(lk==='access_token'||lk==='accesstoken')out.access_token=out.access_token||v;"
          "else if(lk==='refresh_token'||lk==='refreshtoken')out.refresh_token=out.refresh_token||v;"
          "else if(lk==='client_id'||lk==='clientid')out.client_id=out.client_id||v;"
          "else if(lk==='device_id'||lk==='deviceid')out.device_id=out.device_id||v;}"
          "else if(v&&typeof v==='object')grab(v,d+1);}}"
          "var stores=[localStorage,sessionStorage];"
          "for(var s=0;s<stores.length;s++){var st=stores[s];"
          "for(var i=0;i<st.length;i++){var k=st.key(i)||'';"
          "var v=st.getItem(k)||'';var lk=k.toLowerCase();"
          "if(lk.indexOf('access_token')>=0&&v.length>=20&&v[0]!=='{')"
          "out.access_token=out.access_token||v;"
          "try{grab(JSON.parse(v),0);}catch(e){}}}"
          "if(!out.access_token)return '';"
          "return JSON.stringify(out);"
          "}catch(e){return '';}})()",
    _ => '',
  };
}

class CloudWebLoginResult {
  const CloudWebLoginResult({this.cookie = '', this.jsValue = ''});
  final String cookie;
  final String jsValue;
}

/// Opens the official login page via the native WebView Activity.
/// Returns null when the user cancels.
Future<CloudWebLoginResult?> openOfficialLoginPage(CloudKind kind) async {
  const channel = MethodChannel('mochiplay/cloud_login');
  try {
    final r = await channel.invokeMapMethod<String, dynamic>('openLoginPage', {
      'url': kind.officialLoginUrl,
      'title': '${kind.label}登录',
      'cookieUrls': kind.cookieUrls,
      'markers': kind.autoReturnCookieMarkers,
      'jsExtract': kind.jsExtract,
    });
    if (r == null) return null;
    return CloudWebLoginResult(
      cookie: r['cookie']?.toString() ?? '',
      jsValue: r['jsValue']?.toString() ?? '',
    );
  } on MissingPluginException {
    throw Exception('当前平台不支持打开官方登录页，请用下方高级选项粘贴凭据');
  } on PlatformException catch (e) {
    throw Exception('打开官方登录页失败：${e.message ?? e.code}');
  }
}

/// Builds an (unverified) account from an official-page result.
/// Callers must still run `CloudDriver.of(account).login()` to verify
/// before saving; that keeps a half-finished login from being stored.
CloudAccount accountFromWebResult(CloudKind kind, CloudWebLoginResult r) {
  switch (kind) {
    case CloudKind.aliyun:
      final token = r.jsValue.trim();
      if (token.isEmpty) {
        throw Exception('还没检测到登录成功：请在官方页面完成登录，看到文件列表后再点右上角「完成」');
      }
      return CloudAccount(kind: kind, credential: token);
    case CloudKind.xunlei:
      // jsValue is the normalized credential JSON from localStorage;
      // merge the harvested cookies in as a fallback field.
      final cred = parseXunleiCredential(r.jsValue);
      if (!cred.canCallApi && !cred.canRefresh) {
        throw Exception(
          '还没检测到登录成功：请在官方页面完成登录，看到文件列表后再点右上角「完成」。'
          '若已看到文件列表仍失败，迅雷网页版存储方式可能已变化，'
          '可改用下方高级选项粘贴 Cookie + Authorization',
        );
      }
      final merged = cred.cookie.isNotEmpty || r.cookie.trim().isEmpty
          ? cred
          : cred.copyWith(cookie: r.cookie.trim());
      return CloudAccount(kind: kind, credential: merged.encode());
    case CloudKind.guangya:
      // jsValue is the normalized token JSON from page storage;
      // merge harvested cookies as a fallback field. With neither
      // token nor cookie the login clearly didn't finish; with
      // cookie only, let the driver verify and error readably.
      final cred = parseGuangyaCredential(r.jsValue);
      final merged = cred.cookie.isNotEmpty || r.cookie.trim().isEmpty
          ? cred
          : cred.copyWith(cookie: r.cookie.trim());
      if (!merged.canCallApi && !merged.canRefresh) {
        throw Exception(
          '还没检测到登录成功：请在光鸭官网页面完成登录，看到文件列表后再点右上角「完成」。'
          '若已看到文件列表仍失败，光鸭网页版存储方式可能已变化（实验性支持），'
          '可改用下方高级选项粘贴 token JSON',
        );
      }
      return CloudAccount(kind: kind, credential: merged.encode());
    case CloudKind.uc:
      // __puus is the auto-return marker, but UC has also shipped
      // __pus sessions; accept either and let driver login() verify
      // against /config instead of hard-failing on the marker name.
      final cookie = r.cookie.trim();
      if (cookie.isEmpty) {
        throw Exception('还没检测到登录成功：请在官方页面完成登录后再点右上角「完成」');
      }
      final hasSession = RegExp(r'(^|;\s*)(__puus|__pus)=').hasMatch(cookie);
      if (!hasSession) {
        throw Exception(
          '似乎还没登录成功（缺少 __puus），'
          '请在官方页面完成短信登录，看到文件列表后再点「完成」',
        );
      }
      return CloudAccount(kind: kind, credential: cookie);
    case CloudKind.mobile139:
      // Merge the JS-read authorization into the harvested cookie
      // string (it may be path-scoped away from CookieManager),
      // then require it: a 139 cookie without authorization is a
      // pre-login/mail-SSO cookie that neither the driver nor
      // spider pan139 can use, and saving it is what left the
      // account looking logged-in in the page but 未登录 after.
      final jsToken = mobile139Authorization(r.jsValue);
      final merged = normalizeMobile139Credential(
        jsToken.isEmpty || mobile139Authorization(r.cookie).isNotEmpty
            ? r.cookie
            : '${r.cookie}; authorization=Basic%20$jsToken',
      );
      if (merged.isEmpty) {
        final names = r.cookie
            .split(';')
            .map((e) => e.split('=').first.trim())
            .where((e) => e.isNotEmpty)
            .join(',');
        throw Exception(
          '还没检测到登录成功（缺少 authorization），'
          '请在官方页面完成短信登录，看到文件列表后再点「完成」。'
          '诊断：已抓到 Cookie 段名 [$names]（只显示段名）',
        );
      }
      return CloudAccount(kind: kind, credential: merged);
    case CloudKind.pan123:
      final token = r.jsValue.trim();
      if (token.isEmpty) {
        throw Exception(
          '官方页面登录后没能自动取得 token（123 网页版存储方式可能已变化），'
          '请改用手机号 + 密码登录',
        );
      }
      return CloudAccount(kind: kind, credential: '', extra: {'token': token});
    default:
      final cookie = r.cookie.trim();
      if (cookie.isEmpty) {
        throw Exception('还没检测到登录成功：请在官方页面完成登录后再点右上角「完成」');
      }
      final missing = kind.successCookieMarkers
          .where(
            (m) => !RegExp('(^|;\\s*)${RegExp.escape(m)}=').hasMatch(cookie),
          )
          .toList();
      if (missing.isNotEmpty) {
        throw Exception(
          '似乎还没登录成功（缺少 ${missing.join('/')}），'
          '请在官方页面完成短信登录，看到文件列表后再点「完成」',
        );
      }
      return CloudAccount(kind: kind, credential: cookie);
  }
}

/// Whether a drive error reads like an expired/invalid login
/// (v0.28), so the UI can offer 官网重新登录 instead of a bare
/// retry that will fail the same way. Conservative keyword set:
/// network/timeout errors must not match.
bool cloudErrorLooksLikeExpiredLogin(Object e) {
  final s = e.toString().toLowerCase();
  const hints = [
    '401',
    '403',
    'unauthorized',
    '未登录',
    '请登录',
    '登录失效',
    '登录过期',
    '已过期',
    'token失效',
    'token过期',
    'invalid token',
    'token expired',
    'cookie失效',
    'cookie过期',
    'session expired',
    '账号异常',
  ];
  return hints.any(s.contains);
}

/// 阿里云盘短信登录直连。
///
/// Endpoints/fields follow the public web flow as documented by the
/// open-source aligo client (passport.aliyundrive.com
/// /newlogin/sms/send.do, /newlogin/sms/login.do). Field set may drift
/// and Aliyun risk control may demand a slider (bx-umidtoken) — both
/// surface as readable errors here; we never try to bypass the check.
class AliyunSmsLogin {
  AliyunSmsLogin([http.Client? client])
    : _client = client ?? sharedStrictClient;

  final http.Client _client;

  /// Stable per login attempt, like the web page's deviceId.
  final String _deviceId = _uuid();

  static String _uuid() {
    final rnd = Random.secure();
    String hex(int n) =>
        List.generate(n, (_) => rnd.nextInt(16).toRadixString(16)).join();
    return '${hex(8)}-${hex(4)}-4${hex(3)}-'
        '${(8 + rnd.nextInt(4)).toRadixString(16)}${hex(3)}-${hex(12)}';
  }

  Map<String, String> _form(String phone, [Map<String, String>? extra]) => {
    'phone': phone,
    'countryCode': '86',
    'appName': 'aliyun_drive',
    'appEntrance': 'web',
    'deviceId': _deviceId,
    'isMobile': 'false',
    'lang': 'zh_CN',
    'returnUrl': '',
    'fromSite': '',
    ...?extra,
  };

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, String> form,
  ) async {
    final http.Response r;
    try {
      r = await _client
          .post(
            Uri.parse('https://passport.aliyundrive.com$path'),
            headers: const {
              'Content-Type': 'application/x-www-form-urlencoded',
              'Origin': 'https://passport.aliyundrive.com',
              'Referer':
                  'https://passport.aliyundrive.com/mini_login.htm'
                  '?lang=zh_CN&appName=aliyun_drive&appEntrance=web',
              'User-Agent':
                  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
                  'AppleWebKit/537.36 (KHTML, like Gecko) '
                  'Chrome/124.0 Safari/537.36',
            },
            body: form,
          )
          .timeout(const Duration(seconds: 20));
    } catch (e) {
      throw Exception('网络请求失败，请检查网络后重试（$e）');
    }
    try {
      final decoded = jsonDecode(
        utf8.decode(r.bodyBytes, allowMalformed: true),
      );
      if (decoded is Map) return decoded.cast<String, dynamic>();
    } catch (_) {}
    throw Exception('阿里云盘返回异常（HTTP ${r.statusCode}），可改用下方「打开官方登录页」');
  }

  /// Extracts a human message from passport's nested error shape:
  /// {hasError:true, content:{data:{title/message}, message}} etc.
  String _errorOf(Map<String, dynamic> j, String fallback) {
    String? pick(Object? v) =>
        v is String && v.trim().isNotEmpty ? v.trim() : null;
    final content = j['content'];
    final data = content is Map ? content['data'] : null;
    final msg =
        pick(data is Map ? data['title'] : null) ??
        pick(data is Map ? data['message'] : null) ??
        pick(content is Map ? content['message'] : null) ??
        pick(j['message']) ??
        pick(j['msg']);
    final text = msg ?? fallback;
    // Risk-control / slider demands: say so plainly, point to the
    // official page where the user can complete the check themselves.
    if (RegExp(
      r'umid|滑块|验证|风控|risk|captcha',
      caseSensitive: false,
    ).hasMatch('$text ${j['code'] ?? ''}')) {
      return '阿里云盘要求先完成滑块/风控验证，应用内短信登录被拦截。'
          '请改用下方「打开官方登录页」，在官方页面完成验证与短信登录。';
    }
    return text;
  }

  Future<void> sendCode(String phone) async {
    final j = await _post('/newlogin/sms/send.do', _form(phone));
    if (j['hasError'] == true || j['success'] == false) {
      throw Exception(_errorOf(j, '验证码发送失败，请稍后再试'));
    }
  }

  /// Returns the refresh_token for the existing Aliyun driver.
  Future<String> loginWithCode(String phone, String code) async {
    final j = await _post(
      '/newlogin/sms/login.do',
      _form(phone, {'smsCode': code}),
    );
    if (j['hasError'] == true || j['success'] == false) {
      throw Exception(_errorOf(j, '登录失败，验证码可能不正确或已过期'));
    }
    // Success shape (web flow): content.data.bizExt is base64 JSON
    // containing pds_login_result.refreshToken. Scan defensively —
    // field names have changed before.
    final content = j['content'];
    final data = content is Map ? content['data'] : null;
    final bizExt = data is Map ? data['bizExt']?.toString() : null;
    if (bizExt != null && bizExt.isNotEmpty) {
      try {
        final decoded = jsonDecode(
          utf8.decode(base64Decode(base64.normalize(bizExt))),
        );
        final token = _findRefreshToken(decoded);
        if (token != null) return token;
      } catch (_) {}
    }
    final token = _findRefreshToken(j);
    if (token != null) return token;
    throw Exception(
      '登录接口已返回，但没能解析出 token（阿里接口字段可能已变化）。'
      '请改用下方「打开官方登录页」登录。',
    );
  }

  String? _findRefreshToken(Object? v) {
    if (v is Map) {
      for (final key in ['refreshToken', 'refresh_token']) {
        final t = v[key];
        if (t is String && t.isNotEmpty) return t;
      }
      for (final child in v.values) {
        final t = _findRefreshToken(child);
        if (t != null) return t;
      }
    } else if (v is List) {
      for (final child in v) {
        final t = _findRefreshToken(child);
        if (t != null) return t;
      }
    }
    return null;
  }
}

/// 光鸭云盘短信登录直连 (v0.28.28).
///
/// Two-step SMS flow against account.guangyapan.com, interface
/// facts aligned with the OpenList guangyapan driver (AGPL —
/// re-implemented here, see THIRD-PARTY-NOTICES.md):
/// 1. POST /v1/shield/captcha/init {client_id,
///    action:'POST:/v1/auth/verification', device_id, meta:{…}}
///    -> captcha_token (sent back as X-Captcha-Token header)
/// 2. POST /v1/auth/verification {phone_number:'+86 …',
///    target:'ANY', client_id} -> verification_id (SMS sent);
///    a captcha_invalid answer refreshes the captcha once.
/// 3. POST /v1/auth/verification/verify {verification_id,
///    verification_code, client_id} -> verification_token
/// 4. POST /v1/auth/signin {verification_code,
///    verification_token, username:'+86 …', client_id}
///    -> access_token / refresh_token
/// Every account request carries the X-Device-* identity
/// ([guangyaAccountHeaders], X-Device-Sign `wdi10.<device_id>`,
/// device_id 32 hex). There is NO device-code authorization and
/// no web login page — the former GuangyaDeviceLogin invented
/// one and its authUrl landed on the download-App page.
class GuangyaSmsLogin {
  GuangyaSmsLogin([http.Client? client, String? deviceId])
    : _client = client ?? sharedStrictClient,
      deviceId = (deviceId != null && _isDeviceId(deviceId))
          ? deviceId.toLowerCase()
          : _randomDeviceId();

  final http.Client _client;

  /// 32-hex device identity, persisted inside the credential so
  /// refresh presents the same device the SMS login minted.
  final String deviceId;

  String _captchaToken = '';
  String _verificationId = '';
  String _phone = '';

  static bool _isDeviceId(String v) =>
      RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(v.trim());

  static String _randomDeviceId() {
    final rnd = Random.secure();
    return List.generate(32, (_) => rnd.nextInt(16).toRadixString(16)).join();
  }

  /// `13800000000` -> `+86 13800000000` (the spaced E.164 form
  /// the account API expects in phone_number/username/meta).
  static String normalizePhone(String phone) {
    var p = phone.trim().replaceAll(' ', '');
    if (p.startsWith('+86')) p = p.substring(3);
    if (p.startsWith('86') && p.length == 13) p = p.substring(2);
    return '+86 $p';
  }

  Map<String, String> get _headers =>
      guangyaAccountHeaders(deviceId: deviceId, captchaToken: _captchaToken);

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body,
    String what,
  ) async {
    final http.Response r;
    try {
      r = await _client
          .post(
            Uri.https('account.guangyapan.com', path),
            headers: _headers,
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 20));
    } catch (e) {
      throw Exception('光鸭$what网络请求失败，请检查网络后重试（$e）');
    }
    Map<String, dynamic> j = {};
    try {
      final decoded = jsonDecode(
        utf8.decode(r.bodyBytes, allowMalformed: true),
      );
      if (decoded is Map) j = decoded.cast<String, dynamic>();
    } catch (_) {}
    if (r.statusCode >= 400 || (j['error']?.toString() ?? '').isNotEmpty) {
      final detail =
          (j['error_description'] ??
                  j['message'] ??
                  j['msg'] ??
                  j['error'] ??
                  '')
              .toString()
              .trim();
      // Keep the machine error visible for the captcha retry in
      // sendCode; the UI shows the readable prefix.
      throw Exception(
        '光鸭$what失败（HTTP ${r.statusCode}）'
        '${detail.isEmpty ? '' : '：$detail'}'
        '${(j['error']?.toString() ?? '').isEmpty ? '' : ' [${j['error']}]'}',
      );
    }
    return j;
  }

  Future<void> _initCaptcha(String phoneE164) async {
    final j = await _post('/v1/shield/captcha/init', {
      'client_id': guangyaClientId,
      'action': 'POST:/v1/auth/verification',
      'device_id': deviceId,
      'meta': {
        'username': phoneE164,
        'phone_number': phoneE164,
        'VERIFICATION_PHONE': phoneE164,
      },
    }, '验证码发送');
    _captchaToken = (j['captcha_token'] ?? '').toString().trim();
    if (_captchaToken.isEmpty) {
      throw Exception('光鸭验证码发送失败：未取得 captcha_token（接口字段可能已变化）');
    }
  }

  /// Sends the SMS code; keeps verification_id for [loginWithCode]
  /// on this same instance (the login page holds one instance).
  Future<void> sendCode(String phone) async {
    final phoneE164 = normalizePhone(phone);
    _phone = phone;
    await _initCaptcha(phoneE164);
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final j = await _post('/v1/auth/verification', {
          'phone_number': phoneE164,
          'target': 'ANY',
          'client_id': guangyaClientId,
        }, '验证码发送');
        _verificationId = (j['verification_id'] ?? '').toString().trim();
        if (_verificationId.isEmpty) {
          throw Exception('光鸭验证码发送失败：未返回 verification_id（接口字段可能已变化）');
        }
        return;
      } catch (e) {
        final s = e.toString();
        final captchaStale =
            s.contains('captcha_invalid') ||
            s.contains('captcha_token expired');
        if (!captchaStale || attempt == 1) rethrow;
        await _initCaptcha(phoneE164); // refresh once, then retry
      }
    }
  }

  /// Verifies the SMS code and signs in. Returns the credential
  /// JSON for [GuangyaDriver] (access/refresh/client/device).
  Future<String> loginWithCode(String phone, String code) async {
    if (_verificationId.isEmpty || _phone != phone) {
      throw Exception('请先点「获取验证码」，收到短信后再输入验证码登录');
    }
    final phoneE164 = normalizePhone(phone);
    final verify = await _post('/v1/auth/verification/verify', {
      'verification_id': _verificationId,
      'verification_code': code,
      'client_id': guangyaClientId,
    }, '短信验证');
    final verificationToken = (verify['verification_token'] ?? '')
        .toString()
        .trim();
    if (verificationToken.isEmpty) {
      throw Exception('光鸭短信验证失败：未返回 verification_token，验证码可能不正确或已过期');
    }
    final signin = await _post('/v1/auth/signin', {
      'verification_code': code,
      'verification_token': verificationToken,
      'username': phoneE164,
      'client_id': guangyaClientId,
    }, '登录');
    final access = (signin['access_token'] ?? '').toString().trim();
    if (access.isEmpty) {
      throw Exception('光鸭登录失败：接口未返回 access_token（接口字段可能已变化）');
    }
    _verificationId = ''; // one-time code, never reuse
    return jsonEncode({
      'access_token': access,
      'refresh_token': (signin['refresh_token'] ?? '').toString(),
      'client_id': guangyaClientId,
      'device_id': deviceId,
    });
  }
}
