import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'models.dart';
import 'parsers/content_decoder.dart';
import 'parsers/json_catalog_parser.dart' show TvBoxConfigExtras;
import 'parsers/nested_expander.dart';
import 'parsers/source_adapter.dart';
import 'parsers/source_diagnostic.dart';
import 'parsers/url_normalizer.dart';
import 'parsers/xmltv_parser.dart';
import 'services/app_info.dart';
import 'services/cloud_drives.dart';
import 'services/error_log.dart';
import 'services/code_exec_guard.dart';
import 'services/crash_marker.dart';
import 'services/hls_proxy.dart';
import 'services/maccms.dart';
import 'services/pan_config_sync.dart';
import 'services/pan_host_client.dart';
import 'services/pan_share.dart';
import 'services/perf_profile.dart';
import 'services/playback_fallback.dart';
import 'services/quality.dart';
import 'services/site_engine.dart';
import 'services/site_health.dart';
import 'services/sniff_service.dart';
import 'services/spider_jar.dart';
import 'services/store.dart';
import 'services/user_source_http.dart';
import 'settings.dart';
import 'webdav.dart';

const _defaultUa =
    'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) '
    'Chrome/124.0 Mobile Safari/537.36 MochiPlay/0.4';

/// Central app state: settings, sources, entries, EPG, favorites,
/// history (max 10), WebDAV servers, channel health.
class AppState extends ChangeNotifier {
  AppState(this._store);

  final Store _store;

  /// Shared keep-alive client for USER-SOURCE requests only:
  /// subscriptions, nested lists, MacCMS/site APIs, parses
  /// interfaces, page scraping and stream probes. Tolerates bad
  /// certificates (see user_source_http.dart — same tradeoff as
  /// mpv tls-verify=no; user-added source servers often have broken
  /// certs). Credential-bearing traffic (cloud-drive/SMS login in
  /// cloud_drives.dart/cloud_sms.dart, WebDAV) does NOT use this
  /// client and keeps strict verification.
  final http.Client _client = createUserSourceClient();

  /// Parses-interface success/failure counters (rotation order),
  /// persisted to SharedPreferences; see ParseInterfaceStats.
  static const _parseStatsPrefsKey = 'parse_interface_stats_v1';

  /// Episodes that already popped the WebView sniffer via
  /// [resolveEpisode] this session — same episode only pops once
  /// (manual retry passes retryWebViewSniff to bypass).
  final Set<String> _webViewSniffedKeys = {};

  AppSettings settings = const AppSettings();
  List<SubscriptionSource> sources = [];
  final Map<String, List<MediaEntry>> _entriesBySource = {};
  Map<String, List<EpgProgram>> epg = {};
  List<MediaEntry> favorites = [];
  List<HistoryEntry> history = [];
  List<WebDavServer> webDavServers = [];
  List<CloudAccount> cloudAccounts = [];

  /// Entry speed results per network environment (v0.18):
  /// envKey -> (entryId -> latency ms; -1 = last probe failed),
  /// with the bucket's last-measured timestamp. Switching
  /// 直连/代理 × Wi-Fi/蜂窝 reads that bucket instead of
  /// re-probing everything. [health] is the active bucket.
  final Map<String, Map<String, int>> _healthByEnv = {};
  final Map<String, DateTime> _healthAtByEnv = {};
  String _healthEnvKey = SiteHealthService.defaultEnvKey;
  static const _healthByEnvPrefsKey = 'entry_health_by_env_v1';

  String get healthEnvKey => _healthEnvKey;

  /// When the active environment's entry results were measured.
  DateTime? get healthMeasuredAt => _healthAtByEnv[_healthEnvKey];

  Map<String, int> get health =>
      _healthByEnv.putIfAbsent(_healthEnvKey, () => {});

  set health(Map<String, int> value) => _healthByEnv[_healthEnvKey] = value;
  bool loading = true;
  bool probing = false;
  final Set<String> refreshing = {};

  /// Latest refresh request queued behind an in-flight refresh of
  /// the same source (v0.28.11): warehouse selection during a
  /// refresh used to be silently dropped (refreshSource returned
  /// early) and then clobbered by the in-flight refresh's stale
  /// captured record. The queued request re-runs right after.
  final Map<String, SubscriptionSource> _pendingRefresh = {};
  final Map<String, Completer<void>> _pendingRefreshDone = {};

  /// Site/source whose load was in flight when the previous
  /// process died (CrashMarker leftover, v0.28.11). The suspect
  /// site is not auto-loaded and the suspect source is not
  /// auto-refreshed this session, breaking the restart crash
  /// loop; a manual pick/refresh clears the suspicion.
  String? crashSuspectSiteKey;
  String? crashSuspectSiteName;
  String? _crashSuspectSourceId;
  DateTime _lastProgressPublish = DateTime.fromMillisecondsSinceEpoch(0);

  /// sourceId -> (expandedLists, totalLists) while refreshing.
  final Map<String, (int, int)> refreshProgress = {};

  /// TVBox sites per source (all kinds; jar/JS default on, v0.21).
  final Map<String, List<VodSite>> _sitesBySource = {};

  /// User-configured parses resolver interfaces per source, raw
  /// (aggregate markers included — they carry the expansion
  /// strategy; see ParseKind).
  final Map<String, List<ParseInterface>> _parsesBySource = {};
  List<ParseInterface> get allParseInterfaces =>
      _parsesBySource.values.expand((e) => e).toList();

  /// Top-level proxy/rules/doh/headers per source (v0.28.13),
  /// external string-URL refs already fetched+merged during
  /// refresh. Session-only: a refresh re-fetches them, so
  /// they are not persisted. Consumers (proxy/DNS/sniff
  /// injection) read [allConfigExtras].
  final Map<String, TvBoxConfigExtras> _extrasBySource = {};
  TvBoxConfigExtras get allConfigExtras => _extrasBySource.values.fold(
    const TvBoxConfigExtras(),
    (acc, e) => acc.merge(e),
  );

  /// Callable ordinary interfaces only, deduped (v0.25): what the
  /// manual 解析接口 picker lists and counts report. Aggregate
  /// markers (Demo/Web/Parallel/Sequence…) are not addresses and
  /// must never be listed as — or requested as — interfaces.
  List<ParseInterface> get parseInterfaces =>
      dedupeParseInterfaces(allParseInterfaces)
          .where((p) => p.isCallable)
          .toList();

  /// Planned parses interfaces for [flag] (v0.25): aggregates
  /// expanded, deduped, flag-matched first then historical success
  /// rate, capped at kParseMaxAttempts actual requests.
  List<ParseInterface> orderedParseInterfaces(String flag) =>
      PlaybackFallbackChain.orderParses(allParseInterfaces, flag);

  /// Record one parses-interface outcome; persists via the stats
  /// onChanged hook wired in [init]. The fallback chain records its
  /// own attempts, so only non-chain callers (player recovery /
  /// manual pick) need this — never record inside [resolveViaParse]
  /// itself or chain attempts would double-count.
  void recordParseResult(ParseInterface parse, {required bool ok}) =>
      ParseInterfaceStats.shared.record(parse, ok: ok);

  // Aggregation caches (v0.8 perf): allEntries/orderedEntries/etc.
  // used to re-filter the full catalog on every widget build.
  // v0.10: caches are invalidated ONLY when catalog data actually
  // changes (entries/sites/filter settings), not on every
  // notifyListeners(). Previously any notify (history write during
  // playback, probe batch, refresh progress tick) dropped every
  // cache, so the next build of each of the six tabs re-filtered
  // the whole 5000-entry catalog on the UI isolate.
  List<VodSite>? _allSitesCache;
  List<VodSite>? _supportedSitesCache;
  List<MediaEntry>? _allEntriesCache;
  List<MediaEntry>? _orderedCache;
  List<MediaEntry>? _vodCache;
  List<MediaEntry>? _liveCache;
  List<String>? _liveGroupsCache;
  List<String>? _vodGroupsCache;
  final Map<String?, List<MediaEntry>> _bySourceCache = {};

  /// displayEntries memo (v0.19): home/vod rebuilds used to
  /// re-run title aggregation (regex normalize + grouping + sort
  /// per entry) or allocate one AggregatedEntry + singleton list
  /// per entry on EVERY build, even though the input only
  /// changes with the catalog. Entries are matched element-wise
  /// by identity — callers pass freshly filtered lists
  /// (`.where(...).toList()`), so list identity alone would miss;
  /// an O(n) identity scan is far cheaper than re-aggregating.
  /// Bounded to [_displayCacheMax] inputs (home site/vod/source
  /// rows + vod grid); results only reference catalog entries
  /// already resident. Cleared with the other data caches, which
  /// is also when health (aggregation ranking) changes land.
  static const _displayCacheMax = 8;
  final List<(List<MediaEntry>, bool, List<AggregatedEntry>)> _displayCache =
      [];

  /// Drop aggregation caches after catalog data changed. Callers
  /// that only touch favorites/history/settings cosmetics must NOT
  /// call this — that is the whole point (see cache comment above).
  void _invalidateDataCaches() {
    _allSitesCache = null;
    _supportedSitesCache = null;
    _allEntriesCache = null;
    _orderedCache = null;
    _vodCache = null;
    _liveCache = null;
    _liveGroupsCache = null;
    _vodGroupsCache = null;
    _bySourceCache.clear();
    _displayCache.clear();
    _searchIndex = null;
  }

  /// Refresh progress (sourceId -> (done,total)) as its own
  /// notifier: progress ticks used to notifyListeners() the whole
  /// app, rebuilding all six tabs per nested list expanded.
  final ValueNotifier<Map<String, (int, int)>> refreshProgressNotifier =
      ValueNotifier(const {});

  void _publishProgress() {
    refreshProgressNotifier.value = Map.of(refreshProgress);
  }

  // Prebuilt lowercase search index over allEntries, rebuilt lazily
  // after data changes instead of lowercasing 5000 titles/groups
  // on every keystroke.
  List<(MediaEntry, String)>? _searchIndex;

  /// Last search result memo (v0.28.22): the search page rebuilds
  /// on every aggregate-search progress tick, and re-scanning the
  /// whole catalog index per rebuild janked exactly while site
  /// results streamed in. Keyed by query + index identity, so a
  /// data invalidation (new index list) misses naturally.
  String? _searchMemoQuery;
  List<(MediaEntry, String)>? _searchMemoIndex;
  List<MediaEntry> _searchMemoResult = const [];

  List<MediaEntry> searchEntries(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return const [];
    final index = _searchIndex ??= [
      for (final e in allEntries) (e, '${e.title}\n${e.group}'.toLowerCase()),
    ];
    if (_searchMemoQuery == q && identical(_searchMemoIndex, index)) {
      return _searchMemoResult;
    }
    final out = <MediaEntry>[];
    for (final (entry, haystack) in index) {
      if (haystack.contains(q)) {
        out.add(entry);
        if (out.length >= 200) break;
      }
    }
    _searchMemoQuery = q;
    _searchMemoIndex = index;
    return _searchMemoResult = out;
  }

  List<VodSite> get allSites =>
      _allSitesCache ??= _sitesBySource.values.expand((e) => e).toList();

  /// Supported sites, favorites first.
  List<VodSite> get supportedSites {
    if (_supportedSitesCache != null) return _supportedSitesCache!;
    final favs = settings.favoriteSiteKeys;
    final list = allSites.where(siteSupported).toList();
    list.sort((a, b) {
      final fa = favs.contains(a.key) ? 0 : 1;
      final fb = favs.contains(b.key) ? 0 : 1;
      return fa.compareTo(fb);
    });
    return _supportedSitesCache = list;
  }

  /// Whether [site] can be browsed now: non-jar kinds always; jar
  /// sites whenever Spider jar support is on (default ON since
  /// v0.21, no per-jar approval — tapping a jar site uses it
  /// directly; md5 integrity verification still runs at jar
  /// download). Only the settings master switch gates jar sites.
  bool siteSupported(VodSite site) {
    if (site.supported) return true;
    return settings.spiderJarEnabled &&
        site.kind == SiteKind.jar &&
        site.jarUrl.isNotEmpty;
  }

  /// Site content-level validation (v0.15). Listeners attach
  /// directly (picker sheet) instead of forwarding to the whole
  /// app, so a probe batch doesn't rebuild every tab per verdict.
  /// Deep checks walk list → detail/episodes → resolve → stream
  /// probe on a sample (concurrency 3, 25s/site budget inside the
  /// validator, 30s service cap); quick checks only prove the
  /// home list has entries. Retries/sampling/防误杀 live in
  /// [SiteContentValidator], so the service itself never retries
  /// a whole chain.
  late final SiteHealthService siteHealth = SiteHealthService(
    probe: _validateSiteHealth,
    concurrency: 6,
    deepConcurrency: 3,
    timeout: const Duration(seconds: 8),
    deepTimeout: const Duration(seconds: 30),
  );

  /// Screening parallelism from settings, clamped so a huge
  /// source cannot heat the phone (v0.18).
  int get screeningConcurrency =>
      PerfProfileService.instance.current.effectiveScreeningConcurrency(
        clampScreeningConcurrency(settings.screeningConcurrency),
      );

  /// Per-site screening timeout from settings, clamped (v0.18).
  Duration get screeningTimeout => Duration(
    seconds: clampScreeningTimeoutSeconds(settings.screeningTimeoutSeconds),
  );

  /// Validator budgeted by the current screening timeout: the
  /// whole chain gets [screeningTimeout], each stage a share of
  /// it, so one dead site frees its worker slot on time.
  SiteContentValidator? _validatorCache;
  int? _validatorCacheTotalSeconds;

  /// One validator instance per timeout setting (v0.28.49):
  /// its home-entry cache lets the deep phase reuse the quick
  /// phase's entries instead of re-walking home per site.
  /// Sampling is 2 entries (was 3) and the stream probe caps
  /// at 3s — the serial jar lane should not idle on probes.
  SiteContentValidator get _siteValidator {
    final total = screeningTimeout;
    if (_validatorCache != null &&
        _validatorCacheTotalSeconds == total.inSeconds) {
      return _validatorCache!;
    }
    final stageSeconds = (total.inSeconds ~/ 2).clamp(3, 8);
    _validatorCacheTotalSeconds = total.inSeconds;
    return _validatorCache = SiteContentValidator(
      // Screening/validation fetches are byte-capped (v0.25);
      // browsing keeps the unbounded fetch.
      clientFor: (site) => siteClient(site, screening: true),
      resolveEpisode: _resolveForValidation,
      probeStream: _probeStreamUrl,
      stageTimeout: Duration(seconds: stageSeconds),
      probeTimeout: const Duration(seconds: 3),
      totalTimeout: total,
      maxSamples: 2,
    );
  }

  /// Current network-environment bucket key (proxy setting ×
  /// last-known network kind). [refreshNetworkEnvironment]
  /// re-reads the platform channel before a run.
  String get currentEnvKey => screeningEnvKey(
    viaProxy: settings.proxy.trim().isNotEmpty,
    networkKind: NetworkTypeService.instance.lastKnown.name,
  );

  /// Re-read Wi-Fi/蜂窝 and switch verdict + entry-health buckets
  /// to the matching environment. Results from other environments
  /// stay saved; nothing re-probes on switch.
  Future<String> refreshNetworkEnvironment() async {
    final kind = await NetworkTypeService.instance
        .current(force: true)
        .timeout(
          const Duration(seconds: 2),
          onTimeout: () => NetworkTypeService.instance.lastKnown,
        );
    final env = screeningEnvKey(
      viaProxy: settings.proxy.trim().isNotEmpty,
      networkKind: kind.name,
    );
    _applyEnvironment(env);
    return env;
  }

  void _applyEnvironment(String env) {
    final siteChanged = siteHealth.setEnvironment(env);
    final healthChanged = env != _healthEnvKey;
    if (healthChanged) _healthEnvKey = env;
    if (siteChanged || healthChanged) {
      if (settings.hideDeadChannels || settings.hideNoPosterOrDead) {
        _invalidateDataCaches();
      }
      notifyListeners();
    }
  }

  /// Persist entry-health buckets (with timestamps) alongside the
  /// legacy flat health map the store keeps.
  Future<void> _saveHealthByEnv() async {
    _healthAtByEnv[_healthEnvKey] = DateTime.now();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _healthByEnvPrefsKey,
        jsonEncode({
          for (final e in _healthByEnv.entries)
            e.key: {
              'at': _healthAtByEnv[e.key]?.millisecondsSinceEpoch,
              'values': e.value,
            },
        }),
      );
    } catch (_) {
      // Best-effort; the flat store copy still persists.
    }
    await _store.saveHealth(health);
  }

  Future<void> _loadHealthByEnv() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_healthByEnvPrefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      decoded.forEach((env, bucket) {
        if (bucket is! Map) return;
        final values = bucket['values'];
        if (values is Map) {
          _healthByEnv[env.toString()] = {
            for (final e in values.entries)
              e.key.toString(): (e.value as num?)?.toInt() ?? -1,
          };
        }
        final at = bucket['at'];
        if (at is num) {
          _healthAtByEnv[env.toString()] = DateTime.fromMillisecondsSinceEpoch(
            at.toInt(),
          );
        }
      });
    } catch (_) {
      // Corrupt bucket cache must never block startup.
    }
  }

  /// Sites automatic screening removed as 无资源 (fresh verdicts),
  /// with stage + reason — diagnostics wiring: map each record to
  /// FilteredSiteInfo(name: r.name, kindLabel: r.kindLabel,
  /// reason: r.diagnosticReason) for SiteDiagnostics.buildReport's
  /// filteredSites parameter.
  List<FilteredSiteRecord> get filteredSites => filteredSiteRecords(
    allSites,
    healthOf: siteHealth.healthOf,
    now: DateTime.now(),
    ttl: siteHealth.ttl,
  );

  /// Whether a drpy/JS-rule site is held back by the settings
  /// master switch. Since v0.21 JS support is default ON with no
  /// per-rule approval, so this is only true after the user
  /// manually switched JS support off (the site then stays on
  /// the static-field fallback and is shielded by 自动屏蔽）.
  bool drpySiteLocked(VodSite site) =>
      site.kind == SiteKind.drpy && !settings.spiderJsEnabled;

  /// Sync the drpy execution gate in site_engine. That gate
  /// still checks a per-rule approval list; with confirmations
  /// removed (v0.21) the master switch is the only decision, so
  /// when it is on every known drpy rule source is passed as
  /// approved. Called from [siteClient] before any client is
  /// built, so a newly added source's rules are covered on
  /// first use, and from [updateSettings]/[init].
  void _syncDrpyGate() {
    SiteEngine.drpyJsEnabled = settings.spiderJsEnabled;
    SiteEngine.drpyJsApproved = settings.spiderJsEnabled
        ? [
            ...settings.spiderJsApproved,
            for (final site in allSites)
              if (site.kind == SiteKind.drpy) SiteEngine.drpyApprovalKey(site),
          ]
        : const [];
  }

  /// Sites the picker shields under 自动屏蔽不可用： jar/drpy
  /// sites whose master switch is off in settings. Confirmed-dead
  /// sites are shielded by health verdict in the grouping itself.
  Set<String> get lockedSiteKeys => {
    for (final s in allSites)
      if ((isUnlockableJarSiteKey(s) && !settings.spiderJarEnabled) ||
          drpySiteLocked(s))
        s.key,
  };

  static bool isUnlockableJarSiteKey(VodSite s) =>
      s.kind == SiteKind.jar && s.jarUrl.isNotEmpty;

  /// Background screening progress (own notifier: ticks must not
  /// rebuild the whole app). Null = never screened this session.
  final ValueNotifier<SiteScreeningProgress?> screeningNotifier = ValueNotifier(
    null,
  );

  bool _screeningRunning = false;
  bool _screeningCancel = false;

  /// (sourceId, mode) — mode: normal / force / retryFailed / resume.
  final List<(String, String)> _screeningQueue = [];

  /// Interrupted screening checkpoints per source (v0.18),
  /// persisted so 断点续梳 survives backgrounding/process death.
  final Map<String, ScreeningCheckpoint> screeningCheckpoints = {};
  static const _screeningCheckpointsPrefsKey = 'screening_checkpoints_v1';

  ScreeningCheckpoint? screeningCheckpointFor(String sourceId) =>
      screeningCheckpoints[sourceId];

  bool hasScreeningCheckpoint(String sourceId) {
    final checkpoint = screeningCheckpoints[sourceId];
    return checkpoint != null && !checkpoint.isComplete;
  }

  /// Sites of [sourceId] whose standing verdict is a failure —
  /// the 仅重试失败项 target count.
  int failedSiteCountForSource(String sourceId) =>
      (_sitesBySource[sourceId] ?? const <VodSite>[])
          .where(siteSupported)
          .where((s) => isScreeningFailure(siteHealth.healthOf(s)))
          .length;

  Future<void> _loadScreeningCheckpoints() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_screeningCheckpointsPrefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      decoded.forEach((key, value) {
        if (value is Map) {
          final checkpoint = ScreeningCheckpoint.fromJson(
            value.cast<String, dynamic>(),
          );
          if (!checkpoint.isComplete && checkpoint.total > 0) {
            screeningCheckpoints[key.toString()] = checkpoint;
          }
        }
      });
    } catch (_) {
      // Corrupt checkpoint cache must never block startup.
    }
  }

  Future<void>? _checkpointSaveFuture;
  bool _checkpointSaveQueued = false;

  /// Persist checkpoints, coalescing overlaps (v0.25): the old
  /// path fired an unawaited full encode+write every second of
  /// a run and overlapping saves each re-encoded the whole
  /// (then verdict-duplicating) blob. Now one write in flight,
  /// at most one queued re-write of the latest state, encoded
  /// by streaming (encodeScreeningCheckpoints) in the slim
  /// fingerprint-only format. Awaiting callers wait for the
  /// queued write too, so the final flush is durable.
  Future<void> _saveScreeningCheckpoints() {
    final running = _checkpointSaveFuture;
    if (running != null) {
      _checkpointSaveQueued = true;
      return running;
    }
    final future = () async {
      try {
        do {
          _checkpointSaveQueued = false;
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(
            _screeningCheckpointsPrefsKey,
            encodeScreeningCheckpoints(screeningCheckpoints),
          );
        } while (_checkpointSaveQueued);
      } catch (_) {
        // Best-effort; verdicts themselves persist separately.
      } finally {
        _checkpointSaveFuture = null;
      }
    }();
    return _checkpointSaveFuture = future;
  }

  /// Mid-run checkpoint save (v0.25): verdicts first, then the
  /// checkpoint that claims them done — same SharedPreferences
  /// file, so a checkpoint reaching disk implies its verdicts
  /// are in the same write. Slim checkpoints rely on this.
  Future<void> _saveCheckpointAndVerdicts() async {
    await siteHealth.flushPersistence();
    await _saveScreeningCheckpoints();
  }

  /// Last manual 梳理 summary per source (v0.16, persisted).
  /// Loaded at startup and only read there — startup never
  /// screens. Updated when a manual run finishes or is cancelled
  /// (partial results kept).
  final Map<String, ScreeningRecord> screeningRecords = {};
  static const _screeningRecordsPrefsKey = 'screening_records_v1';

  ScreeningRecord? screeningRecordFor(String sourceId) =>
      screeningRecords[sourceId];

  /// Most recent manual 梳理 across sources (picker subtitle).
  ScreeningRecord? get lastScreeningRecord {
    ScreeningRecord? best;
    for (final r in screeningRecords.values) {
      if (best == null || r.at.isAfter(best.at)) best = r;
    }
    return best;
  }

  bool get screeningRunning => _screeningRunning;

  int siteCountForSource(String sourceId) =>
      _sitesBySource[sourceId]?.length ?? 0;

  /// Subscription source the current site belongs to
  /// (v0.28.49): the 订阅 tab highlights it so switching
  /// between multiple sources is unambiguous.
  String? get currentSourceId => currentSite?.sourceId;

  bool isCurrentSource(String sourceId) =>
      sourceId.isNotEmpty && currentSourceId == sourceId;

  /// Switch the current site to the best site of [source]
  /// (health-ranked, non-content/crash suspects excluded).
  /// Returns the chosen site, or null when the source has no
  /// usable site.
  Future<VodSite?> selectSource(SubscriptionSource source) async {
    final sites = (_sitesBySource[source.id] ?? const <VodSite>[])
        .where(siteSupported)
        .toList();
    if (sites.isEmpty) return null;
    final best = fallbackCandidates(
      sites,
      excludeKeys: {?crashSuspectSiteKey},
      healthOf: siteHealth.healthOf,
      now: DateTime.now(),
      limit: 1,
    );
    final target = best.isNotEmpty ? best.first : sites.first;
    await selectSite(target);
    return target;
  }

  Future<void> _loadScreeningRecords() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_screeningRecordsPrefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      decoded.forEach((key, value) {
        if (value is Map) {
          final record = ScreeningRecord.fromJson(
            value.cast<String, dynamic>(),
          );
          screeningRecords[key.toString()] = record;
        }
      });
    } catch (_) {
      // Corrupt record cache must never block startup.
    }
  }

  Future<void> _saveScreeningRecords() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _screeningRecordsPrefsKey,
        jsonEncode({
          for (final e in screeningRecords.entries) e.key: e.value.toJson(),
        }),
      );
    } catch (_) {
      // Best-effort; verdicts themselves persist separately.
    }
  }

  void cancelScreening() {
    if (_screeningRunning && !_screeningCancel) {
      ErrorLog.breadcrumb('screening', '用户取消梳理');
    }
    _screeningCancel = true;
  }

  /// Dismiss a finished screening summary.
  void dismissScreening() {
    if (!(screeningNotifier.value?.running ?? false)) {
      screeningNotifier.value = null;
    }
  }

  /// Legacy screening engine, retained but unreachable from
  /// the UI: 梳理 was removed (verdicts kept disagreeing with
  /// reality) in favour of manual 测速 ([speedTestSites]).
  /// Nothing calls this — not startup, not source add/refresh,
  /// not subscription auto-update, no button anywhere.
  /// Without [force], sites with a standing verdict (same
  /// fingerprint) are kept as-is and only new/changed/pending
  /// sites are checked; [force] re-evaluates every supported site.
  void startManualScreening(String sourceId, {bool force = false}) {
    _enqueueScreening(sourceId, force ? 'force' : 'normal');
  }

  /// 仅重试失败项 (v0.18): re-measure only sites whose standing
  /// verdict is a failure （超时/403/格式不支持/无资源/DNS/其他）.
  void retryFailedScreening(String sourceId) =>
      _enqueueScreening(sourceId, 'retryFailed');

  /// 断点续梳 (v0.18): finish an interrupted run from its
  /// checkpoint; already-measured sites are not re-walked.
  void resumeScreening(String sourceId) =>
      _enqueueScreening(sourceId, 'resume');

  void _enqueueScreening(String sourceId, String mode) {
    if (!_screeningQueue.any((e) => e.$1 == sourceId)) {
      _screeningQueue.add((sourceId, mode));
    }
    if (!_screeningRunning) {
      // ignore: unawaited_futures
      _runScreeningQueue();
    }
  }

  /// Legacy: re-evaluate every source's sites. No UI entry.
  void startManualScreeningAll({bool force = false}) {
    for (final source in sources) {
      if (siteCountForSource(source.id) > 0) {
        startManualScreening(source.id, force: force);
      }
    }
  }

  Future<void> _runScreeningQueue() async {
    _screeningRunning = true;
    // Screening memory downgrade (v0.25, 1331-site flash-crash
    // audit): release/halve the poster cache, serialise jar/JS
    // execution (1+1), and — when nothing is playing — halve
    // proxy/prewarm session caches, so the workers' peak does
    // not stack on caches nothing needs during the run. All
    // restored in the finally; refcounted against overlap.
    PerfProfileService.instance.beginScreeningDowngrade();
    CodeExecGuards.beginScreening();
    if (!HlsProxy.instance.playbackDemandActive) {
      HlsProxy.instance.trimCaches(TrimLevel.runningLow);
      // v0.27 梳理降峰: resident drpy WebViews (60-180MiB) from
      // earlier browsing stack on the screening peak; release
      // them before workers start (rules re-init on demand,
      // screening's own JS sites recreate at most the capped
      // session count). Skipped while playing — playback may
      // still need its resolve session.
      unawaited(SiteEngine.releaseDrpySessions());
    }
    try {
      // v0.27: whole screening tree is background priority for
      // jar/JS execution — user taps during screening jump the
      // queue instead of throwing 「spider jar 正忙」.
      await CodeExecGuards.runBackground(() async {
        while (_screeningQueue.isNotEmpty) {
          final (sourceId, mode) = _screeningQueue.removeAt(0);
          ErrorLog.breadcrumb(
            'screening',
            '开始梳理「${sourceName(sourceId)}」mode=$mode',
          );
          await _screenSource(sourceId, mode: mode);
          ErrorLog.breadcrumb(
            'screening',
            '梳理结束「${sourceName(sourceId)}」'
                '${_screeningCancel ? '（已取消）' : ''}',
          );
          if (_screeningCancel) {
            _screeningQueue.clear();
            break;
          }
        }
      });
    } finally {
      _screeningRunning = false;
      _screeningCancel = false;
      CodeExecGuards.endScreening();
      PerfProfileService.instance.endScreeningDowngrade();
    }
  }

  Future<void> _screenSource(String sourceId, {String mode = 'normal'}) async {
    final force = mode == 'force';
    // Measure under the current network environment; verdicts
    // land in that bucket only (v0.18).
    final env = await refreshNetworkEnvironment();
    // Queue-layer non-content filter (v0.28.12): filtering only
    // inside checkAll desyncs checkpoint totals and the resume
    // checkpoint never completes.
    final sites = (_sitesBySource[sourceId] ?? const <VodSite>[])
        .where(
          (s) =>
              siteSupported(s) &&
              !isNonContentSite(s) &&
              !isKnownCrashSuspectSite(s),
        )
        .toList();
    final name = sourceName(sourceId);
    var liveSampled = 0;
    var liveDead = 0;
    // Progress publish throttle (v0.25): publish() rescans all
    // sites + failure counts (O(n)) and rebuilds every
    // screeningNotifier listener; onProgress fires per landed
    // site, so a 1331-site run did that 1331 times (O(n²)
    // health lookups + UI rebuild churn stacked on the
    // workers). Running publishes coalesce to ~3/sec; the
    // initial/final publishes pass force.
    var lastPublish = DateTime.fromMillisecondsSinceEpoch(0);
    void publish(
      int done,
      int total, {
      required bool running,
      bool force = false,
    }) {
      final now = DateTime.now();
      if (!force &&
          running &&
          now.difference(lastPublish).inMilliseconds < 300) {
        return;
      }
      lastPublish = now;
      final at = DateTime.now();
      var playable = 0, hasContent = 0, removed = 0;
      for (final s in sites) {
        switch (siteHealthTier(siteHealth.healthOf(s), at, siteHealth.ttl)) {
          case 0:
            playable++;
          case 1:
            hasContent++;
          case 3:
            removed++;
        }
      }
      screeningNotifier.value = SiteScreeningProgress(
        sourceId: sourceId,
        sourceName: name,
        done: done,
        total: total,
        kept: playable + hasContent,
        removed: removed,
        pending: sites.length - playable - hasContent - removed,
        running: running,
        cancelled: _screeningCancel && !running,
        playable: playable,
        hasContent: hasContent,
        liveSampled: liveSampled,
        liveDead: liveDead,
        failureCounts: screeningFailureCounts(
          sites,
          healthOf: siteHealth.healthOf,
        ),
      );
    }

    // Standing verdicts are kept (v0.16): a site whose fingerprint
    // already has a deep verdict is not re-walked unless the user
    // forced a full 重新梳理. New/changed sites (new fingerprint),
    // pending and manually-restored sites are (re-)evaluated.
    bool needsDeep(VodSite s) {
      if (s.key == crashSuspectSiteKey) return false;
      // v0.28.49: hasContent that was never deep-verified
      // queues for 验播； stale verdicts expire (see
      // screeningNeedsCheck). Fresh playable/noResource reuse.
      return screeningNeedsCheck(
        siteHealth.healthOf(s),
        DateTime.now(),
        force: force,
      );
    }

    // Favorites + current first so the sites the user actually
    // opens get verdicts early in a long screening run.
    final favs = settings.favoriteSiteKeys.toSet();
    int rank(VodSite s) => s.key == settings.currentSiteKey
        ? 0
        : favs.contains(s.key)
        ? 1
        : 2;

    // Checkpoint (v0.18): resume reuses the interrupted run's
    // queue + completed verdicts; every other mode starts a fresh
    // checkpoint for its own queue. Completed verdicts are merged
    // back into the service in case verdict persistence lagged.
    final prior = mode == 'resume' ? screeningCheckpoints[sourceId] : null;
    final List<VodSite> queue;
    var checkpointDone = 0;
    if (prior != null) {
      siteHealth.importVerdicts({
        for (final e in prior.completed.entries) e.key: e.value.toJson(),
      });
      final queued = prior.queueFingerprints.toSet();
      queue =
          sites
              .where(
                (s) =>
                    queued.contains(s.fingerprint) &&
                    !prior.isDone(s.fingerprint),
              )
              .toList()
            ..sort((a, b) => rank(a).compareTo(rank(b)));
      checkpointDone = prior.done;
    } else {
      queue = switch (mode) {
        // 仅重试失败项: only standing failures, force re-measured.
        'retryFailed' =>
          sites
              .where((s) => isScreeningFailure(siteHealth.healthOf(s)))
              .toList(),
        _ => sites.where(needsDeep).toList(),
      }..sort((a, b) => rank(a).compareTo(rank(b)));
    }
    final totalQueued = checkpointDone + queue.length;
    final checkpoint = ScreeningCheckpoint(
      sourceId: sourceId,
      queueFingerprints:
          prior?.queueFingerprints ?? [for (final s in queue) s.fingerprint],
      completed: {...?prior?.completed},
      completedFingerprints: {...?prior?.completedFingerprints},
      failureCounts: prior?.failureCounts,
      updatedAt: DateTime.now(),
      envKey: env,
    );
    screeningCheckpoints[sourceId] = checkpoint;
    // Verdicts first: a resumed legacy checkpoint's completed
    // verdicts were just merged into the service, and the slim
    // checkpoint written next no longer carries them.
    await _saveCheckpointAndVerdicts();
    var lastCheckpointSave = DateTime.now();
    _screeningCancel = false;
    publish(checkpointDone, totalQueued, running: true, force: true);
    // Explicit plan (v0.25): quick keeps the user's speed tier
    // (perf-capped in smooth mode), deep is capped by the
    // memory tier — standard 4 / smooth 1, not the fast plan's
    // 8. Previously the bare concurrency override inferred
    // deep=8 on standard, stacking 8 full chains + 2+2 jar/JS
    // executions on the resident catalog/caches.
    final profile = PerfProfileService.instance.current;
    final plan = ScreeningSpeedPlan.forSpeed(settings.screeningSpeed)
        .cappedByPerf(
          maxQuick: screeningConcurrency,
          maxDeep: profile.screeningDeepConcurrencyCap,
        );
    await siteHealth.checkAll(
      queue,
      force: force || mode == 'retryFailed' || mode == 'resume',
      // v0.28.49: manual 梳理 deep-verifies playback (quick
      // home → deep detail/resolve/probe), jar sites included.
      // Quick-only screening never produced a playable verdict,
      // so 能播 counts were stale/zero and results did not match
      // real playback. Fresh playable sites are skipped by
      // checkAll; hasContent sites go straight to deep.
      depth: SiteCheckDepth.deep,
      deepCodeSites: true,
      plan: plan,
      isCancelled: () => _screeningCancel,
      // v0.20: 梳理 yields bandwidth to active playback.
      playbackActive: () => HlsProxy.instance.playbackDemandActive,
      onSiteDone: (site, health) {
        // O(1) in-place record (v0.25; was a full map copy).
        checkpoint.recordCompleted(
          site.fingerprint,
          health,
          at: DateTime.now(),
        );
        screeningCheckpoints[sourceId] = checkpoint;
        // Throttled落盘 (v0.25): at most ~1 write/2.5s (+ final
        // flush below), verdicts before checkpoint, coalesced.
        // The slim checkpoint + batched verdict flush make each
        // write far smaller than the old 1s full-verdict
        // rewrite; process death loses at most ~2.5s of
        // completions, which resume simply re-walks.
        final now = DateTime.now();
        if (now.difference(lastCheckpointSave).inMilliseconds >= 2500) {
          lastCheckpointSave = now;
          // ignore: unawaited_futures
          _saveCheckpointAndVerdicts();
        }
      },
      onProgress: (done, total) =>
          publish(checkpointDone + done, totalQueued, running: true),
    );
    // Live entries: sample-probe streams (≤20/source, grouped
    // round-robin) instead of bulk-probing thousands; definitive
    // dead entries are written back to the entry health map.
    if (!_screeningCancel && mode != 'retryFailed') {
      final live = await sampleLiveEntriesForSource(sourceId);
      liveSampled = live.sampled;
      liveDead = live.dead;
    }
    final finished = !_screeningCancel && checkpoint.isComplete;
    publish(
      finished ? totalQueued : checkpoint.done,
      totalQueued,
      running: false,
      force: true,
    );
    // Persist the summary + every verdict landed so far. On
    // cancel/interruption the checkpoint stays for 断点续梳 and
    // the summary record keeps the partial counts (existing
    // mechanism); a finished run clears its checkpoint.
    final progress = screeningNotifier.value;
    if (progress != null) {
      screeningRecords[sourceId] = ScreeningRecord(
        sourceId: sourceId,
        at: DateTime.now(),
        playable: progress.playable,
        hasContent: progress.hasContent,
        removed: progress.removed,
        pending: progress.pending,
        cancelled: progress.cancelled,
        failureCounts: progress.failureCounts,
        envKey: env,
      );
      await _saveScreeningRecords();
    }
    if (finished) {
      screeningCheckpoints.remove(sourceId);
    }
    await _saveCheckpointAndVerdicts();
    notifyListeners();
  }

  /// Sample-probe one source's live entries (max 20, group
  /// round-robin, concurrency 4, 5s/stream, dead retried once).
  /// Alive entries record latency, definitively dead ones -1 in
  /// the same [health] map playback results use; inconclusive
  /// (timeout/403/5xx) entries are left untouched （防误杀）.
  Future<({int sampled, int alive, int dead})> sampleLiveEntriesForSource(
    String sourceId, {
    int max = 20,
  }) async {
    final sample = sampleLiveEntries(
      _entriesBySource[sourceId] ?? const [],
      max: max,
    );
    if (sample.isEmpty) return (sampled: 0, alive: 0, dead: 0);
    var alive = 0, dead = 0, next = 0;
    var changed = false;
    Future<void> worker() async {
      while (next < sample.length) {
        final entry = sample[next++];
        final start = DateTime.now();
        var result = await _probeStreamUrl(entry.url, entry.headers);
        if (result.isDead) {
          result = await _probeStreamUrl(entry.url, entry.headers);
        }
        if (result.isAlive) {
          alive++;
          health[entry.id] = DateTime.now().difference(start).inMilliseconds;
          changed = true;
        } else if (result.isDead) {
          dead++;
          health[entry.id] = -1;
          changed = true;
        }
      }
    }

    final sampleWorkers = HlsProxy.instance.playbackDemandActive ? 1 : 4;
    await Future.wait([
      for (var i = 0; i < sampleWorkers && i < sample.length; i++) worker(),
    ]);
    if (changed) {
      if (settings.hideDeadChannels || settings.hideNoPosterOrDead) {
        _invalidateDataCaches();
      }
      await _saveHealthByEnv();
      notifyListeners();
    }
    return (sampled: sample.length, alive: alive, dead: dead);
  }

  /// Content-level site validation entry point for [siteHealth].
  /// Only supported sites are checked — a jar site whose master
  /// switch is off in settings is never executed just to see
  /// whether it works; it stays pending.
  Future<SiteHealth> _validateSiteHealth(
    VodSite site,
    SiteCheckDepth depth,
    void Function(SiteCheckStage stage) onStage,
  ) {
    if (!siteSupported(site)) {
      return Future.value(
        SiteHealth(
          status: SiteHealthStatus.partial,
          level: SiteHealthLevel.pending,
          stage: SiteCheckStage.list,
          depth: depth,
          reason: switch (site.kind) {
            SiteKind.unknown => '未知站点类型 type=${site.type}，未探测',
            SiteKind.jar when site.jarUrl.isEmpty =>
              'jar 站点但配置未声明 spider jar 地址，未探测',
            SiteKind.jar => 'jar 支持已在设置关闭，未探测',
            _ => '站点形态不支持，未探测',
          },
          checkedAt: DateTime.now(),
        ),
      );
    }
    return _siteValidator.validate(site, depth: depth, onStage: onStage);
  }

  /// Resolver for validation: the existing playback resolution
  /// chain (site play() → parses interfaces → scrape; no WebView —
  /// background validation must never pop UI), with the
  /// sampled entry pinned to its site when the parser left
  /// siteKey empty.
  Future<Episode> _resolveForValidation(
    VodSite site,
    MediaEntry entry,
    Episode episode,
  ) {
    final fixed = entry.siteKey.isNotEmpty
        ? entry
        : MediaEntry(
            id: entry.id,
            title: entry.title,
            url: entry.url,
            kind: entry.kind,
            poster: entry.poster,
            group: entry.group,
            sourceId: entry.sourceId,
            description: entry.description,
            year: entry.year,
            rating: entry.rating,
            tvgId: entry.tvgId,
            headers: entry.headers,
            episodes: entry.episodes,
            remoteId: entry.remoteId,
            siteKey: site.key,
            siteName: site.name,
          );
    return resolveEpisode(fixed, episode);
  }

  /// Stream probe: Range GET reading at most 64KB with a 5s cap,
  /// classified by [classifyStreamResponse] (m3u8 must carry
  /// #EXTM3U + segments; media 200/206 with bytes is alive;
  /// 404/410 dead; 403/5xx/timeout inconclusive).
  Future<StreamProbeResult> _probeStreamUrl(
    String url,
    Map<String, String> headers,
  ) async {
    try {
      final request = http.Request('GET', Uri.parse(url))
        ..headers.addAll({
          ..._fetchHeaders,
          ...headers,
          'Range': 'bytes=0-65535',
        });
      final streamed = await _client
          .send(request)
          .timeout(const Duration(seconds: 5));
      final bytes = <int>[];
      final done = Completer<void>();
      late final StreamSubscription<List<int>> sub;
      final timer = Timer(const Duration(seconds: 5), () {
        if (!done.isCompleted) done.complete();
      });
      sub = streamed.stream.listen(
        (chunk) {
          bytes.addAll(chunk);
          if (bytes.length >= 65536 && !done.isCompleted) done.complete();
        },
        onError: (_) {
          if (!done.isCompleted) done.complete();
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );
      await done.future;
      timer.cancel();
      await sub.cancel();
      final head = bytes.length > 65536 ? bytes.sublist(0, 65536) : bytes;
      return classifyStreamResponse(
        url: url,
        statusCode: streamed.statusCode,
        contentType: streamed.headers['content-type'],
        headText: utf8.decode(head, allowMalformed: true),
        byteCount: head.length,
      );
    } catch (e) {
      return switch (classifyHealthError(e)) {
        HealthErrorKind.definitive => StreamProbeResult.dead(
          readableHealthReason(e),
        ),
        HealthErrorKind.timeout => const StreamProbeResult.inconclusive(
          '播放地址探活超时，未验播',
        ),
        HealthErrorKind.inconclusive => StreamProbeResult.inconclusive(
          readableHealthReason(e),
        ),
      };
    }
  }

  /// Delete cached jars (settings action); the next jar use
  /// re-downloads and re-verifies the declared md5. Also drops
  /// the legacy pre-v0.21 approval list.
  Future<void> clearSpiderJars() async {
    SessionCodeApprovals.clearJar();
    await SpiderJarService.instance.clearCache();
    await updateSettings(settings.copyWith(spiderJarApproved: const []));
    _invalidateDataCaches();
    notifyListeners();
  }

  /// In-session site override for auto-fallback attempts
  /// (v0.28.12): attempts must not pollute the persisted
  /// default; only a successful load persists.
  String? _sessionSiteKey;

  VodSite? get currentSite {
    final supported = supportedSites;
    if (supported.isEmpty) return null;
    VodSite? byKey(String? key) {
      for (final site in supported) {
        if (site.key == key) return site;
      }
      return null;
    }

    final session = byKey(_sessionSiteKey);
    if (session != null) return session;
    final persisted = byKey(settings.currentSiteKey);
    // Default must be browsable (v0.28.12): a persisted
    // 配置中心/公告 pseudo-site, crash suspect, or fresh
    // noResource verdict falls through to the best candidate
    // instead of replaying the failure chain every launch.
    if (persisted != null &&
        persisted.key != crashSuspectSiteKey &&
        !isNonContentSite(persisted) &&
        // changeable:0 （配置中心等） never becomes the
        // persisted default (v0.28.13); manual entry goes
        // through the session override instead.
        !persisted.changeableLocked &&
        siteHealth.healthOf(persisted).effectiveLevel !=
            SiteHealthLevel.noResource) {
      return persisted;
    }
    final candidates = fallbackCandidates(
      supported,
      excludeKeys: {?crashSuspectSiteKey},
      healthOf: siteHealth.healthOf,
      now: DateTime.now(),
      limit: 1,
    );
    if (candidates.isNotEmpty) return candidates.first;
    for (final site in supported) {
      if (!isNonContentSite(site) && !site.changeableLocked) return site;
    }
    for (final site in supported) {
      if (!site.changeableLocked) return site;
    }
    return supported.first;
  }

  Future<void> selectSite(VodSite site, {bool persist = true}) {
    // v0.28.17: switching sites supersedes queued interactive
    // spider calls from the previous site — drop them before
    // they start (running native calls finish, results are
    // generation-discarded by the caller).
    CodeExecGuards.bumpJarEpoch();
    // A manual pick is explicit intent: it clears crash
    // suspicion for that site and breadcrumbs the switch so a
    // native crash during its load is attributable.
    if (crashSuspectSiteKey == site.key) {
      crashSuspectSiteKey = null;
      crashSuspectSiteName = null;
    }
    ErrorLog.breadcrumb(
      'site-switch',
      '选择站点 ${site.name} kind=${site.kind.name} key=${site.key}',
    );
    // changeable:0 sites （配置中心） open for manual entry
    // but must never persist as the default site
    // (v0.28.13): route them through the session override
    // so the next launch returns to a real content site.
    if (!persist || site.changeableLocked) {
      _sessionSiteKey = site.key;
      notifyListeners();
      return Future.value();
    }
    _sessionSiteKey = null;
    return updateSettings(settings.copyWith(currentSiteKey: site.key));
  }

  /// User toggle for 换源 (changeable tri-state): closing
  /// writes 2, reopening writes 1, persisted with the site
  /// so a config reload merges it back (config 0 still
  /// wins). A config-locked site (0) refuses the toggle —
  /// returns false and changes nothing.
  Future<bool> setSiteChangeable(VodSite site, {required bool enabled}) async {
    if (site.changeableLocked) return false;
    final list = _sitesBySource[site.sourceId];
    if (list == null) return false;
    final i = list.indexWhere((s) => s.key == site.key);
    if (i < 0 || list[i].changeableLocked) return false;
    list[i] = list[i].copyWith(changeable: enabled ? 1 : 2);
    await _store.saveSites(site.sourceId, list);
    _invalidateDataCaches();
    notifyListeners();
    return true;
  }

  Future<void> toggleFavoriteSite(VodSite site) async {
    final favs = [...settings.favoriteSiteKeys];
    if (favs.contains(site.key)) {
      favs.remove(site.key);
    } else {
      favs.insert(0, site.key);
    }
    await updateSettings(settings.copyWith(favoriteSiteKeys: favs));
  }

  bool isFavoriteSite(VodSite site) =>
      settings.favoriteSiteKeys.contains(site.key);

  MacCmsClient macCms(VodSite site, {bool screening = false}) => MacCmsClient(
    site,
    siteFetch: screening ? _screeningSiteFetch : _siteFetch,
  );

  /// Streamed, byte-capped request (v0.28.22): the body aborts
  /// mid-download past [maxBytes] instead of buffering unbounded
  /// (config/site/parse downloads all funnel through here now;
  /// screening keeps its own tighter cap below). Error bodies
  /// are only preview-collected ([errorBodyCapBytes]) — a 500
  /// page never needs the full config budget. [timeout] bounds
  /// the header wait and, separately, the body stream.
  Future<
    ({
      int statusCode,
      List<int> bodyBytes,
      Map<String, String> headers,
      Uri? finalUrl,
    })
  >
  _sendCapped(
    http.Request request, {
    required int maxBytes,
    required String label,
    required Duration timeout,
    int errorBodyCapBytes = 64 * 1024,
    http.Client? client,
  }) async {
    final resp = await (client ?? _client).send(request).timeout(timeout);
    final isError = resp.statusCode < 200 || resp.statusCode >= 300;
    final cap = isError && errorBodyCapBytes < maxBytes
        ? errorBodyCapBytes
        : maxBytes;
    final bytes = await collectCappedBytes(
      resp.stream,
      maxBytes: cap,
      timeout: timeout,
      label: label,
    );
    return (
      statusCode: resp.statusCode,
      bodyBytes: bytes,
      headers: resp.headers,
      finalUrl: resp.request?.url,
    );
  }

  /// Byte-capped fetch for screening/validation (v0.25): streams
  /// the body and aborts past the tier cap instead of buffering
  /// an unbounded reply per worker. Oversized screening replies
  /// throw an inconclusive error: the site lands as 待测， never
  /// removed. Browsing/config fetches have their own (larger)
  /// caps since v0.28.22 — see [PerfProfile.configFetchMaxBytes]
  /// / [PerfProfile.siteFetchMaxBytes].
  Future<String> _screeningSiteFetch(
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
  }) async {
    _throwIfHostCircuitOpen(uri);
    final request = http.Request(body == null ? 'GET' : 'POST', uri)
      ..headers.addAll({
        ..._fetchHeaders,
        ...allConfigExtras.headersForHost(uri.host),
        ...headers,
      });
    if (body != null) request.body = body;
    final http.StreamedResponse resp;
    try {
      resp = await _client.send(request).timeout(const Duration(seconds: 10));
    } catch (e) {
      sharedHostCircuitBreaker.recordFailure(uri.host);
      rethrow;
    }
    if (hostFailureStatus(resp.statusCode)) {
      sharedHostCircuitBreaker.recordFailure(uri.host);
    } else {
      sharedHostCircuitBreaker.recordSuccess(uri.host);
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      // Drain-cancel so the socket is released promptly.
      // ignore: unawaited_futures
      resp.stream.listen(null).cancel();
      throw Exception('站点返回 HTTP ${resp.statusCode}，可换个站点试试');
    }
    final bytes = await collectCappedBytes(
      resp.stream,
      maxBytes: PerfProfileService.instance.current.screeningFetchMaxBytes,
      timeout: const Duration(seconds: 10),
    );
    return ContentDecoder.decode(
      bytes,
      contentType: resp.headers['content-type'],
    );
  }

  void _throwIfHostCircuitOpen(Uri uri) {
    final remaining = sharedHostCircuitBreaker.openRemaining(uri.host);
    if (remaining != null) {
      throw Exception(
        '站点主机 ${uri.host} 连续请求失败已暂时熔断，'
        '${remaining.inSeconds + 1} 秒后自动重试，可换个站点',
      );
    }
  }

  /// In-flight + short-TTL GET coalescing (v0.28.36): home,
  /// category and detail paths routinely request the same URL
  /// within a second of each other (tab rebuild + prewarm +
  /// tap); identical GETs share one request, and a success is
  /// reused for [siteFetchTtl]. POSTs and screening fetches
  /// (which measure the host) never coalesce.
  // 30s (was 3s, v0.28.48): category switches / re-taps /
  // search repeats within half a minute reuse the GET instead
  // of repaying DNS+TCP+TLS+server time. Explicit source
  // refresh after 30s still refetches; POSTs never cache.
  static const siteFetchTtl = Duration(seconds: 30);
  final Map<String, Future<String>> _siteFetchInFlight = {};
  final Map<String, ({String text, DateTime at})> _siteFetchCache = {};

  Future<String> _siteFetch(
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
    int? maxBytes,
    String label = '站点返回',
  }) {
    if (body != null) {
      return _siteFetchNow(
        uri,
        headers: headers,
        body: body,
        maxBytes: maxBytes,
        label: label,
      );
    }
    final key =
        '$uri|${(headers.entries.toList()..sort((a, b) => a.key.compareTo(b.key))).map((e) => '${e.key}=${e.value}').join('&')}';
    final cached = _siteFetchCache[key];
    if (cached != null && DateTime.now().difference(cached.at) < siteFetchTtl) {
      return Future.value(cached.text);
    }
    final inFlight = _siteFetchInFlight[key];
    if (inFlight != null) return inFlight;
    final future = _siteFetchNow(
      uri,
      headers: headers,
      maxBytes: maxBytes,
      label: label,
    );
    _siteFetchInFlight[key] = future;
    unawaited(
      future
          .then<void>((text) {
            if (text.length < 2 * 1024 * 1024) {
              _siteFetchCache[key] = (text: text, at: DateTime.now());
              while (_siteFetchCache.length > 128) {
                _siteFetchCache.remove(_siteFetchCache.keys.first);
              }
            }
          }, onError: (_) {})
          .whenComplete(() {
            if (identical(_siteFetchInFlight[key], future)) {
              _siteFetchInFlight.remove(key);
            }
          }),
    );
    return future;
  }

  Future<String> _siteFetchNow(
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
    int? maxBytes,
    String label = '站点返回',
    bool strict = false,
  }) async {
    if (!strict) _throwIfHostCircuitOpen(uri);
    final request = http.Request(body == null ? 'GET' : 'POST', uri)
      ..headers.addAll({
        ..._fetchHeaders,
        // TVBox top-level headers extras (v0.28.36): host-matched
        // declared headers apply under explicit caller headers.
        ...allConfigExtras.headersForHost(uri.host),
        ...headers,
      });
    if (body != null) request.body = body;
    final ({
      int statusCode,
      List<int> bodyBytes,
      Map<String, String> headers,
      Uri? finalUrl,
    })
    resp;
    try {
      resp = await _sendCapped(
        request,
        maxBytes:
            maxBytes ?? PerfProfileService.instance.current.siteFetchMaxBytes,
        label: label,
        timeout: const Duration(seconds: 10),
        // Code-bearing fetches (config / jar-adjacent rules) use
        // strict TLS (v0.28.36); content fetches keep the
        // user-source tolerance for broken-cert source servers.
        client: strict ? sharedStrictClient : null,
      );
    } catch (e) {
      if (!strict) sharedHostCircuitBreaker.recordFailure(uri.host);
      rethrow;
    }
    if (!strict) {
      if (hostFailureStatus(resp.statusCode)) {
        sharedHostCircuitBreaker.recordFailure(uri.host);
      } else {
        sharedHostCircuitBreaker.recordSuccess(uri.host);
      }
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw Exception('站点返回 HTTP ${resp.statusCode}，可换个站点试试');
    }
    return ContentDecoder.decode(
      resp.bodyBytes,
      contentType: resp.headers['content-type'],
    );
  }

  /// Strict-TLS fetch for code-bearing payloads (v0.28.36):
  /// drpy JS rules and XPath rule JSON. A MITM swapping a rule
  /// gets code execution in the WebView engine, so these never
  /// ride the trust-all user-source client. (Jar downloads are
  /// native HttpURLConnection — already strict.)
  Future<String> _strictSiteFetch(
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
  }) => _siteFetchNow(uri, headers: headers, body: body, strict: true);

  /// Browsing client for any site kind. [screening] routes its
  /// fetches through the byte-capped screening fetch (v0.25);
  /// jar clients execute natively and are capped by
  /// CodeExecGuards + the spider result cap instead.
  SiteClient siteClient(VodSite site, {bool screening = false}) {
    _syncDrpyGate();
    SiteClient wrap(SiteClient client) {
      // 我的网盘 (v0.28.30): 123/迅雷/移动 lines are host
      // self-parsed (spider credential sync never satisfied the
      // Wex MyPan shell); other lines delegate to the spider.
      // Screening keeps the plain spider client so health probes
      // measure the site, not the user's drives.
      if (!screening && isMyPanSite(site)) {
        return MyPanHostClient(
          site,
          client,
          accounts: () => cloudAccounts,
          onAccountUpdated: (account) async {
            try {
              await saveCloudAccount(account);
            } catch (e) {
              ErrorLog.breadcrumb(
                'pan-host',
                '宿主自解析凭据回写失败 ${account.kind.name}：$e',
              );
            }
          },
        );
      }
      return client;
    }

    if (site.kind == SiteKind.jar) {
      if (!siteSupported(site)) {
        throw Exception(
          site.jarUrl.isEmpty
              ? '该站点未声明 jar 地址，无法使用'
              : 'Spider jar 支持已在设置关闭（开启后可用）',
        );
      }
      return _SlotProxyClient(site, wrap(SpiderJarClient(site)));
    }
    final inner =
        (site.kind == SiteKind.maccmsJson || site.kind == SiteKind.maccmsXml)
        ? macCms(site, screening: screening)
        : SiteEngine.clientFor(
            site,
            fetch: screening ? _screeningSiteFetch : _siteFetch,
            strictFetch: _strictSiteFetch,
          );
    return _SlotProxyClient(site, wrap(inner));
  }

  /// Host pan-share resolution as a chain stage (v0.28.5):
  /// returns a direct-stream episode or throws the readable
  /// PanShare reason (needLogin guidance included).
  Future<Episode> resolvePanEpisode(Episode episode) async {
    final result = await PanShare.resolveEpisode(
      episode,
      accounts: cloudAccounts,
    );
    await persistPanResolveAccount(result);
    if (!result.isReady) throw Exception(result.message);
    return Episode(
      name: episode.name,
      url: result.url,
      alternates: episode.alternates,
      headers: {...episode.headers, ...result.headers},
      flag: episode.flag,
    );
  }

  /// Resolve a needsResolve episode to a direct stream, same stage
  /// order as the player's PlaybackFallbackChain (v0.15): site
  /// engine play() → planned parses interfaces (aggregates
  /// expanded, deduped, flag + success-rate order, ≤8 requests
  /// inside an 18s budget, v0.25) →
  /// scrape the play page (static + iframe recursion) → WebView
  /// sniffing. Errors name the site kind and every stage tried, so
  /// 「不能播放」 is diagnosable.
  ///
  /// The WebView stage opens UI, so it is opt-in: only callers in a
  /// user-initiated playback flow pass [allowWebViewSniff] (the
  /// player path goes through the chain, which has its own guard).
  /// Background callers — site-health validation above all — must
  /// leave it off so screening never pops a WebView. Even when
  /// allowed, the same episode pops at most once per session unless
  /// [retryWebViewSniff] (manual retry) is set. [webViewSniff]
  /// overrides the native sniffer (tests).
  Future<Episode> resolveEpisode(
    MediaEntry entry,
    Episode episode, {
    bool allowWebViewSniff = false,
    bool retryWebViewSniff = false,
    WebViewSniffer? webViewSniff,
  }) async {
    if (!episode.needsResolve) return episode;
    // Streaming-scheme addresses are direct streams: try as-is
    // before any site/parse resolving (v0.24).
    final directUrl = normalizePlayUrl(episode.url.trim());
    if (isDirectStreamSchemeUrl(directUrl)) {
      return Episode(
        name: episode.name,
        url: directUrl,
        headers: episode.headers,
        flag: episode.flag,
      );
    }
    final site = allSites.where((s) => s.key == entry.siteKey).firstOrNull;
    if (site == null) throw Exception('站点已不存在，请刷新订阅源');
    final stages = <String>[];
    Episode? resolved;
    try {
      resolved = await siteClient(site).play(entry, episode);
      if (!resolved.needsResolve) return resolved;
      stages.add('站点解析返回页面地址（需再解析）');
    } catch (e) {
      stages.add('站点解析失败：${_readableError(e)}');
    }
    // 网盘分享链接（spider 返回 parse=1 + 分享链接，或站点解析
    // 失败但剧集本身就是分享链接）：走宿主网盘解析（登录凭据
    // 转存取直链），不要拿分享链接去喂外部解析接口——那 4 个
    // 接口对网盘链接只会超时/请求失败（用户日志实证）。
    final panTarget = PanShare.fromEpisode(resolved ?? episode);
    if (panTarget != null && panTarget.shareId.isNotEmpty) {
      final pan = await PanShare.resolve(panTarget, accounts: cloudAccounts);
      await persistPanResolveAccount(pan);
      if (pan.isReady) {
        return Episode(
          name: episode.name,
          url: pan.url,
          headers: {...episode.headers, ...pan.headers},
          flag: episode.flag,
        );
      }
      stages.add('网盘解析：${pan.message}');
    }
    // Pan-auth failure: parse interfaces/scrape cannot supply a
    // cookie; fail fast with login guidance (v0.28.5, was 8.5-35s
    // of interface timeouts after every auth msg).
    if (stages.any((s) => PanConfigSync.isPanAuthError(s))) {
      throw Exception(
        '「${site.name}」播放地址解析失败。'
        '${PanConfigSync.authGuidance(stages.join('；'))}'
        '（已尝试：${stages.join('；')}）',
      );
    }
    final pageUrl = normalizePlayUrl((resolved?.url ?? episode.url).trim());
    // Streaming-scheme addresses (rtsp/ftp/…) are direct streams:
    // hand them to the player as-is instead of resolving (v0.24).
    if (isDirectStreamSchemeUrl(pageUrl)) {
      return Episode(
        name: episode.name,
        url: pageUrl,
        headers: episode.headers,
        flag: episode.flag,
      );
    }
    // v0.24 gating (mirrors PlaybackFallbackChain): parses
    // interfaces try ANY non-empty target — opaque episode ids,
    // relative paths, custom schemes included; only scraping /
    // WebView below require an http(s) page. Pre-v0.24 a non-http
    // target skipped every stage.
    if (pageUrl.isNotEmpty && PanShare.detect(pageUrl) != null) {
      stages.add('网盘分享链接不走外部解析接口');
    } else if (pageUrl.isNotEmpty) {
      // Parses interfaces from the user's own config, planned
      // (v0.25): aggregates expanded + deduped + capped at
      // kParseMaxAttempts requests inside kParseBudget, failures
      // summarised in ONE stage line instead of one per interface.
      final parses = orderedParseInterfaces(episode.flag);
      if (parses.isEmpty) stages.add('配置里没有可调用的解析接口');
      final budgetSw = Stopwatch()..start();
      var tried = 0;
      var budgetHit = false;
      final failKinds = <String, int>{};
      void noteFail(String kind) =>
          failKinds[kind] = (failKinds[kind] ?? 0) + 1;
      for (final parse in parses) {
        final remaining = kParseBudget - budgetSw.elapsed;
        if (tried > 0 && remaining <= Duration.zero) {
          budgetHit = true;
          break;
        }
        tried++;
        try {
          final r = await resolveViaParse(parse, pageUrl).timeout(
            remaining < const Duration(seconds: 8)
                ? remaining
                : const Duration(seconds: 8),
          );
          final accepted = acceptedResolvedUrl(
            r.url,
            base: pageUrl,
            target: pageUrl,
          );
          if (accepted != null) {
            recordParseResult(parse, ok: true);
            return Episode(
              name: episode.name,
              url: accepted,
              headers: {...episode.headers, ...r.headers},
              flag: episode.flag,
            );
          }
          recordParseResult(parse, ok: false);
          noteFail('未返回直链');
        } on TimeoutException {
          recordParseResult(parse, ok: false);
          noteFail('超时');
        } catch (e) {
          recordParseResult(parse, ok: false);
          noteFail('请求失败');
        }
      }
      if (tried > 0) {
        final kinds = [
          for (final k in const ['超时', '未返回直链', '请求失败'])
            if ((failKinds[k] ?? 0) > 0) '$k${failKinds[k]}',
        ].join('、');
        stages.add(
          '解析接口试了 $tried 个均未成功'
          '${kinds.isEmpty ? '' : '（$kinds）'}'
          '${budgetHit ? '，已达${kParseBudget.inSeconds}秒上限' : ''}'
          '，总耗时 ${(budgetSw.elapsedMilliseconds / 1000).toStringAsFixed(1)}秒',
        );
      }
    }
    if (isHttpPlayUrl(pageUrl)) {
      // Scrape fallback: the play-page URL itself often embeds the
      // direct stream (player_aaaa / og:video / bare m3u8), including
      // inside iframe embeds — same staticScrape the player uses.
      try {
        final result = await SniffService().staticScrape(
          pageUrl,
          fetch: (url) => _siteFetch(
            Uri.parse(url),
            headers: {...entry.headers, ...episode.headers},
          ),
          extraHeaders: {...entry.headers, ...episode.headers},
        );
        ({String url, Map<String, String> headers})? hit;
        for (final h in result.hits) {
          final accepted = acceptedResolvedUrl(h.url, base: pageUrl);
          if (accepted != null) {
            hit = (url: accepted, headers: h.headers);
            break;
          }
        }
        if (hit != null) {
          return Episode(
            name: episode.name,
            url: hit.url,
            headers: {...episode.headers, ...hit.headers},
            flag: episode.flag,
          );
        }
        stages.add('抓页提取未找到直链');
      } catch (e) {
        stages.add('抓页提取失败：${_readableError(e)}');
      }
      // WebView sniffing: last resort, UI, opt-in + once per episode.
      if (allowWebViewSniff) {
        final guardKey =
            '${entry.siteKey}|${entry.id}|${episode.name}|$pageUrl';
        if (_webViewSniffedKeys.contains(guardKey) && !retryWebViewSniff) {
          stages.add('WebView嗅探已试过（同集只弹一次）');
        } else {
          _webViewSniffedKeys.add(guardKey);
          try {
            final sniffer =
                webViewSniff ??
                (String url) async {
                  final result = await SniffService().webViewScrape(
                    url,
                    userAgent: settings.userAgent,
                  );
                  return result?.hits;
                };
            final hits = await sniffer(pageUrl);
            ({String url, Map<String, String> headers})? hit;
            for (final h in hits ?? const []) {
              final accepted = acceptedResolvedUrl(h.url, base: pageUrl);
              if (accepted != null) {
                hit = (url: accepted, headers: h.headers);
                break;
              }
            }
            if (hit != null) {
              return Episode(
                name: episode.name,
                url: hit.url,
                headers: {...episode.headers, ...hit.headers},
                flag: episode.flag,
              );
            }
            stages.add(hits == null ? 'WebView嗅探已取消' : 'WebView嗅探未找到视频流');
          } catch (e) {
            stages.add('WebView嗅探失败：${_readableError(e)}');
          }
        }
      }
    }
    throw Exception(
      '「${site.name}」（${site.kindLabel}站）播放地址解析失败。'
      '已尝试：${stages.join('；')}。可换线路/站点再试',
    );
  }

  /// Human-readable error headline (raw exception stays in logs /
  /// error-panel 详情 where callers keep it).
  static String _readableError(Object e) => humanizeNetworkError(e);

  /// 尝试探测: look for a MacCMS collect endpoint behind a jar/probe
  /// site. On success the discovered endpoint is persisted on the site.
  Future<String> probeSite(VodSite site) async {
    final found = await SiteEngine.probeCollect(site, fetch: _siteFetch);
    if (found == null) return '未探测到采集接口，该站点仍需 jar 才能使用';
    final list = _sitesBySource[site.sourceId];
    if (list != null) {
      final i = list.indexWhere((s) => s.key == site.key);
      if (i >= 0) list[i] = found;
      await _store.saveSites(site.sourceId, list);
    }
    _invalidateDataCaches();
    notifyListeners();
    return '探测成功：已接入采集接口，现在可以浏览了';
  }

  /// Call a user-configured parses interface: GET url+encoded target,
  /// accept JSON {url,header} or a redirect/plain direct link.
  /// 8s cap per interface; user-source client, so a bad interface
  /// certificate no longer kills the attempt (see
  /// user_source_http.dart). Aggregate markers are refused here as
  /// a last line of defence (v0.25): Demo/Web/Parallel/Sequence
  /// are strategies expanded by planParses, never addresses, and
  /// must not reach the HTTP client (`No host specified in URI`).
  Future<({String url, Map<String, String> headers})> resolveViaParse(
    ParseInterface parse,
    String targetUrl,
  ) async {
    if (!parse.isCallable) {
      throw Exception(
        parse.isAggregate
            ? '「${parse.name}」是${parse.kind.label}标记，已自动展开为普通接口，不能直接请求'
            : '「${parse.name}」的解析地址无效',
      );
    }
    final uri = Uri.parse('${parse.url}${Uri.encodeComponent(targetUrl)}');
    // A parses reply is a small JSON/text direct link; cap it
    // hard (v0.28.22) instead of buffering whatever it sends.
    final request = http.Request('GET', uri)
      ..headers.addAll({..._fetchHeaders, ...parse.headers});
    final resp = await _sendCapped(
      request,
      maxBytes: 2 * 1024 * 1024,
      label: '解析接口返回',
      timeout: const Duration(seconds: 8),
      // Status is ignored below (some interfaces answer JSON
      // with a 4xx), so collect the error body in full too.
      errorBodyCapBytes: 2 * 1024 * 1024,
    );
    final text = ContentDecoder.decode(
      resp.bodyBytes,
      contentType: resp.headers['content-type'],
    ).trim();
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map && decoded['url'] != null) {
        final headers = <String, String>{};
        final h = decoded['header'] ?? decoded['headers'];
        if (h is Map) {
          h.forEach((k, v) => headers[k.toString()] = v.toString());
        }
        return (url: decoded['url'].toString(), headers: headers);
      }
    } catch (_) {
      // not JSON: fall through to plain-text handling
    }
    // Plain-text reply: accept http/https and streaming schemes
    // (rtsp/ftp/…) after normalize, not just http prefixes (v0.24).
    final plain = acceptedResolvedUrl(text.split(RegExp(r'\s')).first);
    if (plain != null) {
      return (url: plain, headers: const <String, String>{});
    }
    throw Exception('解析接口没有返回直链');
  }

  /// Home-page site items (first page of current site), lazy-loaded.
  List<MediaEntry> siteHomeItems = [];
  String? _siteHomeKey;
  bool _siteHomeLoading = false;

  Future<void> ensureSiteHome() async {
    final site = currentSite;
    if (site == null || _siteHomeLoading || _siteHomeKey == site.key) return;
    _siteHomeLoading = true;
    _siteHomeKey = site.key;
    try {
      final page = await siteClient(site).list(page: 1);
      siteHomeItems = page.items;
    } catch (_) {
      siteHomeItems = [];
      _siteHomeKey = null; // allow retry on next visit
    } finally {
      _siteHomeLoading = false;
      notifyListeners();
    }
  }

  /// Foreground budget for one detail fetch behind the 获取播放
  /// 地址 dialog: 10s (was 15s, before that 25s; v0.28.48
  /// tiered timeouts — a detail not answering in 10s hands
  /// over to cross-source search instead of spinning, while
  /// the fetch itself keeps running into the detail cache). The spider jar runs globally
  /// serial (cap 1, crash protection); interactive calls already
  /// jump the background queue and no new background call starts
  /// while one waits, so the only queue wait left is the single
  /// background call already running (capped at 10s). A detail
  /// that has not answered in 10s is a slow/hung site, not a
  /// queue problem — unblock the user instead of spinning.
  /// Timing out (or cancelling the dialog) does NOT abort the
  /// underlying fetch: it keeps running, joins via
  /// [_detailInFlight] on re-tap, and its late result lands in
  /// [_detailCache], so the retry the timeout message asks for
  /// usually opens instantly rather than queueing a second
  /// serial jar call behind the first.
  static const resolveSiteEntryTimeout = Duration(seconds: 6);

  /// Detail-result cache (same entry re-tap = instant open, no
  /// spider queue at all). 10min TTL: detail lines are share
  /// links / episode ids resolved fresh at play time, but some
  /// sites embed expiring direct URLs, so do not keep them
  /// longer. LRU-capped at 64 entries. Only results that
  /// actually carry episodes are cached (an empty detail may be
  /// a transient site/credential state), and 我的网盘 is never
  /// cached — its listing belongs to the signed-in account and
  /// must not outlive an account switch; host detail is local
  /// and fast anyway.
  static const detailCacheTtl = Duration(minutes: 10);
  static const detailCacheMaxEntries = 64;
  final Map<String, ({MediaEntry entry, DateTime at})> _detailCache = {};

  /// In-flight detail fetches by cache key: duplicate taps (or a
  /// re-tap after cancel/timeout while the first fetch still
  /// runs) join the same future instead of enqueueing a second
  /// serial spider detail + pan sync behind it.
  final Map<String, Future<MediaEntry>> _detailInFlight = {};

  static String _detailCacheKey(MediaEntry entry) =>
      '${entry.siteKey}|${entry.remoteId.isNotEmpty ? entry.remoteId : (entry.url.isNotEmpty ? entry.url : entry.id)}';

  /// Open a site entry: fetch detail episodes if needed.
  Future<MediaEntry> resolveSiteEntry(MediaEntry entry) async {
    if (entry.episodes.isNotEmpty || entry.siteKey.isEmpty) return entry;
    final site = allSites.where((s) => s.key == entry.siteKey).firstOrNull;
    if (site == null) throw Exception('站点已不存在，请刷新订阅源');
    if (isMyPanSite(site)) {
      return siteClient(site)
          .detail(entry)
          .timeout(
            resolveSiteEntryTimeout,
            onTimeout: () => throw Exception(
              '获取播放地址超时（${resolveSiteEntryTimeout.inSeconds}秒），可稍后重试',
            ),
          );
    }
    final key = _detailCacheKey(entry);
    final cached = _detailCache.remove(key);
    if (cached != null) {
      if (DateTime.now().difference(cached.at) < detailCacheTtl) {
        _detailCache[key] = cached; // LRU touch
        return cached.entry;
      }
      // Stale: fall through and refetch.
    }
    var fetch = _detailInFlight[key];
    if (fetch == null) {
      fetch = siteClient(site).detail(entry);
      _detailInFlight[key] = fetch;
      // Bookkeeping branch: caches even when every foreground
      // waiter already cancelled/timed out, and consumes the
      // error so a late failure is never unhandled.
      fetch.then(
        (full) {
          if (identical(_detailInFlight[key], fetch)) {
            _detailInFlight.remove(key);
          }
          if (full.episodes.isEmpty) return;
          _detailCache.remove(key);
          _detailCache[key] = (entry: full, at: DateTime.now());
          while (_detailCache.length > detailCacheMaxEntries) {
            _detailCache.remove(_detailCache.keys.first);
          }
        },
        onError: (_) {
          if (identical(_detailInFlight[key], fetch)) {
            _detailInFlight.remove(key);
          }
        },
      );
    }
    return fetch.timeout(
      resolveSiteEntryTimeout,
      onTimeout: () => throw Exception(
        '获取播放地址超时（${resolveSiteEntryTimeout.inSeconds}秒），后台仍在解析，稍后再点同一条目或换个站点',
      ),
    );
  }

  /// Resolve, and on ANY failure (detail error / timeout / no
  /// lines — v0.28.42 user rule: 影片无法播放一律搜寻其它源）
  /// aggregate-search other sources for the same title and
  /// return that entry instead of erroring before the player
  /// even opens. Batches of 20 health-ranked sites, up to 3,
  /// mirroring the player's cross-site recovery. Original
  /// error rethrown only when no other source has it.
  Future<MediaEntry> resolveEntryWithCrossSource(MediaEntry entry) async {
    try {
      final full = await resolveSiteEntry(entry);
      if (full.hasPlayableAddress) return full;
      throw Exception('详情没有可播放线路');
    } catch (e) {
      if (entry.isLive || entry.isAction || entry.title.trim().isEmpty) {
        rethrow;
      }
      ErrorLog.breadcrumb('cross-source', '详情失败，搜寻其它源《${entry.title}》：$e');
      final visited = <String>{entry.siteKey};
      // Foreground deadline (v0.28.48): detail already burned
      // up to 10s; cross-source gets 25s more across ALL
      // batches, so the dialog can never stack to a minute.
      final crossDeadline = DateTime.now().add(const Duration(seconds: 12));
      for (var batch = 0; batch < 5; batch++) {
        final left = crossDeadline.difference(DateTime.now());
        if (left <= const Duration(seconds: 2)) break;
        final candidates = supportedSites
            .where((s) => !visited.contains(s.key))
            .toList();
        if (candidates.isEmpty) break;
        CrossSiteMatch? match;
        try {
          match = await searchAcrossSites(
            title: entry.title,
            episodeName: '',
            episodeIndex: 0,
            sites: candidates,
            clientFactory: siteClient,
            excludeSiteKey: entry.siteKey,
            // Jar calls are globally serial: 6 concurrent searches
            // queue behind one slot and the 6s timeout burns while
            // queued, so every site 'times out' before running
            // (v0.28.42 screenshot: cross-source looked untriggered).
            // 2 workers + 15s matches aggregate search.
            concurrency: 3,
            perSiteTimeout: const Duration(seconds: 6),
            overallTimeout: left,
            rankOf: (s) => siteHealthTier(
              siteHealth.healthOf(s),
              DateTime.now(),
              siteHealth.ttl,
            ),
          );
        } catch (_) {
          match = null;
        }
        final ranked =
            candidates.where((s) => s.searchable && s.isChangeable).toList()
              ..sort(
                (a, b) =>
                    siteHealthTier(
                      siteHealth.healthOf(a),
                      DateTime.now(),
                      siteHealth.ttl,
                    ).compareTo(
                      siteHealthTier(
                        siteHealth.healthOf(b),
                        DateTime.now(),
                        siteHealth.ttl,
                      ),
                    ),
              );
        visited.addAll(ranked.take(20).map((s) => s.key));
        if (match != null) {
          ErrorLog.breadcrumb('cross-source', '已切到「${match.site.name}」同名影片');
          return match.entry;
        }
      }
      rethrow;
    }
  }

  bool get darkMode => settings.darkMode;

  List<MediaEntry> get _rawEntries =>
      _entriesBySource.values.expand((e) => e).toList();

  /// Whether [entry] is hidden by 隐藏无封面/已失效 (v0.18):
  /// VOD entries without a poster, and any entry whose last probe
  /// in the current environment failed. Live channels keep
  /// showing without posters (most have none by design).
  bool isHiddenNoPosterOrDead(MediaEntry entry) {
    if (!settings.hideNoPosterOrDead) return false;
    if (health[entry.id] == -1) return true;
    return !entry.isLive && (entry.poster ?? '').trim().isEmpty;
  }

  /// Entries after content filtering and dead-channel hiding.
  List<MediaEntry> get allEntries =>
      _allEntriesCache ??= _rawEntries.where((e) {
        if (isFilteredOut(title: e.title, group: e.group, settings: settings)) {
          return false;
        }
        if (settings.hideDeadChannels && health[e.id] == -1) return false;
        if (isHiddenNoPosterOrDead(e)) return false;
        return true;
      }).toList();

  /// Display list for home/VOD grids (v0.18): optionally
  /// aggregated by title. Aggregation is view-only — the
  /// underlying entries (favorites/history/playback) are untouched.
  ///
  /// Memoized (v0.19, see [_displayCache]): an input with the
  /// same elements in the same order and the same aggregate flag
  /// returns the identical result list, so rebuilds neither
  /// re-aggregate nor re-allocate per-entry wrappers. Callers
  /// must not mutate the returned list (grids only read it).
  List<AggregatedEntry> displayEntries(List<MediaEntry> entries) {
    final aggregate = settings.aggregateByTitle;
    for (var i = 0; i < _displayCache.length; i++) {
      final (input, flag, result) = _displayCache[i];
      if (flag != aggregate || input.length != entries.length) continue;
      var same = true;
      for (var j = 0; j < entries.length; j++) {
        if (!identical(input[j], entries[j])) {
          same = false;
          break;
        }
      }
      if (!same) continue;
      // LRU touch: home cycles site/vod/source-row inputs.
      if (i > 0) {
        _displayCache.removeAt(i);
        _displayCache.insert(0, (input, flag, result));
      }
      return result;
    }
    final result = aggregate
        ? aggregateEntriesByTitle(entries, health: health)
        : [
            for (final e in entries)
              AggregatedEntry(representative: e, entries: [e]),
          ];
    _displayCache.insert(0, (entries, aggregate, result));
    if (_displayCache.length > _displayCacheMax) {
      _displayCache.removeLast();
    }
    return result;
  }

  int get filteredCount => _rawEntries.length - allEntries.length;

  List<MediaEntry> get vodEntries =>
      _vodCache ??= allEntries.where((e) => !e.isLive).toList();

  List<MediaEntry> get liveEntries =>
      _liveCache ??= allEntries.where((e) => e.isLive).toList();

  bool isBuiltinSource(String sourceId) =>
      sources.any((s) => s.id == sourceId && s.builtin);

  String sourceName(String sourceId) {
    for (final s in sources) {
      if (s.id == sourceId) return s.name;
    }
    return '未知源';
  }

  /// All entries with user sources first, built-in samples last.
  List<MediaEntry> get orderedEntries {
    if (_orderedCache != null) return _orderedCache!;
    final builtinIds = {
      for (final src in sources)
        if (src.builtin) src.id,
    };
    final user = <MediaEntry>[];
    final builtin = <MediaEntry>[];
    for (final e in allEntries) {
      (builtinIds.contains(e.sourceId) ? builtin : user).add(e);
    }
    return _orderedCache = [...user, ...builtin];
  }

  List<MediaEntry> entriesOfSource(String? sourceId) =>
      _bySourceCache.putIfAbsent(
        sourceId,
        () => sourceId == null
            ? orderedEntries
            : orderedEntries.where((e) => e.sourceId == sourceId).toList(),
      );

  List<String> get liveGroups =>
      _liveGroupsCache ??= (liveEntries.map((e) => e.group).toSet().toList()
        ..sort());

  List<String> get vodGroups =>
      _vodGroupsCache ??= (vodEntries.map((e) => e.group).toSet().toList()
        ..sort());

  bool isFavorite(MediaEntry entry) => favorites.any((f) => f.id == entry.id);

  int? resumePositionMs(MediaEntry entry) {
    for (final h in history) {
      if (h.entry.id == entry.id && h.positionMs > 5000) return h.positionMs;
    }
    return null;
  }

  EpgProgram? currentProgram(MediaEntry channel) {
    final id = channel.tvgId;
    if (id == null) return null;
    final now = DateTime.now();
    for (final p in epg[id] ?? const <EpgProgram>[]) {
      if (p.isOnAt(now)) return p;
    }
    return null;
  }

  EpgProgram? nextProgram(MediaEntry channel) {
    final id = channel.tvgId;
    if (id == null) return null;
    final now = DateTime.now();
    for (final p in epg[id] ?? const <EpgProgram>[]) {
      if (p.start.isAfter(now)) return p;
    }
    return null;
  }

  Future<void> init() async {
    // Crash-loop breaker (v0.28.11): a leftover risky-step marker
    // means the previous process died mid site-load/source-refresh
    // (native jar crash). Breadcrumb it and do not auto-repeat
    // that exact step this session.
    final leftover = CrashMarker.takeLeftover();
    if (leftover != null) {
      if (leftover.kind == 'site') {
        crashSuspectSiteKey = leftover.id;
        crashSuspectSiteName = leftover.name;
      } else if (leftover.kind == 'source') {
        _crashSuspectSourceId = leftover.id;
      }
      ErrorLog.breadcrumb(
        'crash-suspect',
        '上次进程在${leftover.kind == 'site' ? '加载站点' : '刷新源'} '
            '「${leftover.name}」阶段 ${leftover.stage} 时中断'
            '（${leftover.at}），本次不自动重试该步',
      );
    }
    settings = _store.loadSettings();
    sources = _store.loadSources();
    favorites = _store.loadFavorites();
    history = _store.loadHistory().take(10).toList();
    webDavServers = await _store.loadWebDavServers();
    cloudAccounts = await _store.loadCloudAccounts();
    SpiderSlotCredentials.update(cloudAccounts);
    // v0.28.11: an unreadable credential blob is not a logout —
    // keep the previous pan sync instead of clearing every
    // channel + evicting/re-Init-ing all spiders at startup.
    PanConfigSync.update(
      cloudAccounts,
      authoritative: !_store.cloudAccountsUnreadable,
    );
    PanConfigSync.sessionRefresher = refreshPanSession;
    // 123 账号密码已存但无 token (v0.28.29): sign in once in the
    // background to mint + sync the token, instead of waiting
    // for a spider line to answer 账号密码未配置. Fire-and-
    // forget: startup must not block on the network.
    if (PanConfigSync.canBootstrap('pan123')) {
      // ignore: unawaited_futures
      refreshPanSession('pan123');
    }
    ErrorLog.breadcrumb(
      'startup',
      'MochiPlay ${AppInfo.buildMarker} 网盘同步：'
          '${_store.cloudAccountsUnreadable
              ? "凭据读取失败（保留上次同步）"
              : PanConfigSync.syncSummary().isEmpty
              ? "无登录"
              : PanConfigSync.syncSummary()}'
          '${crashSuspectSiteName != null ? ' 嫌疑站点=$crashSuspectSiteName' : ''}',
    );
    // Legacy flat health seeds the default environment bucket;
    // per-env buckets (v0.18) overlay it when present.
    health = _store.loadHealth();
    await _loadHealthByEnv();
    await siteHealth.load();
    await _loadScreeningRecords();
    await _loadScreeningCheckpoints();
    // Read the current environment so picker counts/verdicts come
    // from the matching bucket; this never probes anything.
    // Fire-and-forget: the platform channel must not block (or,
    // under a fake-async test zone, deadlock) startup — the bucket
    // switches with a notify when the answer lands.
    // ignore: unawaited_futures
    refreshNetworkEnvironment();
    // Screening （梳理） has no UI entry and never auto-starts:
    // not on startup, not on source add/refresh. Interrupted
    // checkpoints from older versions are loaded above only so
    // persisted verdicts keep applying; site checking is the
    // manual 测速 (speedTestSites) only.
    // Parses-interface rotation stats: load persisted counters and
    // persist every new outcome (fire-and-forget; a lost write only
    // costs ordering quality, never playback).
    try {
      final prefs = await SharedPreferences.getInstance();
      ParseInterfaceStats.shared.decode(prefs.getString(_parseStatsPrefsKey));
      ParseInterfaceStats.shared.onChanged = () {
        // ignore: unawaited_futures
        prefs
            .setString(_parseStatsPrefsKey, ParseInterfaceStats.shared.encode())
            .catchError((_) => false);
      };
    } catch (_) {
      // No prefs (tests): stats stay in-memory for the session.
    }
    // v0.9: built-in sample subscriptions removed. Strip them from
    // existing installs too; user sources are untouched.
    final before = sources.length;
    sources = sources
        .where((s) => s.id != 'builtin-catalog' && s.id != 'builtin-live')
        .toList();
    if (sources.length != before || !_store.seeded) {
      await _store.saveSources(sources);
      await _store.markSeeded();
    }
    // Decode persisted catalogs off the UI isolate when large
    // (5000 entries + 1321 sites of JSON used to block first frame).
    // v0.19: decode per source instead of shipping every catalog
    // to one isolate call — peak transient memory is the largest
    // single source (raw string copy + decoded map tree), not the
    // sum of all sources, and each source's raw copy is released
    // before the next starts. Small sources decode inline.
    for (final s in sources) {
      final raw = (_store.rawEntries(s.id), _store.rawSites(s.id));
      final rawBytes = (raw.$1?.length ?? 0) + (raw.$2?.length ?? 0);
      final decoded = rawBytes > 20000
          ? await compute(_decodeOneCatalog, raw)
          : _decodeOneCatalog(raw);
      _entriesBySource[s.id] = decoded.$1;
      _sitesBySource[s.id] = decoded.$2;
    }
    for (final s in sources) {
      final parses = _store.loadParses(s.id);
      if (parses.isNotEmpty) _parsesBySource[s.id] = parses;
    }
    // v0.28.19: crash-suspect site is auto-disabled (noResource
    // verdict), not just skipped for one session — it stays out
    // of default/fallback/screening until the user manually
    // picks/restores it.
    if (crashSuspectSiteKey != null) {
      for (final site in supportedSites) {
        if (site.key == crashSuspectSiteKey) {
          siteHealth.recordResult(
            site,
            ok: false,
            level: SiteHealthLevel.noResource,
            reason: '上次加载时闪退，已自动禁用（手动选择可恢复）',
          );
          break;
        }
      }
    }
    loading = false;
    _syncDrpyGate();
    _invalidateDataCaches();
    notifyListeners();
    for (final s in sources) {
      if (s.id == _crashSuspectSourceId) {
        continue;
      }
      // v0.28.40: startup never auto-refreshes a source that
      // already has a catalog — the 20-warehouse / 5000-entry /
      // 1823-site merge blocked the main thread ~20s after
      // reinstall and stacked on first-frame work. Stale sources
      // refresh manually (or on warehouse switch); only a
      // never-loaded source (empty catalog) fetches at startup.
      final emptyCatalog =
          (_entriesBySource[s.id]?.isEmpty ?? true) &&
          (_sitesBySource[s.id]?.isEmpty ?? true);
      if (emptyCatalog) {
        // Subscription auto-update only refreshes content; it
        // never probes sites. Standing verdicts keep applying
        // by fingerprint, new sites read as 待测.
        // ignore: unawaited_futures
        refreshSource(s);
      }
    }
  }

  Map<String, String> get _fetchHeaders => {
    'User-Agent': settings.userAgent.isEmpty ? _defaultUa : settings.userAgent,
    'Accept': '*/*',
    ...settings.networkHeaders,
  };

  /// Retrying capped GET (v0.28.22): network/timeout failures
  /// retry per settings; an oversized body never does (same URL,
  /// same body — retrying only re-downloads it).
  Future<
    ({
      int statusCode,
      List<int> bodyBytes,
      Map<String, String> headers,
      Uri? finalUrl,
    })
  >
  _getWithRetry(
    Uri uri, {
    Map<String, String>? headers,
    required int maxBytes,
    required String label,
    bool strict = false,
  }) async {
    Object? lastError;
    for (var attempt = 0; attempt <= settings.retries; attempt++) {
      try {
        final request = http.Request('GET', uri)
          ..headers.addAll({..._fetchHeaders, ...?headers});
        return await _sendCapped(
          request,
          maxBytes: maxBytes,
          label: label,
          timeout: Duration(seconds: settings.timeoutSeconds),
          client: strict ? sharedStrictClient : null,
        );
      } on OversizedBodyException {
        rethrow;
      } catch (e) {
        lastError = e;
        if (attempt < settings.retries) {
          await Future<void>.delayed(
            Duration(milliseconds: 600 * (attempt + 1)),
          );
        }
      }
    }
    throw lastError ?? Exception('网络请求失败');
  }

  Future<({String text, String info})> _fetchContent(
    SubscriptionSource source,
  ) async {
    if (source.inlineContent != null) {
      return (text: source.inlineContent!, info: '本地导入文本');
    }
    if (source.url.startsWith('asset://')) {
      final text = await rootBundle.loadString(
        source.url.substring('asset://'.length),
      );
      return (text: text, info: '内置示例');
    }
    final uri = Uri.parse(normalizeHostUrl(source.url.trim()));
    // Config download byte cap (v0.28.22): generous tier cap,
    // abort mid-stream past it; the stored config stays intact
    // because the refresh fails before parsing anything.
    // Config is code-bearing (sites/jar/rule addresses): strict
    // TLS, no trust-all (v0.28.36).
    final resp = await _getWithRetry(
      uri,
      maxBytes: PerfProfileService.instance.current.configFetchMaxBytes,
      label: '配置',
      strict: true,
    );
    final finalUrl = resp.finalUrl;
    final info =
        'HTTP ${resp.statusCode}'
        '${finalUrl != null && finalUrl != uri ? '，重定向到 $finalUrl' : ''}'
        '，${resp.bodyBytes.length} 字节'
        '${resp.headers['content-type'] != null ? '，${resp.headers['content-type']}' : ''}';
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      final preview = ContentDecoder.decode(
        resp.bodyBytes,
        contentType: resp.headers['content-type'],
      ).replaceAll(RegExp(r'\s+'), ' ').trim();
      throw Exception(
        '$info。服务器返回内容：${preview.length > 120 ? preview.substring(0, 120) : preview}',
      );
    }
    return (
      text: ContentDecoder.decode(
        resp.bodyBytes,
        contentType: resp.headers['content-type'],
      ),
      info: info,
    );
  }

  /// Refresh one source, serialised per source (v0.28.11). A
  /// request arriving mid-refresh (warehouse switch, manual
  /// refresh) is queued with its newest record and re-run right
  /// after, instead of being dropped and then clobbered by the
  /// in-flight refresh's stale capture. The returned future
  /// completes after the queued re-run.
  Future<void> refreshSource(SubscriptionSource source) async {
    if (source.id == _crashSuspectSourceId) {
      _crashSuspectSourceId = null; // manual intent clears it
    }
    if (refreshing.contains(source.id)) {
      _pendingRefresh[source.id] = source;
      ErrorLog.breadcrumb('source-refresh', '「${source.name}」刷新中，新的刷新请求已排队');
      return _pendingRefreshDone
          .putIfAbsent(source.id, Completer<void>.new)
          .future;
    }
    refreshing.add(source.id);
    notifyListeners();
    try {
      var current = source;
      while (true) {
        await _refreshSourceOnce(current);
        final next = _pendingRefresh.remove(source.id);
        if (next == null) break;
        current = next;
      }
    } finally {
      refreshing.remove(source.id);
      refreshProgress.remove(source.id);
      _publishProgress();
      notifyListeners();
      _pendingRefreshDone.remove(source.id)?.complete();
    }
  }

  Future<void> _refreshSourceOnce(SubscriptionSource source) async {
    ErrorLog.breadcrumb('source-refresh', '开始「${source.name}」下载配置');
    CrashMarker.begin('source', source.id, source.name, 'download');
    try {
      final fetched = await _fetchContent(source);
      CrashMarker.stage('source', source.id, 'parse');
      ErrorLog.breadcrumb(
        'source-refresh',
        '「${source.name}」配置已下载（${fetched.info}），开始解析',
      );
      // Parse big payloads off the UI isolate so scrolling stays smooth.
      var parsed = fetched.text.length > 2000
          ? await compute(_parseInIsolate, (
              fetched.text,
              source.id,
              source.url,
              source.type,
            ))
          : SourceAdapters.parse(
              fetched.text,
              sourceId: source.id,
              url: Uri.tryParse(source.url) ?? Uri(),
              hint: source.type,
            );
      // Multi-warehouse config: fetch sub-configs and merge their
      // sites/parses/entries (user's own config URLs only).
      // v0.26 warehouse selection: refresh updates the warehouse
      // list on the source record (old records get it filled here);
      // disabled choices survive for URLs still present, new
      // warehouses default to enabled. Only enabled warehouses merge.
      var warehouses = source.warehouses;
      var disabledWarehouses = source.disabledWarehouseUrls;
      if (parsed.warehouses.isNotEmpty || warehouses.isNotEmpty) {
        warehouses = parsed.warehouses;
        final present = {for (final w in warehouses) w.url};
        disabledWarehouses = [
          for (final u in disabledWarehouses)
            if (present.contains(u)) u,
        ];
        if (warehouses.isNotEmpty &&
            disabledWarehouses.length >= warehouses.length) {
          disabledWarehouses = disabledWarehouses.skip(1).toList();
        }
      }
      if (parsed.warehouses.isNotEmpty) {
        CrashMarker.stage('source', source.id, 'warehouses');
        ErrorLog.breadcrumb(
          'source-refresh',
          '「${source.name}」多仓合并：启用 '
              '${parsed.warehouses.length - disabledWarehouses.length}'
              '/${parsed.warehouses.length} 个子仓',
        );
        parsed = await _mergeWarehouses(
          parsed,
          source,
          disabledUrls: disabledWarehouses.toSet(),
        );
      }
      // lives-declared EPG (XMLTV) endpoints: fetch and merge.
      for (final epgUrl in parsed.epgUrls.take(3)) {
        try {
          final text = await _siteFetch(
            Uri.parse(epgUrl),
            maxBytes: PerfProfileService.instance.current.configFetchMaxBytes,
            label: 'EPG',
          );
          final programs = XmltvParser.parse(text);
          if (programs.isNotEmpty) epg = {...epg, ...programs};
        } catch (_) {
          // EPG is best-effort; playback never depends on it.
        }
      }
      // Source deleted mid-refresh: discard everything instead of
      // resurrecting its entries/sites (v0.28.11).
      if (!sources.any((s) => s.id == source.id)) {
        ErrorLog.breadcrumb('source-refresh', '「${source.name}」已被删除，丢弃本次刷新结果');
        return;
      }
      CrashMarker.stage('source', source.id, 'save');
      // Top-level proxy/rules/doh/headers: fetch string-URL
      // external refs and merge (v0.28.13). Failures drop
      // just that ref with a note — never block the refresh.
      var extraNotes = const <String>[];
      if (!parsed.extras.isEmpty) {
        final resolved = await parsed.extras.resolvePending(
          fetch: _strictSiteFetch,
        );
        _extrasBySource[source.id] = resolved.extras;
        extraNotes = resolved.notes;
      } else {
        _extrasBySource.remove(source.id);
      }
      // Multi-warehouse refresh always replaces sites/parses, even
      // when empty — disabling warehouses must remove their sites.
      if (parsed.sites.isNotEmpty || parsed.warehouses.isNotEmpty) {
        // Persisted user-closed changeable:2 merges back over
        // the reloaded config; config changeable:0 wins.
        final mergedSites = VodSite.mergeUserChangeable(
          parsed.sites,
          _sitesBySource[source.id] ?? const [],
        );
        _sitesBySource[source.id] = mergedSites;
        _invalidateDataCaches();
        // v0.28.40: encoding 1823 sites synchronously blocked the
        // UI isolate; large catalogs encode in a background
        // isolate like entries already did.
        if (mergedSites.length > 200) {
          final raw = await compute(_encodeSites, mergedSites);
          await _store.saveSitesRaw(source.id, raw);
        } else {
          await _store.saveSites(source.id, mergedSites);
        }
      }
      if (parsed.parses.isNotEmpty || parsed.warehouses.isNotEmpty) {
        _parsesBySource[source.id] = parsed.parses;
        await _store.saveParses(source.id, parsed.parses);
      }
      // Expand nested playlists (TVBox lives pointing at remote .m3u
      // lists) into real channels before storing.
      final expanded = await NestedExpander.expand(
        parsed.entries,
        cap: settings.maxEntriesPerSource,
        onProgress: (done, total) {
          refreshProgress[source.id] = (done, total);
          // Throttle: at most ~5 publishes/sec, and only the
          // progress notifier fires — no whole-app rebuild.
          final now = DateTime.now();
          if (done == total ||
              now.difference(_lastProgressPublish).inMilliseconds >= 200) {
            _lastProgressPublish = now;
            _publishProgress();
          }
        },
        fetch: _fetchNestedCached,
      );
      refreshProgress.remove(source.id);
      _publishProgress();
      final entries = expanded.entries;
      final siteCount = parsed.sites.isNotEmpty
          ? parsed.sites.length
          : (_sitesBySource[source.id]?.length ?? 0);
      // Summary = one human line for the SnackBar/card; diagnostic =
      // categorised detail behind 查看详情. Raw per-entry errors
      // never reach the summary.
      final summary = buildSourceSummary(
        itemCount: entries.length,
        siteCount: siteCount,
        failures: expanded.failures,
      );
      final diagnostic = buildDiagnosticDetail(
        header: [
          '${fetched.info}；识别格式：${parsed.formatLabel}',
          summary,
          if (parsed.epg.isNotEmpty) 'EPG ${parsed.epg.length} 个频道',
          ...parsed.notes,
          ...extraNotes,
          if (expanded.expandedLists > 0)
            '展开 ${expanded.expandedLists} 个嵌套列表，'
                '得到 ${expanded.addedChannels} 个频道',
          if (parsed.entries.isEmpty && parsed.epg.isEmpty)
            '内容开头：${fetched.text.replaceAll(RegExp(r'\s+'), ' ').trim().substring(0, fetched.text.trim().length > 100 ? 100 : fetched.text.trim().length)}',
        ],
        failures: expanded.failures,
      );
      if (parsed.epg.isNotEmpty) {
        epg = {...epg, ...parsed.epg};
      }
      _entriesBySource[source.id] = entries;
      _invalidateDataCaches();
      if (entries.length > 500) {
        final raw = await compute(_encodeEntries, entries);
        await _store.saveEntriesRaw(source.id, raw);
      } else {
        await _store.saveEntries(source.id, entries);
      }
      // A warehouse re-selection queued during this refresh owns
      // the disabled set; do not clobber it with the stale
      // capture (the queued re-run applies it to the catalog).
      final queued = _pendingRefresh[source.id];
      _replaceSource(
        source.copyWith(
          lastUpdated: DateTime.now(),
          itemCount: entries.length,
          clearError: true,
          diagnostic: diagnostic,
          summary: summary,
          warehouses: warehouses,
          disabledWarehouseUrls:
              queued?.disabledWarehouseUrls ?? disabledWarehouses,
        ),
      );
      ErrorLog.breadcrumb('source-refresh', '「${source.name}」刷新完成：$summary');
      // Refresh/update never probes sites. Previous verdicts
      // persist by site fingerprint (removed sites stay removed);
      // new/changed sites show as 待测 until the user manually
      // taps 测速.
    } catch (e) {
      final human = humanizeFetchError(e);
      ErrorLog.breadcrumb('source-refresh', '「${source.name}」刷新失败：$human');
      if (sources.any((s) => s.id == source.id)) {
        _replaceSource(
          source.copyWith(
            lastError: human,
            summary: '解析失败：$human',
            diagnostic: '解析失败：$human\n\n原始异常（可复制反馈）：\n$e',
          ),
        );
      }
    } finally {
      CrashMarker.end('source', source.id);
    }
  }

  Future<ParsedSource> _mergeWarehouses(
    ParsedSource base,
    SubscriptionSource source, {
    Set<String> disabledUrls = const {},
  }) async {
    final entries = [...base.entries];
    final sites = [...base.sites];
    final parses = [...base.parses];
    final epgUrls = [...base.epgUrls];
    final notes = [...base.notes];
    var extras = base.extras;
    var ok = 0;
    // Cap fan-out: a warehouse list can be huge; 24 sub-configs is
    // already far beyond typical use and keeps refresh bounded.
    final enabled = [
      for (final w in base.warehouses)
        if (!disabledUrls.contains(w.url)) w,
    ];
    // Parallel fan-out (v0.28.48, was strictly sequential:
    // 20 sub-configs x ~1-10s each dominated source refresh).
    // 6 workers, results merged back in warehouse order so
    // site ordering is unchanged.
    final urls = enabled.map((w) => w.url).take(24).toList();
    final subs = List<ParsedSource?>.filled(urls.length, null);
    var nextWarehouse = 0;
    Future<void> warehouseWorker() async {
      while (nextWarehouse < urls.length) {
        final i = nextWarehouse++;
        final url = urls[i];
        try {
          final text = await _siteFetch(
            Uri.parse(url),
            maxBytes: PerfProfileService.instance.current.configFetchMaxBytes,
            label: '子仓配置',
          );
          subs[i] = text.length > 2000
              ? await compute(_parseInIsolate, (
                  text,
                  source.id,
                  url,
                  SourceType.auto,
                ))
              : SourceAdapters.parse(
                  text,
                  sourceId: source.id,
                  url: Uri.tryParse(url) ?? Uri(),
                );
        } on OversizedBodyException catch (e) {
          notes.add('子仓配置过大已跳过：$e');
        } catch (_) {
          // One dead warehouse never blocks the rest.
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < 6 && i < urls.length; i++) warehouseWorker(),
    ]);
    for (final sub in subs) {
      if (sub == null) continue;
      entries.addAll(sub.entries);
      sites.addAll(sub.sites);
      parses.addAll(sub.parses);
      epgUrls.addAll(sub.epgUrls);
      extras = extras.merge(sub.extras);
      ok++;
    }
    notes.add(
      '多仓配置：已启用 ${enabled.length}/${base.warehouses.length} 个子仓，'
      '成功合并 $ok 个，'
      '共 ${sites.length} 个站点',
    );
    return ParsedSource(
      entries: entries,
      epg: base.epg,
      formatLabel: 'TVBox 多仓配置',
      notes: notes,
      sites: sites,
      parses: parses,
      warehouses: base.warehouses,
      epgUrls: epgUrls.toSet().toList(),
      extras: extras,
    );
  }

  /// Apply a warehouse selection (v0.26): persist the disabled set
  /// and refresh so disabled warehouses' sites/entries leave the
  /// catalog. Screening verdicts stay keyed by site fingerprint, so
  /// re-enabling restores them; refresh never auto-screens.
  /// Returns an error message, or null on success.
  Future<String?> setWarehouseSelection(
    SubscriptionSource source,
    Set<String> disabledUrls,
  ) async {
    final current =
        sources.where((s) => s.id == source.id).firstOrNull ?? source;
    final enabled = current.warehouses
        .where((w) => !disabledUrls.contains(w.url))
        .length;
    if (current.warehouses.isNotEmpty && enabled == 0) {
      return '至少保留 1 个启用的仓库';
    }
    final updated = current.copyWith(
      disabledWarehouseUrls: [
        for (final w in current.warehouses)
          if (disabledUrls.contains(w.url)) w.url,
      ],
    );
    ErrorLog.breadcrumb(
      'warehouse-switch',
      '「${current.name}」仓库选择变更：启用 $enabled/'
          '${current.warehouses.length}',
    );
    // v0.28.17: queued interactive spider calls belong to the
    // old warehouse's sites; drop them before they start.
    CodeExecGuards.bumpJarEpoch();
    // Screening walks the old warehouse's site list; switching
    // warehouses mid-run would verdict sites that just left the
    // catalog while the refresh rebuilds it (v0.28.11). Cancel
    // this source's run/queue; verdicts already landed persist.
    _screeningQueue.removeWhere((e) => e.$1 == source.id);
    if (_screeningRunning && screeningNotifier.value?.sourceId == source.id) {
      ErrorLog.breadcrumb('screening', '仓库切换，取消「${current.name}」站点检查');
      _screeningCancel = true;
    }
    _replaceSource(updated);
    notifyListeners();
    await refreshSource(updated);
    return null;
  }

  Future<void> refreshAll() async {
    for (final s in List.of(sources)) {
      await refreshSource(s);
    }
  }

  Future<SubscriptionSource> addSource({
    required String name,
    required String url,
    SourceType type = SourceType.auto,
    String? inlineContent,
  }) async {
    final source = SubscriptionSource(
      id: 'src-${DateTime.now().microsecondsSinceEpoch}',
      name: name.trim().isEmpty
          ? (inlineContent != null
                ? '导入的订阅'
                : Uri.tryParse(url.trim())?.host ?? '订阅源')
          : name.trim(),
      url: url.trim(),
      type: type,
      inlineContent: inlineContent,
    );
    sources = [...sources, source];
    await _store.saveSources(sources);
    _invalidateDataCaches();
    notifyListeners();
    await refreshSource(source);
    return sources.where((s) => s.id == source.id).firstOrNull ?? source;
  }

  Future<void> removeSource(SubscriptionSource source) async {
    sources = sources.where((s) => s.id != source.id).toList();
    _entriesBySource.remove(source.id);
    _sitesBySource.remove(source.id);
    _extrasBySource.remove(source.id);
    if (screeningRecords.remove(source.id) != null) {
      await _saveScreeningRecords();
    }
    if (screeningCheckpoints.remove(source.id) != null) {
      await _saveScreeningCheckpoints();
    }
    await _store.saveSources(sources);
    await _store.clearEntries(source.id);
    await _store.clearSites(source.id);
    _invalidateDataCaches();
    notifyListeners();
  }

  void _replaceSource(SubscriptionSource updated) {
    sources = [for (final s in sources) s.id == updated.id ? updated : s];
    // ignore: unawaited_futures
    _store.saveSources(sources).catchError((_) => false);
  }

  /// Manual site speed test （测速）: the only site-checking
  /// entry left in the UI (梳理 was removed — its verdicts
  /// kept disagreeing with reality; the underlying screening
  /// code stays but nothing starts it). Quick proves the
  /// home list has entries; deep walks the sampled playback
  /// chain. Capped like the picker always was (120 quick /
  /// 60 deep) so one tap cannot probe a thousand sites.
  Future<
    ({
      int playable,
      int hasContent,
      int removed,
      int pending,
      int tested,
      int total,
    })
  >
  speedTestSites(
    List<VodSite> sites, {
    SiteCheckDepth depth = SiteCheckDepth.quick,
  }) async {
    final cap = depth == SiteCheckDepth.deep ? 60 : 120;
    final targets = sites.where(siteSupported).take(cap).toList();
    if (targets.isEmpty) {
      return (
        playable: 0,
        hasContent: 0,
        removed: 0,
        pending: 0,
        tested: 0,
        total: sites.length,
      );
    }
    // Measure into the current environment bucket with the
    // settings concurrency/timeout (v0.18).
    await refreshNetworkEnvironment();
    await siteHealth.checkAll(
      targets,
      force: true,
      depth: depth,
      // Explicit 深度验证 tap: code sites may deep-verify.
      deepCodeSites: depth == SiteCheckDepth.deep,
      concurrencyOverride: screeningConcurrency,
      timeoutOverride: screeningTimeout,
    );
    var playable = 0, hasContent = 0, removed = 0, pending = 0;
    for (final s in targets) {
      switch (siteHealth.healthOf(s).effectiveLevel) {
        case SiteHealthLevel.playable:
          playable++;
        case SiteHealthLevel.hasContent:
          hasContent++;
        case SiteHealthLevel.noResource:
          removed++;
        case SiteHealthLevel.pending:
          pending++;
      }
    }
    return (
      playable: playable,
      hasContent: hasContent,
      removed: removed,
      pending: pending,
      tested: targets.length,
      total: sites.length,
    );
  }

  /// One-tap speed / validity probe for live channels.
  Future<(int, int)> probeLiveChannels() =>
      CodeExecGuards.runBackground(_probeLiveChannels);

  Future<(int, int)> _probeLiveChannels() async {
    if (probing) return (0, 0);
    probing = true;
    notifyListeners();
    // Results belong to the current environment bucket (v0.18).
    await refreshNetworkEnvironment();
    final channels = _rawEntries.where((e) => e.isLive).toList();
    var ok = 0;
    var dead = 0;
    var i = 0;
    while (i < channels.length) {
      // v0.20: 测速 yields to active playback (rechecked per batch,
      // so starting playback mid-probe throttles the next batch).
      final concurrency = screeningWorkerCap(
        workers: screeningConcurrency,
        playbackActive: HlsProxy.instance.playbackDemandActive,
        deep: false,
      );
      final batch = channels.skip(i).take(concurrency);
      i += concurrency;
      await Future.wait(
        batch.map((ch) async {
          final latency = await _probe(ch);
          health[ch.id] = latency;
          if (latency >= 0) {
            ok++;
          } else {
            dead++;
          }
        }),
      );
      // Throttle UI updates: probing thousands of channels used to
      // rebuild the whole app every 6 channels.
      final now = DateTime.now();
      if (now.difference(_lastProgressPublish).inMilliseconds >= 500) {
        _lastProgressPublish = now;
        if (settings.hideDeadChannels || settings.hideNoPosterOrDead) {
          _invalidateDataCaches();
        }
        notifyListeners();
      }
    }
    await _saveHealthByEnv();
    probing = false;
    if (settings.hideDeadChannels || settings.hideNoPosterOrDead) {
      _invalidateDataCaches();
    }
    notifyListeners();
    return (ok, dead);
  }

  /// Entry reachability write-back (v0.15): entries are never
  /// bulk-probed (5000 URLs would swamp the network); instead a
  /// real playback result marks the entry dead/alive in the same
  /// health map the live probe uses. Wiring point: player_page
  /// calls this on playback failure/success with the entry id.
  Future<void> recordEntryPlaybackResult(
    String entryId, {
    required bool ok,
  }) async {
    if (entryId.isEmpty) return;
    final next = ok ? 0 : -1;
    if (health[entryId] == next) return;
    health[entryId] = next;
    if (settings.hideDeadChannels || settings.hideNoPosterOrDead) {
      _invalidateDataCaches();
    }
    await _saveHealthByEnv();
    notifyListeners();
  }

  Future<int> _probe(MediaEntry entry) async {
    final sw = Stopwatch()..start();
    try {
      final uri = Uri.parse(entry.url);
      final request = http.Request('GET', uri)
        ..headers.addAll({..._fetchHeaders, ...entry.headers});
      final cap = Duration(seconds: screeningTimeout.inSeconds.clamp(3, 15));
      final streamed = await _client.send(request).timeout(cap);
      await streamed.stream.first.timeout(cap).catchError((_) => <int>[]);
      sw.stop();
      if (streamed.statusCode >= 200 && streamed.statusCode < 400) {
        return sw.elapsedMilliseconds;
      }
      return -1;
    } catch (_) {
      return -1;
    }
  }

  Future<void> toggleFavorite(MediaEntry entry) async {
    if (isFavorite(entry)) {
      favorites = favorites.where((f) => f.id != entry.id).toList();
    } else {
      favorites = [entry, ...favorites];
    }
    try {
      await _store.saveFavorites(favorites);
    } catch (_) {}
    notifyListeners();
  }

  /// History is strictly capped at 10 entries.
  DateTime? _lastHistoryPersistAt;
  String _lastHistoryPersistKey = '';

  Future<void> recordHistory(
    MediaEntry entry,
    String episodeName,
    int positionMs,
  ) async {
    history = [
      HistoryEntry(
        entry: entry,
        episodeName: episodeName,
        watchedAt: DateTime.now(),
        positionMs: positionMs,
      ),
      ...history.where((h) => h.entry.id != entry.id),
    ].take(10).toList();
    // Throttle (v0.28.36): periodic position saves during
    // playback update memory every call but persist + notify
    // at most every 10s for the same entry/episode — a disk
    // write + full-app rebuild per save is pure jank. Episode
    // switches and first saves always persist immediately.
    final key = '${entry.id}|$episodeName';
    final now = DateTime.now();
    if (key == _lastHistoryPersistKey &&
        _lastHistoryPersistAt != null &&
        now.difference(_lastHistoryPersistAt!) < const Duration(seconds: 10)) {
      return;
    }
    _lastHistoryPersistKey = key;
    _lastHistoryPersistAt = now;
    try {
      await _store.saveHistory(history);
    } catch (_) {}
    notifyListeners();
  }

  Future<void> removeHistory(HistoryEntry entry) async {
    history = history.where((h) => h.entry.id != entry.entry.id).toList();
    await _store.saveHistory(history);
    notifyListeners();
  }

  Future<void> clearHistory() async {
    history = [];
    try {
      await _store.saveHistory(history);
    } catch (_) {}
    notifyListeners();
  }

  Future<void> updateSettings(AppSettings next) async {
    final prev = settings;
    settings = next;
    if (prev.filterEnabled != next.filterEnabled ||
        prev.hideDeadChannels != next.hideDeadChannels ||
        prev.favoriteSiteKeys.join(',') != next.favoriteSiteKeys.join(',') ||
        prev.customFilterWords.join('\n') !=
            next.customFilterWords.join('\n') ||
        prev.spiderJarEnabled != next.spiderJarEnabled ||
        prev.spiderJsEnabled != next.spiderJsEnabled ||
        prev.hideNoPosterOrDead != next.hideNoPosterOrDead) {
      _invalidateDataCaches();
    }
    if (prev.spiderJsEnabled != next.spiderJsEnabled) {
      _syncDrpyGate();
    }
    // Proxy on/off moves to the other environment bucket; the
    // previous bucket's results stay saved (v0.18).
    if ((prev.proxy.trim().isEmpty) != (next.proxy.trim().isEmpty)) {
      _applyEnvironment(currentEnvKey);
    }
    if (prev.smoothMode != next.smoothMode) {
      // ignore: unawaited_futures
      PerfProfileService.instance.applySmoothMode(next.smoothMode);
    }
    try {
      await _store.saveSettings(next);
    } catch (_) {
      // Persistence failure must not crash the UI or lose the change.
    }
    notifyListeners();
  }

  Future<void> setDarkMode(bool v) =>
      updateSettings(settings.copyWith(darkMode: v));

  Future<void> addWebDavServer(WebDavServer server) async {
    webDavServers = [...webDavServers, server];
    await _store.saveWebDavServers(webDavServers);
    notifyListeners();
  }

  Future<void> removeWebDavServer(WebDavServer server) async {
    webDavServers = webDavServers.where((s) => s.id != server.id).toList();
    await _store.saveWebDavServers(webDavServers);
    notifyListeners();
  }

  /// Saves [account] and returns paired-field completeness
  /// warnings (v0.28.7): a half-harvested cookie （夸克缺 __puus、
  /// 百度缺 STOKEN) still saves — existing logins must not break —
  /// but the caller should surface the warning so a later spider
  /// auth error is not a mystery.
  Future<List<String>> saveCloudAccount(CloudAccount account) async {
    // 123 re-login merge (v0.28.29): a fresh password login is
    // saved BEFORE verification with an empty extra, which used
    // to erase the previously minted token; if verification then
    // failed, the drive had neither token nor a way back except
    // re-login. Keep the old extra token until a new one lands.
    if (account.kind.name == 'pan123') {
      for (final a in cloudAccounts) {
        if (a.kind != account.kind) continue;
        // v0.28.32: a token-only save (official-page harvest:
        // credential='' + extra token) must not erase the
        // stored 账号/密码 — when that token later died there
        // was no password left to re-login with. Merge each
        // field independently: incoming non-empty wins.
        account = account.copyWith(
          credential: account.credential.trim().isNotEmpty
              ? account.credential
              : a.credential,
          password: account.password.isNotEmpty ? account.password : a.password,
          displayName: account.displayName.isNotEmpty
              ? account.displayName
              : a.displayName,
          extra: {
            ...a.extra,
            for (final e in account.extra.entries)
              if (e.value.trim().isNotEmpty) e.key: e.value,
          },
        );
      }
    }
    final next = [
      for (final a in cloudAccounts)
        if (a.kind != account.kind) a,
      account,
    ];
    // Persist first (v0.28.8): if the write fails, in-memory state
    // and the spider sync must not claim a login that a restart
    // would lose.
    await _store.saveCloudAccounts(next);
    cloudAccounts = next;
    SpiderSlotCredentials.update(cloudAccounts);
    PanConfigSync.update(cloudAccounts);
    notifyListeners();
    // 123 saved with 账号密码 but still no token (v0.28.29):
    // bootstrap the token now (deduped in refreshPanSession)
    // instead of leaving spiders to report 账号密码未配置.
    if (account.kind.name == 'pan123' && PanConfigSync.canBootstrap('pan123')) {
      // ignore: unawaited_futures
      refreshPanSession('pan123');
    }
    return PanConfigSync.credentialWarnings(
      account.kind.name,
      // 123: the synced credential is extra['token'], not the
      // phone in credential — warning on the phone would fire
      // on every good password login.
      account.kind.name == 'pan123'
          ? (account.extra['token'] ?? '')
          : account.credential,
    );
  }

  /// Persist a credential rotated during host pan resolution
  /// (v0.28.27: Aliyun refresh_token rotation, 123 re-login
  /// token). No-op when the driver left the account unchanged;
  /// saveCloudAccount re-syncs the new credential to spiders.
  Future<void> persistPanResolveAccount(PanResolveResult result) async {
    final updated = result.account;
    if (updated == null) return;
    CloudAccount? stored;
    for (final a in cloudAccounts) {
      if (a.kind == updated.kind) stored = a;
    }
    if (stored == null) return;
    final sameExtra =
        stored.extra.length == updated.extra.length &&
        stored.extra.entries.every((e) => updated.extra[e.key] == e.value);
    if (stored.credential == updated.credential &&
        stored.displayName == updated.displayName &&
        sameExtra) {
      return;
    }
    // Never let an empty rotated credential erase a stored one.
    if (updated.credential.isEmpty && stored.credential.isNotEmpty) return;
    try {
      await saveCloudAccount(updated);
      ErrorLog.breadcrumb(
        'pan-sync',
        '解析后回写凭据 ${updated.kind.name} ${PanConfigSync.syncSummary()}',
      );
    } catch (e) {
      ErrorLog.breadcrumb('pan-sync', '解析后回写凭据失败 ${updated.kind.name}：$e');
    }
  }

  /// Refresh one drive session (v0.28.10, MisaTV
  /// refreshDriveSession): probe the member endpoint so rotated
  /// Set-Cookie segments (__puus) are absorbed, persist the
  /// refreshed credential and re-sync to spiders. Guest/expired
  /// sessions return false instead of re-injecting a dead cookie.
  final _panRefreshInFlight = <String, Future<bool>>{};

  Future<bool> refreshPanSession(String driveId) {
    final running = _panRefreshInFlight[driveId];
    if (running != null) return running;
    final future = _refreshPanSession(driveId);
    _panRefreshInFlight[driveId] = future;
    return future.whenComplete(() => _panRefreshInFlight.remove(driveId));
  }

  Future<bool> _refreshPanSession(String driveId) async {
    CloudAccount? account;
    for (final a in cloudAccounts) {
      if (a.kind.name == driveId) account = a;
    }
    // 123 web login: credential is the account, token in extra.
    // v0.28.29 bootstrap: 账号+密码 stored but NO token yet must
    // still sign in — the old gate required an existing token,
    // so a password-only save could never mint one and spiders
    // kept answering 账号密码未配置.
    final canBootstrap123 =
        driveId == 'pan123' &&
        account != null &&
        account.credential.trim().isNotEmpty &&
        account.password.isNotEmpty;
    if (account == null ||
        (account.credential.isEmpty &&
            (account.extra['token']?.isEmpty ?? true) &&
            !canBootstrap123)) {
      return false;
    }
    try {
      final refreshed = await CloudDriver.of(account).login();
      await saveCloudAccount(refreshed);
      ErrorLog.breadcrumb(
        'pan-sync',
        '会话刷新成功 $driveId ${PanConfigSync.syncSummary()}',
      );
      return true;
    } catch (e) {
      ErrorLog.breadcrumb('pan-sync', '会话刷新失败 $driveId：$e');
      return false;
    }
  }

  Future<void> removeCloudAccount(CloudAccount account) async {
    final next = cloudAccounts.where((a) => a.kind != account.kind).toList();
    await _store.saveCloudAccounts(next);
    cloudAccounts = next;
    SpiderSlotCredentials.update(cloudAccounts);
    PanConfigSync.update(cloudAccounts);
    notifyListeners();
  }

  String exportConfig({
    required bool includePasswords,
    bool includeScreening = true,
  }) {
    // Export stripping (v0.28.36): without includePasswords the
    // settings cookie/proxy (which may embed credentials) and
    // spider approval lists must not ride along — previously
    // only cloud/webdav passwords were gated, so a "safe"
    // export still leaked the global Cookie header.
    final settingsJson = settings.toJson();
    if (!includePasswords) {
      settingsJson['cookie'] = '';
      settingsJson['proxy'] = '';
      settingsJson['spiderJarApproved'] = const <String>[];
      settingsJson['spiderJsApproved'] = const <String>[];
    }
    return const JsonEncoder.withIndent('  ').convert({
      'app': 'mochiplay',
      'version': 1,
      'exportedAt': DateTime.now().toIso8601String(),
      'settings': settingsJson,
      'sources': sources
          .where((s) => !s.builtin)
          .map((s) => s.toJson())
          .toList(),
      'favorites': favorites.map((e) => e.toJson()).toList(),
      'history': history.map((e) => e.toJson()).toList(),
      'webdav': webDavServers
          .map((s) => s.toJson(includePassword: includePasswords))
          .toList(),
      // Cloud credentials excluded unless explicitly included.
      'cloud': cloudAccounts
          .map((a) => a.toJson(includeCredential: includePasswords))
          .toList(),
      // Screening verdicts + last-run summaries (v0.16, optional):
      // importing them restores removals without re-screening.
      if (includeScreening)
        'siteScreening': {
          'verdicts': siteHealth.exportVerdicts(),
          'verdictsByEnv': siteHealth.exportVerdictsByEnv(),
          'records': {
            for (final e in screeningRecords.entries) e.key: e.value.toJson(),
          },
        },
    });
  }

  Future<void> importConfig(String jsonText) async {
    final decoded = jsonDecode(jsonText);
    if (decoded is! Map) throw const FormatException('不是有效的配置文件');
    final map = decoded.cast<String, dynamic>();
    if (map['settings'] is Map) {
      settings = AppSettings.fromJson(
        (map['settings'] as Map).cast<String, dynamic>(),
      );
      await _store.saveSettings(settings);
      _syncDrpyGate();
    }
    if (map['sources'] is List) {
      final imported = (map['sources'] as List)
          .whereType<Map>()
          .map((e) => SubscriptionSource.fromJson(e.cast<String, dynamic>()))
          .where((s) => !s.builtin && s.url.startsWith('http'))
          .toList();
      final existingUrls = sources.map((s) => s.url).toSet();
      sources = [
        ...sources,
        ...imported.where((s) => !existingUrls.contains(s.url)),
      ];
      await _store.saveSources(sources);
    }
    if (map['favorites'] is List) {
      favorites = (map['favorites'] as List)
          .whereType<Map>()
          .map((e) => MediaEntry.fromJson(e.cast<String, dynamic>()))
          .toList();
      await _store.saveFavorites(favorites);
    }
    if (map['history'] is List) {
      history = (map['history'] as List)
          .whereType<Map>()
          .map((e) => HistoryEntry.fromJson(e.cast<String, dynamic>()))
          .take(10)
          .toList();
      await _store.saveHistory(history);
    }
    if (map['webdav'] is List) {
      webDavServers = (map['webdav'] as List)
          .whereType<Map>()
          .map((e) => WebDavServer.fromJson(e.cast<String, dynamic>()))
          .toList();
      await _store.saveWebDavServers(webDavServers);
    }
    if (map['cloud'] is List) {
      final imported = (map['cloud'] as List)
          .whereType<Map>()
          .map((e) => CloudAccount.fromJson(e.cast<String, dynamic>()))
          .where((a) => a.credential.isNotEmpty)
          .toList();
      if (imported.isNotEmpty) {
        cloudAccounts = imported;
        SpiderSlotCredentials.update(cloudAccounts);
        PanConfigSync.update(cloudAccounts);
        await _store.saveCloudAccounts(cloudAccounts);
      }
    }
    if (map['siteScreening'] is Map) {
      final screening = (map['siteScreening'] as Map).cast<String, dynamic>();
      if (screening['verdictsByEnv'] is Map) {
        siteHealth.importVerdictsByEnv(
          (screening['verdictsByEnv'] as Map).cast<String, dynamic>(),
        );
        await siteHealth.flushPersistence();
      } else if (screening['verdicts'] is Map) {
        siteHealth.importVerdicts(
          (screening['verdicts'] as Map).cast<String, dynamic>(),
        );
        await siteHealth.flushPersistence();
      }
      if (screening['records'] is Map) {
        (screening['records'] as Map).forEach((key, value) {
          if (value is Map) {
            screeningRecords[key.toString()] = ScreeningRecord.fromJson(
              value.cast<String, dynamic>(),
            );
          }
        });
        await _saveScreeningRecords();
      }
    }
    _invalidateDataCaches();
    notifyListeners();
    // Content refresh only — imported verdicts apply by
    // fingerprint, no screening is triggered (v0.16).
    // ignore: unawaited_futures
    refreshAll();
  }

  /// Fetch a public web page and return its HTML for the scraper.
  Future<String> fetchPage(String url) async {
    final resp = await _getWithRetry(
      Uri.parse(url.trim()),
      headers: {'Accept': 'text/html,*/*'},
      maxBytes: 8 * 1024 * 1024,
      label: '网页',
    );
    if (resp.statusCode != 200) {
      throw Exception('HTTP ${resp.statusCode}，页面抓取失败');
    }
    return ContentDecoder.decode(
      resp.bodyBytes,
      contentType: resp.headers['content-type'],
    );
  }

  /// Nested-list fetch with 6h TTL cache + ETag/Last-Modified revalidation,
  /// so refreshing a big TVBox source doesn't re-download every list.
  final Map<String, ({String text, String? etag, String? lastMod, DateTime at})>
  _nestedCache = {};

  final Map<String, Future<String>> _nestedInFlight = {};

  Future<String> _fetchNestedCached(
    String rawUrl, [
    Map<String, String> entryHeaders = const {},
  ]) {
    final url = normalizeHostUrl(rawUrl);
    final cacheKey = entryHeaders.isEmpty
        ? url
        : '$url|${entryHeaders.entries.map((e) => '${e.key}=${e.value}').join('&')}';
    // Coalesce (v0.28.36): parallel warehouse expansion asked
    // for the same nested list several times at once.
    final inFlight = _nestedInFlight[cacheKey];
    if (inFlight != null) return inFlight;
    final future = _fetchNestedCachedNow(url, cacheKey, entryHeaders);
    _nestedInFlight[cacheKey] = future;
    unawaited(
      future.then<void>((_) {}, onError: (_) {}).whenComplete(() {
        if (identical(_nestedInFlight[cacheKey], future)) {
          _nestedInFlight.remove(cacheKey);
        }
      }),
    );
    return future;
  }

  Future<String> _fetchNestedCachedNow(
    String url,
    String cacheKey,
    Map<String, String> entryHeaders,
  ) async {
    final cached = _nestedCache[cacheKey];
    if (cached != null &&
        DateTime.now().difference(cached.at) < const Duration(hours: 6)) {
      // LRU touch: eviction below drops oldest-first, so a list
      // refreshed hourly must not look older than one fetched
      // once and never reused.
      _nestedCache.remove(cacheKey);
      _nestedCache[cacheKey] = cached;
      return cached.text;
    }
    final headers = {..._fetchHeaders, ...entryHeaders};
    if (cached?.etag != null) headers['If-None-Match'] = cached!.etag!;
    if (cached?.lastMod != null) {
      headers['If-Modified-Since'] = cached!.lastMod!;
    }
    final request = http.Request('GET', Uri.parse(url))
      ..headers.addAll(headers);
    final resp = await _sendCapped(
      request,
      maxBytes: PerfProfileService.instance.current.configFetchMaxBytes,
      label: '嵌套列表',
      timeout: const Duration(seconds: 8),
      // Nested lists are config (v0.28.36 strict TLS).
      client: sharedStrictClient,
    );
    if (resp.statusCode == 304 && cached != null) {
      _nestedCache[cacheKey] = (
        text: cached.text,
        etag: cached.etag,
        lastMod: cached.lastMod,
        at: DateTime.now(),
      );
      return cached.text;
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw Exception('HTTP ${resp.statusCode}');
    }
    final text = ContentDecoder.decode(
      resp.bodyBytes,
      contentType: resp.headers['content-type'],
    );
    _nestedCache.remove(cacheKey);
    _nestedCache[cacheKey] = (
      text: text,
      etag: resp.headers['etag'],
      lastMod: resp.headers['last-modified'],
      at: DateTime.now(),
    );
    // Resident-memory bound: expired entries without validators
    // can never serve a 304 or a hit again — drop them instead
    // of holding their text for the session. Then enforce the
    // tier's count + total-char budgets (was count-only: 32
    // entries x up to 32 MiB of text each).
    final now = DateTime.now();
    _nestedCache.removeWhere(
      (k, e) =>
          k != cacheKey &&
          e.etag == null &&
          e.lastMod == null &&
          now.difference(e.at) >= const Duration(hours: 6),
    );
    final evict = nestedCacheEvictCount(
      [for (final e in _nestedCache.values) e.text.length],
      maxEntries: PerfProfile.nestedCacheMaxEntries,
      maxChars: PerfProfileService.instance.current.nestedCacheMaxChars,
    );
    for (var i = 0; i < evict; i++) {
      _nestedCache.remove(_nestedCache.keys.first);
    }
    return text;
  }

  List<MediaEntry> search(String query) => searchEntries(query);
}

/// One display card after 按剧名聚合 (v0.18): [representative] is
/// the best entry (poster, alive, most episodes) shown on the
/// card; [entries] are all same-title entries, best first, for
/// the 选源 sheet. Single-entry groups pass through unchanged.
class AggregatedEntry {
  AggregatedEntry({required this.representative, required this.entries});

  final MediaEntry representative;
  final List<MediaEntry> entries;

  // Cached (v0.19): cards read these on every build; recomputing
  // meant a string-set + a copyWith MediaEntry per visible card
  // per frame. Entries are immutable, so compute once. (This is
  // why the constructor is no longer const.)
  late final int sourceCount = entries
      .map((e) => '${e.sourceId}|${e.siteKey}')
      .toSet()
      .length;

  bool get isAggregated => entries.length > 1;

  /// Card entry: representative with the source count folded into
  /// its subtitle line (`3 个源 · 分组`), so no badge overlay is
  /// needed on the poster.
  late final MediaEntry cardEntry = isAggregated
      ? representative.copyWith(
          group: '$sourceCount 个源 · ${representative.group}',
        )
      : representative;
}

/// Title key for aggregation: case/space/punctuation-insensitive,
/// trailing quality/edition tags stripped （国语/高清/4K/更新至…),
/// so the same show from different sources merges while distinct
/// sequels （第2季） stay apart.
// Hoisted (v0.19): these were recompiled for every entry of
// every aggregation pass.
final _aggregationPunctRe = RegExp(r'[\s\-_·:：,，.。!！?？/\\|()（）\[\]【】《》<>]+');
final _aggregationTagRe = RegExp(
  r'(国语|粤语|中字|高清|超清|蓝光|4k|1080p|720p|更新至\d+集?|全\d+集)$',
);

String normalizeTitleForAggregation(String title) {
  var t = title.trim().toLowerCase();
  t = t.replaceAll(_aggregationPunctRe, '');
  t = t.replaceAll(_aggregationTagRe, '');
  return t;
}

/// Group [entries] by normalized title, preserving first-seen
/// order. Live channels never merge (same-name channels are
/// distinct lines). Inside a group, entries rank: has poster >
/// alive in [health] (fastest first) > most episodes > original
/// order; the winner is the representative.
List<AggregatedEntry> aggregateEntriesByTitle(
  List<MediaEntry> entries, {
  Map<String, int> health = const {},
}) {
  final groups = <String, List<(int, MediaEntry)>>{};
  final order = <String>[];
  for (var i = 0; i < entries.length; i++) {
    final entry = entries[i];
    final key = entry.isLive
        ? 'live|${entry.id}'
        : 'vod|${normalizeTitleForAggregation(entry.title)}';
    if (!groups.containsKey(key)) order.add(key);
    groups.putIfAbsent(key, () => []).add((i, entry));
  }
  int rank((int, MediaEntry) item) {
    final entry = item.$2;
    var score = 0;
    if ((entry.poster ?? '').trim().isNotEmpty) score -= 100000;
    final latency = health[entry.id];
    if (latency != null && latency >= 0) {
      score -= 50000 - latency.clamp(0, 49999);
    }
    if (latency == -1) score += 100000;
    score -= entry.episodes.length.clamp(0, 999);
    return score;
  }

  return [
    for (final key in order)
      () {
        // Sort the group list in place (v0.19): it is local to
        // this pass, the old defensive copy was pure churn.
        final items = groups[key]!
          ..sort((a, b) {
            final byRank = rank(a).compareTo(rank(b));
            return byRank != 0 ? byRank : a.$1.compareTo(b.$1);
          });
        final sorted = [for (final item in items) item.$2];
        return AggregatedEntry(representative: sorted.first, entries: sorted);
      }(),
  ];
}

/// Top-level so it can run in a background isolate via compute().
ParsedSource _parseInIsolate((String, String, String, SourceType) args) {
  final (text, sourceId, url, hint) = args;
  return SourceAdapters.parse(
    text,
    sourceId: sourceId,
    url: Uri.tryParse(url) ?? Uri(),
    hint: hint,
  );
}

/// Isolate entry: decode one source's persisted entries/sites
/// JSON (v0.19 per-source, bounding transient peak — see init).
(List<MediaEntry>, List<VodSite>) _decodeOneCatalog((String?, String?) raw) => (
  _decodeList(raw.$1, MediaEntry.fromJson),
  _decodeList(raw.$2, VodSite.fromJson),
);

List<T> _decodeList<T>(String? raw, T Function(Map<String, dynamic>) fromJson) {
  if (raw == null) return [];
  try {
    return (jsonDecode(raw) as List)
        .whereType<Map>()
        .map((e) => fromJson(e.cast<String, dynamic>()))
        .toList();
  } catch (_) {
    return [];
  }
}

/// Isolate entry: encode entries JSON for persistence, in
/// batches (v0.19): the old one-shot encode first built a
/// Map tree for the whole catalog, then the JSON string — two
/// full-size structures at once. Batching through a
/// [StringBuffer] keeps only one batch's maps alive; the output
/// string itself is unavoidable while persistence is a single
/// SharedPreferences value (see store.dart note).
String _encodeEntries(List<MediaEntry> entries) =>
    encodeJsonListChunked(entries, (e) => e.toJson());

String _encodeSites(List<VodSite> sites) =>
    encodeJsonListChunked(sites, (s) => s.toJson());

/// Delegating [SiteClient] that adds a saved spider-source slot
/// Cookie （一号盘/盘链/挂载直链/蜗牛4K) to a resolved play result —
/// but only when the result URL is a loopback spider/go proxy URL
/// and the site/line conservatively names that slot (see
/// [SpiderSlotCredentials.proxyHeadersFor]). Site API requests get
/// the same treatment via `JsonCatalogParser.siteRequestHeaders`;
/// direct CDN stream URLs never receive the credential. Wrapping
/// here covers every play path (player chain, resolveEpisode,
/// downloads) without touching each engine.
class _SlotProxyClient extends SiteClient {
  _SlotProxyClient(this.site, this._inner);

  final VodSite site;
  final SiteClient _inner;

  @override
  Future<List<MacCmsCategory>> categories() => _inner.categories();

  @override
  Future<MacCmsPage> list({String? typeId, int page = 1}) =>
      _inner.list(typeId: typeId, page: page);

  @override
  Future<MacCmsPage> listFiltered({
    String? typeId,
    int page = 1,
    Map<String, String>? filter,
  }) => _inner.listFiltered(typeId: typeId, page: page, filter: filter);

  @override
  Future<MacCmsPage> search(String keyword, {int page = 1}) =>
      _inner.search(keyword, page: page);

  @override
  Future<MediaEntry> detail(MediaEntry entry) => _inner.detail(entry);

  @override
  Future<Episode> play(MediaEntry entry, Episode episode) async {
    final resolved = await _inner.play(entry, episode);
    if (!SpiderSlotCredentials.hasAny) return resolved;
    final extra = SpiderSlotCredentials.proxyHeadersFor(
      url: resolved.url,
      siteName: site.name,
      siteKey: site.key,
      flag: episode.flag.isNotEmpty ? episode.flag : resolved.flag,
      hosts: SpiderSlotCredentials.hostsForSite(
        api: site.api,
        probedApi: site.probedApi,
        ext: site.ext,
      ),
      existing: resolved.headers,
    );
    if (extra.isEmpty) return resolved;
    return resolved.copyWith(headers: {...resolved.headers, ...extra});
  }
}
