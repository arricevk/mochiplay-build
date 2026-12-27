import 'models.dart';

/// Episode line （线路） grouping for the 选集 UI (v0.17).
///
/// Sources deliver multi-line episode lists in three shapes:
///
/// 1. Stacked by flag: every line's episodes are concatenated into
///    one list, each episode carrying its play-source [Episode.flag]
///    (MacCMS `$$$` sources via site/spider engines). Group by flag.
/// 2. Stacked without flags: the same episode-number sequence simply
///    repeats (第01–12集， then 01–12 again, then 1–12). Detected by
///    a repeated name-number sequence and split into unnamed lines.
/// 3. Already merged: one episode per number, backup lines in
///    [Episode.alternates]. The tabs are 主线路 + 备用线路 k, and a
///    backup line's episode list is constructed from the alternates.
///
/// Pure logic only — no Flutter — so it is unit-testable and shared
/// by the detail 选集 area, the player 选集 sheet and the batch
/// download picker. Items always keep their index into the original
/// episode list, so existing play/download callbacks keep working
/// with global indices.

/// One episode inside an [EpisodeLine].
class EpisodeLineItem {
  const EpisodeLineItem({
    required this.episode,
    required this.index,
    required this.position,
  });

  /// The episode to play/download. For backup lines built from
  /// alternates this is a constructed episode whose [Episode.url]
  /// is that line's address (the other lines become its alternates);
  /// otherwise it is the original episode object.
  final Episode episode;

  /// Index into the original (ungrouped) episode list.
  final int index;

  /// 0-based position within its line.
  final int position;
}

/// One play line: a named, ordered episode list.
class EpisodeLine {
  const EpisodeLine({
    required this.name,
    required this.items,
    this.alternateIndex,
  });

  final String name;
  final List<EpisodeLineItem> items;

  /// Non-null when this line comes from [Episode.alternates] merging:
  /// 0 is the main line, k > 0 is backup line k, matching the
  /// player's per-episode line index (`episode.lines[k]`). Null for
  /// flag/repeat lines, whose episodes are distinct list entries.
  final int? alternateIndex;

  int get count => items.length;

  /// Tab label, e.g. `线路A·12集`.
  String get tabLabel => '$name·${items.length}集';

  bool get isAlternateLine => alternateIndex != null;
}

/// A 1-based episode range tab (`1-50`, `51-100`, …) used to fold
/// long lines. [start] is a 0-based position, [end] exclusive.
class EpisodeRange {
  const EpisodeRange(this.start, this.end);

  final int start;
  final int end;

  String get label => '${start + 1}-$end';
}

/// Episodes per range tab; lines longer than this get range tabs.
const int episodeRangeSize = 50;

/// Range tabs for a line of [count] episodes. Always returns at
/// least one range; the UI only shows tabs when
/// `count > episodeRangeSize`.
List<EpisodeRange> episodeRanges(int count, {int size = episodeRangeSize}) {
  if (count <= 0) return const [EpisodeRange(0, 0)];
  return [
    for (var start = 0; start < count; start += size)
      EpisodeRange(start, start + size > count ? count : start + size),
  ];
}

/// Range-tab start (0-based position) containing [position].
int rangeStartForPosition(int position, {int size = episodeRangeSize}) =>
    position <= 0 ? 0 : (position ~/ size) * size;

/// Group [episodes] into play lines (see library doc). Always
/// returns at least one line for a non-empty list; a plain
/// single-line list returns one line holding every episode.
List<EpisodeLine> groupEpisodeLines(List<Episode> episodes) {
  if (episodes.isEmpty) return const [];

  final byFlag = _groupByFlag(episodes);
  if (byFlag != null) return byFlag;

  final runs = _repeatRuns(episodes);
  if (runs != null) {
    return [
      for (var r = 0; r < runs.length; r++)
        EpisodeLine(
          name: '线路${r + 1}',
          items: [
            for (var p = 0; p < runs[r].length; p++)
              EpisodeLineItem(
                episode: episodes[runs[r][p]],
                index: runs[r][p],
                position: p,
              ),
          ],
        ),
    ];
  }

  return _alternateLines(episodes);
}

/// Which line tab represents the currently playing episode:
/// [alternateIndex] in alternates mode, else the line containing
/// [episodeIndex] (0 when not found).
int episodeLineIndexFor(
  List<EpisodeLine> lines, {
  required int episodeIndex,
  int alternateIndex = 0,
}) {
  if (lines.isEmpty) return 0;
  if (lines.first.isAlternateLine) {
    return alternateIndex.clamp(0, lines.length - 1);
  }
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].items.any((item) => item.index == episodeIndex)) return i;
  }
  return 0;
}

/// Position of the episode with global [episodeIndex] inside
/// [line], or -1 when the line does not contain it.
int positionInLine(EpisodeLine line, int episodeIndex) =>
    line.items.indexWhere((item) => item.index == episodeIndex);

/// The item in [line] that corresponds to the currently playing
/// episode — used to keep the current episode number when switching
/// line tabs. Matches by episode number first (names like 第01集 /
/// 01 / 1 all parse to 1), then by normalized name, then by
/// [currentPosition] clamped into the line.
EpisodeLineItem? matchedItemInLine(
  EpisodeLine line, {
  required Episode current,
  required int currentPosition,
}) {
  if (line.items.isEmpty) return null;
  final number = episodeNumberOf(current.name);
  if (number != null) {
    EpisodeLineItem? best;
    for (final item in line.items) {
      if (episodeNumberOf(item.episode.name) != number) continue;
      if (best == null ||
          (item.position - currentPosition).abs() <
              (best.position - currentPosition).abs()) {
        best = item;
      }
    }
    if (best != null) return best;
  }
  final name = _normalizeName(current.name);
  if (name.isNotEmpty) {
    for (final item in line.items) {
      if (_normalizeName(item.episode.name) == name) return item;
    }
  }
  return line.items[currentPosition.clamp(0, line.items.length - 1)];
}

/// Episode number parsed from a name: 第01集 / 第1话 / 第十二集 /
/// EP03 / 01 / 1 all yield their number; names without an episode
/// number （播放， 正片， …) yield null.
int? episodeNumberOf(String name) {
  final text = _halfWidth(name.trim());
  if (text.isEmpty) return null;

  // 第12集 / 第12话 / 第12期 / 第十二集 …
  final di = RegExp(r'第\s*([0-9]+|[零〇一二三四五六七八九十百]+)\s*[集话期回]').firstMatch(text);
  if (di != null) return _parseNumberToken(di.group(1)!);

  // EP03 / E03 / ep.3
  final ep = RegExp(r'^[Ee][Pp]?\.?\s*([0-9]+)').firstMatch(text);
  if (ep != null) return int.parse(ep.group(1)!);

  // Bare number, optionally with a suffix: 01, 1, 12上, 03v2 …
  final bare = RegExp(r'^([0-9]+)(?:\s|集|话|期|上|下|中|v|V|$)').firstMatch(text);
  if (bare != null) return int.parse(bare.group(1)!);

  // Trailing number after a separator: 全集-12, S01E12 handled above.
  final tail = RegExp(r'[-_.\s]([0-9]+)$').firstMatch(text);
  if (tail != null) return int.parse(tail.group(1)!);

  return null;
}

/// Flag grouping, or null when flags do not describe stacked lines
/// (all same/empty, or every episode carrying a unique flag, which
/// is a per-episode parse flag rather than a line name).
List<EpisodeLine>? _groupByFlag(List<Episode> episodes) {
  final order = <String>[];
  final grouped = <String, List<int>>{};
  for (var i = 0; i < episodes.length; i++) {
    final flag = episodes[i].flag.trim();
    if (!grouped.containsKey(flag)) {
      grouped[flag] = [];
      order.add(flag);
    }
    grouped[flag]!.add(i);
  }
  if (order.length < 2) return null;
  if (order.length == episodes.length && episodes.length > 4) return null;
  return [
    for (final flag in order)
      EpisodeLine(
        name: flag.isEmpty ? '未命名线路' : flag,
        items: [
          for (var p = 0; p < grouped[flag]!.length; p++)
            EpisodeLineItem(
              episode: episodes[grouped[flag]![p]],
              index: grouped[flag]![p],
              position: p,
            ),
        ],
      ),
  ];
}

/// Split a flag-less stacked list where the episode-number sequence
/// restarts. Returns runs of global indices, or null when the
/// sequence never convincingly repeats (a lone trailing repeat —
/// e.g. a recap named 第1集 at the end — does not split).
List<List<int>>? _repeatRuns(List<Episode> episodes) {
  final keys = [for (final ep in episodes) episodeNumberOf(ep.name)];
  final runs = <List<int>>[];
  var start = 0;
  for (var i = 1; i < episodes.length; i++) {
    // Anchor on the run's first numbered episode, so a leading
    // unnumbered special does not hide the restart.
    var anchor = start;
    while (anchor < i && keys[anchor] == null) {
      anchor++;
    }
    if (anchor >= i || keys[i] != keys[anchor]) continue;
    if (i - anchor < 2) continue;
    if (!_sequenceRepeats(keys, anchor, i)) continue;
    runs.add([for (var j = start; j < i; j++) j]);
    start = i;
  }
  if (runs.isEmpty) return null;
  runs.add([for (var j = start; j < episodes.length; j++) j]);
  return runs;
}

/// Whether the number sequence from [next] repeats the one from
/// [start] for at least two numbered episodes. Unnumbered names
/// （特别篇 etc.) must line up positionally but do not count.
bool _sequenceRepeats(List<int?> keys, int start, int next) {
  var matched = 0;
  for (var j = 0; next + j < keys.length && start + j < next; j++) {
    if (keys[start + j] != keys[next + j]) break;
    if (keys[start + j] != null) matched++;
    if (matched >= 2) return true;
  }
  return false;
}

/// Main + backup lines for an already-merged list. With no
/// alternates anywhere this is the single plain line.
List<EpisodeLine> _alternateLines(List<Episode> episodes) {
  var maxLines = 1;
  for (final ep in episodes) {
    if (ep.lines.length > maxLines) maxLines = ep.lines.length;
  }
  final flag = episodes.first.flag.trim();
  EpisodeLineItem item(int index, int position, int line) {
    final ep = episodes[index];
    if (line == 0) {
      return EpisodeLineItem(episode: ep, index: index, position: position);
    }
    final urls = ep.lines;
    return EpisodeLineItem(
      episode: Episode(
        name: ep.name,
        url: urls[line],
        alternates: [
          for (var k = 0; k < urls.length; k++)
            if (k != line) urls[k],
        ],
        headers: ep.headers,
        flag: ep.flag,
        needsResolve: ep.needsResolve,
      ),
      index: index,
      position: position,
    );
  }

  return [
    for (var line = 0; line < maxLines; line++)
      EpisodeLine(
        name: line == 0 ? (flag.isEmpty ? '主线路' : flag) : '备用线路 $line',
        alternateIndex: line,
        items: () {
          final items = <EpisodeLineItem>[];
          for (var i = 0; i < episodes.length; i++) {
            if (episodes[i].lines.length > line) {
              items.add(item(i, items.length, line));
            }
          }
          return items;
        }(),
      ),
  ];
}

String _normalizeName(String name) =>
    _halfWidth(name).replaceAll(RegExp(r'\s+'), '').toLowerCase();

String _halfWidth(String text) => String.fromCharCodes(
  text.codeUnits.map((c) => c >= 0xFF10 && c <= 0xFF19 ? c - 0xFF10 + 0x30 : c),
);

int? _parseNumberToken(String token) {
  final arabic = int.tryParse(token);
  if (arabic != null) return arabic;
  const digits = {
    '零': 0,
    '〇': 0,
    '一': 1,
    '二': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };
  var result = 0;
  var pending = 0;
  var seen = false;
  for (final ch in token.split('')) {
    if (digits.containsKey(ch)) {
      pending = digits[ch]!;
      seen = true;
    } else if (ch == '十') {
      result += (pending == 0 ? 1 : pending) * 10;
      pending = 0;
      seen = true;
    } else if (ch == '百') {
      result += (pending == 0 ? 1 : pending) * 100;
      pending = 0;
      seen = true;
    } else {
      return null;
    }
  }
  return seen ? result + pending : null;
}

/// One auto-rotation step to another play line (v0.22).
class LineRotationTarget {
  const LineRotationTarget({
    required this.lineIndex,
    required this.line,
    required this.item,
  });

  /// Index into the grouped lines list.
  final int lineIndex;
  final EpisodeLine line;

  /// The item on that line matching the current episode.
  final EpisodeLineItem item;

  String get lineName => line.name;
}

/// Next untried line to auto-rotate to when the current line
/// cannot play (v0.22): lines after the current one first, then
/// wrapping to earlier untried lines; every line is offered at
/// most once per [triedLineIndexes] set, so rotation always
/// terminates. Lines whose matching episode has an empty address
/// or the exact same address as the current episode are skipped
/// (trying them cannot change the outcome). Returns null when
/// there is no other line to try.
LineRotationTarget? nextUntriedLine({
  required List<EpisodeLine> lines,
  required int currentEpisodeIndex,
  int currentAlternateIndex = 0,
  required Set<int> triedLineIndexes,
  String currentUrl = '',
}) {
  if (lines.length <= 1) return null;
  final currentTab = episodeLineIndexFor(
    lines,
    episodeIndex: currentEpisodeIndex,
    alternateIndex: currentAlternateIndex,
  );
  final currentLine = lines[currentTab];
  final currentPosition = positionInLine(currentLine, currentEpisodeIndex);
  final currentItem = currentPosition >= 0
      ? currentLine.items[currentPosition]
      : (currentLine.items.isEmpty ? null : currentLine.items.first);
  if (currentItem == null) return null;
  for (var step = 1; step < lines.length; step++) {
    final idx = (currentTab + step) % lines.length;
    if (triedLineIndexes.contains(idx)) continue;
    final line = lines[idx];
    final item = matchedItemInLine(
      line,
      current: currentItem.episode,
      currentPosition: currentPosition < 0 ? 0 : currentPosition,
    );
    if (item == null) continue;
    final url = item.episode.url.trim();
    if (url.isEmpty) continue;
    if (currentUrl.isNotEmpty && url == currentUrl.trim()) continue;
    return LineRotationTarget(lineIndex: idx, line: line, item: item);
  }
  return null;
}
