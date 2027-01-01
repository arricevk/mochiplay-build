import 'dart:convert';

import 'package:flutter/services.dart';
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

/// Open [entry] in the player (resolving / cross-source
/// searching first when it has no playable address yet).
/// The returned future completes only after the player route
/// is popped (or resolution fails / is cancelled), so callers
/// can snapshot browsing context before the tap and restore
/// it on return — playback failure must not lose the 点播
/// category the user came from.
Future<void> openPlayer(
  BuildContext context,
  MediaEntry entry, {
  String? externalSubtitleUrl,
  Map<String, String> externalSubtitleHeaders = const {},
}) async {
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
    await _resolveThenOpen(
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
  // Media3 second engine (opt-in): one direct/HLS episode in
  // the native ExoPlayer activity. Anything it cannot own —
  // resolve/pan lines, external subtitles, launch failure —
  // falls through to the mpv PlayerPage below.
  if (_tryOpenMedia3(
    context,
    entry,
    externalSubtitleUrl: externalSubtitleUrl,
    externalSubtitleHeaders: externalSubtitleHeaders,
  )) {
    return;
  }
  prewarmEntryPlayback(context, entry);
  await Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => PlayerPage(
        entry: entry,
        externalSubtitleUrl: externalSubtitleUrl,
        externalSubtitleHeaders: externalSubtitleHeaders,
      ),
    ),
  );
}

/// Launch the Media3 activity when the user picked that kernel
/// and a directly playable episode exists. Returns true when a
/// launch was attempted (async failure then falls back to the
/// mpv PlayerPage); false means the caller proceeds with mpv.
bool _tryOpenMedia3(
  BuildContext context,
  MediaEntry entry, {
  String? externalSubtitleUrl,
  Map<String, String> externalSubtitleHeaders = const {},
}) {
  try {
    final settings = context.read<AppState>().settings;
    if (settings.playerEngine != 'media3') return false;
    if (entry.isAction || !entry.hasPlayableAddress) return false;
    // External subtitles are an mpv PlayerPage feature.
    if (externalSubtitleUrl != null && externalSubtitleUrl.isNotEmpty) {
      return false;
    }
    Episode? episode;
    for (final ep in entry.playableEpisodes) {
      final url = ep.url.trim();
      // needsResolve / pan-share lines are not direct streams:
      // only mpv's resolve pipeline can play those.
      if (url.isEmpty || ep.needsResolve || ep.isPanShare) continue;
      if (!url.startsWith('http://') && !url.startsWith('https://')) {
        continue;
      }
      episode = ep;
      break;
    }
    if (episode == null) return false;
    final headers = {
      ...settings.networkHeaders,
      ...entry.headers,
      ...episode.headers,
    };
    final epName = episode.name.trim();
    final title = epName.isEmpty || epName == '播放'
        ? entry.title
        : '${entry.title} · $epName';
    const channel = MethodChannel('mochiplay/media3');
    channel
        .invokeMethod<bool>('play', {
          'url': episode.url.trim(),
          'title': title,
          'headers': jsonEncode(headers),
        })
        .then((ok) {
          if (ok == true || !context.mounted) return;
          _media3Fallback(
            context,
            entry,
            externalSubtitleUrl: externalSubtitleUrl,
            externalSubtitleHeaders: externalSubtitleHeaders,
          );
        })
        .catchError((Object _) {
          if (!context.mounted) return;
          _media3Fallback(
            context,
            entry,
            externalSubtitleUrl: externalSubtitleUrl,
            externalSubtitleHeaders: externalSubtitleHeaders,
          );
        });
    return true;
  } catch (_) {
    // No AppState in this subtree, etc.: mpv path proceeds.
    return false;
  }
}

void _media3Fallback(
  BuildContext context,
  MediaEntry entry, {
  String? externalSubtitleUrl,
  Map<String, String> externalSubtitleHeaders = const {},
}) {
  ScaffoldMessenger.of(context)
      .showSnackBar(const SnackBar(content: Text('Media3 启动失败，已回退 mpv')));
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
/// parallel with navigation. Called only from [openPlayer]:
/// v0.28.57 also warmed on card pointer-down, but scrolling
/// produces pointer-downs too — speculative detail fetches
/// occupied the serial jar queue ahead of the real tap and
/// made 起播 slower, so intent warming was reverted in v0.28.58.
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
    await openPlayer(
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
      child: GlassCard(
        padding: EdgeInsets.zero,
        radius: MochiRadius.card,
        onTap: onTap ?? () async => openPlayer(context, entry),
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
        onTap: onTap ?? () async => openPlayer(context, entry),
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
