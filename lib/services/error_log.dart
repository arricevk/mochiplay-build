import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Local crash/error log, viewable + exportable in settings.
///
/// 落盘： appended (flushed) to `mochiplay_errors.log` in the
/// app-private temp/cache dir on every uncaught error (main wires
/// FlutterError / PlatformDispatcher / zone errors here), capped at
/// ~256 KiB by keeping the newest half. Export/share go through the
/// SAF channel `mochiplay/saf_file` (MainActivity):
/// - `createDocument {fileName, mimeType, text}` → bool saved
///   (ACTION_CREATE_DOCUMENT; false = user cancelled)
/// - `shareText {title, text}` → bool (ACTION_SEND chooser)
/// The same channel backs config JSON file export/import in
/// settings, so large payloads never ride the clipboard.
class ErrorLog {
  /// Secret redaction (v0.28.36): exception strings routinely
  /// embed request headers / signed URLs / pan tokens, and the
  /// log is exportable/shareable from settings. Applied to
  /// every record + breadcrumb before it touches disk.
  static String redactSecrets(String text) {
    var out = text;
    // Bearer / Basic first: `Authorization=Bearer <token>` would
    // otherwise redact only the word Bearer and leave the token.
    out = out.replaceAllMapped(
      RegExp(r'\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{8,}'),
      (m) => '${m.group(1)} <redacted>',
    );
    // key=value / key: value credential pairs.
    out = out.replaceAllMapped(
      RegExp(
        r'\b(cookie|authorization|token|access_token|refresh_token|password|passwd|secret|api[_-]?key|sessionid|__puus|__pus)\b(\s*[:=]\s*)([^\s;,&\]]+)',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}${m.group(2)}<redacted:${m.group(3)!.length}>',
    );
    // 139 pc:account:token shape.
    out = out.replaceAllMapped(
      RegExp(r'\b(pc|mobile):(\d{5,}):([^\s;,&\]]+)'),
      (m) => '${m.group(1)}:${m.group(2)}:<redacted>',
    );
    // Signed URL query values.
    out = out.replaceAllMapped(
      RegExp(
        r'([?&](?:token|sign|signature|auth|key|pwd|password|access_token)=)([^&\s]+)',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}<redacted>',
    );
    return out;
  }

  static const _safChannel = MethodChannel('mochiplay/saf_file');
  static const _appInfoChannel = MethodChannel('mochiplay/app_info');

  /// Same-kind throttle (v0.24): a render-loop FlutterError used
  /// to flood the log (and disk) with hundreds of identical
  /// entries, evicting the actually-useful first crash. One
  /// entry per kind per [throttleWindow]; suppressed repeats are
  /// counted and noted on the next recorded entry.
  static const throttleWindow = Duration(seconds: 10);
  static final _lastRecordedAt = <String, DateTime>{};
  static final _suppressed = <String, int>{};

  @visibleForTesting
  static void resetThrottleForTesting() {
    _lastRecordedAt.clear();
    _suppressed.clear();
  }

  /// True when [kind] may be recorded at [now] (and marks it);
  /// false inside the throttle window (counted as suppressed).
  @visibleForTesting
  static bool claimRecordSlot(String kind, DateTime now) {
    final last = _lastRecordedAt[kind];
    if (last != null && now.difference(last) < throttleWindow) {
      _suppressed[kind] = (_suppressed[kind] ?? 0) + 1;
      return false;
    }
    _lastRecordedAt[kind] = now;
    return true;
  }

  static File get _file =>
      File('${Directory.systemTemp.path}/mochiplay_errors.log');

  /// Native crash/exit log location (v0.28.17): MainActivity's
  /// UncaughtExceptionHandler + PreviousExit writer append to
  /// `cacheDir/mochiplay_errors.log`, but Dart's
  /// Directory.systemTemp is `code_cache` on Android — the same
  /// path-class mismatch that hid pan_sync.json until v0.28.14.
  /// Native crash traces therefore never reached the log the
  /// user exports. Derive the sibling cache dir and merge.
  static File? get nativeCrashFile {
    final temp = Directory.systemTemp.path;
    if (!temp.endsWith('/code_cache')) return null;
    return File(
      '${temp.substring(0, temp.length - 'code_cache'.length)}'
      'cache/mochiplay_errors.log',
    );
  }

  /// Test seam for [nativeCrashFile].
  static File? debugNativeCrashFileOverride;

  /// Merge any native-side crash/exit entries into the main log
  /// (synchronous, startup): appends them under a marker and
  /// truncates the native file so each crash is reported once.
  /// Returns the merged text ('' when nothing pending).
  static String mergeNativeCrashLog() {
    try {
      final native = debugNativeCrashFileOverride ?? nativeCrashFile;
      if (native == null || !native.existsSync()) return '';
      final text = native.readAsStringSync().trim();
      if (text.isEmpty) return '';
      final capped = text.length > 16384
          ? text.substring(text.length - 16384)
          : text;
      breadcrumb('native-crash-merged', '\n$capped');
      native.writeAsStringSync('', flush: true);
      return capped;
    } catch (_) {
      return '';
    }
  }

  /// Synchronous crash record (v0.28.17): async [record] may
  /// never flush before the process dies, so uncaught-error
  /// handlers breadcrumb synchronously first (bounded stack),
  /// then record async for the full entry.
  static void recordSync(String kind, Object e, StackTrace? st) {
    var detail = '$e';
    if (st != null) {
      final lines = st.toString().split('\n').take(12).join('\n');
      detail = '$detail\n$lines';
    }
    if (detail.length > 2048) detail = detail.substring(0, 2048);
    breadcrumb('uncaught-$kind', detail);
  }

  /// On-disk location (shown in settings for transparency).
  static String get filePath => _file.path;

  /// Serialises appends: concurrent records (FlutterError +
  /// zone + playback) used to interleave and race the cap
  /// truncation, corrupting/losing entries.
  static Future<void> _queue = Future.value();

  /// Per-entry cap: an exception whose toString embeds a whole
  /// site reply must not write megabytes (then read them back
  /// for truncation) on the crash path.
  static const maxEntryChars = 8192;

  /// Last route name seen by the navigator observer (v0.27),
  /// stamped on every entry: the recurring 6.8px RenderFlex
  /// overflow arrived with no widget/route info three versions
  /// running, so each fix guessed a different row.
  static String currentRoute = '';

  static Future<void> record(
    String kind,
    Object e,
    StackTrace? st, {
    DateTime? now,
    String? context,
  }) {
    final at = now ?? DateTime.now();
    if (!claimRecordSlot(kind, at)) return Future.value();
    final suppressed = _suppressed.remove(kind) ?? 0;
    final task = _queue.then(
      (_) => _record(kind, e, st, at, suppressed, context),
    );
    _queue = task.catchError((_) {});
    return task;
  }

  static Future<void> _record(
    String kind,
    Object e,
    StackTrace? st,
    DateTime at,
    int suppressed, [
    String? context,
  ]) async {
    try {
      final f = _file;
      final note = suppressed > 0
          ? '（此前 ${throttleWindow.inSeconds}s 内同类错误已抑制 $suppressed 条）'
          : '';
      final ctx = [
        if (currentRoute.isNotEmpty) 'route=$currentRoute',
        if (context != null && context.isNotEmpty) redactSecrets(context),
      ].join(' ');
      var line =
          '[${at.toIso8601String()}] $kind: ${redactSecrets('$e')}$note'
          '${ctx.isEmpty ? '' : '\n上下文: $ctx'}\n${st ?? ''}\n---\n';
      if (line.length > maxEntryChars) {
        line = '${line.substring(0, maxEntryChars)}\n…（已截断）\n---\n';
      }
      await f.writeAsString(line, mode: FileMode.append, flush: true);
      final len = await f.length();
      if (len > 256 * 1024) {
        final text = await f.readAsString();
        final keep = text.length > 128 * 1024
            ? text.substring(text.length - 128 * 1024)
            : text;
        await f.writeAsString(keep, flush: true);
      }
    } catch (_) {}
  }

  /// Synchronous breadcrumb (v0.28.6): written + flushed before
  /// risky native steps (mpv open) so a hard crash still leaves
  /// the last stage in the log the user can export from
  /// 设置 → 错误日志. Async record() may never flush before a
  /// native crash. Callers must not include credentials or full
  /// signed URLs — stage + host only.
  /// Cached log size so breadcrumb does not stat the file on
  /// every call (v0.28.23): breadcrumbs fire per spider call and
  /// the existsSync+lengthSync+fsync trio on the UI isolate was
  /// a visible jank source while switching sites.
  static int? _approxSize;

  static void breadcrumb(String stage, [String detail = '']) {
    try {
      final f = _file;
      _approxSize ??= f.existsSync() ? f.lengthSync() : 0;
      // Rotate to the newest half past 512 KiB (v0.28.11 cap),
      // checked against the cached counter, not the filesystem.
      if (_approxSize! > 512 * 1024) {
        final text = f.readAsStringSync();
        final keep = text.length > 256 * 1024
            ? text.substring(text.length - 256 * 1024)
            : text;
        f.writeAsStringSync(keep);
        _approxSize = keep.length;
      }
      final line =
          '[${DateTime.now().toIso8601String()}] breadcrumb: $stage'
          '${detail.isEmpty ? '' : ' ${redactSecrets(detail)}'}\n---\n';
      // No fsync (v0.28.23): the append lands in the OS page
      // cache synchronously, which survives a process crash
      // (SIGSEGV) — only power loss could drop it. flush:true
      // forced a disk sync per spider call on the main isolate.
      f.writeAsStringSync(line, mode: FileMode.append);
      _approxSize = _approxSize! + line.length;
    } catch (_) {}
  }

  static Future<String> read() async {
    // Pick up native crash entries written since startup too.
    mergeNativeCrashLog();
    try {
      final f = _file;
      if (!await f.exists()) return '暂无错误记录';
      final text = await f.readAsString();
      return text.trim().isEmpty ? '暂无错误记录' : text;
    } catch (e) {
      return '读取失败：$e';
    }
  }

  /// Current log size in bytes (0 when no log yet).
  static Future<int> sizeBytes() async {
    try {
      final f = _file;
      return await f.exists() ? await f.length() : 0;
    } catch (_) {
      return 0;
    }
  }

  static Future<void> clear() async {
    try {
      final f = _file;
      if (await f.exists()) await f.delete();
      _approxSize = 0;
    } catch (_) {}
  }

  /// Export header (pure, testable): app version + device, so a
  /// shared log says which build/phone crashed (v0.24; the old
  /// header had neither).
  static String buildExportText({
    required String log,
    String? version,
    String? device,
    DateTime? now,
  }) {
    return 'MochiPlay 错误日志\n'
        '导出时间：${(now ?? DateTime.now()).toIso8601String()}\n'
        'App 版本：${(version == null || version.isEmpty) ? '未知' : version}\n'
        '机型：${(device == null || device.isEmpty) ? '未知' : device}\n'
        '日志文件：$filePath\n'
        '----\n${redactSecrets(log)}\n';
  }

  /// Export payload: header + full log, so a shared file is
  /// self-describing when it reaches whoever debugs it.
  static Future<String> exportText() async {
    final log = await read();
    String? version;
    String? device;
    try {
      final r = await _appInfoChannel.invokeMapMethod<String, dynamic>(
        'getVersion',
      );
      final name = r?['versionName']?.toString() ?? '';
      final code = r?['versionCode'];
      if (name.isNotEmpty) {
        version = code == null ? name : '$name ($code)';
      }
      final manufacturer = r?['manufacturer']?.toString() ?? '';
      final model = r?['model']?.toString() ?? '';
      final release = r?['androidRelease']?.toString() ?? '';
      final sdk = r?['sdkInt'];
      final parts = [
        if (manufacturer.isNotEmpty) manufacturer,
        if (model.isNotEmpty) model,
        if (release.isNotEmpty)
          'Android $release${sdk == null ? '' : ' (SDK $sdk)'}',
      ];
      if (parts.isNotEmpty) device = parts.join(' ');
    } catch (_) {
      // No native bridge (tests/desktop): header says 未知.
    }
    return buildExportText(log: log, version: version, device: device);
  }

  static String _exportFileName() {
    final stamp = DateTime.now().toIso8601String().replaceAll(
      RegExp(r'[:.]'),
      '-',
    );
    return 'mochiplay_errors_$stamp.log';
  }

  /// Save the log to a user-picked file via SAF
  /// (ACTION_CREATE_DOCUMENT). True = saved, false = cancelled.
  /// Throws [PlatformException] with a readable message on failure
  /// (including platforms without the native bridge).
  static Future<bool> exportToFile() async {
    final text = await exportText();
    try {
      final saved = await _safChannel.invokeMethod<bool>('createDocument', {
        'fileName': _exportFileName(),
        'mimeType': 'text/plain',
        'text': text,
      });
      return saved ?? false;
    } on MissingPluginException {
      throw PlatformException(
        code: 'unsupported',
        message: '当前平台不支持文件导出（仅 Android 可用）',
      );
    }
  }

  /// Share the log through the system chooser (ACTION_SEND).
  /// True = chooser shown.
  static Future<bool> share() async {
    final text = await exportText();
    try {
      final shown = await _safChannel.invokeMethod<bool>('shareText', {
        'title': 'MochiPlay 错误日志',
        'text': text,
      });
      return shown ?? false;
    } on MissingPluginException {
      throw PlatformException(
        code: 'unsupported',
        message: '当前平台不支持分享（仅 Android 可用）',
      );
    }
  }
}
