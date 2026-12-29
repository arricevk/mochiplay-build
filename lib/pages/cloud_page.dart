import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import '../services/cloud_drives.dart';
import '../services/cloud_sms.dart';
import '../services/perf_profile.dart';
import '../theme.dart';
import '../widgets/glass.dart';
import '../widgets/mochi_mascot.dart';
import 'cloud_login_page.dart';
import 'pan_self_check_page.dart';
import 'player_page.dart';

/// Domestic cloud drives (+ 哔哩哔哩): credential login +
/// browse/search/stream. Account rows follow the mainstream
/// player layout: name + login status dot (green/grey), with
/// 退出 / 手动 Cookie entries when logged in and 登录 / 粘贴 Cookie
/// entries when not.
///
/// 一号盘 / 盘链 / 挂载直链 / 蜗牛4K are spider-source account slots
/// (v0.23): paste-Cookie only, labelled as such, never browsable.
/// Their Cookie is injected only into matching spider-source
/// requests (see SpiderSlotCredentials).
class CloudPage extends StatelessWidget {
  const CloudPage({super.key});

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    return Scaffold(
      body: MochiBackground(
        child: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 40),
            children: [
              Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.arrow_back_rounded),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                  const Expanded(
                    child: Text(
                      '网盘账户',
                      style: TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 16),
                child: Text(
                  '点「登录」直达各家官网登录页（不经首页绕路），在官方页面完成'
                  '短信/扫码登录后自动返回，不用再自己去找 Cookie；'
                  '也可点「粘贴 Cookie」手动填。哔哩哔哩不是网盘，登录后看收藏/历史/搜索视频。'
                  '一号盘/盘链/挂载直链/蜗牛4K 是蜘蛛源取流账户槽位：不能浏览文件，'
                  '粘贴 Cookie 保存后只在名称匹配的蜘蛛源取流时自动带上。'
                  '凭据经本机系统加密后保存，仅用于蜘蛛源取流（网盘凭据用于各自网盘）；'
                  '导出配置默认不包含。',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurface
                        .withValues(alpha: 0.82),
                    height: 1.45,
                  ),
                ),
              ),
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                leading: const Icon(Icons.fact_check_rounded),
                title: const Text('网盘凭据自检'),
                subtitle: const Text('登录了站点仍报未配置 Cookie 时点这里，截图即可定位'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const PanSelfCheckPage()),
                ),
              ),
              for (final kind in CloudKind.values) ...[
                Builder(
                  builder: (context) {
                    final account = state.cloudAccounts
                        .where((a) => a.kind == kind)
                        .firstOrNull;
                    return GlassCard(
                      onTap: () {
                        if (kind.isSpiderSlot) {
                          // Slots are not browsable; tapping opens
                          // the paste/save page.
                          _login(context, kind, paste: true);
                        } else if (account == null) {
                          _login(context, kind);
                        } else {
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => CloudBrowsePage(
                                account: account,
                                parentId: CloudDriver.of(account).rootId,
                                title: account.title,
                              ),
                            ),
                          );
                        }
                      },
                      child: Row(
                        children: [
                          Container(
                            width: 48,
                            height: 48,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(16),
                              gradient: const LinearGradient(
                                colors: [MochiColors.coral, Color(0xFF7A0C12)],
                              ),
                            ),
                            child: const Icon(
                              Icons.cloud_rounded,
                              color: Colors.white,
                            ),
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        kind.label,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w800,
                                          fontSize: 16,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    // Login status dot: green when an
                                    // account is saved, grey otherwise.
                                    Container(
                                      key: ValueKey(
                                        'cloud-status-${kind.name}',
                                      ),
                                      width: 9,
                                      height: 9,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: account != null
                                            ? const Color(0xFF2ECC71)
                                            : const Color(0xFF9E9E9E),
                                      ),
                                    ),
                                  ],
                                ),
                                Text(
                                  kind.isSpiderSlot
                                      ? (account == null
                                            ? '蜘蛛源取流账户槽位 · 未保存'
                                            : '蜘蛛源取流账户槽位 · 已保存 Cookie')
                                      : account == null
                                      ? '未登录'
                                      : '已登录${account.displayName.isEmpty ? '' : ' · ${account.displayName}'}',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurface
                                        .withValues(alpha: 0.82),
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 4,
                                  children: kind.isSpiderSlot
                                      ? [
                                          OutlinedButton(
                                            onPressed: () => _login(
                                              context,
                                              kind,
                                              paste: true,
                                            ),
                                            child: Text(
                                              account == null
                                                  ? '粘贴 Cookie'
                                                  : '更换 Cookie',
                                            ),
                                          ),
                                          if (account != null)
                                            OutlinedButton(
                                              onPressed: () => state
                                                  .removeCloudAccount(account),
                                              child: const Text('清除'),
                                            ),
                                        ]
                                      : account == null
                                      ? [
                                          FilledButton.tonal(
                                            onPressed: () =>
                                                _login(context, kind),
                                            child: const Text('官网登录'),
                                          ),
                                          OutlinedButton(
                                            onPressed: () => _login(
                                              context,
                                              kind,
                                              paste: true,
                                            ),
                                            child: const Text('粘贴 Cookie'),
                                          ),
                                        ]
                                      : [
                                          // 失效/换号时一键回官网重登
                                          // (v0.28): previously the only
                                          // entries were 手动 Cookie/退出，
                                          // so an expired session had no
                                          // official-page route back.
                                          FilledButton.tonal(
                                            onPressed: () =>
                                                _login(context, kind),
                                            child: const Text('官网重新登录'),
                                          ),
                                          OutlinedButton(
                                            onPressed: () => _login(
                                              context,
                                              kind,
                                              paste: true,
                                            ),
                                            child: const Text('手动 Cookie'),
                                          ),
                                          OutlinedButton(
                                            onPressed: () => state
                                                .removeCloudAccount(account),
                                            child: const Text('退出'),
                                          ),
                                        ],
                                ),
                              ],
                            ),
                          ),
                          if (account != null && !kind.isSpiderSlot)
                            const Icon(Icons.chevron_right_rounded),
                        ],
                      ),
                    );
                  },
                ),
                const SizedBox(height: 12),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _login(
    BuildContext context,
    CloudKind kind, {
    bool paste = false,
  }) async {
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => CloudLoginPage(kind: kind, initialPasteOpen: paste),
      ),
    );
  }
}

class CloudBrowsePage extends StatefulWidget {
  const CloudBrowsePage({
    super.key,
    required this.account,
    required this.parentId,
    required this.title,
  });

  final CloudAccount account;
  final String parentId;
  final String title;

  @override
  State<CloudBrowsePage> createState() => _CloudBrowsePageState();
}

class _CloudBrowsePageState extends State<CloudBrowsePage> {
  // Non-final: 官网重新登录 swaps in a driver with the fresh
  // credential without leaving the browse page (v0.28).
  late CloudDriver _driver = CloudDriver.of(widget.account);
  late Future<List<CloudFile>> _future = _driver.list(widget.parentId);
  final _searchCtrl = TextEditingController();
  bool _searching = false;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _play(CloudFile file, List<CloudFile> siblings) async {
    try {
      final stream = await _driver.streamUrl(file);
      // Persist refreshed tokens (e.g. Aliyun rotation).
      if (mounted) {
        await context.read<AppState>().saveCloudAccount(_driver.account);
      }
      // Same-name subtitle in this folder, if any.
      final base = file.name.replaceAll(RegExp(r'\.[^.]+$'), '');
      CloudFile? sub;
      for (final s in siblings) {
        if (s.isSubtitle &&
            s.name.replaceAll(RegExp(r'\.[^.]+$'), '').startsWith(base)) {
          sub = s;
          break;
        }
      }
      String? subUrl;
      Map<String, String> subHeaders = const {};
      if (sub != null) {
        try {
          final ss = await _driver.streamUrl(sub);
          subUrl = ss.url;
          subHeaders = ss.headers;
        } catch (_) {}
      }
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => PlayerPage(
            entry: MediaEntry(
              id: 'cloud-${widget.account.kind.name}-${file.id}',
              title: file.name,
              url: stream.url,
              group: widget.account.title,
              headers: stream.headers,
            ),
            externalSubtitleUrl: subUrl,
            externalSubtitleHeaders: subHeaders,
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('播放失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: MochiBackground(
        child: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 10, 16, 4),
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_back_rounded),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                    Expanded(
                      child: Text(
                        widget.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                child: TextField(
                  controller: _searchCtrl,
                  decoration: InputDecoration(
                    hintText: widget.account.kind == CloudKind.bilibili
                        ? '搜索视频（或粘贴 BV 号）…'
                        : '搜索文件…',
                    prefixIcon: const Icon(Icons.search_rounded),
                    suffixIcon: _searching
                        ? IconButton(
                            icon: const Icon(Icons.close_rounded),
                            onPressed: () => setState(() {
                              _searching = false;
                              _searchCtrl.clear();
                              _future = _driver.list(widget.parentId);
                            }),
                          )
                        : null,
                  ),
                  onSubmitted: (v) {
                    if (v.trim().isEmpty) return;
                    setState(() {
                      _searching = true;
                      _future = _driver.search(v.trim());
                    });
                  },
                ),
              ),
              Expanded(
                child: FutureBuilder<List<CloudFile>>(
                  future: _future,
                  builder: (context, snapshot) {
                    if (snapshot.connectionState == ConnectionState.waiting) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    if (snapshot.hasError) {
                      final expired = cloudErrorLooksLikeExpiredLogin(
                        snapshot.error!,
                      );
                      return MochiEmpty(
                        message: expired
                            ? '登录可能已失效\n${snapshot.error}'
                            : '读取失败\n${snapshot.error}',
                        action: Wrap(
                          spacing: 10,
                          alignment: WrapAlignment.center,
                          children: [
                            MochiButton(
                              label: '重试',
                              icon: Icons.refresh_rounded,
                              onPressed: () => setState(
                                () => _future = _driver.list(widget.parentId),
                              ),
                            ),
                            if (expired)
                              MochiButton(
                                label: '官网重新登录',
                                icon: Icons.open_in_browser_rounded,
                                onPressed: () async {
                                  final appState = context.read<AppState>();
                                  final ok = await Navigator.of(context)
                                      .push<bool>(
                                        MaterialPageRoute(
                                          builder: (_) => CloudLoginPage(
                                            kind: widget.account.kind,
                                          ),
                                        ),
                                      );
                                  if (ok == true && mounted) {
                                    // Fresh credential saved; reload
                                    // with the updated account.
                                    final fresh = appState.cloudAccounts
                                        .where(
                                          (a) => a.kind == widget.account.kind,
                                        )
                                        .firstOrNull;
                                    setState(() {
                                      if (fresh != null) {
                                        _driver = CloudDriver.of(fresh);
                                      }
                                      _future = _driver.list(widget.parentId);
                                    });
                                  }
                                },
                              ),
                          ],
                        ),
                      );
                    }
                    final files = snapshot.data ?? const <CloudFile>[];
                    if (files.isEmpty) {
                      return const MochiEmpty(message: '这个目录是空的');
                    }
                    return ListView.separated(
                      // Tier cacheExtent (was 250 default): drive
                      // folders can hold thousands of files.
                      scrollCacheExtent: ScrollCacheExtent.pixels(
                        PerfProfileService.instance.current.listCacheExtent,
                      ),
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
                      itemCount: files.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 10),
                      itemBuilder: (context, i) {
                        final f = files[i];
                        // 哔哩哔哩 entries are videos without a file
                        // extension; every non-folder entry plays.
                        final playable =
                            f.isVideo ||
                            (widget.account.kind == CloudKind.bilibili &&
                                !f.isDirectory);
                        return GlassCard(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          radius: 20,
                          onTap: () {
                            if (f.isDirectory) {
                              Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => CloudBrowsePage(
                                    account: _driver.account,
                                    parentId: f.id,
                                    title: f.name,
                                  ),
                                ),
                              );
                            } else if (playable) {
                              _play(f, files);
                            } else {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text('「${f.name}」不是可播放的视频文件'),
                                ),
                              );
                            }
                          },
                          child: Row(
                            children: [
                              Icon(
                                f.isDirectory
                                    ? Icons.folder_rounded
                                    : playable
                                    ? Icons.movie_rounded
                                    : f.isSubtitle
                                    ? Icons.subtitles_rounded
                                    : Icons.insert_drive_file_rounded,
                                color: f.isDirectory
                                    ? const Color(0xFFFFC24B)
                                    : MochiColors.coral,
                                size: 30,
                              ),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      f.name,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                    if (f.sizeLabel.isNotEmpty)
                                      Text(
                                        f.sizeLabel,
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: Theme.of(context)
                                              .colorScheme
                                              .onSurface
                                              .withValues(alpha: 0.82),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              if (playable)
                                const Icon(
                                  Icons.play_circle_filled_rounded,
                                  color: MochiColors.coral,
                                  size: 30,
                                ),
                              if (f.isDirectory)
                                const Icon(Icons.chevron_right_rounded),
                            ],
                          ),
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
