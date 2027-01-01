/// 123 云盘宿主自解析纯函数层 (v0.28.30)。
///
/// Interface facts checked 2026-12-29 against OpenList public
/// source `drivers/123` + `drivers/123_share` (AGPL-3.0; facts
/// only, re-implemented — see THIRD-PARTY-NOTICES.md). This file
/// is deliberately pure (no I/O, no cloud_drives import) so the
/// field shapes can be unit-tested and reused by Pan123Driver /
/// the MyPan host client without a dependency cycle.
///
/// 核查结论 (vs 现有 Pan123Driver):
/// - list/share 响应条目字段 PascalCase: FileId/FileName/Size/
///   Type(1=目录)/Etag/S3KeyFlag/DownloadUrl; 分页在 data.Next
///   (字符串, "-1"=末页) + data.Total(仅个人盘) + data.InfoList。
/// - 个人盘 download_info 必填: driveId/etag/fileId/fileName/
///   s3keyFlag/size/type, etag/s3keyFlag 必须回传 list 的
///   Etag/S3KeyFlag 原值 (现 streamUrl 传空字符串是 bug)。
/// - share/get 参数名是 parentFileId (小写 p, 现代码
///   ParentFileId 大写 P 与 OpenList 不符), next 恒 "0",
///   靠 Page 递增翻页, data.Next=="-1" 或空页停 (现代码
///   next=1 且只取 Page=1)。
/// - share/download/info 必填: shareKey/SharePwd/etag/fileId/
///   s3keyFlag/size (无 driveId/fileName/type); 直链字段个人盘
///   data.DownloadUrl、分享 data.DownloadURL (大小写不同!),
///   且可能带 params= base64 包裹的真实 URL。
library;

import 'dart:convert';

/// One 123 file entry, etag/s3keyFlag preserved verbatim —
/// download_info rejects (or mis-resolves) empty substitutes.
class Pan123Entry {
  const Pan123Entry({
    required this.fileId,
    required this.name,
    required this.size,
    required this.type,
    this.etag = '',
    this.s3keyFlag = '',
    this.downloadUrl = '',
  });

  final int fileId;
  final String name;
  final int size;

  /// 1 = directory, 0 = file (OpenList File.IsDir).
  final int type;
  final String etag;
  final String s3keyFlag;
  final String downloadUrl;

  bool get isDirectory => type == 1;

  /// Parse one InfoList element. PascalCase is the wire shape;
  /// camelCase fallbacks cover the 123_open API family.
  factory Pan123Entry.fromJson(Map<dynamic, dynamic> e) {
    Object? pick(String pascal, String camel) => e[pascal] ?? e[camel];
    int asInt(Object? v) =>
        v is num ? v.toInt() : int.tryParse('${v ?? ''}') ?? 0;
    return Pan123Entry(
      fileId: asInt(pick('FileId', 'fileId')),
      name: '${pick('FileName', 'fileName') ?? ''}',
      size: asInt(pick('Size', 'size')),
      type: asInt(pick('Type', 'type')),
      etag: '${pick('Etag', 'etag') ?? ''}',
      s3keyFlag: '${pick('S3KeyFlag', 's3KeyFlag') ?? ''}',
      downloadUrl: '${pick('DownloadUrl', 'downloadUrl') ?? ''}',
    );
  }

  /// Compact round-trip encoding for carrying etag/s3keyFlag
  /// through an episode URL / pickCode slot, so play-time
  /// download_info can回传原值 instead of ''.
  String encodePick() => base64Url.encode(
    utf8.encode(
      jsonEncode({
        'f': fileId,
        'n': name,
        's': size,
        't': type,
        if (etag.isNotEmpty) 'e': etag,
        if (s3keyFlag.isNotEmpty) 'k': s3keyFlag,
      }),
    ),
  );

  static Pan123Entry? decodePick(String pick) {
    if (pick.isEmpty) return null;
    try {
      final j = jsonDecode(
        utf8.decode(base64Url.decode(base64.normalize(pick))),
      );
      if (j is! Map) return null;
      return Pan123Entry(
        fileId: (j['f'] as num?)?.toInt() ?? 0,
        name: '${j['n'] ?? ''}',
        size: (j['s'] as num?)?.toInt() ?? 0,
        type: (j['t'] as num?)?.toInt() ?? 0,
        etag: '${j['e'] ?? ''}',
        s3keyFlag: '${j['k'] ?? ''}',
      );
    } catch (_) {
      return null;
    }
  }
}

/// One page of a list/share response.
class Pan123Page {
  const Pan123Page({required this.entries, required this.next, this.total = 0});

  final List<Pan123Entry> entries;

  /// data.Next verbatim; "-1" marks the last page.
  final String next;

  /// data.Total (personal drive only; 0 for share).
  final int total;

  /// OpenList stop rule: empty page or Next == "-1".
  bool get hasMore => entries.isNotEmpty && next != '-1' && next.isNotEmpty;
}

/// Parse a whole list/share response body (`{code,data:{...}}`).
Pan123Page pan123ParsePage(Map<dynamic, dynamic> body) {
  final data = body['data'];
  if (data is! Map) return const Pan123Page(entries: [], next: '-1');
  final list = data['InfoList'];
  return Pan123Page(
    entries: [
      if (list is List)
        for (final e in list)
          if (e is Map) Pan123Entry.fromJson(e),
    ],
    next: '${data['Next'] ?? '-1'}',
    total: data['Total'] is num ? (data['Total'] as num).toInt() : 0,
  );
}

/// GET /b/api/file/list/new query (OpenList drivers/123 getFiles).
/// Pagination: next stays "0", Page increments until !hasMore.
Map<String, String> pan123PersonalListQuery({
  required String parentFileId,
  required int page,
  String searchData = '',
}) => {
  'driveId': '0',
  'limit': '100',
  'next': '0',
  'orderBy': 'file_id',
  'orderDirection': 'desc',
  'parentFileId': parentFileId,
  'trashed': 'false',
  'SearchData': searchData,
  'Page': '$page',
  'OnlyLookAbnormalFile': '0',
  'event': 'homeListFile',
  'operateType': '4',
  'inDirectSpace': 'false',
};

/// GET /b/api/share/get query (OpenList drivers/123_share
/// getFiles). Note parentFileId lowercase-p and next "0" —
/// Page is the only moving part.
Map<String, String> pan123ShareListQuery({
  required String shareKey,
  required String sharePwd,
  required String parentFileId,
  required int page,
}) => {
  'limit': '100',
  'next': '0',
  'orderBy': 'file_id',
  'orderDirection': 'desc',
  'parentFileId': parentFileId,
  'Page': '$page',
  'shareKey': shareKey,
  'SharePwd': sharePwd,
};

/// POST /b/api/file/download_info body (personal drive).
Map<String, Object?> pan123DownloadInfoBody(Pan123Entry e) => {
  'driveId': 0,
  'etag': e.etag,
  'fileId': e.fileId,
  'fileName': e.name,
  's3keyFlag': e.s3keyFlag,
  'size': e.size,
  'type': e.type,
};

/// POST /b/api/share/download/info body. No driveId/fileName/
/// type here; SharePwd is capital-S/P (shareKey is not).
Map<String, Object?> pan123ShareDownloadInfoBody({
  required String shareKey,
  required String sharePwd,
  required Pan123Entry e,
}) => {
  'shareKey': shareKey,
  'SharePwd': sharePwd,
  'etag': e.etag,
  'fileId': e.fileId,
  's3keyFlag': e.s3keyFlag,
  'size': e.size,
};

/// Direct URL from a download_info response: personal drive
/// spells it data.DownloadUrl, share data.DownloadURL; either
/// may wrap the real URL base64 in a `params=` query value.
/// Returns '' when absent. (The caller still follows the
/// redirector hop to the CDN link.)
String pan123DirectUrl(Map<dynamic, dynamic> body) {
  final data = body['data'];
  if (data is! Map) return '';
  var url =
      '${data['DownloadUrl'] ?? data['DownloadURL'] ?? data['downloadUrl'] ?? ''}';
  final params = Uri.tryParse(url)?.queryParameters['params'] ?? '';
  if (params.isNotEmpty) {
    try {
      final decoded = utf8.decode(base64Decode(base64.normalize(params)));
      if (decoded.startsWith('http')) url = decoded;
    } catch (_) {}
  }
  return url;
}

// ------------------------------------------------------------ MyPan

/// MyPan （我的网盘， csp_MyPanGuard) 站点/分类识别规则建议。
///
/// 样本实证 (repo/research): 站点 api 含 `mypan` (Guard 后缀
/// 变体 csp_MyPanGuard), 站名「我的网盘」; 分类 tab 名为裸盘名
/// (123/光鸭/迅雷/天翼/移动, 用户截图), type_id 形态
/// `mine:<盘>` 仅 `mine:quark` 有公开实证 (修狗TV issue),
/// 其余盘的 mine: 后缀是同构推断。建议: type_id 优先 (tab 改名/
/// 装饰不影响), 名字兜底; 只劫持宿主能自解析的三盘, 其余
/// (夸克/UC/百度/115/光鸭/天翼) 继续走蜘蛛。
bool pan123IsMyPanSite({required String api, required String name}) =>
    api.toLowerCase().contains('mypan') ||
    (name.contains('我的') && name.contains('网盘'));

/// 'pan123' | 'xunlei' | 'mobile139' | null (null = delegate
/// to the spider). [typeId] is the spider category id,
/// [name] its tab label; either may be empty.
String? pan123MyPanHostDrive({String typeId = '', String name = ''}) {
  final tid = typeId.trim().toLowerCase();
  if (tid.startsWith('mine:')) {
    switch (tid.substring('mine:'.length)) {
      case '123':
      case 'pan123':
      case '123pan':
        return 'pan123';
      case 'xunlei':
      case 'thunder':
        return 'xunlei';
      case '139':
      case 'yd':
      case 'ydyun':
      case 'mobile':
      case 'mobile139':
        return 'mobile139';
      default:
        return null; // mine:quark etc. — spider keeps it
    }
  }
  final n = name.trim();
  if (n == '123' || n.contains('123云盘') || n.contains('123网盘')) {
    return 'pan123';
  }
  if (n.contains('迅雷')) return 'xunlei';
  if (n == '移动' ||
      n.contains('移动云盘') ||
      n.contains('移动网盘') ||
      n.contains('139') ||
      n.contains('和彩云')) {
    return 'mobile139';
  }
  return null;
}

// ------------------------------------------------------------ OAuth

/// 123 OAuth2 third-party-mount token channel (v0.28.63,
/// frontier report): SmartStrm/v123pan prove an OAuth2 channel
/// exists beside the web sign-in, but their embedded client
/// credentials must never be copied — a real authorization
/// redirect needs the user's own client. What the host can do
/// today is accept the resulting tokens: a pasted JSON object
/// (`access_token`/`accessToken`, optional `refresh_token`)
/// or a bare access token is recognized here and stored by
/// Pan123Driver, which then uses it as the Bearer credential
/// on the same signed API. Returns null when [credential] is
/// an account name (phone/email) for the password flow.
({String accessToken, String refreshToken})? pan123OAuthTokens(
  String credential,
) {
  final text = credential.trim();
  if (text.isEmpty) return null;
  if (text.startsWith('{')) {
    try {
      final j = jsonDecode(text);
      if (j is Map) {
        final access =
            '${j['access_token'] ?? j['accessToken'] ?? j['token'] ?? ''}'
                .trim();
        if (access.isEmpty) return null;
        return (
          accessToken: access,
          refreshToken:
              '${j['refresh_token'] ?? j['refreshToken'] ?? ''}'.trim(),
        );
      }
    } catch (_) {}
    return null;
  }
  // Bare token: long, no @, no spaces (phone/email/password
  // account names never look like this).
  if (text.length >= 32 &&
      !text.contains('@') &&
      !text.contains(RegExp(r'\s'))) {
    return (accessToken: text, refreshToken: '');
  }
  return null;
}
