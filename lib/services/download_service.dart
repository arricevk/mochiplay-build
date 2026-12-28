import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../app_state.dart';
import '../models.dart';
import '../parsers/url_normalizer.dart';
import 'playback_fallback.dart';
import 'quality.dart';
import 'sniff_service.dart';
import 'user_source_http.dart';

/// Offline downloads / cache (v0.15).
///
/// Flow: enqueue → resolve the episode to a direct stream through the
/// same [PlaybackFallbackChain] the player uses (site play() → user
/// parses interfaces → page scrape; the WebView stage only runs when
/// the caller passes a sniffer, since it needs UI) → download either
/// as HLS (segments + localized AES-128 keys + rewritten offline
/// playlist) or as a plain file with Range resume.
///
/// Downloads run on the main isolate; an Android foreground service
/// (DownloadService.kt, channel `mochiplay/downloads`) keeps the
/// process alive and shows a progress notification with
/// pause/resume/cancel actions. If the app is killed anyway, tasks
/// are persisted (SharedPreferences JSON) and unfinished ones come
/// back paused and resumable — HLS skips segments already on disk,
/// files continue from the `.part` length via Range.
///
/// DRM-encrypted streams (SAMPLE-AES / Widevine / FairPlay /
/// PlayReady key formats, DASH manifests) and live playlists (no
/// EXT-X-ENDLIST) are rejected with a clear error, never faked.
enum DownloadStatus {
  queued,
  resolving,
  downloading,
  paused,
  failed,
  completed,
}

enum DownloadKind { unknown, hls, file }

extension DownloadStatusLabel on DownloadStatus {
  String get label => switch (this) {
    DownloadStatus.queued => '等待中',
    DownloadStatus.resolving => '解析中',
    DownloadStatus.downloading => '下载中',
    DownloadStatus.paused => '已暂停',
    DownloadStatus.failed => '下载失败',
    DownloadStatus.completed => '已完成',
  };
}

class DownloadException implements Exception {
  const DownloadException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// True for spider local-proxy addresses (`http://127.0.0.1:9978/
/// proxy?…`, go-proxy lines): loopback host + `/proxy` path (or the
/// mainstream 9978 port). These are NOT ordinary direct links: the
/// bytes are produced by jar code in-process, the address dies
/// with the spider instance/process, and Range support depends on
/// the host slicing (see SpiderJarEngine). Downloads treat them
/// specially (v0.22): readable errors, direct-link fallback, and
/// re-resolve instead of trusting a persisted proxy address.
bool isSpiderLocalProxyUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    return false;
  }
  final host = uri.host.toLowerCase();
  final loopback = host == '127.0.0.1' || host == 'localhost' || host == '::1';
  if (!loopback) return false;
  return uri.path.toLowerCase().contains('/proxy') || uri.port == 9978;
}

/// The direct (non-proxy) address nested inside a spider proxy
/// URL's query (`?url=https%3A%2F%2F…`, also `link/src/target/u`,
/// possibly double-encoded), or null when the proxy address is
/// opaque (params are spider-internal ids). Used to fall back to
/// a direct download when the local proxy cannot serve.
String? directUrlFromSpiderProxy(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return null;
  for (final key in const ['url', 'link', 'src', 'target', 'u']) {
    var value = uri.queryParameters[key]?.trim() ?? '';
    if (value.isEmpty) continue;
    // Double-encoded nested address: https%3A%2F%2F… (starts
    // with "http" but has no literal :// yet).
    if (!value.contains('://') && value.contains('%')) {
      try {
        value = Uri.decodeComponent(value);
      } catch (_) {
        continue;
      }
    }
    final inner = Uri.tryParse(value);
    if (inner != null &&
        (inner.scheme == 'http' || inner.scheme == 'https') &&
        inner.host.isNotEmpty &&
        !isSpiderLocalProxyUrl(value)) {
      return value;
    }
  }
  return null;
}

/// Readable failure for a local-proxy download, with the next
/// step the user can actually take.
String spiderProxyFailureMessage(Object error) {
  final raw = error is DownloadException ? error.message : error.toString();
  final brief = raw.length > 120 ? '${raw.substring(0, 120)}…' : raw;
  return '本地代理（spider/go 代理）下载失败：$brief。'
      '可换一条非代理线路下载，或先播放一次该线路再重试';
}

/// Streaming HTTP response abstraction so tests can fake the network.
class DownloadResponse {
  const DownloadResponse({
    required this.statusCode,
    required this.headers,
    required this.body,
  });
  final int statusCode;

  /// Lower-cased header names.
  final Map<String, String> headers;
  final Stream<List<int>> body;

  String? get contentType => headers['content-type'];
}

abstract class DownloadHttpClient {
  Future<DownloadResponse> get(
    Uri uri, {
    Map<String, String> headers = const {},
  });
}

class HttpDownloadClient implements DownloadHttpClient {
  // User-source streams: tolerate bad certs like playback
  // (mpv tls-verify=no); credentials never go through here.
  HttpDownloadClient([http.Client? client])
    : _client = client ?? createUserSourceClient();
  final http.Client _client;

  @override
  Future<DownloadResponse> get(
    Uri uri, {
    Map<String, String> headers = const {},
  }) async {
    final req = http.Request('GET', uri)..headers.addAll(headers);
    final resp = await _client.send(req).timeout(const Duration(seconds: 30));
    return DownloadResponse(
      statusCode: resp.statusCode,
      headers: resp.headers.map((k, v) => MapEntry(k.toLowerCase(), v)),
      body: resp.stream,
    );
  }
}

/// Bridge to the Android foreground service + platform helpers.
/// No-op defaults keep tests and non-Android runs working.
abstract class DownloadPlatformBridge {
  Future<String?> downloadDir();
  Future<bool> isWifi();
  Future<void> requestNotificationPermission();

  /// True when the foreground service actually started (v0.24:
  /// a background start can be refused by Android 12+; callers
  /// must roll back their running flag on false).
  Future<bool> startForeground(String title, String text, int percent);
  Future<void> updateForeground(String title, String text, int percent);
  Future<void> stopForeground();

  /// Notification actions: 'pauseAll' | 'resumeAll' | 'cancelAll'.
  set onNotificationAction(void Function(String action)? handler);

  /// Native foreground-service state changes (timeout/start
  /// failure). Default no-op for test fakes.
  set onForegroundStateChanged(void Function(bool running)? handler) {}
}

class MethodChannelDownloadBridge implements DownloadPlatformBridge {
  MethodChannelDownloadBridge() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onNotificationAction') {
        _handler?.call(call.arguments?.toString() ?? '');
      } else if (call.method == 'onForegroundStateChanged') {
        // Native FGS timeout / start failure (v0.24): tell the
        // service layer so its running flag cannot wedge true.
        final args = call.arguments;
        final running = args is Map && args['running'] == true;
        _foregroundHandler?.call(running);
      }
    });
  }

  static const _channel = MethodChannel('mochiplay/downloads');
  void Function(String action)? _handler;
  void Function(bool running)? _foregroundHandler;

  @override
  set onNotificationAction(void Function(String action)? handler) =>
      _handler = handler;

  @override
  set onForegroundStateChanged(void Function(bool running)? handler) =>
      _foregroundHandler = handler;

  Future<T?> _invoke<T>(String method, [Object? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } catch (_) {
      return null; // not Android / not registered: degrade silently
    }
  }

  @override
  Future<String?> downloadDir() => _invoke<String>('getDownloadDir');

  @override
  Future<bool> isWifi() async => await _invoke<bool>('isWifi') ?? true;

  @override
  Future<void> requestNotificationPermission() async =>
      _invoke<void>('requestNotificationPermission');

  @override
  Future<bool> startForeground(String title, String text, int percent) async =>
      await _invoke<bool>('startForeground', {
        'title': title,
        'text': text,
        'percent': percent,
      }) ??
      false;

  @override
  Future<void> updateForeground(String title, String text, int percent) async =>
      _invoke<void>('updateForeground', {
        'title': title,
        'text': text,
        'percent': percent,
      });

  @override
  Future<void> stopForeground() async => _invoke<void>('stopForeground');
}

/// Resolve an episode to a direct stream (injected; the default
/// factory below builds the player's fallback chain from AppState).
typedef EpisodeStreamResolver = Future<ResolvedStream> Function(
  MediaEntry entry,
  Episode episode,
);

/// Build the download resolver from [state]: site play() → parses
/// interfaces → page scrape, exactly like playback. [webViewSniff]
/// is optional because it opens UI; the player wiring may pass one.
EpisodeStreamResolver downloadResolverFor(
  AppState state, {
  WebViewSniffer? webViewSniff,
}) {
  return (entry, episode) {
    final site = state.allSites
        .where((s) => s.key == entry.siteKey)
        .firstOrNull;
    final sniff = SniffService();
    final chain = PlaybackFallbackChain(
      sitePlay: site == null
          ? null
          : () => state.siteClient(site).play(entry, episode),
      panResolver: state.resolvePanEpisode,
      panEpisode: episode,
      parses: state.parseInterfaces,
      parseResolver: state.resolveViaParse,
      scrapePage: (pageUrl) async {
        final result = await sniff.staticScrape(
          pageUrl,
          fetch: state.fetchPage,
          extraHeaders: {...entry.headers, ...episode.headers},
        );
        return result.hits;
      },
      webViewSniff: webViewSniff,
    );
    return chain.resolve(
      rawUrl: episode.url,
      flag: episode.flag,
      needsResolve: episode.needsResolve,
    );
  };
}

class DownloadTask {
  DownloadTask({
    required this.id,
    required this.entryId,
    required this.title,
    required this.episodeName,
    required this.episodeIndex,
    required this.sourceUrl,
    required this.dirName,
    this.poster,
    this.entryJson = const {},
    this.episodeJson = const {},
    this.resolvedUrl = '',
    this.headers = const {},
    this.kind = DownloadKind.unknown,
    this.status = DownloadStatus.queued,
    this.error = '',
    this.totalBytes = 0,
    this.downloadedBytes = 0,
    this.totalSegments = 0,
    this.doneSegments = 0,
    this.localPath = '',
    this.waitingWifi = false,
    this.qualityName = '',
    this.maxHeight,
    this.actualHeight,
    DateTime? createdAt,
  }) : createdAt = createdAt ?? DateTime.now();

  final String id;
  final String entryId;
  final String title;
  final String episodeName;
  final int episodeIndex;
  final String? poster;

  /// Raw episode address as enqueued (may be a play page).
  final String sourceUrl;

  /// Directory (under the downloads root) holding this task's files.
  final String dirName;
  final Map<String, dynamic> entryJson;
  final Map<String, dynamic> episodeJson;
  final DateTime createdAt;

  String resolvedUrl;
  Map<String, String> headers;
  DownloadKind kind;
  DownloadStatus status;
  String error;
  int totalBytes;
  int downloadedBytes;
  int totalSegments;
  int doneSegments;

  /// Final playable path: media file, or offline `index.m3u8`
  /// (or `master.m3u8` when a separate audio rendition exists).
  String localPath;
  bool waitingWifi;

  /// Download clarity chosen at enqueue (v0.16): label + height
  /// cap (null = highest). [actualHeight] records the tier that
  /// was really downloaded (single-bitrate sources report theirs).
  String qualityName;
  int? maxHeight;
  int? actualHeight;

  /// Transient, not persisted.
  double speedBps = 0;

  bool get isActive =>
      status == DownloadStatus.downloading ||
      status == DownloadStatus.resolving;
  bool get isFinished => status == DownloadStatus.completed;

  double? get progress {
    if (status == DownloadStatus.completed) return 1;
    if (kind == DownloadKind.hls && totalSegments > 0) {
      return (doneSegments / totalSegments).clamp(0, 1);
    }
    if (totalBytes > 0) return (downloadedBytes / totalBytes).clamp(0, 1);
    return null;
  }

  Duration? get eta {
    if (!isActive || speedBps <= 0) return null;
    if (kind == DownloadKind.hls) {
      if (doneSegments <= 0 || totalSegments <= doneSegments) return null;
      final avgSegBytes = downloadedBytes / doneSegments;
      final remain = avgSegBytes * (totalSegments - doneSegments);
      return Duration(seconds: (remain / speedBps).ceil());
    }
    if (totalBytes <= downloadedBytes) return null;
    return Duration(
      seconds: ((totalBytes - downloadedBytes) / speedBps).ceil(),
    );
  }

  /// Entry the existing PlayerPage can open offline: same entry id
  /// (so history / resume position match), episode URL is the local
  /// file. `file:` passes normalizePlayUrl untouched and is not a
  /// play page, so the player opens it directly in mpv, no proxy.
  MediaEntry offlineEntry() {
    final uri = Uri.file(localPath).toString();
    return MediaEntry(
      id: entryId,
      title: title,
      url: uri,
      kind: MediaKind.vod,
      poster: poster,
      group: '离线下载',
      episodes: [Episode(name: episodeName, url: uri)],
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'entryId': entryId,
    'title': title,
    'episodeName': episodeName,
    'episodeIndex': episodeIndex,
    'poster': poster,
    'sourceUrl': sourceUrl,
    'dirName': dirName,
    'entryJson': entryJson,
    'episodeJson': episodeJson,
    'resolvedUrl': resolvedUrl,
    'headers': headers,
    'kind': kind.name,
    'status': status.name,
    'error': error,
    'totalBytes': totalBytes,
    'downloadedBytes': downloadedBytes,
    'totalSegments': totalSegments,
    'doneSegments': doneSegments,
    'localPath': localPath,
    'qualityName': qualityName,
    'maxHeight': maxHeight,
    'actualHeight': actualHeight,
    'createdAt': createdAt.millisecondsSinceEpoch,
  };

  factory DownloadTask.fromJson(Map<String, dynamic> j) {
    DownloadStatus status = DownloadStatus.values.firstWhere(
      (s) => s.name == j['status'],
      orElse: () => DownloadStatus.paused,
    );
    // A task that was mid-flight when the process died comes back
    // paused and resumable, never silently "downloading".
    if (status == DownloadStatus.downloading ||
        status == DownloadStatus.resolving ||
        status == DownloadStatus.queued) {
      status = DownloadStatus.paused;
    }
    return DownloadTask(
      id: j['id']?.toString() ?? '',
      entryId: j['entryId']?.toString() ?? '',
      title: j['title']?.toString() ?? '未命名',
      episodeName: j['episodeName']?.toString() ?? '播放',
      episodeIndex: (j['episodeIndex'] as num?)?.toInt() ?? 0,
      poster: j['poster']?.toString(),
      sourceUrl: j['sourceUrl']?.toString() ?? '',
      dirName: j['dirName']?.toString() ?? '',
      entryJson: j['entryJson'] is Map
          ? (j['entryJson'] as Map).cast<String, dynamic>()
          : const {},
      episodeJson: j['episodeJson'] is Map
          ? (j['episodeJson'] as Map).cast<String, dynamic>()
          : const {},
      resolvedUrl: j['resolvedUrl']?.toString() ?? '',
      headers: j['headers'] is Map
          ? (j['headers'] as Map).map(
              (k, v) => MapEntry(k.toString(), v.toString()),
            )
          : const {},
      kind: DownloadKind.values.firstWhere(
        (k) => k.name == j['kind'],
        orElse: () => DownloadKind.unknown,
      ),
      status: status,
      error: j['error']?.toString() ?? '',
      totalBytes: (j['totalBytes'] as num?)?.toInt() ?? 0,
      downloadedBytes: (j['downloadedBytes'] as num?)?.toInt() ?? 0,
      totalSegments: (j['totalSegments'] as num?)?.toInt() ?? 0,
      doneSegments: (j['doneSegments'] as num?)?.toInt() ?? 0,
      localPath: j['localPath']?.toString() ?? '',
      qualityName: j['qualityName']?.toString() ?? '',
      maxHeight: (j['maxHeight'] as num?)?.toInt(),
      actualHeight: (j['actualHeight'] as num?)?.toInt(),
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        (j['createdAt'] as num?)?.toInt() ?? 0,
      ),
    );
  }
}

String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / 1048576).toStringAsFixed(1)} MB';
  }
  return '${(bytes / 1073741824).toStringAsFixed(2)} GB';
}

String formatSpeed(double bps) =>
    bps <= 0 ? '' : '${formatBytes(bps.round())}/s';

String formatEta(Duration? eta) {
  if (eta == null) return '';
  if (eta.inSeconds < 60) return '约 ${eta.inSeconds} 秒';
  if (eta.inMinutes < 60) return '约 ${eta.inMinutes} 分钟';
  return '约 ${eta.inHours} 小时 ${eta.inMinutes % 60} 分钟';
}

class _RunControl {
  bool pauseRequested = false;
  bool deleteRequested = false;

  /// All in-flight response streams (HLS segment workers share one
  /// control, so pause must abort every one of them).
  final Set<StreamSubscription<List<int>>> subscriptions = {};
  final Set<Completer<void>> streamDones = {};

  void abortStream() {
    for (final sub in subscriptions.toList()) {
      sub.cancel();
    }
    subscriptions.clear();
    for (final done in streamDones.toList()) {
      if (!done.isCompleted) done.complete();
    }
    streamDones.clear();
  }
}

/// One downloadable resource referenced by a media playlist.
class HlsResource {
  const HlsResource({
    required this.remoteUri,
    required this.localName,
    this.byteRange,
  });
  final Uri remoteUri;

  /// File name inside the task directory (relative, may contain /).
  final String localName;

  /// `bytes=start-end` Range value from EXT-X-BYTERANGE, if any.
  final String? byteRange;
}

/// A parsed media playlist: rewritten offline text plus everything
/// that must be downloaded for it to play.
class HlsMediaPlan {
  const HlsMediaPlan({
    required this.rewrittenPlaylist,
    required this.segments,
    required this.keysAndMaps,
  });
  final String rewrittenPlaylist;

  /// Media segments in playlist order.
  final List<HlsResource> segments;

  /// EXT-X-KEY / EXT-X-MAP resources (deduped by remote URI).
  final List<HlsResource> keysAndMaps;
}

class HlsVariant {
  const HlsVariant({
    required this.uri,
    required this.bandwidth,
    this.audioGroup = '',
    this.width,
    this.height,
  });
  final Uri uri;
  final int bandwidth;
  final String audioGroup;
  final int? width;
  final int? height;
}

Map<String, String> _parseAttrs(String s) {
  final out = <String, String>{};
  final re = RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)');
  for (final m in re.allMatches(s)) {
    var v = m.group(2)!;
    if (v.startsWith('"') && v.endsWith('"')) v = v.substring(1, v.length - 1);
    out[m.group(1)!] = v;
  }
  return out;
}

String _extOf(Uri uri, String fallback) {
  final seg = uri.path.split('/').last;
  final dot = seg.lastIndexOf('.');
  if (dot <= 0) return fallback;
  final ext = seg.substring(dot + 1).toLowerCase();
  return RegExp(r'^[a-z0-9]{2,5}$').hasMatch(ext) ? ext : fallback;
}

bool _isDrmKeyFormat(String? keyFormat) {
  if (keyFormat == null || keyFormat.isEmpty || keyFormat == 'identity') {
    return false;
  }
  final f = keyFormat.toLowerCase();
  return f.contains('widevine') ||
      f.contains('fairplay') ||
      f.contains('playready') ||
      f.contains('streamingkeydelivery') ||
      f.contains('com.microsoft') ||
      f.contains('urn:uuid:edef8ba9') || // Widevine UUID
      f.contains('urn:uuid:9a04f079') || // PlayReady UUID
      f.contains('urn:uuid:94ce86fb'); // FairPlay UUID
}

/// Reject DRM key declarations anywhere in a playlist. AES-128 and
/// NONE are downloadable; SAMPLE-AES and friends are not.
void assertNoDrm(String playlistText) {
  for (final raw in playlistText.split('\n')) {
    final line = raw.trim();
    if (!line.startsWith('#EXT-X-KEY') &&
        !line.startsWith('#EXT-X-SESSION-KEY')) {
      continue;
    }
    final attrs = _parseAttrs(line.substring(line.indexOf(':') + 1));
    final method = (attrs['METHOD'] ?? '').toUpperCase();
    if (_isDrmKeyFormat(attrs['KEYFORMAT']) ||
        (method.isNotEmpty && method != 'NONE' && method != 'AES-128')) {
      throw DownloadException(
        '该流使用 DRM 加密（METHOD=$method'
        '${attrs['KEYFORMAT'] != null ? '，KEYFORMAT=${attrs['KEYFORMAT']}' : ''}），'
        '不支持下载',
      );
    }
  }
}

/// Variants of a master playlist, highest bandwidth first.
List<HlsVariant> parseMasterVariants(String text, Uri base) {
  final lines = text.split('\n').map((l) => l.trim()).toList();
  final variants = <HlsVariant>[];
  for (var i = 0; i < lines.length; i++) {
    if (!lines[i].startsWith('#EXT-X-STREAM-INF')) continue;
    final attrs = _parseAttrs(lines[i].substring(lines[i].indexOf(':') + 1));
    for (var j = i + 1; j < lines.length; j++) {
      if (lines[j].isEmpty || lines[j].startsWith('#')) continue;
      final res = RegExp(r'^(\d+)x(\d+)$')
          .firstMatch((attrs['RESOLUTION'] ?? '').trim());
      variants.add(
        HlsVariant(
          uri: base.resolve(lines[j]),
          bandwidth:
              int.tryParse(attrs['BANDWIDTH'] ?? '') ??
              int.tryParse(attrs['AVERAGE-BANDWIDTH'] ?? '') ??
              0,
          audioGroup: attrs['AUDIO'] ?? '',
          width: res == null ? null : int.tryParse(res.group(1)!),
          height: res == null ? null : int.tryParse(res.group(2)!),
        ),
      );
      break;
    }
  }
  variants.sort((a, b) => b.bandwidth.compareTo(a.bandwidth));
  return variants;
}

/// Separate audio rendition URI for [groupId] in a master playlist.
Uri? parseAudioRendition(String text, Uri base, String groupId) {
  if (groupId.isEmpty) return null;
  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (!line.startsWith('#EXT-X-MEDIA')) continue;
    final attrs = _parseAttrs(line.substring(line.indexOf(':') + 1));
    if (attrs['TYPE'] == 'AUDIO' &&
        attrs['GROUP-ID'] == groupId &&
        (attrs['URI'] ?? '').isNotEmpty) {
      return base.resolve(attrs['URI']!);
    }
  }
  return null;
}

/// Parse + rewrite a media playlist for offline use. Segment, key
/// and init-map URIs become relative local names under [prefix]
/// ('' for the main rendition, 'audio/' for a separate audio one).
/// Throws [DownloadException] for live playlists and DRM.
HlsMediaPlan planMediaPlaylist(String text, Uri base, {String prefix = ''}) {
  assertNoDrm(text);
  if (!text.contains('#EXT-X-ENDLIST')) {
    throw const DownloadException('这是直播流（无结束标记），不支持下载');
  }
  final segments = <HlsResource>[];
  final keysAndMaps = <HlsResource>[];
  final localByRemote = <String, String>{};
  final out = <String>[];
  var keyCount = 0;
  var mapCount = 0;
  String? pendingByteRange;
  var byteRangeOffset = 0;

  String localize(Uri remote, String localName) {
    final existing = localByRemote[remote.toString()];
    if (existing != null) return existing;
    final name = '$prefix$localName';
    localByRemote[remote.toString()] = name;
    keysAndMaps.add(HlsResource(remoteUri: remote, localName: name));
    return name;
  }

  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('#EXT-X-KEY')) {
      final attrs = _parseAttrs(line.substring(line.indexOf(':') + 1));
      final uri = attrs['URI'];
      if (uri != null && uri.isNotEmpty) {
        final remote = base.resolve(uri);
        final local = localize(remote, 'key_${keyCount++}.bin');
        // Keep METHOD/IV exactly; only the URI goes local.
        out.add(
          line.replaceFirst('URI="$uri"', 'URI="${local.split('/').last}"'),
        );
      } else {
        out.add(line);
      }
    } else if (line.startsWith('#EXT-X-MAP')) {
      final attrs = _parseAttrs(line.substring(line.indexOf(':') + 1));
      final uri = attrs['URI'];
      if (uri != null && uri.isNotEmpty) {
        final remote = base.resolve(uri);
        final local = localize(
          remote,
          'init_${mapCount++}.${_extOf(remote, 'mp4')}',
        );
        var rewritten = line.replaceFirst(
          'URI="$uri"',
          'URI="${local.split('/').last}"',
        );
        // A BYTERANGE on the map is kept: mpv applies it to the
        // local file, and we download the whole init file.
        out.add(rewritten);
      } else {
        out.add(line);
      }
    } else if (line.startsWith('#EXT-X-BYTERANGE')) {
      // The segment file will contain exactly this range, so the
      // tag itself is dropped from the offline playlist.
      final spec = line.substring(line.indexOf(':') + 1).trim();
      final parts = spec.split('@');
      final length = int.tryParse(parts.first) ?? 0;
      final start = parts.length > 1
          ? (int.tryParse(parts[1]) ?? byteRangeOffset)
          : byteRangeOffset;
      if (length > 0) {
        pendingByteRange = 'bytes=$start-${start + length - 1}';
        byteRangeOffset = start + length;
      }
    } else if (line.startsWith('#')) {
      out.add(line);
    } else {
      final remote = base.resolve(line);
      final index = segments.length;
      final name =
          '${prefix}seg_${index.toString().padLeft(5, '0')}.'
          '${_extOf(remote, 'ts')}';
      segments.add(
        HlsResource(
          remoteUri: remote,
          localName: name,
          byteRange: pendingByteRange,
        ),
      );
      pendingByteRange = null;
      out.add(name.split('/').last);
    }
  }
  if (segments.isEmpty) {
    throw const DownloadException('播放列表里没有可下载的分片');
  }
  return HlsMediaPlan(
    rewrittenPlaylist: '${out.join('\n')}\n',
    segments: segments,
    keysAndMaps: keysAndMaps,
  );
}

class DownloadService extends ChangeNotifier {
  DownloadService({
    DownloadHttpClient? httpClient,
    DownloadPlatformBridge? bridge,
    this._baseDirProvider,
    Future<SharedPreferences> Function()? prefsProvider,
    this.maxConcurrentTasks = 2,
    this.segmentConcurrency = 5,
  }) : _http = httpClient ?? HttpDownloadClient(),
       _bridge = bridge ?? MethodChannelDownloadBridge(),
       _prefsProvider = prefsProvider ?? SharedPreferences.getInstance {
    _bridge.onNotificationAction = _onNotificationAction;
    _bridge.onForegroundStateChanged = (running) {
      // FGS timeout / refused start reported by native (v0.24):
      // un-latch so the next sync retries a real start.
      if (!running) _foregroundRunning = false;
    };
  }

  static final DownloadService instance = DownloadService();

  final DownloadHttpClient _http;
  final DownloadPlatformBridge _bridge;
  final Future<Directory> Function()? _baseDirProvider;
  final Future<SharedPreferences> Function() _prefsProvider;
  final int maxConcurrentTasks;
  final int segmentConcurrency;

  static const _kTasks = 'downloads_v1';
  static const _kWifiOnly = 'downloads_wifi_only_v1';
  static const _defaultUa =
      'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36';

  final List<DownloadTask> _tasks = [];
  List<DownloadTask> get tasks => List.unmodifiable(_tasks);

  bool wifiOnly = false;
  bool _initialized = false;
  Future<void>? _initFuture;
  Directory? _baseDir;
  EpisodeStreamResolver? _resolver;
  final Map<String, _RunControl> _controls = {};
  Timer? _wifiRecheckTimer;
  DateTime _lastPersist = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);
  bool _foregroundRunning = false;

  /// Load persisted tasks (unfinished → paused) and remember how to
  /// resolve episodes. Safe to call repeatedly; [state] refreshes
  /// the resolver so a restarted app can re-resolve expired links.
  Future<void> ensureInitialized({AppState? state}) {
    if (state != null) _resolver = downloadResolverFor(state);
    return _initFuture ??= _init();
  }

  Future<void> _init() async {
    final prefs = await _prefsProvider();
    wifiOnly = prefs.getBool(_kWifiOnly) ?? false;
    final raw = prefs.getString(_kTasks);
    if (raw != null) {
      try {
        for (final e in (jsonDecode(raw) as List).whereType<Map>()) {
          final task = DownloadTask.fromJson(e.cast<String, dynamic>());
          if (task.id.isEmpty || task.dirName.isEmpty) continue;
          if (task.status == DownloadStatus.completed &&
              (task.localPath.isEmpty ||
                  !await File(task.localPath).exists())) {
            task.status = DownloadStatus.failed;
            task.error = '本地文件已丢失，可重试下载';
          }
          _tasks.add(task);
        }
      } catch (_) {
        // Corrupt blob: start clean rather than crash on launch.
      }
    }
    _tasks.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    _initialized = true;
    notifyListeners();
  }

  Future<Directory> _rootDir() async {
    if (_baseDir != null) return _baseDir!;
    Directory dir;
    if (_baseDirProvider != null) {
      dir = await _baseDirProvider();
    } else {
      final platform = await _bridge.downloadDir();
      dir = platform != null && platform.isNotEmpty
          ? Directory(platform)
          : Directory('${Directory.systemTemp.path}/mochiplay_downloads');
    }
    await dir.create(recursive: true);
    return _baseDir = dir;
  }

  Future<Directory> _taskDir(DownloadTask task) async {
    final dir = Directory('${(await _rootDir()).path}/${task.dirName}');
    await dir.create(recursive: true);
    return dir;
  }

  // ---- enqueue ----------------------------------------------------

  /// Queue one episode. Resolves through the player's fallback
  /// chain at download time (not now), so batch enqueue stays fast
  /// and links are fresh when each task starts. Returns the task
  /// (an existing identical one is returned instead of duplicating).
  Future<DownloadTask> enqueueEpisode({
    required MediaEntry entry,
    required Episode episode,
    required AppState state,
    int episodeIndex = 0,
    WebViewSniffer? webViewSniff,
    DownloadQuality? quality,
  }) async {
    await ensureInitialized(state: state);
    if (webViewSniff != null) {
      _resolver = downloadResolverFor(state, webViewSniff: webViewSniff);
    }
    if (entry.isLive) {
      throw const DownloadException('直播不支持下载');
    }
    // Clarity for this task (v0.16): explicit choice at download
    // time, else the download-quality setting (default follow
    // playback; mobile saver does not cap downloads).
    final chosenQuality = quality ?? state.settings.downloadQuality;
    final maxHeight = chosenQuality.maxHeightFor(
      state.settings.playbackQuality,
    );
    final existing = _tasks.where(
      (t) =>
          t.entryId == entry.id &&
          t.episodeName == episode.name &&
          t.sourceUrl == episode.url &&
          t.maxHeight == maxHeight &&
          t.status != DownloadStatus.failed,
    );
    if (existing.isNotEmpty) return existing.first;
    final id =
        '${DateTime.now().millisecondsSinceEpoch}_'
        '${math.Random().nextInt(1 << 30)}';
    final task = DownloadTask(
      id: id,
      entryId: entry.id,
      title: entry.title,
      episodeName: episode.name,
      episodeIndex: episodeIndex,
      poster: entry.poster,
      sourceUrl: episode.url,
      dirName: id,
      entryJson: entry.toJson(),
      episodeJson: episode.toJson(),
      headers: {...entry.headers, ...episode.headers},
      qualityName: chosenQuality.label,
      maxHeight: maxHeight,
    );
    _tasks.insert(0, task);
    await _persist(force: true);
    notifyListeners();
    unawaited(_bridge.requestNotificationPermission());
    _pump();
    return task;
  }

  /// Batch enqueue (选集批量下载).
  Future<List<DownloadTask>> enqueueEpisodes({
    required MediaEntry entry,
    required List<Episode> episodes,
    required AppState state,
    DownloadQuality? quality,
  }) async {
    final all = entry.playableEpisodes;
    final out = <DownloadTask>[];
    for (final ep in episodes) {
      out.add(
        await enqueueEpisode(
          entry: entry,
          episode: ep,
          state: state,
          episodeIndex: all.indexOf(ep),
          quality: quality,
        ),
      );
    }
    return out;
  }

  // ---- controls ---------------------------------------------------

  void pause(String taskId) {
    final task = _byId(taskId);
    if (task == null) return;
    if (task.status == DownloadStatus.queued) {
      task.status = DownloadStatus.paused;
      task.waitingWifi = false;
      _afterChange();
      return;
    }
    final control = _controls[taskId];
    if (control != null && task.isActive) {
      control.pauseRequested = true;
      control.abortStream();
    }
  }

  void resume(String taskId) {
    final task = _byId(taskId);
    if (task == null ||
        (task.status != DownloadStatus.paused &&
            task.status != DownloadStatus.failed)) {
      return;
    }
    task.status = DownloadStatus.queued;
    task.error = '';
    _afterChange();
    _pump();
  }

  /// Retry re-resolves the episode first (links expire).
  void retry(String taskId) {
    final task = _byId(taskId);
    if (task == null || task.isActive) return;
    task.resolvedUrl = '';
    resume(taskId);
  }

  Future<void> delete(String taskId) async {
    final task = _byId(taskId);
    if (task == null) return;
    final control = _controls[taskId];
    if (control != null) {
      control.deleteRequested = true;
      control.pauseRequested = true;
      control.abortStream();
      // Give the run loop a beat to unwind before removing files.
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    _tasks.remove(task);
    try {
      final dir = Directory('${(await _rootDir()).path}/${task.dirName}');
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
    _afterChange();
    _pump();
  }

  void pauseAll() {
    for (final t in _tasks) {
      if (t.isActive || t.status == DownloadStatus.queued) pause(t.id);
    }
  }

  void resumeAll() {
    for (final t in _tasks) {
      if (t.status == DownloadStatus.paused) resume(t.id);
    }
  }

  /// Notification 取消全部： drop queued/active tasks and their
  /// files; paused/completed tasks are kept.
  Future<void> cancelAll() async {
    final ids = _tasks
        .where((t) => t.isActive || t.status == DownloadStatus.queued)
        .map((t) => t.id)
        .toList();
    for (final id in ids) {
      await delete(id);
    }
    await _syncForeground();
  }

  Future<void> setWifiOnly(bool value) async {
    wifiOnly = value;
    final prefs = await _prefsProvider();
    await prefs.setBool(_kWifiOnly, value);
    notifyListeners();
    _pump();
  }

  Future<int> storageBytes() async {
    var total = 0;
    final root = await _rootDir();
    if (!await root.exists()) return 0;
    await for (final e in root.list(recursive: true)) {
      if (e is File) {
        try {
          total += await e.length();
        } catch (_) {}
      }
    }
    return total;
  }

  Future<void> clearCompleted() async {
    final ids = _tasks
        .where((t) => t.status == DownloadStatus.completed)
        .map((t) => t.id)
        .toList();
    for (final id in ids) {
      await delete(id);
    }
  }

  Future<void> clearAll() async {
    final ids = _tasks.map((t) => t.id).toList();
    for (final id in ids) {
      await delete(id);
    }
  }

  DownloadTask? _byId(String id) => _tasks.where((t) => t.id == id).firstOrNull;

  void _onNotificationAction(String action) {
    switch (action) {
      case 'pauseAll':
        pauseAll();
      case 'resumeAll':
        resumeAll();
      case 'cancelAll':
        unawaited(cancelAll());
    }
  }

  // ---- scheduler --------------------------------------------------

  void _pump() {
    if (!_initialized) return;
    unawaited(_pumpAsync());
  }

  Future<void> _pumpAsync() async {
    final active = _tasks.where((t) => t.isActive).length;
    if (active >= maxConcurrentTasks) {
      await _syncForeground();
      return;
    }
    final queued =
        _tasks.where((t) => t.status == DownloadStatus.queued).toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    if (queued.isEmpty) {
      await _syncForeground();
      return;
    }
    if (wifiOnly && !await _bridge.isWifi()) {
      for (final t in queued) {
        t.waitingWifi = true;
      }
      notifyListeners();
      _wifiRecheckTimer ??= Timer.periodic(const Duration(seconds: 15), (_) {
        _wifiRecheckTimer?.cancel();
        _wifiRecheckTimer = null;
        _pump();
      });
      await _syncForeground();
      return;
    }
    var slots = maxConcurrentTasks - active;
    for (final task in queued) {
      if (slots <= 0) break;
      task.waitingWifi = false;
      slots--;
      unawaited(_runTask(task));
    }
    await _syncForeground();
  }

  Future<void> _syncForeground() async {
    final active = _tasks.where((t) => t.isActive).toList();
    if (active.isEmpty) {
      if (_foregroundRunning) {
        _foregroundRunning = false;
        await _bridge.stopForeground();
      }
      return;
    }
    final first = active.first;
    final pct = first.progress == null ? -1 : (first.progress! * 100).round();
    final title = active.length == 1
        ? '正在下载 ${first.title}'
        : '正在下载 ${active.length} 个任务';
    final text =
        '${first.episodeName}'
        '${pct >= 0 ? ' · $pct%' : ''}'
        '${first.speedBps > 0 ? ' · ${formatSpeed(first.speedBps)}' : ''}';
    if (!_foregroundRunning) {
      // Only latch the flag when Android actually started the
      // service; a refused background start used to wedge the
      // flag true and every later sync took the update branch
      // against a service that never ran (v0.24).
      _foregroundRunning = await _bridge.startForeground(title, text, pct);
    } else {
      await _bridge.updateForeground(title, text, pct);
    }
  }

  void _afterChange() {
    unawaited(_persist(force: true));
    notifyListeners();
    unawaited(_syncForeground());
  }

  Future<void> _persist({bool force = false}) async {
    final now = DateTime.now();
    if (!force && now.difference(_lastPersist).inSeconds < 2) return;
    _lastPersist = now;
    try {
      final prefs = await _prefsProvider();
      await prefs.setString(
        _kTasks,
        jsonEncode(_tasks.map((t) => t.toJson()).toList()),
      );
    } catch (_) {}
  }

  void _progressTick(DownloadTask task) {
    final now = DateTime.now();
    unawaited(_persist());
    if (now.difference(_lastNotify).inMilliseconds >= 500) {
      _lastNotify = now;
      notifyListeners();
      unawaited(_syncForeground());
    }
  }

  // ---- run --------------------------------------------------------

  Future<void> _runTask(DownloadTask task) async {
    if (_controls.containsKey(task.id)) return; // double-pump guard
    final control = _RunControl();
    _controls[task.id] = control;
    var reResolved = false;
    try {
      while (true) {
        try {
          await _runTaskOnce(task, control);
          break;
        } on DownloadException catch (e) {
          // Expired signed link: re-resolve once, then give up loudly.
          if (!reResolved &&
              e.message.startsWith('HTTP 4') &&
              _resolver != null &&
              !control.pauseRequested) {
            reResolved = true;
            task.resolvedUrl = '';
            continue;
          }
          rethrow;
        }
      }
      if (control.deleteRequested) return;
      if (control.pauseRequested) {
        task.status = DownloadStatus.paused;
      } else {
        task.status = DownloadStatus.completed;
        task.error = '';
        task.speedBps = 0;
      }
    } catch (e) {
      if (control.deleteRequested) return;
      if (control.pauseRequested) {
        task.status = DownloadStatus.paused;
      } else {
        task.status = DownloadStatus.failed;
        task.error = e is DownloadException ? e.message : _readable(e);
        task.speedBps = 0;
      }
    } finally {
      _controls.remove(task.id);
      _afterChange();
      _pump();
    }
  }

  static String _readable(Object e) {
    var msg = e.toString();
    if (msg.startsWith('Exception: ')) msg = msg.substring(11);
    return msg.length > 160 ? '${msg.substring(0, 160)}…' : msg;
  }

  Future<void> _runTaskOnce(DownloadTask task, _RunControl control) async {
    // A persisted spider local-proxy address is stale by
    // construction: it points at a jar instance in a previous
    // process (or a port that may now serve another spider).
    // Prefer its nested direct address; otherwise re-resolve so
    // a fresh spider instance produces a fresh proxy address.
    if (isSpiderLocalProxyUrl(task.resolvedUrl)) {
      final direct = directUrlFromSpiderProxy(task.resolvedUrl);
      task.resolvedUrl = direct ?? '';
    }
    if (task.resolvedUrl.isEmpty) {
      task.status = DownloadStatus.resolving;
      notifyListeners();
      final resolver = _resolver;
      if (resolver == null) {
        throw const DownloadException('解析器未就绪，请从应用内重新发起下载');
      }
      final entry = MediaEntry.fromJson(task.entryJson);
      final episode = Episode.fromJson(task.episodeJson);
      final ResolvedStream resolved;
      try {
        resolved = await resolver(entry, episode);
      } on FallbackFailure catch (f) {
        throw DownloadException('解析失败：${f.summary}');
      }
      task.resolvedUrl = normalizePlayUrl(resolved.url);
      task.headers = {...task.headers, ...resolved.headers};
      await _persist(force: true);
    }
    try {
      await _downloadResolved(task, control, task.resolvedUrl);
    } catch (e) {
      if (control.pauseRequested || control.deleteRequested) rethrow;
      final url = task.resolvedUrl;
      if (!isSpiderLocalProxyUrl(url)) rethrow;
      // Proxy line failed: try the nested direct address, then
      // the episode's alternate lines, once each. Failure of
      // every candidate is a readable error, never a crash.
      final candidates = <String>[
        ?directUrlFromSpiderProxy(url),
        ...Episode.fromJson(task.episodeJson).alternates
            .map(normalizePlayUrl)
            .where(
              (u) =>
                  u.startsWith('http') && !isSpiderLocalProxyUrl(u) && u != url,
            ),
      ];
      Object? lastError = e;
      for (final candidate in candidates.toSet()) {
        if (control.pauseRequested) rethrow;
        try {
          await _downloadResolved(task, control, candidate);
          task.resolvedUrl = candidate;
          await _persist(force: true);
          return;
        } catch (e2) {
          if (control.pauseRequested || control.deleteRequested) rethrow;
          lastError = e2;
        }
      }
      throw DownloadException(
        candidates.isEmpty
            ? spiderProxyFailureMessage(e)
            : '${spiderProxyFailureMessage(e)}；直链/备用线路也失败：'
                  '${_readable(lastError!)}',
      );
    }
  }

  Future<void> _downloadResolved(
    DownloadTask task,
    _RunControl control,
    String resolvedUrl,
  ) async {
    final url = resolvedUrl;
    final problem = playUrlProblem(url);
    if (problem != null) throw DownloadException(problem);
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw DownloadException('不支持下载该地址类型：${uri?.scheme ?? url}');
    }
    final path = uri.path.toLowerCase();
    if (path.endsWith('.mpd')) {
      throw const DownloadException('DASH（.mpd）流不支持下载，DRM 加密流同样不支持');
    }
    task.status = DownloadStatus.downloading;
    notifyListeners();
    if (path.endsWith('.m3u8') || path.endsWith('.m3u')) {
      task.kind = DownloadKind.hls;
      await _downloadHls(task, control, uri);
    } else if (_fileExts.any(path.endsWith)) {
      task.kind = DownloadKind.file;
      await _downloadFile(task, control, uri);
    } else {
      // Extensionless CDN link: probe the head to tell HLS from file.
      final probe = await _get(
        uri,
        task,
        extraHeaders: {'Range': 'bytes=0-4095'},
      );
      final head = await _readAll(probe, limit: 8192);
      final text = utf8.decode(head, allowMalformed: true);
      if ((probe.contentType ?? '').contains('mpegurl') ||
          text.trimLeft().startsWith('#EXTM3U')) {
        task.kind = DownloadKind.hls;
        await _downloadHls(task, control, uri);
      } else {
        task.kind = DownloadKind.file;
        await _downloadFile(task, control, uri);
      }
    }
  }

  static const _fileExts = [
    '.mp4',
    '.mkv',
    '.webm',
    '.mov',
    '.m4v',
    '.avi',
    '.wmv',
    '.flv',
    '.ts',
    '.m2ts',
    '.mpg',
    '.mpeg',
    '.3gp',
    '.rmvb',
    '.mp3',
    '.m4a',
    '.aac',
    '.flac',
    '.ogg',
    '.wav',
  ];

  Map<String, String> _requestHeaders(
    DownloadTask task, [
    Map<String, String> extra = const {},
  ]) => {'User-Agent': _defaultUa, ...task.headers, ...extra};

  Future<DownloadResponse> _get(
    Uri uri,
    DownloadTask task, {
    Map<String, String> extraHeaders = const {},
  }) async {
    final resp = await _http.get(
      uri,
      headers: _requestHeaders(task, extraHeaders),
    );
    if (resp.statusCode >= 400) {
      // Drain so the connection can be reused. Never embed the
      // full URI: proxy addresses carry nested tokens/URLs.
      unawaited(resp.body.drain<void>().catchError((_) {}));
      throw DownloadException(
        isSpiderLocalProxyUrl(uri.toString())
            ? '本地代理返回 HTTP ${resp.statusCode}'
            : 'HTTP ${resp.statusCode}',
      );
    }
    return resp;
  }

  Future<List<int>> _readAll(DownloadResponse resp, {int? limit}) async {
    final out = <int>[];
    await for (final chunk in resp.body) {
      if (limit != null && out.length + chunk.length > limit) {
        // Keep only up to the limit; a single loopback chunk can
        // be megabytes and must not be retained whole.
        out.addAll(chunk.sublist(0, limit - out.length));
        break;
      }
      out.addAll(chunk);
      if (limit != null && out.length >= limit) break;
    }
    return out;
  }

  Future<String> _fetchText(Uri uri, DownloadTask task) async {
    final resp = await _get(uri, task);
    // Playlists are text; cap the read so a proxy/origin that
    // answers a playlist request with the video itself cannot
    // pull the whole file into memory (v0.22).
    const maxPlaylistBytes = 4 * 1024 * 1024;
    final bytes = await _readAll(resp, limit: maxPlaylistBytes + 1);
    if (bytes.length > maxPlaylistBytes) {
      throw const DownloadException('播放列表过大或返回的不是播放列表，已停止下载');
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  /// Stream [resp] into [file] (append or truncate), honoring pause
  /// and reporting bytes for speed/progress. Returns bytes written.
  ///
  /// Backpressure (v0.22): the subscription pauses while the sink
  /// flushes every ~256 KiB. Loopback spider-proxy delivery runs
  /// at memory speed; feeding an IOSink unpaced buffered the
  /// whole file in RAM when disk lagged — a download-via-proxy
  /// OOM crash. Sink errors are captured, never uncaught.
  Future<int> _streamToFile(
    DownloadResponse resp,
    File file,
    _RunControl control, {
    required bool append,
    required void Function(int chunkBytes) onBytes,
  }) async {
    await file.parent.create(recursive: true);
    final sink = file.openWrite(
      mode: append ? FileMode.append : FileMode.write,
    );
    var written = 0;
    var sinceFlush = 0;
    final done = Completer<void>();
    control.streamDones.add(done);
    Object? streamError;
    late final StreamSubscription<List<int>> sub;
    void finish() {
      if (!done.isCompleted) done.complete();
    }

    sub = resp.body.listen(
      (chunk) {
        try {
          sink.add(chunk);
        } catch (e) {
          streamError ??= e;
          finish();
          return;
        }
        written += chunk.length;
        sinceFlush += chunk.length;
        onBytes(chunk.length);
        if (sinceFlush >= 256 * 1024) {
          sinceFlush = 0;
          sub.pause();
          sink
              .flush()
              .then((_) {
                if (!done.isCompleted) sub.resume();
              })
              .catchError((Object e) {
                streamError ??= e;
                finish();
              });
        }
      },
      onError: (Object e) {
        streamError ??= e;
        finish();
      },
      onDone: finish,
      cancelOnError: true,
    );
    control.subscriptions.add(sub);
    await done.future;
    control.subscriptions.remove(sub);
    control.streamDones.remove(done);
    try {
      await sub.cancel();
    } catch (_) {}
    try {
      await sink.flush();
      await sink.close();
    } catch (e) {
      streamError ??= e;
    }
    if (streamError != null && !control.pauseRequested) {
      throw DownloadException('下载中断：${_readable(streamError!)}');
    }
    return written;
  }

  void _trackSpeed(DownloadTask task, int chunkBytes, _SpeedMeter meter) {
    final bps = meter.add(chunkBytes);
    if (bps != null) task.speedBps = bps;
    _progressTick(task);
  }

  // ---- HLS --------------------------------------------------------

  Future<void> _downloadHls(
    DownloadTask task,
    _RunControl control,
    Uri playlistUri,
  ) async {
    var text = await _fetchText(playlistUri, task);
    if (!text.trimLeft().startsWith('#EXTM3U')) {
      throw const DownloadException('返回内容不是 HLS 播放列表');
    }
    assertNoDrm(text);
    Uri? audioUri;
    if (text.contains('#EXT-X-STREAM-INF')) {
      final variants = parseMasterVariants(text, playlistUri);
      if (variants.isEmpty) {
        throw const DownloadException('主播放列表里没有可用码率');
      }
      // Clarity cap (v0.16): highest variant not above the cap,
      // lowest when nothing fits; null cap = highest. The tier
      // actually taken is recorded on the task.
      final picked = selectHlsVariant([
        for (final v in variants)
          HlsVariantInfo(
            uri: v.uri,
            bandwidth: v.bandwidth,
            width: v.width,
            height: v.height,
            audioGroup: v.audioGroup,
          ),
      ], task.maxHeight)!;
      final chosen = variants.firstWhere((v) => v.uri == picked.uri);
      task.actualHeight = chosen.height;
      audioUri = parseAudioRendition(text, playlistUri, chosen.audioGroup);
      playlistUri = chosen.uri;
      text = await _fetchText(playlistUri, task);
    }
    final dir = await _taskDir(task);
    final mainPlan = planMediaPlaylist(text, playlistUri);
    final plans = <(HlsMediaPlan, String)>[(mainPlan, 'index.m3u8')];
    if (audioUri != null) {
      final audioText = await _fetchText(audioUri, task);
      final audioPlan = planMediaPlaylist(
        audioText,
        audioUri,
        prefix: 'audio/',
      );
      plans.add((audioPlan, 'audio/index.m3u8'));
    }
    task.totalSegments = plans.fold(0, (s, p) => s + p.$1.segments.length);
    if (task.totalSegments > 10000) {
      throw const DownloadException('分片数量异常（超过 10000），已停止下载');
    }
    task.doneSegments = 0;
    task.downloadedBytes = 0;
    final meter = _SpeedMeter();

    // Keys / init maps first (small, and playback needs them).
    for (final (plan, _) in plans) {
      for (final res in plan.keysAndMaps) {
        if (control.pauseRequested) return;
        await _downloadResource(task, control, dir, res, meter);
      }
    }
    // Segments with a small worker pool; existing complete segment
    // files are skipped, which is what makes resume cheap.
    final allSegments = [for (final (plan, _) in plans) ...plan.segments];
    var next = 0;
    Object? failure;
    Future<void> worker() async {
      while (!control.pauseRequested && failure == null) {
        final i = next++;
        if (i >= allSegments.length) return;
        try {
          await _downloadResource(
            task,
            control,
            dir,
            allSegments[i],
            meter,
            retry: 3,
          );
          if (!control.pauseRequested) {
            task.doneSegments++;
            _progressTick(task);
            unawaited(_persist());
          }
        } catch (e) {
          failure ??= e;
          control.abortStream();
        }
      }
    }

    // Spider local-proxy segments are produced by one jar
    // instance (native side serializes invocation); hammering it
    // with the full worker pool only queues timeouts/memory.
    final viaProxy =
        isSpiderLocalProxyUrl(playlistUri.toString()) ||
        allSegments.any((r) => isSpiderLocalProxyUrl(r.remoteUri.toString()));
    final workers = viaProxy
        ? (segmentConcurrency < 2 ? segmentConcurrency : 2)
        : segmentConcurrency;
    await Future.wait([for (var i = 0; i < workers; i++) worker()]);
    if (control.pauseRequested) return;
    if (failure != null) throw failure!;
    // Playlists go down last: index.m3u8 existing == complete.
    for (final (plan, name) in plans) {
      final f = File('${dir.path}/$name');
      await f.parent.create(recursive: true);
      await f.writeAsString(plan.rewrittenPlaylist, flush: true);
    }
    if (audioUri != null) {
      final master = File('${dir.path}/master.m3u8');
      await master.writeAsString(
        '#EXTM3U\n#EXT-X-VERSION:6\n'
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="audio",'
        'DEFAULT=YES,AUTOSELECT=YES,URI="audio/index.m3u8"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=0,AUDIO="aud"\nindex.m3u8\n',
        flush: true,
      );
      task.localPath = master.path;
    } else {
      task.localPath = '${dir.path}/index.m3u8';
    }
    task.totalBytes = task.downloadedBytes;
    await _persist(force: true);
  }

  Future<void> _downloadResource(
    DownloadTask task,
    _RunControl control,
    Directory dir,
    HlsResource res,
    _SpeedMeter meter, {
    int retry = 1,
  }) async {
    final file = File('${dir.path}/${res.localName}');
    if (await file.exists() && await file.length() > 0) {
      task.downloadedBytes += await file.length();
      return;
    }
    final part = File('${file.path}.part');
    Object? lastError;
    for (var attempt = 0; attempt < retry; attempt++) {
      if (control.pauseRequested) return;
      var attemptBytes = 0;
      try {
        final resp = await _get(
          res.remoteUri,
          task,
          extraHeaders: {if (res.byteRange != null) 'Range': res.byteRange!},
        );
        if (res.byteRange != null && resp.statusCode == 200) {
          // Server ignored Range: the body is the whole file, not
          // the slice — refuse rather than write a corrupt segment.
          unawaited(resp.body.drain<void>().catchError((_) {}));
          throw const DownloadException('服务器不支持 Range，无法下载分片区间');
        }
        final written = await _streamToFile(
          resp,
          part,
          control,
          append: false,
          onBytes: (n) {
            attemptBytes += n;
            task.downloadedBytes += n;
            _trackSpeed(task, n, meter);
          },
        );
        if (control.pauseRequested) {
          // Partial segment: discard so resume never trusts it.
          task.downloadedBytes -= written;
          if (await part.exists()) await part.delete();
          return;
        }
        await part.rename(file.path);
        return;
      } catch (e) {
        lastError = e;
        task.downloadedBytes -= attemptBytes;
        if (await part.exists()) await part.delete();
        if (attempt + 1 < retry) {
          await Future<void>.delayed(Duration(seconds: attempt + 1));
        }
      }
    }
    throw lastError ?? const DownloadException('分片下载失败');
  }

  // ---- plain file -------------------------------------------------

  Future<void> _downloadFile(
    DownloadTask task,
    _RunControl control,
    Uri uri,
  ) async {
    final dir = await _taskDir(task);
    final ext = _extOf(uri, 'mp4');
    final finalFile = File('${dir.path}/video.$ext');
    final part = File('${finalFile.path}.part');
    var existing = await part.exists() ? await part.length() : 0;
    if (await finalFile.exists() && await finalFile.length() > 0) {
      task.localPath = finalFile.path;
      task.downloadedBytes = await finalFile.length();
      task.totalBytes = task.downloadedBytes;
      return;
    }
    final meter = _SpeedMeter();
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (control.pauseRequested) return;
      try {
        final resp = await _http.get(
          uri,
          headers: _requestHeaders(task, {
            if (existing > 0) 'Range': 'bytes=$existing-',
          }),
        );
        if (resp.statusCode == 416 && existing > 0) {
          // Range past EOF: the .part is already the whole file.
          await part.rename(finalFile.path);
          task.localPath = finalFile.path;
          task.downloadedBytes = existing;
          task.totalBytes = existing;
          return;
        }
        if (resp.statusCode >= 400) {
          unawaited(resp.body.drain<void>().catchError((_) {}));
          throw DownloadException('HTTP ${resp.statusCode}');
        }
        final append = existing > 0 && resp.statusCode == 206;
        if (!append) existing = 0;
        task.totalBytes = _totalFromHeaders(resp.headers, existing);
        task.downloadedBytes = existing;
        notifyListeners();
        final written = await _streamToFile(
          resp,
          part,
          control,
          append: append,
          onBytes: (n) {
            task.downloadedBytes += n;
            _trackSpeed(task, n, meter);
          },
        );
        if (control.pauseRequested) return; // .part kept for resume
        if (task.totalBytes > 0 && existing + written < task.totalBytes) {
          throw const DownloadException('连接提前结束，文件不完整');
        }
        await part.rename(finalFile.path);
        task.localPath = finalFile.path;
        if (task.totalBytes == 0) task.totalBytes = task.downloadedBytes;
        await _persist(force: true);
        return;
      } catch (e) {
        lastError = e;
        if (e is DownloadException && e.message.startsWith('HTTP 4')) {
          rethrow; // let the re-resolve path handle expired links
        }
        existing = await part.exists() ? await part.length() : 0;
        if (attempt + 1 < 3) {
          await Future<void>.delayed(Duration(seconds: attempt + 1));
        }
      }
    }
    throw lastError ?? const DownloadException('下载失败');
  }

  int _totalFromHeaders(Map<String, String> headers, int existing) {
    final range = headers['content-range']; // bytes start-end/total
    if (range != null) {
      final total = range.split('/').last.trim();
      final parsed = int.tryParse(total);
      if (parsed != null) return parsed;
    }
    final length = int.tryParse(headers['content-length'] ?? '');
    if (length != null) return existing + length;
    return 0;
  }
}

class _SpeedMeter {
  int _bytes = 0;
  DateTime _since = DateTime.now();
  double _ema = 0;

  /// Returns a smoothed bytes/sec, or null between samples.
  double? add(int chunkBytes) {
    _bytes += chunkBytes;
    final now = DateTime.now();
    final elapsedMs = now.difference(_since).inMilliseconds;
    if (elapsedMs < 500) return null;
    final bps = _bytes * 1000 / elapsedMs;
    _ema = _ema == 0 ? bps : _ema * 0.6 + bps * 0.4;
    _bytes = 0;
    _since = now;
    return _ema;
  }
}
