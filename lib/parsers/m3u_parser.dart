import '../models.dart';
import 'header_utils.dart';
import 'url_normalizer.dart';

/// Tolerant parser for M3U / M3U8 playlist subscription sources.
///
/// Handles the dirty variants found in the wild: attributes with double
/// quotes, single quotes or no quotes, any attribute order, missing
/// comma/title in #EXTINF, CRLF, blank lines, `#EXTGRP`, `#EXTVLCOPT`
/// headers, `url|User-Agent=…` suffixes, `url$备注` suffixes and
/// relative stream URLs (resolved against [base] when given).
class M3uParser {
  static bool looksLikeM3u(String content) {
    final head = content.trimLeft();
    return head.startsWith('#EXTM3U') || head.contains('#EXTINF');
  }

  static final _attrRe = RegExp(
    r"""([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s,]+))""",
  );

  static List<MediaEntry> parse(
    String content, {
    String sourceId = '',
    Uri? base,
  }) {
    final entries = <MediaEntry>[];
    String? pendingTitle;
    String? pendingGroup;
    String? pendingLogo;
    String? pendingTvgId;
    var pendingHeaders = <String, String>{};
    String? currentGroup;

    void reset() {
      pendingTitle = null;
      pendingGroup = null;
      pendingLogo = null;
      pendingTvgId = null;
      pendingHeaders = {};
    }

    for (final rawLine in content.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXTINF')) {
        reset();
        final comma = _titleCommaIndex(line);
        final meta = comma >= 0 ? line.substring(0, comma) : line;
        var title = comma >= 0 ? line.substring(comma + 1).trim() : '';
        for (final m in _attrRe.allMatches(meta)) {
          final key = m.group(1)!.toLowerCase();
          final value = (m.group(2) ?? m.group(3) ?? m.group(4) ?? '').trim();
          switch (key) {
            case 'tvg-id':
              pendingTvgId = value;
            case 'tvg-logo':
            case 'logo':
              pendingLogo = value;
            case 'group-title':
            case 'group':
              pendingGroup = value;
            case 'tvg-name':
              if (title.isEmpty) title = value;
            case 'http-user-agent':
              pendingHeaders['User-Agent'] = value;
            case 'http-referrer':
            case 'http-referer':
              pendingHeaders['Referer'] = value;
          }
        }
        pendingTitle = title;
      } else if (line.startsWith('#EXTGRP:')) {
        currentGroup = line.substring('#EXTGRP:'.length).trim();
      } else if (line.startsWith('#EXTVLCOPT:')) {
        final opt = line.substring('#EXTVLCOPT:'.length);
        final eq = opt.indexOf('=');
        if (eq > 0) {
          final k = opt.substring(0, eq).trim().toLowerCase();
          final v = opt.substring(eq + 1).trim();
          if (k == 'http-user-agent') pendingHeaders['User-Agent'] = v;
          if (k == 'http-referrer' || k == 'http-referer') {
            pendingHeaders['Referer'] = v;
          }
          if (k == 'http-cookie') pendingHeaders['Cookie'] = v;
        }
      } else if (line.startsWith('#KODIPROP:')) {
        final opt = line.substring('#KODIPROP:'.length);
        final eq = opt.indexOf('=');
        if (eq > 0 && opt.substring(0, eq).contains('stream_headers')) {
          for (final pair in opt.substring(eq + 1).split('&')) {
            final e = pair.indexOf('=');
            if (e > 0) {
              pendingHeaders[HeaderUtils.canonicalName(
                    Uri.decodeComponent(pair.substring(0, e)),
                  )] =
                  Uri.decodeComponent(pair.substring(e + 1));
            }
          }
        }
      } else if (line.startsWith('#')) {
        continue;
      } else {
        // Skip junk lines that cannot be a stream URL.
        if (!line.contains('://') &&
            !line.startsWith('/') &&
            !line.toLowerCase().startsWith('magnet:') &&
            !looksLikeDomainUrl(line.split('|').first) &&
            !RegExp(
              r'\.(m3u8|mp4|mkv|flv|mpd|ts)(\?|\$|\||$)',
              caseSensitive: false,
            ).hasMatch(line)) {
          continue;
        }
        final (cleanUrl, suffixHeaders) = HeaderUtils.splitUrlSuffix(line);
        var url = cleanUrl;
        final headers = {
          ...pendingHeaders,
          ...suffixHeaders,
        };
        if (base != null &&
            !url.contains('://') &&
            !url.startsWith('//') &&
            !looksLikeDomainUrl(url)) {
          url = base.resolve(url).toString();
        }
        // thunder:// wrappers, //host, bare domains, Chinese/spaces.
        url = normalizePlayUrl(url);
        final title = (pendingTitle == null || pendingTitle!.isEmpty)
            ? _titleFromUrl(url)
            : pendingTitle!;
        final group = (pendingGroup == null || pendingGroup!.isEmpty)
            ? (currentGroup ?? '直播')
            : pendingGroup!;
        // Same channel listed again = backup line, not a new channel.
        final dupIndex = entries.indexWhere(
          (e) => e.title == title && e.group == group && e.url != url,
        );
        if (dupIndex >= 0) {
          final dup = entries[dupIndex];
          final ep = dup.playableEpisodes.first;
          entries[dupIndex] = dup.copyWith(
            headers: {...dup.headers, ...headers},
            episodes: [
              Episode(
                name: ep.name,
                url: ep.url,
                alternates: [...ep.alternates, url],
              ),
            ],
          );
          reset();
          continue;
        }
        entries.add(
          MediaEntry(
            id: '$sourceId|${pendingTvgId ?? title}|$url',
            title: title,
            url: url,
            kind: MediaKind.live,
            poster: (pendingLogo == null || pendingLogo!.isEmpty)
                ? null
                : normalizePlayUrl(pendingLogo!),
            group: group,
            sourceId: sourceId,
            tvgId: (pendingTvgId == null || pendingTvgId!.isEmpty)
                ? null
                : pendingTvgId,
            headers: headers,
          ),
        );
        reset();
      }
    }
    return entries;
  }

  static int _titleCommaIndex(String line) {
    var inDouble = false;
    var inSingle = false;
    for (var i = 0; i < line.length; i++) {
      final c = line[i];
      if (c == '"' && !inSingle) inDouble = !inDouble;
      if (c == "'" && !inDouble) inSingle = !inSingle;
      if (c == ',' && !inDouble && !inSingle) return i;
    }
    return -1;
  }

  static String _titleFromUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.pathSegments.isEmpty) return url;
    final last = Uri.decodeComponent(uri.pathSegments.last);
    return last.isEmpty ? uri.host : last;
  }
}
