import 'dart:async';
import 'dart:convert';

import '../models.dart';
import '../parsers/url_normalizer.dart';
import '../parsers/web_scraper.dart';
import 'hls_proxy.dart';
import 'maccms.dart';
import 'pan_config_sync.dart';
import 'pan_share.dart';
import 'user_source_http.dart';

/// Playback resolution fallback chain (v0.15, v0.17 起播加速): when
/// an episode address is empty, a play-page URL, or otherwise not a
/// direct stream, try — site engine `play()` → user-configured
/// parses interfaces racing each other (flag-matched group bursts
/// first, the rest hedged in success-rate order) in parallel with
/// scraping the play page → WebView sniffing — each stage
/// time-boxed, every failure reason recorded so 「播不了」 is
/// diagnosable instead of a bare error. [PlaybackPreResolver] adds
/// detail-page pre-resolve with a TTL cache, DNS warm-up and proxy
/// prewarm on top of the same chain.
///
/// Compliance boundary: only the user's own configured sites and
/// parses interfaces are ever called (all callbacks are injected by
/// the player from AppState); nothing here discovers or invents
/// sources, and the WebView stage only opens the user's own play page.

enum FallbackStage {
  direct,
  sitePlay,
  panResolve,
  parseInterface,
  pageScrape,
  webViewSniff,
  alternateLine,
  crossSite,
}

extension FallbackStageLabel on FallbackStage {
  String get label => switch (this) {
    FallbackStage.direct => '直链',
    FallbackStage.sitePlay => '站点解析',
    FallbackStage.panResolve => '网盘解析',
    FallbackStage.parseInterface => '解析接口',
    FallbackStage.pageScrape => '抓页提取',
    FallbackStage.webViewSniff => 'WebView嗅探',
    FallbackStage.alternateLine => '备用线路',
    FallbackStage.crossSite => '跨站兜底',
  };
}

/// Coarse start-up phase for UI display (v0.17): the player shows
/// 「解析地址 → 连接 → 缓冲」 instead of one opaque spinner while the
/// chain races. [resolving] fires per stage, [connecting] when a
/// direct stream has been won and is being handed to the
/// proxy/player, [buffering] once that hand-off (incl. any proxy
/// prewarm) has been kicked off — the player's own buffering state
/// takes over from there.
enum ResolvePhase { resolving, connecting, buffering }

extension ResolvePhaseLabel on ResolvePhase {
  String get label => switch (this) {
    ResolvePhase.resolving => '解析地址',
    ResolvePhase.connecting => '连接',
    ResolvePhase.buffering => '缓冲',
  };

  /// Ready-to-show hint text, e.g. `正在解析地址…`.
  String get hint => switch (this) {
    ResolvePhase.resolving => '正在解析地址…',
    ResolvePhase.connecting => '正在连接…',
    ResolvePhase.buffering => '正在缓冲…',
  };
}

/// One [ResolvePhase] transition. [stage] is the fallback stage that
/// is running (resolving) or that won (connecting/buffering);
/// [detail] is a short human note (stage label, cache hit, …) —
/// never a raw URL, so it is safe to show verbatim.
class ResolveProgress {
  const ResolveProgress({
    required this.phase,
    this.stage,
    this.detail = '',
    this.elapsed = Duration.zero,
  });

  final ResolvePhase phase;
  final FallbackStage? stage;
  final String detail;
  final Duration elapsed;

  String get label => phase.label;

  @override
  String toString() =>
      'ResolveProgress(${phase.label}'
      '${stage == null ? '' : '/${stage!.label}'}'
      '${detail.isEmpty ? '' : ' $detail'} ${elapsed.inMilliseconds}ms)';
}

/// UI hook for [ResolveProgress]; see
/// [PlaybackFallbackChain.onProgress] / the per-call override on
/// `resolve(onProgress: …)`.
typedef ResolveProgressCallback = void Function(ResolveProgress progress);

/// One stage's outcome, kept for the error panel / diagnostics.
class StageAttempt {
  const StageAttempt({
    required this.stage,
    required this.ok,
    required this.detail,
    required this.elapsed,
    this.rawDetail = '',
  });

  final FallbackStage stage;
  final bool ok;

  /// Human-readable reason, e.g. `「xx解析」请求超时，已自动尝试其他接口`.
  final String detail;

  /// Raw exception text, kept for the error panel's expandable
  /// 详情 / copy button — never the headline.
  final String rawDetail;
  final Duration elapsed;

  @override
  String toString() =>
      '${stage.label}${ok ? '成功' : '失败'}：$detail'
      '（${elapsed.inMilliseconds}ms）';
}

/// A direct stream produced by one stage of the chain.
class ResolvedStream {
  const ResolvedStream({
    required this.url,
    required this.stage,
    this.headers = const {},
    this.alternates = const [],
    this.detail = '',
    this.attempts = const [],
  });

  final String url;
  final Map<String, String> headers;

  /// Backup lines the winning stage also produced (site play()).
  final List<String> alternates;
  final FallbackStage stage;

  /// e.g. the parses interface name that produced [url].
  final String detail;
  final List<StageAttempt> attempts;
}

/// Every stage failed; [summary] names each stage and its reason.
class FallbackFailure implements Exception {
  const FallbackFailure(this.attempts);

  final List<StageAttempt> attempts;

  String get summary => attempts.isEmpty
      ? '没有可尝试的解析方式'
      : attempts.map((a) => '${a.stage.label}：${a.detail}').join('；');

  /// Raw per-stage exceptions for the expandable 详情 / copy button.
  String get detailSummary => attempts
      .map(
        (a) =>
            '${a.stage.label}：${a.rawDetail.isEmpty ? a.detail : a.rawDetail}'
            '（${a.elapsed.inMilliseconds}ms）',
      )
      .join('\n');

  @override
  String toString() => '播放地址解析失败，已尝试：$summary';
}

/// In-memory counters of failed stages this session, read by the
/// diagnostics report (site_diagnostics.dart). Final give-ups are
/// also written to ErrorLog by the player so they survive restarts.
class PlaybackFallbackStats {
  static final Map<FallbackStage, int> _failures = {};
  static final Map<FallbackStage, int> _successes = {};

  static void recordFailure(FallbackStage stage) =>
      _failures[stage] = (_failures[stage] ?? 0) + 1;

  static void recordSuccess(FallbackStage stage) =>
      _successes[stage] = (_successes[stage] ?? 0) + 1;

  /// Stage label → failure count, only stages that failed.
  static Map<String, int> failureSnapshot() => {
    for (final e in _failures.entries) e.key.label: e.value,
  };

  static Map<String, int> successSnapshot() => {
    for (final e in _successes.entries) e.key.label: e.value,
  };

  static void resetForTest() {
    _failures.clear();
    _successes.clear();
  }
}

/// One parses interface's track record.
class ParseStat {
  const ParseStat({
    this.successes = 0,
    this.failures = 0,
    this.lastSuccessAt,
    this.lastAttemptAt,
  });

  final int successes;
  final int failures;
  final DateTime? lastSuccessAt;
  final DateTime? lastAttemptAt;

  int get total => successes + failures;

  /// Laplace-smoothed success rate: untried = 0.5 (between known-good
  /// and known-bad, so new interfaces still get a chance but never
  /// jump ahead of proven ones), 1/1 = 0.67, 9/10 ≈ 0.83, 0/5 ≈ 0.14.
  double get score => (successes + 1) / (total + 2);

  Map<String, dynamic> toJson() => {
    's': successes,
    'f': failures,
    if (lastSuccessAt != null) 'ls': lastSuccessAt!.millisecondsSinceEpoch,
    if (lastAttemptAt != null) 'la': lastAttemptAt!.millisecondsSinceEpoch,
  };

  factory ParseStat.fromJson(Map<String, dynamic> j) => ParseStat(
    successes: (j['s'] as num?)?.toInt() ?? 0,
    failures: (j['f'] as num?)?.toInt() ?? 0,
    lastSuccessAt: j['ls'] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch((j['ls'] as num).toInt()),
    lastAttemptAt: j['la'] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch((j['la'] as num).toInt()),
  );
}

/// Per-interface success/failure counters driving parses rotation
/// order: proven interfaces first, known-bad ones last (and, since
/// v0.25, only the best few are tried per playback at all).
/// [shared] is the app-wide instance —
/// the fallback chain, AppState.resolveEpisode and the player's
/// recovery ladder all record into it, so a success anywhere makes
/// that interface first choice next time. AppState loads/persists it
/// (SharedPreferences) via [encode]/[decode] + [onChanged]; this
/// class itself stays storage-agnostic and unit-testable.
class ParseInterfaceStats {
  ParseInterfaceStats({this.onChanged});

  static final ParseInterfaceStats shared = ParseInterfaceStats();

  /// Cap on remembered interfaces; oldest-attempted pruned first.
  static const maxEntries = 200;

  final Map<String, ParseStat> _byKey = {};

  /// Persistence hook (AppState saves [encode] output). Settable so
  /// [shared] can be wired after construction.
  void Function()? onChanged;

  static String keyOf(ParseInterface parse) =>
      '${parse.sourceId}|${parse.name}|${parse.url}';

  ParseStat statOf(ParseInterface parse) =>
      _byKey[keyOf(parse)] ?? const ParseStat();

  int get length => _byKey.length;

  void record(ParseInterface parse, {required bool ok, DateTime? now}) {
    final at = now ?? DateTime.now();
    final prev = statOf(parse);
    _byKey[keyOf(parse)] = ParseStat(
      successes: prev.successes + (ok ? 1 : 0),
      failures: prev.failures + (ok ? 0 : 1),
      lastSuccessAt: ok ? at : prev.lastSuccessAt,
      lastAttemptAt: at,
    );
    _prune();
    onChanged?.call();
  }

  void _prune() {
    if (_byKey.length <= maxEntries) return;
    final keys = _byKey.keys.toList()
      ..sort(
        (a, b) => (_byKey[a]!.lastAttemptAt ?? DateTime(0)).compareTo(
          _byKey[b]!.lastAttemptAt ?? DateTime(0),
        ),
      );
    for (final k in keys.take(_byKey.length - maxEntries)) {
      _byKey.remove(k);
    }
  }

  String encode() =>
      jsonEncode({for (final e in _byKey.entries) e.key: e.value.toJson()});

  /// Replace contents from [encode] output; corrupt input = empty.
  void decode(String? raw) {
    _byKey.clear();
    if (raw == null || raw.isEmpty) return;
    try {
      final map = jsonDecode(raw);
      if (map is! Map) return;
      map.forEach((k, v) {
        if (v is Map) {
          _byKey[k.toString()] = ParseStat.fromJson(v.cast<String, dynamic>());
        }
      });
      _prune();
    } catch (_) {
      _byKey.clear();
    }
  }

  void resetForTest() => _byKey.clear();
}

/// True when [url] already looks like a direct stream (media
/// extension / streaming scheme / HLS path shape).
bool isDirectStreamUrl(String url) =>
    url.trim().isNotEmpty && looksLikeMediaUrl(url);

/// True when [url] looks like a play *page* rather than a stream:
/// page extension (.html/.php/…) or a play/detail path segment.
/// Extensionless token URLs are deliberately NOT pages — many CDNs
/// serve direct streams that way, and scraping them would break
/// working lines.
bool looksLikePlayPageUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    return false;
  }
  if (isDirectStreamUrl(url)) return false;
  final path = uri.path.toLowerCase();
  if (RegExp(r'\.(html?|shtml|php|aspx?|jsp)$').hasMatch(path)) {
    return true;
  }
  return path.contains('/play/') ||
      path.contains('/vodplay/') ||
      path.contains('/vod-play/') ||
      path.endsWith('/play') ||
      path.contains('/detail/');
}

/// Streaming schemes mpv can open directly (v0.24): an address in
/// one of these is tried as a direct stream first, even when the
/// episode is marked needsResolve — sending `rtsp://…` to a parses
/// interface or a page scraper can only fail.
const directStreamSchemes = {
  'rtsp',
  'rtsps',
  'rtmp',
  'rtmps',
  'rtp',
  'srt',
  'udp',
  'mms',
  'mmsh',
  'ftp',
  'ftps',
};

/// Scheme of [url] after [normalizePlayUrl], lowercased, or ''.
/// Opaque ids (`opaque-id-9`) and relative paths have no scheme.
String playUrlScheme(String url) {
  final normalized = normalizePlayUrl(url.trim());
  final m = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*):').firstMatch(normalized);
  return m?.group(1)?.toLowerCase() ?? '';
}

/// True when [url] (after normalize: `//host` / bare domain are
/// completed) is an http(s) address — the only shape page scraping
/// and WebView sniffing can open.
bool isHttpPlayUrl(String url) {
  final scheme = playUrlScheme(url);
  return scheme == 'http' || scheme == 'https';
}

/// True when [url] is a direct streaming-scheme address
/// ([directStreamSchemes]) that should be tried as-is first.
bool isDirectStreamSchemeUrl(String url) =>
    directStreamSchemes.contains(playUrlScheme(url));

/// Validate a stage's result address (v0.24): normalize first, make
/// a relative result absolute against [base] when [base] is an
/// http(s) page, then accept http/https and streaming schemes
/// (rtsp/ftp/…). Returns the accepted address, or null when the
/// result is empty, still relative/opaque, an unplayable scheme
/// (magnet/ed2k/…), or identical to [target] (no progress).
/// Pre-v0.24 only `http` prefixes were accepted, so a parses
/// interface returning an rtsp/ftp link was thrown away.
String? acceptedResolvedUrl(String raw, {String? base, String? target}) {
  var url = normalizePlayUrl(raw.trim());
  if (url.isEmpty) return null;
  if (!isHttpPlayUrl(url) &&
      !isDirectStreamSchemeUrl(url) &&
      base != null &&
      isHttpPlayUrl(base)) {
    // Relative result (`/a/b.m3u8`, `../b.m3u8`): resolve against
    // the play page it came from. Opaque ids resolve to a path on
    // the page host too — that is the best available guess, and
    // mpv/the ladder judge the result like any other line.
    try {
      url = Uri.parse(normalizePlayUrl(base)).resolve(url).toString();
    } catch (_) {
      return null;
    }
    url = normalizePlayUrl(url);
  }
  final scheme = playUrlScheme(url);
  if (scheme != 'http' &&
      scheme != 'https' &&
      !directStreamSchemes.contains(scheme)) {
    return null;
  }
  if (target != null && url == normalizePlayUrl(target.trim())) return null;
  return url;
}

/// Site engine `play()` for the current entry/episode, injected by
/// the player (it owns the AppState/site lookup). May return an
/// episode still marked needsResolve whose URL is the play page —
/// the chain then feeds that page to the later stages.
typedef SitePlayResolver = Future<Episode?> Function();

/// Host pan-share resolution for an episode (v0.28.5): given the
/// original or site-resolved episode, return a direct-stream
/// episode or throw a readable reason. Injected by the player
/// with the user's cloud accounts.
typedef PanResolver = Future<Episode> Function(Episode episode);

/// Call one user-configured parses interface on a page URL.
typedef ParseResolver =
    Future<({String url, Map<String, String> headers})> Function(
      ParseInterface parse,
      String targetUrl,
    );

/// Scrape a play page for stream hits (static HTML + iframe
/// recursion in the app; faked in tests).
typedef PageScraper = Future<List<ScrapeHit>> Function(String pageUrl);

/// WebView sniffing of a play page; null = user cancelled. This
/// opens UI, so it is always the last stage.
typedef WebViewSniffer = Future<List<ScrapeHit>?> Function(String pageUrl);

/// Hard caps for one playback's parses stage (v0.25). Pre-v0.25
/// there was no count cap and a 60s budget, so a config with 100+
/// interfaces burned a full minute (and 100+ requests) per play
/// attempt. Now at most [kParseMaxAttempts] real requests, inside
/// [kParseBudget] total, however large the config is.
const kParseMaxAttempts = 8;
const kParseBudget = Duration(seconds: 18);

/// How the planned interfaces are launched, derived from the
/// aggregate markers present in the config (v0.25).
enum ParseStrategy {
  /// Default / Json+Web aggregate: hedged race (flag group bursts,
  /// the rest join one hedge delay apart).
  hedged,

  /// `Parallel` marker: launch up to the concurrency cap at once.
  parallel,

  /// `Sequence` marker only: strictly one at a time, next on
  /// failure — still bounded by the same count/time budget.
  sequence,
}

/// The parses stage plan for one resolve (v0.25): aggregate
/// markers expanded to the ordinary interfaces they cover,
/// duplicates removed, ordered flag-first then by historical
/// success rate, and capped at [kParseMaxAttempts] actual
/// requests. Aggregate markers themselves are NEVER in
/// [interfaces] and never requested.
class ParsePlan {
  const ParsePlan({
    required this.interfaces,
    required this.strategy,
    required this.configuredCount,
    required this.aggregateCount,
    required this.callableCount,
    required this.dedupedCount,
  });

  /// Ordinary interfaces to try, in order, length ≤ cap.
  final List<ParseInterface> interfaces;
  final ParseStrategy strategy;

  /// Raw entries handed in / aggregate markers among them /
  /// callable interfaces after dedupe / entries dropped as
  /// duplicates or non-callable junk. For the summary log line.
  final int configuredCount;
  final int aggregateCount;
  final int callableCount;
  final int dedupedCount;

  /// Callable interfaces left untried by the cap.
  int get cappedCount => callableCount - interfaces.length;

  /// One-line plan summary for logs/diagnostics (no URLs).
  String get summary =>
      '配置 $configuredCount 个（聚合标记 $aggregateCount 个已展开，'
      '去重/无效 $dedupedCount 个），可调用 $callableCount 个，'
      '本次最多试 ${interfaces.length} 个';
}

/// The chained resolver. All stage implementations are injected so
/// the ordering/timeout/failure bookkeeping is unit-testable.
class PlaybackFallbackChain {
  PlaybackFallbackChain({
    this.sitePlay,
    this.panResolver,
    this.panEpisode,
    this.parses = const [],
    this.parseResolver,
    this.scrapePage,
    this.webViewSniff,
    this.sitePlayTimeout = const Duration(seconds: 45),
    this.parseTimeout = const Duration(seconds: 8),
    this.scrapeTimeout = const Duration(seconds: 15),
    this.webViewTimeout = const Duration(seconds: 120),
    this.parseBudget = kParseBudget,
    this.parseMaxAttempts = kParseMaxAttempts,
    this.parseStats,
    this.onStageStart,
    this.onProgress,
    this.parseRaceConcurrency = 4,
    this.parseHedgeDelay = const Duration(milliseconds: 450),
  });

  final SitePlayResolver? sitePlay;

  /// Host pan resolve + the episode it should start from (the
  /// site-resolved episode replaces it when sitePlay returns a
  /// share link).
  final PanResolver? panResolver;
  final Episode? panEpisode;

  /// User-configured parses interfaces; flag-matched ones go first.
  final List<ParseInterface> parses;
  final ParseResolver? parseResolver;
  final PageScraper? scrapePage;
  final WebViewSniffer? webViewSniff;

  final Duration sitePlayTimeout;
  final Duration parseTimeout;
  final Duration scrapeTimeout;

  /// Generous: the user may need to tap play inside the WebView.
  final Duration webViewTimeout;

  /// Total time budget for the parses stage (v0.25: 18s, was 60s).
  /// Together with [parseMaxAttempts] this bounds one playback to
  /// single-digit requests inside ~15-20s however many interfaces
  /// the config declares; exhaustion is one summary attempt.
  final Duration parseBudget;

  /// Max actual parses requests per resolve (v0.25, default
  /// [kParseMaxAttempts] = 8). The best flag/success-rate
  /// interfaces win the slots; the rest are not tried this time.
  final int parseMaxAttempts;

  /// Success/failure counters for rotation order + recording.
  /// Defaults to [ParseInterfaceStats.shared].
  final ParseInterfaceStats? parseStats;

  ParseInterfaceStats get _stats => parseStats ?? ParseInterfaceStats.shared;

  /// UI hook (hints), called before each stage actually runs.
  final void Function(FallbackStage stage)? onStageStart;

  /// UI hook for the 解析地址/连接/缓冲 phases (v0.17). A per-call
  /// `resolve(onProgress: …)` is invoked in addition to this one.
  final ResolveProgressCallback? onProgress;

  /// Max parses interfaces in flight at once during the race
  /// (v0.17). Flag-matched interfaces burst first (up to 3 at once);
  /// the rest join hedged — see [parseHedgeDelay]. Clamped to ≥1.
  final int parseRaceConcurrency;

  /// Hedging delay (v0.17): after launching one parses interface,
  /// wait this long before launching the next (in flag/success-rate
  /// order) if none has succeeded yet; a failure launches the next
  /// immediately. A fast proven interface therefore still wins
  /// alone with no wasted requests, while a hanging one no longer
  /// blocks the queue for its full [parseTimeout]. Zero = launch up
  /// to [parseRaceConcurrency] immediately.
  final Duration parseHedgeDelay;

  /// Build the parses plan (v0.25): expand aggregate markers to
  /// the ordinary interfaces they cover, dedupe, order, cap.
  ///
  /// Expansion semantics: `Demo`/`Parallel`/`Sequence` cover the
  /// Json (type 1) interfaces, `Web` covers the Web (type 0) ones;
  /// covered interfaces sort ahead of uncovered ones (which still
  /// fill leftover cap slots, so a config whose only working
  /// interface sits outside the aggregate pool is not stranded).
  /// Strategy: any `Parallel` marker races in parallel; a lone
  /// `Sequence` marker tries strictly one by one; otherwise the
  /// hedged race. Ordering inside that: flag-matched first (the
  /// flag says which platform an interface supports), then
  /// aggregate-pool membership, then historical success rate
  /// ([ParseStat.score], untried in the middle), then most-recent
  /// success, then config order. At most [maxAttempts] interfaces
  /// are planned — the rest are simply not tried this playback.
  static ParsePlan planParses(
    List<ParseInterface> parses,
    String flag, {
    ParseInterfaceStats? stats,
    int maxAttempts = kParseMaxAttempts,
  }) {
    final s = stats ?? ParseInterfaceStats.shared;
    final deduped = dedupeParseInterfaces(parses);
    final aggregates = deduped.where((p) => p.isAggregate).toList();
    final callable = deduped.where((p) => p.isCallable).toList();

    // Types covered by the aggregate markers present; empty = no
    // aggregate preference (every callable interface is in-pool).
    final poolTypes = <int>{
      for (final a in aggregates)
        switch (a.kind) {
          ParseKind.webAggregate => 0,
          ParseKind.jsonAggregate ||
          ParseKind.parallel ||
          ParseKind.sequence => 1,
          ParseKind.normal || ParseKind.jarJson || ParseKind.mix => -1,
        },
    }..remove(-1);
    // FongMi jarJson/mix (type2/3 with a real URL) are
    // Json-shaped interfaces: they belong to the Json pool
    // an aggregate marker expands to (v0.28.13).
    bool inPool(ParseInterface p) =>
        poolTypes.isEmpty ||
        poolTypes.contains(p.type) ||
        (poolTypes.contains(1) &&
            (p.kind == ParseKind.jarJson || p.kind == ParseKind.mix));

    final strategy = aggregates.any((a) => a.kind == ParseKind.parallel)
        ? ParseStrategy.parallel
        : aggregates.isNotEmpty &&
              aggregates.every((a) => a.kind == ParseKind.sequence)
        ? ParseStrategy.sequence
        : ParseStrategy.hedged;

    final indexed = callable.asMap().entries.toList()
      ..sort((a, b) {
        final fa = flag.isNotEmpty && a.value.flags.contains(flag) ? 0 : 1;
        final fb = flag.isNotEmpty && b.value.flags.contains(flag) ? 0 : 1;
        if (fa != fb) return fa.compareTo(fb);
        final pa = inPool(a.value) ? 0 : 1;
        final pb = inPool(b.value) ? 0 : 1;
        if (pa != pb) return pa.compareTo(pb);
        final sa = s.statOf(a.value);
        final sb = s.statOf(b.value);
        final byScore = sb.score.compareTo(sa.score);
        if (byScore != 0) return byScore;
        final la = sa.lastSuccessAt;
        final lb = sb.lastSuccessAt;
        if (la != null || lb != null) {
          if (la == null) return 1;
          if (lb == null) return -1;
          final byRecent = lb.compareTo(la);
          if (byRecent != 0) return byRecent;
        }
        return a.key.compareTo(b.key);
      });
    final cap = maxAttempts < 1 ? 1 : maxAttempts;
    return ParsePlan(
      interfaces: [for (final e in indexed.take(cap)) e.value],
      strategy: strategy,
      configuredCount: parses.length,
      aggregateCount: aggregates.length,
      callableCount: callable.length,
      dedupedCount: parses.length - deduped.length,
    );
  }

  /// Planned interfaces in try order (see [planParses]): aggregate
  /// markers expanded away, duplicates removed, capped at
  /// [maxAttempts]. Shared with the player's recovery stage and
  /// AppState.resolveEpisode so every path is bounded identically.
  static List<ParseInterface> orderParses(
    List<ParseInterface> parses,
    String flag, {
    ParseInterfaceStats? stats,
    int maxAttempts = kParseMaxAttempts,
  }) => planParses(
    parses,
    flag,
    stats: stats,
    maxAttempts: maxAttempts,
  ).interfaces;

  static String _readable(Object e) => humanizeNetworkError(e);

  static String _raw(Object e) {
    final msg = e.toString();
    return msg.length > 300 ? '${msg.substring(0, 300)}…' : msg;
  }

  /// Resolve [rawUrl] to a direct stream.
  ///
  /// A direct-looking URL with [needsResolve] false short-circuits.
  /// Otherwise stages run in order until one yields a stream;
  /// throws [FallbackFailure] with every stage's reason when none do.
  Future<ResolvedStream> resolve({
    required String rawUrl,
    String flag = '',
    bool needsResolve = false,
    ResolveProgressCallback? onProgress,
  }) async {
    final attempts = <StageAttempt>[];
    var target = normalizePlayUrl(rawUrl.trim());
    final totalSw = Stopwatch()..start();

    void emit(ResolvePhase phase, {FallbackStage? stage, String detail = ''}) {
      final progress = ResolveProgress(
        phase: phase,
        stage: stage,
        detail: detail,
        elapsed: totalSw.elapsed,
      );
      this.onProgress?.call(progress);
      if (onProgress != null && !identical(onProgress, this.onProgress)) {
        onProgress(progress);
      }
    }

    /// Stage-start bookkeeping shared by every stage: legacy
    /// [onStageStart] hint hook + 解析地址 phase for the UI.
    void stageStarted(FallbackStage stage) {
      onStageStart?.call(stage);
      emit(ResolvePhase.resolving, stage: stage, detail: stage.label);
    }

    ResolvedStream succeed(
      FallbackStage stage,
      String url, {
      Map<String, String> headers = const {},
      List<String> alternates = const [],
      String detail = '',
      required Duration elapsed,
    }) {
      attempts.add(
        StageAttempt(
          stage: stage,
          ok: true,
          detail: detail.isEmpty ? '已获取直链' : detail,
          elapsed: elapsed,
        ),
      );
      PlaybackFallbackStats.recordSuccess(stage);
      // Hand-off phases for the UI: a direct stream exists, the
      // proxy/player now connects and buffers. PlaybackPreResolver
      // intercepts the buffering event and re-emits it after its
      // proxy prewarm has actually been kicked off.
      emit(ResolvePhase.connecting, stage: stage, detail: detail);
      emit(ResolvePhase.buffering, stage: stage, detail: '直链已获取');
      return ResolvedStream(
        url: url,
        stage: stage,
        headers: headers,
        alternates: alternates,
        detail: detail,
        attempts: List.unmodifiable(attempts),
      );
    }

    void fail(
      FallbackStage stage,
      String detail,
      Duration elapsed, {
      String rawDetail = '',
    }) {
      attempts.add(
        StageAttempt(
          stage: stage,
          ok: false,
          detail: detail,
          elapsed: elapsed,
          rawDetail: rawDetail,
        ),
      );
      PlaybackFallbackStats.recordFailure(stage);
    }

    if (!needsResolve && isDirectStreamUrl(target)) {
      stageStarted(FallbackStage.direct);
      return succeed(FallbackStage.direct, target, elapsed: Duration.zero);
    }
    // Streaming-scheme addresses (rtsp/ftp/…) are direct streams:
    // try them as-is before any resolving stage, needsResolve or
    // not (v0.24). If mpv cannot open one, the player's ladder
    // still gets its turn (lines / parses / cross-site).
    if (isDirectStreamSchemeUrl(target)) {
      stageStarted(FallbackStage.direct);
      return succeed(
        FallbackStage.direct,
        target,
        detail: '流媒体协议直连',
        elapsed: Duration.zero,
      );
    }

    // 1) Site engine play().
    Episode? siteResolved;
    String? sitePlayError;
    if (sitePlay != null) {
      stageStarted(FallbackStage.sitePlay);
      final sw = Stopwatch()..start();
      try {
        final ep = await sitePlay!().timeout(sitePlayTimeout);
        sw.stop();
        if (ep == null || ep.url.trim().isEmpty) {
          fail(FallbackStage.sitePlay, '站点未返回播放地址', sw.elapsed);
        } else if (!ep.needsResolve) {
          // Trust the engine's needsResolve flag: extensionless CDN
          // streams are legit direct links.
          return succeed(
            FallbackStage.sitePlay,
            normalizePlayUrl(ep.url),
            headers: ep.headers,
            alternates: ep.alternates,
            elapsed: sw.elapsed,
          );
        } else {
          // Still a page: hand it to the later stages.
          siteResolved = ep;
          target = normalizePlayUrl(ep.url);
          fail(FallbackStage.sitePlay, '站点返回页面地址，需再解析', sw.elapsed);
        }
      } on TimeoutException catch (e) {
        sw.stop();
        fail(
          FallbackStage.sitePlay,
          '请求超时（${sitePlayTimeout.inSeconds}秒）',
          sw.elapsed,
          rawDetail: _raw(e),
        );
      } catch (e) {
        sw.stop();
        sitePlayError = e.toString();
        fail(
          FallbackStage.sitePlay,
          _readable(e),
          sw.elapsed,
          rawDetail: _raw(e),
        );
      }
    }

    // 1.5) Host pan resolve (v0.28.5). Jar pan lines used to die
    // here: sitePlay returned a share link (or an auth msg when
    // the spider had no 配置中心 cookie) and the chain fed it to
    // external parse interfaces, which can only time out on pan
    // links (user logs: 4 interfaces, 8.5-35s, every time). The
    // host resolver uses the 网盘页 login directly. Auth failures
    // fail fast with login guidance — no parse interfaces, no
    // scrape, no WebView.
    final panCandidate = siteResolved ?? panEpisode;
    final panInfo = panCandidate == null
        ? null
        : PanShare.fromEpisode(panCandidate);
    final authError =
        sitePlayError != null && PanConfigSync.isPanAuthError(sitePlayError);
    if (panResolver != null &&
        panCandidate != null &&
        (panInfo != null && panInfo.shareId.isNotEmpty || authError)) {
      stageStarted(FallbackStage.panResolve);
      final sw = Stopwatch()..start();
      try {
        final ep = await panResolver!(panCandidate)
            .timeout(const Duration(seconds: 30));
        sw.stop();
        if (!ep.needsResolve && ep.url.trim().isNotEmpty) {
          return succeed(
            FallbackStage.panResolve,
            normalizePlayUrl(ep.url),
            headers: ep.headers,
            alternates: ep.alternates,
            elapsed: sw.elapsed,
          );
        }
        fail(FallbackStage.panResolve, '网盘解析未返回直链', sw.elapsed);
      } catch (e) {
        sw.stop();
        fail(
          FallbackStage.panResolve,
          _readable(e),
          sw.elapsed,
          rawDetail: _raw(e),
        );
        if (authError) {
          throw FallbackFailure(List.unmodifiable(attempts));
        }
      }
    } else if (authError) {
      // No host resolver wired: still fail fast, parse interfaces
      // cannot supply a pan cookie.
      fail(
        FallbackStage.panResolve,
        PanConfigSync.authGuidance(sitePlayError),
        Duration.zero,
      );
      throw FallbackFailure(List.unmodifiable(attempts));
    }
    // A pan share target never goes to parse interfaces/scrape.
    if (PanShare.detect(target) != null) {
      fail(FallbackStage.parseInterface, '网盘分享链接不走外部解析接口', Duration.zero);
      throw FallbackFailure(List.unmodifiable(attempts));
    }

    // Site play() may hand back a streaming-scheme address as the
    // still-needsResolve target; that is a direct stream (v0.24).
    if (isDirectStreamSchemeUrl(target)) {
      stageStarted(FallbackStage.direct);
      return succeed(
        FallbackStage.direct,
        target,
        detail: '流媒体协议直连',
        elapsed: Duration.zero,
      );
    }

    // v0.24 gating: parses interfaces accept ANY non-empty target
    // (opaque episode ids, relative paths, custom schemes — many
    // interfaces key off exactly those); only scraping / WebView
    // need a real http(s) page. Pre-v0.24 a non-http target skipped
    // all three stages and reported 「地址不是网页」.
    final targetIsPage = isHttpPlayUrl(target);
    final targetUsable = target.trim().isNotEmpty;

    // 2+3) Parses interfaces race each other AND the page scrape
    // (v0.17 起播加速): whichever produces a direct link first wins,
    // the rest are ignored (Dart futures cannot be cancelled, so
    // late results are dropped and never recorded into the stats).
    //
    // Race policy (v0.25 budget): the plan (planParses) expands
    // aggregate markers to ordinary interfaces, dedupes, orders
    // flag-first then by success rate, and caps the stage at
    // parseMaxAttempts (8) real requests inside parseBudget (18s)
    // — a 100+-interface config can no longer burn a minute.
    // Strategy comes from the markers: Parallel bursts up to the
    // concurrency cap, a lone Sequence goes strictly one by one,
    // otherwise flag-matched interfaces burst first (up to 3) and
    // the rest join hedged (one per parseHedgeDelay, or at once on
    // a failure), so a fast winner wastes no extra requests.
    // Failures are NOT logged per interface (v0.25): one summary
    // attempt records how many were tried, the failure-category
    // counts and total time; per-interface detail lives only in
    // that attempt's rawDetail (expandable 详情 / copy).
    final hasParses = parseResolver != null && parses.isNotEmpty;
    final plan = hasParses
        ? planParses(parses, flag, stats: _stats, maxAttempts: parseMaxAttempts)
        : null;
    if (hasParses && !targetUsable) {
      fail(FallbackStage.parseInterface, '播放地址为空，解析接口没有可解析的对象', Duration.zero);
    } else if (!hasParses && targetUsable) {
      fail(FallbackStage.parseInterface, '配置里没有解析接口可用', Duration.zero);
    } else if (hasParses && targetUsable && plan!.interfaces.isEmpty) {
      // Only aggregate markers / host-less junk configured: expand
      // to nothing, request nothing, say so in one line.
      fail(
        FallbackStage.parseInterface,
        plan.aggregateCount > 0 ? '配置里只有聚合解析标记，没有可调用的普通解析接口' : '配置里没有可调用的解析接口',
        Duration.zero,
        rawDetail: plan.summary,
      );
    }
    final raceParses = hasParses && targetUsable && plan!.interfaces.isNotEmpty;
    final raceScrape = scrapePage != null && targetIsPage;
    if (raceParses || raceScrape) {
      final ordered = raceParses ? plan.interfaces : const <ParseInterface>[];
      final strategy = plan?.strategy ?? ParseStrategy.hedged;
      final flagCount = flag.isEmpty
          ? 0
          : ordered.where((p) => p.flags.contains(flag)).length;
      final concurrency = strategy == ParseStrategy.sequence
          ? 1
          : (parseRaceConcurrency < 1 ? 1 : parseRaceConcurrency);
      final hedgeDelay = strategy == ParseStrategy.parallel
          ? Duration.zero
          : parseHedgeDelay;
      // Summary-only parse logging (v0.25).
      var parseTried = 0;
      var parseFailed = 0;
      var parseSummaryRecorded = false;
      final parseFailKinds = <String, int>{};
      final parseRawLines = <String>[];
      final done = Completer<ResolvedStream?>();
      final budgetSw = Stopwatch()..start();
      var settled = false;
      var parseClosed = !raceParses; // no more parse outcomes count
      var scrapeDone = !raceScrape;
      var nextIndex = 0;
      var inFlight = 0;
      Timer? hedgeTimer;
      Timer? budgetTimer;

      void cancelTimers() {
        hedgeTimer?.cancel();
        budgetTimer?.cancel();
      }

      void settle(ResolvedStream stream) {
        if (settled) return;
        settled = true;
        cancelTimers();
        if (!done.isCompleted) done.complete(stream);
      }

      /// Record the ONE summary attempt for the parses stage.
      void recordParseSummary({bool budgetExhausted = false}) {
        if (parseSummaryRecorded || parseFailed == 0 && !budgetExhausted) {
          return;
        }
        parseSummaryRecorded = true;
        final kinds = [
          for (final k in const ['超时', '未返回直链', '请求失败'])
            if ((parseFailKinds[k] ?? 0) > 0) '$k${parseFailKinds[k]}',
          if (parseTried > parseFailed) '未返回${parseTried - parseFailed}',
        ].join('、');
        fail(
          FallbackStage.parseInterface,
          '试了 $parseTried 个接口均未成功'
          '${kinds.isEmpty ? '' : '（$kinds）'}'
          '${budgetExhausted ? '，已达总时长上限' : ''}'
          '，总耗时 ${(budgetSw.elapsedMilliseconds / 1000).toStringAsFixed(1)}秒',
          budgetSw.elapsed,
          rawDetail: [
            if (plan != null) plan.summary,
            ...parseRawLines,
          ].join('\n'),
        );
      }

      void noteParseFailure(
        ParseInterface parse,
        String kind,
        String readable,
        Duration elapsed, {
        String raw = '',
      }) {
        parseFailed++;
        parseFailKinds[kind] = (parseFailKinds[kind] ?? 0) + 1;
        parseRawLines.add(
          '「${parse.name}」$readable（${elapsed.inMilliseconds}ms）'
          '${raw.isEmpty ? '' : ' $raw'}',
        );
      }

      void maybeFinish() {
        if (settled || done.isCompleted) return;
        final parsesDone =
            parseClosed || (nextIndex >= ordered.length && inFlight == 0);
        if (parsesDone && scrapeDone) {
          recordParseSummary();
          cancelTimers();
          done.complete(null);
        }
      }

      // Assigned below; launchNext's failure paths re-arm it.
      late void Function() scheduleHedge;

      // Launch the next queued interface if a slot is free and the
      // total budget has not run out. Returns true when launched.
      bool launchNext() {
        if (settled || parseClosed) return false;
        if (nextIndex >= ordered.length || inFlight >= concurrency) {
          return false;
        }
        if (nextIndex > 0 && budgetSw.elapsed > parseBudget) {
          parseClosed = true;
          recordParseSummary(budgetExhausted: true);
          maybeFinish();
          return false;
        }
        final parse = ordered[nextIndex++];
        parseTried++;
        inFlight++;
        final sw = Stopwatch()..start();
        // Per-interface timeout is always parseTimeout; the total
        // budget is enforced by the budget timer closing the race
        // (late in-flight outcomes are then ignored).
        Future<({String url, Map<String, String> headers})> future;
        try {
          future = parseResolver!(parse, target);
        } catch (e) {
          future = Future.error(e);
        }
        unawaited(
          future
              .timeout(parseTimeout)
              .then((r) {
                inFlight--;
                if (settled || parseClosed) return; // loser: ignore
                sw.stop();
                final url = acceptedResolvedUrl(
                  r.url,
                  base: target,
                  target: target,
                );
                if (url != null) {
                  _stats.record(parse, ok: true);
                  recordParseSummary();
                  settle(
                    succeed(
                      FallbackStage.parseInterface,
                      url,
                      headers: r.headers,
                      detail: '「${parse.name}」',
                      elapsed: sw.elapsed,
                    ),
                  );
                  return;
                }
                _stats.record(parse, ok: false);
                noteParseFailure(parse, '未返回直链', '未返回新的直链', sw.elapsed);
                if (launchNext()) scheduleHedge();
                maybeFinish();
              })
              .catchError((Object e) {
                inFlight--;
                if (settled || parseClosed) return; // loser: ignore
                sw.stop();
                _stats.record(parse, ok: false);
                if (e is TimeoutException) {
                  noteParseFailure(
                    parse,
                    '超时',
                    '请求超时（${parseTimeout.inSeconds}秒）',
                    sw.elapsed,
                    raw: _raw(e),
                  );
                } else {
                  noteParseFailure(
                    parse,
                    '请求失败',
                    _readable(e),
                    sw.elapsed,
                    raw: _raw(e),
                  );
                }
                if (launchNext()) scheduleHedge();
                maybeFinish();
              }),
        );
        return true;
      }

      scheduleHedge = () {
        hedgeTimer?.cancel();
        if (settled || parseClosed || nextIndex >= ordered.length) return;
        if (hedgeDelay <= Duration.zero) {
          while (launchNext()) {}
          return;
        }
        hedgeTimer = Timer(hedgeDelay, () {
          if (launchNext()) scheduleHedge();
        });
      };

      if (raceParses) {
        stageStarted(FallbackStage.parseInterface);
        // Parallel marker: burst to the concurrency cap. Otherwise
        // the flag group bursts (up to 3); with no flag match the
        // single best interface gets the first hedge window alone.
        final burst = strategy == ParseStrategy.parallel
            ? concurrency
            : flagCount > 0
            ? [3, flagCount, concurrency].reduce((a, b) => a < b ? a : b)
            : 1;
        for (var i = 0; i < burst; i++) {
          launchNext();
        }
        scheduleHedge();
        if (parseBudget > Duration.zero) {
          budgetTimer = Timer(parseBudget, () {
            if (settled || parseClosed) return;
            if (nextIndex >= ordered.length && inFlight == 0) return;
            parseClosed = true;
            hedgeTimer?.cancel();
            recordParseSummary(budgetExhausted: true);
            maybeFinish();
          });
        }
      }
      if (raceScrape) {
        stageStarted(FallbackStage.pageScrape);
        final sw = Stopwatch()..start();
        Future<List<ScrapeHit>> future;
        try {
          future = scrapePage!(target);
        } catch (e) {
          future = Future.error(e);
        }
        unawaited(
          future
              .timeout(scrapeTimeout)
              .then((hits) {
                scrapeDone = true;
                if (settled) return; // parse won: ignore
                sw.stop();
                // Hits may be relative to the page or streaming-
                // scheme links; absolutize + validate (v0.24).
                ({String url, Map<String, String> headers, String source})? hit;
                for (final h in hits) {
                  final accepted = acceptedResolvedUrl(h.url, base: target);
                  if (accepted != null) {
                    hit = (url: accepted, headers: h.headers, source: h.source);
                    break;
                  }
                }
                if (hit != null) {
                  recordParseSummary();
                  settle(
                    succeed(
                      FallbackStage.pageScrape,
                      hit.url,
                      headers: hit.headers,
                      detail: hit.source,
                      elapsed: sw.elapsed,
                    ),
                  );
                  return;
                }
                fail(FallbackStage.pageScrape, '页面里未找到直链', sw.elapsed);
                maybeFinish();
              })
              .catchError((Object e) {
                scrapeDone = true;
                if (settled) return; // parse won: ignore
                sw.stop();
                if (e is TimeoutException) {
                  fail(
                    FallbackStage.pageScrape,
                    '请求超时（${scrapeTimeout.inSeconds}秒）',
                    sw.elapsed,
                    rawDetail: _raw(e),
                  );
                } else {
                  fail(
                    FallbackStage.pageScrape,
                    _readable(e),
                    sw.elapsed,
                    rawDetail: _raw(e),
                  );
                }
                maybeFinish();
              }),
        );
      }
      maybeFinish();
      final winner = await done.future;
      if (winner != null) return winner;
    }

    // 4) WebView sniffing: let the page's own player load the stream
    // and observe it. Opens UI — always last, only for page URLs.
    if (webViewSniff != null && targetIsPage) {
      stageStarted(FallbackStage.webViewSniff);
      final sw = Stopwatch()..start();
      try {
        final hits = await webViewSniff!(target).timeout(webViewTimeout);
        sw.stop();
        if (hits == null) {
          fail(FallbackStage.webViewSniff, '已取消嗅探', sw.elapsed);
        } else {
          ({String url, Map<String, String> headers, String source})? hit;
          for (final h in hits) {
            final accepted = acceptedResolvedUrl(h.url, base: target);
            if (accepted != null) {
              hit = (url: accepted, headers: h.headers, source: h.source);
              break;
            }
          }
          if (hit != null) {
            return succeed(
              FallbackStage.webViewSniff,
              hit.url,
              headers: hit.headers,
              detail: hit.source,
              elapsed: sw.elapsed,
            );
          }
          fail(FallbackStage.webViewSniff, '未嗅探到视频流', sw.elapsed);
        }
      } on TimeoutException catch (e) {
        sw.stop();
        fail(
          FallbackStage.webViewSniff,
          '请求超时（${webViewTimeout.inSeconds}秒）',
          sw.elapsed,
          rawDetail: _raw(e),
        );
      } catch (e) {
        sw.stop();
        fail(
          FallbackStage.webViewSniff,
          _readable(e),
          sw.elapsed,
          rawDetail: _raw(e),
        );
      }
    }

    throw FallbackFailure(List.unmodifiable(attempts));
  }
}

/// Pre-resolve / prewarm for the detail page (v0.17 起播加速).
///
/// While the user is still looking at the detail page, resolve the
/// first episode in the background, cache the direct stream, warm
/// DNS for the page/parses/stream hosts and prewarm the local HLS
/// proxy (playlist + first segments). Tapping play then reuses the
/// cached [ResolvedStream] via [PlaybackPreResolver.peek] /
/// [PlaybackPreResolver.resolve] instead of paying the whole
/// fallback chain on the critical path.
///
/// Safety bounds, same as the chain: only the user-configured
/// sites/parses the injected chain already calls are contacted;
/// nothing is discovered or invented here. Cached stream URLs are
/// often signed/short-lived, hence the short default TTL.

/// Warm DNS for one host (default: [HlsProxy.warmDns]).
typedef DnsWarmer = void Function(String host);

/// Prewarm the playback proxy for a resolved stream (default:
/// [HlsProxy.prewarm]); returns whether the URL was proxyable.
typedef ProxyWarmer = bool Function(
  String url, {
  required Map<String, String> headers,
  required bool isLive,
  int? maxHeight,
});

/// Stable fingerprint of one resolve request: identity (entry /
/// episode, when the caller provides it) + raw URL + flag +
/// needsResolve + sorted headers. Any change produces a different
/// fingerprint, so a changed line/header set never reuses a stale
/// cached stream. FNV-1a hex — for cache keys/logging, not security.
String playbackFingerprint({
  required String rawUrl,
  String flag = '',
  bool needsResolve = false,
  Map<String, String> headers = const {},
  String identity = '',
}) {
  final material = _fingerprintMaterial(
    rawUrl: rawUrl,
    flag: flag,
    needsResolve: needsResolve,
    headers: headers,
    identity: identity,
  );
  var hash = 0x811c9dc5;
  for (final unit in material.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

String _fingerprintMaterial({
  required String rawUrl,
  required String flag,
  required bool needsResolve,
  required Map<String, String> headers,
  required String identity,
}) {
  final keys = headers.keys.toList()..sort();
  return [
    identity,
    rawUrl.trim(),
    flag,
    needsResolve ? 'resolve' : 'direct',
    for (final k in keys) '$k=${headers[k]}',
  ].join('\n');
}

/// A cached pre-resolved stream plus its freshness window.
class PreResolvedStream {
  const PreResolvedStream({
    required this.stream,
    required this.fingerprint,
    required this.resolvedAt,
    required this.expiresAt,
    this.fromCache = false,
  });

  final ResolvedStream stream;
  final String fingerprint;
  final DateTime resolvedAt;
  final DateTime expiresAt;

  /// True when served from cache without re-running the chain.
  final bool fromCache;

  bool isFreshAt(DateTime now) => now.isBefore(expiresAt);
}

/// TTL cache + in-flight dedupe + DNS/proxy warm-up around a
/// [PlaybackFallbackChain]. [shared] is the app-wide instance so
/// the detail page (pre-resolve) and the player (peek/resolve)
/// share one cache even though each builds its own chain.
class PlaybackPreResolver {
  PlaybackPreResolver({
    this.ttl = const Duration(minutes: 3),
    this.maxEntries = 32,
    DnsWarmer? dnsWarmer,
    ProxyWarmer? proxyWarmer,
    DateTime Function()? now,
  }) : _dnsWarmer = dnsWarmer ?? HlsProxy.instance.warmDns,
       _proxyWarmer = proxyWarmer ?? HlsProxy.instance.prewarm,
       _now = now ?? DateTime.now;

  static final PlaybackPreResolver shared = PlaybackPreResolver();

  /// How long a resolved stream stays reusable. Signed CDN URLs
  /// expire, so keep this short; zero disables caching (in-flight
  /// dedupe still applies).
  final Duration ttl;

  /// Cache cap; oldest-resolved entries evicted first.
  final int maxEntries;

  final DnsWarmer _dnsWarmer;
  final ProxyWarmer _proxyWarmer;
  final DateTime Function() _now;

  final Map<String, PreResolvedStream> _cache = {};
  final Map<String, Future<ResolvedStream>> _inflight = {};

  int get cacheSize {
    _purgeExpired();
    return _cache.length;
  }

  void clear() => _cache.clear();

  void _purgeExpired() {
    final now = _now();
    _cache.removeWhere((_, e) => !e.isFreshAt(now));
  }

  String _key({
    required String rawUrl,
    required String flag,
    required bool needsResolve,
    required Map<String, String> headers,
    required String identity,
  }) => _fingerprintMaterial(
    rawUrl: rawUrl,
    flag: flag,
    needsResolve: needsResolve,
    headers: headers,
    identity: identity,
  );

  /// Drop one cached entry (e.g. playback of the cached stream
  /// failed and the player wants a fresh resolve).
  void invalidate({
    required String rawUrl,
    String flag = '',
    bool needsResolve = false,
    Map<String, String> headers = const {},
    String identity = '',
  }) {
    _cache.remove(
      _key(
        rawUrl: rawUrl,
        flag: flag,
        needsResolve: needsResolve,
        headers: headers,
        identity: identity,
      ),
    );
  }

  /// Fresh cached stream for this request, or null. Synchronous —
  /// the player calls this on open and only runs the chain on a
  /// miss. A hit counts as use for eviction order.
  PreResolvedStream? peek({
    required String rawUrl,
    String flag = '',
    bool needsResolve = false,
    Map<String, String> headers = const {},
    String identity = '',
  }) {
    _purgeExpired();
    final key = _key(
      rawUrl: rawUrl,
      flag: flag,
      needsResolve: needsResolve,
      headers: headers,
      identity: identity,
    );
    final entry = _cache.remove(key);
    if (entry == null) return null;
    _cache[key] = entry; // most-recently used
    return PreResolvedStream(
      stream: entry.stream,
      fingerprint: entry.fingerprint,
      resolvedAt: entry.resolvedAt,
      expiresAt: entry.expiresAt,
      fromCache: true,
    );
  }

  static String _identityOf(MediaEntry entry, Episode episode) =>
      '${entry.siteKey}|${entry.id}|${episode.name}';

  /// [peek] for an entry's first playable episode (what
  /// [preResolveFirstEpisode] warmed).
  PreResolvedStream? peekFirstEpisode(
    MediaEntry entry, {
    Map<String, String> headers = const {},
  }) {
    final episode = entry.playableEpisodes.firstOrNull;
    if (episode == null || episode.url.trim().isEmpty) return null;
    return peek(
      rawUrl: episode.url,
      flag: episode.flag,
      needsResolve: episode.needsResolve,
      headers: {...entry.headers, ...episode.headers, ...headers},
      identity: _identityOf(entry, episode),
    );
  }

  /// Resolve through the cache: fresh hit returns immediately,
  /// concurrent calls for the same fingerprint share one chain run
  /// (no duplicate parse/scrape requests), a miss runs [chain],
  /// warms DNS + proxy and caches the result for [ttl] (or the
  /// per-call [ttl] override). Failures are never cached and
  /// propagate as [FallbackFailure] — use [preResolve] for the
  /// best-effort detail-page variant.
  Future<ResolvedStream> resolve({
    required PlaybackFallbackChain chain,
    required String rawUrl,
    String flag = '',
    bool needsResolve = false,
    Map<String, String> headers = const {},
    String identity = '',
    bool isLive = false,
    int? maxHeight,
    bool warmProxy = true,
    Duration? ttl,
    ResolveProgressCallback? onProgress,
  }) {
    void emit(ResolvePhase phase, {FallbackStage? stage, String detail = ''}) {
      onProgress?.call(
        ResolveProgress(phase: phase, stage: stage, detail: detail),
      );
    }

    final hit = peek(
      rawUrl: rawUrl,
      flag: flag,
      needsResolve: needsResolve,
      headers: headers,
      identity: identity,
    );
    if (hit != null) {
      // v0.20: a cache hit may land minutes after the detail-page
      // prewarm — its proxy session may have been evicted and DNS
      // may have cooled. Re-warm both (deduped/idempotent in
      // HlsProxy) so first frame still starts hot.
      final hitAge = _now().difference(hit.resolvedAt);
      if (hitAge > const Duration(seconds: 60)) {
        _dnsWarmer(Uri.tryParse(hit.stream.url)?.host ?? '');
      }
      if (warmProxy && hitAge > const Duration(seconds: 60)) {
        try {
          _proxyWarmer(
            hit.stream.url,
            headers: {...headers, ...hit.stream.headers},
            isLive: isLive,
            maxHeight: maxHeight,
          );
        } catch (_) {
          // Prewarm is best-effort; direct playback still works.
        }
      }
      emit(ResolvePhase.connecting, stage: hit.stream.stage, detail: '预解析缓存命中');
      emit(ResolvePhase.buffering, stage: hit.stream.stage, detail: '预解析缓存命中');
      return Future.value(hit.stream);
    }
    final key = _key(
      rawUrl: rawUrl,
      flag: flag,
      needsResolve: needsResolve,
      headers: headers,
      identity: identity,
    );
    final existing = _inflight[key];
    if (existing != null) {
      // Join the in-flight run; still report phase transitions to
      // this caller when it lands.
      emit(ResolvePhase.resolving, detail: '预解析进行中');
      unawaited(
        existing.then((stream) {
          emit(ResolvePhase.connecting, stage: stream.stage, detail: '预解析完成');
          emit(ResolvePhase.buffering, stage: stream.stage, detail: '预解析完成');
        }, onError: (_) {}),
      );
      return existing;
    }
    final future = _resolveAndCache(
      chain: chain,
      key: key,
      rawUrl: rawUrl,
      flag: flag,
      needsResolve: needsResolve,
      headers: headers,
      identity: identity,
      isLive: isLive,
      maxHeight: maxHeight,
      warmProxy: warmProxy,
      ttl: ttl ?? this.ttl,
      onProgress: onProgress,
    );
    _inflight[key] = future;
    unawaited(
      future.then<void>((_) {}, onError: (_) {}).whenComplete(() {
        if (identical(_inflight[key], future)) _inflight.remove(key);
      }),
    );
    return future;
  }

  Future<ResolvedStream> _resolveAndCache({
    required PlaybackFallbackChain chain,
    required String key,
    required String rawUrl,
    required String flag,
    required bool needsResolve,
    required Map<String, String> headers,
    required String identity,
    required bool isLive,
    required int? maxHeight,
    required bool warmProxy,
    required Duration ttl,
    required ResolveProgressCallback? onProgress,
  }) async {
    // DNS first, in parallel with everything else: play page and
    // the planned parses interfaces the race may launch (v0.25:
    // capped plan only — not all 100+ configured hosts, and never
    // aggregate markers, which have no host).
    _dnsWarmer(Uri.tryParse(rawUrl.trim())?.host ?? '');
    for (final parse in PlaybackFallbackChain.planParses(
      chain.parses,
      flag,
      maxAttempts: chain.parseMaxAttempts,
    ).interfaces) {
      _dnsWarmer(Uri.tryParse(parse.url.trim())?.host ?? '');
    }
    final stream = await chain.resolve(
      rawUrl: rawUrl,
      flag: flag,
      needsResolve: needsResolve,
      // When warming the proxy ourselves, hold the chain's
      // buffering event and re-emit it after the prewarm kick-off
      // so 「缓冲」 means segments are actually being prefetched.
      onProgress: onProgress == null
          ? null
          : (progress) {
              if (warmProxy && progress.phase == ResolvePhase.buffering) {
                return;
              }
              onProgress(progress);
            },
    );
    _dnsWarmer(Uri.tryParse(stream.url)?.host ?? '');
    if (warmProxy) {
      var warmed = false;
      try {
        warmed = _proxyWarmer(
          stream.url,
          headers: {...headers, ...stream.headers},
          isLive: isLive,
          maxHeight: maxHeight,
        );
      } catch (_) {
        // Prewarm is best-effort; direct playback still works.
      }
      onProgress?.call(
        ResolveProgress(
          phase: ResolvePhase.buffering,
          stage: stream.stage,
          detail: warmed ? '代理预热中' : '直链已获取',
        ),
      );
    }
    final resolvedAt = _now();
    _purgeExpired();
    _cache.remove(key);
    _cache[key] = PreResolvedStream(
      stream: stream,
      fingerprint: playbackFingerprint(
        rawUrl: rawUrl,
        flag: flag,
        needsResolve: needsResolve,
        headers: headers,
        identity: identity,
      ),
      resolvedAt: resolvedAt,
      expiresAt: resolvedAt.add(ttl),
    );
    final cap = maxEntries < 1 ? 1 : maxEntries;
    while (_cache.length > cap) {
      _cache.remove(_cache.keys.first);
    }
    return stream;
  }

  /// Best-effort [resolve] for the detail page: never throws,
  /// returns null on failure (reported via [onError] when given)
  /// and leaves nothing cached, so tapping play retries fresh.
  Future<ResolvedStream?> preResolve({
    required PlaybackFallbackChain chain,
    required String rawUrl,
    String flag = '',
    bool needsResolve = false,
    Map<String, String> headers = const {},
    String identity = '',
    bool isLive = false,
    int? maxHeight,
    bool warmProxy = true,
    Duration? ttl,
    ResolveProgressCallback? onProgress,
    void Function(Object error)? onError,
  }) async {
    try {
      return await resolve(
        chain: chain,
        rawUrl: rawUrl,
        flag: flag,
        needsResolve: needsResolve,
        headers: headers,
        identity: identity,
        isLive: isLive,
        maxHeight: maxHeight,
        warmProxy: warmProxy,
        ttl: ttl,
        onProgress: onProgress,
      );
    } catch (e) {
      onError?.call(e);
      return null;
    }
  }

  /// Detail-page entry point: pre-resolve [entry]'s first playable
  /// episode (flag/needsResolve/headers taken from the episode,
  /// identity from site+entry+episode) and warm DNS + proxy.
  /// Fire-and-forget safe: never throws. The [chain] passed here
  /// should carry no webViewSniff — pre-resolving must never pop
  /// UI from the detail page; the player can still sniff on a
  /// cache miss when the user actually taps play.
  Future<ResolvedStream?> preResolveFirstEpisode({
    required MediaEntry entry,
    required PlaybackFallbackChain chain,
    Map<String, String> headers = const {},
    bool? isLive,
    int? maxHeight,
    bool warmProxy = true,
    Duration? ttl,
    ResolveProgressCallback? onProgress,
    void Function(Object error)? onError,
  }) {
    final episode = entry.playableEpisodes.firstOrNull;
    if (episode == null || episode.url.trim().isEmpty) {
      return Future.value(null);
    }
    return preResolve(
      chain: chain,
      rawUrl: episode.url,
      flag: episode.flag,
      needsResolve: episode.needsResolve,
      headers: {...entry.headers, ...episode.headers, ...headers},
      identity: _identityOf(entry, episode),
      isLive: isLive ?? entry.isLive,
      maxHeight: maxHeight,
      warmProxy: warmProxy,
      ttl: ttl,
      onProgress: onProgress,
      onError: onError,
    );
  }
}

/// A same-title episode found on another of the user's sites.
class CrossSiteMatch {
  const CrossSiteMatch({
    required this.site,
    required this.entry,
    required this.episode,
    required this.episodeIndex,
  });

  final VodSite site;
  final MediaEntry entry;
  final Episode episode;
  final int episodeIndex;
}

/// Title normalization for same-title matching: drop whitespace and
/// punctuation, lowercase. Deliberately conservative — a wrong-title
/// switch is worse than no switch.
String normalizeTitleForMatch(String title) => title
    .toLowerCase()
    .replaceAll(RegExp(r'[\s《》〈〉【】\[\]（）()·・\-—_：:，,。.!！?？’“”/\\|]+'), '')
    .replaceAll(RegExp("['\"]+"), '')
    .trim();

/// Match score: 2 = normalized-equal, 1 = one contains the other
/// (and the shorter is at least 60% of the longer, so 「庆余年」 does
/// not match a much longer different title), 0 = no match.
int titleMatchScore(String wanted, String candidate) {
  final a = normalizeTitleForMatch(wanted);
  final b = normalizeTitleForMatch(candidate);
  if (a.isEmpty || b.isEmpty) return 0;
  if (a == b) return 2;
  final shorter = a.length <= b.length ? a : b;
  final longer = a.length <= b.length ? b : a;
  if (longer.contains(shorter) && shorter.length >= longer.length * 0.6) {
    return 1;
  }
  return 0;
}

/// Episode number from a name like 第03集 / EP3 / 03, else null.
int? episodeNumberOf(String name) {
  final m =
      RegExp(r'第\s*0*(\d+)\s*[集话期]').firstMatch(name) ??
      RegExp(r'\bEP?\s*0*(\d+)\b', caseSensitive: false).firstMatch(name) ??
      RegExp(r'^0*(\d+)$').firstMatch(name.trim());
  return m == null ? null : int.tryParse(m.group(1)!);
}

/// Pick the episode corresponding to [episodeIndex]/[episodeName]
/// from [episodes]: exact index when in range and numbers don't
/// contradict, else same episode number, else same name, else null
/// (never guess the first episode of a long series).
({Episode episode, int index})? pickMatchingEpisode(
  List<Episode> episodes, {
  required int episodeIndex,
  required String episodeName,
}) {
  if (episodes.isEmpty) return null;
  final wantedNo = episodeNumberOf(episodeName);
  if (wantedNo != null) {
    for (var i = 0; i < episodes.length; i++) {
      if (episodeNumberOf(episodes[i].name) == wantedNo) {
        return (episode: episodes[i], index: i);
      }
    }
    // Numbered series but no such episode here: don't substitute.
    if (episodes.any((e) => episodeNumberOf(e.name) != null)) return null;
  }
  if (episodeIndex >= 0 && episodeIndex < episodes.length) {
    return (episode: episodes[episodeIndex], index: episodeIndex);
  }
  for (var i = 0; i < episodes.length; i++) {
    if (episodes[i].name.trim() == episodeName.trim()) {
      return (episode: episodes[i], index: i);
    }
  }
  if (episodes.length == 1) return (episode: episodes.first, index: 0);
  return null;
}

/// Cross-site fallback: search the user's other usable sites for the
/// same title and return the matching episode. Bounded work:
/// [maxSites] sites, [concurrency] at a time, [perSiteTimeout] each;
/// site errors are swallowed (reported via [onSiteError]) so one dead
/// site never blocks the rest. Only sites the caller passes in
/// (player passes AppState.supportedSites) are ever contacted.
Future<CrossSiteMatch?> searchAcrossSites({
  required String title,
  required String episodeName,
  required int episodeIndex,
  required List<VodSite> sites,
  required SiteClient Function(VodSite site) clientFactory,
  String excludeSiteKey = '',
  int maxSites = 20,
  int concurrency = 6,
  Duration perSiteTimeout = const Duration(seconds: 6),

  /// Overall wall-clock budget for search+detail (v0.28.48).
  /// Null = unbounded (legacy). Callers behind a foreground
  /// dialog pass a deadline so 5 batches x 20 sites can never
  /// stack into a minute-long spinner again.
  Duration? overallTimeout,
  int Function(VodSite site)? rankOf,
  void Function(VodSite site, Object error)? onSiteError,
}) async {
  final pool = sites
      // Auto 换源 respects the changeable tri-state: locked
      // (0, 配置中心） and user-closed (2) sites are skipped.
      .where((s) => s.key != excludeSiteKey && s.searchable && s.isChangeable)
      .toList();
  if (rankOf != null) {
    final indexed = pool.asMap().entries.toList()
      ..sort((a, b) {
        final r = rankOf(a.value).compareTo(rankOf(b.value));
        return r != 0 ? r : a.key.compareTo(b.key);
      });
    pool
      ..clear()
      ..addAll(indexed.map((e) => e.value));
  }
  final candidates = pool.take(maxSites).toList();
  if (candidates.isEmpty || title.trim().isEmpty) return null;

  final deadline = overallTimeout == null
      ? null
      : DateTime.now().add(overallTimeout);
  Duration budgetFor(Duration want) {
    if (deadline == null) return want;
    final left = deadline.difference(DateTime.now());
    if (left <= Duration.zero) return Duration.zero;
    return left < want ? left : want;
  }

  // Search phase (v0.28.48 worker pool, was chunked Future.wait):
  // a hung site no longer barriers its whole chunk — each worker
  // pulls the next site as soon as it frees. An exact-title hit
  // stops workers pulling NEW sites (in-flight ones finish
  // inside their per-site timeout), then detail runs at once.
  final hits = <({int score, int order, VodSite site, MediaEntry entry})>[];
  var next = 0;
  var exactFound = false;
  final exactSignal = Completer<void>();
  Future<void> worker() async {
    while (!exactFound && next < candidates.length) {
      final budget = budgetFor(perSiteTimeout);
      if (budget <= Duration.zero) return;
      final i = next++;
      final site = candidates[i];
      try {
        final page = await clientFactory(site).search(title).timeout(budget);
        for (final entry in page.items) {
          final score = titleMatchScore(title, entry.title);
          if (score > 0) {
            hits.add((score: score, order: i, site: site, entry: entry));
            if (score >= 2 && !exactFound) {
              exactFound = true;
              if (!exactSignal.isCompleted) exactSignal.complete();
            }
          }
        }
      } catch (e) {
        onSiteError?.call(site, e);
      }
    }
  }

  final workers = concurrency.clamp(1, candidates.length);
  // Exact hit: go to detail without waiting for in-flight
  // searches on other sites (they stop pulling new sites and
  // finish in background inside their timeout).
  await Future.any([
    Future.wait([for (var i = 0; i < workers; i++) worker()]),
    exactSignal.future,
  ]);
  if (hits.isEmpty) return null;
  return _detailPhase(
    hits,
    title,
    episodeName,
    episodeIndex,
    clientFactory,
    perSiteTimeout,
    onSiteError,
    deadline: deadline,
  );
}

/// Detail phase (v0.28.48 waves of 2, was strictly sequential
/// up to 6 hits x perSiteTimeout = 90s worst case): each wave
/// runs concurrently and the best-ordered success in the wave
/// wins, so ordering preference is kept without serial waits.
Future<CrossSiteMatch?> _detailPhase(
  List<({int score, int order, VodSite site, MediaEntry entry})> hits,
  String title,
  String episodeName,
  int episodeIndex,
  SiteClient Function(VodSite site) clientFactory,
  Duration perSiteTimeout,
  void Function(VodSite site, Object error)? onSiteError, {
  DateTime? deadline,
}) async {
  hits.sort((a, b) {
    final s = b.score.compareTo(a.score);
    return s != 0 ? s : a.order.compareTo(b.order);
  });
  final top = hits.take(6).toList();
  for (var i = 0; i < top.length; i += 2) {
    var budget = perSiteTimeout;
    if (deadline != null) {
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) return null;
      if (left < budget) budget = left;
    }
    final wave = top.skip(i).take(2).toList();
    final results = await Future.wait([
      for (final hit in wave)
        () async {
          try {
            final client = clientFactory(hit.site);
            var entry = hit.entry;
            if (entry.episodes.isEmpty) {
              entry = await client.detail(entry).timeout(budget);
            }
            final picked = pickMatchingEpisode(
              entry.playableEpisodes,
              episodeIndex: episodeIndex,
              episodeName: episodeName,
            );
            if (picked == null || picked.episode.url.trim().isEmpty) {
              return null;
            }
            if (entry.siteKey.isEmpty) {
              entry = MediaEntry(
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
                siteKey: hit.site.key,
              );
            }
            return CrossSiteMatch(
              site: hit.site,
              entry: entry,
              episode: picked.episode,
              episodeIndex: picked.index,
            );
          } catch (e) {
            onSiteError?.call(hit.site, e);
            return null;
          }
        }(),
    ]);
    for (final r in results) {
      if (r != null) return r;
    }
  }
  return null;
}

/// One automatic-recovery round for one episode (v0.23): the
/// structural guarantee that 「播不了」 terminates instead of
/// cycling through sources forever.
///
/// Every automatic stage claims its slot here exactly once:
/// * each play line of each entry ([markLineTried], keyed by
///   entry id + line index — NOT by episode name, because the
///   same episode is named differently on different lines
///   （第01集 / 01 / EP1) and a name-keyed tried-set reset on
///   every rotation, which was the v0.22 infinite source loop);
/// * each parses interface ([claimParse], across line switches
///   too — a new line must not resurrect tried interfaces);
/// * software decode and reconnects per entry;
/// * cross-site switches (visited sites are never searched or
///   switched to again within the round).
///
/// On top of the per-stage claims, [claimAttempt] is a hard
/// budget backstop: EVERY automatic failure — mpv error,
/// watchdog, resolve/pan/bad-URL failure inside open — must
/// claim one attempt, so no failure path can loop outside the
/// budget. Once [exhausted], late errors are ignored and the
/// error panel stays.
///
/// A session is reset only by explicit user action (manual
/// episode/line switch, refresh, retry), by moving to another
/// episode, or after sustained successful playback
/// ([recoveryResetEarned]) — never by an automatic stage.
class RecoverySession {
  RecoverySession({this.maxCrossSiteSwitches = 3});

  final int maxCrossSiteSwitches;

  final Set<String> _triedLineKeys = {};
  final Set<String> _triedParseKeys = {};
  final Set<String> _softDecodeEntryKeys = {};
  final Map<String, int> _reconnectsByEntry = {};

  /// Sites already searched or switched to in this round;
  /// cross-site fallback never revisits them.
  final Set<String> visitedSiteKeys = {};

  /// Automatic failures claimed so far (see [claimAttempt]).
  int attempts = 0;

  int crossSiteSwitches = 0;

  /// Latched when the round gives up: no automatic stage may
  /// run again until the session is reset by the user / a new
  /// episode / sustained playback.
  bool exhausted = false;

  static String lineKey(String entryId, int lineIndex) =>
      '$entryId\u001f$lineIndex';

  /// Line indexes already tried for [entryId], in the shape
  /// `nextUntriedLine` consumes.
  Set<int> triedLineIndexesFor(String entryId) {
    final prefix = '$entryId\u001f';
    return {
      for (final key in _triedLineKeys)
        if (key.startsWith(prefix)) ?int.tryParse(key.substring(prefix.length)),
    };
  }

  /// Claim [lineIndex] of [entryId] as tried. True the first
  /// time only.
  bool markLineTried(String entryId, int lineIndex) =>
      _triedLineKeys.add(lineKey(entryId, lineIndex));

  bool lineTried(String entryId, int lineIndex) =>
      _triedLineKeys.contains(lineKey(entryId, lineIndex));

  /// Claim a parses interface for this round. True once only,
  /// across every line/entry the round touches.
  bool claimParse(String parseKey) => _triedParseKeys.add(parseKey);

  bool parseTried(String parseKey) => _triedParseKeys.contains(parseKey);

  /// Software-decode retry: once per entry per round.
  bool claimSoftDecode(String entryId) => _softDecodeEntryKeys.add(entryId);

  int reconnectCount(String entryId) => _reconnectsByEntry[entryId] ?? 0;

  /// Same-line reconnect: at most [max] per entry per round.
  bool claimReconnect(String entryId, {int max = 2}) {
    final count = reconnectCount(entryId);
    if (count >= max) return false;
    _reconnectsByEntry[entryId] = count + 1;
    return true;
  }

  bool get crossSiteAllowed =>
      !exhausted && crossSiteSwitches < maxCrossSiteSwitches;

  /// Record a cross-site switch. Refused (false) when the cap
  /// is reached or either site was already visited this round,
  /// so A→B→A ping-pong is impossible.
  bool claimCrossSiteSwitch({
    required String fromSiteKey,
    required String toSiteKey,
  }) {
    if (!crossSiteAllowed) return false;
    if (toSiteKey.isNotEmpty && visitedSiteKeys.contains(toSiteKey)) {
      return false;
    }
    if (fromSiteKey.isNotEmpty) visitedSiteKeys.add(fromSiteKey);
    if (toSiteKey.isNotEmpty) visitedSiteKeys.add(toSiteKey);
    crossSiteSwitches++;
    return true;
  }

  /// Hard budget gate. Every automatic failure path claims
  /// one attempt; when the budget is spent the session latches
  /// [exhausted] and the caller must stop and show the error.
  bool claimAttempt(int budget) {
    if (exhausted) return false;
    if (++attempts > budget) {
      exhausted = true;
      return false;
    }
    return true;
  }

  void markExhausted() => exhausted = true;

  /// True when nothing has been claimed yet (fresh round).
  bool get isFresh =>
      attempts == 0 &&
      _triedLineKeys.isEmpty &&
      _triedParseKeys.isEmpty &&
      crossSiteSwitches == 0 &&
      !exhausted;
}

/// Attempt budget for one recovery round: enough for every
/// line of every entry the round may touch (initial entry +
/// up to [maxCrossSiteSwitches] cross-site entries), every
/// parses interface once, plus soft-decode/reconnect slack —
/// but hard-capped, so even a pathological source list cannot
/// keep the player switching for more than [96] failures.
int recoveryAttemptBudget({
  required int lineCount,
  required int parseCount,
  int maxCrossSiteSwitches = 3,
}) {
  final lines = lineCount.clamp(1, 40);
  final parses = parseCount.clamp(0, 40);
  final raw = lines * (maxCrossSiteSwitches + 1) + parses + 12;
  return raw.clamp(16, 96);
}

/// Whether sustained playback has earned a fresh recovery
/// round. Both conditions are required: a line that plays one
/// frame (or seeks) and dies must NOT reset the round, or
/// claim-once termination is defeated; a stream that really
/// played for a while and then breaks is a new failure and
/// deserves a new round.
bool recoveryResetEarned({
  required Duration playedFor,
  required Duration positionAdvance,
}) =>
    playedFor >= const Duration(seconds: 45) &&
    positionAdvance >= const Duration(seconds: 30);
