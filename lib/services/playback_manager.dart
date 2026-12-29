import 'dart:async';

import 'package:media_kit/media_kit.dart';

/// Global single-active-player registry (v0.8 anti-串音).
///
/// Root cause of the old bug: exiting a PlayerPage only fired an
/// un-awaited `_player.dispose()` without stopping first, and route
/// transitions (pushReplacement channel switch, pop-then-tap-live)
/// create the next page before the old one is disposed — so two
/// libmpv instances could be audible at once.
///
/// Every PlayerPage must [acquire] before opening media. Acquiring
/// silences + stops + disposes whatever player was active before,
/// even if its page is still mounted (mid route transition). The
/// returned token identifies the owner: a superseded page's late
/// dispose / error-retry checks [isActive] and must not reopen or
/// stop the new owner's player.
class PlaybackManager {
  PlaybackManager._();
  static final PlaybackManager instance = PlaybackManager._();

  /// Test-only fresh instance (the app always uses [instance]).
  factory PlaybackManager.forTest() = PlaybackManager._;

  Object? _activeToken;
  Future<void> Function()? _stopActive;
  int _generation = 0;

  /// Serialises acquire/stopActive (v0.28.36): two pages racing
  /// to acquire both stopped the previous owner and the loser
  /// could install its token after the winner, leaving the
  /// audible player registered as superseded (or vice versa).
  Future<void> _acquireChain = Future.value();

  Future<T> _serialised<T>(Future<T> Function() body) {
    final run = _acquireChain.then((_) => body());
    _acquireChain = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  bool get hasActive => _activeToken != null;
  int get generation => _generation;

  bool isActive(Object? token) =>
      token != null && identical(token, _activeToken);

  /// Become the single active player. The previously active player
  /// (if any, and if it is not [token] itself) is stopped via its
  /// registered callback first; a hanging stop is timed out so the
  /// new page never waits forever on a wedged native player.
  Future<Object> acquire({required Future<void> Function() onStop}) =>
      _serialised(() => _acquire(onStop: onStop));

  Future<Object> _acquire({required Future<void> Function() onStop}) async {
    final previousStop = _stopActive;
    // Clear ownership BEFORE stopping: the old page's stream
    // listeners (error/playing) fire during stop and must already
    // see themselves as superseded so they don't auto-retry/reopen.
    _activeToken = null;
    _stopActive = null;
    _generation++;
    if (previousStop != null) {
      try {
        await previousStop().timeout(const Duration(seconds: 3));
      } catch (_) {
        // Old player wedged or already disposed; new playback wins.
      }
    }
    final token = Object();
    _activeToken = token;
    _stopActive = onStop;
    return token;
  }

  /// Release ownership. Only clears the registry when [token] is
  /// still the active one — a superseded page disposing late must
  /// not unregister (or stop) its successor. Does not invoke the
  /// stop callback; the owner silences its own player in dispose.
  void release(Object? token) {
    if (isActive(token)) {
      _activeToken = null;
      _stopActive = null;
      _generation++;
    }
  }

  /// Stop whoever is active (app lifecycle / tab switch safety net).
  Future<void> stopActive() => _serialised(_stopActiveNow);

  Future<void> _stopActiveNow() async {
    final stop = _stopActive;
    _activeToken = null;
    _stopActive = null;
    _generation++;
    if (stop == null) return;
    try {
      await stop().timeout(const Duration(seconds: 3));
    } catch (_) {}
  }

  /// Anti-串音 insurance for one player: mute first (instant
  /// silence even if pause/stop lag natively), then pause, then
  /// stop. Each step is best-effort and time-boxed; order matters.
  static Future<void> silence(Player player) async {
    Future<void> step(Future<void> Function() fn) async {
      try {
        await fn().timeout(const Duration(seconds: 2));
      } catch (_) {}
    }

    await step(() => player.setVolume(0));
    await step(player.pause);
    await step(player.stop);
  }

  /// Silence then dispose, strictly in that order.
  static Future<void> silenceAndDispose(Player player) async {
    await silence(player);
    try {
      await player.dispose().timeout(const Duration(seconds: 3));
    } catch (_) {}
  }
}

/// Serial mpv operation queue (v0.28.36).
///
/// media_kit forwards each call to libmpv immediately; a seek
/// burst (scrub / ±10s double-taps / skip-mark 微调) plus a
/// pause/play toggle could land on the demuxer out of order or
/// pile onto a window still rebuilding from the previous seek.
/// Ops run one at a time in issue order; a pending op with the
/// same [coalesceKey] is replaced by the newest (only the final
/// seek/volume/rate of a burst matters), while keyless ops
/// (play/pause) always run. A failing op never breaks the queue.
class MpvOpQueue {
  final List<({String? key, Future<void> Function() op})> _pending = [];
  bool _running = false;

  int get pendingCount => _pending.length;
  bool get isRunning => _running;

  void enqueue(Future<void> Function() op, {String? coalesceKey}) {
    if (coalesceKey != null) {
      _pending.removeWhere((e) => e.key == coalesceKey);
    }
    _pending.add((key: coalesceKey, op: op));
    if (!_running) {
      _running = true;
      // ignore: unawaited_futures
      _drain();
    }
  }

  Future<void> _drain() async {
    while (_pending.isNotEmpty) {
      final next = _pending.removeAt(0);
      try {
        await next.op();
      } catch (_) {
        // Callers log their own failures; the queue must go on.
      }
    }
    _running = false;
  }

  /// Drop queued (not yet running) ops — episode switch / dispose.
  void clear() => _pending.clear();
}
