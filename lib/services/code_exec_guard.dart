import 'dart:async';

/// Concurrency guard for third-party code execution (spider jar /
/// drpy JS), v0.22 crash protection.
///
/// Since v0.21 jar/JS support defaults ON with no per-site
/// confirmation, batch paths that used to skip locked sites now
/// execute them: screening runs up to 16 sites at once, 测速 up to
/// 120 targets. Sixteen jars (unbounded native thread pool) or a
/// queue of WebView sessions running arbitrary code at once is a
/// memory/CPU crash amplifier on low-end phones — one bad jar can
/// take the process down while fifteen others pile on.
///
/// This semaphore caps concurrent executions per engine (2),
/// bounds the wait queue, and times out waiting: a caller whose
/// own deadline already passed (screening stage cap) must not
/// execute stale code later when a slot frees. Interactive single
/// -site use is unaffected (it is normally the only caller).
///
/// v0.27 （jar 正忙根治）: the queue used to be plain FIFO with
/// one 12s acquire timeout for everyone. During screening the
/// cap is 1 and dozens of screening waiters sit ahead, each jar
/// call taking up to ~20s — a user tapping a site (detail/play)
/// queued behind all of them and threw 「spider jar 正忙」 even
/// though the site itself was fine (user log 18:03/18:14, 咕噜
/// site playable in other players). Now callers are split by
/// priority: background work （梳理/测速， marked via
/// [CodeExecGuards.runBackground] zone) may hold at most the
/// screening cap (1) and yields the queue; interactive calls
/// jump ahead of every background waiter, may use the reserved
/// second slot while screening runs, and wait up to
/// [interactiveAcquireTimeout] instead of erroring at 12s. A
/// running background execution is never preempted mid-call
/// (native jar code cannot be safely interrupted) — it just
/// cannot block the user beyond its own single call, and no
/// further background call starts while an interactive waiter
/// is pending.
///
/// v0.25 （梳理闪退审计）: during a screening run the cap tightens
/// to 1 per engine ([CodeExecGuards.beginScreening]). Screening
/// already stacks quick/deep workers, resident catalog + verdicts,
/// image/proxy caches and checkpoint encoding; 2 jar + 2 drpy
/// executions (each may hold an 8M-char result plus native
/// thread/WebView state) on top of that was the largest single
/// controllable peak. Serialising third-party code while
/// screening trades deep-phase throughput on jar/JS-heavy
/// sources for headroom — queued sites that outwait their probe
/// cap land as 待测 (never removed), so the cost is a re-check,
/// not a wrong verdict.
class CodeExecGuard {
  CodeExecGuard({
    required this.label,
    this.maxConcurrent = 2,
    this.maxQueued = 32,
    this.acquireTimeout = const Duration(seconds: 12),
    this.interactiveAcquireTimeout = const Duration(seconds: 45),
    this.interactivePause = Duration.zero,
    this.maxBackgroundQueued,
  });

  /// Human label for error messages, e.g. `spider jar`.
  final String label;
  final int maxConcurrent;
  final int maxQueued;
  final Duration acquireTimeout;

  /// How long a user-initiated call waits for a slot (v0.27).
  /// Long enough to outlast one running background jar call;
  /// the user sees the normal loading state, not 「正忙」.
  final Duration interactiveAcquireTimeout;

  /// v0.28.35: after an interactive call finishes, background
  /// work stays paused this long. A tap usually leads to another
  /// tap (detail -> play -> switch line); restarting a serial
  /// Guard preload chain in between was the ANR suspect in the
  /// 12:45 log (background home/category calls + pan-channels
  /// full rewrites while 获取播放地址 was up).
  final Duration interactivePause;

  /// Cap on queued background waiters (null = [maxQueued]).
  /// Excess background work is dropped, never queued stale.
  final int? maxBackgroundQueued;

  int _running = 0;
  int _runningBackground = 0;
  int _runningInteractive = 0;
  DateTime? _lastInteractiveEnd;
  Timer? _pauseTimer;
  final List<_Waiter> _waiters = [];

  /// Keys (jar identities) with an execution in flight (v0.28.11).
  /// Two calls into the SAME Guard jar must never run at once:
  /// they share one shell, one Init and one native decryptor, and
  /// concurrent homeContent/Init from a site switch + picker
  /// retest/screening is the prime suspect for the switch-source
  /// native crash loop. Different jars may still run in parallel
  /// up to the cap.
  final Set<String> _runningKeys = {};

  /// Temporary tighter cap while screening runs (v0.25); null =
  /// the normal [maxConcurrent]. Lowering it never preempts a
  /// running execution — new acquires simply wait until the
  /// running count drops below the tighter cap. Raising it
  /// (screening end) immediately grants queued waiters.
  int? _screeningLimit;

  int get running => _running;
  int get queued => _waiters.length;

  /// Cap actually enforced right now.
  int get effectiveMaxConcurrent {
    final limit = _screeningLimit;
    if (limit == null) return maxConcurrent;
    return limit < maxConcurrent ? limit : maxConcurrent;
  }

  bool get screeningLimited => _screeningLimit != null;

  /// Tighten (or, with null, restore) the concurrency cap.
  void setScreeningLimit(int? limit) {
    _screeningLimit = limit?.clamp(1, maxConcurrent);
    _pump();
  }

  /// Background executions allowed right now: the screening cap
  /// while screening, otherwise all but the reserved slot is
  /// only enforced via queue priority (background may still use
  /// both slots when no user call is waiting).
  int get _backgroundCap => _screeningLimit ?? maxConcurrent;

  bool get _interactiveWaiting => _waiters.any((w) => !w.background);

  /// Can a waiter of this priority start now?
  bool _canStart(bool background, [String? key]) {
    if (_running >= maxConcurrent) return false;
    if (key != null && _runningKeys.contains(key)) return false;
    if (!background) return true;
    // Background yields: never start while a user call waits
    // or runs, nor during the post-interaction pause, and
    // during screening hold at most the tightened cap so the
    // reserved slot stays free for the user.
    if (_interactiveWaiting || _runningInteractive > 0) return false;
    final lastEnd = _lastInteractiveEnd;
    if (interactivePause > Duration.zero &&
        lastEnd != null &&
        DateTime.now().difference(lastEnd) < interactivePause) {
      return false;
    }
    return _runningBackground < _backgroundCap &&
        _running < _backgroundCap;
  }

  void _grant(_Waiter w) {
    w.granted = true;
    _running++;
    if (w.background) {
      _runningBackground++;
    } else {
      _runningInteractive++;
    }
    if (w.key != null) _runningKeys.add(w.key!);
    w.completer.complete();
  }

  /// Grant waiters while slots are free: interactive first
  /// (FIFO among themselves), then background.
  void _pump() {
    for (final background in [false, true]) {
      while (true) {
        final idx = _waiters.indexWhere(
          (w) => w.background == background && _canStart(background, w.key),
        );
        if (idx < 0) break;
        final next = _waiters.removeAt(idx);
        if (next.completer.isCompleted) continue;
        _grant(next);
      }
    }
  }

  /// Run [body] holding a slot. [background] defaults to the
  /// zone marker set by [CodeExecGuards.runBackground]
  /// （梳理/测速）; everything else is a user-initiated call and
  /// gets priority. Throws a readable [Exception] when the
  /// queue is full (background only) or no slot frees within
  /// the priority's acquire timeout — the body is NOT run.
  /// [key] serialises executions sharing one third-party runtime
  /// (one spider jar): a keyed call never overlaps another call
  /// with the same key, whatever the priorities; interactive
  /// waiters still jump ahead of background waiters for the key.
  Future<T> run<T>(
    Future<T> Function() body, {
    bool? background,
    String? key,
    int? epoch,
  }) async {
    final bg = background ?? CodeExecGuards.inBackgroundZone;
    await _acquire(bg, key, epoch);
    try {
      return await body();
    } finally {
      _release(bg, key);
    }
  }

  /// Drop queued waiters captured under a superseded epoch
  /// (v0.28.17 switch cancellation). Running executions and
  /// background waiters (epoch null) are untouched.
  void dropStaleWaiters() {
    final stale = _waiters
        .where((w) => w.epoch != null && w.epoch != CodeExecGuards.jarEpoch)
        .toList();
    for (final w in stale) {
      _waiters.remove(w);
      if (!w.completer.isCompleted) {
        w.completer.completeError(const StaleSpiderCallException());
      }
    }
    if (stale.isNotEmpty) _pump();
  }

  Future<void> _acquire(bool background, String? key, [int? epoch]) async {
    if (_waiters.isEmpty && _canStart(background, key)) {
      _running++;
      if (background) {
        _runningBackground++;
      } else {
        _runningInteractive++;
      }
      if (key != null) _runningKeys.add(key);
      return;
    }
    if (background &&
        _waiters.where((w) => w.background).length >=
            (maxBackgroundQueued ?? maxQueued)) {
      throw Exception('$label 排队过多，请稍后再试（已限制并发以防闪退）');
    }
    final waiter = _Waiter(background: background, key: key, epoch: epoch);
    _waiters.add(waiter);
    _pump();
    if (waiter.granted) return;
    try {
      await waiter.completer.future.timeout(
        background ? acquireTimeout : interactiveAcquireTimeout,
        onTimeout: () {
          if (waiter.granted) _release(background, key);
          throw TimeoutException('acquire');
        },
      );
    } on TimeoutException {
      _waiters.remove(waiter);
      _pump();
      throw Exception(
        background
            ? '$label 正忙（其它站点执行中），请稍后再试'
            : '$label 长时间无响应，请稍后再试',
      );
    }
  }

  void _release(bool background, [String? key]) {
    if (_running > 0) _running--;
    if (background) {
      if (_runningBackground > 0) _runningBackground--;
    } else {
      if (_runningInteractive > 0) _runningInteractive--;
      _lastInteractiveEnd = DateTime.now();
      if (interactivePause > Duration.zero &&
          _waiters.any((w) => w.background)) {
        _pauseTimer?.cancel();
        _pauseTimer = Timer(interactivePause, _pump);
      }
    }
    if (key != null) _runningKeys.remove(key);
    _pump();
  }
}

/// Thrown when a queued interactive jar call is superseded by a
/// site/warehouse switch before it starts (v0.28.17). The body
/// never ran, so callers can treat it as a silent discard.
class StaleSpiderCallException implements Exception {
  const StaleSpiderCallException();
  @override
  String toString() => 'spider 调用已被切源取消';
}

/// Shared guards: one per engine so a hung jar cannot starve JS
/// sites and vice versa.
///
/// v0.28.17: jar cap is 1 GLOBALLY, not per jar. The v0.28.16
/// device log crashed with no pan login at all while
/// PanConfig/MyPan/BiliYs/AiNewHuaJuan home/category/detail/
/// search calls overlapped across sites — Guard shells share
/// statics/native decryptor state beyond one jar file, so
/// cross-site parallelism is itself the crash surface.
/// Interactive calls still jump the background queue; they just
/// never overlap each other. drpy stays 2 (WebView sessions are
/// isolated processes; no crash evidence against it).
abstract final class CodeExecGuards {
  static final jar = CodeExecGuard(
    label: 'spider jar',
    maxConcurrent: 1,
    // v0.28.23: queued background work gives up after 6s instead
    // of piling stale site probes ahead of the user.
    acquireTimeout: Duration(seconds: 6),
    // v0.28.35: background Guard preload/screening pauses while
    // the user interacts and for 4s after; at most 8 background
    // calls queue (the rest drop as stale instead of forming a
    // serial home/category chain behind 获取播放地址).
    interactivePause: Duration(seconds: 4),
    maxBackgroundQueued: 8,
  );
  static final drpy = CodeExecGuard(label: 'drpy JS');

  /// Interactive jar epoch (v0.28.17): bumped on site/warehouse
  /// switch. Queued interactive calls captured under an older
  /// epoch are dropped before they start instead of executing
  /// stale site code after the switch; a call already running
  /// native code cannot be interrupted and finishes (its result
  /// is discarded by the caller's generation check).
  static int _jarEpoch = 0;
  static int get jarEpoch => _jarEpoch;
  static void bumpJarEpoch() {
    _jarEpoch++;
    jar.dropStaleWaiters();
  }

  static int _screeningDepth = 0;

  static const _backgroundZoneKey = #mochiplayCodeExecBackground;

  /// True inside [runBackground] （梳理/测速 call trees). Zone
  /// values follow the async call tree, so user actions taken
  /// while screening runs — outside that tree — stay
  /// interactive without threading a flag through every
  /// engine/client layer.
  static bool get inBackgroundZone =>
      Zone.current[_backgroundZoneKey] == true;

  /// Mark [body]'s whole async tree as background code
  /// execution: jar/JS calls inside yield to user calls.
  static Future<T> runBackground<T>(Future<T> Function() body) =>
      runZoned(body, zoneValues: {_backgroundZoneKey: true});

  /// True while at least one screening run holds the tightened
  /// caps. Refcounted: a 测速 batch overlapping a 梳理 run must
  /// not restore full concurrency when it finishes first.
  static bool get screeningActive => _screeningDepth > 0;

  /// Enter screening memory downgrade: 1 jar + 1 drpy execution
  /// at a time. Pair every call with [endScreening].
  static void beginScreening() {
    _screeningDepth++;
    jar.setScreeningLimit(1);
    drpy.setScreeningLimit(1);
  }

  static void endScreening() {
    if (_screeningDepth > 0) _screeningDepth--;
    if (_screeningDepth == 0) {
      jar.setScreeningLimit(null);
      drpy.setScreeningLimit(null);
    }
  }
}

class _Waiter {
  _Waiter({required this.background, this.key, this.epoch});
  final bool background;
  final String? key;
  final int? epoch;
  final completer = Completer<void>();
  bool granted = false;
}
