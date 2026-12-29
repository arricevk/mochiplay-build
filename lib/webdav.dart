import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

import 'services/user_source_http.dart' show sharedStrictClient;

/// A user-configured WebDAV server (also covers OpenList, which exposes
/// a WebDAV endpoint).
class WebDavServer {
  const WebDavServer({
    required this.id,
    required this.name,
    required this.url,
    this.username = '',
    this.password = '',
  });

  final String id;
  final String name;

  /// Base URL, e.g. https://dav.example.com/dav/ or an OpenList /dav root.
  final String url;
  final String username;
  final String password;

  Map<String, String> get authHeaders => username.isEmpty
      ? const {}
      : {
          'Authorization':
              'Basic ${base64Encode(utf8.encode('$username:$password'))}',
        };

  Map<String, dynamic> toJson({bool includePassword = true}) => {
    'id': id,
    'name': name,
    'url': url,
    'username': username,
    if (includePassword) 'password': password,
  };

  factory WebDavServer.fromJson(Map<String, dynamic> j) => WebDavServer(
    id: j['id']?.toString() ?? '',
    name: j['name']?.toString() ?? 'WebDAV',
    url: j['url']?.toString() ?? '',
    username: j['username']?.toString() ?? '',
    password: j['password']?.toString() ?? '',
  );
}

class WebDavEntry {
  const WebDavEntry({
    required this.name,
    required this.href,
    required this.isDirectory,
    this.size = 0,
    this.modified,
  });

  final String name;

  /// Absolute URL of the resource.
  final String href;
  final bool isDirectory;
  final int size;
  final DateTime? modified;

  static const videoExts = {
    'mp4',
    'mkv',
    'avi',
    'mov',
    'flv',
    'webm',
    'ts',
    'm4v',
    'wmv',
    'mpg',
    'mpeg',
    'rmvb',
    '3gp',
  };
  static const subtitleExts = {'srt', 'ass', 'ssa', 'vtt'};

  String get ext {
    final dot = name.lastIndexOf('.');
    return dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  }

  bool get isVideo => videoExts.contains(ext);
  bool get isSubtitle => subtitleExts.contains(ext);

  String get baseName {
    final dot = name.lastIndexOf('.');
    return dot < 0 ? name : name.substring(0, dot);
  }

  String get sizeLabel {
    if (size <= 0) return '';
    if (size < 1024 * 1024) return '${(size / 1024).toStringAsFixed(0)} KB';
    if (size < 1024 * 1024 * 1024) {
      return '${(size / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(size / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }
}

/// Minimal WebDAV client: PROPFIND browsing + recursive search.
class WebDavClient {
  WebDavClient(this.server, {this.extraHeaders = const {}, http.Client? client})
    : _client = client ?? sharedStrictClient;

  final WebDavServer server;
  final Map<String, String> extraHeaders;

  /// Shared strict pool (网络/内存复查): `request.send()` used to
  /// create+close a fresh client per PROPFIND, so a recursive
  /// search (up to 60 dirs, same host) paid up to 60 TLS
  /// handshakes; now it pays one and reuses it (90s idle).
  final http.Client _client;

  Map<String, String> get _headers => {
    ...extraHeaders,
    ...server.authHeaders,
    'Depth': '1',
    'Content-Type': 'application/xml; charset=utf-8',
  };

  static const _propfindBody = '''<?xml version="1.0" encoding="utf-8"?>
<propfind xmlns="DAV:"><prop>
<displayname/><resourcetype/><getcontentlength/><getlastmodified/>
</prop></propfind>''';

  Future<List<WebDavEntry>> list(String url) async {
    final uri = Uri.parse(url);
    final request = http.Request('PROPFIND', uri)
      ..headers.addAll(_headers)
      ..body = _propfindBody;
    final streamed = await _client
        .send(request)
        .timeout(const Duration(seconds: 30));
    final resp = await http.Response.fromStream(streamed);
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      throw Exception('认证失败（HTTP ${resp.statusCode}），请检查账号密码');
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw Exception('WebDAV 请求失败：HTTP ${resp.statusCode}');
    }
    return parseMultistatus(
      utf8.decode(resp.bodyBytes, allowMalformed: true),
      uri,
    );
  }

  /// Recursive search (breadth-first, capped) for files matching [query].
  Future<List<WebDavEntry>> search(
    String query, {
    int maxDirs = 60,
    int maxResults = 100,
  }) async {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return const [];
    final results = <WebDavEntry>[];
    final queue = <String>[server.url];
    var visited = 0;
    while (queue.isNotEmpty &&
        visited < maxDirs &&
        results.length < maxResults) {
      final dir = queue.removeAt(0);
      visited++;
      List<WebDavEntry> entries;
      try {
        entries = await list(dir);
      } catch (_) {
        continue;
      }
      for (final e in entries) {
        if (e.isDirectory) {
          queue.add(e.href);
        } else if (e.name.toLowerCase().contains(q)) {
          results.add(e);
          if (results.length >= maxResults) break;
        }
      }
    }
    return results;
  }

  static List<WebDavEntry> parseMultistatus(String xmlBody, Uri requestUri) {
    final doc = XmlDocument.parse(xmlBody);
    final entries = <WebDavEntry>[];
    for (final response in _elementsNamed(doc, 'response')) {
      final hrefText = _childNamed(response, 'href')?.innerText.trim() ?? '';
      if (hrefText.isEmpty) continue;
      final href = requestUri.resolve(hrefText).toString();
      // Skip the directory itself (first response usually echoes the URL).
      if (_sameUrl(href, requestUri.toString())) continue;

      final prop = _elementsNamed(response, 'prop').firstOrNull;
      final isDir =
          (prop != null && _elementsNamed(prop, 'collection').isNotEmpty) ||
          href.endsWith('/');
      var name =
          (prop == null
              ? null
              : _childNamed(prop, 'displayname')?.innerText.trim()) ??
          '';
      if (name.isEmpty) {
        final segments = Uri.parse(href).pathSegments
            .where((s) => s.isNotEmpty)
            .toList();
        name = segments.isEmpty ? href : Uri.decodeComponent(segments.last);
      }
      final size =
          int.tryParse(
            (prop == null
                    ? null
                    : _childNamed(prop, 'getcontentlength')?.innerText) ??
                '',
          ) ??
          0;
      final modified = DateTime.tryParse(
        (prop == null
                ? null
                : _childNamed(prop, 'getlastmodified')?.innerText) ??
            '',
      );
      entries.add(
        WebDavEntry(
          name: name,
          href: href,
          isDirectory: isDir,
          size: size,
          modified: modified,
        ),
      );
    }
    entries.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return entries;
  }

  static bool _sameUrl(String a, String b) {
    String norm(String u) => u.endsWith('/') ? u.substring(0, u.length - 1) : u;
    return norm(Uri.decodeFull(a)) == norm(Uri.decodeFull(b));
  }

  /// Find a same-name subtitle next to a video in the same directory listing.
  static WebDavEntry? matchSubtitle(
    WebDavEntry video,
    List<WebDavEntry> siblings,
  ) {
    for (final e in siblings) {
      if (e.isSubtitle && e.baseName == video.baseName) return e;
    }
    // Loose match: subtitle name starts with the video base name
    // (e.g. movie.zh.srt next to movie.mkv).
    for (final e in siblings) {
      if (e.isSubtitle && e.baseName.startsWith(video.baseName)) return e;
    }
    return null;
  }
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}

/// Namespace-agnostic element lookup (servers variously use d:, D: or
/// no prefix for DAV elements).
Iterable<XmlElement> _elementsNamed(XmlNode root, String localName) => root
    .descendants
    .whereType<XmlElement>()
    .where((e) => e.name.local == localName);

XmlElement? _childNamed(XmlElement parent, String localName) {
  for (final child in parent.childElements) {
    if (child.name.local == localName) return child;
  }
  return null;
}
