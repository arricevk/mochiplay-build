import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import '../services/perf_profile.dart';
import '../theme.dart';
import '../widgets/entry_card.dart';
import '../widgets/glass.dart';
import '../widgets/mochi_mascot.dart';

class LiveTab extends StatefulWidget {
  const LiveTab({super.key, required this.onGoSources});
  final VoidCallback onGoSources;

  @override
  State<LiveTab> createState() => _LiveTabState();
}

class _LiveTabState extends State<LiveTab> {
  String? _group;
  String? _sourceId;
  bool _sortBySpeed = false;

  // Memoized filtering (identity-stable AppState lists).
  List<MediaEntry>? _memoSource;
  String? _memoGroup;
  List<MediaEntry> _memoScoped = const [];
  List<String> _memoGroups = const [];
  List<MediaEntry> _memoChannels = const [];

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final sourceEntries = state.entriesOfSource(_sourceId);
    if (!identical(sourceEntries, _memoSource)) {
      _memoSource = sourceEntries;
      _memoScoped = sourceEntries.where((e) => e.isLive).toList();
      _memoGroups = _memoScoped.map((e) => e.group).toSet().toList()..sort();
      _memoGroup = null;
      _memoChannels = _memoScoped;
    }
    if (_group != _memoGroup) {
      _memoGroup = _group;
      _memoChannels = _group == null
          ? _memoScoped
          : _memoScoped.where((e) => e.group == _group).toList();
    }
    final scoped = _memoScoped;
    final groups = _memoGroups;
    var channels = _memoChannels;
    if (_sortBySpeed && state.health.isNotEmpty) {
      channels = [...channels]..sort((a, b) {
        int rank(MediaEntry e) {
          final h = state.health[e.id];
          if (h == null) return 1 << 30;
          if (h < 0) return 1 << 31;
          return h;
        }

        return rank(a).compareTo(rank(b));
      });
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 2),
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  '直播',
                  style: TextStyle(fontSize: 23, fontWeight: FontWeight.w900),
                ),
              ),
              TextButton.icon(
                onPressed: () => setState(() => _sortBySpeed = !_sortBySpeed),
                icon: Icon(
                  _sortBySpeed
                      ? Icons.sort_rounded
                      : Icons.sort_by_alpha_rounded,
                ),
                label: Text(_sortBySpeed ? '按速度' : '默认序'),
              ),
              TextButton.icon(
                onPressed: state.probing
                    ? null
                    : () async {
                        final (ok, dead) = await state.probeLiveChannels();
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text('测速完成：$ok 个可用，$dead 个失效')),
                          );
                        }
                      },
                icon: state.probing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.speed_rounded),
                label: Text(state.probing ? '测速中…' : '一键测速'),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text(
            '${scoped.length} 个频道 · ${groups.length} 个分组',
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurface
                  .withValues(alpha: 0.82),
            ),
          ),
        ),
        SizedBox(
          height: 40,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            children: [
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ChoiceChip(
                  label: const Text('全部源'),
                  selected: _sourceId == null,
                  selectedColor: MochiColors.coral,
                  labelStyle: TextStyle(
                    color: _sourceId == null ? Colors.white : null,
                    fontWeight: FontWeight.w800,
                  ),
                  onSelected: (_) => setState(() {
                    _sourceId = null;
                    _group = null;
                  }),
                ),
              ),
              for (final src in state.sources)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(
                      src.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    selected: _sourceId == src.id,
                    selectedColor: MochiColors.coral,
                    labelStyle: TextStyle(
                      color: _sourceId == src.id ? Colors.white : null,
                      fontWeight: FontWeight.w800,
                    ),
                    onSelected: (_) => setState(() {
                      _sourceId = src.id;
                      _group = null;
                    }),
                  ),
                ),
            ],
          ),
        ),
        if (groups.isNotEmpty)
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              children: [
                _groupChip(
                  context,
                  '全部',
                  _group == null,
                  () => setState(() => _group = null),
                ),
                for (final g in groups)
                  _groupChip(
                    context,
                    g,
                    _group == g,
                    () => setState(() => _group = g),
                  ),
              ],
            ),
          ),
        Expanded(
          child: channels.isEmpty
              ? MochiEmpty(
                  message: '还没有直播频道\n添加一个 M3U 订阅源就能看直播啦',
                  action: MochiButton(
                    label: '去添加订阅源',
                    icon: Icons.add_rounded,
                    onPressed: widget.onGoSources,
                  ),
                )
              : ListView.builder(
                  itemExtent: 92,
                  // v0.19: tier cacheExtent (standard 200 / smooth
                  // 160, was Flutter's 250 default) — fewer
                  // off-screen tiles + channel thumbs resident.
                  scrollCacheExtent: ScrollCacheExtent.pixels(
                    PerfProfileService.instance.current.listCacheExtent,
                  ),
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
                  itemCount: channels.length,
                  itemBuilder: (context, i) {
                    final ch = channels[i];
                    final now = state.currentProgram(ch);
                    final next = state.nextProgram(ch);
                    final latency = state.health[ch.id];
                    final healthLabel = latency == null
                        ? ''
                        : latency < 0
                        ? ' · 已失效'
                        : ' · ${latency}ms';
                    final lineCount = ch.playableEpisodes.first.lines.length;
                    final subtitle =
                        (lineCount > 1 ? '$lineCount 条线路 · ' : '') +
                        (now != null
                            ? '正在播出：${now.title}'
                                  '${next != null ? ' · 接下来：${next.title}' : ''}'
                            : ch.group) +
                        healthLabel;
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: ChannelTile(
                        entry: ch,
                        subtitle: subtitle,
                        trailing: IconButton(
                          icon: Icon(
                            state.isFavorite(ch)
                                ? Icons.favorite_rounded
                                : Icons.favorite_border_rounded,
                            color: state.isFavorite(ch)
                                ? MochiColors.coral
                                : null,
                          ),
                          onPressed: () => state.toggleFavorite(ch),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _groupChip(
    BuildContext context,
    String label,
    bool selected,
    VoidCallback onTap,
  ) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        label: Text(label),
        selected: selected,
        onSelected: (_) => onTap(),
        selectedColor: MochiColors.coral,
        labelStyle: TextStyle(
          color: selected ? Colors.white : null,
          fontWeight: FontWeight.w700,
        ),
        backgroundColor: Theme.of(context).brightness == Brightness.dark
            ? MochiColors.nightCard2
            : Colors.white,
      ),
    );
  }
}
