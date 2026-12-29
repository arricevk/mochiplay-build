import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../theme.dart';

/// Cancellable 获取播放地址 dialog (v0.28.29 ANR fix; compact
/// translucent black/red Netflix card, elapsed-seconds readout).
///
/// The old dialog was `barrierDismissible: false` with no cancel
/// affordance: while a spider detail call hung (native timeout
/// 30s), the user could not dismiss it, the back key did nothing
/// useful, and the frozen spinner read as an app ANR.
///
/// Semantics:
/// - Shows the dialog and waits one frame ([WidgetsBinding
///   .endOfFrame]) before invoking [task], so the dialog paints
///   before any synchronous work inside the task (pan credential
///   sync / spider call setup) can block the UI isolate.
/// - 取消 button and system back (PopScope) close ONLY the
///   dialog; the page underneath is never popped.
/// - Cancelling returns null immediately; the underlying task
///   keeps running in the background (a native spider call cannot
///   be aborted) but its result/error is discarded by the caller.
///   For detail resolves the late result still lands in
///   AppState's detail cache, so re-tapping the same entry opens
///   instantly instead of queueing a second spider call.
/// - A task error is rethrown only when not cancelled.
Future<T?> showCancellableResolveDialog<T>(
  BuildContext context, {
  required String label,
  required Future<T> Function() task,
}) async {
  var cancelled = false;
  var dialogOpen = true;
  BuildContext? dialogContext;
  final cancelSignal = Completer<void>();

  void closeDialog() {
    if (!dialogOpen) return;
    dialogOpen = false;
    final ctx = dialogContext;
    if (ctx != null && ctx.mounted) {
      Navigator.of(ctx).pop();
    }
  }

  void cancel() {
    if (cancelled) return;
    cancelled = true;
    if (!cancelSignal.isCompleted) cancelSignal.complete();
    closeDialog();
  }

  final dialogFuture = showDialog<void>(
    context: context,
    barrierDismissible: false,
    barrierColor: Colors.black.withValues(alpha: 0.45),
    builder: (ctx) {
      dialogContext = ctx;
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          // Back key: cancel the wait, never pop the page below.
          if (!didPop) cancel();
        },
        child: _ResolveCard(label: label, onCancel: cancel),
      );
    },
  );
  // If the dialog route is dismissed by any other path, treat it
  // as cancelled so a late task result is discarded instead of
  // navigating from a page the user already left.
  dialogFuture.then((_) {
    if (dialogOpen) {
      dialogOpen = false;
      cancelled = true;
    }
  });

  // Let the dialog paint its first frame before the task's
  // synchronous prologue runs.
  await WidgetsBinding.instance.endOfFrame;
  if (cancelled) return null;

  // Race the task against cancellation so the caller unblocks
  // the moment the user cancels; the task itself keeps running
  // in the background and its late result/error is discarded
  // (the error branch is consumed here, never unhandled).
  final taskFuture = task();
  final outcome = await Future.any<Object?>([
    taskFuture.then<Object?>(
      (value) => (value: value, error: null),
      onError: (Object e) => (value: null, error: e),
    ),
    cancelSignal.future.then<Object?>((_) => null),
  ]);
  if (cancelled || outcome == null) return null;
  closeDialog();
  final record = outcome as ({Object? value, Object? error});
  if (record.error != null) throw record.error!;
  return record.value as T;
}

/// Small centred translucent black card, Netflix red spinner:
/// title, 已等待秒数 (ticks once a second so a slow site reads as
/// progressing, not frozen), and a small pill 取消 button.
class _ResolveCard extends StatefulWidget {
  const _ResolveCard({required this.label, required this.onCancel});

  final String label;
  final VoidCallback onCancel;

  @override
  State<_ResolveCard> createState() => _ResolveCardState();
}

class _ResolveCardState extends State<_ResolveCard> {
  final Stopwatch _elapsed = Stopwatch()..start();
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _elapsed.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final seconds = _elapsed.elapsed.inSeconds;
    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24),
      child: Center(
        child: Container(
          width: 232,
          padding: const EdgeInsets.fromLTRB(20, 22, 20, 16),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.82),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: MochiColors.netflixRed.withValues(alpha: 0.35),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.5),
                blurRadius: 24,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 36,
                height: 36,
                child: CircularProgressIndicator(
                  strokeWidth: 3.5,
                  color: MochiColors.netflixRed,
                  backgroundColor: Color(0x1FFFFFFF),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                widget.label,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                seconds >= 8 ? '已等待 $seconds 秒 · 站点较慢，可取消换站' : '已等待 $seconds 秒',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.65),
                  fontSize: 12,
                ),
              ),
              const SizedBox(height: 14),
              TextButton(
                onPressed: widget.onCancel,
                style: TextButton.styleFrom(
                  foregroundColor: Colors.white.withValues(alpha: 0.85),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 6,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  side: BorderSide(color: Colors.white.withValues(alpha: 0.25)),
                  shape: const StadiumBorder(),
                ),
                child: const Text('取消', style: TextStyle(fontSize: 13)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
