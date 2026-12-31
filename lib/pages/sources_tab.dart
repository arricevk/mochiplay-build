import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import '../parsers/content_decoder.dart';
import '../services/perf_profile.dart';
import '../services/site_health.dart';
import '../settings.dart' show ScreeningSpeed, ScreeningSpeedParams;
import '../theme.dart';
import '../widgets/glass.dart';
import '../widgets/mochi_mascot.dart';

class SourcesTab extends StatelessWidget {
  const SourcesTab({super.key});

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    return Stack(
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 2),
              child: Row(
                children: [
                  const Expanded(
                    child: Text(
                      '订阅源',
                      style: TextStyle(
                        fontSize: 23,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '全部刷新',
                    icon: const Icon(Icons.refresh_rounded),
                    onPressed: () async {
                      final messenger = ScaffoldMessenger.of(context);
                      await state.refreshAll();
                      final failed = state.sources
                          .where((s) => s.lastError != null)
                          .length;
                      final total = state.sources.fold<int>(
                        0,
                        (sum, s) => sum + s.itemCount,
                      );
                      messenger.showSnackBar(
                        SnackBar(
                          content: Text(
                            '全部刷新完成：${state.sources.length} 个源，'
                            '共 $total 条'
                            '${failed > 0 ? '，$failed 个解析失败（点卡片「查看详情」看原因）' : ''}',
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Text(
                '支持 M3U、文本列表、JSON/MacCMS、TVBox 配置、XML 点播、XMLTV，格式自动识别；也可粘贴文本或从文件导入。'
                '自动更新：${state.settings.autoUpdateHours == 0 ? '关闭' : '每 ${state.settings.autoUpdateHours} 小时（启动时检查）'}，可在设置里修改',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurface
                      .withValues(alpha: 0.82),
                ),
              ),
            ),
            Expanded(
              child: state.sources.isEmpty
                  ? const MochiEmpty(message: '还没有订阅源，点右下角添加一个吧')
                  : ListView.separated(
                      scrollCacheExtent: ScrollCacheExtent.pixels(
                        PerfProfileService.instance.current.listCacheExtent,
                      ),
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 120),
                      itemCount: state.sources.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 10),
                      itemBuilder: (context, i) =>
                          _SourceCard(source: state.sources[i]),
                    ),
            ),
          ],
        ),
        Positioned(
          right: 20,
          bottom: 104,
          child: MochiButton(
            label: '添加订阅源',
            icon: Icons.add_rounded,
            onPressed: () => _showAddDialog(context),
          ),
        ),
      ],
    );
  }

  Future<void> _showAddDialog(BuildContext context) async {
    final state = context.read<AppState>();
    final messenger = ScaffoldMessenger.of(context);
    // The dialog is a StatefulWidget that owns its controllers and
    // returns plain values. The previous version disposed the
    // controllers right after showDialog completed — while the exit
    // animation was still rebuilding the TextFields — which threw
    // "used after being disposed" and cascaded into an
    // InheritedElement assertion that replaced the whole page
    // (v0.10 crash report).
    final result = await showDialog<_AddSourceResult>(
      context: context,
      builder: (_) => const _AddSourceDialog(),
    );
    if (result == null || !context.mounted) return;
    var url = result.url.trim();
    String? inline;
    if (result.mode == 1) {
      inline = result.paste.trim();
      if (inline.isEmpty) {
        messenger.showSnackBar(const SnackBar(content: Text('请先粘贴订阅内容')));
        return;
      }
      url = 'local://pasted';
    } else if (result.mode == 2) {
      inline = result.fileContent;
      if (inline == null || inline.isEmpty) {
        messenger.showSnackBar(const SnackBar(content: Text('请先选择订阅文件')));
        return;
      }
      url = 'local://file/${result.fileName ?? 'import'}';
    } else {
      if (url.isNotEmpty && !url.contains('://')) url = 'https://$url';
      if (!url.startsWith('http')) {
        messenger.showSnackBar(const SnackBar(content: Text('请输入订阅地址')));
        return;
      }
    }
    final source = await state.addSource(
      name: result.name,
      url: url,
      type: result.type,
      inlineContent: inline,
    );
    if (!context.mounted) return;
    // Brief human summary only. The categorised diagnostic detail
    // lives behind the card's 查看详情 — never auto-popped here.
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          source.lastError != null
              ? '添加失败：${source.lastError}'
              : '添加成功：${source.summary ?? '解析出 ${source.itemCount} 条'}',
        ),
      ),
    );
    // v0.16: screening is manual. Ask once after adding a source
    // that brought sites; skipping leaves them 待测 (visible).
    if (source.lastError == null && state.siteCountForSource(source.id) > 0) {
      final run = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(28),
          ),
          title: const Text('现在梳理这个源吗？'),
          content: Text(
            '「${source.name}」有 ${state.siteCountForSource(source.id)} 个站点。'
            '梳理会逐个验证能否播放并剔除无资源的站，结果会保存，'
            '之后打开 App 不会重复梳理。也可以稍后在源卡片上点「梳理源」。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('稍后'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('开始梳理'),
            ),
          ],
        ),
      );
      if (run == true) state.startManualScreening(source.id);
    }
  }
}

class _AddSourceResult {
  const _AddSourceResult({
    required this.mode,
    required this.name,
    required this.url,
    required this.paste,
    required this.type,
    this.fileName,
    this.fileContent,
  });
  final int mode;
  final String name;
  final String url;
  final String paste;
  final SourceType type;
  final String? fileName;
  final String? fileContent;
}

class _AddSourceDialog extends StatefulWidget {
  const _AddSourceDialog();

  @override
  State<_AddSourceDialog> createState() => _AddSourceDialogState();
}

class _AddSourceDialogState extends State<_AddSourceDialog> {
  final _nameCtrl = TextEditingController();
  final _urlCtrl = TextEditingController();
  final _pasteCtrl = TextEditingController();
  var _type = SourceType.auto;
  var _mode = 0; // 0 = URL, 1 = paste text, 2 = file
  String? _fileName;
  String? _fileContent;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _urlCtrl.dispose();
    _pasteCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    Navigator.of(context).pop(
      _AddSourceResult(
        mode: _mode,
        name: _nameCtrl.text,
        url: _urlCtrl.text,
        paste: _pasteCtrl.text,
        type: _type,
        fileName: _fileName,
        fileContent: _fileContent,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
      title: const Text('添加订阅源', style: TextStyle(fontWeight: FontWeight.w800)),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SegmentedButton<int>(
              segments: const [
                ButtonSegment(
                  value: 0,
                  label: Text('地址'),
                  icon: Icon(Icons.link_rounded, size: 16),
                ),
                ButtonSegment(
                  value: 1,
                  label: Text('粘贴'),
                  icon: Icon(Icons.content_paste_rounded, size: 16),
                ),
                ButtonSegment(
                  value: 2,
                  label: Text('文件'),
                  icon: Icon(Icons.folder_open_rounded, size: 16),
                ),
              ],
              selected: {_mode},
              onSelectionChanged: (v) => setState(() => _mode = v.first),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: _nameCtrl,
              decoration: const InputDecoration(
                labelText: '名称（可选）',
                hintText: '比如：我的直播源',
              ),
            ),
            const SizedBox(height: 14),
            if (_mode == 0)
              TextField(
                controller: _urlCtrl,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: '订阅地址',
                  hintText: 'https://example.com/list.m3u',
                ),
              )
            else if (_mode == 1)
              TextField(
                controller: _pasteCtrl,
                minLines: 5,
                maxLines: 9,
                decoration: const InputDecoration(
                  labelText: '粘贴订阅内容',
                  hintText: '#EXTM3U… 或 频道名,https://…',
                  alignLabelWithHint: true,
                ),
              )
            else
              OutlinedButton.icon(
                onPressed: () async {
                  const channel = MethodChannel('mochiplay/file_picker');
                  final picked = await channel.invokeMapMethod<String, dynamic>(
                    'pickFile',
                  );
                  if (picked != null && picked['bytes'] is List) {
                    final bytes = (picked['bytes'] as List)
                        .whereType<num>()
                        .map((e) => e.toInt())
                        .toList();
                    if (!mounted) return;
                    setState(() {
                      _fileName = picked['name']?.toString() ?? '导入文件';
                      _fileContent = ContentDecoder.decode(bytes);
                      if (_nameCtrl.text.trim().isEmpty) {
                        _nameCtrl.text = _fileName!;
                      }
                    });
                  }
                },
                icon: const Icon(Icons.upload_file_rounded),
                label: Text(_fileName ?? '选择订阅文件（m3u/txt/json/xml）'),
              ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final (label, value) in [
                  ('自动识别', SourceType.auto),
                  ('M3U 直播', SourceType.m3u),
                  ('文本列表', SourceType.text),
                  ('JSON/MacCMS', SourceType.jsonCatalog),
                  ('TVBox 配置', SourceType.tvbox),
                  ('XML 点播', SourceType.xmlCatalog),
                  ('XMLTV 节目单', SourceType.xmltv),
                ])
                  ChoiceChip(
                    label: Text(label),
                    selected: _type == value,
                    onSelected: (_) => setState(() => _type = value),
                    selectedColor: MochiColors.coral,
                    labelStyle: TextStyle(
                      color: _type == value ? Colors.white : null,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('添加并解析')),
      ],
    );
  }
}

class _SourceCard extends StatefulWidget {
  const _SourceCard({required this.source});
  final SubscriptionSource source;

  @override
  State<_SourceCard> createState() => _SourceCardState();
}

class _SourceCardState extends State<_SourceCard> {
  SubscriptionSource get source => widget.source;

  String get _typeLabel => switch (source.type) {
    SourceType.m3u => 'M3U 直播',
    SourceType.jsonCatalog => 'JSON 点播',
    SourceType.xmltv => 'XMLTV 节目单',
    SourceType.text => '文本列表',
    SourceType.tvbox => 'TVBox 配置',
    SourceType.xmlCatalog => 'XML 点播',
    SourceType.asset => '内置示例',
    SourceType.auto => '自动识别',
  };

  IconData get _icon => switch (source.type) {
    SourceType.m3u => Icons.live_tv_rounded,
    SourceType.jsonCatalog => Icons.movie_rounded,
    SourceType.xmltv => Icons.event_note_rounded,
    _ => Icons.rss_feed_rounded,
  };

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final refreshing = state.refreshing.contains(source.id);
    final updated = source.lastUpdated;
    final isCurrent = state.isCurrentSource(source.id);
    return GlassCard(
      highlighted: isCurrent,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(16),
                  gradient: LinearGradient(
                    colors: [
                      MochiColors.pairFor(source.name).$1,
                      MochiColors.pairFor(source.name).$2,
                    ],
                  ),
                ),
                child: Icon(_icon, color: Colors.white),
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
                            source.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 16,
                            ),
                          ),
                        ),
                        if (isCurrent) ...[
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFE50914),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: const Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.check_rounded,
                                  size: 13,
                                  color: Colors.white,
                                ),
                                SizedBox(width: 3),
                                Text(
                                  '当前源',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      source.url,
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
              if (refreshing)
                const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.5),
                )
              else
                IconButton(
                  tooltip: '刷新',
                  icon: const Icon(Icons.refresh_rounded),
                  onPressed: () async {
                    final messenger = ScaffoldMessenger.of(context);
                    await state.refreshSource(source);
                    final updated = state.sources
                        .where((s) => s.id == source.id)
                        .firstOrNull;
                    if (updated == null) return;
                    messenger.showSnackBar(
                      SnackBar(
                        content: Text(
                          updated.lastError != null
                              ? '刷新失败：${updated.lastError}'
                              : '刷新完成：${updated.summary ?? '解析出 ${updated.itemCount} 条'}',
                        ),
                      ),
                    );
                  },
                ),
              if (!source.builtin)
                IconButton(
                  tooltip: '删除',
                  icon: const Icon(Icons.delete_outline_rounded),
                  onPressed: () => _confirmDelete(context, state),
                ),
            ],
          ),
          if (refreshing) ...[
            const SizedBox(height: 10),
            ValueListenableBuilder<Map<String, (int, int)>>(
              valueListenable: state.refreshProgressNotifier,
              builder: (context, progress, _) {
                final p = progress[source.id];
                if (p == null) return const SizedBox.shrink();
                final (done, total) = p;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    LinearProgressIndicator(
                      value: total == 0 ? null : done / total,
                      color: MochiColors.coral,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '正在展开嵌套列表 $done/$total…',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                );
              },
            ),
          ],
          const SizedBox(height: 10),
          // Secondary metadata (v0.18 hierarchy): type / count /
          // updated time read as one small grey line, not tags
          // competing with the source name and actions.
          Text(
            [
              _typeLabel,
              '${source.itemCount} 条内容',
              if (updated != null)
                '更新于 ${updated.month}/${updated.day} '
                    '${updated.hour.toString().padLeft(2, '0')}:'
                    '${updated.minute.toString().padLeft(2, '0')}',
              if (source.lastError != null) '解析失败',
            ].join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              color: Theme.of(context).colorScheme.onSurface
                  .withValues(alpha: 0.55),
            ),
          ),
          if (source.lastError != null) ...[
            const SizedBox(height: 8),
            _warningBox(context, source.lastError!, error: true),
          ] else if (source.summary != null) ...[
            const SizedBox(height: 8),
            if (_hasNestedIssue(source.summary!))
              _warningBox(context, _nestedIssueText(source.summary!))
            else
              Text(
                source.summary!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.onSurface
                      .withValues(alpha: 0.65),
                ),
              ),
          ],
          if (source.isMultiWarehouse) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                onPressed: () => _showWarehousePicker(context, state),
                icon: const Icon(Icons.warehouse_rounded, size: 16),
                label: Text(
                  '仓库选择（已启用 ${source.enabledWarehouses.length}'
                  '/${source.warehouses.length}）',
                ),
              ),
            ),
          ],
          if (!isCurrent && state.siteCountForSource(source.id) > 0) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                onPressed: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  final site = await state.selectSource(source);
                  messenger.showSnackBar(
                    SnackBar(
                      content: Text(
                        site == null
                            ? '「${source.name}」暂无可用站点'
                            : '已切换到「${source.name}」· ${site.name}',
                      ),
                    ),
                  );
                },
                icon: const Icon(Icons.swap_horiz_rounded, size: 16),
                label: const Text('设为当前源'),
              ),
            ),
          ],
          if (state.siteCountForSource(source.id) > 0) ...[
            const SizedBox(height: 8),
            _screeningRow(context, state),
          ],
          if (source.diagnostic != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () => _showDiagnosticDetail(context),
                icon: const Icon(Icons.info_outline_rounded, size: 16),
                label: const Text('查看详情'),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  minimumSize: const Size(0, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Warehouse picker (v0.26): full names, enable/disable per
  /// warehouse, select-all / select-none, at least one enabled.
  Future<void> _showWarehousePicker(
    BuildContext context,
    AppState state,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final disabled = await showDialog<Set<String>>(
      context: context,
      builder: (_) => _WarehousePickerDialog(source: source),
    );
    if (disabled == null) return;
    final error = await state.setWarehouseSelection(source, disabled);
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          error ??
              '仓库选择已保存，目录已按启用的仓库重新合并（梳理结果保留，不会自动梳理）',
        ),
      ),
    );
  }

  /// Manual screening controls (v0.16): 梳理源 button, live
  /// progress with cancel, and the persisted last-run summary.
  /// Nothing here runs on its own.
  Widget _screeningRow(BuildContext context, AppState state) {
    final record = state.screeningRecordFor(source.id);
    return ValueListenableBuilder<SiteScreeningProgress?>(
      valueListenable: state.screeningNotifier,
      builder: (context, progress, _) {
        final running =
            progress != null &&
            progress.running &&
            progress.sourceId == source.id;
        final muted = Theme.of(context).colorScheme.onSurface
            .withValues(alpha: 0.82);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                OutlinedButton.icon(
                  onPressed: running
                      ? state.cancelScreening
                      : state.screeningRunning
                      ? null
                      : () => state.startManualScreening(source.id),
                  icon: Icon(
                    running
                        ? Icons.stop_circle_outlined
                        : Icons.cleaning_services_rounded,
                    size: 16,
                  ),
                  label: Text(running ? '取消梳理' : '梳理源'),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    running
                        ? progress.label
                        : state.hasScreeningCheckpoint(source.id)
                        ? '梳理中断：已完成 '
                              '${state.screeningCheckpointFor(source.id)!.done}/'
                              '${state.screeningCheckpointFor(source.id)!.total}，'
                              '可断点续梳'
                        : record != null
                        ? '上次梳理 ${record.timeLabel}：${record.summary}'
                        : '尚未梳理（${state.siteCountForSource(source.id)} 个站点）',
                    style: TextStyle(fontSize: 12, color: muted),
                  ),
                ),
              ],
            ),
            if (running) ...[
              const SizedBox(height: 6),
              LinearProgressIndicator(
                value: progress.total == 0
                    ? null
                    : progress.done / progress.total,
                color: MochiColors.coral,
              ),
              // Two-phase state (v0.19): 快速阶段/深度验播 + ETA +
              // failure categories, straight from the service so
              // it stays live even between progress publishes.
              ValueListenableBuilder<ScreeningRunState?>(
                valueListenable: state.siteHealth.runState,
                builder: (context, run, _) {
                  if (run == null || !run.running) {
                    return const SizedBox.shrink();
                  }
                  return Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      // Failure categories already ride on
                      // progress.label above; this line is
                      // phase + ETA only.
                      '${run.speed.label}档 · ${run.phase.label} '
                      '${run.phaseDone}/${run.phaseTotal}'
                      '${run.etaLabel.isEmpty ? '' : ' · 预计还需${run.etaLabel}'}',
                      style: TextStyle(fontSize: 11.5, color: muted),
                    ),
                  );
                },
              ),
            ] else if (!state.screeningRunning) ...[
              // Speed tier picker (v0.19), same setting as the
              // settings page; disabled mid-run by construction.
              const SizedBox(height: 6),
              // Wrap, not Row (v0.27): label + 3 chips is ~262dp
              // of fixed width; inside card+page padding at
              // 320dp (or large font) it overflowed right by a
              // few px — the recurring 6.8px RenderFlex error.
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('梳理速度', style: TextStyle(fontSize: 12, color: muted)),
                  for (final speed in ScreeningSpeed.values)
                    ChoiceChip(
                      label: Text(speed.label),
                      selected: state.settings.screeningSpeed == speed,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => state.updateSettings(
                        state.settings.copyWith(screeningSpeed: speed),
                      ),
                    ),
                ],
              ),
            ],
            // 断点续梳 / 仅重试失败项 (v0.18): only when there is
            // something to resume or retry, never while running.
            if (!running && !state.screeningRunning) ...[
              if (state.hasScreeningCheckpoint(source.id)) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    OutlinedButton.icon(
                      onPressed: () => state.resumeScreening(source.id),
                      icon: const Icon(
                        Icons.play_circle_outline_rounded,
                        size: 16,
                      ),
                      label: Text(
                        '断点续梳（已完成 '
                        '${state.screeningCheckpointFor(source.id)!.done}/'
                        '${state.screeningCheckpointFor(source.id)!.total}）',
                      ),
                    ),
                  ],
                ),
              ] else if (state.failedSiteCountForSource(source.id) > 0) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    OutlinedButton.icon(
                      onPressed: () => state.retryFailedScreening(source.id),
                      icon: const Icon(Icons.restart_alt_rounded, size: 16),
                      label: Text(
                        '仅重试失败项（${state.failedSiteCountForSource(source.id)} 个）',
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ],
        );
      },
    );
  }

  /// Nested-list problems deserve prominence over the grey
  /// metadata line (v0.18): 嵌套抓取失败 / 本地地址跳过.
  bool _hasNestedIssue(String summary) =>
      summary.contains('嵌套列表抓取失败') || summary.contains('本地地址已跳过');

  String _nestedIssueText(String summary) {
    final notes = <String>[summary];
    if (summary.contains('本地地址已跳过')) {
      notes.add(
        '跳过原因：127.0.0.1 / localhost 是发布者本机地址，'
        '手机无法访问，已自动跳过，不影响其他条目。',
      );
    }
    if (summary.contains('嵌套列表抓取失败')) {
      notes.add('抓取失败的嵌套列表已保留原条目，可稍后刷新重试，详情见「查看详情」。');
    }
    return notes.join('\n');
  }

  /// Soft warning surface: amber for nested issues, muted red
  /// only for a hard parse failure.
  Widget _warningBox(BuildContext context, String text, {bool error = false}) {
    final color = error ? const Color(0xFFFF5252) : const Color(0xFFE8A13A);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            error ? Icons.error_outline_rounded : Icons.warning_amber_rounded,
            size: 16,
            color: color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                height: 1.45,
                fontWeight: FontWeight.w600,
                color: Theme.of(context).colorScheme.onSurface
                    .withValues(alpha: 0.88),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Categorised diagnostic detail, only on explicit user tap.
  /// Raw exceptions sit at the end of the text and the whole thing
  /// is copyable for feedback.
  Future<void> _showDiagnosticDetail(BuildContext context) async {
    final detail = source.diagnostic;
    if (detail == null) return;
    final messenger = ScaffoldMessenger.of(context);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        title: Text(
          '「${source.name}」详情',
          style: const TextStyle(fontWeight: FontWeight.w800),
        ),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: SelectableText(
              detail,
              style: const TextStyle(fontSize: 13, height: 1.5),
            ),
          ),
        ),
        actions: [
          TextButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: detail));
              messenger.showSnackBar(const SnackBar(content: Text('详情已复制')));
            },
            icon: const Icon(Icons.copy_rounded, size: 16),
            label: const Text('复制详情'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmDelete(BuildContext context, AppState state) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        title: const Text('删除订阅源？'),
        content: Text('「${source.name}」和它解析出的内容会被移除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true) await state.removeSource(source);
  }
}


class _WarehousePickerDialog extends StatefulWidget {
  const _WarehousePickerDialog({required this.source});
  final SubscriptionSource source;
  @override
  State<_WarehousePickerDialog> createState() =>
      _WarehousePickerDialogState();
}

class _WarehousePickerDialogState extends State<_WarehousePickerDialog> {
  late final Set<String> _disabled = {
    ...widget.source.disabledWarehouseUrls,
  };
  String? _error;

  @override
  Widget build(BuildContext context) {
    final warehouses = widget.source.warehouses;
    final enabled = warehouses.length - _disabled.length;
    return AlertDialog(
      title: Text('仓库选择（已启用 $enabled/${warehouses.length}）'),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                TextButton(
                  onPressed: () => setState(() {
                    _disabled.clear();
                    _error = null;
                  }),
                  child: const Text('全选'),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    _disabled.addAll(warehouses.map((w) => w.url));
                  }),
                  child: const Text('全不选'),
                ),
              ],
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final w in warehouses)
                    CheckboxListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: !_disabled.contains(w.url),
                      title: Text(w.name),
                      subtitle: Text(
                        w.url,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11),
                      ),
                      onChanged: (v) => setState(() {
                        if (v == true) {
                          _disabled.remove(w.url);
                          _error = null;
                        } else {
                          _disabled.add(w.url);
                        }
                      }),
                    ),
                ],
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _error!,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            if (enabled == 0) {
              setState(() => _error = '至少保留 1 个启用的仓库');
              return;
            }
            Navigator.pop(context, _disabled);
          },
          child: const Text('保存并重新合并'),
        ),
      ],
    );
  }
}
