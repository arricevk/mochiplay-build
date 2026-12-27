import 'dart:async';

import '../models.dart';
import 'm3u_parser.dart';
import 'source_diagnostic.dart';
import 'text_parser.dart';

/// Fetches remote text for a URL (injected so tests can simulate).
/// [headers] are the parent entry's anti-hotlink headers — nested
/// lists behind 防盗链 CDNs need the same UA/Referer as the stream.
typedef TextFetcher = Future<String> Function(
  String url,
  Map<String, String> headers,
);

class ExpandResult {
  const ExpandResult(
    this.entries,
    this.notes, {
    this.failures = const [],
    this.expandedLists = 0,
    this.addedChannels = 0,
  });
  final List<MediaEntry> entries;

  /// Short human notes only (counts, truncation) — never raw errors.
  final List<String> notes;

  /// Per-list failures/skips, categorised for the detail view.
  final List<FetchFailure> failures;
  final int expandedLists;
  final int addedChannels;

  int get failedCount => failures.where((f) => !f.isSkipped).length;
  int get skippedLocalCount => failures.where((f) => f.isSkipped).length;
}

/// Expands nested playlists: TVBox `lives` channels (and M3U rows) often
/// point at a remote `.m3u` *list* (e.g. iptv-org `zho.m3u`) instead of a
/// stream. Playing the list itself always fails, so such entries are
/// fetched and replaced by the real channels inside, grouped under the
/// original entry title. Depth ≤ 2, cycle-safe, capped per source.
///
/// v0.4: sibling lists are fetched concurrently (bounded), with a
/// progress callback so the UI can show 已展开 x/y.
class NestedExpander {
  static const maxEntriesPerSource = 5000;
  static const concurrency = 8;

  /// A URL that likely points at a playlist *list* rather than a stream.
  /// `.m3u8` is normally an HLS stream and is only treated as a list when
  /// the path hints at it; content sniffing makes the final call.
  static bool looksLikePlaylistUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      return false;
    }
    final path = uri.path.toLowerCase();
    if (path.endsWith('.m3u') || path.endsWith('.txt')) return true;
    if (path.endsWith('.m3u8') &&
        (path.contains('playlist') || path.contains('/list'))) {
      return true;
    }
    return false;
  }

  /// Content sniff: a channel list has #EXTINF rows; an HLS stream has
  /// #EXT-X-STREAM-INF / #EXT-X-TARGETDURATION instead.
  static bool looksLikeChannelList(String content) {
    final head = content.length > 20000 ? content.substring(0, 20000) : content;
    if (head.contains('#EXT-X-STREAM-INF') ||
        head.contains('#EXT-X-TARGETDURATION')) {
      return false;
    }
    return head.contains('#EXTINF') ||
        RegExp(r'^[^#\n]+[,$]https?://', multiLine: true).hasMatch(head);
  }

  static Future<ExpandResult> expand(
    List<MediaEntry> entries, {
    required TextFetcher fetch,
    int maxDepth = 2,
    int cap = maxEntriesPerSource,
    void Function(int done, int total)? onProgress,
  }) async {
    final notes = <String>[];
    final failures = <FetchFailure>[];
    var expandedLists = 0;
    var addedChannels = 0;
    var truncated = false;

    // Count top-level lists up front for progress reporting.
    final totalLists = entries
        .where((e) => looksLikePlaylistUrl(e.url.trim()))
        .length;
    var doneLists = 0;
    onProgress?.call(0, totalLists);

    // Simple semaphore so at most [concurrency] fetches run at once,
    // however deep the nesting goes.
    var running = 0;
    final waiters = <Completer<void>>[];
    Future<T> limited<T>(Future<T> Function() task) async {
      while (running >= concurrency) {
        final c = Completer<void>();
        waiters.add(c);
        await c.future;
      }
      running++;
      try {
        return await task();
      } finally {
        running--;
        if (waiters.isNotEmpty) waiters.removeAt(0).complete();
      }
    }

    Future<List<MediaEntry>> walk(
      MediaEntry entry,
      int depth,
      Set<String> seen,
    ) async {
      final url = entry.url.trim();
      if (depth < maxDepth &&
          looksLikePlaylistUrl(url) &&
          !seen.contains(url)) {
        // Publisher-local addresses (127.0.0.1:5266 …) can never work
        // on this phone: skip silently instead of erroring per entry.
        if (isLoopbackUrl(url)) {
          failures.add(
            FetchFailure(
              title: entry.title,
              url: url,
              kind: FetchFailureKind.localSkipped,
              raw: '本地地址，未发起请求',
            ),
          );
          if (depth == 0) {
            doneLists++;
            onProgress?.call(doneLists, totalLists);
          }
          return [entry];
        }
        // Percent-encoded / IDN hosts (%E6%88%91…live) must be
        // decoded + punycoded before the resolver sees them.
        final fetchUrl = normalizeHostUrl(url);
        try {
          final content = await limited(() => fetch(fetchUrl, entry.headers));
          if (depth == 0) {
            doneLists++;
            onProgress?.call(doneLists, totalLists);
          }
          if (looksLikeChannelList(content)) {
            final parsed = content.contains('#EXTINF')
                ? M3uParser.parse(
                    content,
                    sourceId: entry.sourceId,
                    base: Uri.parse(fetchUrl),
                  )
                : TextParser.parse(
                    content,
                    sourceId: entry.sourceId,
                    base: Uri.parse(fetchUrl),
                  );
            if (parsed.isNotEmpty) {
              expandedLists++;
              addedChannels += parsed.length;
              // Children expand concurrently too (semaphore bounds it).
              final childResults = await Future.wait([
                for (final ch in parsed)
                  walk(
                    ch.copyWith(
                      id: '${entry.id}::${ch.id}',
                      group: entry.title,
                      kind: MediaKind.live,
                      // Inherit the parent list's anti-hotlink headers;
                      // the child's own EXTVLCOPT/KODIPROP headers win.
                      headers: {...entry.headers, ...ch.headers},
                    ),
                    depth + 1,
                    {...seen, url, fetchUrl},
                  ),
              ]);
              return [for (final r in childResults) ...r];
            }
            failures.add(
              FetchFailure(
                title: entry.title,
                url: url,
                kind: FetchFailureKind.empty,
                raw: '列表为空，保留原条目',
              ),
            );
          }
          // HLS stream or unrecognised content: keep as a playable entry.
        } catch (e) {
          if (depth == 0) {
            doneLists++;
            onProgress?.call(doneLists, totalLists);
          }
          final (kind: kind, httpStatus: status) = classifyFetchError(e);
          failures.add(
            FetchFailure(
              title: entry.title,
              url: url,
              kind: kind,
              httpStatus: status,
              raw: e.toString(),
            ),
          );
        }
      }
      return [entry];
    }

    final results = await Future.wait([
      for (final entry in entries) walk(entry, 0, const {}),
    ]);
    final out = <MediaEntry>[];
    for (final r in results) {
      for (final e in r) {
        if (out.length >= cap) {
          truncated = true;
          break;
        }
        out.add(e);
      }
      if (truncated) break;
    }
    if (truncated) {
      notes.add('频道数已达上限 $cap 条，其余已截断（可在设置里调高上限）');
    }
    if (expandedLists > 0) {
      notes.add('展开 $expandedLists 个嵌套列表，得到 $addedChannels 个频道');
    }
    final failed = failures.where((f) => !f.isSkipped).length;
    final skipped = failures.length - failed;
    if (failed > 0) {
      notes.add('$failed 个嵌套列表抓取失败，已保留原条目');
    }
    if (skipped > 0) {
      notes.add('$skipped 个本地地址已跳过');
    }
    return ExpandResult(
      out,
      notes,
      failures: failures,
      expandedLists: expandedLists,
      addedChannels: addedChannels,
    );
  }
}
