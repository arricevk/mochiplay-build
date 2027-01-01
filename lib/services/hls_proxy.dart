import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'perf_profile.dart';
import 'quality.dart';
import 'startup_trace.dart';

/// Local playback proxy (v0.7 HLS prefetch, v0.8 seek + file Range).
///
/// Why: mpv's ffmpeg HLS demuxer pulls segments serially and often
/// reconnects (TCP+TLS+DNS) per segment, so playback stutters even on
/// a fast line — the bottleneck is per-request latency, not bandwidth.
/// FongMi/ExoPlayer feel smooth because they pipeline segment loads.
///
/// This proxy listens on 127.0.0.1, rewrites the playlist so mpv
/// fetches segments from localhost, and meanwhile prefetches the next
/// segments over shared keep-alive connections (Dart system DNS/TLS)
/// into an in-memory LRU cache. Every upstream request carries the
/// entry's anti-hotlink headers (UA/Referer/Cookie/…) verbatim.
///
/// v0.8 additions:
/// - Prefetch window 10 segments / concurrency 6 (was 6/4).
/// - Master playlists: the first variant's media playlist is fetched
///   and its segments prefetched immediately (v0.7 fetched the variant
///   and discarded it, so master-playlist sources got no prefetch
///   until mpv asked — a real "预取没生效" bug).
/// - Seek: [ProxyPlayback.onSeek] rebuilds the prefetch window at the
///   seek target and aborts in-flight downloads outside the window,
///   instead of letting stale prefetch hog the pipe while mpv waits.
/// - Non-HLS files (mp4/mkv/…): Range requests are streamed through
///   (never fully cached), with the next 8MiB blocks prefetched into
///   the same LRU so sequential reads and small seeks hit memory.
///
/// Failure policy: if preparing a session fails (playlist unreachable,
/// non-HLS, range unsupported, …) the caller falls back to the direct
/// origin URL.
///
/// v0.24 memory/proxy audit fixes: the cache cap is GLOBAL across
/// sessions (was per-session: current + prewarmed next episode held
/// 2×96 MiB of segments mpv was also caching), session count is
/// capped, segment/playlist downloads have byte ceilings, VOD stall
/// timing scales with target duration, live playlist refresh falls
/// back to the cached table, segment 403/404/410 triggers one
/// playlist refresh + retry, prefetch failures no longer retry
/// immediately, and trim severity 2 no longer clears the playing
/// session's cache out from under mpv.
class HlsProxy {
  HlsProxy._();
  static final HlsProxy instance = HlsProxy._();

  /// Standard-tier defaults (kept as constants for reference/tests).
  /// Live budgets come from [PerfProfileService.current]: smooth
  /// （流畅/低端） tier prefetches 5 segments at concurrency 3 into a
  /// 32 MiB cache instead of 10/6/64 MiB (v0.18, cap v0.24).
  static const prefetchAhead = 16;
  static const prefetchConcurrency = 8;

  /// Standard-tier GLOBAL proxy cache cap (all sessions summed).
  static const cacheCapBytes = 64 * 1024 * 1024;

  /// Hard session-count ceiling (v0.24): current + prewarmed next
  /// + one spare. Creating a fourth evicts the oldest session
  /// that is neither current nor most recently touched.
  static const maxSessions = 3;

  /// Playlist download ceiling (v0.24): a real playlist is KiBs;
  /// anything past 4 MiB is a broken/hostile origin, abort it
  /// instead of buffering unbounded text.
  static const playlistCapBytes = 4 * 1024 * 1024;

  /// Block size for file (mp4/mkv) range prefetch (v0.28.22:
  /// 4 -> 8 MiB — 网盘/CDN upstreams throttle per-request, so
  /// bigger Range segments mean fewer RTT-bound restarts and a
  /// steadier sequential read; research/misatv.md 首段 8MB).
  /// Fixed across tiers: block alignment keys the cache, so only
  /// the block *count* shrinks in smooth mode. The global cache
  /// cap still bounds resident bytes.
  static const fileBlockBytes = 8 * 1024 * 1024;

  /// Demand-read window for file sessions (v0.28.22 Range 夹取）:
  /// a miss streams at most this many bytes upstream (two
  /// blocks) instead of mpv's open-ended `bytes=start-` to EOF
  /// on one connection, and the blocks after the window are
  /// prefetched in parallel meanwhile. mpv simply re-requests
  /// the next range, which then hits the prefetched blocks.
  static const fileDemandWindowBytes = 2 * fileBlockBytes;

  /// Manual-redirect hop ceiling (v0.28.22, see [fetch]).
  static const maxRedirectHops = 5;

  /// How long a warmed origin connection counts as warm
  /// (v0.28.22, see [warmConnection]); the pool idle timeout is
  /// 90s, so re-warming inside a minute would be a wasted RTT.
  static const connectionWarmTtl = Duration(seconds: 60);

  /// Standard-tier file blocks prefetched ahead of the read pos.
  static const filePrefetchBlocks = 4;

  PerfProfile get _profile => PerfProfileService.instance.current;

  /// Push a tier change into live sessions: shrink/grow each
  /// session cache cap (evicting LRU overflow immediately), drop
  /// queued prefetch beyond the new window, and retune the shared
  /// HTTP client's per-host connection cap. New sessions read the
  /// profile at creation, so this is only for mid-playback toggles.
  void applyPerfProfile(PerfProfile profile) {
    _client?.maxConnectionsPerHost = profile.maxConnectionsPerHost;
    for (final session in _sessions.values) {
      session.applyPerfProfile(profile);
    }
    _rebalanceCaps();
    _enforceGlobalBudget();
  }

  /// Test-only shrink of the global cache cap so budget eviction
  /// is exercisable without allocating tens of MiB. Null in prod.
  int? debugCacheCapOverrideBytes;

  /// Global cache budget: [PerfProfile.proxyCacheCapBytes] summed
  /// over every session (v0.24).
  int get _globalCacheCapBytes =>
      debugCacheCapOverrideBytes ?? _profile.proxyCacheCapBytes;

  /// Per-session cap for prewarmed / non-current sessions: a
  /// quarter of the global budget (16 MiB standard, 8 MiB smooth)
  /// — enough for instant first frames, not enough to double the
  /// playing session's footprint.
  int get _secondaryCapBytes => _globalCacheCapBytes ~/ 4;

  /// The session playback is (or most recently was) pulling from:
  /// latest demand touch wins; with no demand yet, the most
  /// recently touched session. Protected from session eviction
  /// and from trim severity-2 clearing.
  _Session? get _currentSession {
    _Session? best;
    for (final s in _sessions.values) {
      if (s.closed) continue;
      if (best == null) {
        best = s;
        continue;
      }
      final a = s.lastDemandAt, b = best.lastDemandAt;
      if (a != null && (b == null || a.isAfter(b))) {
        best = s;
      } else if (a == null &&
          b == null &&
          s.lastTouched.isAfter(best.lastTouched)) {
        best = s;
      }
    }
    return best;
  }

  /// Assign per-session caps (v0.24): the current, non-prewarm
  /// session may use the whole global budget; every other session
  /// (prewarmed next episode, previous line/episode) is capped at
  /// a quarter. Shrinking evicts LRU overflow immediately, so
  /// promoting a new episode demotes — and trims — the old one.
  void _rebalanceCaps() {
    final current = _currentSession;
    for (final s in _sessions.values) {
      final cap = identical(s, current) && !s.warmedOnly
          ? _globalCacheCapBytes
          : _secondaryCapBytes;
      if (s.cache.capBytes != cap) s.cache.setCapBytes(cap);
    }
  }

  /// Enforce the global byte budget after a cache put: evict
  /// oldest entries from the least-recently-touched sessions
  /// first, and only touch [keep]'s own oldest entries when no
  /// other session holds anything.
  void _enforceGlobalBudget({_Session? keep}) {
    final cap = _globalCacheCapBytes;
    var total = 0;
    for (final s in _sessions.values) {
      total += s.cache.bytes;
    }
    while (total > cap) {
      final victims =
          _sessions.values
              .where((s) => !identical(s, keep) && s.cache.bytes > 0)
              .toList()
            ..sort((a, b) => a.lastTouched.compareTo(b.lastTouched));
      final victim = victims.isNotEmpty
          ? victims.first
          : (keep != null && keep.cache.bytes > 0 ? keep : null);
      if (victim == null) return;
      final evicted = victim.cache.evictOldest();
      if (evicted <= 0) return;
      total -= evicted;
    }
  }

  /// Enforce [maxSessions] (v0.24): evict oldest sessions that
  /// are neither [protect] (just created/touched) nor current.
  void _enforceSessionLimit({_Session? protect}) {
    while (_sessions.length > maxSessions) {
      final current = _currentSession;
      var candidates = _sessions.values
          .where((s) => !identical(s, protect) && !identical(s, current))
          .toList();
      if (candidates.isEmpty) {
        candidates = _sessions.values
            .where((s) => !identical(s, protect))
            .toList();
      }
      if (candidates.isEmpty) return;
      candidates.sort((a, b) => a.lastTouched.compareTo(b.lastTouched));
      _dropSession(candidates.first);
    }
  }

  /// Snapshot for diagnostics export (v0.24).
  ProxyDiagnostics get diagnostics {
    var bytes = 0, hits = 0, misses = 0;
    final sessions = <ProxySessionDiagnostics>[];
    for (final s in _sessions.values) {
      bytes += s.cache.bytes;
      hits += s.hits;
      misses += s.misses;
      sessions.add(
        ProxySessionDiagnostics(
          id: s.id,
          isLive: s.isLive,
          isFile: s.isFile,
          warmedOnly: s.warmedOnly,
          cachedSegments: s.cache.length,
          cacheBytes: s.cache.bytes,
          cacheCapBytes: s.cache.capBytes,
          hits: s.hits,
          misses: s.misses,
          lastTouchedAgeSeconds: DateTime.now()
              .difference(s.lastTouched)
              .inSeconds,
        ),
      );
    }
    return ProxyDiagnostics(
      sessionCount: _sessions.length,
      maxSessions: maxSessions,
      globalCacheBytes: bytes,
      globalCacheCapBytes: _globalCacheCapBytes,
      hits: hits,
      misses: misses,
      sessions: sessions,
    );
  }

  /// Force-refresh a session's playlist (v0.24 public entry for
  /// the player reopening a reused VOD session whose signed
  /// segment URLs may have expired). True when a fresh playlist
  /// was stored; false keeps serving the cached table.
  Future<bool> forceRefreshPlaylist(String? sessionId) async {
    if (sessionId == null) return false;
    final session = _sessions[sessionId];
    if (session == null || session.closed) return false;
    return session.forceRefreshPlaylist();
  }

  /// onTrimMemory eviction (wired in main). Severity 1 (running
  /// low) trims each cache to half its cap. Severity 2 (running
  /// critical / UI hidden / background) clears non-current
  /// sessions outright but only halves the current session
  /// (v0.24: clearing the playing session's cache mid-playback
  /// was self-inflicted断流 — mpv's next segments all missed and
  /// re-downloaded under memory pressure). Sessions and playlists
  /// survive either way; in-flight downloads are left alone.
  void trimCaches(int level) {
    final severity = trimSeverity(level);
    if (severity == 0) return;
    final current = _currentSession;
    for (final session in _sessions.values) {
      session.trimCache(severity, isCurrent: identical(session, current));
    }
  }

  HttpServer? _server;
  HttpClient? _client;

  /// Random session ids (v0.28.36): the proxy listens on
  /// 127.0.0.1, reachable by any app on the device; sequential
  /// ids (`/s/1/…`) let another app guess the playing session
  /// and pull the stream (with its anti-hotlink headers applied
  /// upstream). 128-bit random ids make sessions unguessable.
  static String newSessionId([Random? random]) {
    final rng = random ?? Random.secure();
    return List.generate(
      16,
      (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  final Map<String, _Session> _sessions = {};

  /// Sessions keyed by origin URL + header fingerprint, so prewarm()
  /// and the player's prepare() share one session.
  final Map<String, _Session> _byKey = {};

  /// In-flight prepare() calls by session key (v0.17): a detail-page
  /// prewarm racing the player's own prepare() for the same stream
  /// shares one session creation instead of building two sessions
  /// (the loser used to leak in [_sessions] until age eviction).
  final Map<String, Future<ProxyPlayback?>> _preparing = {};

  int get port => _server?.port ?? 0;

  DateTime? _lastDemandAt;

  /// True while mpv is actively pulling from the proxy (a local
  /// request in the last 25s). Background work （梳理/测速） throttles
  /// itself on this so it never competes with playback traffic
  /// (v0.20). Prewarm alone does not count: only mpv's own local
  /// requests stamp [_lastDemandAt].
  bool get playbackDemandActive =>
      _lastDemandAt != null &&
      DateTime.now().difference(_lastDemandAt!) < const Duration(seconds: 25);

  /// True when a session other than [self] served mpv demand
  /// recently (v0.28.36 prewarm yield).
  bool _otherSessionDemandActive(_Session self) {
    final now = DateTime.now();
    for (final s in _sessions.values) {
      if (identical(s, self) || s.closed) continue;
      final at = s.lastDemandAt;
      if (at != null && now.difference(at) < const Duration(seconds: 25)) {
        return true;
      }
    }
    return false;
  }

  HttpClient get _http {
    return _client ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      // v0.20: was 30s; pause/seek/episode gaps killed TLS reuse.
      ..idleTimeout = const Duration(seconds: 90)
      ..maxConnectionsPerHost = _profile.maxConnectionsPerHost
      ..autoUncompress = true
      // Match the player's long-standing tls-verify=no tradeoff: many
      // user-added source CDNs have broken certs, and mpv already
      // plays them unverified. Documented in README.
      ..badCertificateCallback = (cert, host, port) => true;
  }

  Future<void> _ensureServer() async {
    if (_server != null) return;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen(_handle, onError: (_) {});
  }

  static bool looksLikeHlsUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null) return false;
    final path = uri.path.toLowerCase();
    return path.endsWith('.m3u8') || path.endsWith('.m3u');
  }

  /// Direct media files that benefit from Range forwarding + block
  /// prefetch. Extensionless URLs stay direct (can't tell what they
  /// are without probing, and mpv handles them fine).
  static bool looksLikeFileUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null) return false;
    final path = uri.path.toLowerCase();
    const exts = [
      '.mp4',
      '.mkv',
      '.webm',
      '.mov',
      '.m4v',
      '.avi',
      '.flv',
      '.mpg',
      '.mpeg',
      '.wmv',
      '.mp3',
      '.m4a',
      '.aac',
      '.flac',
    ];
    return exts.any(path.endsWith);
  }

  static String _key(String url, Map<String, String> headers) =>
      '$url|${headers.entries.map((e) => '${e.key}=${e.value}').join('&')}';

  /// Prepare a proxied HLS playback URL for [originUrl]. Returns null
  /// when the proxy cannot handle it (caller plays the origin).
  /// [prewarm] marks a speculative session (detail-page warm-up):
  /// it gets only the secondary cache cap until real playback
  /// demand promotes it (v0.24). Player calls leave it false.
  Future<ProxyPlayback?> prepare(
    String originUrl, {
    required Map<String, String> headers,
    required bool isLive,
    int? maxHeight,
    bool prewarm = false,
  }) => _prepare(
    originUrl,
    headers: headers,
    isLive: isLive,
    file: false,
    maxHeight: maxHeight,
    prewarm: prewarm,
  );

  /// Prepare a proxied direct-file (mp4/mkv/…) playback URL with
  /// Range streaming + block prefetch. Null = fall back to direct.
  Future<ProxyPlayback?> prepareFile(
    String originUrl, {
    required Map<String, String> headers,
    bool prewarm = false,
  }) => _prepare(
    originUrl,
    headers: headers,
    isLive: false,
    file: true,
    prewarm: prewarm,
  );

  Future<ProxyPlayback?> _prepare(
    String originUrl, {
    required Map<String, String> headers,
    required bool isLive,
    required bool file,
    int? maxHeight,
    bool prewarm = false,
  }) {
    final uri = Uri.tryParse(originUrl.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return Future.value(null);
    }
    final key = '${_key(originUrl, headers)}|q=${maxHeight ?? 'auto'}';
    final inflightKey = '$key|file=$file|live=$isLive';
    final existing = _preparing[inflightKey];
    if (existing != null) {
      if (prewarm) return existing;
      // Real playback joining a prewarm-started creation: promote
      // the session out of the secondary cap once it exists.
      return existing.then((playback) {
        final session = playback == null ? null : _sessions[playback.sessionId];
        if (session != null && !session.closed) {
          session.warmedOnly = false;
          session.touch();
          _rebalanceCaps();
        }
        return playback;
      });
    }
    final future = _prepareInner(
      uri,
      key: key,
      headers: headers,
      isLive: isLive,
      file: file,
      maxHeight: maxHeight,
      prewarm: prewarm,
    );
    _preparing[inflightKey] = future;
    unawaited(
      future.then<void>((_) {}, onError: (_) {}).whenComplete(() {
        if (identical(_preparing[inflightKey], future)) {
          _preparing.remove(inflightKey);
        }
      }),
    );
    return future;
  }

  Future<ProxyPlayback?> _prepareInner(
    Uri uri, {
    required String key,
    required Map<String, String> headers,
    required bool isLive,
    required bool file,
    int? maxHeight,
    bool prewarm = false,
  }) async {
    try {
      await _ensureServer();
      var session = _byKey[key];
      if (session == null || session.closed || session.isFile != file) {
        if (session != null && !session.closed) _dropSession(session);
        session = _Session(
          id: newSessionId(),
          origin: uri,
          headers: headers,
          isLive: isLive,
          isFile: file,
          proxy: this,
          maxHeight: maxHeight,
          warmedOnly: prewarm,
        );
        _sessions[session.id] = session;
        _byKey[key] = session;
        _enforceSessionLimit(protect: session);
        _rebalanceCaps();
        final ok = await session.init();
        if (!ok) {
          _dropSession(session);
          return null;
        }
        _rebalanceCaps();
      } else {
        session.touch();
        if (!prewarm) session.warmedOnly = false;
        _rebalanceCaps();
        // Re-validate / refresh a prewarmed session in background.
        // VOD reuse after a long gap also force-refreshes: signed
        // segment URLs expire while the session sits cached, and
        // the player reopening it should not eat a 403 first
        // (v0.24; failure keeps the cached table).
        unawaited(session.refreshPlaylistIfStale());
        if (!prewarm && !isLive && !file && session.playlistAgeMinutes >= 10) {
          unawaited(session.forceRefreshPlaylist());
        }
      }
      final ready = session;
      final ext = uri.path.contains('.')
          ? uri.path.substring(uri.path.lastIndexOf('.'))
          : '';
      return ProxyPlayback(
        url: file
            ? 'http://127.0.0.1:$port/s/${ready.id}/file$ext'
            : 'http://127.0.0.1:$port/s/${ready.id}/index.m3u8',
        sessionId: ready.id,
        stats: () => ready.stats,
        onSeek: (position, duration) => ready.onSeek(position, duration),
        onForceRefresh: ready.forceRefreshPlaylist,
        variants: ready.variants,
        selectedVariant: ready.selectedVariant,
        isMaster: ready.isMaster,
      );
    } catch (_) {
      return null;
    }
  }

  /// Hosts already DNS-warmed, with when (v0.17): entries expire
  /// after [dnsWarmTtl] so a long-lived app re-warms instead of
  /// trusting a stale resolver cache forever.
  final Map<String, DateTime> _dnsWarmedAt = {};

  static const dnsWarmTtl = Duration(minutes: 5);

  /// Pre-resolve a host so the first segment fetch doesn't pay DNS
  /// latency on the critical path. Best-effort, deduped per host
  /// within [dnsWarmTtl]; a failed lookup is forgotten so the next
  /// call retries.
  void warmDns(String host) {
    if (host.isEmpty) return;
    final now = DateTime.now();
    final warmedAt = _dnsWarmedAt[host];
    if (warmedAt != null && now.difference(warmedAt) < dnsWarmTtl) return;
    _dnsWarmedAt[host] = now;
    if (_dnsWarmedAt.length > 128) {
      _dnsWarmedAt.removeWhere((_, at) => now.difference(at) >= dnsWarmTtl);
    }
    unawaited(
      InternetAddress.lookup(host).then(
        (_) {},
        onError: (_) {
          _dnsWarmedAt.remove(host);
        },
      ),
    );
  }

  /// [warmDns] for the host of [url] (no-op for non-HTTP URLs).
  void warmDnsForUrl(String url) =>
      warmDns(Uri.tryParse(url.trim())?.host ?? '');

  /// [warmDnsForUrl] for several URLs at once (detail-page prewarm:
  /// play page + parses interfaces + stream hosts).
  void warmDnsForUrls(Iterable<String> urls) {
    for (final url in urls) {
      warmDnsForUrl(url);
    }
  }

  /// True when a live (or in-flight) session already exists for
  /// [originUrl] with these [headers]/[maxHeight] — i.e. prewarm
  /// already did the playlist fetch + segment prefetch and the
  /// player's prepare() will reuse it.
  bool isWarmed(
    String originUrl, {
    required Map<String, String> headers,
    int? maxHeight,
  }) {
    final key = '${_key(originUrl, headers)}|q=${maxHeight ?? 'auto'}';
    final session = _byKey[key];
    if (session != null && !session.closed) return true;
    return _preparing.keys.any((k) => k.startsWith('$key|'));
  }

  /// Origins already connection-warmed, with when (v0.28.22).
  final Map<String, DateTime> _connectionWarmedAt = {};
  final Set<String> _connectionWarming = {};

  /// Pre-build a pooled connection (DNS + TCP + TLS) to [url]'s
  /// origin before playback needs it (v0.28.22 起播预热）: one
  /// HEAD through the shared proxy client (redirects followed
  /// manually so the final CDN host is warmed too), response
  /// drained so the socket returns to the pool for the first
  /// playlist/segment/file fetch. HEAD, not a Range GET: it
  /// cannot burn a one-time signed URL or pull media bytes,
  /// and even a 403/405 answer proves the connection is built.
  /// Deduped per origin within [connectionWarmTtl] and while
  /// in flight.
  ///
  /// Loopback is skipped: no DNS/TLS to warm, and a 127.0.0.1
  /// stream is a spider Go-service session that must not be
  /// probed in parallel (v0.28.6). Returns true when a warm-up
  /// was kicked off or the origin is already warm.
  bool warmConnection(String url, {Map<String, String> headers = const {}}) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.host == '127.0.0.1' ||
        uri.host == 'localhost' ||
        uri.host == '::1') {
      return false;
    }
    warmDns(uri.host);
    final originKey =
        '${uri.scheme}://${uri.host}:${uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80)}';
    final now = DateTime.now();
    final warmedAt = _connectionWarmedAt[originKey];
    if (warmedAt != null && now.difference(warmedAt) < connectionWarmTtl) {
      return true;
    }
    if (!_connectionWarming.add(originKey)) return true;
    if (_connectionWarmedAt.length > 128) {
      _connectionWarmedAt.removeWhere(
        (_, at) => now.difference(at) >= connectionWarmTtl,
      );
    }
    unawaited(() async {
      HttpClientRequest? request;
      try {
        var current = uri;
        var hopHeaders = headers;
        for (var hop = 0; ; hop++) {
          request = await _http
              .headUrl(current)
              .timeout(const Duration(seconds: 5));
          request.followRedirects = false;
          hopHeaders.forEach(request.headers.set);
          final response = await request.close().timeout(
            const Duration(seconds: 5),
          );
          final target = proxyRedirectTarget(
            statusCode: response.statusCode,
            location: response.headers.value(HttpHeaders.locationHeader),
            current: current,
            hop: hop,
          );
          await _drainBounded(response, () => request);
          if (target == null) break;
          hopHeaders = redirectHeaders(hopHeaders, from: current, to: target);
          current = target;
          // The redirect target origin is warm too.
          _connectionWarmedAt['${target.scheme}://${target.host}:${target.hasPort ? target.port : (target.scheme == 'https' ? 443 : 80)}'] =
              DateTime.now();
        }
        _connectionWarmedAt[originKey] = DateTime.now();
      } catch (_) {
        try {
          request?.abort();
        } catch (_) {}
        _connectionWarmedAt.remove(originKey);
      } finally {
        _connectionWarming.remove(originKey);
      }
    }());
    return true;
  }

  /// Fire-and-forget warm-up: create the session, fetch the playlist
  /// and prefetch the first segments so tapping play starts
  /// instantly. Safe to call repeatedly / concurrently with
  /// prepare() for the same stream — session creation is deduped
  /// (see [_preparing]) and an existing session is reused.
  /// Returns true when the URL shape is proxyable (HLS/file) and a
  /// warm-up was kicked off or already existed; false means only
  /// DNS was warmed and playback will go direct.
  bool prewarm(
    String originUrl, {
    required Map<String, String> headers,
    required bool isLive,
    int? maxHeight,
  }) {
    warmDnsForUrl(originUrl);
    if (looksLikeHlsUrl(originUrl)) {
      unawaited(
        prepare(
          originUrl,
          headers: headers,
          isLive: isLive,
          maxHeight: maxHeight,
          prewarm: true,
        ),
      );
      return true;
    }
    if (looksLikeFileUrl(originUrl)) {
      unawaited(prepareFile(originUrl, headers: headers, prewarm: true));
      return true;
    }
    // Not proxyable (extensionless / proxy will fall back to
    // direct): still pre-build the connection so起播 does not
    // pay DNS+TCP+TLS on the critical path (v0.28.22). The
    // playlist/file paths above establish pooled connections
    // through their own fetches, so they need no extra probe
    // (which could also burn a one-time signed URL).
    warmConnection(originUrl, headers: headers);
    return false;
  }

  /// Release a session (episode/line switch, leaving the player).
  /// Prewarmed next-episode sessions survive until evicted by age.
  void release(String? sessionId) {
    if (sessionId == null) return;
    final session = _sessions[sessionId];
    if (session != null) _dropSession(session);
  }

  void _dropSession(_Session session) {
    session.dispose();
    _sessions.remove(session.id);
    _byKey.removeWhere((_, v) => identical(v, session));
  }

  void _evictStale() {
    final now = DateTime.now();
    for (final s in _sessions.values.toList()) {
      if (now.difference(s.lastTouched) > const Duration(minutes: 10)) {
        _dropSession(s);
      }
    }
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      _evictStale();
      final seg = request.uri.pathSegments;
      // /s/<id>/index.m3u8 | /s/<id>/file.<ext> | /s/<id>/r?u=<origin>
      if (seg.length != 3 || seg[0] != 's') {
        await _notFound(request);
        return;
      }
      final session = _sessions[seg[1]];
      if (session == null || session.closed) {
        await _notFound(request);
        return;
      }
      session.touch(demand: true);
      session.warmedOnly = false;
      _lastDemandAt = DateTime.now();
      _rebalanceCaps();
      if (seg[2] == 'index.m3u8') {
        await session.servePlaylist(request, session.origin);
      } else if (seg[2].startsWith('file')) {
        await session.serveFile(request);
      } else if (seg[2] == 'r') {
        final u = request.uri.queryParameters['u'];
        final origin = u == null ? null : Uri.tryParse(u);
        if (origin == null) {
          await _notFound(request);
          return;
        }
        await session.serveResource(request, origin);
      } else {
        await _notFound(request);
      }
    } catch (_) {
      try {
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<void> _notFound(HttpRequest request) async {
    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
  }

  /// Upstream GET with the session headers, following redirects
  /// MANUALLY (v0.28.22) and returning the final response +
  /// effective URL.
  ///
  /// dart:io's automatic redirect handling drops custom headers
  /// on cross-host hops — exactly the anti-hotlink UA/Referer
  /// (and the Range) these CDNs check, so a 302 to the real CDN
  /// host answered 403 or a full 200 body. Each hop here
  /// re-applies the session headers + Range verbatim (see
  /// [redirectHeaders] for the one exception: Cookie /
  /// Authorization do not cross hosts). [onRequest] exposes
  /// each hop's request so callers can abort it (seek /
  /// session teardown cancelling stale downloads).
  Future<(HttpClientResponse, Uri)> fetch(
    Uri uri,
    Map<String, String> headers, {
    String? range,
    void Function(HttpClientRequest)? onRequest,
    bool acceptGzip = false,
  }) async {
    var current = uri;
    var hopHeaders = headers;
    for (var hop = 0; ; hop++) {
      final request = await _http.getUrl(current);
      onRequest?.call(request);
      request.followRedirects = false;
      hopHeaders.forEach(request.headers.set);
      // v0.20: gzip only for playlists (text). Segments/blocks are
      // already-compressed media; advertising gzip there only risks
      // a CDN gzipping them and burning low-end CPU on decompress.
      if (acceptGzip) {
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'gzip');
      }
      if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
      final response = await request.close();
      final target = proxyRedirectTarget(
        statusCode: response.statusCode,
        location: response.headers.value(HttpHeaders.locationHeader),
        current: current,
        hop: hop,
      );
      if (target == null) return (response, current);
      // Drain the (tiny) redirect body so its connection returns
      // to the pool for the next hop; bounded + abort on excess.
      // A drain error means the caller aborted this request
      // (seek/teardown) or the socket died: do not resurrect
      // the download by continuing to the next hop.
      if (!await _drainBounded(response, () => request)) {
        throw const HttpException('redirect drain aborted');
      }
      hopHeaders = redirectHeaders(hopHeaders, from: current, to: target);
      current = target;
    }
  }
}

/// Drain a response body up to [maxBytes] so its connection can
/// be reused; past the cap (or on [timeout]) abort the request
/// instead of buffering. Used for redirect bodies and the
/// connection-warm probe (v0.28.22). Returns false only when
/// the stream errored (external abort / dead socket) — cap and
/// timeout aborts are ours and return true.
Future<bool> _drainBounded(
  HttpClientResponse response,
  HttpClientRequest? Function() requestOf, {
  int maxBytes = 64 * 1024,
  Duration timeout = const Duration(seconds: 3),
}) async {
  var received = 0;
  try {
    await for (final chunk in response.timeout(timeout)) {
      received += chunk.length;
      if (received > maxBytes) {
        try {
          requestOf()?.abort();
        } catch (_) {}
        return true;
      }
    }
    return true;
  } on TimeoutException {
    try {
      requestOf()?.abort();
    } catch (_) {}
    return true;
  } catch (_) {
    try {
      requestOf()?.abort();
    } catch (_) {}
    return false;
  }
}

/// Next hop for a manual redirect (v0.28.22), or null when
/// [statusCode] is not a redirect, [location] is missing /
/// unusable, or the hop ceiling is reached (the 3xx response
/// itself is then returned and the caller fails it as non-2xx).
/// Relative locations resolve against [current]; only http(s)
/// targets are followed.
Uri? proxyRedirectTarget({
  required int statusCode,
  required String? location,
  required Uri current,
  required int hop,
  int maxHops = HlsProxy.maxRedirectHops,
}) {
  if (hop >= maxHops) return null;
  if (statusCode != HttpStatus.movedPermanently &&
      statusCode != HttpStatus.found &&
      statusCode != HttpStatus.seeOther &&
      statusCode != HttpStatus.temporaryRedirect &&
      statusCode != HttpStatus.permanentRedirect) {
    return null;
  }
  if (location == null || location.trim().isEmpty) return null;
  final target = current.resolve(location.trim());
  if (target.scheme != 'http' && target.scheme != 'https') return null;
  if (target.host.isEmpty) return null;
  return target;
}

/// Headers carried across one redirect hop (v0.28.22): verbatim
/// same-host; cross-host everything is kept — UA/Referer and
/// custom anti-hotlink headers are the point of manual
/// redirects — except Cookie / Authorization, which must not
/// leak to a different host chosen by the origin.
Map<String, String> redirectHeaders(
  Map<String, String> headers, {
  required Uri from,
  required Uri to,
}) {
  if (from.host.toLowerCase() == to.host.toLowerCase()) return headers;
  return {
    for (final e in headers.entries)
      if (e.key.toLowerCase() != 'cookie' &&
          e.key.toLowerCase() != 'authorization')
        e.key: e.value,
  };
}

/// Clamp a file demand read to the sequential window
/// (v0.28.22 Range 夹取， see [HlsProxy.fileDemandWindowBytes]):
/// returns the inclusive upstream end for a read starting at
/// [start] whose caller asked through [end] of a [total]-byte
/// file. Short reads (probes, tail, small seeks) pass through.
int clampFileDemandEnd({
  required int start,
  required int end,
  required int total,
  int windowBytes = HlsProxy.fileDemandWindowBytes,
}) {
  final capped = start + windowBytes - 1;
  final wanted = end < total - 1 ? end : total - 1;
  return wanted < capped ? wanted : capped;
}

class ProxyPlayback {
  const ProxyPlayback({
    required this.url,
    required this.sessionId,
    required this.stats,
    required this.onSeek,
    this.onForceRefresh,
    this.variants = const [],
    this.selectedVariant,
    this.isMaster = false,
  });
  final String url;
  final String sessionId;
  final ProxyStats Function() stats;

  /// Master-playlist tiers (v0.16 clarity), empty for media
  /// playlists / files. [selectedVariant] is the tier the cap
  /// picked (null in auto, where mpv adapts).
  final List<HlsVariantInfo> variants;
  final HlsVariantInfo? selectedVariant;
  final bool isMaster;

  bool get singleBitrate => !isMaster || variants.length <= 1;

  /// Tell the proxy the playhead jumped: rebuild the prefetch window
  /// at [position] and cancel downloads outside it. [duration] (when
  /// known) lets file sessions estimate the byte offset.
  final void Function(Duration position, Duration? duration) onSeek;

  /// Force-refresh the session playlist (v0.24). The player calls
  /// [forceRefresh] when reopening/retrying a reused VOD session
  /// whose signed segment URLs may have expired; a failed refresh
  /// keeps serving the cached playlist.
  final Future<bool> Function()? onForceRefresh;

  Future<bool> forceRefresh() => onForceRefresh?.call() ?? Future.value(false);
}

/// Per-session slice of [ProxyDiagnostics] (v0.24, for export).
class ProxySessionDiagnostics {
  const ProxySessionDiagnostics({
    required this.id,
    required this.isLive,
    required this.isFile,
    required this.warmedOnly,
    required this.cachedSegments,
    required this.cacheBytes,
    required this.cacheCapBytes,
    required this.hits,
    required this.misses,
    required this.lastTouchedAgeSeconds,
  });
  final String id;
  final bool isLive;
  final bool isFile;
  final bool warmedOnly;
  final int cachedSegments;
  final int cacheBytes;
  final int cacheCapBytes;
  final int hits;
  final int misses;
  final int lastTouchedAgeSeconds;

  Map<String, Object?> toMap() => {
    'id': id,
    'isLive': isLive,
    'isFile': isFile,
    'warmedOnly': warmedOnly,
    'cachedSegments': cachedSegments,
    'cacheBytes': cacheBytes,
    'cacheCapBytes': cacheCapBytes,
    'hits': hits,
    'misses': misses,
    'lastTouchedAgeSeconds': lastTouchedAgeSeconds,
  };
}

/// Whole-proxy snapshot (v0.24): session count vs ceiling, global
/// cache bytes vs budget, aggregate hit rate. Export via [toMap]
/// or [summary].
class ProxyDiagnostics {
  const ProxyDiagnostics({
    required this.sessionCount,
    required this.maxSessions,
    required this.globalCacheBytes,
    required this.globalCacheCapBytes,
    required this.hits,
    required this.misses,
    required this.sessions,
  });
  final int sessionCount;
  final int maxSessions;
  final int globalCacheBytes;
  final int globalCacheCapBytes;
  final int hits;
  final int misses;
  final List<ProxySessionDiagnostics> sessions;

  double get hitRate => (hits + misses) == 0 ? 0 : hits / (hits + misses);

  Map<String, Object?> toMap() => {
    'sessionCount': sessionCount,
    'maxSessions': maxSessions,
    'globalCacheBytes': globalCacheBytes,
    'globalCacheCapBytes': globalCacheCapBytes,
    'hits': hits,
    'misses': misses,
    'hitRate': hitRate,
    'sessions': [for (final s in sessions) s.toMap()],
  };

  String get summary =>
      'proxy sessions $sessionCount/$maxSessions, cache '
      '${(globalCacheBytes / 1048576).toStringAsFixed(1)}/'
      '${(globalCacheCapBytes / 1048576).toStringAsFixed(0)} MiB, '
      'hitRate ${(hitRate * 100).toStringAsFixed(0)}% '
      '($hits hits / $misses misses)';
}

class ProxyStats {
  const ProxyStats({
    required this.hits,
    required this.misses,
    required this.cachedSegments,
    required this.cachedBytes,
    required this.speedBps,
    required this.firstSegmentMs,
  });
  final int hits;
  final int misses;
  final int cachedSegments;
  final int cachedBytes;

  /// EMA of upstream download speed, bytes/sec.
  final double speedBps;

  /// Time to fetch the first segment/block of the session (-1 = none).
  final int firstSegmentMs;

  double get hitRate => (hits + misses) == 0 ? 0 : hits / (hits + misses);
}

/// Byte-capped LRU cache for segment/block bodies. The cap is
/// mutable so a perf-tier change or trim event can shrink a live
/// session's cache in place (v0.18).
class SegmentCache {
  SegmentCache(this.capBytes);
  int capBytes;
  final LinkedHashMap<String, Uint8List> _map = LinkedHashMap();
  int _bytes = 0;

  int get length => _map.length;
  int get bytes => _bytes;

  Uint8List? get(String key) {
    final v = _map.remove(key);
    if (v == null) return null;
    _map[key] = v; // move to most-recent
    return v;
  }

  bool contains(String key) => _map.containsKey(key);

  /// Resident size of [key] without the LRU touch [get] does
  /// (prefetch byte-budget accounting must not reorder eviction).
  int sizeOf(String key) => _map[key]?.length ?? 0;

  /// Keys currently cached (for file-block containment checks).
  Iterable<String> get keys => _map.keys;

  void put(String key, Uint8List value) {
    if (value.length > capBytes) return;
    final old = _map.remove(key);
    if (old != null) _bytes -= old.length;
    _map[key] = value;
    _bytes += value.length;
    while (_bytes > capBytes && _map.isNotEmpty) {
      final first = _map.keys.first;
      _bytes -= _map.remove(first)!.length;
    }
  }

  void clear() {
    _map.clear();
    _bytes = 0;
  }

  /// Evict least-recently-used entries until at most [targetBytes]
  /// remain (trim events / cap shrink).
  void trimToBytes(int targetBytes) {
    while (_bytes > targetBytes && _map.isNotEmpty) {
      final first = _map.keys.first;
      _bytes -= _map.remove(first)!.length;
    }
  }

  /// Change the cap, evicting overflow immediately.
  void setCapBytes(int newCapBytes) {
    capBytes = newCapBytes;
    trimToBytes(newCapBytes);
  }

  /// Evict the least-recently-used entry; returns its size (0 when
  /// empty). Global-budget enforcement walks sessions with this.
  int evictOldest() {
    if (_map.isEmpty) return 0;
    final removed = _map.remove(_map.keys.first)!;
    _bytes -= removed.length;
    return removed.length;
  }
}

/// Rewrite every URI in an HLS playlist (segment lines + URI="…"
/// attributes of EXT-X-KEY / EXT-X-MAP / EXT-X-MEDIA / variants)
/// through [proxyUri], resolving relatives against [base].
String rewriteHlsPlaylist(
  String content,
  Uri base,
  String Function(Uri absolute) proxyUri,
) {
  final out = StringBuffer();
  for (final rawLine in content.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty) {
      out.writeln(rawLine);
    } else if (line.startsWith('#')) {
      out.writeln(
        line.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (m) {
          final abs = base.resolve(m.group(1)!);
          return 'URI="${proxyUri(abs)}"';
        }),
      );
    } else {
      out.writeln(proxyUri(base.resolve(line)));
    }
  }
  return out.toString();
}

/// Ordered media segment URIs of a media playlist (non-# lines that
/// are not variant playlists), resolved against [base].
List<Uri> hlsSegmentUris(String content, Uri base) {
  final isMaster = content.contains('#EXT-X-STREAM-INF');
  if (isMaster) return const [];
  return [
    for (final rawLine in content.split(RegExp(r'\r?\n')))
      if (rawLine.trim().isNotEmpty && !rawLine.trim().startsWith('#'))
        base.resolve(rawLine.trim()),
  ];
}

/// EXTINF durations aligned with [hlsSegmentUris] order. Segments
/// without a preceding EXTINF get [fallback] seconds.
List<double> hlsSegmentDurations(String content, {double fallback = 6}) {
  if (content.contains('#EXT-X-STREAM-INF')) return const [];
  final durations = <double>[];
  double? pending;
  for (final rawLine in content.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.startsWith('#EXTINF:')) {
      pending = double.tryParse(
        line.substring('#EXTINF:'.length).split(',').first.trim(),
      );
    } else if (line.isNotEmpty && !line.startsWith('#')) {
      durations.add(pending ?? fallback);
      pending = null;
    }
  }
  return durations;
}

/// Index of the segment containing [positionSeconds], estimated from
/// EXTINF [durations]. Falls back to [targetDuration] spacing when
/// durations are missing. Clamped to [0, segmentCount-1].
int hlsSeekWindowIndex({
  required List<double> durations,
  required int segmentCount,
  required double positionSeconds,
  double targetDuration = 6,
}) {
  if (segmentCount <= 0) return 0;
  if (positionSeconds <= 0) return 0;
  if (durations.isEmpty) {
    final step = targetDuration > 0 ? targetDuration : 6;
    return (positionSeconds / step).floor().clamp(0, segmentCount - 1);
  }
  var acc = 0.0;
  for (var i = 0; i < durations.length && i < segmentCount; i++) {
    final d = durations[i] > 0 ? durations[i] : targetDuration;
    if (positionSeconds < acc + d) return i;
    acc += d;
  }
  return segmentCount - 1;
}

/// Parse an HTTP Range header against a known [total] length.
/// Returns inclusive (start, end), or null when absent/invalid.
({int start, int end})? parseHttpRange(String? header, int total) {
  if (header == null || total <= 0) return null;
  final m = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(header.trim());
  if (m == null) return null;
  final startText = m.group(1) ?? '';
  final endText = m.group(2) ?? '';
  if (startText.isEmpty && endText.isEmpty) return null;
  if (startText.isEmpty) {
    // Suffix range: last N bytes.
    final suffix = int.tryParse(endText);
    if (suffix == null || suffix <= 0) return null;
    return (start: (total - suffix).clamp(0, total - 1), end: total - 1);
  }
  final start = int.tryParse(startText);
  if (start == null || start < 0 || start >= total) return null;
  final end = endText.isEmpty
      ? total - 1
      : (int.tryParse(endText) ?? total - 1).clamp(start, total - 1);
  return (start: start, end: end);
}

bool isHlsPlaylist(String content) => content.trimLeft().startsWith('#EXTM3U');

double _targetDuration(String content) {
  final m = RegExp(r'#EXT-X-TARGETDURATION:([\d.]+)').firstMatch(content);
  return double.tryParse(m?.group(1) ?? '') ?? 6;
}

/// Aggregate-bandwidth sample from one finished download (v0.20).
///
/// The old estimator fed a single connection's bytes/sec into the
/// adaptive window as if it were the whole pipe. With 6 parallel
/// prefetches each connection only sees ~1/6 of the pipe, so a
/// healthy 3 MiB/s line measured <512 KiB/s per segment and the
/// window wrongly downshifted — exactly the "网速够但调用慢" feel.
/// Multiplying by the downloads in flight during the sample
/// estimates aggregate throughput (capped, so a per-connection
/// server limit cannot inflate it without bound).
///
/// Returns null for samples too small/short to mean anything
/// (RTT-dominated: DNS+TLS+TTFB, not bandwidth).
double? aggregateBpsSample({
  required int bytes,
  required int elapsedMs,
  required int concurrentDownloads,
}) {
  if (bytes < 65536 || elapsedMs < 120) return null;
  final perConnection = bytes * 1000 / elapsedMs;
  final factor = concurrentDownloads.clamp(1, 6);
  return perConnection * factor;
}

/// Whether a failed segment download is worth one immediate retry
/// on a fresh connection (v0.20). Stall/timeout/socket/5xx/429:
/// yes — a wedged connection or CDN edge is common and the retry
/// usually lands on a healthy one. 4xx (gone/forbidden) and
/// aborts we issued ourselves (seek/teardown): no.
///
/// v0.24: prefetch failures never retry immediately — nobody is
/// waiting on them, and the instant retry only stole pipe from
/// the demand segment; if mpv reaches that segment, the demand
/// path fetches it (with its one retry). Oversized segments
/// (past the byte ceiling) never retry either: re-downloading
/// the same too-big body cannot succeed.
bool shouldRetrySegment({
  required int attempt,
  int? statusCode,
  bool abortedByUs = false,
  bool isPrefetch = false,
  bool oversized = false,
}) {
  if (attempt >= 1 || abortedByUs || isPrefetch || oversized) return false;
  if (statusCode == null) return true; // stall / timeout / socket
  return statusCode == 429 || statusCode >= 500;
}

/// Single-segment download ceiling (v0.24): 32 MiB standard,
/// 16 MiB smooth. A segment past this is a mislabelled whole
/// file / hostile origin; buffering it unbounded was an OOM path
/// (the cache cap only applied *after* the body was in RAM).
int segmentDownloadCapBytes({required bool isSmooth}) =>
    (isSmooth ? 16 : 32) * 1024 * 1024;

/// Prefetch queue order after scheduling [window] (v0.20): the
/// window the playhead needs next goes to the FRONT in play
/// order; older queued segments (further ahead / live tail from
/// a previous refresh) keep their relative order behind it.
/// The old append-only queue let stale far-ahead segments occupy
/// download slots ahead of the segment mpv was about to need.
///
/// [dropStale] (v0.21, live rolling window): queued segments that
/// are no longer in [window] have rolled out of the live playlist
/// (or fallen behind the tail window) — drop them instead of
/// retaining them behind the window. Retained, they eventually
/// run and burn download slots/connections on expired segments
/// (404s, retries) competing with the live edge, and the queue
/// grows on every playlist refresh. Dropping only loses the
/// prefetch: if mpv still asks for one, the demand path fetches
/// it directly. VOD keeps retention (far-ahead segments stay
/// valid and useful after a seek back).
List<Uri> reorderPrefetchQueue(
  List<Uri> queue,
  List<Uri> window, {
  bool dropStale = false,
}) {
  final windowKeys = window.map((u) => u.toString()).toSet();
  final seen = <String>{};
  return [
    for (final u in window)
      if (seen.add(u.toString())) u,
    if (!dropStale)
      for (final u in queue)
        if (!windowKeys.contains(u.toString()) && seen.add(u.toString())) u,
  ];
}

/// Segment download timing budget (v0.21 live, v0.24 VOD scaling).
///
/// VOD: headers 12s; stall = 1.5x target duration clamped to
/// 10–20s; total cap = 3x target clamped to 45–180s. The old
/// fixed 6s stall / 45s total (v0.20) false-killed long-segment
/// VOD (10–30s target durations are common on 4K sources): a
/// healthy but slow-dripping 20s segment legitimately gaps >6s
/// between chunks, and the abort+retry loop burned the pipe.
/// Scaling keeps wedge detection proportional to segment size.
///
/// Live must NOT use VOD numbers — that was the v0.20 "直播
/// 不能看" regression (v0.19 awaited the body indefinitely and
/// live worked): a live-edge segment is source-paced. CDNs
/// commonly hold the response until the segment is produced, or
/// drip it chunk-by-chunk as it is encoded, so inter-chunk gaps
/// of a whole target duration (or more) are normal, not a wedge.
/// The 6s stall abort killed such segments, the immediate retry
/// hit the same drip and was killed again, and mpv got a 502 for
/// a segment that would have completed fine. By then it had also
/// rolled out of the playlist, so playback never recovered.
///
/// Live therefore gets: headers 20s (the pre-v0.20 value; edge
/// requests may wait for the segment to exist), stall =
/// 3x target duration clamped to 15–30s (still catches a truly
/// wedged connection, just on live timescales), total cap 120s
/// (a realtime-dripped segment takes ~its own duration; the cap
/// only guards against an endless drip holding a slot forever).
({Duration headerTimeout, Duration stallTimeout, Duration totalCap})
segmentTiming({required bool isLive, double targetDurationSeconds = 6}) {
  final safeTarget = targetDurationSeconds.isFinite && targetDurationSeconds > 0
      ? targetDurationSeconds
      : 6.0;
  if (!isLive) {
    final stallSeconds = (safeTarget * 1.5).clamp(10.0, 20.0).toDouble();
    final totalSeconds = (safeTarget * 3).clamp(45.0, 180.0).toDouble();
    return (
      headerTimeout: const Duration(seconds: 12),
      stallTimeout: Duration(milliseconds: (stallSeconds * 1000).round()),
      totalCap: Duration(milliseconds: (totalSeconds * 1000).round()),
    );
  }
  final stallSeconds = (safeTarget * 3).clamp(15.0, 30.0).toDouble();
  return (
    headerTimeout: const Duration(seconds: 20),
    stallTimeout: Duration(milliseconds: (stallSeconds * 1000).round()),
    totalCap: const Duration(seconds: 120),
  );
}

/// How many prefetches may be running at once (v0.20 demand
/// yielding, v0.21 live exemption).
///
/// VOD: while mpv is blocked on a demand miss, cap running
/// prefetches at 2 so the waited-on segment gets the pipe first.
///
/// Live: no cap. A live demand segment drips at source pace for
/// seconds, so "demand in flight" is the steady state, not an
/// exception — capping prefetch starts at 2 for its whole
/// duration starves exactly the next-segments prefetch that
/// keeps live smooth. Live segments are small and source-paced,
/// and the demand segment usually joins an in-flight prefetch
/// (deduped) rather than competing with it.
int prefetchStartLimit({
  required int concurrency,
  required int demandInFlight,
  required bool isLive,
}) {
  if (isLive || demandInFlight <= 0) return concurrency;
  // v0.28.21: cap 2 starved WiFi throughput; reserve 2 slots for
  // demand, keep the rest of the pipe busy.
  final yielded = concurrency - 2;
  return yielded < 2 ? 2 : yielded;
}

/// Startup ramp (v0.28.61 cap 2, v0.28.62 cap 1): before mpv has
/// been served its first segment, only that segment downloads.
/// prepare() used to fire the full window at concurrency 8-12 the
/// moment playback was tapped: the first segment (the one the
/// first frame waits on) shared the pipe with later segments, so
/// the speed graph burst then sagged and the picture arrived
/// late. Even cap 2 left the second segment taking ~half the
/// pipe from the first (2027-01-01 diagnosis). Before demand
/// arrives (prepare phase) one prefetch — the first segment —
/// may run; while mpv is blocked on that first demand, no new
/// prefetch starts at all (the demand download itself, or the
/// prefetch it joined, owns the pipe). Full concurrency resumes
/// after the first segment is served.
int startupPrefetchLimit({
  required int limit,
  required int demandServed,
  int demandInFlight = 0,
  bool firstByteSeen = false,
  bool demandJoinedPrefetch = false,
}) {
  if (demandServed > 0) return limit;
  // 2-in-flight pipeline (v0.28.63, frontier report): once the
  // first segment's first byte has landed (tee started, pipe
  // proven), pre-issue exactly one more segment so its TTFB /
  // slow-start overlaps the first segment's tail instead of
  // opening an idle gap at the segment boundary — the dip
  // before the picture stabilizes. Before first byte the
  // first segment still owns the pipe alone (v0.28.62), so
  // first frame is not delayed. Cap counts prefetch-started
  // downloads: a demand that joined the first prefetch may
  // start one extra (cap 2); a demand downloading on its own
  // may start one prefetch beside it (cap 1). Total in flight
  // is 2 either way.
  if (firstByteSeen) {
    final cap = demandJoinedPrefetch ? 2 : 1;
    return limit < cap ? limit : cap;
  }
  if (demandInFlight > 0) return 0;
  return limit < 1 ? limit : 1;
}

/// Byte-bounded prefetch window （网络/内存复查）: the count window
/// (16, adaptive to 24) assumed small segments. With large
/// segments the window's bytes exceed the cache cap — e.g.
/// 8 MiB segments x window 16 = 128 MiB into a 96 MiB cache —
/// so each new prefetch put LRU-evicts the *earliest* unplayed
/// segment (the one mpv needs next; just-played segments were
/// touched to MRU by the hit). mpv then misses, demand
/// re-downloads it, the window re-queues the next evicted one,
/// and the proxy thrashes: extra downloads + demand stalls on
/// exactly the high-bitrate sources that can least afford them.
///
/// Bound the window so its estimated bytes fit 3/4 of the
/// session cache cap (the remaining quarter holds just-played
/// segments for seek-back + the demand segment). Typical
/// 1-3 MiB segments: (96x3/4)/3 = 24, i.e. unchanged. 4 MiB:
/// fast-pipe window 24 -> 18. 8 MiB: 16 -> 9. Smooth (32 MiB
/// cap): 4 MiB segments 8 -> 6, 8 MiB -> 3. Concurrency is
/// untouched — this only stops downloading segments that
/// cannot stay resident until played. Unknown segment size
/// (nothing downloaded yet) keeps the count window.
int byteBoundedPrefetchWindow({
  required int window,
  required int cacheCapBytes,
  required int estSegmentBytes,
}) {
  if (estSegmentBytes <= 0 || cacheCapBytes <= 0) return window;
  final fits = (cacheCapBytes * 3 ~/ 4) ~/ estSegmentBytes;
  if (fits >= window) return window;
  return fits < 3 ? 3 : fits;
}

/// Whether one more prefetch may start without its estimated
/// bytes pushing the ahead-of-playhead resident set past the
/// cache cap (companion to [byteBoundedPrefetchWindow]: the
/// queue may still hold far segments queued before the segment
/// size was known, or retained behind a seek window).
/// [aheadBytes] counts only cached segments after the playhead
/// — just-played segments behind it are LRU fodder and must not
/// block prefetch (counting total cache bytes deadlocks into
/// demand-serial playback once the cache is full). One segment
/// of headroom is reserved for the demand download mpv may be
/// blocked on. Blocked prefetches are not dropped: the pump
/// re-runs on every serve/completion, and the gate opens as
/// the playhead consumes ahead segments.
bool prefetchByteBudgetAllows({
  required int aheadBytes,
  required int prefetchInFlight,
  required int estSegmentBytes,
  required int cacheCapBytes,
}) {
  if (estSegmentBytes <= 0 || cacheCapBytes <= 0) return true;
  final reserve = cacheCapBytes - estSegmentBytes;
  final limit = reserve > estSegmentBytes ? reserve : estSegmentBytes;
  return aheadBytes + (prefetchInFlight + 1) * estSegmentBytes <= limit;
}

/// Adaptive prefetch window/concurrency with hysteresis (v0.20).
///
/// Target tiers follow measured aggregate bandwidth, but a tier
/// change needs two consecutive samples agreeing (or one sample
/// crossing by 2x) before it applies. The old switch flipped
/// window/concurrency on every EMA wiggle around a threshold,
/// alternately flooding and starving the pipe.
class PrefetchAdaptation {
  PrefetchAdaptation({required this.baseWindow, required this.baseConcurrency})
    : window = baseWindow,
      concurrency = baseConcurrency;

  final int baseWindow;
  final int baseConcurrency;
  int window;
  int concurrency;
  (int, int)? _pending;
  int _pendingCount = 0;

  (int, int) _target(double speedBps) => switch (speedBps) {
    <= 0 => (baseWindow, baseConcurrency),
    >= 8 * 1024 * 1024 => (24, 12),
    >= 2 * 1024 * 1024 => (16, 8),
    < 512 * 1024 => (8, 4),
    _ => (baseWindow, baseConcurrency),
  };

  /// Feed one aggregate-bandwidth EMA sample; returns true when
  /// the applied tier changed.
  bool update(double speedBps) {
    final target = _target(speedBps);
    if (target == (window, concurrency)) {
      _pending = null;
      _pendingCount = 0;
      return false;
    }
    // A sample 2x past the fast threshold (or under half the slow
    // one) is unambiguous: apply immediately.
    final decisive =
        speedBps >= 16 * 1024 * 1024 || (speedBps > 0 && speedBps < 256 * 1024);
    if (decisive || _pending == target) {
      _pendingCount = decisive ? 2 : _pendingCount + 1;
    } else {
      _pending = target;
      _pendingCount = 1;
      return false;
    }
    if (_pendingCount < 2) return false;
    window = target.$1;
    concurrency = target.$2;
    _pending = null;
    _pendingCount = 0;
    return true;
  }
}

/// One in-flight segment download with tee streaming
/// (v0.28.62 流式直通）.
///
/// Before this, a demand segment was buffered whole before mpv
/// saw a byte: first frame waited for the entire first segment
/// download, unlike mainstream players that feed the decoder as
/// bytes land. Now every upstream chunk is appended to the
/// buffered prefix
/// (the cache tee) and pushed to listeners immediately; a demand
/// request that joins a prefetch mid-flight replays the buffered
/// prefix, then follows the live tail — no re-download.
///
/// Retry boundary: [emittedBytes] > 0 means bytes already went
/// to mpv, so a mid-stream failure cannot be retried inside this
/// download (the retry would duplicate the prefix). Failures
/// before the first byte (403/5xx/header timeout) still retry /
/// refresh exactly as before, because nothing was emitted.
class _SegmentDownload {
  final List<Uint8List> _chunks = [];
  final StreamController<Uint8List> _live =
      StreamController<Uint8List>.broadcast();
  final Completer<Uint8List?> _done = Completer<Uint8List?>();
  final Completer<int?> _headers = Completer<int?>();

  /// Bytes emitted so far (== buffered bytes).
  int emittedBytes = 0;

  /// Upstream Content-Length once a 2xx header lands
  /// (null = unknown / not yet / failed before headers).
  int? contentLength;

  bool _finished = false;

  /// Whole body on success, null on failure (prefetch path).
  Future<Uint8List?> get done => _done.future;

  /// Resolves with the content length when 2xx headers land, or
  /// null when the download failed before any byte. The demand
  /// path awaits this to choose 200-stream vs 502 without
  /// waiting for the whole segment.
  Future<int?> get headers => _headers.future;

  bool get finished => _finished;

  void noteHeaders(int? length) {
    contentLength = length;
    if (!_headers.isCompleted) _headers.complete(length);
  }

  void addChunk(Uint8List chunk) {
    if (_finished) return;
    _chunks.add(chunk);
    emittedBytes += chunk.length;
    if (!_live.isClosed) _live.add(chunk);
  }

  void finish(Uint8List? body) {
    if (_finished) return;
    _finished = true;
    if (!_headers.isCompleted) _headers.complete(null);
    if (!_done.isCompleted) _done.complete(body);
    unawaited(_live.close());
  }

  /// Buffered prefix + live tail. Safe to listen after finish:
  /// replays everything, then closes (body may be null on
  /// failure — the listener checks [done] for success).
  Stream<Uint8List> stream() async* {
    var index = 0;
    while (true) {
      while (index < _chunks.length) {
        yield _chunks[index++];
      }
      if (_finished) return;
      // Wait for the next chunk (or finish). Broadcast stream:
      // a chunk landing between the checks above and this await
      // is still delivered because _live buffers per listener
      // only after listen — so re-check _chunks first via a
      // microtask race guard: subscribe, then drain again.
      final next = _live.stream.first.then((_) {}, onError: (_) {});
      while (index < _chunks.length) {
        yield _chunks[index++];
      }
      if (_finished) return;
      await next.catchError((_) {});
    }
  }
}

class _Session {
  _Session({
    required this.id,
    required this.origin,
    required this.headers,
    required this.isLive,
    required this.isFile,
    required this.proxy,
    this.maxHeight,
    this.warmedOnly = false,
  });

  final String id;
  final Uri origin;
  final Map<String, String> headers;
  final bool isLive;
  final bool isFile;
  final HlsProxy proxy;

  /// Clarity height cap (v0.16); null = auto/adaptive.
  final int? maxHeight;
  List<HlsVariantInfo> variants = const [];
  HlsVariantInfo? selectedVariant;
  bool get isMaster => _isMaster;

  bool closed = false;

  /// Speculative prewarm session that real playback has not
  /// claimed yet (v0.24): capped at the secondary cache budget
  /// and first in line for session eviction. Cleared by a
  /// non-prewarm prepare() or the first demand request.
  bool warmedOnly;

  DateTime lastTouched = DateTime.now();
  DateTime? lastDemandAt;
  void touch({bool demand = false}) {
    lastTouched = DateTime.now();
    if (demand) lastDemandAt = lastTouched;
  }

  int get hits => _hits;
  int get misses => _misses;

  /// Age of the stored origin playlist in minutes (large when
  /// none stored yet) — VOD reuse force-refresh threshold.
  int get playlistAgeMinutes => _playlistAt == null
      ? 1 << 30
      : DateTime.now().difference(_playlistAt!).inMinutes;

  final SegmentCache cache = SegmentCache(
    PerfProfileService.instance.current.proxyCacheCapBytes,
  );

  PerfProfile get _profile => PerfProfileService.instance.current;
  final Map<String, _SegmentDownload> _inflight = {};
  final Map<String, HttpClientRequest> _inflightRequests = {};

  /// Segment keys we aborted ourselves (seek/teardown): their
  /// download failure must not trigger the fresh-connection retry.
  final Set<String> _abortedKeys = {};

  /// Segment keys mpv is currently blocked on (v0.24). A download
  /// started as prefetch that demand joins mid-flight becomes a
  /// demand download for retry purposes: the loop consults this
  /// set at failure time, not the flag it started with.
  final Set<String> _demandKeys = {};

  /// Segment keys proven oversized (v0.28.62): with streaming,
  /// an unknown-length oversized segment reaches mpv as a
  /// truncated 200 before the cap trips. Once proven, later
  /// demand/prefetch for the same URL fails fast with 502
  /// instead of re-downloading and re-truncating it.
  final Set<String> _oversizedKeys = {};

  /// In-flight forced playlist refresh (deduped) + when the last
  /// one ran (segment-403 refreshes are rate-limited by it).
  Future<bool>? _forceRefreshFuture;
  DateTime? _lastForceRefreshAt;
  final List<Uri> _prefetchQueue = [];
  int _prefetchRunning = 0;

  // File-session state.
  int? _fileTotal;
  String? _fileContentType;
  final List<int> _filePrefetchQueue = [];
  final Map<int, HttpClientRequest> _fileInflightRequests = {};
  int _filePrefetchRunning = 0;

  String? _playlistText;
  Uri? _playlistBase;
  DateTime? _playlistAt;
  bool _isMaster = false;

  /// Fetched variant media playlist (master sessions, v0.20):
  /// shared between init-time prefetch and mpv's own variant
  /// request, which used to refetch it from the origin — a whole
  /// extra RTT+TLS round trip on the first-frame path.
  String? _variantText;
  Uri? _variantBase;
  Uri? _variantUri;
  DateTime? _variantAt;
  Future<(String, Uri)?>? _variantFuture;
  bool _variantFetchInFlight = false;

  /// Generation of the latest master-store variant fetch (v0.21).
  /// A live master refresh starts a new variant fetch while the
  /// previous one may still be in flight; without this guard the
  /// older fetch completing last overwrote [_variantText] with a
  /// stale (already rolled) playlist and stamped it fresh, so
  /// mpv was served expired segments. Only the newest generation
  /// may publish its result.
  int _variantGeneration = 0;

  /// Most recently seen media playlist ordering (for window/seek).
  List<Uri> _lastSegments = const [];
  List<double> _lastDurations = const [];

  int _hits = 0;
  int _misses = 0;
  double _speedBps = 0;

  /// Adaptive prefetch (v0.10, reworked v0.20): window/concurrency
  /// follow measured *aggregate* bandwidth via [PrefetchAdaptation]
  /// (concurrency-corrected samples + hysteresis — see its doc for
  /// the old per-connection under-measurement bug). Every value is
  /// still clamped to the perf tier: smooth mode never grows past
  /// 6 segments / concurrency 3 however fast the pipe is, because
  /// the constraint there is RAM, not bandwidth.
  late final PrefetchAdaptation _adaptation = PrefetchAdaptation(
    baseWindow: _profile.prefetchSegments,
    baseConcurrency: _profile.prefetchConcurrency,
  );

  /// Estimated segment size (bytes) from completed downloads;
  /// 0 = unknown yet. Rises instantly to a larger segment,
  /// decays slowly (VBR: one small segment must not reopen a
  /// window the next large one will thrash).
  int _estSegmentBytes = 0;

  /// Index of the segment mpv most recently demanded (-1 =
  /// none yet); ahead-of-playhead accounting starts after it.
  int _playheadIndex = -1;

  void _noteSegmentBytes(int bytes) {
    if (bytes <= 0) return;
    _estSegmentBytes = bytes > _estSegmentBytes
        ? bytes
        : (_estSegmentBytes * 0.8 + bytes * 0.2).round();
  }

  int get _windowSize => byteBoundedPrefetchWindow(
    window: _adaptation.window.clamp(1, _profile.prefetchMaxSegments),
    cacheCapBytes: cache.capBytes,
    estSegmentBytes: _estSegmentBytes,
  );

  /// Cached bytes strictly after the playhead (bounded scan:
  /// at most one max window past it — anything further was
  /// queued under an older window and is gated by count, not
  /// bytes, until the playhead approaches).
  int _aheadCachedBytes() {
    if (_estSegmentBytes <= 0) return 0;
    var total = 0;
    final start = _playheadIndex + 1;
    final end = (start + _profile.prefetchMaxSegments).clamp(
      0,
      _lastSegments.length,
    );
    for (var i = start < 0 ? 0 : start; i < end; i++) {
      total += cache.sizeOf(_lastSegments[i].toString());
    }
    return total;
  }

  int get _concurrency =>
      _adaptation.concurrency.clamp(1, _profile.prefetchMaxConcurrency);

  /// Downloads currently in flight (prefetch + demand), for the
  /// aggregate-bandwidth sample correction.
  int _downloadsInFlight = 0;

  /// Demand misses mpv is blocked on right now. While >0, new
  /// prefetch starts are capped low so the segment playback is
  /// waiting for gets the pipe first (v0.20 head-of-line fix).
  int _demandInFlight = 0;

  /// Segments actually served to mpv (hit or miss); gates the
  /// startup prefetch ramp (see [startupPrefetchLimit]).
  int _demandServed = 0;

  /// First segment's first byte reached mpv (v0.28.63): opens
  /// the 2-in-flight startup pipeline (see startupPrefetchLimit).
  bool _firstByteSeen = false;

  /// The first demand joined an in-flight prefetch (vs starting
  /// its own download); sizes the pipeline cap.
  bool _firstDemandJoinedPrefetch = false;

  /// Tier change mid-session: resize the cache and drop queued
  /// prefetch past the new window (in-flight downloads finish —
  /// aborting them wastes the bytes already pulled).
  void applyPerfProfile(PerfProfile profile) {
    // Cache cap is assigned by HlsProxy._rebalanceCaps (global
    // budget, current vs secondary) right after this runs.
    if (_prefetchQueue.length > profile.prefetchMaxSegments) {
      _prefetchQueue.removeRange(
        profile.prefetchMaxSegments,
        _prefetchQueue.length,
      );
    }
    if (_filePrefetchQueue.length > profile.filePrefetchBlocks) {
      _filePrefetchQueue.removeRange(
        profile.filePrefetchBlocks,
        _filePrefetchQueue.length,
      );
    }
  }

  /// Trim eviction (see [HlsProxy.trimCaches]): severity 1 halves
  /// every cache; severity 2 clears non-current sessions but
  /// only halves the current one (v0.24 — never clear the cache
  /// mpv is about to read from).
  void trimCache(int severity, {bool isCurrent = false}) {
    if (severity >= 2 && !isCurrent) {
      cache.clear();
      _prefetchQueue.clear();
      _filePrefetchQueue.clear();
    } else if (severity >= 1) {
      cache.trimToBytes(cache.capBytes ~/ 2);
    }
  }

  /// Cache put + global-budget enforcement (v0.24). Every segment
  /// / file-block store goes through here so the summed bytes
  /// across sessions can never exceed the tier budget.
  void _putCache(String key, Uint8List body) {
    cache.put(key, body);
    proxy._enforceGlobalBudget(keep: this);
  }

  int _firstSegmentMs = -1;
  final Stopwatch _clock = Stopwatch()..start();

  ProxyStats get stats => ProxyStats(
    hits: _hits,
    misses: _misses,
    cachedSegments: cache.length,
    cachedBytes: cache.bytes,
    speedBps: _speedBps,
    firstSegmentMs: _firstSegmentMs,
  );

  String _proxyUri(Uri absolute) =>
      'http://127.0.0.1:${proxy.port}/s/$id/r?u=${Uri.encodeQueryComponent(absolute.toString())}';

  void dispose() {
    closed = true;
    _prefetchQueue.clear();
    _filePrefetchQueue.clear();
    for (final r in _inflightRequests.values) {
      try {
        r.abort();
      } catch (_) {}
    }
    for (final r in _fileInflightRequests.values) {
      try {
        r.abort();
      } catch (_) {}
    }
    _inflightRequests.clear();
    _fileInflightRequests.clear();
    cache.clear();
  }

  /// Validate the origin (playlist for HLS, range probe for files)
  /// and start prefetching. False = caller falls back to direct.
  Future<bool> init() async {
    if (isFile) return _initFile();
    final fetched = await _fetchPlaylist(origin);
    if (fetched == null) return false;
    _storePlaylist(fetched.$1, fetched.$2);
    // Master: wait briefly for the variant playlist so segment
    // prefetch is already running before mpv even opens the
    // playlist (first-frame path). Bounded: a slow variant must
    // not hold prepare() hostage — prefetch continues in
    // background and servePlaylist shares the same future.
    // Live (v0.21) does not wait: a live variant playlist ages in
    // seconds, so blocking prepare() on it only delays the first
    // frame and prefetches a tail that may roll before mpv asks;
    // servePlaylist joins the in-flight fetch instead.
    final variantFuture = _variantFuture;
    if (variantFuture != null && !isLive) {
      // 600ms cap (was 4s, v0.28.48 首帧优先）: prepare() gates
      // mpv open, so a slow variant playlist was pure startup
      // latency. Prefetch starts the moment the variant lands
      // (_rememberMediaPlaylist) and servePlaylist joins the
      // same in-flight future, so waiting longer buys nothing.
      await variantFuture.timeout(
        const Duration(milliseconds: 600),
        onTimeout: () => null,
      );
    }
    return true;
  }

  Future<bool> _initFile() async {
    HttpClientRequest? probe;
    try {
      final (response, _) = await proxy
          .fetch(
            origin,
            headers,
            range: 'bytes=0-0',
            onRequest: (r) => probe = r,
          )
          .timeout(const Duration(seconds: 5));
      final type = response.headers.contentType?.mimeType ?? '';
      int? total;
      final contentRange = response.headers.value(
        HttpHeaders.contentRangeHeader,
      );
      final m = contentRange == null
          ? null
          : RegExp(r'/(\d+)\s*$').firstMatch(contentRange);
      if (m != null) total = int.tryParse(m.group(1)!);
      if (total == null &&
          response.statusCode == HttpStatus.ok &&
          response.contentLength > 0) {
        total = response.contentLength;
      }
      // Never drain a possibly-huge body just to probe: abort.
      try {
        probe?.abort();
      } catch (_) {}
      unawaited(response.drain<void>().catchError((_) {}));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return false;
      }
      if (type.startsWith('text/html')) return false;
      if (total == null || total <= 0) return false;
      _fileTotal = total;
      _fileContentType = type.isEmpty ? null : type;
      // 起播预热 (v0.28.22): a prewarmed session pulls the head
      // blocks now so tapping play hits memory; a real session
      // prefetches the blocks AFTER the demand window (mpv's
      // first read streams blocks 0-1 itself, tee-cached, so
      // prefetching those too would duplicate the same bytes on
      // competing connections). Either way several pooled
      // connections are built before/at first frame. A resume
      // seek re-windows via onSeek and cancels the stale queue.
      _scheduleFileBlocks(warmedOnly ? 0 : HlsProxy.fileDemandWindowBytes);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Fetch a playlist, retrying once on a fresh connection when
  /// the failure looks transient (socket/timeout/429/5xx) — a
  /// wedged keep-alive connection must not 502 a live refresh
  /// (v0.24). Deterministic failures (4xx, oversized, not HLS)
  /// return immediately.
  Future<(String, Uri)?> _fetchPlaylist(Uri uri) async {
    final sw = Stopwatch()..start();
    final first = await _fetchPlaylistOnce(uri);
    if (first.result != null || !first.retryable || closed) {
      return first.result;
    }
    // Tiered retry (v0.28.48): only a FAST failure (reset/5xx)
    // earns an immediate retry. A failure that already burned
    // seconds (timeout) retrying serially doubled startup wait
    // (10s+10s) before direct fallback; fail fast instead.
    if (sw.elapsed > const Duration(seconds: 3)) return null;
    final second = await _fetchPlaylistOnce(uri);
    return second.result;
  }

  Future<({(String, Uri)? result, bool retryable})> _fetchPlaylistOnce(
    Uri uri,
  ) async {
    HttpClientRequest? request;
    try {
      final (response, effective) = await proxy
          .fetch(uri, headers, acceptGzip: true, onRequest: (r) => request = r)
          .timeout(const Duration(seconds: 6));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final code = response.statusCode;
        try {
          request?.abort();
        } catch (_) {}
        unawaited(response.drain<void>().catchError((_) {}));
        return (result: null, retryable: code == 429 || code >= 500);
      }
      if (response.contentLength > HlsProxy.playlistCapBytes) {
        try {
          request?.abort();
        } catch (_) {}
        unawaited(response.drain<void>().catchError((_) {}));
        return (result: null, retryable: false);
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 6))) {
        builder.add(chunk);
        if (builder.length > HlsProxy.playlistCapBytes) {
          try {
            request?.abort();
          } catch (_) {}
          return (result: null, retryable: false);
        }
      }
      final text = utf8.decode(builder.takeBytes(), allowMalformed: true);
      if (!isHlsPlaylist(text)) return (result: null, retryable: false);
      return (result: (text, effective), retryable: false);
    } catch (_) {
      // Abort so the socket closes: the retry (or the next
      // refresh) gets a genuinely fresh connection.
      try {
        request?.abort();
      } catch (_) {}
      return (result: null, retryable: true);
    }
  }

  /// Force-refresh the stored playlist regardless of staleness
  /// (v0.24): variant first for master sessions (that is where
  /// segment URLs live), falling back to the origin master when
  /// the variant URL itself has expired. Deduped while in
  /// flight. False = refresh failed, cached table kept.
  Future<bool> forceRefreshPlaylist() {
    if (closed || isFile) return Future.value(false);
    final inflight = _forceRefreshFuture;
    if (inflight != null) return inflight;
    final future = () async {
      _lastForceRefreshAt = DateTime.now();
      try {
        final variant = _variantUri;
        if (_isMaster && variant != null) {
          final fetched = await _fetchPlaylist(variant);
          if (fetched != null && !closed) {
            _variantGeneration++;
            _variantText = fetched.$1;
            _variantBase = fetched.$2;
            _variantAt = DateTime.now();
            _variantFuture = null;
            _variantFetchInFlight = false;
            _rememberMediaPlaylist(fetched.$1, fetched.$2);
            return true;
          }
        }
        final fetched = await _fetchPlaylist(origin);
        if (fetched == null || closed) return false;
        _storePlaylist(fetched.$1, fetched.$2);
        // Master: segment URLs live in the variant; wait for its
        // fetch so callers mapping segment URLs see fresh ones.
        final variantFuture = _variantFuture;
        if (variantFuture != null) {
          await variantFuture.timeout(
            const Duration(seconds: 5),
            onTimeout: () => null,
          );
        }
        return true;
      } finally {
        _forceRefreshFuture = null;
      }
    }();
    _forceRefreshFuture = future;
    return future;
  }

  /// Segment 403/404/410 recovery (v0.24): refresh the playlist
  /// (rate-limited — a burst of expired segments shares one
  /// refresh) and map [oldUri] to its fresh URL in the new
  /// table, matching by path (signed query rotates, path stays)
  /// with a same-index fallback for VOD. Null = no fresh URL;
  /// caller gives up instead of looping.
  Future<Uri?> _refreshForSegment(Uri oldUri) async {
    final oldIndex = _lastSegments.indexWhere(
      (u) => u.toString() == oldUri.toString(),
    );
    final inflight = _forceRefreshFuture;
    if (inflight != null) {
      // A refresh (e.g. kicked by a prefetch 403) is already
      // running: wait for the fresh table instead of mapping
      // against the stale one.
      if (!await inflight) return null;
    } else {
      final last = _lastForceRefreshAt;
      final recent =
          last != null &&
          DateTime.now().difference(last) < const Duration(seconds: 3);
      if (!recent) {
        final ok = await forceRefreshPlaylist();
        if (!ok) return null;
      }
    }
    for (final seg in _lastSegments) {
      if (seg.path == oldUri.path && seg.host == oldUri.host) return seg;
    }
    if (!isLive && oldIndex >= 0 && oldIndex < _lastSegments.length) {
      return _lastSegments[oldIndex];
    }
    return null;
  }

  void _storePlaylist(String text, Uri base) {
    _playlistText = text;
    _playlistBase = base;
    _playlistAt = DateTime.now();
    _isMaster = text.contains('#EXT-X-STREAM-INF');
    if (_isMaster) {
      // Fetch the chosen variant's media playlist AND prefetch its
      // segments right away. v0.7 fetched the variant and threw the
      // result away, so master-playlist sources (most CDNs) got zero
      // prefetch until mpv requested the variant itself. v0.20: with
      // a clarity cap the prefetched variant is the capped tier mpv
      // will actually be served (was: always the first variant, so
      // capped playback prefetched the wrong tier and competed with
      // itself); the fetch is shared with servePlaylist.
      variants = parseHlsVariants(text, base);
      selectedVariant = maxHeight == null
          ? null
          : selectHlsVariant(variants, maxHeight);
      final variant = selectedVariant?.uri ?? _firstVariant(text, base);
      if (variant != null) {
        proxy.warmDns(variant.host);
        _variantUri = variant;
        _variantFetchInFlight = true;
        final generation = ++_variantGeneration;
        _variantFuture = _fetchPlaylist(variant).then((fetched) {
          // Superseded by a newer master refresh (live rolling):
          // do not publish — an older playlist completing last
          // must not overwrite the newer one or clear its
          // in-flight flag (v0.21).
          if (generation != _variantGeneration) return fetched;
          _variantFetchInFlight = false;
          if (fetched != null && !closed) {
            _variantText = fetched.$1;
            _variantBase = fetched.$2;
            _variantAt = DateTime.now();
            _rememberMediaPlaylist(fetched.$1, fetched.$2);
          }
          return fetched;
        });
        unawaited(_variantFuture!.then((_) {}, onError: (_) {}));
      }
    } else {
      _rememberMediaPlaylist(text, base);
    }
  }

  /// Remember segment ordering/durations and (re)fill the prefetch
  /// window: head for VOD, tail (live edge) for live.
  void _rememberMediaPlaylist(String text, Uri base) {
    if (text.contains('#EXT-X-STREAM-INF')) return;
    _lastSegments = hlsSegmentUris(text, base);
    // Warm DNS for every distinct segment host in the first
    // window (segments often live on a different CDN host than
    // the playlist, and some playlists rotate hosts): the first
    // segment fetch must not pay lookup latency. Capped + deduped
    // by warmDns's TTL.
    final warmedHosts = <String>{};
    for (final seg in _lastSegments.take(_windowSize)) {
      if (warmedHosts.length >= 4) break;
      if (warmedHosts.add(seg.host)) proxy.warmDns(seg.host);
    }
    _lastDurations = hlsSegmentDurations(text, fallback: _targetDuration(text));
    if (_lastSegments.isEmpty) return;
    final window = isLive
        ? _lastSegments
              .skip(
                (_lastSegments.length - _windowSize).clamp(
                  0,
                  _lastSegments.length,
                ),
              )
              .toList()
        : _lastSegments.take(_windowSize).toList();
    // A fresh media playlist is authoritative for the live
    // rolling window: prune queued segments that rolled out
    // (v0.21, see reorderPrefetchQueue dropStale).
    _scheduleWindow(window, pruneStale: isLive);
  }

  Uri? _firstVariant(String text, Uri base) {
    var next = false;
    for (final raw in text.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      if (line.startsWith('#EXT-X-STREAM-INF')) {
        next = true;
      } else if (next && line.isNotEmpty && !line.startsWith('#')) {
        return base.resolve(line);
      }
    }
    return null;
  }

  Future<void> refreshPlaylistIfStale() async {
    if (_playlistText == null || !isLive) return;
    final age = DateTime.now().difference(_playlistAt!);
    if (age.inMilliseconds < _targetDuration(_playlistText!) * 500) return;
    final fetched = await _fetchPlaylist(origin);
    if (fetched != null && !closed) _storePlaylist(fetched.$1, fetched.$2);
  }

  /// Playhead jumped: drop stale prefetch, abort downloads outside
  /// the new window, prefetch from the seek target.
  void onSeek(Duration position, Duration? duration) {
    if (closed) return;
    if (isFile) {
      final total = _fileTotal;
      if (total == null || duration == null || duration.inMilliseconds <= 0) {
        return;
      }
      final offset = (position.inMilliseconds / duration.inMilliseconds * total)
          .round()
          .clamp(0, total - 1);
      final aligned = offset - (offset % HlsProxy.fileBlockBytes);
      // Cancel queued/in-flight block prefetch far from the target.
      _filePrefetchQueue.removeWhere(
        (start) =>
            start < aligned || start > aligned + HlsProxy.fileBlockBytes * 3,
      );
      for (final entry in _fileInflightRequests.entries.toList()) {
        if (entry.key < aligned ||
            entry.key > aligned + HlsProxy.fileBlockBytes * 3) {
          try {
            entry.value.abort();
          } catch (_) {}
        }
      }
      _scheduleFileBlocks(aligned);
      return;
    }
    if (isLive || _lastSegments.isEmpty) return;
    final idx = hlsSeekWindowIndex(
      durations: _lastDurations,
      segmentCount: _lastSegments.length,
      positionSeconds: position.inMilliseconds / 1000,
      targetDuration: _targetDuration(_playlistText ?? ''),
    );
    _playheadIndex = idx - 1;
    final window = _lastSegments.skip(idx).take(_windowSize).toList();
    final windowKeys = window.map((u) => u.toString()).toSet();
    _prefetchQueue.clear();
    for (final entry in _inflightRequests.entries.toList()) {
      if (!windowKeys.contains(entry.key)) {
        _abortedKeys.add(entry.key);
        try {
          entry.value.abort();
        } catch (_) {}
      }
    }
    _scheduleWindow(window);
  }

  Future<void> servePlaylist(HttpRequest request, Uri uri) async {
    // Live playlists must be fresh; VOD playlists are immutable.
    final stale =
        _playlistAt == null ||
        (isLive &&
            DateTime.now().difference(_playlistAt!).inMilliseconds >
                _targetDuration(_playlistText ?? '') * 500);
    if (stale || uri != origin) {
      // Variant request: reuse the init-time fetch (in-flight or
      // fresh) instead of a duplicate origin round trip. Live
      // variant playlists still refresh past half a target
      // duration, same rule as the master.
      if (uri != origin && uri == _variantUri) {
        final fresh =
            _variantText != null &&
            (!isLive ||
                DateTime.now().difference(_variantAt!).inMilliseconds <=
                    _targetDuration(_variantText!) * 500);
        if (fresh) {
          await _writePlaylist(request, _variantText!, _variantBase!);
          return;
        }
        final inflight = _variantFetchInFlight ? _variantFuture : null;
        if (inflight != null) {
          final fetched = await inflight;
          if (fetched != null) {
            await _writePlaylist(request, fetched.$1, fetched.$2);
            return;
          }
        }
      }
      final fetched = await _fetchPlaylist(uri);
      if (fetched == null) {
        // Refresh failed: serve the cached table instead of 502
        // (v0.24). For live this rides out a transient origin
        // blip — mpv keeps playing the last window and the next
        // refresh recovers; a 502 here used to kill playback
        // outright. VOD tables are immutable, so the cached copy
        // is equally correct.
        final cachedText = uri == origin
            ? _playlistText
            : (uri == _variantUri ? _variantText : null);
        final cachedBase = uri == origin
            ? _playlistBase
            : (uri == _variantUri ? _variantBase : null);
        if (cachedText != null && cachedBase != null) {
          await _writePlaylist(request, cachedText, cachedBase);
          return;
        }
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
        return;
      }
      if (uri == origin) {
        _storePlaylist(fetched.$1, fetched.$2);
      } else {
        // Variant media playlist: remember + prefetch its segments.
        // Invalidate any still-pending store-triggered variant
        // fetch so it cannot overwrite this fresher copy (v0.21).
        _variantGeneration++;
        _variantText = fetched.$1;
        _variantBase = fetched.$2;
        _variantUri = uri;
        _variantAt = DateTime.now();
        _variantFuture = null;
        _variantFetchInFlight = false;
        _rememberMediaPlaylist(fetched.$1, fetched.$2);
      }
      await _writePlaylist(request, fetched.$1, fetched.$2);
      return;
    }
    await _writePlaylist(request, _playlistText!, _playlistBase!);
  }

  Future<void> _writePlaylist(
    HttpRequest request,
    String text,
    Uri base,
  ) async {
    // Clarity cap: hand mpv a master reduced to the chosen tier
    // only, so it cannot adapt above the cap. Auto passes through.
    var served = text;
    if (maxHeight != null && text.contains('#EXT-X-STREAM-INF')) {
      final chosen =
          selectedVariant ??
          selectHlsVariant(parseHlsVariants(text, base), maxHeight);
      if (chosen != null) served = filterMasterPlaylist(text, base, chosen);
    }
    final body = utf8.encode(rewriteHlsPlaylist(served, base, _proxyUri));
    request.response
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType(
        'application',
        'vnd.apple.mpegurl',
        charset: 'utf-8',
      )
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-cache')
      ..contentLength = body.length
      ..add(body);
    await request.response.close();
  }

  /// Segments, keys, init maps and variant playlists.
  Future<void> serveResource(HttpRequest request, Uri originUri) async {
    final path = originUri.path.toLowerCase();
    if (path.endsWith('.m3u8') || path.endsWith('.m3u')) {
      await servePlaylist(request, originUri);
      return;
    }
    final key = originUri.toString();
    final isFirstDemand = _demandServed == 0;
    final cached = cache.get(key);
    if (cached != null) {
      // Cache hit: zero upstream wait, serve from memory.
      _hits++;
      _demandServed++;
      if (isFirstDemand) {
        StartupTrace.mark('first-seg-first-byte', detail: 'cache-hit');
      }
      await _writeBytes(request, cached, originUri);
      if (isFirstDemand) {
        StartupTrace.mark('first-seg-complete', detail: 'cache-hit');
      }
      _scheduleWindow(_windowAfter(originUri));
      return;
    }
    _misses++;
    // Joins an in-flight prefetch of the same segment if one
    // exists, streaming its buffered prefix + live tail to mpv
    // as bytes land (v0.28.62) instead of buffering whole.
    // A Range request keeps the buffered path: slicing a live
    // stream would need the full body anyway, and segment
    // Range reads are rare (seek probes).
    final hasRange = request.headers.value(HttpHeaders.rangeHeader) != null;
    if (isFirstDemand) {
      _firstDemandJoinedPrefetch = _inflight.containsKey(key);
    }
    _demandInFlight++;
    try {
      final download = _fetchSegmentStream(originUri, demand: true);
      if (hasRange) {
        final body = await download.done;
        if (body == null) {
          request.response.statusCode = HttpStatus.badGateway;
          await request.response.close();
          return;
        }
        _demandServed++;
        await _writeBytes(request, body, originUri);
      } else {
        final served = await _streamToMpv(
          request,
          originUri,
          download,
          traceFirst: isFirstDemand,
        );
        if (!served) return; // 502 already sent
        _demandServed++;
      }
    } finally {
      _demandInFlight--;
      _pumpPrefetch();
    }
    _scheduleWindow(_windowAfter(originUri));
  }

  /// Stream one demand segment to mpv chunk by chunk.
  /// Returns false when a 502 was sent (failure before any
  /// byte — retry/refresh already exhausted inside the
  /// download). A failure after bytes were sent truncates the
  /// response: mpv errors/re-requests, and the partial body is
  /// never cached, so the re-request downloads fresh.
  Future<bool> _streamToMpv(
    HttpRequest request,
    Uri originUri,
    _SegmentDownload download, {
    required bool traceFirst,
  }) async {
    // Wait only for 2xx headers (or pre-byte failure), not the
    // whole segment: this is the first-frame unblock.
    await download.headers;
    if (download.finished && download.emittedBytes == 0) {
      final body = await download.done;
      if (body == null) {
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
        return false;
      }
      // Finished empty/whole before headers raced us: serve
      // the buffered body normally.
      await _writeBytes(request, body, originUri);
      if (traceFirst) {
        StartupTrace.mark('first-seg-first-byte', detail: 'buffered');
        StartupTrace.mark('first-seg-complete', detail: 'buffered');
      }
      return true;
    }
    final response = request.response
      // bufferOutput=false is load-bearing: dart:io otherwise
      // accumulates small writes server-side and mpv sees the
      // segment in one late lump, defeating the stream-through.
      ..bufferOutput = false
      ..statusCode = HttpStatus.ok
      ..headers.contentType = _contentTypeFor(originUri.path)
      ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    final length = download.contentLength;
    if (length != null && length >= 0) {
      response.contentLength = length;
    }
    var wroteFirst = false;
    try {
      await for (final chunk in download.stream()) {
        response.add(chunk);
        await response.flush();
        if (!wroteFirst) {
          wroteFirst = true;
          if (traceFirst && !isLive) {
            // Open the 2-in-flight pipeline: queue the window
            // now (not after this segment fully serves) so the
            // second segment's request/TTFB overlaps this
            // segment's tail. The pump cap still allows only
            // one extra download until first serve.
            _firstByteSeen = true;
            _scheduleWindow(_windowAfter(originUri));
          }
          if (traceFirst) {
            StartupTrace.mark('first-seg-first-byte');
            if (isLive) {
              // Live first segment drips at source pace for its
              // whole duration; holding the startup ramp until
              // it fully serves would leave the next live
              // segment unprefetched. First byte proves the
              // pipe — release the ramp now (VOD keeps it
              // until the first segment is fully delivered).
              _demandServed++;
              _pumpPrefetch();
            }
          }
        }
      }
    } catch (_) {
      // mpv went away (seek/line switch) or socket died: stop
      // writing; the download itself continues into cache.
      try {
        await response.close();
      } catch (_) {}
      return true;
    }
    final body = await download.done;
    if (body == null && download.emittedBytes > 0) {
      // Truncated mid-stream: close without the promised
      // length so mpv treats it as a failed segment.
      try {
        await response.close();
      } catch (_) {}
      return true;
    }
    if (traceFirst) StartupTrace.mark('first-seg-complete');
    await response.close();
    return true;
  }

  /// The next [HlsProxy.prefetchAhead] segments after [current].
  List<Uri> _windowAfter(Uri current) {
    final segs = _lastSegments;
    if (segs.isEmpty) return const [];
    final idx = segs.indexWhere((u) => u.toString() == current.toString());
    if (idx >= 0) _playheadIndex = idx;
    if (idx < 0) {
      return isLive
          ? segs
                .skip((segs.length - _windowSize).clamp(0, segs.length))
                .toList()
          : segs.take(_windowSize).toList();
    }
    return segs.skip(idx + 1).take(_windowSize).toList();
  }

  void _scheduleWindow(List<Uri> window, {bool pruneStale = false}) {
    if (closed) return;
    final wanted = [
      for (final uri in window)
        if (!cache.contains(uri.toString()) &&
            !_inflight.containsKey(uri.toString()))
          uri,
    ];
    final reordered = reorderPrefetchQueue(
      _prefetchQueue,
      wanted,
      dropStale: pruneStale,
    );
    _prefetchQueue
      ..clear()
      ..addAll(reordered);
    _pumpPrefetch();
  }

  void _pumpPrefetch() {
    // Playback-active yield (v0.28.36): a warmed-only session
    // (next-episode prewarm) must not prefetch while another
    // session is serving mpv demand — the playing episode owns
    // the pipe. The pump re-runs on serve/completion and on
    // promotion (warmedOnly=false), so this only defers.
    if (warmedOnly && proxy._otherSessionDemandActive(this)) return;
    // While mpv is blocked on a demand miss, start at most 2 new
    // prefetches: the waited-on segment gets the pipe first.
    // Live is exempt (see prefetchStartLimit).
    final limit = startupPrefetchLimit(
      limit: prefetchStartLimit(
        concurrency: _concurrency,
        demandInFlight: _demandInFlight,
        isLive: isLive,
      ),
      demandServed: _demandServed,
      demandInFlight: _demandInFlight,
      firstByteSeen: _firstByteSeen,
      demandJoinedPrefetch: _firstDemandJoinedPrefetch,
    );
    while (_prefetchRunning < limit && _prefetchQueue.isNotEmpty && !closed) {
      // Byte gate: queued far segments (queued before the
      // segment size was known / retained behind a seek) must
      // not download into a cache that will evict the next
      // needed segment to hold them. Re-pumped on every
      // serve/completion; opens as the playhead advances.
      if (!prefetchByteBudgetAllows(
        aheadBytes: _aheadCachedBytes(),
        // In-flight accounting (v0.28.36): demand downloads that
        // are not prefetch-started also land in the cache; not
        // counting them let the window overshoot the cap and
        // LRU-evict the next needed segment.
        prefetchInFlight: _inflight.length > _prefetchRunning
            ? _inflight.length
            : _prefetchRunning,
        estSegmentBytes: _estSegmentBytes,
        cacheCapBytes: cache.capBytes,
      )) {
        break;
      }
      final uri = _prefetchQueue.removeAt(0);
      // May have been fetched on-demand while queued; v0.7 re-downloaded
      // it anyway, wasting the pipe. Skip cached segments.
      if (cache.contains(uri.toString())) continue;
      _prefetchRunning++;
      unawaited(
        _fetchSegment(uri, demand: false).whenComplete(() {
          _prefetchRunning--;
          _pumpPrefetch();
        }),
      );
    }
  }

  void _noteDownload(int bytes, int elapsedMs, {int concurrent = 1}) {
    if (_firstSegmentMs < 0) _firstSegmentMs = elapsedMs;
    // Live (v0.21): never feed the bandwidth adaptation. A live
    // segment's bytes/sec is the *source's* pace (small segment
    // dripped over its own duration), not the pipe's capacity —
    // a healthy live stream measures as a few hundred KiB/s and
    // the v0.20 aggregate correction still read it as "decisively
    // slow", downshifting window/concurrency for no reason.
    if (isLive) return;
    final sample = aggregateBpsSample(
      bytes: bytes,
      elapsedMs: elapsedMs,
      concurrentDownloads: concurrent,
    );
    if (sample == null) return;
    _speedBps = _speedBps == 0 ? sample : _speedBps * 0.7 + sample * 0.3;
    _adaptation.update(_speedBps);
  }

  /// Download one segment (deduped), cache it, update speed stats.
  ///
  /// Retry policy (v0.24): only demand downloads retry — once, on
  /// a fresh connection, for stall/timeout/socket/5xx (429 after
  /// a 2s backoff). Prefetch failures return immediately: nobody
  /// waits on them and the instant retry stole pipe from demand.
  /// A demand download that joined an in-flight prefetch still
  /// gets its retry (see [_demandKeys]). Segment 403/404/410
  /// (expired signed URL) triggers one playlist force-refresh
  /// and one retry against the fresh URL; prefetch hitting the
  /// same only kicks the refresh in background. Oversized
  /// segments never retry.
  Future<Uint8List?> _fetchSegment(Uri uri, {bool demand = false}) =>
      _fetchSegmentStream(uri, demand: demand).done;

  /// Deduped segment download as a tee stream (v0.28.62): the
  /// demand path streams chunks to mpv as they land; prefetch
  /// just awaits [done]. Cache hit returns an already-finished
  /// download carrying the body.
  _SegmentDownload _fetchSegmentStream(Uri uri, {bool demand = false}) {
    final key = uri.toString();
    if (_oversizedKeys.contains(key)) {
      return _SegmentDownload()..finish(null);
    }
    final hit = cache.get(key);
    if (hit != null) {
      return _SegmentDownload()
        ..noteHeaders(hit.length)
        ..addChunk(hit)
        ..finish(hit);
    }
    if (demand) _demandKeys.add(key);
    final existing = _inflight[key];
    if (existing != null) return existing;
    final download = _SegmentDownload();
    _inflight[key] = download;
    unawaited(() async {
      var currentUri = uri;
      var attempt = 0;
      var refreshed = false;
      Uint8List? outcome;
      try {
        while (true) {
          final result = await _downloadSegmentOnce(currentUri, key, download);
          if (result.body != null) {
            outcome = result.body;
            return;
          }
          if (result.oversized) _oversizedKeys.add(key);
          if (closed) return;
          // Bytes already streamed to mpv: a retry would
          // duplicate the prefix. Fail this download; mpv
          // re-requests and the fresh request retries clean.
          if (download.emittedBytes > 0) return;
          final isDemand = _demandKeys.contains(key);
          final code = result.statusCode;
          if ((code == 403 || code == 404 || code == 410) &&
              !result.abortedByUs) {
            if (isDemand && !refreshed) {
              refreshed = true;
              final mapped = await _refreshForSegment(uri);
              if (mapped != null && !closed) {
                currentUri = mapped;
                continue;
              }
              return;
            }
            if (!isDemand) {
              // Expired table: refresh in background so the next
              // demand/prefetch sees fresh URLs, but do not retry
              // this prefetch.
              unawaited(_refreshForSegment(uri));
            }
            return;
          }
          if (!shouldRetrySegment(
            attempt: attempt,
            statusCode: code,
            abortedByUs: result.abortedByUs,
            isPrefetch: !isDemand,
            oversized: result.oversized,
          )) {
            return;
          }
          attempt++;
          if (code == 429) {
            // Rate-limited: back off before the one retry instead
            // of hammering the edge that just said slow down.
            await Future<void>.delayed(const Duration(seconds: 2));
            if (closed) return;
          }
        }
      } catch (_) {
        outcome = null;
      } finally {
        _inflight.remove(key);
        _inflightRequests.remove(key);
        _demandKeys.remove(key);
        download.finish(outcome);
      }
    }());
    return download;
  }

  Future<({Uint8List? body, int? statusCode, bool abortedByUs, bool oversized})>
  _downloadSegmentOnce(Uri uri, String key, _SegmentDownload download) async {
    final sw = Stopwatch()..start();
    _downloadsInFlight++;
    final concurrent = _downloadsInFlight;
    HttpClientRequest? request;
    // Live gets source-paced budgets; VOD scales with target
    // duration (see segmentTiming).
    final timing = segmentTiming(
      isLive: isLive,
      targetDurationSeconds: _targetDuration(
        _variantText ?? _playlistText ?? '',
      ),
    );
    final capBytes = segmentDownloadCapBytes(isSmooth: _profile.isSmooth);
    try {
      final (response, _) = await proxy
          .fetch(
            uri,
            headers,
            onRequest: (r) {
              request = r;
              _inflightRequests[key] = r;
            },
          )
          .timeout(timing.headerTimeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        try {
          request?.abort();
        } catch (_) {}
        unawaited(response.drain<void>().catchError((_) {}));
        return (
          body: null,
          statusCode: response.statusCode,
          abortedByUs: false,
          oversized: false,
        );
      }
      if (response.contentLength > capBytes) {
        try {
          request?.abort();
        } catch (_) {}
        unawaited(response.drain<void>().catchError((_) {}));
        return (
          body: null,
          statusCode: response.statusCode,
          abortedByUs: false,
          oversized: true,
        );
      }
      // 2xx headers landed: demand streaming may start (it
      // waited only for this, not the whole segment).
      download.noteHeaders(
        response.contentLength >= 0 ? response.contentLength : null,
      );
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(timing.stallTimeout)) {
        builder.add(chunk);
        // Tee to mpv immediately (v0.28.62 流式直通）.
        download.addChunk(
          chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
        );
        if (builder.length > capBytes) {
          // Past the ceiling: abort and fail without retry —
          // buffering further is the OOM path this guards.
          try {
            request?.abort();
          } catch (_) {}
          return (
            body: null,
            statusCode: response.statusCode,
            abortedByUs: false,
            oversized: true,
          );
        }
        if (sw.elapsed > timing.totalCap) {
          throw TimeoutException('segment total cap');
        }
      }
      final body = builder.takeBytes();
      sw.stop();
      _noteSegmentBytes(body.length);
      _noteDownload(
        body.length,
        sw.elapsedMilliseconds,
        concurrent: concurrent,
      );
      if (!closed) _putCache(key, body);
      return (
        body: body,
        statusCode: response.statusCode,
        abortedByUs: false,
        oversized: false,
      );
    } catch (_) {
      // Stall/timeout/socket: abort so the socket closes and a
      // retry (or the next prefetch) gets a fresh connection.
      // An abort we issued for seek/teardown also lands here;
      // closed/window checks in the caller suppress its retry.
      try {
        request?.abort();
      } catch (_) {}
      return (
        body: null,
        statusCode: null,
        abortedByUs: closed || _abortedKeys.remove(key),
        oversized: false,
      );
    } finally {
      _downloadsInFlight--;
    }
  }

  Future<void> _writeBytes(
    HttpRequest request,
    Uint8List body,
    Uri originUri,
  ) async {
    final range = parseHttpRange(
      request.headers.value(HttpHeaders.rangeHeader),
      body.length,
    );
    final start = range?.start ?? 0;
    final end = range == null ? body.length : range.end + 1;
    final slice = Uint8List.sublistView(body, start, end);
    request.response
      ..statusCode = range == null ? HttpStatus.ok : HttpStatus.partialContent
      ..headers.contentType = _contentTypeFor(originUri.path)
      ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..contentLength = slice.length;
    if (range != null) {
      request.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-${end - 1}/${body.length}',
      );
    }
    request.response.add(slice);
    await request.response.close();
  }

  // ---- Direct-file (mp4/mkv) Range streaming + block prefetch ----

  String _blockKey(int start) => 'file:$start';

  Future<void> serveFile(HttpRequest request) async {
    final total = _fileTotal;
    if (total == null) {
      request.response.statusCode = HttpStatus.badGateway;
      await request.response.close();
      return;
    }
    final range = parseHttpRange(
      request.headers.value(HttpHeaders.rangeHeader),
      total,
    );
    final start = range?.start ?? 0;
    final end = range?.end ?? total - 1;

    // Serve from a prefetched block when it covers the start offset.
    final blockStart = start - (start % HlsProxy.fileBlockBytes);
    final block = cache.get(_blockKey(blockStart));
    if (block != null && start - blockStart < block.length) {
      _hits++;
      final from = start - blockStart;
      final to = (end - blockStart + 1).clamp(from, block.length);
      final slice = Uint8List.sublistView(block, from, to);
      request.response
        ..statusCode = HttpStatus.partialContent
        ..headers.contentType = _fileContentType == null
            ? _contentTypeFor(origin.path)
            : ContentType.parse(_fileContentType!)
        ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${start + slice.length - 1}/$total',
        )
        ..contentLength = slice.length
        ..add(slice);
      await request.response.close();
      _scheduleFileBlocks(blockStart + HlsProxy.fileBlockBytes);
      return;
    }

    // Miss: stream the requested range through, teeing whole aligned
    // blocks into the cache for the next read/seek. The upstream
    // range is clamped to the demand window (v0.28.22 Range
    // 夹取）: mpv's open-ended read no longer pins one connection
    // to EOF while the prefetched blocks sit idle — the blocks
    // after the window download in parallel and mpv's next
    // range request hits them.
    _misses++;
    final upstreamEnd = clampFileDemandEnd(
      start: start,
      end: end,
      total: total,
    );
    final clamped = upstreamEnd < end;
    if (clamped) {
      final nextBlock =
          upstreamEnd -
          (upstreamEnd % HlsProxy.fileBlockBytes) +
          HlsProxy.fileBlockBytes;
      _scheduleFileBlocks(nextBlock);
    }
    HttpClientRequest? upstreamRequest;
    try {
      final (response, _) = await proxy
          .fetch(
            origin,
            headers,
            range: 'bytes=$start-$upstreamEnd',
            onRequest: (r) => upstreamRequest = r,
          )
          .timeout(const Duration(seconds: 15));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        await response.drain<void>().catchError((_) {});
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
        return;
      }
      // Some origins ignore Range and return 200 from byte 0; only
      // usable when mpv asked from 0. Otherwise fail so mpv retries
      // (it will fall back to its own direct handling on error).
      final upstreamStart = response.statusCode == HttpStatus.partialContent
          ? start
          : 0;
      if (upstreamStart != start) {
        try {
          upstreamRequest?.abort();
        } catch (_) {}
        unawaited(response.drain<void>().catchError((_) {}));
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
        return;
      }
      // Bytes we will actually serve: the clamped window, even
      // when the origin ignored Range (200 from 0) or overruns
      // the range it was asked for.
      final windowLength = upstreamEnd - start + 1;
      final length = response.contentLength;
      final servedLength = length > 0 && length < windowLength
          ? length
          : windowLength;
      request.response
        ..statusCode = HttpStatus.partialContent
        ..headers.contentType = _fileContentType == null
            ? _contentTypeFor(origin.path)
            : ContentType.parse(_fileContentType!)
        ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${start + servedLength - 1}/$total',
        )
        ..contentLength = servedLength;

      final sw = Stopwatch()..start();
      var received = 0;
      var offset = start;
      var teeBlockStart = -1;
      BytesBuilder? tee;
      var sinceFlush = 0;
      // Stall guard: a wedged upstream must fail the range read
      // (mpv retries) instead of hanging playback forever.
      await for (final rawChunk in response.timeout(
        const Duration(seconds: 10),
      )) {
        // Never serve past the clamped window (origin ignoring
        // Range / overrunning it): slice the final chunk and
        // stop pulling upstream.
        final room = servedLength - received;
        if (room <= 0) break;
        final chunk = rawChunk.length <= room
            ? rawChunk
            : Uint8List.sublistView(
                rawChunk is Uint8List ? rawChunk : Uint8List.fromList(rawChunk),
                0,
                room,
              );
        request.response.add(chunk);
        received += chunk.length;
        sinceFlush += chunk.length;
        if (sinceFlush >= 1024 * 1024) {
          sinceFlush = 0;
          await request.response.flush();
        }
        // Tee aligned whole blocks.
        var pos = 0;
        while (pos < chunk.length) {
          final abs = offset + pos;
          final aligned = abs - (abs % HlsProxy.fileBlockBytes);
          if (tee == null) {
            if (abs != aligned) {
              pos += aligned + HlsProxy.fileBlockBytes - abs;
              continue;
            }
            teeBlockStart = aligned;
            tee = BytesBuilder(copy: false);
          }
          final room = HlsProxy.fileBlockBytes - tee.length;
          final take = room < chunk.length - pos ? room : chunk.length - pos;
          tee.add(
            Uint8List.sublistView(
              chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
              pos,
              pos + take,
            ),
          );
          pos += take;
          if (tee.length >= HlsProxy.fileBlockBytes) {
            if (!closed) _putCache(_blockKey(teeBlockStart), tee.takeBytes());
            tee = null;
          }
        }
        offset += chunk.length;
        if (received >= servedLength) break;
      }
      if (received >= servedLength && clamped) {
        // Window served; stop the upstream pull (a 200-ignoring-
        // Range origin would otherwise keep sending to EOF).
        try {
          upstreamRequest?.abort();
        } catch (_) {}
      }
      // Tail block at EOF is cacheable even when short.
      if (tee != null && offset >= total && !closed) {
        _putCache(_blockKey(teeBlockStart), tee.takeBytes());
      }
      sw.stop();
      _noteDownload(received, sw.elapsedMilliseconds);
      await request.response.close();
      _scheduleFileBlocks(
        (start - (start % HlsProxy.fileBlockBytes)) + HlsProxy.fileBlockBytes,
      );
    } catch (_) {
      // Client went away (seek/close) or upstream died: stop pulling.
      try {
        upstreamRequest?.abort();
      } catch (_) {}
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  void _scheduleFileBlocks(int fromBlockStart) {
    if (closed || _fileTotal == null) return;
    for (var i = 0; i < _profile.filePrefetchBlocks; i++) {
      final start = fromBlockStart + i * HlsProxy.fileBlockBytes;
      if (start >= _fileTotal!) break;
      if (cache.contains(_blockKey(start)) ||
          _filePrefetchQueue.contains(start) ||
          _fileInflightRequests.containsKey(start)) {
        continue;
      }
      _filePrefetchQueue.add(start);
    }
    _pumpFilePrefetch();
  }

  void _pumpFilePrefetch() {
    final fileLimit = _demandServed > 0 ? _profile.filePrefetchBlocks : 1;
    while (_filePrefetchRunning < fileLimit &&
        _filePrefetchQueue.isNotEmpty &&
        !closed) {
      final start = _filePrefetchQueue.removeAt(0);
      if (cache.contains(_blockKey(start))) continue;
      _filePrefetchRunning++;
      unawaited(
        _fetchFileBlock(start).whenComplete(() {
          _filePrefetchRunning--;
          _pumpFilePrefetch();
        }),
      );
    }
  }

  Future<void> _fetchFileBlock(int start) async {
    final total = _fileTotal;
    if (total == null || start >= total) return;
    final end = (start + HlsProxy.fileBlockBytes - 1).clamp(0, total - 1);
    final sw = Stopwatch()..start();
    _downloadsInFlight++;
    final concurrent = _downloadsInFlight;
    HttpClientRequest? blockRequest;
    try {
      final (response, _) = await proxy
          .fetch(
            origin,
            headers,
            range: 'bytes=$start-$end',
            onRequest: (r) {
              blockRequest = r;
              _fileInflightRequests[start] = r;
            },
          )
          .timeout(const Duration(seconds: 30));
      if (response.statusCode != HttpStatus.partialContent &&
          !(response.statusCode == HttpStatus.ok && start == 0)) {
        await response.drain<void>().catchError((_) {});
        return;
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 8))) {
        builder.add(chunk);
        if (builder.length > HlsProxy.fileBlockBytes) {
          try {
            blockRequest?.abort();
          } catch (_) {}
          break;
        }
      }
      final body = builder.takeBytes();
      sw.stop();
      _noteDownload(
        body.length,
        sw.elapsedMilliseconds,
        concurrent: concurrent,
      );
      // Only cache complete blocks (or the short EOF tail).
      if (!closed &&
          (body.length == end - start + 1 || start + body.length >= total)) {
        _putCache(_blockKey(start), body);
      }
    } catch (_) {
      // Prefetch is best-effort; foreground read will retry upstream.
      // Abort frees the wedged socket for that retry.
      try {
        blockRequest?.abort();
      } catch (_) {}
    } finally {
      _downloadsInFlight--;
      _fileInflightRequests.remove(start);
    }
  }

  ContentType _contentTypeFor(String path) {
    final p = path.toLowerCase();
    if (p.endsWith('.ts')) return ContentType('video', 'mp2t');
    if (p.endsWith('.m4s') || p.endsWith('.mp4') || p.endsWith('.m4v')) {
      return ContentType('video', 'mp4');
    }
    if (p.endsWith('.mkv')) return ContentType('video', 'x-matroska');
    if (p.endsWith('.webm')) return ContentType('video', 'webm');
    if (p.endsWith('.aac')) return ContentType('audio', 'aac');
    if (p.endsWith('.mp3')) return ContentType('audio', 'mpeg');
    if (p.endsWith('.vtt')) return ContentType('text', 'vtt');
    if (p.endsWith('.key')) return ContentType.binary;
    return ContentType.binary;
  }

  @override
  String toString() => '_Session($id, $origin, ${_clock.elapsed})';
}
