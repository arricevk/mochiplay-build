import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// Cancellable 获取播放地址 dialog (v0.28.29 ANR fix).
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
///   be aborted) but its result/error is discarded.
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
    builder: (ctx) {
      dialogContext = ctx;
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          // Back key: cancel the wait, never pop the page below.
          if (!didPop) cancel();
        },
        child: AlertDialog(
          content: Row(
            children: [
              const CircularProgressIndicator(),
              const SizedBox(width: 16),
              Expanded(child: Text(label)),
            ],
          ),
          actions: [TextButton(onPressed: cancel, child: const Text('取消'))],
        ),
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
