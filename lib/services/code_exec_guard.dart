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

  int _running = 0;
  int _runningBackground = 0;
  final List<_Waiter> _waiters = [];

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
  bool _canStart(bool background) {
    if (_running >= maxConcurrent) return false;
    if (!background) return true;
    // Background yields: never start while a user call waits,
    // and during screening hold at most the tightened cap so
    // the reserved slot stays free for the user.
    if (_interactiveWaiting) return false;
    return _runningBackground < _backgroundCap &&
        _running < _backgroundCap;
  }

  void _grant(_Waiter w) {
    w.granted = true;
    _running++;
    if (w.background) _runningBackground++;
    w.completer.complete();
  }

  /// Grant waiters while slots are free: interactive first
  /// (FIFO among themselves), then background.
  void _pump() {
    for (final background in [false, true]) {
      while (true) {
        final idx = _waiters.indexWhere((w) => w.background == background);
        if (idx < 0 || !_canStart(background)) break;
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
  Future<T> run<T>(Future<T> Function() body, {bool? background}) async {
    final bg = background ?? CodeExecGuards.inBackgroundZone;
    await _acquire(bg);
    try {
      return await body();
    } finally {
      _release(bg);
    }
  }

  Future<void> _acquire(bool background) async {
    if (_waiters.isEmpty && _canStart(background)) {
      _running++;
      if (background) _runningBackground++;
      return;
    }
    if (background && _waiters.length >= maxQueued) {
      throw Exception('$label 排队过多，请稍后再试（已限制并发以防闪退）');
    }
    final waiter = _Waiter(background: background);
    _waiters.add(waiter);
    _pump();
    if (waiter.granted) return;
    try {
      await waiter.completer.future.timeout(
        background ? acquireTimeout : interactiveAcquireTimeout,
        onTimeout: () {
          if (waiter.granted) _release(background);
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

  void _release(bool background) {
    if (_running > 0) _running--;
    if (background && _runningBackground > 0) _runningBackground--;
    _pump();
  }
}

/// Shared guards: one per engine so a hung jar cannot starve JS
/// sites and vice versa; combined worst case is 4 concurrent
/// third-party executions, 2 while screening (v0.25).
abstract final class CodeExecGuards {
  static final jar = CodeExecGuard(label: 'spider jar');
  static final drpy = CodeExecGuard(label: 'drpy JS');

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
  _Waiter({required this.background});
  final bool background;
  final completer = Completer<void>();
  bool granted = false;
}
