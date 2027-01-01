import 'package:material_ui/material_ui.dart';

import 'services/quality.dart';

export 'services/quality.dart' show PlaybackQuality, DownloadQuality;

enum ThemeStyle { cute, glass, crystal, spring }

/// Player chrome skins: classic / 晶莹剔透 (crystal glass) / 如沐春风 (spring).
enum PlayerSkin { follow, classic, crystal, spring }

/// smooth = 流畅优先 (bigger cache, framedrop), quality = 画质优先.
enum PerfMode { smooth, quality }

/// 流畅模式 (v0.18 low-end): auto = detect low-RAM device,
/// on/off = user override.
enum SmoothMode { auto, on, off }

/// 梳理速度档位 (v0.19): how aggressively a manual 梳理 walks a
/// big source. Two-phase screening (quick list check for every
/// site, then deep playback verification only for sites with
/// content) runs at [quickConcurrency] / a narrower deep
/// concurrency derived in site_health's ScreeningSpeedPlan.
///
/// Default [fast]: a 1778-site source at the old concurrency 6 /
/// 12s-per-site deep chain took far too long to produce a usable
/// list. Low-end protection is NOT this enum's job — 流畅模式
/// (PerfProfile) still caps the effective concurrency below the
/// tier value on low-RAM devices, so fast on a Redmi Note 9 class
/// phone is throttled by the perf profile, not by the tier.
enum ScreeningSpeed {
  /// 快速： quick phase 16-way, first request capped at ~5s so
  /// dead/slow sites fall out as 待测 instead of stalling a slot.
  fast,

  /// 均衡： quick phase 8-way, gentler on network/battery.
  balanced,

  /// 省电： quick phase 3-way, longest timeouts, least warmup.
  eco,
}

extension ScreeningSpeedParams on ScreeningSpeed {
  String get label => switch (this) {
    ScreeningSpeed.fast => '快速',
    ScreeningSpeed.balanced => '均衡',
    ScreeningSpeed.eco => '省电',
  };

  String get description => switch (this) {
    ScreeningSpeed.fast => '首页+验播、增量缓存，大源推荐',
    ScreeningSpeed.balanced => '速度与耗电折中',
    ScreeningSpeed.eco => '并发最低、最省电，大源会慢一些',
  };

  /// Quick-phase (list/categories only) parallelism. Mirrored
  /// into [AppSettings.screeningConcurrency] so existing callers
  /// that read the legacy field get the tier value.
  int get quickConcurrency => switch (this) {
    ScreeningSpeed.fast => 24,
    ScreeningSpeed.balanced => 16,
    ScreeningSpeed.eco => 8,
  };

  /// Per-site deep-chain budget in seconds. Mirrored into
  /// [AppSettings.screeningTimeoutSeconds]; the validator derives
  /// its short first-request cap from this total (fast 12s → ~5s).
  int get perSiteTimeoutSeconds => switch (this) {
    ScreeningSpeed.fast => 6,
    ScreeningSpeed.balanced => 8,
    ScreeningSpeed.eco => 12,
  };

  /// Legacy migration (pre-v0.19 settings carried only a raw
  /// [AppSettings.screeningConcurrency]): the old default 6 was
  /// almost certainly untouched, so it upgrades to [fast] — that
  /// is the whole point of the tier. A deliberately lowered value
  /// (≤3) maps to [eco], a raised one (≥12) to [fast], the rest
  /// to [balanced].
  static ScreeningSpeed fromLegacyConcurrency(int? value) {
    if (value == null || value == 6) return ScreeningSpeed.fast;
    if (value <= 3) return ScreeningSpeed.eco;
    if (value >= 12) return ScreeningSpeed.fast;
    return ScreeningSpeed.balanced;
  }
}

/// Per-show 片头/片尾 mark (v0.21): intro = seconds to skip at
/// the start of every episode, outro = seconds remaining at
/// which playback jumps to the next episode. 0 = not set.
/// An explicit mark of 0/0 is meaningful: the user cleared this
/// show, so the legacy global default must not resurrect.
class SkipMark {
  const SkipMark({this.introSeconds = 0, this.outroSeconds = 0});

  final int introSeconds;
  final int outroSeconds;

  bool get isEmpty => introSeconds <= 0 && outroSeconds <= 0;

  SkipMark copyWith({int? introSeconds, int? outroSeconds}) => SkipMark(
    introSeconds: (introSeconds ?? this.introSeconds).clamp(0, 600),
    outroSeconds: (outroSeconds ?? this.outroSeconds).clamp(0, 600),
  );

  Map<String, dynamic> toJson() => {
    'intro': introSeconds,
    'outro': outroSeconds,
  };

  factory SkipMark.fromJson(Map<String, dynamic> j) {
    int v(String k) {
      final raw = j[k];
      if (raw is! num || !raw.isFinite) return 0;
      return raw.toInt().clamp(0, 600);
    }

    return SkipMark(introSeconds: v('intro'), outroSeconds: v('outro'));
  }

  @override
  bool operator ==(Object other) =>
      other is SkipMark &&
      other.introSeconds == introSeconds &&
      other.outroSeconds == outroSeconds;

  @override
  int get hashCode => Object.hash(introSeconds, outroSeconds);

  @override
  String toString() =>
      'SkipMark(intro: ${introSeconds}s, outro: ${outroSeconds}s)';
}

/// Title normalisation for per-show skip-mark keys: trim,
/// collapse internal whitespace, fold case. The same show
/// reached with slightly different spacing/casing still hits
/// its mark; episode/line names never enter the key, so every
/// episode and every line of the show shares one mark.
String normalizeSkipShowTitle(String title) =>
    title.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

/// User-customisable appearance / playback / network settings.
class AppSettings {
  const AppSettings({
    this.themeStyle = ThemeStyle.cute,
    this.darkMode = false,
    this.accentIndex = 0,
    this.radiusScale = 1.0,
    this.fontScale = 1.0,
    this.bgOpacity = 0.55,
    this.filterEnabled = false,
    this.customFilterWords = const [],
    this.autoUpdateHours = 24,
    this.userAgent = '',
    this.referer = '',
    this.cookie = '',
    this.proxy = '',
    this.timeoutSeconds = 25,
    this.retries = 2,
    this.skipIntroSeconds = 0,
    this.skipOutroSeconds = 0,
    this.bufferMb = 64,
    this.hwdec = 'auto-safe',
    this.subtitleSize = 16,
    this.subtitleColor = 0xFFFFFFFF,
    this.subtitleOffsetMs = 0,
    this.hideDeadChannels = false,
    this.playerSkin = PlayerSkin.follow,
    this.experimentalPerf = false,
    this.perfMode = PerfMode.smooth,
    this.maxEntriesPerSource = 5000,
    this.currentSiteKey = '',
    this.favoriteSiteKeys = const [],
    this.audioDelayMs = 0,
    this.bufferTier = 1,
    this.playerAspect = 0,
    this.hlsBitrate = 'max',
    this.localProxy = true,
    this.sleepTimerMinutes = 0,
    this.backgroundPlay = false,
    this.rememberRate = true,
    this.lastRate = 1.0,
    this.resumePrompt = true,
    this.searchHistory = const [],
    this.gestureHintShown = false,
    this.spiderJarEnabled = true,
    this.spiderJarApproved = const [],
    this.spiderJsEnabled = true,
    this.spiderJsApproved = const [],
    this.spiderDefaultOnV21 = true,
    this.autoHideUnavailableSites = true,
    this.playbackQuality = PlaybackQuality.auto,
    this.mobileDataSaver = false,
    this.mobileQualityCap = PlaybackQuality.p480,
    this.downloadQuality = DownloadQuality.follow,
    this.smoothMode = SmoothMode.auto,
    this.screeningSpeed = ScreeningSpeed.fast,
    this.screeningConcurrency = 24,
    this.screeningTimeoutSeconds = 6,
    this.aggregateByTitle = false,
    this.hideNoPosterOrDead = false,
    this.playerEngine = 'mpv',
    this.skipMarksByShow = const {},
  });

  final ThemeStyle themeStyle;
  final bool darkMode;
  final int accentIndex;
  final double radiusScale;
  final double fontScale;

  /// Glass card background opacity (通透风).
  final double bgOpacity;

  final bool filterEnabled;
  final List<String> customFilterWords;

  /// 0 = never auto-refresh.
  final int autoUpdateHours;

  final String userAgent;
  final String referer;
  final String cookie;

  /// e.g. http://127.0.0.1:7890 or socks5://127.0.0.1:1080 (mpv http-proxy).
  final String proxy;
  final int timeoutSeconds;
  final int retries;

  /// Legacy GLOBAL 片头/片尾 (pre-v0.21). Since v0.21 marks are
  /// per-show ([skipMarksByShow]); these globals survive only
  /// as the default a show without its own mark inherits (the
  /// settings-page sliders still edit this default).
  final int skipIntroSeconds;
  final int skipOutroSeconds;
  final int bufferMb;

  /// auto | auto-safe | no (software)
  final String hwdec;

  final double subtitleSize;
  final int subtitleColor;
  final int subtitleOffsetMs;
  final bool hideDeadChannels;
  final PlayerSkin playerSkin;
  final bool experimentalPerf;
  final PerfMode perfMode;

  /// Cap on expanded channels kept per subscription (truncation noted).
  final int maxEntriesPerSource;

  /// Currently selected MacCMS site (VodSite.key), '' = first supported.
  final String currentSiteKey;
  final List<String> favoriteSiteKeys;
  final int audioDelayMs;

  /// 0 small / 1 medium / 2 large buffer tier (player panel).
  final int bufferTier;
  final int playerAspect;

  /// HLS variant cap: max | no (auto) | min.
  final String hlsBitrate;

  /// Local HLS proxy with concurrent segment prefetch (v0.7). mpv's
  /// ffmpeg HLS demuxer fetches segments serially and reconnects per
  /// segment; the proxy prefetches ahead over keep-alive connections.
  final bool localProxy;
  final int sleepTimerMinutes; // 0=off
  final bool backgroundPlay;
  final bool rememberRate;
  final double lastRate;
  final bool resumePrompt;
  final List<String> searchHistory;
  final bool gestureHintShown;

  /// Spider jar support: default ON since v0.21 (user's informed
  /// decision — no per-jar confirmation, tapping a jar site uses
  /// it directly; the settings switch can still turn it off).
  /// Jar integrity checks (declared md5 verification at download)
  /// are unchanged. [spiderJarApproved] is legacy: pre-v0.21
  /// per-jar approval keys, kept only so the v0.21 migration can
  /// tell "used it, then switched it off" apart from the old
  /// untouched default-off, and so old configs round-trip. It no
  /// longer gates anything.
  final bool spiderJarEnabled;
  final List<String> spiderJarApproved;

  /// drpy JS rule execution: default ON since v0.21, same
  /// no-confirmation model as spider jars; the settings switch
  /// can still turn it off (drpy sites then stay on the
  /// static-field fallback). [spiderJsApproved] is legacy, like
  /// [spiderJarApproved].
  final bool spiderJsEnabled;
  final List<String> spiderJsApproved;

  /// v0.21 default-on migration marker. Pre-v0.21 installs
  /// persisted the old default `false` for both switches, which
  /// is indistinguishable from a manual off by value alone, so
  /// [AppSettings.fromJson] migrates exactly once: without this
  /// marker a stored `false` with no legacy approvals (never
  /// touched) becomes ON, while `false` WITH approvals (the
  /// user had it on, used it, then switched it off) stays off.
  /// Once the marker is persisted, the stored switch values are
  /// respected verbatim — a manual off after v0.21 stays off.
  final bool spiderDefaultOnV21;

  /// Auto-hide unavailable sites (v0.15, default ON): jar/JS
  /// sites whose support switch is off in settings and
  /// health-confirmed dead sites leave the picker list and
  /// counts, folded into a 「已屏蔽」 section that can be opened
  /// to view/restore. Turning jar/JS support back on un-hides
  /// the corresponding sites automatically.
  final bool autoHideUnavailableSites;

  /// Playback clarity cap (v0.16): auto adapts; a capped tier
  /// picks the highest HLS variant not above it.
  final PlaybackQuality playbackQuality;

  /// 移动网络省流： on cellular, cap playback at [mobileQualityCap]
  /// (480p default, 360p optional). Wi-Fi uses [playbackQuality].
  final bool mobileDataSaver;
  final PlaybackQuality mobileQualityCap;

  /// Download clarity, independent of playback (default follow).
  final DownloadQuality downloadQuality;

  /// Low-end 流畅模式 (v0.18): auto-detect low-RAM devices.
  final SmoothMode smoothMode;

  /// Site screening （梳理） speed tier (v0.19), default 快速.
  /// [screeningConcurrency] / [screeningTimeoutSeconds] are kept
  /// as mirrors of the tier's quick concurrency / per-site
  /// timeout: AppState's screening wiring reads those legacy
  /// fields, so selecting a tier syncs them (see copyWith /
  /// fromJson) and the tier takes effect without a wiring change.
  /// 流畅模式 still caps the effective concurrency below the
  /// mirror on low-RAM devices (PerfProfile).
  final ScreeningSpeed screeningSpeed;
  final int screeningConcurrency;
  final int screeningTimeoutSeconds;

  /// Home/VOD: aggregate same-title entries into one card (v0.18).
  final bool aggregateByTitle;

  /// Home/VOD: hide entries without poster or from dead sources.
  final bool hideNoPosterOrDead;

  /// Playback kernel: 'mpv' (default, media_kit PlayerPage —
  /// episode selection/progress/subtitles/cross-source live
  /// there) or 'media3' (native ExoPlayer second engine, one
  /// direct/HLS episode at a time; launch failure falls back
  /// to mpv). Any other stored value reads back as 'mpv'.
  final String playerEngine;

  /// Per-show 片头/片尾 marks (v0.21), keyed by
  /// [skipShowKey] (site + normalised title, or title alone
  /// when the entry has no site). Presence of a key means the
  /// user set/cleared this show explicitly — even 0/0 — so the
  /// legacy global default no longer applies to it. Insertion
  /// order is recency order for the size cap in [withSkipMark].
  final Map<String, SkipMark> skipMarksByShow;

  /// Accent picker palette (v0.17 softened with the themes): clay /
  /// mist tones instead of the old saturated pairs. Both gradient
  /// ends keep >= 3.5 contrast against the white bold button text
  /// drawn on them (asserted in test/theme_soft_test.dart).
  static const accents = <(String, Color, Color)>[
    ('Netflix红', Color(0xFFE50914), Color(0xFFB00610)),
    ('天空蓝', Color(0xFF1565C0), Color(0xFF42A5F5)),
    ('蜜柑橙', Color(0xFFBF360C), Color(0xFFFB8C00)),
    ('薄荷绿', Color(0xFF00796B), Color(0xFF26A69A)),
    ('葡萄紫', Color(0xFF7B1FA2), Color(0xFFAB47BC)),
    ('苹果绿', Color(0xFF2E7D32), Color(0xFF66BB6A)),
  ];

  PlayerSkin get effectivePlayerSkin => switch (playerSkin) {
    PlayerSkin.follow => switch (themeStyle) {
      ThemeStyle.crystal => PlayerSkin.crystal,
      ThemeStyle.spring => PlayerSkin.spring,
      _ => PlayerSkin.classic,
    },
    _ => playerSkin,
  };

  (Color, Color) get accentPair {
    final a = accents[accentIndex.clamp(0, accents.length - 1)];
    return (a.$2, a.$3);
  }

  /// Storage key for a show's skip mark: site + title when the
  /// entry knows its site, title alone otherwise. Lines and
  /// episodes are deliberately absent — switching line or
  /// episode within the show keeps the mark, while a different
  /// show (or the same title on a different site) is isolated.
  static String skipShowKey({required String siteKey, required String title}) {
    final t = normalizeSkipShowTitle(title);
    final site = siteKey.trim();
    return site.isEmpty ? 'title\u001f$t' : 'site\u001f$site\u001f$t';
  }

  /// The mark stored for exactly this show, or null when the
  /// user never set one. A title-only mark (saved from an
  /// entry without site info) is honoured as fallback for a
  /// sited entry of the same title; a different site's mark
  /// is never borrowed.
  SkipMark? ownSkipMark({required String siteKey, required String title}) {
    if (normalizeSkipShowTitle(title).isEmpty) return null;
    final exact = skipMarksByShow[skipShowKey(siteKey: siteKey, title: title)];
    if (exact != null) return exact;
    if (siteKey.trim().isNotEmpty) {
      return skipMarksByShow[skipShowKey(siteKey: '', title: title)];
    }
    return null;
  }

  bool hasOwnSkipMark({required String siteKey, required String title}) =>
      ownSkipMark(siteKey: siteKey, title: title) != null;

  /// Effective mark for a show: its own mark when set
  /// (including an explicit cleared 0/0), otherwise the legacy
  /// global values as the new-show default (migration: a
  /// pre-v0.21 global setting keeps working for every show
  /// until that show gets its own mark).
  SkipMark effectiveSkipMark({
    required String siteKey,
    required String title,
  }) =>
      ownSkipMark(siteKey: siteKey, title: title) ??
      SkipMark(
        introSeconds: skipIntroSeconds.clamp(0, 600),
        outroSeconds: skipOutroSeconds.clamp(0, 600),
      );

  /// Return settings with this show's mark updated. Only the
  /// named side changes; the other side materialises from the
  /// currently effective value, so setting 片头 on a show that
  /// inherited a legacy 片尾 does not silently drop the 片尾.
  /// The legacy globals are untouched (they remain the default
  /// for other shows). Capped at 500 shows, oldest evicted.
  AppSettings withSkipMark({
    required String siteKey,
    required String title,
    int? introSeconds,
    int? outroSeconds,
  }) {
    if (normalizeSkipShowTitle(title).isEmpty) return this;
    final base = effectiveSkipMark(siteKey: siteKey, title: title);
    final mark = base.copyWith(
      introSeconds: introSeconds,
      outroSeconds: outroSeconds,
    );
    final key = skipShowKey(siteKey: siteKey, title: title);
    final next = <String, SkipMark>{
      for (final e in skipMarksByShow.entries)
        if (e.key != key) e.key: e.value,
      key: mark,
    };
    while (next.length > 500) {
      next.remove(next.keys.first);
    }
    return copyWith(skipMarksByShow: next);
  }

  Map<String, String> get networkHeaders => {
    if (userAgent.isNotEmpty) 'User-Agent': userAgent,
    if (referer.isNotEmpty) 'Referer': referer,
    if (cookie.isNotEmpty) 'Cookie': cookie,
  };

  AppSettings copyWith({
    ThemeStyle? themeStyle,
    bool? darkMode,
    int? accentIndex,
    double? radiusScale,
    double? fontScale,
    double? bgOpacity,
    bool? filterEnabled,
    List<String>? customFilterWords,
    int? autoUpdateHours,
    String? userAgent,
    String? referer,
    String? cookie,
    String? proxy,
    int? timeoutSeconds,
    int? retries,
    int? skipIntroSeconds,
    int? skipOutroSeconds,
    int? bufferMb,
    String? hwdec,
    double? subtitleSize,
    int? subtitleColor,
    int? subtitleOffsetMs,
    bool? hideDeadChannels,
    PlayerSkin? playerSkin,
    bool? experimentalPerf,
    PerfMode? perfMode,
    int? maxEntriesPerSource,
    String? currentSiteKey,
    List<String>? favoriteSiteKeys,
    int? audioDelayMs,
    int? bufferTier,
    int? playerAspect,
    String? hlsBitrate,
    bool? localProxy,
    int? sleepTimerMinutes,
    bool? backgroundPlay,
    bool? rememberRate,
    double? lastRate,
    bool? resumePrompt,
    List<String>? searchHistory,
    bool? gestureHintShown,
    bool? spiderJarEnabled,
    List<String>? spiderJarApproved,
    bool? spiderJsEnabled,
    List<String>? spiderJsApproved,
    bool? spiderDefaultOnV21,
    bool? autoHideUnavailableSites,
    PlaybackQuality? playbackQuality,
    bool? mobileDataSaver,
    PlaybackQuality? mobileQualityCap,
    DownloadQuality? downloadQuality,
    SmoothMode? smoothMode,
    ScreeningSpeed? screeningSpeed,
    int? screeningConcurrency,
    int? screeningTimeoutSeconds,
    bool? aggregateByTitle,
    bool? hideNoPosterOrDead,
    String? playerEngine,
    Map<String, SkipMark>? skipMarksByShow,
  }) => AppSettings(
    themeStyle: themeStyle ?? this.themeStyle,
    darkMode: darkMode ?? this.darkMode,
    accentIndex: accentIndex ?? this.accentIndex,
    radiusScale: radiusScale ?? this.radiusScale,
    fontScale: fontScale ?? this.fontScale,
    bgOpacity: bgOpacity ?? this.bgOpacity,
    filterEnabled: filterEnabled ?? this.filterEnabled,
    customFilterWords: customFilterWords ?? this.customFilterWords,
    autoUpdateHours: autoUpdateHours ?? this.autoUpdateHours,
    userAgent: userAgent ?? this.userAgent,
    referer: referer ?? this.referer,
    cookie: cookie ?? this.cookie,
    proxy: proxy ?? this.proxy,
    timeoutSeconds: timeoutSeconds ?? this.timeoutSeconds,
    retries: retries ?? this.retries,
    skipIntroSeconds: skipIntroSeconds ?? this.skipIntroSeconds,
    skipOutroSeconds: skipOutroSeconds ?? this.skipOutroSeconds,
    bufferMb: bufferMb ?? this.bufferMb,
    hwdec: hwdec ?? this.hwdec,
    subtitleSize: subtitleSize ?? this.subtitleSize,
    subtitleColor: subtitleColor ?? this.subtitleColor,
    subtitleOffsetMs: subtitleOffsetMs ?? this.subtitleOffsetMs,
    hideDeadChannels: hideDeadChannels ?? this.hideDeadChannels,
    playerSkin: playerSkin ?? this.playerSkin,
    experimentalPerf: experimentalPerf ?? this.experimentalPerf,
    perfMode: perfMode ?? this.perfMode,
    maxEntriesPerSource: maxEntriesPerSource ?? this.maxEntriesPerSource,
    currentSiteKey: currentSiteKey ?? this.currentSiteKey,
    favoriteSiteKeys: favoriteSiteKeys ?? this.favoriteSiteKeys,
    audioDelayMs: audioDelayMs ?? this.audioDelayMs,
    bufferTier: bufferTier ?? this.bufferTier,
    playerAspect: playerAspect ?? this.playerAspect,
    hlsBitrate: hlsBitrate ?? this.hlsBitrate,
    localProxy: localProxy ?? this.localProxy,
    sleepTimerMinutes: sleepTimerMinutes ?? this.sleepTimerMinutes,
    backgroundPlay: backgroundPlay ?? this.backgroundPlay,
    rememberRate: rememberRate ?? this.rememberRate,
    lastRate: lastRate ?? this.lastRate,
    resumePrompt: resumePrompt ?? this.resumePrompt,
    searchHistory: searchHistory ?? this.searchHistory,
    gestureHintShown: gestureHintShown ?? this.gestureHintShown,
    spiderJarEnabled: spiderJarEnabled ?? this.spiderJarEnabled,
    spiderJarApproved: spiderJarApproved ?? this.spiderJarApproved,
    spiderJsEnabled: spiderJsEnabled ?? this.spiderJsEnabled,
    spiderJsApproved: spiderJsApproved ?? this.spiderJsApproved,
    spiderDefaultOnV21: spiderDefaultOnV21 ?? this.spiderDefaultOnV21,
    autoHideUnavailableSites:
        autoHideUnavailableSites ?? this.autoHideUnavailableSites,
    playbackQuality: playbackQuality ?? this.playbackQuality,
    mobileDataSaver: mobileDataSaver ?? this.mobileDataSaver,
    mobileQualityCap: mobileQualityCap ?? this.mobileQualityCap,
    downloadQuality: downloadQuality ?? this.downloadQuality,
    smoothMode: smoothMode ?? this.smoothMode,
    screeningSpeed: screeningSpeed ?? this.screeningSpeed,
    // Tier change re-syncs the legacy mirrors unless the caller
    // explicitly overrides them in the same call.
    screeningConcurrency:
        screeningConcurrency ??
        (screeningSpeed != null && screeningSpeed != this.screeningSpeed
            ? screeningSpeed.quickConcurrency
            : this.screeningConcurrency),
    screeningTimeoutSeconds:
        screeningTimeoutSeconds ??
        (screeningSpeed != null && screeningSpeed != this.screeningSpeed
            ? screeningSpeed.perSiteTimeoutSeconds
            : this.screeningTimeoutSeconds),
    aggregateByTitle: aggregateByTitle ?? this.aggregateByTitle,
    hideNoPosterOrDead: hideNoPosterOrDead ?? this.hideNoPosterOrDead,
    playerEngine: playerEngine ?? this.playerEngine,
    skipMarksByShow: skipMarksByShow ?? this.skipMarksByShow,
  );

  Map<String, dynamic> toJson() => {
    'themeStyle': themeStyle.name,
    'darkMode': darkMode,
    'accentIndex': accentIndex,
    'radiusScale': radiusScale,
    'fontScale': fontScale,
    'bgOpacity': bgOpacity,
    'filterEnabled': filterEnabled,
    'customFilterWords': customFilterWords,
    'autoUpdateHours': autoUpdateHours,
    'userAgent': userAgent,
    'referer': referer,
    'cookie': cookie,
    'proxy': proxy,
    'timeoutSeconds': timeoutSeconds,
    'retries': retries,
    'skipIntroSeconds': skipIntroSeconds,
    'skipOutroSeconds': skipOutroSeconds,
    'bufferMb': bufferMb,
    'hwdec': hwdec,
    'subtitleSize': subtitleSize,
    'subtitleColor': subtitleColor,
    'subtitleOffsetMs': subtitleOffsetMs,
    'hideDeadChannels': hideDeadChannels,
    'playerSkin': playerSkin.name,
    'experimentalPerf': experimentalPerf,
    'perfMode': perfMode.name,
    'maxEntriesPerSource': maxEntriesPerSource,
    'currentSiteKey': currentSiteKey,
    'favoriteSiteKeys': favoriteSiteKeys,
    'audioDelayMs': audioDelayMs,
    'bufferTier': bufferTier,
    'playerAspect': playerAspect,
    'hlsBitrate': hlsBitrate,
    'localProxy': localProxy,
    'sleepTimerMinutes': sleepTimerMinutes,
    'backgroundPlay': backgroundPlay,
    'rememberRate': rememberRate,
    'lastRate': lastRate,
    'resumePrompt': resumePrompt,
    'searchHistory': searchHistory,
    'gestureHintShown': gestureHintShown,
    'spiderJarEnabled': spiderJarEnabled,
    'spiderJarApproved': spiderJarApproved,
    'spiderJsEnabled': spiderJsEnabled,
    'spiderJsApproved': spiderJsApproved,
    'spiderDefaultOnV21': spiderDefaultOnV21,
    'autoHideUnavailableSites': autoHideUnavailableSites,
    'playbackQuality': playbackQuality.name,
    'mobileDataSaver': mobileDataSaver,
    'mobileQualityCap': mobileQualityCap.name,
    'downloadQuality': downloadQuality.name,
    'smoothMode': smoothMode.name,
    'screeningSpeed': screeningSpeed.name,
    'screeningConcurrency': screeningConcurrency,
    'screeningTimeoutSeconds': screeningTimeoutSeconds,
    'aggregateByTitle': aggregateByTitle,
    'hideNoPosterOrDead': hideNoPosterOrDead,
    'playerEngine': playerEngine,
    'skipMarksByShow': {
      for (final e in skipMarksByShow.entries) e.key: e.value.toJson(),
    },
    // v0.28.49: AI removed; marker keeps the playback proxy
    // as stored (see fromJson migration).
    'proxyDirectMigrated': true,
  };

  factory AppSettings.fromJson(Map<String, dynamic> j) {
    bool b(String k, bool d) => j[k] is bool ? j[k] as bool : d;
    int i(String k, int d) => j[k] is num ? (j[k] as num).toInt() : d;
    double f(String k, double d) => j[k] is num ? (j[k] as num).toDouble() : d;
    String t(String k, String d) => j[k]?.toString() ?? d;
    List<String> ls(String k) => j[k] is List
        ? (j[k] as List).map((e) => e.toString()).toList()
        : const [];
    var hw = t('hwdec', 'auto-safe');
    if (hw == 'auto' || hw.isEmpty) hw = 'auto-safe';
    // v0.21 spider default-on migration (see spiderDefaultOnV21):
    // runs once, when the marker is absent. A stored false with
    // no legacy approvals was the old untouched default -> ON;
    // false WITH approvals means the user used it and then
    // switched it off -> stays off. With the marker present the
    // stored values win verbatim (manual off stays off).
    final spiderMigrated = b('spiderDefaultOnV21', false);
    bool spiderEnabled(String key, String approvedKey) {
      if (spiderMigrated) return b(key, true);
      return b(key, false) || ls(approvedKey).isEmpty;
    }

    // v0.28.48 moved a Clash address the user had put in the
    // playback proxy (for the since-removed AI) out and cleared
    // playback to direct. v0.28.49 drops AI entirely: settings
    // already migrated (legacy AI-proxy key or the v49 marker)
    // keep the playback proxy exactly as stored; pre-v48
    // settings still get the one-time clear, playback direct.
    final proxyMigrated =
        j.containsKey('aiProxy') || b('proxyDirectMigrated', false);
    final legacyProxy = t('proxy', '');
    return AppSettings(
      themeStyle: ThemeStyle.values.firstWhere(
        (v) => v.name == j['themeStyle'],
        orElse: () => ThemeStyle.cute,
      ),
      darkMode: b('darkMode', false),
      accentIndex: i('accentIndex', 0),
      radiusScale: f('radiusScale', 1.0),
      fontScale: f('fontScale', 1.0),
      bgOpacity: f('bgOpacity', 0.55),
      filterEnabled: b('filterEnabled', false),
      customFilterWords: ls('customFilterWords'),
      autoUpdateHours: i('autoUpdateHours', 24),
      userAgent: t('userAgent', ''),
      referer: t('referer', ''),
      cookie: t('cookie', ''),
      proxy: proxyMigrated ? legacyProxy : '',
      timeoutSeconds: i('timeoutSeconds', 25),
      retries: i('retries', 2),
      skipIntroSeconds: i('skipIntroSeconds', 0),
      skipOutroSeconds: i('skipOutroSeconds', 0),
      bufferMb: i('bufferMb', 64),
      hwdec: hw,
      subtitleSize: f('subtitleSize', 16),
      subtitleColor: i('subtitleColor', 0xFFFFFFFF),
      subtitleOffsetMs: i('subtitleOffsetMs', 0),
      hideDeadChannels: b('hideDeadChannels', false),
      playerSkin: PlayerSkin.values.firstWhere(
        (v) => v.name == j['playerSkin'],
        orElse: () => PlayerSkin.follow,
      ),
      experimentalPerf: b('experimentalPerf', false),
      perfMode: PerfMode.values.firstWhere(
        (v) => v.name == j['perfMode'],
        orElse: () => PerfMode.smooth,
      ),
      maxEntriesPerSource: i('maxEntriesPerSource', 5000),
      currentSiteKey: t('currentSiteKey', ''),
      favoriteSiteKeys: ls('favoriteSiteKeys'),
      audioDelayMs: i('audioDelayMs', 0),
      bufferTier: i('bufferTier', 1).clamp(0, 2),
      playerAspect: i('playerAspect', 0).clamp(0, 4),
      hlsBitrate: t('hlsBitrate', 'max'),
      localProxy: b('localProxy', true),
      sleepTimerMinutes: i('sleepTimerMinutes', 0),
      backgroundPlay: b('backgroundPlay', false),
      rememberRate: b('rememberRate', true),
      lastRate: f('lastRate', 1.0),
      resumePrompt: b('resumePrompt', true),
      searchHistory: ls('searchHistory'),
      gestureHintShown: b('gestureHintShown', false),
      spiderJarEnabled: spiderEnabled('spiderJarEnabled', 'spiderJarApproved'),
      spiderJarApproved: ls('spiderJarApproved'),
      spiderJsEnabled: spiderEnabled('spiderJsEnabled', 'spiderJsApproved'),
      spiderJsApproved: ls('spiderJsApproved'),
      spiderDefaultOnV21: true,
      autoHideUnavailableSites: b('autoHideUnavailableSites', true),
      // Migrate the old HLS 画质 (max/no/min) when no clarity
      // setting exists yet: max -> 4K 原画， min -> 省流 360p.
      playbackQuality: j['playbackQuality'] != null
          ? PlaybackQuality.fromName(j['playbackQuality']?.toString())
          : switch (t('hlsBitrate', '')) {
              'max' => PlaybackQuality.p4k,
              'min' => PlaybackQuality.p360,
              _ => PlaybackQuality.auto,
            },
      mobileDataSaver: b('mobileDataSaver', false),
      mobileQualityCap: switch (PlaybackQuality.fromName(
        j['mobileQualityCap']?.toString(),
      )) {
        PlaybackQuality.p360 => PlaybackQuality.p360,
        _ => PlaybackQuality.p480,
      },
      downloadQuality: DownloadQuality.fromName(
        j['downloadQuality']?.toString(),
      ),
      smoothMode: SmoothMode.values.firstWhere(
        (v) => v.name == j['smoothMode'],
        orElse: () => SmoothMode.auto,
      ),
      // v0.19 tier migration: an explicit tier wins and its
      // mirrors are re-derived (stale mirror values ignored);
      // legacy settings map their raw concurrency onto a tier
      // (old default 6 → 快速）, preserving a customised timeout.
      screeningSpeed: _screeningSpeedFromJson(j),
      screeningConcurrency: _screeningSpeedFromJson(j).quickConcurrency,
      screeningTimeoutSeconds: j['screeningSpeed'] != null
          ? _screeningSpeedFromJson(j).perSiteTimeoutSeconds
          : i('screeningTimeoutSeconds', 12).clamp(3, 60),
      aggregateByTitle: b('aggregateByTitle', false),
      hideNoPosterOrDead: b('hideNoPosterOrDead', false),
      playerEngine: t('playerEngine', 'mpv') == 'media3' ? 'media3' : 'mpv',
      // Absent on pre-v0.21 settings: empty map, and every show
      // inherits the legacy globals via effectiveSkipMark.
      skipMarksByShow: _skipMarksFromJson(j['skipMarksByShow']),
    );
  }
}

Map<String, SkipMark> _skipMarksFromJson(Object? raw) {
  if (raw is! Map) return const {};
  final out = <String, SkipMark>{};
  // Cap on read as well as write (v0.22): a corrupt/oversized
  // persisted map must not make every settings save copy and
  // re-serialise an unbounded blob on the 片头 tap path.
  for (final e in raw.entries) {
    if (out.length >= 500) break;
    final key = e.key;
    final v = e.value;
    if (key is! String || key.isEmpty || key.length > 512) continue;
    if (v is Map) {
      out[key] = SkipMark.fromJson({
        for (final sub in v.entries)
          if (sub.key is String) sub.key as String: sub.value,
      });
    }
  }
  return out;
}

ScreeningSpeed _screeningSpeedFromJson(Map<String, dynamic> j) {
  final named = ScreeningSpeed.values
      .where((v) => v.name == j['screeningSpeed'])
      .firstOrNull;
  if (named != null) return named;
  final legacy = j['screeningConcurrency'];
  return ScreeningSpeedParams.fromLegacyConcurrency(
    legacy is num ? legacy.toInt() : null,
  );
}

/// Built-in sensitive-content filter vocabulary. Kept deliberately generic;
/// users can add their own words in settings.
const presetFilterWords = <String>[
  '成人',
  '18+',
  '情色',
  '色情',
  '裸',
  'av',
  'adult',
  'xxx',
  'porn',
  'sex',
  'erotic',
  'r18',
  '禁播',
  '午夜场',
];

bool isFilteredOut({
  required String title,
  required String group,
  required AppSettings settings,
}) {
  if (!settings.filterEnabled) return false;
  final haystack = '$title $group'.toLowerCase();
  for (final word in [...presetFilterWords, ...settings.customFilterWords]) {
    final w = word.trim().toLowerCase();
    if (w.isNotEmpty && haystack.contains(w)) return true;
  }
  return false;
}
