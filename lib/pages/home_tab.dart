import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import '../services/perf_profile.dart';
import '../services/user_source_http.dart';
import '../theme.dart';
import '../widgets/entry_card.dart';
import '../widgets/glass.dart';
import '../widgets/mochi_mascot.dart';
import 'search_page.dart';
import 'settings_page.dart';

/// Home aggregates every subscription source: user content first,
/// built-in samples last, with source filter chips and per-source rows.
class HomeTab extends StatefulWidget {
  const HomeTab({
    super.key,
    required this.onGoVod,
    required this.onGoLive,
    required this.onGoSources,
    required this.onGoMine,
  });
  final VoidCallback onGoVod;
  final VoidCallback onGoLive;
  final VoidCallback onGoSources;
  final VoidCallback onGoMine;

  @override
  State<HomeTab> createState() => _HomeTabState();
}

class _HomeTabState extends State<HomeTab> {
  String? _sourceId;

  // Memoized aggregation: AppState returns identity-stable cached
  // lists, so identical() tells us nothing changed since last build.
  List<MediaEntry>? _memoEntries;
  List<MediaEntry> _memoVod = const [];
  List<MediaEntry> _memoLive = const [];
  bool _memoHasUser = false;
  List<MediaEntry>? _memoOrdered;

  // Site-home aggregation memo (v0.28.36): the where-filter +
  // displayEntries identity scan ran on every build; keyed on
  // the identical siteHomeItems list + hide flag instead.
  List<MediaEntry>? _memoSiteHomeRaw;
  bool _memoSiteHomeHide = false;
  List<AggregatedEntry> _memoSiteItems = const [];

  /// Identity of the site-home list already idle-prefetched
  /// (v0.28.57), so rebuilds don't reschedule.
  List<AggregatedEntry>? _idlePrefetchedFor;

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final entries = state.entriesOfSource(_sourceId);
    if (!identical(entries, _memoEntries)) {
      _memoEntries = entries;
      _memoVod = entries.where((e) => !e.isLive).toList();
      _memoLive = entries.where((e) => e.isLive).toList();
    }
    final vod = _memoVod;
    final live = _memoLive;
    final ordered = state.orderedEntries;
    if (!identical(ordered, _memoOrdered)) {
      _memoOrdered = ordered;
      _memoHasUser = ordered.any((e) => !state.isBuiltinSource(e.sourceId));
    }
    final hasUserContent = _memoHasUser;
    // v0.18 display logic: hide no-poster/dead + optional
    // aggregate-by-title for site-home and VOD grids.
    if (!identical(state.siteHomeItems, _memoSiteHomeRaw) ||
        state.settings.hideNoPosterOrDead != _memoSiteHomeHide) {
      _memoSiteHomeRaw = state.siteHomeItems;
      _memoSiteHomeHide = state.settings.hideNoPosterOrDead;
      _memoSiteItems = state.displayEntries(
        state.siteHomeItems
            .where((e) => !state.isHiddenNoPosterOrDead(e))
            .toList(),
      );
    }
    final siteItems = _memoSiteItems;
    final vodCards = state.displayEntries(vod);
    if (state.currentSite != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) state.ensureSiteHome();
      });
    }
    // Idle detail prefetch (v0.28.57): once site-home settles,
    // warm only the first entry's detail in the background
    // zone (yields to interactive jar calls). Bounded to one
    // entry per list identity — background chains competing
    // with the user caused the v0.28.37 picker lag.
    if (siteItems.isNotEmpty && !identical(siteItems, _idlePrefetchedFor)) {
      _idlePrefetchedFor = siteItems;
      final first = siteItems.first.representative;
      Future<void>.delayed(const Duration(seconds: 4), () {
        if (mounted) state.prefetchEntryDetail(first, idle: true);
      });
    }
    return CustomScrollView(
      scrollCacheExtent: ScrollCacheExtent.pixels(
        PerfProfileService.instance.current.listCacheExtent,
      ),
      slivers: [
        SliverToBoxAdapter(child: _header(context, state)),
        SliverToBoxAdapter(child: _quickRow(context, state)),
        SliverToBoxAdapter(child: _sourceChips(context, state)),
        SliverToBoxAdapter(child: _displayToggles(context, state)),
        if (state.currentSite != null && siteItems.isNotEmpty) ...[
          _sectionTitle(
            '站点点播 · ${state.currentSite!.name}',
            onMore: widget.onGoVod,
          ),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            sliver: SliverGrid(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
                childAspectRatio: posterCardAspectRatio,
              ),
              delegate: SliverChildBuilderDelegate(
                (context, i) => _aggregatedCard(
                  context,
                  state,
                  siteItems[i],
                  open: (entry) async {
                    try {
                      final full = await state.resolveEntryWithCrossSource(
                        entry,
                      );
                      if (context.mounted) openPlayer(context, full);
                    } catch (e) {
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              '已搜寻其它源仍失败：${humanizeNetworkError(e)}',
                            ),
                          ),
                        );
                      }
                    }
                  },
                ),
                childCount: siteItems.length > 9 ? 9 : siteItems.length,
              ),
            ),
          ),
        ],
        if (!hasUserContent)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
              child: GlassCard(
                onTap: widget.onGoSources,
                child: Row(
                  children: [
                    Icon(
                      Icons.rss_feed_rounded,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        '还没有你的订阅源，点这里添加后内容会聚合到首页',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                    const Icon(Icons.chevron_right_rounded),
                  ],
                ),
              ),
            ),
          ),
        if (vod.isNotEmpty) ...[
          SliverToBoxAdapter(child: _hero(context, vod.first)),
          _sectionTitle('点播精选', onMore: widget.onGoVod),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            sliver: SliverGrid(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
                childAspectRatio: posterCardAspectRatio,
              ),
              delegate: SliverChildBuilderDelegate(
                (context, i) => _aggregatedCard(context, state, vodCards[i]),
                childCount: vodCards.length > 12 ? 12 : vodCards.length,
              ),
            ),
          ),
        ],
        if (live.isNotEmpty) ...[
          _sectionTitle('直播频道', onMore: widget.onGoLive),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            sliver: SliverList.separated(
              itemCount: live.length > 8 ? 8 : live.length,
              separatorBuilder: (_, _) => const SizedBox(height: 8),
              itemBuilder: (context, i) {
                final ch = live[i];
                final now = state.currentProgram(ch);
                return ChannelTile(
                  entry: ch,
                  subtitle: now != null
                      ? '正在播出：${now.title}'
                      : '${ch.group} · ${state.sourceName(ch.sourceId)}',
                );
              },
            ),
          ),
        ],
        if (_sourceId == null)
          for (final source in state.sources.where((s) => !s.builtin))
            ..._sourceRow(context, state, source),
        if (vod.isEmpty && live.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: MochiEmpty(
              message: '这个源还没有内容\n换个源看看，或去添加订阅源',
              action: MochiButton(
                label: '去添加订阅源',
                icon: Icons.add_rounded,
                onPressed: widget.onGoSources,
              ),
            ),
          ),
        const SliverToBoxAdapter(child: SizedBox(height: 96)),
      ],
    );
  }

  SliverToBoxAdapter _sectionTitle(String title, {VoidCallback? onMore}) {
    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 8, 8),
        child: Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            if (onMore != null)
              TextButton(onPressed: onMore, child: const Text('全部')),
          ],
        ),
      ),
    );
  }

  List<Widget> _sourceRow(
    BuildContext context,
    AppState state,
    SubscriptionSource source,
  ) {
    final items = state.displayEntries(state.entriesOfSource(source.id));
    if (items.isEmpty) return const [];
    return [
      _sectionTitle(
        source.name,
        onMore: () => setState(() => _sourceId = source.id),
      ),
      SliverToBoxAdapter(
        child: SizedBox(
          // v0.19: taller poster row, same 0.58 card aspect.
          height: 204,
          child: ListView.separated(
            // Tier cacheExtent (was Flutter's 250 default): each
            // off-screen card is a decoded poster, and home has
            // one such row per source.
            scrollCacheExtent: ScrollCacheExtent.pixels(
              PerfProfileService.instance.current.listCacheExtent,
            ),
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            itemCount: items.length > 20 ? 20 : items.length,
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (context, i) => SizedBox(
              width: 118,
              child: _aggregatedCard(context, state, items[i]),
            ),
          ),
        ),
      ),
    ];
  }

  /// 按剧名聚合 / 隐藏无封面失效 toggles (v0.18), persisted in
  /// settings so home and VOD stay in sync.
  Widget _displayToggles(BuildContext context, AppState state) {
    final settings = state.settings;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 4),
      child: Wrap(
        spacing: 8,
        children: [
          FilterChip(
            label: const Text('按剧名聚合'),
            selected: settings.aggregateByTitle,
            onSelected: (v) =>
                state.updateSettings(settings.copyWith(aggregateByTitle: v)),
          ),
          FilterChip(
            label: const Text('隐藏无封面/失效'),
            selected: settings.hideNoPosterOrDead,
            onSelected: (v) =>
                state.updateSettings(settings.copyWith(hideNoPosterOrDead: v)),
          ),
        ],
      ),
    );
  }

  /// Poster card for a (possibly aggregated) entry: single-source
  /// cards open directly as before; aggregated cards show the
  /// source count in the subtitle and open a 选源 sheet with the
  /// best source first.
  Widget _aggregatedCard(
    BuildContext context,
    AppState state,
    AggregatedEntry agg, {
    Future<void> Function(MediaEntry entry)? open,
  }) {
    Future<void> openEntry(MediaEntry entry) =>
        open?.call(entry) ?? Future.sync(() => openPlayer(context, entry));
    return PosterCard(
      entry: agg.cardEntry,
      onTap: () async {
        if (!agg.isAggregated) {
          await openEntry(agg.representative);
          return;
        }
        final chosen = await showModalBottomSheet<MediaEntry>(
          context: context,
          builder: (sheetContext) => SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
                  child: Text(
                    '${agg.representative.title} · ${agg.sourceCount} 个源',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                ),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (var i = 0; i < agg.entries.length; i++)
                        ListTile(
                          leading: Icon(
                            i == 0
                                ? Icons.star_rounded
                                : Icons.play_circle_outline_rounded,
                            color: i == 0 ? MochiColors.coral : null,
                          ),
                          title: Text(
                            state.sourceName(agg.entries[i].sourceId),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            [
                              agg.entries[i].group,
                              if (agg.entries[i].episodes.length > 1)
                                '${agg.entries[i].episodes.length} 集',
                              if (i == 0) '推荐源',
                            ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: () =>
                              Navigator.of(sheetContext).pop(agg.entries[i]),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
        if (chosen != null && context.mounted) await openEntry(chosen);
      },
    );
  }

  Widget _quickRow(BuildContext context, AppState state) {
    final items = <(IconData, String, VoidCallback)>[
      (Icons.live_tv_rounded, '直播', widget.onGoLive),
      (Icons.movie_rounded, '点播', widget.onGoVod),
      (
        Icons.search_rounded,
        '搜索',
        () =>
            Navigator.of(context)
                .push(MaterialPageRoute(builder: (_) => const SearchPage())),
      ),
      (Icons.history_rounded, '历史', widget.onGoMine),
      (Icons.favorite_rounded, '收藏', widget.onGoMine),
      (Icons.rss_feed_rounded, '订阅', widget.onGoSources),
      (
        Icons.speed_rounded,
        '源测速',
        () async {
          final (ok, dead) = await state.probeLiveChannels();
          if (context.mounted) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text('测速完成：$ok 个可用，$dead 个失效')));
          }
        },
      ),
      (
        Icons.settings_rounded,
        '设置',
        () =>
            Navigator.of(context)
                .push(MaterialPageRoute(builder: (_) => const SettingsPage())),
      ),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      child: GlassCard(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        radius: MochiRadius.card,
        child: Row(
          children: [
            for (final (icon, label, onTap) in items)
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(MochiRadius.button),
                  onTap: onTap,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(icon, size: 22, color: Colors.white),
                        const SizedBox(height: 3),
                        Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _sourceChips(BuildContext context, AppState state) {
    if (state.sources.length < 2) return const SizedBox.shrink();
    Widget chip(String label, String? id) => Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        selected: _sourceId == id,
        selectedColor: Theme.of(context).colorScheme.primary,
        labelStyle: TextStyle(
          color: _sourceId == id
              ? Theme.of(context).colorScheme.onPrimary
              : null,
          fontWeight: FontWeight.w600,
        ),
        onSelected: (_) => setState(() => _sourceId = id),
      ),
    );
    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
        children: [
          chip('全部源', null),
          for (final s in state.sources) chip(s.name, s.id),
        ],
      ),
    );
  }

  Widget _header(BuildContext context, AppState state) {
    // Top padding sits below the shell SafeArea (status bar /
    // punch-hole), with breathing room so nothing hugs the camera.
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
      child: Row(
        children: [
          // v0.28.26 Netflix 风二顶栏：红底白播放键 + 白色标题。
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: MochiColors.netflixRed,
              borderRadius: BorderRadius.circular(9),
            ),
            child: const Icon(
              Icons.play_arrow_rounded,
              color: Colors.white,
              size: 26,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'MochiPlay',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
                ),
                Text(
                  '订阅 · 直播 · 点播 · 网盘',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          MochiIconButton(
            icon: Icons.search_rounded,
            tooltip: '搜索',
            onPressed: () => Navigator.of(context)
                .push(MaterialPageRoute(builder: (_) => const SearchPage())),
          ),
          const SizedBox(width: 8),
          MochiIconButton(
            icon: state.darkMode
                ? Icons.light_mode_rounded
                : Icons.dark_mode_rounded,
            tooltip: state.darkMode ? '浅色模式' : '夜间模式',
            onPressed: () => state.setDarkMode(!state.darkMode),
          ),
        ],
      ),
    );
  }

  Widget _hero(BuildContext context, MediaEntry entry) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
      child: GlassCard(
        padding: EdgeInsets.zero,
        radius: MochiRadius.card,
        onTap: () => openPlayer(context, entry),
        child: SizedBox(
          height: 148,
          child: Stack(
            fit: StackFit.expand,
            children: [
              PosterImage(
                url: entry.poster,
                title: entry.title,
                decodeWidth: 900,
              ),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.transparent,
                      Colors.black.withValues(alpha: 0.55),
                    ],
                    stops: const [0.45, 1],
                  ),
                ),
              ),
              Positioned(
                left: 16,
                right: 16,
                bottom: 14,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: MochiColors.netflixRed,
                              borderRadius: BorderRadius.circular(
                                MochiRadius.badge,
                              ),
                            ),
                            child: const Text(
                              '今日推荐',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            entry.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 21,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          Text(
                            entry.description.isEmpty
                                ? entry.group
                                : entry.description,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ),
                    ),
                    // Lightweight play pill instead of the old
                    // big gradient circle (v0.18).
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.92),
                        borderRadius: BorderRadius.circular(MochiRadius.button),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.play_arrow_rounded,
                            color: MochiColors.ink,
                            size: 16,
                          ),
                          SizedBox(width: 3),
                          Text(
                            '播放',
                            style: TextStyle(
                              color: MochiColors.ink,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
