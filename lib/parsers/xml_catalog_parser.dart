import 'package:xml/xml.dart';

import '../models.dart';

/// Parser for XML VOD catalogs:
/// - MacCMS XML API (rss/list/video with dd play-url elements)
/// - RSS/Atom feeds with media enclosures.
class XmlCatalogParser {
  static bool looksLikeXmlCatalog(String content) {
    final head = content.trimLeft();
    if (!head.startsWith('<')) return false;
    return head.contains('<rss') ||
        head.contains('<feed') ||
        head.contains('<video') ||
        content.contains('<vod_') ||
        content.contains('<dd');
  }

  static List<MediaEntry> parse(String content, {String sourceId = ''}) {
    final doc = XmlDocument.parse(content);
    final entries = <MediaEntry>[];

    // MacCMS <video> items
    for (final video in doc.findAllElements('video')) {
      String text(String tag) =>
          video.findElements(tag).firstOrNull?.innerText.trim() ?? '';
      final title = text('name');
      if (title.isEmpty) continue;
      final perSource = <List<Episode>>[];
      for (final dd in video.findAllElements('dd')) {
        final eps = <Episode>[];
        for (final part in dd.innerText.split('#')) {
          final seg = part.trim();
          if (seg.isEmpty) continue;
          final dollar = seg.indexOf(r'$');
          if (dollar > 0) {
            final url = seg.substring(dollar + 1).trim();
            if (url.contains('://')) {
              eps.add(Episode(name: seg.substring(0, dollar).trim(), url: url));
            }
          } else if (seg.contains('://')) {
            eps.add(Episode(name: '播放', url: seg));
          }
        }
        if (eps.isNotEmpty) perSource.add(eps);
      }
      if (perSource.isEmpty) continue;
      final primary = perSource.first;
      final episodes = [
        for (var i = 0; i < primary.length; i++)
          Episode(
            name: primary[i].name,
            url: primary[i].url,
            alternates: [
              for (final other in perSource.skip(1))
                if (i < other.length) other[i].url,
            ],
          ),
      ];
      final poster = text('pic');
      entries.add(
        MediaEntry(
          id: '$sourceId|$title|${episodes.first.url}',
          title: title,
          url: episodes.first.url,
          poster: poster.isEmpty ? null : poster,
          group: text('type').isEmpty ? '点播' : text('type'),
          sourceId: sourceId,
          description: text('des').replaceAll(RegExp(r'<[^>]+>'), ''),
          year: text('year'),
          episodes: episodes,
        ),
      );
    }
    if (entries.isNotEmpty) return entries;

    // RSS / Atom items with enclosures or media:content
    for (final item in [
      ...doc.findAllElements('item'),
      ...doc.findAllElements('entry'),
    ]) {
      final title =
          item.findElements('title').firstOrNull?.innerText.trim() ?? '';
      String? url;
      for (final enc in item.findAllElements('enclosure')) {
        url = enc.getAttribute('url');
        if (url != null && url.contains('://')) break;
      }
      if (url == null || !url.contains('://')) {
        for (final el in item.descendants.whereType<XmlElement>()) {
          if (el.name.local == 'content' || el.name.local == 'link') {
            final u = el.getAttribute('url') ?? el.getAttribute('href');
            if (u != null &&
                RegExp(
                  r'\.(m3u8|mp4|mkv|flv|mpd)(\?|$)',
                  caseSensitive: false,
                ).hasMatch(u)) {
              url = u;
              break;
            }
          }
        }
      }
      if (title.isEmpty || url == null || !url.contains('://')) continue;
      entries.add(
        MediaEntry(
          id: '$sourceId|$title|$url',
          title: title,
          url: url,
          group: '订阅节目',
          sourceId: sourceId,
          episodes: [Episode(name: '播放', url: url)],
        ),
      );
    }
    return entries;
  }
}
