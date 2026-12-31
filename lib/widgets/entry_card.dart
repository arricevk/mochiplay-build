import 'package:material_ui/material_ui.dart';

import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import '../services/hls_proxy.dart';
import '../pages/player_page.dart';
import '../services/user_source_http.dart';
import '../theme.dart';
import 'cancellable_resolve_dialog.dart';
import 'glass.dart';

void openPlayer(
  BuildContext context,
  MediaEntry entry, {
  String? externalSubtitleUrl,
  Map<String, String> externalSubtitleHeaders = const {},
}) {
  // v0.28.44: EVERY no-address path cross-source searches.
  // Aggregated/catalog cards reach openPlayer directly with
  // empty url+episodes (detail never fetched), bypassing the
  // vod/search resolve wrappers — screenshot still showed
  // 该内容没有可播放地址 with no search. Guard here, the
  // single funnel all cards/tiles/hero/history/favorites use.
  if (!entry.hasPlayableAddress &&
      !entry.isLive &&
      !entry.isAction &&
      entry.title.trim().isNotEmpty) {
    _resolveThenOpen(
      context,
      entry,
      externalSubtitleUrl: externalSubtitleUrl,
      externalSubtitleHeaders: externalSubtitleHeaders,
    );
    return;
  }
  if (entry.url.trim().isEmpty && entry.episodes.isEmpty) {
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已搜寻其它源仍失败：该内容没有可播放地址')));
    return;
  }
  prewarmEntryPlayback(context, entry);
  Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => PlayerPage(
        entry: entry,
        externalSubtitleUrl: externalSubtitleUrl,
        externalSubtitleHeaders: externalSubtitleHeaders,
      ),
    ),
  );
}

/// 起播预连接 (v0.28.22, extracted v0.28.57): prewarm the
/// local HLS proxy (playlist + first segments), or with the
/// proxy off pre-build DNS+TCP+TLS to the stream host, in
/// parallel with navigation. Called from [openPlayer] and
/// earlier still from card pointer-down ([intentWarmEntry]),
/// so the connection build overlaps the tap itself.
void prewarmEntryPlayback(BuildContext context, MediaEntry entry) {
  try {
    final settings = context.read<AppState>().settings;
    if (entry.playableEpisodes.isNotEmpty) {
      final ep = entry.playableEpisodes.first;
      final headers = {
        ...settings.networkHeaders,
        ...entry.headers,
        ...ep.headers,
      };
      if (settings.localProxy) {
        HlsProxy.instance.prewarm(
          ep.url,
          headers: headers,
          isLive: entry.isLive,
        );
      } else {
        HlsProxy.instance.warmConnection(ep.url, headers: headers);
      }
    }
  } catch (_) {
    // No AppState in this subtree; player will prepare on open.
  }
}

/// Tap-intent warm-up (v0.28.57): pointer-down fires ~100ms+
/// before tap-up/navigation. Entries without an address start
/// their detail fetch now (the tap joins it in flight);
/// playable entries start proxy prewarm / connection build.
/// Scrolling also produces pointer-downs, so both paths are
/// deduped and bounded downstream (detail in-flight join +
/// one-prefetch cap, proxy warm TTL).
void intentWarmEntry(BuildContext context, MediaEntry entry) {
  try {
    if (entry.hasPlayableAddress) {
      prewarmEntryPlayback(context, entry);
    } else {
      context.read<AppState>().prefetchEntryDetail(entry);
    }
  } catch (_) {
    // No AppState in this subtree; tap path handles it cold.
  }
}

Future<void> _resolveThenOpen(
  BuildContext context,
  MediaEntry entry, {
  String? externalSubtitleUrl,
  Map<String, String> externalSubtitleHeaders = const {},
}) async {
  final state = context.read<AppState>();
  try {
    final full = await showCancellableResolveDialog<MediaEntry>(
      context,
      label: '正在获取播放地址，失败将搜寻其它源…',
      task: () => state.resolveEntryWithCrossSource(entry),
    );
    if (!context.mounted || full == null) return;
    if (!full.hasPlayableAddress) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已搜寻其它源仍失败：没有可播放地址')));
      return;
    }
    openPlayer(
      context,
      full,
      externalSubtitleUrl: externalSubtitleUrl,
      externalSubtitleHeaders: externalSubtitleHeaders,
    );
  } catch (e) {
    if (!context.mounted) return;
    final msg = '已搜寻其它源仍失败：${humanizeNetworkError(e)}';
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }
}

/// Grid cell aspect (width / height) for poster cards (v0.19).
/// 0.58 (was 0.72) makes the cover itself ≈0.73 aspect — much
/// closer to a 2:3 portrait poster than the old near-square crop —
/// and the cover takes ~79% of the card height (was ~66%) once
/// the compact title block below is accounted for.
const posterCardAspectRatio = 0.64;

/// Poster card for VOD entries in the home grid.
class PosterCard extends StatelessWidget {
  const PosterCard({super.key, required this.entry, this.onTap});
  final MediaEntry entry;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ratingValue = double.tryParse(entry.rating) ?? 0;
    final subtitle = [
      if (entry.remarks.isNotEmpty) entry.remarks,
      entry.group,
      if (entry.year.isNotEmpty) entry.year,
      if (entry.area.isNotEmpty) entry.area,
    ].join(' · ');
    return RepaintBoundary(
      child: Listener(
        onPointerDown: (_) => intentWarmEntry(context, entry),
        child: GlassCard(
          padding: EdgeInsets.zero,
          radius: MochiRadius.card,
          onTap: onTap ?? () => openPlayer(context, entry),
          // v0.28.26 Netflix 风二: one single block — the poster fills
          // the whole card; title / subtitle / episode count ride
          // a translucent gradient overlay at the bottom instead of
          // a separate saturated title block (user: 分成两块太燥).
          child: Stack(
            fit: StackFit.expand,
            children: [
              PosterImage(url: entry.poster, title: entry.title),
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.transparent,
                      Color(0x66000000),
                      Color(0xCC000000),
                    ],
                    stops: [0.45, 0.72, 1],
                  ),
                ),
              ),
              Positioned(
                left: 10,
                right: 10,
                bottom: 9,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      entry.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                        height: 1.15,
                        color: Colors.white,
                      ),
                    ),
                    if (subtitle.isNotEmpty || entry.episodes.length > 1) ...[
                      const SizedBox(height: 2),
                      Text(
                        [
                          if (subtitle.isNotEmpty) subtitle,
                          if (entry.episodes.length > 1)
                            '${entry.episodes.length}集',
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 10.5,
                          height: 1.15,
                          color: Colors.white70,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              // Rating only when real: 0.0 badges on every card
              // were pure noise (v0.28.26).
              if (ratingValue > 0)
                Positioned(
                  left: 8,
                  top: 8,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(MochiRadius.badge),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.star_rounded,
                          size: 11,
                          color: Color(0xFFFFD166),
                        ),
                        const SizedBox(width: 2),
                        Text(
                          entry.rating,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Row card for live channels and list-style entries.
class ChannelTile extends StatelessWidget {
  const ChannelTile({
    super.key,
    required this.entry,
    this.subtitle,
    this.trailing,
    this.onTap,
  });

  final MediaEntry entry;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: Listener(
        onPointerDown: (_) => intentWarmEntry(context, entry),
        child: GlassCard(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          radius: MochiRadius.card,
          onTap: onTap ?? () => openPlayer(context, entry),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(MochiRadius.button),
                child: SizedBox(
                  width: 46,
                  height: 46,
                  child: PosterImage(
                    url: entry.poster,
                    title: entry.title,
                    decodeWidth: 144,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 15,
                        height: 1.25,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle ??
                          [
                            entry.group,
                            if (entry.year.isNotEmpty) entry.year,
                            if (entry.area.isNotEmpty) entry.area,
                            if (entry.language.isNotEmpty) entry.language,
                            if (entry.remarks.isNotEmpty) entry.remarks,
                          ].join(' · '),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (entry.isLive)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.primaryContainer,
                    borderRadius: BorderRadius.circular(MochiRadius.badge),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.circle,
                        size: 7,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                      const SizedBox(width: 5),
                      Text(
                        '直播',
                        style: TextStyle(
                          color: Theme.of(context)
                              .colorScheme
                              .onPrimaryContainer,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ?trailing,
            ],
          ),
        ),
      ),
    );
  }
}
