import 'package:flutter/services.dart';

/// Playback/download clarity (v0.16).
///
/// [PlaybackQuality.auto] lets mpv adapt (hls-bitrate=no, master
/// playlist passed through). A capped quality picks, from an HLS
/// master playlist, the highest variant not above the cap — by
/// RESOLUTION height when declared, else by a BANDWIDTH budget —
/// and the lowest variant when nothing fits. Single-bitrate
/// sources cannot be lowered; the UI reports the actual
/// resolution instead of pretending.
enum PlaybackQuality {
  auto(null, '自动'),
  p360(360, '省流 360p'),
  p480(480, '480p'),
  p720(720, '720p'),
  p1080(1080, '1080p'),
  p4k(2160, '4K 原画');

  const PlaybackQuality(this.maxHeight, this.label);

  /// Height cap in pixels; null = auto (no cap).
  final int? maxHeight;
  final String label;

  /// mpv `hls-bitrate` value for direct (non-proxy) playback:
  /// auto adapts, 4K takes the max variant, caps become a
  /// bitrate budget mpv's HLS demuxer honours.
  String get mpvHlsBitrate => switch (this) {
    PlaybackQuality.auto => 'no',
    PlaybackQuality.p4k => 'max',
    _ => '${bandwidthBudgetForHeight(maxHeight!)}',
  };

  static PlaybackQuality fromName(String? name) => PlaybackQuality.values
      .firstWhere((q) => q.name == name, orElse: () => PlaybackQuality.auto);
}

/// Download clarity: follow the playback setting, or its own cap.
enum DownloadQuality {
  follow('跟随播放'),
  auto('自动（最高）'),
  p360('省流 360p'),
  p480('480p'),
  p720('720p'),
  p1080('1080p'),
  p4k('4K 原画');

  const DownloadQuality(this.label);
  final String label;

  /// Height cap given the playback quality to follow. Auto
  /// download means highest variant (no cap, pick max).
  int? maxHeightFor(PlaybackQuality playback) => switch (this) {
    DownloadQuality.follow => playback.maxHeight,
    DownloadQuality.auto => null,
    DownloadQuality.p360 => 360,
    DownloadQuality.p480 => 480,
    DownloadQuality.p720 => 720,
    DownloadQuality.p1080 => 1080,
    DownloadQuality.p4k => 2160,
  };

  static DownloadQuality fromName(String? name) => DownloadQuality.values
      .firstWhere((q) => q.name == name, orElse: () => DownloadQuality.follow);
}

/// Rough BANDWIDTH budget (bits/s) for a height cap, used when a
/// variant declares no RESOLUTION and for mpv hls-bitrate.
int bandwidthBudgetForHeight(int height) => switch (height) {
  <= 360 => 800000,
  <= 480 => 1500000,
  <= 720 => 3000000,
  <= 1080 => 6000000,
  _ => 20000000,
};

/// Human label for an actual pixel height: 720 -> 720p,
/// 2160 -> 4K, unknown -> ''.
String qualityLabelForHeight(int? height) {
  if (height == null || height <= 0) return '';
  if (height >= 2000) return '4K';
  return '${height}p';
}

enum NetworkKind { wifi, cellular, ethernet, vpn, none, unknown }

extension NetworkKindLabel on NetworkKind {
  String get label => switch (this) {
    NetworkKind.wifi => 'Wi-Fi',
    NetworkKind.cellular => '移动网络',
    NetworkKind.ethernet => '有线网络',
    NetworkKind.vpn => 'VPN',
    NetworkKind.none => '无网络',
    NetworkKind.unknown => '未知网络',
  };
  bool get isMetered => this == NetworkKind.cellular;
}

/// Effective playback quality: a per-episode override wins, then
/// the mobile-data saver cap on cellular, then the global setting
/// (Wi-Fi/ethernet/VPN/unknown all use the global setting — VPN
/// transport alone doesn't prove metering).
PlaybackQuality effectivePlaybackQuality({
  required PlaybackQuality global,
  required bool mobileSaverEnabled,
  required PlaybackQuality mobileCap,
  required NetworkKind network,
  PlaybackQuality? episodeOverride,
}) {
  if (episodeOverride != null) return episodeOverride;
  if (mobileSaverEnabled && network.isMetered) {
    // Saver only ever lowers: if the global cap is already at or
    // below the mobile cap, keep the global one.
    final g = global.maxHeight;
    final m = mobileCap.maxHeight;
    if (g == null) return mobileCap;
    if (m != null && m < g) return mobileCap;
    return global;
  }
  return global;
}

/// One variant of an HLS master playlist.
class HlsVariantInfo {
  const HlsVariantInfo({
    required this.uri,
    this.bandwidth = 0,
    this.width,
    this.height,
    this.codecs = '',
    this.audioGroup = '',
  });

  final Uri uri;
  final int bandwidth;
  final int? width;
  final int? height;
  final String codecs;
  final String audioGroup;

  String get label {
    final h = qualityLabelForHeight(height);
    final mbps = bandwidth > 0
        ? '${(bandwidth / 1000000).toStringAsFixed(1)} Mbps'
        : '';
    if (h.isNotEmpty && mbps.isNotEmpty) return '$h · $mbps';
    if (h.isNotEmpty) return h;
    return mbps.isEmpty ? '未知档位' : mbps;
  }
}

Map<String, String> _parseAttrs(String s) {
  final out = <String, String>{};
  final re = RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)');
  for (final m in re.allMatches(s)) {
    var v = m.group(2)!;
    if (v.startsWith('"') && v.endsWith('"') && v.length >= 2) {
      v = v.substring(1, v.length - 1);
    }
    out[m.group(1)!] = v;
  }
  return out;
}

/// Parse master-playlist variants (RESOLUTION/BANDWIDTH/CODECS/
/// AUDIO), in playlist order. Empty for a media playlist.
List<HlsVariantInfo> parseHlsVariants(String text, Uri base) {
  final lines = text.split(RegExp(r'\r?\n'));
  final variants = <HlsVariantInfo>[];
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trim();
    if (!line.startsWith('#EXT-X-STREAM-INF')) continue;
    final attrs = _parseAttrs(line.substring(line.indexOf(':') + 1));
    int? width, height;
    final res = RegExp(r'^(\d+)x(\d+)$')
        .firstMatch((attrs['RESOLUTION'] ?? '').trim());
    if (res != null) {
      width = int.tryParse(res.group(1)!);
      height = int.tryParse(res.group(2)!);
    }
    for (var j = i + 1; j < lines.length; j++) {
      final uriLine = lines[j].trim();
      if (uriLine.isEmpty || uriLine.startsWith('#')) continue;
      variants.add(
        HlsVariantInfo(
          uri: base.resolve(uriLine),
          bandwidth:
              int.tryParse(attrs['BANDWIDTH'] ?? '') ??
              int.tryParse(attrs['AVERAGE-BANDWIDTH'] ?? '') ??
              0,
          width: width,
          height: height,
          codecs: attrs['CODECS'] ?? '',
          audioGroup: attrs['AUDIO'] ?? '',
        ),
      );
      break;
    }
  }
  return variants;
}

/// Pick the variant for [maxHeight] (null = highest bandwidth).
/// With a cap: highest variant not above the cap (RESOLUTION
/// first; variants without RESOLUTION judged by BANDWIDTH
/// budget); if none fits, the lowest variant. Null when empty.
HlsVariantInfo? selectHlsVariant(
  List<HlsVariantInfo> variants,
  int? maxHeight,
) {
  if (variants.isEmpty) return null;
  int rank(HlsVariantInfo v) => v.height ?? 0;
  final sorted = [...variants]
    ..sort((a, b) {
      final byHeight = rank(b).compareTo(rank(a));
      return byHeight != 0 ? byHeight : b.bandwidth.compareTo(a.bandwidth);
    });
  if (maxHeight == null) {
    // Highest bandwidth (auto download / 原画）.
    return [...variants].reduce((a, b) => b.bandwidth > a.bandwidth ? b : a);
  }
  final budget = bandwidthBudgetForHeight(maxHeight);
  bool fits(HlsVariantInfo v) =>
      v.height != null ? v.height! <= maxHeight : v.bandwidth <= budget;
  for (final v in sorted) {
    if (fits(v)) return v;
  }
  return sorted.last; // nothing fits: lowest available
}

/// Master playlist reduced to only [chosen] variant (plus shared
/// EXT-X-MEDIA/SESSION-KEY lines), so mpv behind the local proxy
/// can only play that tier. Returns [text] unchanged when the
/// chosen variant isn't found.
String filterMasterPlaylist(String text, Uri base, HlsVariantInfo chosen) {
  final out = StringBuffer();
  final lines = text.split(RegExp(r'\r?\n'));
  var i = 0;
  var kept = false;
  while (i < lines.length) {
    final line = lines[i].trim();
    if (line.startsWith('#EXT-X-STREAM-INF')) {
      // Find this variant's URI line.
      var j = i + 1;
      while (j < lines.length &&
          (lines[j].trim().isEmpty || lines[j].trim().startsWith('#'))) {
        j++;
      }
      final uri = j < lines.length ? base.resolve(lines[j].trim()) : null;
      if (uri != null && uri == chosen.uri) {
        out.writeln(lines[i]);
        out.writeln(lines[j]);
        kept = true;
      }
      i = j + 1;
      continue;
    }
    out.writeln(lines[i]);
    i++;
  }
  return kept ? out.toString() : text;
}

/// Network type via the Android platform channel
/// (`mochiplay/network`, ConnectivityManager transports).
/// Cached briefly; failures read as unknown (global quality).
class NetworkTypeService {
  NetworkTypeService([MethodChannel? channel])
    : _channel = channel ?? const MethodChannel('mochiplay/network');

  static final NetworkTypeService instance = NetworkTypeService();
  final MethodChannel _channel;

  NetworkKind _cached = NetworkKind.unknown;
  DateTime? _cachedAt;

  NetworkKind get lastKnown => _cached;

  Future<NetworkKind> current({bool force = false}) async {
    final at = _cachedAt;
    if (!force &&
        at != null &&
        DateTime.now().difference(at) < const Duration(seconds: 15)) {
      return _cached;
    }
    try {
      final raw = await _channel.invokeMethod<String>('getNetworkType');
      _cached = NetworkKind.values.firstWhere(
        (k) => k.name == raw,
        orElse: () => NetworkKind.unknown,
      );
    } catch (_) {
      _cached = NetworkKind.unknown;
    }
    _cachedAt = DateTime.now();
    return _cached;
  }
}
