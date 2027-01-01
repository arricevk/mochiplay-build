import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import '../services/perf_profile.dart';
import '../theme.dart';
import '../webdav.dart';
import '../widgets/entry_card.dart';
import '../widgets/glass.dart';
import '../widgets/mochi_mascot.dart';

/// WebDAV / OpenList server list + add-server form.
/// Other cloud drives are extension placeholders only.
class WebDavPage extends StatelessWidget {
  const WebDavPage({super.key});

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
                      '网盘挂载',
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
                  '支持 WebDAV 与 OpenList（走其 WebDAV 端点）。'
                  '账号密码只保存在本机。',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurface
                        .withValues(alpha: 0.82),
                    height: 1.45,
                  ),
                ),
              ),
              for (final server in state.webDavServers) ...[
                GlassCard(
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => WebDavBrowsePage(
                        server: server,
                        url: server.url,
                        title: server.name,
                      ),
                    ),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(16),
                          gradient: const LinearGradient(
                            colors: [MochiColors.sky, MochiColors.mint],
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
                            Text(
                              server.name,
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                                fontSize: 16,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              server.url,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: Theme.of(context).colorScheme.onSurface
                                    .withValues(alpha: 0.82),
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.delete_outline_rounded),
                        onPressed: () => state.removeWebDavServer(server),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
              ],
              MochiButton(
                label: '添加 WebDAV / OpenList 服务器',
                icon: Icons.add_rounded,
                expand: true,
                onPressed: () => _showAddDialog(context),
              ),
              const SizedBox(height: 28),
              const Text(
                '更多网盘（扩展位）',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 12),
              for (final name in ['阿里云盘', '百度网盘', '夸克网盘', '115 网盘', 'OneDrive'])
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Opacity(
                    opacity: 0.55,
                    child: GlassCard(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 14,
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.cloud_off_rounded),
                          const SizedBox(width: 12),
                          Expanded(child: Text(name)),
                          const Text(
                            '即将支持',
                            style: TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showAddDialog(BuildContext context) async {
    final state = context.read<AppState>();
    final nameCtrl = TextEditingController();
    final urlCtrl = TextEditingController();
    final userCtrl = TextEditingController();
    final passCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        title: const Text(
          '添加 WebDAV 服务器',
          style: TextStyle(fontWeight: FontWeight.w800),
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(labelText: '名称（可选）'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: urlCtrl,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: '服务器地址',
                  hintText: 'https://example.com/dav/',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: userCtrl,
                decoration: const InputDecoration(labelText: '用户名'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: passCtrl,
                obscureText: true,
                decoration: const InputDecoration(labelText: '密码'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('添加'),
          ),
        ],
      ),
    );
    // Capture text, then dispose after the exit animation (v0.10:
    // synchronous dispose crashed the still-animating dialog).
    final name = nameCtrl.text.trim();
    var url = urlCtrl.text.trim();
    final username = userCtrl.text.trim();
    final password = passCtrl.text;
    disposeDialogController(nameCtrl);
    disposeDialogController(urlCtrl);
    disposeDialogController(userCtrl);
    disposeDialogController(passCtrl);
    if (ok != true || !context.mounted) return;
    if (!url.startsWith('http')) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('请输入以 http 开头的服务器地址')));
      return;
    }
    if (!url.endsWith('/')) url = '$url/';
    await state.addWebDavServer(
      WebDavServer(
        id: 'dav-${DateTime.now().microsecondsSinceEpoch}',
        name: name.isEmpty ? Uri.parse(url).host : name,
        url: url,
        username: username,
        password: password,
      ),
    );
  }
}

class WebDavBrowsePage extends StatefulWidget {
  const WebDavBrowsePage({
    super.key,
    required this.server,
    required this.url,
    required this.title,
  });

  final WebDavServer server;
  final String url;
  final String title;

  @override
  State<WebDavBrowsePage> createState() => _WebDavBrowsePageState();
}

class _WebDavBrowsePageState extends State<WebDavBrowsePage> {
  late Future<List<WebDavEntry>> _future;
  List<WebDavEntry>? _searchResults;
  bool _searching = false;

  WebDavClient get _client => WebDavClient(
    widget.server,
    extraHeaders: context.read<AppState>().settings.networkHeaders,
  );

  @override
  void initState() {
    super.initState();
    _future = _client.list(widget.url);
  }

  Future<void> _search(String query) async {
    if (query.trim().isEmpty) {
      setState(() => _searchResults = null);
      return;
    }
    setState(() => _searching = true);
    try {
      final results = await _client.search(query);
      if (mounted) setState(() => _searchResults = results);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('搜索失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  Future<void> _play(WebDavEntry entry, List<WebDavEntry> siblings) async {
    final state = context.read<AppState>();
    final subtitle = WebDavClient.matchSubtitle(entry, siblings);
    final media = MediaEntry(
      id: 'webdav|${entry.href}',
      title: entry.baseName,
      url: entry.href,
      group: widget.server.name,
      description: entry.name,
      headers: {...widget.server.authHeaders, ...state.settings.networkHeaders},
      episodes: [Episode(name: '播放', url: entry.href)],
    );
    await openPlayer(
      context,
      media,
      externalSubtitleUrl: subtitle?.href,
      externalSubtitleHeaders: widget.server.authHeaders,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: MochiBackground(
        child: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 10, 16, 6),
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
              if (widget.url == widget.server.url)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                  child: TextField(
                    textInputAction: TextInputAction.search,
                    onSubmitted: _search,
                    decoration: InputDecoration(
                      hintText: '在整个网盘里搜索文件…',
                      prefixIcon: const Icon(Icons.search_rounded),
                      suffixIcon: _searching
                          ? const Padding(
                              padding: EdgeInsets.all(12),
                              child: SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                            )
                          : null,
                    ),
                  ),
                ),
              Expanded(
                child: _searchResults != null
                    ? _entryList(_searchResults!, _searchResults!)
                    : FutureBuilder<List<WebDavEntry>>(
                        future: _future,
                        builder: (context, snapshot) {
                          if (snapshot.connectionState ==
                              ConnectionState.waiting) {
                            return const Center(
                              child: CircularProgressIndicator(
                                color: MochiColors.coral,
                              ),
                            );
                          }
                          if (snapshot.hasError) {
                            return MochiEmpty(
                              message: '读取目录失败\n${snapshot.error}',
                              action: MochiButton(
                                label: '重试',
                                icon: Icons.refresh_rounded,
                                onPressed: () => setState(
                                  () => _future = _client.list(widget.url),
                                ),
                              ),
                            );
                          }
                          final entries = snapshot.data ?? const [];
                          if (entries.isEmpty) {
                            return const MochiEmpty(message: '这个目录是空的');
                          }
                          return _entryList(entries, entries);
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _entryList(List<WebDavEntry> entries, List<WebDavEntry> siblings) {
    return ListView.separated(
      scrollCacheExtent: ScrollCacheExtent.pixels(
        PerfProfileService.instance.current.listCacheExtent,
      ),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
      itemCount: entries.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, i) {
        final e = entries[i];
        return GlassCard(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          radius: 20,
          onTap: () async {
            if (e.isDirectory) {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => WebDavBrowsePage(
                    server: widget.server,
                    url: e.href,
                    title: e.name,
                  ),
                ),
              );
            } else if (e.isVideo) {
              await _play(e, siblings);
            } else {
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(SnackBar(content: Text('「${e.name}」不是可播放的视频文件')));
            }
          },
          child: Row(
            children: [
              Icon(
                e.isDirectory
                    ? Icons.folder_rounded
                    : e.isVideo
                    ? Icons.movie_rounded
                    : e.isSubtitle
                    ? Icons.subtitles_rounded
                    : Icons.insert_drive_file_rounded,
                color: e.isDirectory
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
                      e.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    if (e.sizeLabel.isNotEmpty)
                      Text(
                        e.sizeLabel,
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.onSurface
                              .withValues(alpha: 0.82),
                        ),
                      ),
                  ],
                ),
              ),
              if (e.isVideo)
                const Icon(
                  Icons.play_circle_filled_rounded,
                  color: MochiColors.coral,
                  size: 30,
                ),
              if (e.isDirectory) const Icon(Icons.chevron_right_rounded),
            ],
          ),
        );
      },
    );
  }
}
