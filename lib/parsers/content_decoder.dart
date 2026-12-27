import 'dart:convert';
import 'dart:io' show GZipCodec;

import 'package:fast_gbk/fast_gbk.dart';

/// Turns raw subscription bytes into text, tolerating the messy reality
/// of IPTV/VOD source files: gzip bodies, GBK/GB18030 encoding, UTF-16
/// BOMs, wrong Content-Type headers and stray BOMs.
class ContentDecoder {
  /// [contentType] is the HTTP Content-Type header value, if known.
  /// Returns the decoded text; never throws on malformed input.
  static String decode(List<int> bytes, {String? contentType}) {
    var data = bytes;
    // gzip magic
    if (data.length > 2 && data[0] == 0x1f && data[1] == 0x8b) {
      try {
        data = GZipCodec().decode(data);
      } catch (_) {
        // fall through with raw bytes
      }
    }
    if (data.isEmpty) return '';
    // UTF-16 BOMs
    if (data.length >= 2 && data[0] == 0xff && data[1] == 0xfe) {
      return _decodeUtf16(data, littleEndian: true);
    }
    if (data.length >= 2 && data[0] == 0xfe && data[1] == 0xff) {
      return _decodeUtf16(data, littleEndian: false);
    }
    final charset = _charsetOf(contentType) ?? _sniffCharset(data);
    if (charset != null &&
        (charset.contains('gbk') ||
            charset.contains('gb18030') ||
            charset.contains('gb2312'))) {
      return gbk.decode(data, allowMalformed: true);
    }
    try {
      return utf8.decode(data).replaceFirst('﻿', '');
    } on FormatException {
      // Not valid UTF-8: most Chinese source files are GBK at this point.
      final asGbk = gbk.decode(data, allowMalformed: true);
      final asUtf8 = utf8.decode(data, allowMalformed: true);
      // Pick whichever produced fewer replacement characters.
      return _replacements(asGbk) <= _replacements(asUtf8) ? asGbk : asUtf8;
    }
  }

  static int _replacements(String s) => '�'.allMatches(s).length;

  static String? _charsetOf(String? contentType) {
    if (contentType == null) return null;
    final m = RegExp(
      r'charset=([\w-]+)',
      caseSensitive: false,
    ).firstMatch(contentType);
    return m?.group(1)?.toLowerCase();
  }

  /// Look for `encoding="gbk"` / `charset=gbk` in the first bytes.
  static String? _sniffCharset(List<int> data) {
    final head = latin1.decode(data.take(1024).toList(), allowInvalid: true);
    final m = RegExp(
      r'(?:encoding|charset)\s*=\s*["\x27]?([\w-]+)',
      caseSensitive: false,
    ).firstMatch(head);
    return m?.group(1)?.toLowerCase();
  }

  static String _decodeUtf16(List<int> data, {required bool littleEndian}) {
    final units = <int>[];
    for (var i = 2; i + 1 < data.length; i += 2) {
      units.add(
        littleEndian
            ? data[i] | (data[i + 1] << 8)
            : (data[i] << 8) | data[i + 1],
      );
    }
    return String.fromCharCodes(units);
  }
}
