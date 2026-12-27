import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../episode_lines.dart';
import '../models.dart';
import '../services/download_service.dart';
import '../services/quality.dart';
import '../theme.dart';
import '../widgets/glass.dart';
import 'player_page.dart';

/// 我的 → 下载： task list with progress/speed/ETA, pause/resume/
/// retry/delete, Wi-Fi-only switch, storage usage + cleanup, and
/// tap-to-play for completed tasks (offline, via the existing
/// PlayerPage with a local file entry).
class DownloadsPage extends StatefulWidget {
  const DownloadsPage({super.key});

  @override
  State<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends State<DownloadsPage> {
  final _service = DownloadService.instance;
  int? _storageBytes;

  @override
  void initState() {
    super.initState();
    _service.addListener(_onChanged);
    unawaited(_init());
  }

  Future<void> _init() async {
    await _service.ensureInitialized(state: context.read<AppState>());
    await _refreshStorage();
  }

  DateTime _lastStorageRefresh = DateTime.fromMillisecondsSinceEpoch(0);

  void _onChanged() {
    if (!mounted) return;
    setState(() {});
    // Recursive size walk is not free with thousands of segments;
    // progress ticks arrive every 500ms, refresh at most every 3s.
    final now = DateTime.now();
    if (now.difference(_lastStorageRefresh).inSeconds >= 3) {
      _lastStorageRefresh = now;
      unawaited(_refreshStorage());
    }
  }

  Future<void> _refreshStorage() async {
    final bytes = await _service.storageBytes();
    if (mounted && bytes != _storageBytes) {
      setState(() => _storageBytes = bytes);
    }
  }

  @override
  void dispose() {
    _service.removeListener(_onChanged);
    super.dispose();
  }

  Future<void> _confirmClear({required bool all}) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(all ? '清空全部下载？' : '清理已完成？'),
        content: Text(
          all ? '所有下载任务和本地文件都会被删除，无法恢复。' : '已完成的任务和本地文件会被删除，未完成的保留。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    if (all) {
      await _service.clearAll();
    } else {
      await _service.clearCompleted();
    }
    await _refreshStorage();
  }

  void _play(DownloadTask task) {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => PlayerPage(entry: task.offlineEntry())),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tasks = _service.tasks;
    return Scaffold(
      appBar: AppBar(
        title: const Text('下载', style: TextStyle(fontWeight: FontWeight.w900)),
        actions: [
          PopupMenuButton<String>(
            tooltip: '清理',
            onSelected: (v) => _confirmClear(all: v == 'all'),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'completed', child: Text('清理已完成')),
              PopupMenuItem(value: 'all', child: Text('清空全部')),
            ],
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 40),
        children: [
          GlassCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Column(
              children: [
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.wifi_rounded),
                  title: const Text(
                    '仅 Wi-Fi 下载',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                  subtitle: const Text('移动网络下任务会等待，不消耗流量'),
                  trailing: Switch(
                    value: _service.wifiOnly,
                    onChanged: (v) => _service.setWifiOnly(v),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.storage_rounded),
                  title: const Text(
                    '已占用存储',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                  subtitle: Text(
                    _storageBytes == null
                        ? '统计中…'
                        : '${formatBytes(_storageBytes!)} · 共 ${tasks.length} 个任务',
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          if (tasks.isEmpty)
            const GlassCard(
              child: Text(
                '还没有下载任务。在播放页「更多」里点「下载本集」，'
                '或在选集里长按批量下载，下载后可离线观看。',
                style: TextStyle(height: 1.55),
              ),
            )
          else
            for (final task in tasks) ...[
              _TaskTile(
                task: task,
                onPlay: task.isFinished ? () => _play(task) : null,
                onPause: () => _service.pause(task.id),
                onResume: () => _service.resume(task.id),
                onRetry: () => _service.retry(task.id),
                onDelete: () => _service.delete(task.id),
              ),
              const SizedBox(height: 10),
            ],
        ],
      ),
    );
  }
}

class _TaskTile extends StatelessWidget {
  const _TaskTile({
    required this.task,
    required this.onPlay,
    required this.onPause,
    required this.onResume,
    required this.onRetry,
    required this.onDelete,
  });

  final DownloadTask task;
  final VoidCallback? onPlay;
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onRetry;
  final VoidCallback onDelete;

  String get _subtitle {
    final parts = <String>[task.episodeName];
    if (task.actualHeight != null) {
      parts.add(qualityLabelForHeight(task.actualHeight));
    } else if (task.qualityName.isNotEmpty) {
      parts.add(task.qualityName);
    }
    switch (task.status) {
      case DownloadStatus.queued:
        parts.add(task.waitingWifi ? '等待 Wi-Fi' : '等待中');
      case DownloadStatus.resolving:
        parts.add('解析播放地址中…');
      case DownloadStatus.downloading:
        final pct = task.progress;
        if (pct != null) parts.add('${(pct * 100).toStringAsFixed(0)}%');
        if (task.kind == DownloadKind.hls && task.totalSegments > 0) {
          parts.add('分片 ${task.doneSegments}/${task.totalSegments}');
        }
        parts.add(formatBytes(task.downloadedBytes));
        final speed = formatSpeed(task.speedBps);
        if (speed.isNotEmpty) parts.add(speed);
        final eta = formatEta(task.eta);
        if (eta.isNotEmpty) parts.add('剩余$eta');
      case DownloadStatus.paused:
        parts.add('已暂停 · ${formatBytes(task.downloadedBytes)}');
      case DownloadStatus.failed:
        parts.add(task.error.isEmpty ? '下载失败' : task.error);
      case DownloadStatus.completed:
        parts.add('已完成 · ${formatBytes(task.downloadedBytes)} · 点按离线播放');
    }
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final progress = task.progress;
    return GlassCard(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
      onTap: onPlay,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      task.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      _subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: task.status == DownloadStatus.failed
                            ? MochiColors.coral
                            : Theme.of(context).colorScheme.onSurface
                                  .withValues(alpha: 0.75),
                      ),
                    ),
                  ],
                ),
              ),
              if (task.isFinished)
                IconButton(
                  icon: const Icon(Icons.play_circle_filled_rounded),
                  color: MochiColors.coral,
                  tooltip: '离线播放',
                  onPressed: onPlay,
                ),
              if (task.isActive || task.status == DownloadStatus.queued)
                IconButton(
                  icon: const Icon(Icons.pause_circle_outline_rounded),
                  tooltip: '暂停',
                  onPressed: onPause,
                ),
              if (task.status == DownloadStatus.paused)
                IconButton(
                  icon: const Icon(Icons.play_circle_outline_rounded),
                  tooltip: '继续',
                  onPressed: onResume,
                ),
              if (task.status == DownloadStatus.failed)
                IconButton(
                  icon: const Icon(Icons.refresh_rounded),
                  tooltip: '重试（重新解析）',
                  onPressed: onRetry,
                ),
              IconButton(
                icon: const Icon(Icons.delete_outline_rounded),
                tooltip: '删除',
                onPressed: onDelete,
              ),
            ],
          ),
          if (task.isActive || task.status == DownloadStatus.paused) ...[
            const SizedBox(height: 8),
            LinearProgressIndicator(
              value: progress,
              minHeight: 5,
              borderRadius: BorderRadius.circular(3),
              color: MochiColors.coral,
            ),
          ],
        ],
      ),
    );
  }
}

/// Existing download task for one episode on one line, if any.
/// Identity mirrors enqueue de-duplication (entry + episode name +
/// source address), so a backup-line episode only matches tasks
/// downloaded from that line; an index+name fallback covers source
/// addresses that changed after a refresh, excluding tasks whose
/// address is one of this episode's other lines. When several
/// qualities were downloaded, the most-complete status wins.
DownloadTask? downloadTaskForEpisode(
  MediaEntry entry,
  Episode episode,
  int episodeIndex,
) {
  final candidates = DownloadService.instance.tasks.where(
    (t) => t.entryId == entry.id && t.episodeName == episode.name,
  );
  final exact = candidates.where((t) => t.sourceUrl == episode.url).toList();
  final pool = exact.isNotEmpty
      ? exact
      : candidates
            .where(
              (t) =>
                  episodeIndex >= 0 &&
                  t.episodeIndex == episodeIndex &&
                  !episode.alternates.contains(t.sourceUrl),
            )
            .toList();
  if (pool.isEmpty) return null;
  int rank(DownloadTask t) => switch (t.status) {
    DownloadStatus.completed => 0,
    DownloadStatus.downloading || DownloadStatus.resolving => 1,
    DownloadStatus.queued => 2,
    DownloadStatus.paused => 3,
    DownloadStatus.failed => 4,
  };
  pool.sort((a, b) => rank(a).compareTo(rank(b)));
  return pool.first;
}

/// Small corner badge for an episode chip: 已下载 / 下载中% /
/// 等待中 / 已暂停 / 失败. Wrap in IgnorePointer + Positioned.
Widget downloadStatusBadge(DownloadTask task) {
  final (label, color) = switch (task.status) {
    DownloadStatus.completed => ('已下载', const Color(0xFF2E9E5B)),
    DownloadStatus.downloading => (
      task.progress == null ? '下载中' : '${(task.progress! * 100).round()}%',
      MochiColors.coral,
    ),
    DownloadStatus.resolving => ('解析中', MochiColors.coral),
    DownloadStatus.queued => ('等待中', const Color(0xFF8A8F98)),
    DownloadStatus.paused => ('已暂停', const Color(0xFF8A8F98)),
    DownloadStatus.failed => ('失败', const Color(0xFFD64545)),
  };
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(7),
    ),
    child: Text(
      label,
      style: const TextStyle(
        color: Colors.white,
        fontSize: 9,
        fontWeight: FontWeight.w800,
        height: 1.1,
      ),
    ),
  );
}

/// Download-clarity picker (v0.16), defaulting to the
/// download-quality setting. Shared by the single-episode download
/// flow and the detail download section.
Future<DownloadQuality?> showDownloadQualityDialog(
  BuildContext context,
  AppState state,
) {
  return showDialog<DownloadQuality>(
    context: context,
    builder: (dialogContext) => SimpleDialog(
      title: const Text('下载清晰度'),
      children: [
        for (final q in DownloadQuality.values)
          SimpleDialogOption(
            onPressed: () => Navigator.of(dialogContext).pop(q),
            child: Row(
              children: [
                Expanded(child: Text(q.label)),
                if (q == state.settings.downloadQuality)
                  const Icon(Icons.check_rounded, size: 18),
              ],
            ),
          ),
      ],
    ),
  );
}

/// Enqueue one episode with user feedback. Player wiring point:
/// 更多 panel chip → `downloadEpisodeWithFeedback(context, entry,
/// episode, _appState, episodeIndex: _episodeIndex)`. Pass
/// [quality] to skip the clarity dialog (detail download section,
/// where clarity is picked inline).
Future<void> downloadEpisodeWithFeedback(
  BuildContext context,
  MediaEntry entry,
  Episode episode,
  AppState state, {
  int episodeIndex = 0,
  DownloadQuality? quality,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  quality ??= await showDownloadQualityDialog(context, state);
  if (quality == null) return;
  try {
    final task = await DownloadService.instance.enqueueEpisode(
      entry: entry,
      episode: episode,
      state: state,
      episodeIndex: episodeIndex,
      quality: quality,
    );
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          task.isFinished
              ? '「${episode.name}」已下载，可在 我的 → 下载 离线观看'
              : '已加入下载：${entry.title} ${episode.name}（我的 → 下载 查看进度）',
        ),
      ),
    );
  } on DownloadException catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(e.message)));
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text('加入下载失败：$e')));
  }
}

/// Batch episode picker （选集批量下载）, grouped by play line: only
/// the shown line's episodes can be selected/enqueued. Wiring
/// points: long-press an episode chip, the detail download section
/// and 更多 → 批量下载, passing the current line/episode so the
/// picker opens on that line.
Future<void> showEpisodeDownloadSheet(
  BuildContext context,
  MediaEntry entry,
  AppState state, {
  int initialLineIndex = 0,
  int? initialEpisodeIndex,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => EpisodeDownloadPicker(
      entry: entry,
      state: state,
      initialLineIndex: initialLineIndex,
      initialEpisodeIndex: initialEpisodeIndex,
    ),
  );
}

class EpisodeDownloadPicker extends StatefulWidget {
  const EpisodeDownloadPicker({
    super.key,
    required this.entry,
    required this.state,
    this.initialLineIndex = 0,
    this.initialEpisodeIndex,
  });

  final MediaEntry entry;
  final AppState state;
  final int initialLineIndex;
  final int? initialEpisodeIndex;

  @override
  State<EpisodeDownloadPicker> createState() => _EpisodeDownloadPickerState();
}

class _EpisodeDownloadPickerState extends State<EpisodeDownloadPicker> {
  final Set<int> _selected = {};
  bool _busy = false;
  late DownloadQuality _quality = widget.state.settings.downloadQuality;
  late final List<EpisodeLine> _lines = groupEpisodeLines(
    widget.entry.playableEpisodes,
  );
  late int _lineTab;
  late int _rangeStart;

  EpisodeLine get _line => _lines[_lineTab];

  @override
  void initState() {
    super.initState();
    _lineTab = widget.initialLineIndex.clamp(0, _lines.length - 1);
    _rangeStart = 0;
    final episodeIndex = widget.initialEpisodeIndex;
    if (episodeIndex != null) {
      final episodes = widget.entry.playableEpisodes;
      if (episodeIndex >= 0 && episodeIndex < episodes.length) {
        final matched = matchedItemInLine(
          _line,
          current: episodes[episodeIndex],
          currentPosition: episodeIndex,
        );
        _rangeStart = rangeStartForPosition(matched?.position ?? 0);
      }
    }
    unawaited(DownloadService.instance.ensureInitialized(state: widget.state));
  }

  Widget _tabChip(String label, bool selected, VoidCallback onTap) => Padding(
    padding: const EdgeInsets.only(right: 8),
    child: ChoiceChip(
      label: Text(label),
      selected: selected,
      selectedColor: MochiColors.coral,
      labelStyle: TextStyle(
        color: selected ? Colors.white : null,
        fontWeight: FontWeight.w700,
      ),
      onSelected: (_) => onTap(),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final line = _line;
    final ranges = episodeRanges(line.count);
    final start = ranges.any((r) => r.start == _rangeStart) ? _rangeStart : 0;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.8,
        ),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '批量下载「${widget.entry.title}」（${line.tabLabel}）',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w900,
                ),
              ),
              if (_lines.length > 1) ...[
                const SizedBox(height: 10),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (var i = 0; i < _lines.length; i++)
                        _tabChip(_lines[i].tabLabel, i == _lineTab, () {
                          if (i == _lineTab) return;
                          setState(() {
                            _lineTab = i;
                            _rangeStart = 0;
                            // Batch is one line only: switching line
                            // drops the previous line's selection.
                            _selected.clear();
                          });
                        }),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 4),
              Row(
                children: [
                  TextButton(
                    onPressed: () => setState(
                      () => _selected.addAll(
                        line.items.map((item) => item.index),
                      ),
                    ),
                    child: const Text('全选本线路'),
                  ),
                  TextButton(
                    onPressed: () => setState(() {
                      final invert = <int>{
                        for (final item in line.items)
                          if (!_selected.contains(item.index)) item.index,
                      };
                      _selected
                        ..clear()
                        ..addAll(invert);
                    }),
                    child: const Text('反选'),
                  ),
                  const Spacer(),
                  Text('已选 ${_selected.length} 集'),
                ],
              ),
              if (line.count > episodeRangeSize) ...[
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final range in ranges)
                        _tabChip(
                          range.label,
                          range.start == start,
                          () => setState(() => _rangeStart = range.start),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
              ],
              Flexible(
                child: SingleChildScrollView(
                  child: ListenableBuilder(
                    listenable: DownloadService.instance,
                    builder: (context, _) => Wrap(
                      spacing: 8,
                      runSpacing: 10,
                      children: [
                        for (final item in line.items)
                          if (item.position >= start &&
                              item.position < start + episodeRangeSize)
                            _episodeChip(item),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                '下载清晰度',
                style: TextStyle(fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final q in DownloadQuality.values)
                    ChoiceChip(
                      label: Text(q.label),
                      selected: _quality == q,
                      onSelected: (_) => setState(() => _quality = q),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  icon: const Icon(Icons.download_rounded),
                  label: Text(_busy ? '加入中…' : '下载所选 ${_selected.length} 集'),
                  onPressed: _selected.isEmpty || _busy
                      ? null
                      : () async {
                          setState(() => _busy = true);
                          final messenger = ScaffoldMessenger.of(context);
                          final navigator = Navigator.of(context);
                          try {
                            // Enqueue per item so backup-line
                            // episodes (constructed from alternates)
                            // keep their real episode index.
                            final tasks = <DownloadTask>[];
                            for (final item in line.items) {
                              if (!_selected.contains(item.index)) continue;
                              tasks.add(
                                await DownloadService.instance.enqueueEpisode(
                                  entry: widget.entry,
                                  episode: item.episode,
                                  state: widget.state,
                                  episodeIndex: item.index,
                                  quality: _quality,
                                ),
                              );
                            }
                            navigator.pop();
                            messenger.showSnackBar(
                              SnackBar(
                                content: Text(
                                  '已加入 ${tasks.length} 集下载（我的 → 下载 查看进度）',
                                ),
                              ),
                            );
                          } catch (e) {
                            if (mounted) setState(() => _busy = false);
                            messenger.showSnackBar(
                              SnackBar(content: Text('加入下载失败：$e')),
                            );
                          }
                        },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _episodeChip(EpisodeLineItem item) {
    final task = downloadTaskForEpisode(widget.entry, item.episode, item.index);
    final selected = _selected.contains(item.index);
    return Stack(
      clipBehavior: Clip.none,
      children: [
        FilterChip(
          label: Text(item.episode.name),
          selected: selected,
          selectedColor: MochiColors.coral,
          labelStyle: TextStyle(
            color: selected ? Colors.white : null,
            fontWeight: FontWeight.w700,
          ),
          onSelected: (v) => setState(
            () => v ? _selected.add(item.index) : _selected.remove(item.index),
          ),
        ),
        if (task != null)
          Positioned(
            top: -7,
            right: -6,
            child: IgnorePointer(child: downloadStatusBadge(task)),
          ),
      ],
    );
  }
}
