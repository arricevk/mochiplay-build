import 'dart:convert';
import 'dart:io';

/// Crash-loop breaker for risky third-party-code steps (v0.28.11).
///
/// Switching to a Guard jar site persists the pick *before* the
/// site loads (selectSite), and startup auto-loads the current
/// site / auto-refreshes stale sources. If the jar's native code
/// hard-crashes the process during that load, the next launch
/// repeats the exact same load and crashes again — the user log
/// showed startup breadcrumbs every 7-28s with nothing in between.
///
/// Before a risky step (site home load, source refresh) the caller
/// drops a small marker file (kind + id + display name + stage,
/// never credentials) and removes it when the step finishes,
/// however it finishes. A marker still present at startup means
/// the previous process died mid-step: AppState breadcrumbs it,
/// skips auto-repeating that exact step this session (suspect site
/// is not auto-loaded, suspect source is not auto-refreshed), and
/// the user can still trigger it manually — a manual pick clears
/// the suspicion.
class CrashMarker {
  CrashMarker._();

  /// kind: 'site' | 'source'. id: site key / source id.
  static File get _file =>
      File('${Directory.systemTemp.path}/mochiplay_risky_step.json');

  /// Test seam: point the marker at a temp file.
  static File? debugFileOverride;

  static File get file => debugFileOverride ?? _file;

  /// Record that [kind]/[id] ([name] for display) is about to run
  /// [stage]. Synchronous + flushed: the whole point is surviving
  /// a native crash microseconds later. Best-effort.
  static void begin(String kind, String id, String name, String stage) {
    try {
      file.writeAsStringSync(
        jsonEncode({
          'kind': kind,
          'id': id,
          'name': name,
          'stage': stage,
          'at': DateTime.now().toIso8601String(),
        }),
        flush: true,
      );
    } catch (_) {}
  }

  /// Update the stage of the in-flight step (same kind/id only, so
  /// a stale callback cannot relabel a newer step).
  static void stage(String kind, String id, String stage) {
    final current = peek();
    if (current == null || current.kind != kind || current.id != id) return;
    begin(kind, id, current.name, stage);
  }

  /// Step finished (success or handled failure): clear the marker
  /// if it still belongs to this step.
  static void end(String kind, String id) {
    try {
      final current = peek();
      if (current != null && current.kind == kind && current.id == id) {
        file.deleteSync();
      }
    } catch (_) {}
  }

  /// The leftover marker from a previous process, or null.
  static ({String kind, String id, String name, String stage, String at})?
  peek() {
    try {
      final f = file;
      if (!f.existsSync()) return null;
      final decoded = jsonDecode(f.readAsStringSync());
      if (decoded is! Map) return null;
      String s(String k) => decoded[k]?.toString() ?? '';
      if (s('kind').isEmpty || s('id').isEmpty) return null;
      return (
        kind: s('kind'),
        id: s('id'),
        name: s('name'),
        stage: s('stage'),
        at: s('at'),
      );
    } catch (_) {
      return null;
    }
  }

  /// Consume the leftover marker at startup (read + delete), so a
  /// later clean restart is not haunted by an old suspicion.
  static ({String kind, String id, String name, String stage, String at})?
  takeLeftover() {
    final leftover = peek();
    try {
      if (file.existsSync()) file.deleteSync();
    } catch (_) {}
    return leftover;
  }
}

