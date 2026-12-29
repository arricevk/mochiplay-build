/// Host self-parse for the MyPan （我的网盘） spider site (v0.28.30).
///
/// The Wex MyPan spider reads 123/迅雷/移动 credentials from its own
/// closed prefs format; host-synced shapes never satisfied it
/// (v0.28.27–29 screenshots: 123账号密码未配置 / 迅雷登录已失效 /
/// 移动请配置中心登录）, and no other aggregator solves that sync —
/// they make the user log in inside the spider's 配置中心. The user
/// chose host self-parse instead: for those three lines this
/// client bypasses the spider entirely and reads the personal
/// drive + direct links through the host drivers
/// (cloud_drives.dart, interface facts aligned with OpenList
/// drivers, AGPL — re-implemented, see THIRD-PARTY-NOTICES.md).
/// Other MyPan lines （夸克/UC/百度/115/光鸭/天翼…) keep delegating
/// to the spider, which already works for bare-cookie drives.
library;

import '../models.dart';
import 'cloud_drives.dart';
import 'maccms.dart';

/// Drives served host-side inside MyPan.
const hostPanKinds = [CloudKind.pan123, CloudKind.xunlei, CloudKind.mobile139];

/// Category tab names the MyPan spider ships, mapped to the drive
/// the host serves instead. Names are matched loosely (the spider
/// decorates tabs; screenshots show plain 123/光鸭/迅雷/天翼/移动）.
CloudKind? hostPanKindForCategoryName(String name) {
  final n = name.trim();
  if (n == '123' || n.contains('123云盘') || n.contains('123网盘')) {
    return CloudKind.pan123;
  }
  if (n.contains('迅雷')) return CloudKind.xunlei;
  if (n == '移动' || n.contains('移动云盘') || n.contains('移动网盘')) {
    return CloudKind.mobile139;
  }
  return null;
}

/// True for the 我的网盘 spider site (csp_MyPanGuard family).
bool isMyPanSite(VodSite site) {
  final api = site.api.toLowerCase();
  if (api.contains('mypan')) return true;
  final name = site.name;
  return name.contains('我的') && name.contains('网盘');
}

String hostPanCategoryId(CloudKind kind) => 'hostpan:${kind.name}';

CloudKind? hostPanKindForCategoryId(String? id) {
  if (id == null || !id.startsWith('hostpan:')) return null;
  final name = id.substring('hostpan:'.length);
  for (final k in hostPanKinds) {
    if (k.name == name) return k;
  }
  return null;
}

/// Episode url for a host personal-drive file:
/// `hostpan://<kind>/<fileId>?name=…&size=…&pick=…`
String hostPanEpisodeUrl(CloudKind kind, CloudFile file) => Uri(
  scheme: 'hostpan',
  host: kind.name,
  pathSegments: [file.id],
  queryParameters: {
    'name': file.name,
    if (file.size > 0) 'size': '${file.size}',
    if (file.pickCode.isNotEmpty) 'pick': file.pickCode,
    if (file.path.isNotEmpty) 'path': file.path,
  },
).toString();

({CloudKind kind, CloudFile file})? parseHostPanEpisodeUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.scheme != 'hostpan') return null;
  CloudKind? kind;
  for (final k in hostPanKinds) {
    if (k.name == uri.host) kind = k;
  }
  if (kind == null || uri.pathSegments.isEmpty) return null;
  return (
    kind: kind,
    file: CloudFile(
      id: uri.pathSegments.first,
      name: uri.queryParameters['name'] ?? '播放',
      isDirectory: false,
      size: int.tryParse(uri.queryParameters['size'] ?? '') ?? 0,
      pickCode: uri.queryParameters['pick'] ?? '',
      path: uri.queryParameters['path'] ?? '',
    ),
  );
}

class MyPanHostClient extends SiteClient {
  MyPanHostClient(
    this.site,
    this.inner, {
    required this.accounts,
    this.onAccountUpdated,
  });

  final VodSite site;
  final SiteClient inner;

  /// Live view of stored cloud accounts (AppState.cloudAccounts).
  final List<CloudAccount> Function() accounts;

  /// Persist a credential rotated during host calls (123 re-login
  /// token, 迅雷 refresh rotation, 139 authorization refresh).
  final Future<void> Function(CloudAccount account)? onAccountUpdated;

  CloudAccount _accountFor(CloudKind kind) {
    for (final a in accounts()) {
      if (a.kind == kind) return a;
    }
    throw Exception('还没有登录${kind.label}：请到网盘页登录${kind.label}后重试（登录一次即可，宿主直读）');
  }

  Future<void> _persist(CloudDriver driver, CloudAccount before) async {
    final after = driver.account;
    if (after.credential == before.credential &&
        after.displayName == before.displayName &&
        after.extra.toString() == before.extra.toString()) {
      return;
    }
    if (after.credential.isEmpty && before.credential.isNotEmpty) return;
    await onAccountUpdated?.call(after);
  }

  @override
  Future<List<MacCmsCategory>> categories() async {
    List<MacCmsCategory> innerCats = const [];
    try {
      innerCats = await inner.categories().timeout(const Duration(seconds: 8));
    } catch (_) {
      // Spider category load failed/slow: host lines still work.
    }
    if (innerCats.isEmpty) {
      return [
        for (final k in hostPanKinds)
          MacCmsCategory(hostPanCategoryId(k), _tabName(k)),
      ];
    }
    final seen = <CloudKind>{};
    final out = <MacCmsCategory>[];
    for (final c in innerCats) {
      // type_id `mine:<drive>` first (tab renames/decoration do
      // not affect it), tab name as fallback.
      final kind =
          hostPanKindForCategoryId('hostpan:${_mineDrive(c.id) ?? ''}') ??
          hostPanKindForCategoryName(c.name);
      if (kind == null) {
        out.add(c);
      } else if (seen.add(kind)) {
        out.add(MacCmsCategory(hostPanCategoryId(kind), c.name));
      }
    }
    // Spider tabs missing a host drive (config drift): append it so
    // the line is reachable regardless.
    for (final k in hostPanKinds) {
      if (!seen.contains(k)) {
        out.add(MacCmsCategory(hostPanCategoryId(k), _tabName(k)));
      }
    }
    return out;
  }

  String? _mineDrive(String typeId) {
    final tid = typeId.trim().toLowerCase();
    if (!tid.startsWith('mine:')) return null;
    return switch (tid.substring('mine:'.length)) {
      '123' || 'pan123' || '123pan' => 'pan123',
      'xunlei' || 'thunder' => 'xunlei',
      '139' || 'yd' || 'ydyun' || 'mobile' || 'mobile139' => 'mobile139',
      _ => null,
    };
  }

  String _tabName(CloudKind kind) => switch (kind) {
    CloudKind.pan123 => '123',
    CloudKind.xunlei => '迅雷',
    CloudKind.mobile139 => '移动',
    _ => kind.label,
  };

  MediaEntry _entryFor(CloudKind kind, CloudFile file) {
    final isDir = file.isDirectory;
    return MediaEntry(
      id: 'hostpan:${kind.name}:${file.id}',
      title: file.name,
      url: isDir ? '' : hostPanEpisodeUrl(kind, file),
      group: _tabName(kind),
      remarks: isDir
          ? '文件夹'
          : [if (file.sizeLabel.isNotEmpty) file.sizeLabel].join(' · '),
      siteName: site.name,
      remoteId: 'hostpan:${kind.name}:${file.id}',
      siteKey: site.key,
      episodes: isDir
          ? const []
          : [
              Episode(
                name: file.name,
                url: hostPanEpisodeUrl(kind, file),
                flag: _tabName(kind),
                needsResolve: true,
              ),
            ],
    );
  }

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) async {
    final kind = hostPanKindForCategoryId(typeId);
    if (kind == null) return inner.list(typeId: typeId, page: page);
    if (page > 1) {
      return MacCmsPage(items: const [], page: page, pageCount: page);
    }
    final account = _accountFor(kind);
    final driver = CloudDriver.of(account);
    try {
      final files = await driver.list(driver.rootId);
      // Folders first, then videos, then the rest — a drive root
      // mixes all three; playable-first keeps the grid useful.
      final sorted = [...files]
        ..sort((a, b) {
          int rank(CloudFile f) => f.isDirectory ? 0 : (f.isVideo ? 1 : 2);
          final r = rank(a).compareTo(rank(b));
          return r != 0 ? r : a.name.compareTo(b.name);
        });
      return MacCmsPage(
        items: [for (final f in sorted) _entryFor(kind, f)],
        page: 1,
        pageCount: 1,
      );
    } finally {
      await _persist(driver, account);
    }
  }

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) =>
      inner.search(keyword, page: page);

  /// Detail for a host entry: a video file is its own episode; a
  /// folder expands (bounded BFS) to the video files inside it as
  /// episodes, so tapping a folder in 我的网盘 plays its contents
  /// without spider category navigation.
  @override
  Future<MediaEntry> detail(MediaEntry entry) async {
    final parsed = _parseRemoteId(entry.remoteId);
    if (parsed == null) return inner.detail(entry);
    final (kind, fileId) = parsed;
    if (entry.episodes.isNotEmpty) return entry;
    final account = _accountFor(kind);
    final driver = CloudDriver.of(account);
    try {
      final episodes = <Episode>[];
      var queue = <String>[fileId];
      var visited = 0;
      while (queue.isNotEmpty && visited < 20 && episodes.length < 200) {
        final dirId = queue.removeAt(0);
        visited++;
        final files = await driver.list(dirId);
        for (final f in files) {
          if (f.isDirectory) {
            queue.add(f.id);
          } else if (f.isVideo) {
            episodes.add(
              Episode(
                name: f.name,
                url: hostPanEpisodeUrl(kind, f),
                flag: _tabName(kind),
                needsResolve: true,
              ),
            );
          }
        }
      }
      if (episodes.isEmpty) {
        throw Exception('${kind.label}文件夹「${entry.title}」里没有可播放的视频文件');
      }
      return entry.copyWith(episodes: episodes, url: episodes.first.url);
    } finally {
      await _persist(driver, account);
    }
  }

  (CloudKind, String)? _parseRemoteId(String remoteId) {
    final parts = remoteId.split(':');
    if (parts.length < 3 || parts.first != 'hostpan') return null;
    for (final k in hostPanKinds) {
      if (k.name == parts[1]) return (k, parts.sublist(2).join(':'));
    }
    return null;
  }

  @override
  Future<Episode> play(MediaEntry entry, Episode episode) async {
    final parsed = parseHostPanEpisodeUrl(episode.url);
    if (parsed == null) return inner.play(entry, episode);
    final account = _accountFor(parsed.kind);
    final driver = CloudDriver.of(account);
    try {
      final stream = await driver.streamUrl(parsed.file);
      return Episode(
        name: episode.name,
        url: stream.url,
        headers: {...episode.headers, ...stream.headers},
        flag: episode.flag,
      );
    } finally {
      await _persist(driver, account);
    }
  }
}
