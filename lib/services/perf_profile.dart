import 'dart:async';
import 'dart:ui' show AppLifecycleState;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart'
    show NavigatorObserver, Route, WidgetsBinding, WidgetsBindingObserver;

import '../settings.dart' show SmoothMode;
import 'quality.dart';

/// Performance / memory profile (v0.18 目标4 低端，v0.19 大内存机
/// 标准档收紧）.
///
/// Two tiers only — [PerfProfile.smooth] （流畅模式） shrinks every
/// memory-hungry budget so 2–3 GB devices stop thrashing GC / getting
/// killed while browsing poster grids or playing. v0.19 also
/// tightens [PerfProfile.standard]: a big-RAM phone still pays GC /
/// LMK pressure for hundreds of decoded posters, so the standard
/// caps now sit closer to actual display sizes (3-col grid card
/// ≈117dp wide → ≈300px at DPR≈2.6; hero ≈366dp wide) instead of
/// the old generous defaults. Playback-network budgets (prefetch,
/// mpv cap — the latter bounds a user setting) are unchanged.
///
/// | budget                | standard (v0.18 → v0.19) | smooth |
/// |-----------------------|--------------------------|--------|
/// | image cache           | 200/64 MiB → 140/40 MiB  | 80 / 24 MiB |
/// | poster decode width   | 360 → 300    | 180    |
/// | hero decode width     | 900 → 720    | 480    |
/// | list cacheExtent      | 250* → 200   | 250* → 160 |
/// | HLS prefetch segments | 10 (max 16)  | 5 (max 6) |
/// | prefetch concurrency  | 6 (max 8)    | 3 (max 3) |
/// | proxy segment cache   | 128 → 96 → 64 MiB* | 32 MiB* |
/// | file prefetch blocks  | 2            | 1      |
/// | mpv demuxer cache cap | 512 MiB      | 96 MiB |
/// | default quality cap   | none         | 720p   |
/// | background concurrency| 6 (deep 3)   | 2 (deep 1) |
/// | HTTP conns per host   | 12           | 6      |
///
/// *v0.18 set no cacheExtent anywhere, i.e. Flutter's 250 default.
/// v0.24: [PerfProfile.proxyCacheCapBytes] is a *global* cap across
/// all proxy sessions (was per-session, so two sessions could hold
/// 2×96 MiB of the same segments mpv also cached — ~192 MiB held
/// twice). Standard drops 96 → 64 MiB to pair with the mpv cache
/// downgrade; the current session may use the whole budget,
/// prewarm/older sessions get a quarter each.
///
/// Resolution: `SmoothMode.on` → smooth, `off` → standard,
/// `auto` → smooth only when the native side reports a low-RAM
/// device (ActivityManager.isLowRamDevice, total RAM ≤ 4.5 GiB, or
/// a ≤256 MiB memory class; v0.24 widened from ≤3 GiB/≤128 MiB —
/// a 4 GB phone like the Redmi Note 9 reports ~3.6 GiB usable and
/// was landing in standard, where it stuttered/crashed). Unknown
/// hardware stays standard — auto
/// must never punish a device we could not measure.
///
/// Wiring status (v0.19): main.dart applies the image cache +
/// trim handler, resolves the profile after settings load,
/// registers [PerfProfileService] as a lifecycle observer (a
/// trim-halved image budget is restored on resume) and installs
/// [PlaybackImageCacheObserver] so playback releases list posters
/// on BOTH tiers (player_page's own release call is smooth-only);
/// settings_page re-applies on 流畅模式 change; hls_proxy reads
/// [PerfProfileService.current] for prefetch/cache budgets;
/// glass.dart PosterImage clamps its requested decodeWidth to
/// [PerfProfile.posterDecodeWidth] / [PerfProfile.heroDecodeWidth],
/// so the v0.19 caps take effect there unchanged (entry_card's
/// 144 thumb and the 360 default both clamp down); live_tab reads
/// [PerfProfile.listCacheExtent].
/// Still to wire by the integrator (files outside this change):
/// - glass.dart / entry_card: pass the real display width × DPR
///   via [PerfProfile.posterDecodeWidthFor] /
///   [PerfProfile.heroDecodeWidthFor] instead of fixed 360/900
///   requests, so small thumbs decode smaller still.
/// - home_tab CustomScrollView / vod_tab GridView.builder:
///   `scrollCacheExtent: ScrollCacheExtent.pixels(
///   PerfProfileService.instance.current.listCacheExtent)`
///   (currently Flutter's 250 default).
/// - theme/glass visual downgrade: `smoothVisualsEnabled(settings,
///   lowEndDevice: PerfProfileService.instance.current.isSmooth)`
///   (listening to [PerfProfileService.profile]) so SmoothMode.auto
///   downgrades visuals on low-RAM devices too, not only on/off.
class PerfProfile {
  const PerfProfile({
    required this.isSmooth,
    required this.imageCacheMaxImages,
    required this.imageCacheMaxBytes,
    required this.posterDecodeWidth,
    required this.heroDecodeWidth,
    required this.prefetchSegments,
    required this.prefetchMaxSegments,
    required this.prefetchConcurrency,
    required this.prefetchMaxConcurrency,
    required this.proxyCacheCapBytes,
    required this.filePrefetchBlocks,
    required this.mpvCacheCapMb,
    required this.defaultQualityCapHeight,
    required this.backgroundConcurrency,
    required this.deepBackgroundConcurrency,
    required this.maxConnectionsPerHost,
    required this.posterConcurrency,
    required this.listCacheExtent,
  });

  /// True for the 流畅 (low-end) tier.
  final bool isSmooth;

  final int imageCacheMaxImages;
  final int imageCacheMaxBytes;

  /// Decode width for grid posters / home hero artwork. Callers
  /// pass these as `cacheWidth` so a 2000px poster never lands in
  /// memory at full size on a low-end GPU/CPU.
  final int posterDecodeWidth;
  final int heroDecodeWidth;

  /// HLS prefetch window: base size and the adaptive ceiling the
  /// proxy may grow to on a fast pipe.
  final int prefetchSegments;
  final int prefetchMaxSegments;
  final int prefetchConcurrency;
  final int prefetchMaxConcurrency;

  /// Global in-memory segment/block LRU cap for the playback
  /// proxy, summed over ALL sessions (v0.24; see table note).
  final int proxyCacheCapBytes;

  /// 8 MiB file blocks prefetched ahead of the read position
  /// (v0.28.22 block size; count unchanged per tier).
  final int filePrefetchBlocks;

  /// Ceiling for mpv `demuxer-max-bytes` (back-cache = half).
  final int mpvCacheCapMb;

  /// Default clarity ceiling applied only when the user has not
  /// chosen a quality themselves (see [effectiveQuality]).
  final int? defaultQualityCapHeight;

  /// Background work concurrency （梳理/健康探测） and its deep-check
  /// variant. User screening settings are capped by these in
  /// smooth mode via [effectiveScreeningConcurrency].
  final int backgroundConcurrency;
  final int deepBackgroundConcurrency;

  final int maxConnectionsPerHost;

  /// Max poster downloads in flight at once (v0.28.56).
  /// Image.network otherwise fires every visible+cacheExtent
  /// poster simultaneously, competing with playback/detail
  /// calls for sockets and decode CPU on scroll.
  final int posterConcurrency;

  /// Scroll cacheExtent for long lists/grids (live channels, VOD
  /// grid): how much off-screen content stays built (and keeps
  /// its decoded posters alive). Flutter's default is 250; both
  /// tiers sit below it — a fling re-builds a row or two sooner,
  /// in exchange for fewer resident tiles/posters.
  final double listCacheExtent;

  String get label => isSmooth ? '流畅模式' : '标准模式';

  static const standard = PerfProfile(
    isSmooth: false,
    imageCacheMaxImages: 100,
    imageCacheMaxBytes: 28 << 20,
    posterDecodeWidth: 260,
    heroDecodeWidth: 640,
    prefetchSegments: 16,
    prefetchMaxSegments: 24,
    prefetchConcurrency: 8,
    prefetchMaxConcurrency: 12,
    proxyCacheCapBytes: 96 << 20,
    filePrefetchBlocks: 4,
    mpvCacheCapMb: 384,
    defaultQualityCapHeight: null,
    backgroundConcurrency: 4,
    deepBackgroundConcurrency: 2,
    maxConnectionsPerHost: 16,
    posterConcurrency: 6,
    listCacheExtent: 160,
  );

  static const smooth = PerfProfile(
    isSmooth: true,
    imageCacheMaxImages: 60,
    imageCacheMaxBytes: 16 << 20,
    posterDecodeWidth: 160,
    heroDecodeWidth: 420,
    prefetchSegments: 6,
    prefetchMaxSegments: 8,
    prefetchConcurrency: 3,
    prefetchMaxConcurrency: 4,
    proxyCacheCapBytes: 32 << 20,
    filePrefetchBlocks: 2,
    mpvCacheCapMb: 96,
    defaultQualityCapHeight: 720,
    backgroundConcurrency: 2,
    deepBackgroundConcurrency: 1,
    maxConnectionsPerHost: 8,
    posterConcurrency: 3,
    listCacheExtent: 120,
  );

  /// Resolve the tier for [mode] on [device] (null = unmeasured).
  static PerfProfile resolve(SmoothMode mode, DeviceMemoryInfo? device) =>
      switch (mode) {
        SmoothMode.on => smooth,
        SmoothMode.off => standard,
        SmoothMode.auto => (device?.isLowEnd ?? false) ? smooth : standard,
      };

  /// Decode width for a poster shown [displayWidthDp] wide on a
  /// [devicePixelRatio] display: display × DPR, clamped to this
  /// tier's [posterDecodeWidth] cap (and a 48px floor so tiny
  /// thumbs stay legible). Unknown/non-finite geometry falls back
  /// to the cap. Callers pass the result as `cacheWidth`.
  int posterDecodeWidthFor(double displayWidthDp, double devicePixelRatio) =>
      _decodeWidthFor(displayWidthDp, devicePixelRatio, posterDecodeWidth);

  /// [posterDecodeWidthFor] for hero/backdrop artwork, clamped to
  /// [heroDecodeWidth].
  int heroDecodeWidthFor(double displayWidthDp, double devicePixelRatio) =>
      _decodeWidthFor(displayWidthDp, devicePixelRatio, heroDecodeWidth);

  static int _decodeWidthFor(double displayWidthDp, double dpr, int cap) {
    if (!displayWidthDp.isFinite ||
        !dpr.isFinite ||
        displayWidthDp <= 0 ||
        dpr <= 0) {
      return cap;
    }
    return (displayWidthDp * dpr).ceil().clamp(48, cap);
  }

  /// Clamp a caller's fixed decode-width request to this tier
  /// (the rule glass.dart PosterImage applies inline today:
  /// requests above 400 are hero-class, the rest poster-class).
  /// Layout-aware decode width (v0.28.57): the smaller of the
  /// caller's [requested] width and layout×DPR, both clamped
  /// to the tier cap, quantized up to 32px steps so small
  /// resizes don't mint new image-cache variants. Unknown
  /// layout falls back to the clamped request.
  int sizedDecodeWidth({
    required int requested,
    required double? layoutWidthDp,
    required double? devicePixelRatio,
  }) {
    final hero = requested > 400;
    final cap = hero ? heroDecodeWidth : posterDecodeWidth;
    final req = requested < cap ? requested : cap;
    final w = layoutWidthDp;
    if (w == null || !w.isFinite || w <= 0) return req;
    final byLayout = hero
        ? heroDecodeWidthFor(w, devicePixelRatio ?? 2)
        : posterDecodeWidthFor(w, devicePixelRatio ?? 2);
    final sized = byLayout < req ? byLayout : req;
    final quantized = ((sized + 31) ~/ 32) * 32;
    return quantized < req ? quantized : req;
  }

  int clampDecodeWidth(int requested) {
    if (requested <= 0) return posterDecodeWidth;
    final cap = requested > 400 ? heroDecodeWidth : posterDecodeWidth;
    return requested < cap ? requested : cap;
  }

  /// Apply this tier's image-cache budget. The ImageCache cap
  /// setters evict LRU overflow immediately, so shrinking keeps
  /// the most recent posters instead of clearing everything
  /// (v0.18 cleared outright when over the new cap).
  void applyToImageCache() {
    PaintingBinding.instance.imageCache
      ..maximumSize = imageCacheMaxImages
      ..maximumSizeBytes = imageCacheMaxBytes;
  }

  /// Halve the image-cache caps under memory pressure (trim
  /// severity ≥ 1). Computed from this tier's caps — not the
  /// cache's current values — so repeated trims are idempotent
  /// instead of halving forever. [applyToImageCache] (profile
  /// change, or resume via [PerfProfileService]) restores the
  /// full budget; the setters LRU-evict down to the half caps
  /// immediately.
  void applyTrimmedImageCache() {
    PaintingBinding.instance.imageCache
      ..maximumSize = imageCacheMaxImages ~/ 2
      ..maximumSizeBytes = imageCacheMaxBytes ~/ 2;
  }

  /// mpv cache request clamped to this tier (player wiring point).
  int clampMpvCacheMb(int requestedMb) => requestedMb.clamp(16, mpvCacheCapMb);

  /// Clarity to actually play at: smooth tier defaults an
  /// untouched 自动 setting to 720p, but never overrides a quality
  /// the user picked — pass [userExplicitlyChose] when the caller
  /// knows the setting was touched (e.g. first-run flag), and any
  /// non-auto [userQuality] is always honoured as-is.
  PlaybackQuality effectiveQuality(
    PlaybackQuality userQuality, {
    bool userExplicitlyChose = false,
  }) {
    if (!isSmooth || userExplicitlyChose) return userQuality;
    if (userQuality != PlaybackQuality.auto) return userQuality;
    return switch (defaultQualityCapHeight) {
      720 => PlaybackQuality.p720,
      480 => PlaybackQuality.p480,
      360 => PlaybackQuality.p360,
      _ => userQuality,
    };
  }

  /// Screening concurrency actually used: the user's slider value,
  /// capped by the tier's background budget in smooth mode.
  int effectiveScreeningConcurrency(int userConcurrency) {
    final user = userConcurrency.clamp(1, 24);
    return user > backgroundConcurrency ? backgroundConcurrency : user;
  }

  /// Deep-phase （深度验播） worker cap for this tier (v0.25).
  /// The fast plan's 8 deep workers each walk list→detail→
  /// resolve→probe and may queue jar/JS executions; stacked on
  /// the resident catalog/verdicts and image+proxy caches that
  /// was the screening peak behind the 1331-site flash-crash.
  /// Standard caps deep at 4 (half the fast plan), smooth at
  /// its background budget (1). Quick stays user-chosen: it is
  /// one capped list response per site.
  int get screeningDeepConcurrencyCap =>
      isSmooth ? deepBackgroundConcurrency : 2;

  /// [planDeep] narrowed to this tier's deep cap.
  int effectiveScreeningDeepConcurrency(int planDeep) =>
      planDeep.clamp(1, screeningDeepConcurrencyCap);

  /// Per-response byte cap for screening fetches (v0.25). The
  /// browsing fetch is unbounded (subscription configs / EPG can
  /// legitimately be many MB), but a screening list/detail reply
  /// never needs more than this; without a cap 16 quick workers
  /// could each buffer an unbounded body (+ decode + JSON tree
  /// copies). Oversized replies fail that site as 待测， never
  /// removed.
  int get screeningFetchMaxBytes => isSmooth ? 2 << 20 : 4 << 20;

  /// Byte cap for subscription-config downloads (v0.28.22):
  /// main config, warehouse sub-configs, nested lists and EPG.
  /// Real TVBox configs / live lists / XMLTV can legitimately
  /// run to many MB, so the cap is generous — it exists to stop
  /// an unbounded body (broken/hostile origin, a video file
  /// pasted as a config URL) from OOMing the parse, which then
  /// copies the body again as text + JSON tree. Oversized
  /// downloads abort mid-stream and fail that refresh with a
  /// readable note; the previously stored config stays.
  int get configFetchMaxBytes => isSmooth ? 16 << 20 : 32 << 20;

  /// Byte cap for ordinary browsing site fetches (list/detail/
  /// scrape/extras, v0.28.22). Screening already had its own
  /// tighter cap; a single user-initiated browsing reply past
  /// this is broken/hostile, never a real catalog page.
  int get siteFetchMaxBytes => isSmooth ? 8 << 20 : 16 << 20;

  /// Total resident chars for AppState's nested-list cache
  /// （嵌套列表 6h TTL + ETag revalidation). It was count-capped
  /// only (32 entries), each entry up to [configFetchMaxBytes]
  /// of text — a theoretical ~1 GiB and a realistic tens of MiB
  /// held for the whole session to save a re-download on a
  /// refresh inside 6h. 12M chars standard / 6M smooth
  /// (~12-24 / 6-12 MiB resident) still holds several whole
  /// warehouse lists; past that the oldest are evicted and a
  /// later refresh simply re-fetches (refresh path only, never
  /// playback).
  int get nestedCacheMaxChars => isSmooth ? 6 << 20 : 12 << 20;

  /// Entry-count cap for the same cache (unchanged).
  static const nestedCacheMaxEntries = 32;
}

/// How many oldest entries to evict from a cache whose entry
/// sizes (chars, oldest first) are [entryCharsOldestFirst] so
/// both the entry-count and total-char budgets hold. The newest
/// entry is never evicted by the char budget alone (a single
/// list bigger than the whole budget is kept — evicting it
/// would just force a re-download of the list just fetched;
/// the count cap still applies).
int nestedCacheEvictCount(
  List<int> entryCharsOldestFirst, {
  required int maxEntries,
  required int maxChars,
}) {
  var evict = 0;
  var total = entryCharsOldestFirst.fold(0, (a, b) => a + b);
  while (entryCharsOldestFirst.length - evict > maxEntries ||
      (total > maxChars && entryCharsOldestFirst.length - evict > 1)) {
    total -= entryCharsOldestFirst[evict];
    evict++;
  }
  return evict;
}

/// Native memory snapshot (ActivityManager, channel `mochiplay/perf`
/// method `getMemoryInfo`). Zero fields mean "unknown".
class DeviceMemoryInfo {
  const DeviceMemoryInfo({
    this.isLowRamDevice = false,
    this.totalMemBytes = 0,
    this.availMemBytes = 0,
    this.memoryClassMb = 0,
    this.largeMemoryClassMb = 0,
    this.lowMemory = false,
  });

  final bool isLowRamDevice;
  final int totalMemBytes;
  final int availMemBytes;
  final int memoryClassMb;
  final int largeMemoryClassMb;

  /// ActivityManager.MemoryInfo.lowMemory at snapshot time.
  final bool lowMemory;

  static const unknown = DeviceMemoryInfo();

  factory DeviceMemoryInfo.fromMap(Map<dynamic, dynamic> m) {
    int i(String k) => (m[k] as num?)?.toInt() ?? 0;
    return DeviceMemoryInfo(
      isLowRamDevice: m['isLowRamDevice'] == true,
      totalMemBytes: i('totalMemBytes'),
      availMemBytes: i('availMemBytes'),
      memoryClassMb: i('memoryClassMb'),
      largeMemoryClassMb: i('largeMemoryClassMb'),
      lowMemory: m['lowMemory'] == true,
    );
  }

  /// Low-end verdict for SmoothMode.auto. Thresholds (v0.24): the
  /// OS low-RAM flag, ≤4.5 GiB physical RAM (2/3/4 GB phones +
  /// cheap TV boxes; a nominal-4 GB device reports ~3.6 GiB), or
  /// a ≤256 MiB per-app memory class.
  bool get isLowEnd =>
      isLowRamDevice ||
      (totalMemBytes > 0 && totalMemBytes <= 9 * 512 * 1024 * 1024) ||
      (memoryClassMb > 0 && memoryClassMb <= 256);

  String get summary {
    final gb = totalMemBytes > 0
        ? '${(totalMemBytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB 内存'
        : '内存未知';
    return '$gb${isLowRamDevice ? ' · 系统低内存设备' : ''}'
        '${isLowEnd ? ' · 判定为低端' : ''}';
  }
}

/// Android ComponentCallbacks2 trim levels (mirrored for tests and
/// for callers that cannot import the Android constants).
abstract final class TrimLevel {
  static const runningModerate = 5;
  static const runningLow = 10;
  static const runningCritical = 15;
  static const uiHidden = 20;
  static const background = 40;
  static const moderate = 60;
  static const complete = 80;
}

/// How aggressively caches should shrink for a trim [level]:
/// 0 = ignore, 1 = halve caps + drop live registrations,
/// 2 = clear outright + halve caps.
///
/// v0.19: RUNNING_CRITICAL (15) is severity 2, not 1 — Android
/// sends it when the system is about to kill background apps and
/// asks the foreground app to release as much as possible; the
/// old mapping only cleared at UI_HIDDEN (20), i.e. after the
/// user had already left. Applies to both tiers: standard used
/// to shrug off critical pressure with live-images-only.
int trimSeverity(int level) => switch (level) {
  >= TrimLevel.runningCritical => 2,
  >= TrimLevel.runningModerate => 1,
  _ => 0,
};

/// Drop list/poster image memory before playback starts: the
/// grid behind the player does not need its decoded posters
/// while mpv owns the screen, and on low-end devices that
/// headroom is the difference between playing and an LMK kill.
/// Live images re-decode on return. Smooth tier / hard trim.
void releaseListImageCache() {
  final cache = PaintingBinding.instance.imageCache;
  cache.clear();
  cache.clearLiveImages();
}

/// Playback-start release for [profile] (v0.19, both tiers —
/// player_page's own call is gated to smooth, so main wires this
/// through [PlaybackImageCacheObserver]).
///
/// Smooth clears everything ([releaseListImageCache]). Standard
/// clears only the cached (off-screen / other-tab) posters and
/// keeps live images: the grid under the player route is still
/// mounted, so its visible posters — including the tapped
/// entry's — stay decoded and returning needs no re-decode,
/// while the bulk of the 140-image cache is freed for mpv.
void releaseImageCacheForPlayback(PerfProfile profile) {
  if (profile.isSmooth) {
    releaseListImageCache();
  } else {
    PaintingBinding.instance.imageCache.clear();
  }
}

/// Screening-start image release (v0.25): clear cached posters
/// and halve the caps for the run's duration, on BOTH tiers.
/// Screening is usually started from the sources/picker UI with
/// a full poster cache behind it (40 MiB standard / 24 MiB
/// smooth) that nothing else needs while 1000+ sites walk;
/// that headroom belongs to the workers. Live images stay (the
/// visible page keeps its posters); [PerfProfile.applyToImageCache]
/// restores full caps when the run ends.
void releaseImageCacheForScreening(PerfProfile profile) {
  PaintingBinding.instance.imageCache.clear();
  profile.applyTrimmedImageCache();
}

/// Navigator observer that releases list-poster memory when a
/// playback page takes over the screen, on either tier.
///
/// player_page cannot be the (only) trigger: its release call is
/// smooth-gated, and there is no route name to match on. So main
/// injects [isPlaybackActive] (PlaybackManager.hasActive): after
/// any route push/replace, if a player became active, release.
/// Pushes that are not playback (settings, dialogs while idle)
/// see no active player and do nothing; a dialog over the
/// player re-clears an already-cleared cache, harmlessly.
/// Pops never release — the grid being returned to needs its
/// posters.
///
/// The check runs post-frame (the player acquires ownership
/// during its first build/open) and once more after [recheckDelay]
/// (acquire first stops the previous player, during which
/// hasActive is briefly false on channel-switch replace; by the
/// recheck the successor owns playback — or the user already
/// left, hasActive is false, and nothing is cleared).
class PlaybackImageCacheObserver extends NavigatorObserver {
  PlaybackImageCacheObserver({
    required this.isPlaybackActive,
    void Function()? onRelease,
    this.recheckDelay = const Duration(milliseconds: 800),
  }) : _onRelease =
           onRelease ??
           (() => releaseImageCacheForPlayback(
             PerfProfileService.instance.current,
           ));

  final bool Function() isPlaybackActive;
  final void Function() _onRelease;
  final Duration recheckDelay;
  Timer? _recheck;

  void _maybeRelease() {
    if (isPlaybackActive()) _onRelease();
  }

  void _schedule() {
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybeRelease());
    // A route push normally schedules the frame itself; make
    // sure the callback cannot wait for an unrelated frame.
    WidgetsBinding.instance.scheduleFrame();
    _recheck?.cancel();
    if (recheckDelay > Duration.zero) {
      _recheck = Timer(recheckDelay, _maybeRelease);
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _schedule();

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) =>
      _schedule();
}

/// Singleton holding the resolved profile + native bridge.
///
/// Channel `mochiplay/perf`:
/// - Dart→native `getMemoryInfo` → memory snapshot map.
/// - native→Dart `onTrimMemory {level}` from
///   MainActivity.onTrimMemory / onLowMemory.
///
/// Also a [WidgetsBindingObserver] (main registers it): a trim
/// halves the image-cache caps, and returning to the foreground
/// ([AppLifecycleState.resumed]) restores the tier's full budget
/// so one pressure spike does not shrink the cache for the whole
/// session.
class PerfProfileService extends WidgetsBindingObserver {
  PerfProfileService([MethodChannel? channel])
    : _channel = channel ?? const MethodChannel('mochiplay/perf');

  static final PerfProfileService instance = PerfProfileService();

  final MethodChannel _channel;

  /// Current tier; starts standard until [applySmoothMode] resolves
  /// (main does this right after settings load).
  final ValueNotifier<PerfProfile> profile = ValueNotifier(
    PerfProfile.standard,
  );

  PerfProfile get current => profile.value;

  DeviceMemoryInfo? _device;
  Future<DeviceMemoryInfo>? _deviceFuture;

  /// Screening runs currently holding the memory downgrade
  /// (v0.25). Refcounted like CodeExecGuards: overlapping
  /// 梳理/测速 batches share one downgrade.
  int _screeningDepth = 0;
  bool get screeningDowngradeActive => _screeningDepth > 0;

  /// Enter the screening memory downgrade: release + halve the
  /// image cache (first entrant only). Pair with
  /// [endScreeningDowngrade].
  void beginScreeningDowngrade() {
    if (_screeningDepth++ == 0) {
      releaseImageCacheForScreening(current);
    }
  }

  /// Leave the downgrade; the last leaver restores the tier's
  /// full image-cache caps.
  void endScreeningDowngrade() {
    if (_screeningDepth > 0) _screeningDepth--;
    if (_screeningDepth == 0) current.applyToImageCache();
  }

  void Function(int level)? _onTrim;

  /// Wired in main to HlsProxy.playbackDemandActive: background
  /// reclaim must not halve caches under live playback
  /// (backgroundPlay keeps mpv pulling while paused).
  bool Function()? isPlaybackActive;
  bool _trimHandlerInstalled = false;

  /// Cached native snapshot; [DeviceMemoryInfo.unknown] when the
  /// platform has no bridge (tests/desktop) — auto then stays
  /// standard instead of guessing.
  Future<DeviceMemoryInfo> deviceInfo() {
    if (_device != null) return Future.value(_device);
    return _deviceFuture ??= () async {
      try {
        final reply = await _channel.invokeMapMethod<dynamic, dynamic>(
          'getMemoryInfo',
        );
        return _device = reply == null
            ? DeviceMemoryInfo.unknown
            : DeviceMemoryInfo.fromMap(reply);
      } catch (_) {
        return _device = DeviceMemoryInfo.unknown;
      } finally {
        _deviceFuture = null;
      }
    }();
  }

  /// Resolve + publish the tier for [mode], applying the image
  /// cache budget immediately. Returns the resolved profile.
  /// Proxy budgets follow via hls_proxy reading [current] (and
  /// `HlsProxy.applyPerfProfile` for live sessions).
  Future<PerfProfile> applySmoothMode(SmoothMode mode) async {
    final device = mode == SmoothMode.auto ? await deviceInfo() : _device;
    final next = PerfProfile.resolve(mode, device);
    profile.value = next;
    if (_screeningDepth > 0) {
      next.applyTrimmedImageCache();
    } else {
      next.applyToImageCache();
    }
    return next;
  }

  /// Register the native onTrimMemory callback. [onTrim] receives
  /// the raw Android level; main wires it to image + proxy cache
  /// eviction. Safe to call once at startup.
  void installTrimHandler(void Function(int level) onTrim) {
    _onTrim = onTrim;
    if (_trimHandlerInstalled) return;
    _trimHandlerInstalled = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onTrimMemory') {
        final args = call.arguments;
        final level = args is Map ? (args['level'] as num?)?.toInt() ?? 0 : 0;
        handleTrimMemory(level);
      }
      return null;
    });
  }

  /// Evict image memory for a trim [level] and forward to the
  /// registered handler (proxy caches). Both tiers respond
  /// (v0.19 standard included, graded):
  /// - severity 1 (running moderate/low): drop live image
  ///   registrations and halve the caps — the cap setters
  ///   LRU-evict down to half immediately.
  /// - severity 2 (running critical / UI hidden / background):
  ///   clear everything, then halve the caps so re-caching while
  ///   backgrounded stays bounded.
  /// Full caps return on resume / profile re-apply.
  void handleTrimMemory(int level) {
    switch (trimSeverity(level)) {
      case 2:
        releaseListImageCache();
        current.applyTrimmedImageCache();
      case 1:
        PaintingBinding.instance.imageCache.clearLiveImages();
        current.applyTrimmedImageCache();
      default:
        break;
    }
    _onTrim?.call(level);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Background reclaim (v0.28.61, GPT建议⑤): trim only fired
    // on native memory pressure; a user simply leaving the app
    // kept poster+proxy caches resident until Android asked.
    // On pause/hidden with nothing playing, do a severity-1
    // reclaim (halve caps, drop live images, halve proxy
    // caches); resume restores full caps below.
    if ((state == AppLifecycleState.paused ||
            state == AppLifecycleState.hidden) &&
        !(isPlaybackActive?.call() ?? false)) {
      handleTrimMemory(TrimLevel.runningLow);
    }
    if (state == AppLifecycleState.resumed) {
      // A screening run backgrounded mid-way keeps its halved
      // caps on return (v0.25) — restoring full poster budget
      // while workers still run re-creates the peak.
      if (_screeningDepth > 0) {
        current.applyTrimmedImageCache();
      } else {
        current.applyToImageCache();
      }
    }
  }

  @visibleForTesting
  void debugReset() {
    _device = null;
    _deviceFuture = null;
    _screeningDepth = 0;
    profile.value = PerfProfile.standard;
  }
}
