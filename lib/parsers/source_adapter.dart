import 'dart:convert';

import '../models.dart';
import 'json_catalog_parser.dart';
import 'm3u_parser.dart';
import 'text_parser.dart';
import 'xml_catalog_parser.dart';
import 'xmltv_parser.dart';

/// Result of parsing one subscription source payload, with diagnostics
/// so the UI can explain exactly what was recognised (or why not).
class ParsedSource {
  const ParsedSource({
    this.entries = const [],
    this.epg = const {},
    this.formatLabel = '未知格式',
    this.notes = const [],
    this.sites = const [],
    this.parses = const [],
    this.warehouses = const [],
    this.epgUrls = const [],
    this.extras = const TvBoxConfigExtras(),
  });
  final List<MediaEntry> entries;

  /// channelId -> programmes (only for XMLTV sources)
  final Map<String, List<EpgProgram>> epg;
  final String formatLabel;
  final List<String> notes;
  final List<VodSite> sites;
  final List<ParseInterface> parses;

  /// Multi-warehouse config: sub-configs to fetch and merge.
  final List<WarehouseRef> warehouses;
  List<String> get warehouseUrls => [for (final w in warehouses) w.url];
  final List<String> epgUrls;

  /// Top-level proxy/rules/doh/headers (inline + pending
  /// string-URL external refs; see TvBoxConfigExtras).
  final TvBoxConfigExtras extras;
}

/// Format auto-detection + parsing. Detection is content-based (the
/// URL extension and Content-Type are only hints), and every parser is
/// tolerant of dirty data. When nothing matches, a [FormatException]
/// describes what the content looked like.
class SourceAdapters {
  static ParsedSource parse(
    String content, {
    required String sourceId,
    required Uri url,
    SourceType hint = SourceType.auto,
  }) {
    var text = content.replaceFirst('﻿', '');
    // Some TVBox configs are distributed base64-encoded.
    final decoded = _tryBase64(text);
    if (decoded != null) text = decoded;

    ParsedSource byType(SourceType t) => switch (t) {
      SourceType.m3u => ParsedSource(
        entries: M3uParser.parse(text, sourceId: sourceId, base: url),
        formatLabel: 'M3U 直播列表',
      ),
      SourceType.text => ParsedSource(
        entries: TextParser.parse(text, sourceId: sourceId, base: url),
        formatLabel: '文本频道列表',
      ),
      SourceType.jsonCatalog || SourceType.tvbox => _json(text, sourceId, url),
      SourceType.xmlCatalog => ParsedSource(
        entries: XmlCatalogParser.parse(text, sourceId: sourceId),
        formatLabel: 'XML 点播',
      ),
      SourceType.xmltv => ParsedSource(
        epg: XmltvParser.parse(text),
        formatLabel: 'XMLTV 节目单',
      ),
      _ => throw FormatException('不支持的源类型: $t'),
    };

    if (hint != SourceType.auto && hint != SourceType.asset) {
      return byType(hint);
    }

    final trimmed = text.trimLeft();
    if (XmltvParser.looksLikeXmltv(text)) return byType(SourceType.xmltv);
    if (JsonCatalogParser.looksLikeJson(text)) {
      try {
        final result = _json(text, sourceId, url);
        if (result.entries.isNotEmpty || result.notes.isNotEmpty) {
          return result;
        }
      } on FormatException {
        // fall through to other formats
      }
    }
    if (XmlCatalogParser.looksLikeXmlCatalog(text)) {
      final result = byType(SourceType.xmlCatalog);
      if (result.entries.isNotEmpty) return result;
    }
    if (M3uParser.looksLikeM3u(text)) return byType(SourceType.m3u);
    if (TextParser.looksLikeText(text)) return byType(SourceType.text);
    // Last resort: try everything, keep the best result.
    for (final t in [
      SourceType.m3u,
      SourceType.text,
      SourceType.jsonCatalog,
      SourceType.xmlCatalog,
    ]) {
      try {
        final result = byType(t);
        if (result.entries.isNotEmpty) return result;
      } catch (_) {
        // keep trying
      }
    }
    throw FormatException(
      '无法识别订阅格式。内容开头：${_preview(trimmed)}'
      '（支持 M3U、文本列表、JSON/MacCMS、TVBox 配置、XML 点播、XMLTV）',
    );
  }

  static ParsedSource _json(String text, String sourceId, Uri url) {
    final r = JsonCatalogParser.parseDetailed(
      text,
      sourceId: sourceId,
      baseUrl: url.toString(),
    );
    return ParsedSource(
      entries: r.entries,
      formatLabel: r.formatLabel,
      notes: r.notes,
      sites: r.sites,
      parses: r.parses,
      warehouses: r.warehouses,
      epgUrls: r.epgUrls,
      extras: r.extras,
    );
  }

  static String _preview(String text) {
    final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return flat.length <= 80 ? flat : '${flat.substring(0, 80)}…';
  }

  static String? _tryBase64(String text) {
    final compact = text.replaceAll(RegExp(r'\s'), '');
    if (compact.length < 100 || compact.length % 4 != 0) return null;
    if (!RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(compact)) return null;
    try {
      final decoded = utf8.decode(base64Decode(compact));
      final head = decoded.trimLeft();
      if (head.startsWith('{') || head.startsWith('#EXTM3U')) return decoded;
    } catch (_) {
      return null;
    }
    return null;
  }
}
