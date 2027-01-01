import 'error_log.dart';

/// Startup stage timestamps (v0.28.62 起播下坠排查）.
///
/// Six points per open, written to the exportable error log as
/// `startup-trace seq=N stage=X t=<ms since tap>`:
/// tap（点播）→ prepare-done → mpv-open → first-seg-first-byte
/// → first-seg-complete → first-frame. One log export then shows
/// which stage ate the startup wait instead of guessing from the
/// speed curve. Each stage logs at most once per open sequence,
/// and marks after 60s are dropped (steady playback must not
/// keep writing). No URLs/headers — stage + elapsed only.
class StartupTrace {
  static Stopwatch? _clock;
  static int _seq = -1;
  static final Set<String> _marked = {};

  /// Test seam: capture lines instead of writing the log file.
  static void Function(String line)? debugSink;

  static void begin(int seq) {
    _seq = seq;
    _marked.clear();
    _clock = Stopwatch()..start();
    mark('tap');
  }

  static void mark(String stage, {String detail = ''}) {
    final clock = _clock;
    if (clock == null) return;
    final t = clock.elapsedMilliseconds;
    if (t > 60000) return;
    if (!_marked.add(stage)) return;
    final line =
        'seq=$_seq stage=$stage t=${t}ms'
        '${detail.isEmpty ? '' : ' $detail'}';
    final sink = debugSink;
    if (sink != null) {
      sink(line);
    } else {
      ErrorLog.breadcrumb('startup-trace', line);
    }
  }

  static void resetForTesting() {
    _clock = null;
    _seq = -1;
    _marked.clear();
    debugSink = null;
  }
}
