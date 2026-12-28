import 'package:material_ui/material_ui.dart';

import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import '../services/hls_proxy.dart';
import '../pages/player_page.dart';
import '../theme.dart';
import 'glass.dart';

void openPlayer(
  BuildContext context,
  MediaEntry entry, {
  String? externalSubtitleUrl,
  Map<String, String> externalSubtitleHeaders = const {},
}) {
  if (entry.url.trim().isEmpty && entry.episodes.isEmpty) {
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('该内容没有可播放地址')));
    return;
  }
  // Prewarm the local HLS proxy (playlist + first segments) in
  // parallel with navigation so playback starts without network wait.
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
        // Proxy off: still pre-build DNS+TCP+TLS to the stream
        // host in parallel with navigation (v0.28.22 起播预热）.
        HlsProxy.instance.warmConnection(ep.url, headers: headers);
      }
    }
  } catch (_) {
    // No AppState in this subtree; player will prepare on open.
  }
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

/// Grid cell aspect (width / height) for poster cards (v0.19).
/// 0.58 (was 0.72) makes the cover itself ≈0.73 aspect — much
/// closer to a 2:3 portrait poster than the old near-square crop —
/// and the cover takes ~79% of the card height (was ~66%) once
/// the compact title block below is accounted for.
const posterCardAspectRatio = 0.58;

/// Poster card for VOD entries in the home grid.
class PosterCard extends StatelessWidget {
  const PosterCard({super.key, required this.entry, this.onTap});
  final MediaEntry entry;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: GlassCard(
        padding: EdgeInsets.zero,
        radius: MochiRadius.card,
        onTap: onTap ?? () => openPlayer(context, entry),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(17),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      PosterImage(url: entry.poster, title: entry.title),
                      // Lightweight translucent corner badge (v0.18):
                      // small play triangle + episode count. No big
                      // dark circle; tapping the poster opens detail.
                      Positioned(
                        right: 6,
                        bottom: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(
                              MochiRadius.badge,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.play_arrow_rounded,
                                color: Colors.white,
                                size: 12,
                              ),
                              if (entry.episodes.length > 1) ...[
                                const SizedBox(width: 2),
                                Text(
                                  '${entry.episodes.length}集',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                      if (entry.rating.isNotEmpty)
                        Positioned(
                          left: 6,
                          top: 6,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.45),
                              borderRadius: BorderRadius.circular(
                                MochiRadius.badge,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.star_rounded,
                                  size: 11,
                                  color: Color(0xFFE3C878),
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
            ),
            // Compact title block (v0.19): the cover gets the
            // height. Episode count already rides the corner
            // badge, so the subtitle is just group · year.
            Container(
              margin: const EdgeInsets.fromLTRB(4, 4, 4, 4),
              padding: const EdgeInsets.fromLTRB(7, 3, 7, 4),
              decoration: BoxDecoration(
                color: Color.lerp(
                  MochiColors.pairFor(entry.title).$2,
                  Theme.of(context).colorScheme.surface,
                  Theme.of(context).brightness == Brightness.dark ? 0.72 : 0.62,
                ),
                borderRadius: BorderRadius.circular(13),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    entry.title,
                    // Two lines (v0.20) so long titles stay
                    // readable; the Expanded cover above absorbs
                    // the extra line, grid cells keep their size.
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 13,
                      height: 1.15,
                    ),
                  ),
                  // Long titles take two lines; drop the
                  // group · year subtitle then so the cover
                  // keeps its v0.19 share of the card (the
                  // detail page still shows group/year).
                  if (entry.title.runes.length <= 9) ...[
                    const SizedBox(height: 1),
                    Text(
                      [
                        if (entry.remarks.isNotEmpty) entry.remarks,
                        entry.group,
                        if (entry.year.isNotEmpty) entry.year,
                        if (entry.area.isNotEmpty) entry.area,
                      ].join(' · '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10,
                        height: 1.15,
                        fontWeight: FontWeight.w500,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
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
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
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
                        color: Theme.of(context).colorScheme.onPrimaryContainer,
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
    );
  }
}
