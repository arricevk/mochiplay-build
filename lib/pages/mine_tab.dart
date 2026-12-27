import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../services/app_info.dart';
import '../widgets/entry_card.dart';
import '../widgets/glass.dart';
import '../widgets/mochi_mascot.dart';
import 'cloud_page.dart';
import 'downloads_page.dart';
import 'settings_page.dart';
import 'webdav_page.dart';

class MineTab extends StatelessWidget {
  const MineTab({super.key});

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 110),
      children: [
        GlassCard(
          child: Row(
            children: [
              const MochiMascot(size: 72),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'MochiPlay',
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${state.sources.length} 个订阅源 · '
                      '${state.allEntries.length} 条内容 · '
                      '${state.favorites.length} 个收藏',
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.onSurface
                            .withValues(alpha: 0.82),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        GlassCard(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          child: Column(
            children: [
              // 内容过滤开关只在设置页（v0.8 从显眼位置移除）。
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.cloud_rounded),
                title: const Text(
                  '网盘挂载',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                subtitle: Text(
                  'WebDAV / OpenList · 已添加 ${state.webDavServers.length} 台',
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(
                  context,
                ).push(MaterialPageRoute(builder: (_) => const WebDavPage())),
              ),
              const Divider(height: 1),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.cloud_circle_rounded),
                title: const Text(
                  '国内网盘',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                subtitle: Text(
                  '阿里/夸克/115/天翼/百度/123/移动 · 已登录 ${state.cloudAccounts.length} 个',
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(
                  context,
                ).push(MaterialPageRoute(builder: (_) => const CloudPage())),
              ),
              const Divider(height: 1),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.download_rounded),
                title: const Text(
                  '下载',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                subtitle: const Text('离线缓存 · 下载后断网可看'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const DownloadsPage()),
                ),
              ),
              const Divider(height: 1),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.settings_rounded),
                title: const Text(
                  '设置',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                subtitle: const Text('外观 / 过滤 / 网络 / 播放 / 备份'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(
                  context,
                ).push(MaterialPageRoute(builder: (_) => const SettingsPage())),
              ),
            ],
          ),
        ),
        const SizedBox(height: 24),
        const Text(
          '我的收藏',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 12),
        if (state.favorites.isEmpty)
          const GlassCard(child: Text('还没有收藏，点任意内容上的爱心就能收藏'))
        else
          for (final fav in state.favorites) ...[
            Row(
              children: [
                Expanded(child: ChannelTile(entry: fav)),
                IconButton(
                  icon: const Icon(Icons.delete_outline_rounded),
                  tooltip: '取消收藏',
                  onPressed: () => state.toggleFavorite(fav),
                ),
              ],
            ),
            const SizedBox(height: 10),
          ],
        const SizedBox(height: 14),
        Row(
          children: [
            const Expanded(
              child: Text(
                '观看历史（最多 10 条）',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
              ),
            ),
            if (state.history.isNotEmpty)
              TextButton(
                onPressed: state.clearHistory,
                child: const Text('清空'),
              ),
          ],
        ),
        const SizedBox(height: 12),
        if (state.history.isEmpty)
          const GlassCard(child: Text('还没有观看记录'))
        else
          for (final h in state.history) ...[
            Row(
              children: [
                Expanded(
                  child: ChannelTile(
              entry: h.entry,
              subtitle:
                  '${h.episodeName} · ${h.watchedAt.month}/${h.watchedAt.day} '
                  '${h.watchedAt.hour.toString().padLeft(2, '0')}:'
                  '${h.watchedAt.minute.toString().padLeft(2, '0')}'
                  '${h.positionMs > 5000 ? ' · 看到 ${(h.positionMs / 60000).floor()} 分钟，点击续播' : ''}',
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline_rounded),
                  tooltip: '删除这条历史',
                  onPressed: () => state.removeHistory(h),
                ),
              ],
            ),
            const SizedBox(height: 10),
          ],
        const SizedBox(height: 20),
        GlassCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '关于 MochiPlay',
                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16),
              ),
              const SizedBox(height: 8),
              FutureBuilder<String>(
                future: AppInfo.version(),
                builder: (_, snap) => Text(
                  '版本 v${snap.data ?? AppInfo.fallbackVersion}',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                '开源播放器（MIT 协议）。播放内核基于 libmpv，'
                '支持 HLS / DASH / MP4 / MKV 等格式。'
                '应用不内置任何影视或直播源，所有内容均来自你自己添加的订阅源与公开网页。',
                style: TextStyle(height: 1.55),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
