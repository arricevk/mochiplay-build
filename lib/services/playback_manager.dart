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

  bool get hasActive => _activeToken != null;
  int get generation => _generation;

  bool isActive(Object? token) =>
      token != null && identical(token, _activeToken);

  /// Become the single active player. The previously active player
  /// (if any, and if it is not [token] itself) is stopped via its
  /// registered callback first; a hanging stop is timed out so the
  /// new page never waits forever on a wedged native player.
  Future<Object> acquire({required Future<void> Function() onStop}) async {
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
  Future<void> stopActive() async {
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
