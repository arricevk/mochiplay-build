import 'package:xml/xml.dart';

import '../models.dart';

/// Parser for XMLTV electronic programme guides.
///
/// Produces programmes keyed by channel id; the app attaches them to live
/// channels via the M3U `tvg-id` attribute.
class XmltvParser {
  static bool looksLikeXmltv(String content) =>
      content.contains('<tv') && content.contains('<programme');

  /// channelId -> sorted programmes
  static Map<String, List<EpgProgram>> parse(String content) {
    final doc = XmlDocument.parse(content);
    final result = <String, List<EpgProgram>>{};
    for (final node in doc.descendants.whereType<XmlElement>().where(
      (e) => e.name.local == 'programme',
    )) {
      final channel = node.getAttribute('channel') ?? '';
      final start = parseXmltvTime(node.getAttribute('start') ?? '');
      final stop = parseXmltvTime(node.getAttribute('stop') ?? '');
      if (channel.isEmpty || start == null || stop == null) continue;
      String childText(String name) {
        for (final c in node.childElements) {
          if (c.name.local == name) return c.innerText.trim();
        }
        return '';
      }

      final title = childText('title');
      final desc = childText('desc');
      result
          .putIfAbsent(channel, () => [])
          .add(
            EpgProgram(
              channelId: channel,
              title: title.isEmpty ? '节目' : title,
              start: start,
              stop: stop,
              description: desc,
            ),
          );
    }
    for (final list in result.values) {
      list.sort((a, b) => a.start.compareTo(b.start));
    }
    return result;
  }

  /// XMLTV timestamps look like `20261226193000 +0800`.
  static DateTime? parseXmltvTime(String raw) {
    final m = RegExp(
      r'^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})?\s*([+-]\d{4})?',
    ).firstMatch(raw.trim());
    if (m == null) return null;
    var dt = DateTime.utc(
      int.parse(m.group(1)!),
      int.parse(m.group(2)!),
      int.parse(m.group(3)!),
      int.parse(m.group(4)!),
      int.parse(m.group(5)!),
      int.parse(m.group(6) ?? '0'),
    );
    final tz = m.group(7);
    if (tz != null) {
      final sign = tz.startsWith('-') ? -1 : 1;
      final hours = int.parse(tz.substring(1, 3));
      final mins = int.parse(tz.substring(3, 5));
      dt = dt.subtract(Duration(minutes: sign * (hours * 60 + mins)));
    }
    return dt.toLocal();
  }
}
