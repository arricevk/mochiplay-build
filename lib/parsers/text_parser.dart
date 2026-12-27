import '../models.dart';
import 'url_normalizer.dart';

/// Parser for plain-text channel lists, the other de-facto IPTV format:
///
/// ```
/// 央视,#genre#
/// CCTV-1,https://example.com/cctv1.m3u8
/// CCTV-2$https://example.com/cctv2.m3u8
/// https://example.com/standalone.m3u8
/// ```
///
/// Also tolerates `名称 URL`, markdown links, `【分组】` headers and
/// `url|User-Agent=…` header suffixes.
class TextParser {
  static final _urlRe = RegExp(
    r'(?:(?:https?|ftp|rtmp|rtsps?|udp|rtp|srt|mms|thunder|qqdl|flashget|ed2k)://'
    r'|magnet:\?|(?<![\w/])//(?=[\w.-]+\.))'
    r'[^\s"'
    "'"
    r'<>]+',
    caseSensitive: false,
  );

  static bool looksLikeText(String content) {
    var hits = 0;
    for (final line in content.split(RegExp(r'\r?\n')).take(60)) {
      final t = line.trim();
      if (t.isEmpty) continue;
      if (t.toLowerCase().endsWith(',#genre#') ||
          t.toLowerCase().endsWith(r'$#genre#')) {
        return true;
      }
      if (_urlRe.hasMatch(t)) hits++;
    }
    return hits >= 2;
  }

  static List<MediaEntry> parse(
    String content, {
    String sourceId = '',
    Uri? base,
  }) {
    final entries = <MediaEntry>[];
    var group = '直播';
    for (final rawLine in content.split(RegExp(r'\r?\n'))) {
      var line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final lower = line.toLowerCase();
      if (lower.endsWith(',#genre#') || lower.endsWith(r'$#genre#')) {
        group = line.substring(0, line.length - 8).trim();
        if (group.isEmpty) group = '直播';
        continue;
      }
      // 【分组】 or [分组] header
      final bracket = RegExp(r'^[【\[](.+)[】\]]$').firstMatch(line);
      if (bracket != null) {
        group = bracket.group(1)!.trim();
        continue;
      }
      final urlMatch = _urlRe.firstMatch(line);
      if (urlMatch == null) {
        // A lone short line is probably a group header.
        if (line.length <= 20 && !line.contains(',')) group = line;
        continue;
      }
      var url = urlMatch.group(0)!;
      // Strip trailing punctuation that is not part of the URL.
      url = url.replaceAll(RegExp(r'[,;）)\]]+$'), '');
      var title = line
          .substring(0, urlMatch.start)
          .replaceAll(RegExp(r'[\s,\$|：:]+$'), '')
          .trim();
      // markdown [title](url)
      final md = RegExp(r'^\[(.+)\]\($').firstMatch(title);
      if (md != null) title = md.group(1)!.trim();
      // url|Header=value|Header2=value suffix
      final headers = <String, String>{};
      final pipe = url.indexOf('|');
      if (pipe > 0) {
        for (final part in url.substring(pipe + 1).split('|')) {
          final eq = part.indexOf('=');
          if (eq > 0) {
            headers[part.substring(0, eq).trim()] = Uri.decodeComponent(
              part.substring(eq + 1).trim(),
            );
          }
        }
        url = url.substring(0, pipe);
      }
      // thunder:// wrappers, //host, Chinese/spaces in the address.
      url = normalizePlayUrl(url);
      // name$url form: title may still contain the name before '$'
      if (title.isEmpty) title = _titleFromUrl(url);
      entries.add(
        MediaEntry(
          id: '$sourceId|$title|$url',
          title: title,
          url: url,
          kind: MediaKind.live,
          group: group,
          sourceId: sourceId,
          headers: headers,
        ),
      );
    }
    return entries;
  }

  static String _titleFromUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.pathSegments.isEmpty) return url;
    final last = Uri.decodeComponent(uri.pathSegments.last);
    return last.isEmpty ? uri.host : last;
  }
}
