import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:provider/provider.dart';

import '../app_state.dart';
import '../settings.dart';
import '../services/hls_proxy.dart';
import '../services/perf_profile.dart';
import '../theme.dart';

/// Card surface of the MochiPlay UI (v0.18 modern-soft).
///
/// White / #1E2024-family fill from the theme, 16dp corners, a
/// 0.5dp hairline outline and (outside 流畅模式) one soft shadow —
/// no coloured thick borders, no per-card BackdropFilter (cards
/// live in scrolling lists; blur per item was a scroll-jank
/// source). Glass/crystal keep a hint of translucency over the
/// backdrop; 流畅模式 makes every card fully opaque and flat.
class GlassCard extends StatelessWidget {
  const GlassCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),

    /// Kept for API compatibility. Non-pill radii are unified to
    /// [MochiRadius.card] (× the user's radiusScale); values >= 999
    /// still mean a pill.
    this.radius = MochiRadius.card,
    this.onTap,
    this.highlighted = false,
  });

  final Widget child;
  final EdgeInsets padding;
  final double radius;
  final VoidCallback? onTap;

  /// Selected/current card (v0.28.49): Netflix-red border so
  /// the active subscription source stands out in the list.
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    // select(): cards rebuild only when appearance settings change,
    // not on every AppState notify (refresh progress, health, …).
    final settings = context.select<AppState, AppSettings>((s) => s.settings);
    final smooth = smoothVisualsEnabled(settings);
    final pill = radius >= 999;
    final borderRadius = BorderRadius.circular(
      pill ? 999 : MochiRadius.card * settings.radiusScale,
    );
    final translucent =
        !smooth &&
        (settings.themeStyle == ThemeStyle.glass ||
            settings.themeStyle == ThemeStyle.crystal);
    // Near-opaque even when translucent so text always reads; the
    // user's bgOpacity only moves the last few percent.
    final surface = translucent
        ? theme.colorScheme.surface.withValues(
            alpha: 0.92 + settings.bgOpacity.clamp(0.0, 1.0) * 0.08,
          )
        : theme.colorScheme.surface;
    // v0.28.26 Netflix 风二：flat dark surface, hairline only —
    // no shadow, no gloss gradient (lists stay smooth).
    return ClipRRect(
      borderRadius: borderRadius,
      child: Material(
        color: surface,
        child: InkWell(
          onTap: onTap,
          child: Container(
            padding: padding,
            decoration: BoxDecoration(
              borderRadius: borderRadius,
              border: Border.all(
                color: highlighted
                    ? const Color(0xFFE50914)
                    : dark
                    ? MochiColors.hairlineDark
                    : MochiColors.hairlineLight,
                width: highlighted ? 1.6 : 0.5,
              ),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// Lightweight top-bar icon button (search / night toggle / site
/// search): a quiet white/#1E2024 tile with a hairline, 10dp
/// corners — visually coordinated with the floating bottom nav
/// instead of the old thick-bordered glass circles.
class MochiIconButton extends StatelessWidget {
  const MochiIconButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.tooltip,
    this.iconColor,
  });

  final IconData icon;
  final VoidCallback? onPressed;
  final String? tooltip;
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final button = Material(
      color: Colors.transparent,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MochiRadius.button),
      ),
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(MochiRadius.button),
        child: SizedBox(
          width: 40,
          height: 40,
          child: Icon(
            icon,
            size: 20,
            color: iconColor ?? theme.colorScheme.onSurface,
          ),
        ),
      ),
    );
    return tooltip == null ? button : Tooltip(message: tooltip!, child: button);
  }
}

/// Primary pill-free button: solid low-saturation accent, 10dp
/// corners, white semibold label. 流畅模式 drops the soft shadow.
class MochiButton extends StatelessWidget {
  const MochiButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.expand = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final bool expand;

  @override
  Widget build(BuildContext context) {
    final settings = context.select<AppState, AppSettings>((s) => s.settings);
    // Darkened 15% toward ink so the white label keeps >= 4.5
    // contrast on every accent (lightest: 灰玫瑰 at 4.28 raw).
    final accent = Color.lerp(settings.accentPair.$1, MochiColors.ink, 0.15)!;
    final enabled = onPressed != null;
    final button = Material(
      color: accent.withValues(alpha: enabled ? 1 : 0.45),
      borderRadius: BorderRadius.circular(MochiRadius.button),
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(MochiRadius.button),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
          child: Row(
            mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 18, color: Colors.white),
                const SizedBox(width: 7),
              ],
              Text(
                label,
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w600,
                  fontSize: 15,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return expand ? SizedBox(width: double.infinity, child: button) : button;
  }
}

/// Poster image with a soft gradient placeholder fallback.
/// 流畅模式: flat placeholder colour, no gradient.
/// Negative image cache (v0.28.36): a dead poster URL used to
/// re-request on every scroll pass / rebuild (Image.network
/// retries per mount), hammering dead hosts and flickering.
/// Failures are remembered for [posterNegativeTtl]; the
/// placeholder shows immediately instead.
const posterNegativeTtl = Duration(minutes: 10);
final Map<String, DateTime> _posterFailures = {};

bool posterRecentlyFailed(String url, {DateTime? now}) {
  final at = _posterFailures[url];
  if (at == null) return false;
  if ((now ?? DateTime.now()).difference(at) >= posterNegativeTtl) {
    _posterFailures.remove(url);
    return false;
  }
  return true;
}

void notePosterFailure(String url, {DateTime? now}) {
  _posterFailures[url] = now ?? DateTime.now();
  if (_posterFailures.length > 512) {
    final cutoff = (now ?? DateTime.now()).subtract(posterNegativeTtl);
    _posterFailures.removeWhere((_, at) => at.isBefore(cutoff));
    while (_posterFailures.length > 512) {
      _posterFailures.remove(_posterFailures.keys.first);
    }
  }
}

/// Poster download concurrency gate (v0.28.56): a fast scroll
/// used to fire every visible + cacheExtent poster at once,
/// competing with playback/detail traffic for sockets and
/// decode CPU. At most [PerfProfile.posterConcurrency]
/// network posters load at once; the rest show the placeholder
/// and start as slots free. Cache hits bypass the gate.
class PosterLoadGate {
  int _active = 0;
  final List<Completer<void>> _waiters = [];

  int get active => _active;
  int get waiting => _waiters.length;

  Future<void> acquire(int limit) {
    if (_active < limit) {
      _active++;
      return Future.value();
    }
    final c = Completer<void>();
    _waiters.add(c);
    return c.future;
  }

  void release() {
    if (_waiters.isNotEmpty) {
      // Hand the slot straight to the next waiter.
      _waiters.removeAt(0).complete();
    } else if (_active > 0) {
      _active--;
    }
  }

  /// Drop a queued waiter (widget disposed before its turn).
  /// Returns true when it was still queued.
  bool cancel(Completer<void> waiter) => _waiters.remove(waiter);
}

final posterLoadGate = PosterLoadGate();

/// Unified network scheduling (v0.28.61, GPT建议②): poster
/// downloads are the one network consumer that did not yield to
/// playback (screening/health already throttle on
/// playbackDemandActive, prefetch yields to demand). While mpv
/// is pulling segments, cap new poster starts at 2 so a grid
/// still mounted under the player cannot take sockets/pipe
/// from the stream; full concurrency returns when idle.
int posterLimitDuringPlayback({required int base, required bool playing}) =>
    playing && base > 2 ? 2 : base;

class PosterImage extends StatefulWidget {
  const PosterImage({
    super.key,
    required this.url,
    required this.title,
    this.decodeWidth = 360,
  });
  final String? url;
  final String title;

  /// Decode at display size (×~3 for DPR), not full poster size:
  /// small tiles pass ~144, hero banners ~900.
  final int decodeWidth;

  @override
  State<PosterImage> createState() => _PosterImageState();
}

class _PosterImageState extends State<PosterImage> {
  bool _slotHeld = false;
  bool _granted = false;
  Completer<void>? _waiter;

  /// Layout width (dp) from the last build, for decode sizing.
  double? _layoutWidthDp;

  /// Decode width (v0.28.57 海报解码降采样): sized from the
  /// actual layout width × DPR (quantized to 32px steps so
  /// small resizes don't mint new cache variants), clamped by
  /// both the caller's request and the tier cap. Previously
  /// every grid poster decoded at the tier cap (260/160) even
  /// when shown ~90dp wide, and small tiles at their fixed
  /// request regardless of DPR. Unknown layout (first frame,
  /// unbounded) falls back to the old fixed-request rule.
  int get _cacheWidth => PerfProfileService.instance.current.sizedDecodeWidth(
    requested: widget.decodeWidth,
    layoutWidthDp: _layoutWidthDp,
    devicePixelRatio: WidgetsBinding
        .instance
        .platformDispatcher
        .views
        .firstOrNull
        ?.devicePixelRatio,
  );

  ImageProvider get _provider =>
      ResizeImage(NetworkImage(widget.url!), width: _cacheWidth);

  bool get _needsNetwork {
    final url = widget.url;
    if (url == null || url.isEmpty) return false;
    if (posterRecentlyFailed(url)) return false;
    return !PaintingBinding.instance.imageCache.containsKey(_provider);
  }

  @override
  void initState() {
    super.initState();
    _requestSlot();
  }

  @override
  void didUpdateWidget(PosterImage old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url) {
      _releaseSlot();
      _granted = false;
      _requestSlot();
    }
  }

  void _requestSlot() {
    if (!_needsNetwork) {
      _granted = true;
      return;
    }
    final limit = posterLimitDuringPlayback(
      base: PerfProfileService.instance.current.posterConcurrency,
      playing: HlsProxy.instance.playbackDemandActive,
    );
    if (posterLoadGate.active < limit) {
      _slotHeld = true;
      _granted = true;
      // Take the slot synchronously via acquire's fast path.
      posterLoadGate.acquire(limit);
      return;
    }
    final waiter = Completer<void>();
    _waiter = waiter;
    posterLoadGate._waiters.add(waiter);
    waiter.future.then((_) {
      if (!mounted) {
        posterLoadGate.release();
        return;
      }
      setState(() {
        _slotHeld = true;
        _granted = true;
      });
    });
  }

  void _releaseSlot() {
    final waiter = _waiter;
    if (waiter != null) {
      posterLoadGate.cancel(waiter);
      _waiter = null;
    }
    if (_slotHeld) {
      _slotHeld = false;
      posterLoadGate.release();
    }
  }

  void _onLoaded() {
    // Release after the frame so the next poster starts
    // without rebuilding this one mid-build.
    WidgetsBinding.instance.addPostFrameCallback((_) => _releaseSlot());
  }

  @override
  void dispose() {
    _releaseSlot();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final smooth = context.select<AppState, bool>(
      (s) => smoothVisualsEnabled(s.settings),
    );
    final pair = MochiColors.pairFor(widget.title);
    final placeholder = DecoratedBox(
      decoration: BoxDecoration(
        color: smooth ? pair.$1 : null,
        gradient: smooth
            ? null
            : LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [pair.$1, pair.$2],
              ),
      ),
      child: Center(
        child: Text(
          widget.title.isEmpty ? 'M' : widget.title.characters.first,
          style: const TextStyle(
            fontSize: 36,
            fontWeight: FontWeight.w700,
            color: Colors.white,
          ),
        ),
      ),
    );
    if (widget.url == null || widget.url!.isEmpty) return placeholder;
    if (posterRecentlyFailed(widget.url!)) return placeholder;
    if (!_granted) return placeholder;
    return LayoutBuilder(
      builder: (context, constraints) {
        _layoutWidthDp = constraints.maxWidth;
        return Image(
          image: _provider,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          filterQuality: FilterQuality.low,
          errorBuilder: (_, _, _) {
            notePosterFailure(widget.url!);
            _onLoaded();
            return placeholder;
          },
          loadingBuilder: (context, child, progress) {
            if (progress == null) {
              _onLoaded();
              return child;
            }
            return placeholder;
          },
        );
      },
    );
  }
}

/// Dispose a dialog's [TextEditingController] only after the dialog
/// exit animation has finished. showDialog's future completes the
/// moment pop() is called, while the route is still animating out
/// and rebuilding its TextFields — disposing synchronously there
/// throws "used after being disposed" and cascades into framework
/// assertions (v0.10 crash). Capture the text first, then call this.
void disposeDialogController(TextEditingController controller) {
  // ignore: unawaited_futures
  Future<void>.delayed(const Duration(milliseconds: 600), controller.dispose);
}
