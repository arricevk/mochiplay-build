import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../episode_lines.dart';
import '../models.dart';
import '../parsers/header_utils.dart';
import '../parsers/url_normalizer.dart';
import '../settings.dart';
import '../services/header_retry.dart';
import '../services/dlna.dart';
import '../services/download_service.dart';
import '../services/error_log.dart';
import '../services/hls_proxy.dart';
import '../services/startup_trace.dart';
import '../services/playback_fallback.dart';
import '../services/pan_share.dart';
import '../services/perf_profile.dart';
import '../services/playback_manager.dart';
import '../services/quality.dart';
import '../services/site_health.dart' show siteHealthTier;
import '../services/sniff_service.dart';
import '../services/user_source_http.dart';
import '../theme.dart';
import 'downloads_page.dart';
import '../widgets/glass.dart';

/// Skip intro/outro seconds are always kept inside this range
/// (steppers and manual input alike).
int clampSkipSeconds(int seconds) => seconds.clamp(0, 600);

/// How long a recorded-but-unconfirmed 片头/片尾 point stays valid
/// for the confirming second tap (FongMi-style two-tap marking).
const skipConfirmWindow = Duration(seconds: 8);

/// Candidate intro-end point from the current position, or null
/// when it can't be recorded (still at 0, or past the 600s cap —
/// silently clamping a 15-minute point to 600s would skip wrong).
int? skipIntroCandidate(Duration position, {Duration? duration}) {
  final secs = position.inSeconds;
  if (secs <= 0 || secs > 600) return null;
  // A stale position past the (known) end — e.g. the previous
  // episode's credits ticking during a switch — is not a mark.
  if (duration != null &&
      duration > Duration.zero &&
      position > duration + const Duration(seconds: 2)) {
    return null;
  }
  return secs;
}

/// Whether a per-show skip mark can be stored for [title] at all.
/// Empty/whitespace titles have no stable key; confirming used to
/// claim success while silently storing nothing (v0.22).
bool skipMarkTitleUsable(String title) => title.trim().isNotEmpty;

/// Whether confirming a 片头 mark should also seek the current
/// stream to the intro end right away. Never while opening (seek
/// racing mpv loadlist), never live, never past a known duration,
/// and only when the mark actually moved forward past the
/// current position.
bool shouldSeekToIntroOnConfirm({
  required bool isLive,
  required bool opening,
  required int introSeconds,
  required int beforeSeconds,
  required Duration position,
  required Duration duration,
}) {
  if (isLive || opening) return false;
  final intro = clampSkipSeconds(introSeconds);
  if (intro <= clampSkipSeconds(beforeSeconds)) return false;
  if (position >= Duration(seconds: intro)) return false;
  if (duration > Duration.zero &&
      Duration(seconds: intro) >= duration - const Duration(seconds: 2)) {
    return false;
  }
  return true;
}

/// Circuit breaker for EOF/outro auto-advance (v0.22): a line
/// whose episodes all complete instantly must not machine-gun
/// through the whole series opening streams. At most 3 automatic
/// advances inside 15 seconds; manual switches are unaffected.
bool autoAdvanceAllowed(List<DateTime> recentAdvances, DateTime now) {
  final recent = recentAdvances
      .where((t) => now.difference(t) < const Duration(seconds: 15))
      .length;
  return recent < 3;
}

/// Clamp any seek target into the range mpv can safely land
/// in (v0.23): never negative, and never exactly at a known
/// duration — an exact-EOF seek races the completed listener
/// (auto-advance) and, on some HLS/proxy streams, the demuxer
/// teardown. Half a second before the end still reads as
/// 「到结尾」 to the user.
Duration clampSeekTarget(Duration target, Duration duration) {
  if (target <= Duration.zero) return Duration.zero;
  if (duration <= Duration.zero) return target;
  final cap = duration > const Duration(seconds: 1)
      ? duration - const Duration(milliseconds: 500)
      : duration;
  return target > cap ? cap : target;
}

/// Safe target for the seek that follows confirming / tuning
/// a 片头 mark, or null when no seek may happen now (v0.23).
/// Stricter than [shouldSeekToIntroOnConfirm]: the stream
/// must actually have started playing (a seek issued while
/// mpv is still loading / applying Media.start races the
/// load), the mark must be ahead of the current position,
/// and comfortably inside a known duration.
Duration? safeIntroSeekTarget({
  required bool isLive,
  required bool opening,
  required bool startedPlaying,
  required int introSeconds,
  required Duration position,
  required Duration duration,
}) {
  if (isLive || opening || !startedPlaying) return null;
  final intro = clampSkipSeconds(introSeconds);
  if (intro <= 0) return null;
  final target = Duration(seconds: intro);
  if (position >= target) return null;
  if (duration > Duration.zero &&
      target >= duration - const Duration(seconds: 2)) {
    return null;
  }
  return clampSeekTarget(target, duration);
}

/// A recorded-but-unconfirmed 片头/片尾 point is only valid
/// for the exact open it was recorded against (v0.23).
/// Pre-v0.23 it survived line rotation / refresh / recovery
/// reopen, so confirming after the reopen seeked from ~0 to
/// the stale point while the new stream was still loading —
/// one of the remaining 片头闪退 paths.
bool skipPendingStillApplies({
  required int? pendingOpenSeq,
  required int currentOpenSeq,
  required DateTime? recordedAt,
  required DateTime now,
}) =>
    pendingOpenSeq != null &&
    pendingOpenSeq == currentOpenSeq &&
    skipConfirmStillValid(recordedAt, now);

/// Minimum spacing between mpv seeks issued by the 片头
/// confirm/微调 path. Rapid ±5s taps used to fire a seek per
/// tap into a demuxer/proxy window that was still rebuilding
/// from the previous one.
const skipSeekMinInterval = Duration(milliseconds: 700);

/// Debounce for 微调 (stepper) seeks: only the final value
/// of a tap burst seeks.
const skipSeekDebounce = Duration(milliseconds: 450);

bool skipSeekTooSoon(DateTime? lastSeekAt, DateTime now) =>
    lastSeekAt != null && now.difference(lastSeekAt) < skipSeekMinInterval;

/// Whether a video-area gesture starting at [dy] must be
/// shielded because it starts on the control chrome (v0.23).
/// The bottom bar (76dp strip) and the fullscreen top bar
/// sit INSIDE the video GestureDetector: a quick
/// record→confirm double-tap on 片头/片尾 was recognised as
/// the parent's double-tap — firing a ±10s seek (right/left
/// zone) and swallowing both button taps — and drags
/// starting on the bar scrubbed volume/brightness/progress.
/// Gestures starting on the chrome belong to the chrome.
bool controlsGestureShielded({
  required double dy,
  required double height,
  required bool fullscreen,
}) {
  if (height <= 0) return false;
  if (dy >= height - 92) return true;
  if (fullscreen && dy <= 64) return true;
  return false;
}

/// Candidate outro point = seconds remaining to the end, or null
/// when unknown / already over / still more than 600s from the end.
int? skipOutroCandidate(Duration position, Duration duration) {
  if (duration <= Duration.zero) return null;
  final remaining = (duration - position).inSeconds;
  return (remaining <= 0 || remaining > 600) ? null : remaining;
}

/// A pending mark only confirms inside [skipConfirmWindow]; after
/// that the next tap records a fresh point instead.
bool skipConfirmStillValid(DateTime? recordedAt, DateTime now) =>
    recordedAt != null && now.difference(recordedAt) <= skipConfirmWindow;

/// Bottom-bar label for 片头/片尾: pending shows the point awaiting
/// confirmation, saved shows the current setting, else bare name.
String skipMarkLabel(
  String base, {
  required int savedSeconds,
  int? pendingSeconds,
}) {
  if (pendingSeconds != null) return '确认${pendingSeconds}s';
  if (savedSeconds > 0) return '$base${savedSeconds}s';
  return base;
}

/// Progress-bar marker positions (0..1) for the 片头 end point
/// and the 片尾 start point (v0.28, FongMi-style ticks on the
/// seek bar). A mark outside the known duration — or a duration
/// not known yet — yields no tick rather than a wrong one.
({double? intro, double? outro}) skipMarkerFractions({
  required Duration duration,
  required int introSeconds,
  required int outroSeconds,
}) {
  if (duration <= Duration.zero) return (intro: null, outro: null);
  final total = duration.inSeconds;
  final intro = clampSkipSeconds(introSeconds);
  final outro = clampSkipSeconds(outroSeconds);
  return (
    intro: intro > 0 && intro < total ? intro / total : null,
    outro: outro > 0 && outro < total ? (total - outro) / total : null,
  );
}

/// Where a (re)open should start, and whether that start is
/// the 片头 skip (for the confirmation hint).
class StartAtDecision {
  const StartAtDecision(this.startAt, {this.isIntroSkip = false});
  final Duration? startAt;
  final bool isIntroSkip;
}

/// Start-position decision for every open path (v0.21):
/// * episode switch / manual 选集 ([fromStart]): the show's
///   片头 mark, never the previous episode's position;
/// * same-episode reopen ([resume], line switch / refresh):
///   keep the current position, falling back to 片头 only
///   when still inside the first seconds;
/// * first open: the saved history position — the caller
///   passes it ONLY when the history episode is the episode
///   being opened, so another episode's progress can no
///   longer override 片头 — else 片头.
/// Live never skips.
StartAtDecision resolveStartAt({
  required bool isLive,
  required bool fromStart,
  required bool resume,
  required int? historyResumeMs,
  required int currentPositionMs,
  required int introSeconds,

  /// Start target of the open that just failed (history resume /
  /// intro) whose position ticks never arrived; line rotation
  /// must keep it instead of falling back to the intro/zero.
  int? preservedStartMs,
}) {
  if (isLive) return const StartAtDecision(null);
  final intro = clampSkipSeconds(introSeconds);
  StartAtDecision introDecision() => intro > 0
      ? StartAtDecision(Duration(seconds: intro), isIntroSkip: true)
      : const StartAtDecision(null);
  if (fromStart) return introDecision();
  if (resume) {
    final kept =
        preservedStartMs != null && preservedStartMs > currentPositionMs
        ? preservedStartMs
        : currentPositionMs;
    return kept > 5000
        ? StartAtDecision(Duration(milliseconds: kept))
        : introDecision();
  }
  if (historyResumeMs != null && historyResumeMs > 5000) {
    return StartAtDecision(Duration(milliseconds: historyResumeMs));
  }
  return introDecision();
}

/// Whether the 片尾 mark fires at this position. Guards that
/// were missing pre-v0.21: [opening] blocks the previous
/// episode's still-playing credits from re-firing while the
/// next episode resolves (stale position/duration), and a
/// position past the (stale) duration never fires — natural
/// EOF is handled by the completed listener instead.
bool shouldSkipOutro({
  required bool isLive,
  required bool alreadyDone,
  required bool opening,
  required int outroSeconds,
  required Duration position,
  required Duration duration,
}) {
  if (isLive || alreadyDone || opening) return false;
  final outro = clampSkipSeconds(outroSeconds);
  if (outro <= 0 || duration <= Duration.zero) return false;
  if (position <= const Duration(seconds: 30)) return false;
  if (position > duration + const Duration(seconds: 2)) return false;
  return duration - position <= Duration(seconds: outro);
}

/// After confirming 片尾 at the credits the mark is spent for
/// this episode; seeking back well before the credits re-arms
/// it so a rewatch still auto-advances.
bool outroShouldRearm({
  required int outroSeconds,
  required Duration position,
  required Duration duration,
}) {
  final outro = clampSkipSeconds(outroSeconds);
  if (outro <= 0 || duration <= Duration.zero) return false;
  return duration - position > Duration(seconds: outro + 5);
}

/// Natural EOF auto-advance (v0.21): pre-v0.21 there was no
/// completed listener at all, so whenever the 片尾 check was
/// missed (unknown/growing duration, stall at the end, no
/// outro mark) playback simply stopped at the episode end
/// and the next episode — 片头 skip included — never started.
bool shouldAutoNextOnCompleted({
  required bool isLive,
  required bool opening,
  required bool recovering,
  required bool hasNext,
  required bool alreadyHandled,
}) => !isLive && !opening && !recovering && hasNext && !alreadyHandled;

/// Whether the start position still needs enforcing after
/// open. media_kit's open() returns as soon as loadlist is
/// issued — the file is not loaded yet — so the pre-v0.21
/// immediate seek() raced the load and was silently dropped
/// on slower sources; nothing ever re-checked. Playback now
/// passes Media.start (mpv applies it at file load) AND this
/// bounded verification re-seeks if the position is still
/// well before the target once the duration is known.
bool startAtNeedsEnforce({
  required Duration? target,
  required Duration position,
  required Duration duration,
  required int attempts,
  required Duration sinceOpen,
}) {
  if (target == null || target <= Duration.zero) return false;
  if (attempts >= 3) return false;
  if (sinceOpen > const Duration(seconds: 30)) return false;
  if (duration <= target) return false;
  return position < target - const Duration(seconds: 3);
}

/// Bottom-bar button inventory (base labels; play/rate/aspect/
/// lock/night/skip labels vary with state). Portrait is deliberately
/// minimal — everything else lives in 更多 — and 全屏 is always the
/// fixed rightmost button. Fullscreen carries the full FongMi row.
List<String> playerBarLabels({required bool fullscreen, required bool isLive}) {
  if (!fullscreen) {
    // VOD portrait carries 片头/片尾 too (v0.28): marking the
    // intro/outro point must not require going fullscreen first.
    return isLive
        ? ['播放/暂停', '选台', '更多', '全屏']
        : ['播放/暂停', '选集', '片头', '片尾', '更多', '全屏'];
  }
  return [
    '播放/暂停',
    isLive ? '上一台' : '上一集',
    isLive ? '下一台' : '下一集',
    isLive ? '选台' : '选集',
    '画质线路',
    '片头',
    '片尾',
    '倍速',
    '比例',
    '字幕',
    '音轨',
    '锁定',
    '夜间',
    '更多',
    '退出全屏',
  ];
}

/// Controls auto-hide delay while playing (v0.19: 3.5s → 2.5s;
/// a pending 片头/片尾 mark still holds them for its confirm
/// window).
const playerControlsAutoHide = Duration(milliseconds: 2500);

/// Bottom control strip height budget (v0.19): 10dp gradient
/// fade + 24dp progress row + 38dp button row + 4dp bottom pad
/// = 76dp, of which only the lower ~56dp is visibly dark. The
/// old light panel was ~110dp of solid fill over the picture.
const playerBottomBarMaxHeight = 76.0;

/// mpv error classification (v0.24, widened v0.25). Seek errors
/// are non-fatal noise — a `start=0` on an unseekable live stream
/// or a scrub on a stream without a seek index reports one while
/// playback is otherwise fine; pre-v0.24 every such error entered
/// the recovery ladder and burned its whole budget retrying a
/// deterministic failure. They are logged only, never recovered.
///
/// mpv reports a refused seek in TWO separate error events
/// (observed live 2026-12-27): first `Cannot seek in this
/// stream.`, then `You can force it with '--force-seekable=yes'.`
/// The v0.24 phrase list matched only the first, so the second
/// entered the ladder and triggered a soft-decode retry that
/// dropped the live buffer. Any error carrying seek semantics —
/// seek / seeking / seekable / unseekable / force-seekable, or
/// the bare `force it with` tail — is therefore non-fatal, zero
/// retries, whichever fragment arrives alone.
bool isSeekPlaybackError(String error) {
  final e = error.toLowerCase();
  return e.contains('seek') || e.contains('force it with');
}

/// Deterministic failures (v0.24): retrying the SAME line the same
/// way (software decode, same-line reconnect) cannot change the
/// outcome — the resource is gone (404/410) or the container/codec
/// is unsupported. Line rotation / parses / cross-site may still
/// help, so these enter the ladder but skip soft-decode+reconnect.
bool isDeterministicPlaybackError(String error) {
  if (isSeekPlaybackError(error)) return true;
  final e = error.toLowerCase();
  return e.contains('404') ||
      e.contains('410') ||
      e.contains('not found') ||
      e.contains('unrecognized file format') ||
      e.contains('unsupported format') ||
      e.contains('unsupported codec') ||
      e.contains('invalid data found') ||
      e.contains('moov atom not found') ||
      e.contains('no such file');
}

/// Stable fingerprint of an mpv error for burst de-duplication
/// (v0.24): mpv repeats the same failure many times in a row
/// (observed 7× for one seek error); one open handles each
/// fingerprint once. Numbers/hex are folded so timestamps and
/// addresses in the text do not defeat the match.
String playbackErrorFingerprint(String error) => error
    .toLowerCase()
    .replaceAll(RegExp(r'0x[0-9a-f]+'), '#')
    .replaceAll(RegExp(r'\d+'), '#')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// Whether an mpv error should be logged only, without entering
/// the recovery ladder (v0.24): seek errors always; other
/// non-deterministic errors while a frame is already on screen
/// and the position advanced within the last 5 seconds (a
/// transient segment hiccup mpv is riding through). Deterministic
/// errors and errors with no recent progress still recover.
bool playbackErrorIsNonFatal({
  required String error,
  required bool startedPlaying,
  required DateTime? lastPositionAdvanceAt,
  required DateTime now,
}) {
  if (isSeekPlaybackError(error)) return true;
  if (isDeterministicPlaybackError(error)) return false;
  if (!startedPlaying || lastPositionAdvanceAt == null) return false;
  return now.difference(lastPositionAdvanceAt) <= const Duration(seconds: 5);
}

/// Seek stall grace (v0.28.64): a manual scrub on a source that
/// was already playing must never判死/换源 — the seek target may
/// need a fresh segment window and buffering there is expected,
/// not proof the source died (user: 拖动进度条卡顿后误换源，
/// 本来源能播不要换源）. 60s covers slow segment fetch; the
/// stall timer is delayed to the end of the grace instead of
/// firing inside it.
const seekStallGrace = Duration(seconds: 60);

/// Stall counting (v0.24): count buffering false→true transitions
/// only (pre-v0.24 every repeated `true` event counted, so one
/// stall could trip the 卡顿 hint alone), and ignore the opening
/// phase plus the seek grace, when buffering is expected.
bool shouldCountStall({
  required bool wasBuffering,
  required bool nowBuffering,
  required bool opening,
  required bool startedPlaying,
  required Duration? sinceOpen,
  required Duration? sinceSeek,
}) {
  if (wasBuffering || !nowBuffering) return false;
  if (opening || !startedPlaying) return false;
  if (sinceOpen != null && sinceOpen < const Duration(seconds: 3)) {
    return false;
  }
  if (sinceSeek != null && sinceSeek < seekStallGrace) {
    return false;
  }
  return true;
}

/// What a stall episode should trigger (v0.28.22 卡顿自动换线）.
enum StallAction {
  /// Ride it out (or only hint, when there is no backup line).
  none,

  /// Switch to the next untried backup line, position kept.
  switchLine,

  /// No backup line: enter the recovery ladder (same-line
  /// reconnect / cross-site) instead of buffering forever.
  recover,
}

/// Continuous buffering with no position advance that判死 the
/// current line (v0.28.22 顺读判死/缓冲超时）: VOD 12s, live 10s
/// (a live channel buffering that long has lost the edge).
Duration stallBufferTimeout({required bool isLive}) =>
    Duration(seconds: isLive ? 10 : 12);

/// Stall-burst threshold: this many buffering transitions
/// inside [stallBurstWindow] also判死 the line even if each
/// individual stall recovered (the old behaviour only showed a
/// 换线路 hint and waited for the user).
const stallBurstCount = 3;
const stallBurstWindow = Duration(seconds: 60);

/// Minimum spacing between automatic stall switches, so a
/// network-wide blip cannot burn every line in seconds. Line
/// claim-once in the recovery session is the hard bound; this
/// is the pacing bound.
const stallSwitchCooldown = Duration(seconds: 45);

/// Decide a stall episode's action (v0.28.22). Pure for tests.
///
/// - Opening / not started / user-paused / seek grace: never.
/// - Position advanced materially during the buffering episode:
///   the stream is顺读 (slow but alive), never判死.
/// - Continuous buffering past [stallBufferTimeout] OR a burst
///   of [stallBurstCount] stalls in the window: switch line when
///   a backup exists; with no backup, only the continuous case
///   enters recovery (a burst that keeps recovering is a hint,
///   not a failure — reconnecting would restart a working line).
/// - Cooldown since the last automatic switch suppresses both.
StallAction stallAction({
  required bool opening,
  required bool startedPlaying,
  required bool userPaused,
  required bool isLive,
  required Duration continuousBuffering,
  required Duration positionAdvance,
  required int stallsInWindow,
  required bool hasBackupLine,
  required Duration? sinceLastAutoSwitch,
  required Duration? sinceSeek,
}) {
  if (opening || !startedPlaying || userPaused) return StallAction.none;
  if (sinceSeek != null && sinceSeek < seekStallGrace) {
    return StallAction.none;
  }
  if (positionAdvance > const Duration(seconds: 2)) {
    return StallAction.none;
  }
  if (sinceLastAutoSwitch != null &&
      sinceLastAutoSwitch < stallSwitchCooldown) {
    return StallAction.none;
  }
  final timedOut = continuousBuffering >= stallBufferTimeout(isLive: isLive);
  final burst = stallsInWindow >= stallBurstCount;
  if (!timedOut && !burst) return StallAction.none;
  if (hasBackupLine) return StallAction.switchLine;
  return timedOut ? StallAction.recover : StallAction.none;
}

/// Local spider proxy stream (v0.28.6, 咕噜 Go-service shape):
/// playerContent returns a 127.0.0.1/localhost URL served by a
/// Go binary the spider started. Such streams must go straight
/// to mpv — wrapping them in the host HLS/file proxy (double
/// proxy) and firing parallel Range probes at the same URL
/// races the Go service's single session and crashed before
/// first frame. localhost is normalised to 127.0.0.1 so mpv
/// never resolves ::1 against an IPv4-only Go listener.
bool isLocalProxyPlayUrl(String url) {
  final host = Uri.tryParse(url.trim())?.host.toLowerCase() ?? '';
  return host == '127.0.0.1' || host == 'localhost' || host == '::1';
}

String normalizeLocalProxyPlayUrl(String url) {
  if (!isLocalProxyPlayUrl(url)) return url;
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host == '127.0.0.1') return url;
  return uri.replace(host: '127.0.0.1').toString();
}

/// mpv demuxer cache plan (v0.24, de-duplicated): the local proxy
/// already prefetches segments, so mpv holding a second full-size
/// cache only doubles memory (pre-v0.24 流畅优先 doubled bufferMb:
/// 128MiB forward + 64MiB back on top of the proxy cache).
/// - via proxy: forward ≤32MiB, back ≤16MiB;
/// - direct: bufferMb (default 64) forward, half back;
/// - bufferTier multiplier (0.5/1/2) still applies, with a hard
///   forward cap of 64MiB in 流畅 and 128MiB in 标准；
/// - live stays small for low latency;
/// - cache-secs follows the tier.
({int forwardMb, int backMb, int cacheSecs, int readaheadSecs}) mpvCachePlan({
  required bool live,
  required bool viaProxy,
  required bool smooth,
  required int bufferMb,
  required int bufferTier,
}) {
  final tier = bufferTier.clamp(0, 2);
  final tierMul = [0.5, 1.0, 2.0][tier];
  var forward = ((live ? 32 : bufferMb) * tierMul).round();
  forward = forward.clamp(16, smooth ? 96 : 256);
  // v0.28.21 WiFi throughput: proxy cap 32->96 (smooth 48); the old
  // cap made mpv pause-wait while the pipe was idle.
  final proxyCap = smooth ? 48 : 96;
  if (viaProxy && forward > proxyCap) forward = proxyCap;
  var back = (forward / 2).round();
  if (viaProxy && back > proxyCap ~/ 2) back = proxyCap ~/ 2;
  final cacheSecs = live ? [10, 20, 30][tier] : [20, 45, 90][tier];
  return (
    forwardMb: forward,
    backMb: back,
    cacheSecs: cacheSecs,
    readaheadSecs: (cacheSecs * 2 / 3).round(),
  );
}

/// Dynamic playback cache (v0.28.61, GPT建议④+①): via the local
/// proxy the segment bytes already sit in the proxy cache (96MiB
/// global), so mpv opening with its full forward cache on top
/// double-resides up to ~240MiB and the demuxer fills it before
/// the first frame. Open at 32MiB, grow to the plan value once
/// the first frame lands (see _markFirstFrame). Direct playback
/// has no proxy copy, so it opens at the full plan.
int startupCacheMb({required int forwardMb, required bool viaProxy}) =>
    viaProxy && forwardMb > 32 ? 32 : forwardMb;

/// Whether a live address needs the extensionless-HLS probe
/// (v0.24): http(s) live URLs whose path gives no format hint
/// (`live.php?id=…`, `/live/123`) may still serve an HLS playlist;
/// only a Content-Type / `#EXTM3U` head check can tell. Known HLS
/// and known file extensions never probe.
bool needsExtensionlessLiveProbe(String url, {required bool isLive}) {
  if (!isLive || !isHttpPlayUrl(url)) return false;
  if (HlsProxy.looksLikeHlsUrl(url) || HlsProxy.looksLikeFileUrl(url)) {
    return false;
  }
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
  // A trailing media/page extension we already understand needs no
  // probe; extensionless and script endpoints (php/aspx/jsp…)
  // are exactly the ambiguous shape.
  return !RegExp(r'\.(ts|m2ts|flv|mpd|mp3|aac|html?|shtml)$').hasMatch(path);
}

/// Decide HLS from a probe head (v0.24): an mpegurl Content-Type
/// or a body starting with `#EXTM3U` (BOM/whitespace tolerated).
bool probeHeadLooksLikeHls({String? contentType, required String bodyHead}) {
  final ct = (contentType ?? '').toLowerCase();
  if (ct.contains('mpegurl') || ct.contains('x-mpegurl')) return true;
  final body = bodyHead.replaceFirst('\uFEFF', '').trimLeft();
  return body.startsWith('#EXTM3U');
}

/// Thin bottom control strip (v0.19): full-bleed translucent
/// dark gradient, no panel/border/big colour-block buttons —
/// progress row on top, one row of small icon+label buttons
/// below. Portrait clusters play/pick/more left with 全屏 fixed
/// at the right end; fullscreen spreads the full 15-key row and
/// only scrolls the middle on very narrow screens (play and
/// 退出全屏 stay fixed). Presentational so height/decoration
/// are widget-testable without a player.
class PlayerBottomBar extends StatelessWidget {
  const PlayerBottomBar({
    super.key,
    required this.progress,
    required this.buttonCount,
    required this.buttons,
    required this.fullscreen,
  });

  final Widget progress;
  final int buttonCount;
  final List<Widget> Function(double width) buttons;
  final bool fullscreen;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.transparent,
            Colors.black.withValues(alpha: 0.38),
            Colors.black.withValues(alpha: 0.62),
          ],
          stops: const [0, 0.45, 1],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(6, 10, 6, 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(height: 24, child: progress),
          SizedBox(
            height: 38,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final count = buttonCount;
                if (constraints.maxWidth >= count * 44) {
                  // v0.24: portrait keys were a fixed 56dp, so any
                  // width in [count*44, count*56) overflowed (实证
                  // 6.8px). Shrink to fit instead: w never exceeds
                  // maxWidth/count in either orientation.
                  final w = math.min(
                    fullscreen ? 54.0 : 56.0,
                    constraints.maxWidth / count,
                  );
                  final list = buttons(w);
                  assert(list.length == count);
                  if (!fullscreen) {
                    return Row(
                      children: [
                        ...list.sublist(0, list.length - 1),
                        const Spacer(),
                        list.last,
                      ],
                    );
                  }
                  return Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: list,
                  );
                }
                // Very narrow: core keys （播放/暂停 + 全屏/退出全屏）
                // stay fixed, only the middle scrolls. The fixed
                // keys shrink below 48 when even 2×48 does not fit
                // (v0.25: inner width <96 — tiny PiP / split-screen
                // sliver — overflowed by 96-inner, e.g. 6.8px at
                // inner 89.2).
                final list = buttons(math.min(48.0, constraints.maxWidth / 2));
                return Row(
                  children: [
                    list.first,
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(children: list.sublist(1, list.length - 1)),
                      ),
                    ),
                    list.last,
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Centred buffering pill (v0.19): 18dp spinner + short phase
/// label. Presentational so narrow-width layout is widget-testable
/// without a player. The label is Flexible+ellipsis (v0.25): in a
/// tiny PiP / split-screen sliver the unbounded Text in a
/// mainAxisSize.min Row overflowed on the right.
class PlayerBufferingPill extends StatelessWidget {
  const PlayerBufferingPill({super.key, required this.label, this.onCancel});

  final String label;

  /// v0.28.29: buffering/opening is cancellable — a hung line
  /// used to leave only the back key, and the spinner read as a
  /// freeze. Null hides the button (presentational tests).
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(
              strokeWidth: 2.5,
              color: Colors.white,
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white70, fontSize: 11.5),
            ),
          ),
          if (onCancel != null)
            TextButton(
              onPressed: onCancel,
              style: TextButton.styleFrom(
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 28),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('取消', style: TextStyle(fontSize: 11.5)),
            ),
        ],
      ),
    );
  }
}

/// 选集 picker heading row (v0.20 layout, extracted v0.25):
/// optional `选集 N` heading, then either the horizontally
/// scrolling line tabs ([tabs], Expanded) or — single 网盘 line —
/// the line name with its 网盘 badge. The name is
/// Flexible+ellipsis: pre-v0.25 it was an unbounded Text beside
/// the fixed heading, so a long 网盘 line name overflowed the
/// detail column on the right at ordinary portrait widths.
/// Presentational so narrow-width layout is widget-testable.
class PlayerEpisodePickerHeading extends StatelessWidget {
  const PlayerEpisodePickerHeading({
    super.key,
    this.heading,
    required this.count,
    required this.muted,
    this.tabs,
    this.panLineName,
  });

  final String? heading;
  final int count;
  final Color muted;

  /// Scrolling line-tab row (multi-line); wins over [panLineName].
  final Widget? tabs;

  /// Single 网盘 line name shown beside the heading.
  final String? panLineName;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (heading != null) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 3),
            child: Text.rich(
              TextSpan(
                text: heading,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w900,
                ),
                children: [
                  TextSpan(
                    text: '  $count',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: muted,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 22),
        ],
        if (tabs != null)
          Expanded(child: tabs!)
        else if (panLineName != null)
          Flexible(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      panLineName!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13.5, color: muted),
                    ),
                  ),
                  Container(
                    margin: const EdgeInsets.only(left: 5),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: MochiColors.blue.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: const Text(
                      '网盘',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: MochiColors.blue,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

/// Bottom-bar progress row (extracted v0.25 for narrow-width
/// widget tests): live shows 正在直播 plus the current programme
/// (ellipsis); VOD shows time / scrub slider / duration. Time
/// labels scale down inside their fixed 44dp boxes instead of
/// clipping at `12:34:56` lengths or large text scalers. Position
/// updates flow through the listenables so only this row rebuilds.
class PlayerProgressRow extends StatelessWidget {
  const PlayerProgressRow({
    super.key,
    required this.isLive,
    this.programTitle,
    required this.fg,
    required this.accent,
    required this.position,
    required this.duration,
    required this.scrub,
    required this.formatTime,
    this.onScrubStart,
    this.onScrubChanged,
    this.onScrubEnd,
    this.introSeconds = 0,
    this.outroSeconds = 0,
  });

  final bool isLive;
  final String? programTitle;
  final Color fg;
  final Color accent;
  final ValueListenable<Duration> position;
  final ValueListenable<Duration> duration;
  final ValueListenable<double?> scrub;
  final String Function(Duration) formatTime;

  /// 片头/片尾 marks drawn as ticks on the seek bar (v0.28);
  /// 0 = not set. Pending (unconfirmed) points are passed in
  /// place of the saved ones by the caller.
  final int introSeconds;
  final int outroSeconds;
  final VoidCallback? onScrubStart;
  final ValueChanged<double>? onScrubChanged;
  final ValueChanged<double>? onScrubEnd;

  @override
  Widget build(BuildContext context) {
    if (isLive) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: const BoxDecoration(
                color: MochiColors.coral,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '正在直播',
              maxLines: 1,
              softWrap: false,
              style: TextStyle(
                color: fg,
                fontSize: 11.5,
                fontWeight: FontWeight.w800,
              ),
            ),
            if (programTitle != null)
              Expanded(
                child: Text(
                  ' · $programTitle',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: fg.withValues(alpha: 0.75),
                    fontSize: 11.5,
                  ),
                ),
              ),
          ],
        ),
      );
    }
    final timeStyle = TextStyle(color: fg, fontSize: 11);
    Widget timeBox(Alignment alignment, Widget child) => SizedBox(
      width: 44,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: alignment,
        child: child,
      ),
    );
    return Row(
      children: [
        timeBox(
          Alignment.centerRight,
          ValueListenableBuilder<double?>(
            valueListenable: scrub,
            builder: (_, scrubValue, _) => ValueListenableBuilder<Duration>(
              valueListenable: position,
              builder: (_, pos, _) => ValueListenableBuilder<Duration>(
                valueListenable: duration,
                builder: (_, dur, _) => Text(
                  formatTime(
                    scrubValue == null
                        ? pos
                        : Duration(
                            milliseconds: (scrubValue * dur.inMilliseconds)
                                .round(),
                          ),
                  ),
                  maxLines: 1,
                  softWrap: false,
                  textAlign: TextAlign.right,
                  style: timeStyle,
                ),
              ),
            ),
          ),
        ),
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
              activeTrackColor: accent,
              inactiveTrackColor: fg.withValues(alpha: 0.35),
              thumbColor: fg,
            ),
            child: ValueListenableBuilder<double?>(
              valueListenable: scrub,
              builder: (_, scrubValue, _) => ValueListenableBuilder<Duration>(
                valueListenable: position,
                builder: (_, pos, _) => ValueListenableBuilder<Duration>(
                  valueListenable: duration,
                  builder: (_, dur, _) {
                    final marks = skipMarkerFractions(
                      duration: dur,
                      introSeconds: introSeconds,
                      outroSeconds: outroSeconds,
                    );
                    return LayoutBuilder(
                      builder: (_, constraints) {
                        // Slider track is inset by the overlay
                        // radius (10) on both ends.
                        final trackWidth = math.max(
                          0.0,
                          constraints.maxWidth - 20,
                        );
                        Widget tick(
                          double fraction,
                          Color color,
                          String label,
                        ) => Positioned(
                          left: 10 + fraction * trackWidth - 1.5,
                          top: 0,
                          bottom: 0,
                          child: IgnorePointer(
                            child: Center(
                              child: Semantics(
                                label: label,
                                child: Container(
                                  width: 3,
                                  height: 14,
                                  decoration: BoxDecoration(
                                    color: color,
                                    borderRadius: BorderRadius.circular(2),
                                    border: Border.all(
                                      color: Colors.black45,
                                      width: 0.5,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                        return Stack(
                          children: [
                            Slider(
                              value:
                                  scrubValue ??
                                  (dur.inMilliseconds == 0
                                      ? 0
                                      : (pos.inMilliseconds /
                                                dur.inMilliseconds)
                                            .clamp(0.0, 1.0)),
                              // Scrub locally; seek once on release so
                              // mpv/proxy aren't thrashed per pixel.
                              onChangeStart: dur == Duration.zero
                                  ? null
                                  : (_) => onScrubStart?.call(),
                              onChanged: dur == Duration.zero
                                  ? null
                                  : onScrubChanged,
                              onChangeEnd: dur == Duration.zero
                                  ? null
                                  : onScrubEnd,
                            ),
                            if (marks.intro != null)
                              tick(
                                marks.intro!,
                                MochiColors.teal,
                                '片头标记 ${introSeconds}s',
                              ),
                            if (marks.outro != null)
                              tick(
                                marks.outro!,
                                MochiColors.coral,
                                '片尾标记 剩余${outroSeconds}s',
                              ),
                          ],
                        );
                      },
                    );
                  },
                ),
              ),
            ),
          ),
        ),
        timeBox(
          Alignment.centerLeft,
          ValueListenableBuilder<Duration>(
            valueListenable: duration,
            builder: (_, dur, _) => Text(
              formatTime(dur),
              maxLines: 1,
              softWrap: false,
              style: timeStyle,
            ),
          ),
        ),
      ],
    );
  }
}

/// Detail-page metadata parsed out of [MediaEntry.description].
///
/// MediaEntry has no dedicated 地区/类型/导演/主演/更新状态 fields;
/// some engines pack them into the description as labelled lines
/// (`主演：…\n导演：…\n地区：…`, see site_engine), and remarks-only
/// descriptions carry the update state (`更新至第20集`). Whatever is
/// found is lifted into the FongMi-style meta rows; the rest stays
/// as the synopsis. Nothing is invented: absent fields stay empty
/// and their rows are simply not shown.
class DetailMeta {
  const DetailMeta({
    this.area = '',
    this.type = '',
    this.year = '',
    this.language = '',
    this.director = '',
    this.actors = '',
    this.updateLabel = '',
    this.updatedAt = '',
    this.synopsis = '',
  });

  final String area;
  final String type;
  final String year;
  final String language;
  final String director;
  final String actors;

  /// Source update time as written （更新时间：…), '' when absent.
  final String updatedAt;

  /// e.g. `更新至第20集` / `全20集` / `已完结`, when the source said so.
  final String updateLabel;

  /// Description with the labelled meta lines removed.
  final String synopsis;

  bool get hasCredits => director.isNotEmpty || actors.isNotEmpty;
}

DetailMeta parseDetailMeta(String description) {
  var area = '',
      type = '',
      year = '',
      language = '',
      director = '',
      actors = '',
      update = '',
      updatedAt = '';
  final synopsisLines = <String>[];
  final labelRe = RegExp(
    r'(导演|主演|演员|地区|区域|类型|分类|年份|语言|更新时间|更新状态|更新|状态|备注)\s*[:：]\s*',
  );
  // Standalone remarks line (drpy/spider fall back to vod_remarks as
  // the whole description when there is no synopsis).
  final updateRe = RegExp(
    r'^(更新至.+|更新到.+|全\s*\d+\s*集.*|已完结.*|完结.*|\d+\s*集全.*)$',
  );
  void assign(String label, String value) {
    final v = value.trim().replaceAll(RegExp(r'[·/]+$'), '').trim();
    if (v.isEmpty) return;
    switch (label) {
      case '导演':
        if (director.isEmpty) director = v;
      case '主演' || '演员':
        if (actors.isEmpty) actors = v;
      case '地区' || '区域':
        if (area.isEmpty) area = v;
      case '类型' || '分类':
        if (type.isEmpty) type = v;
      case '年份':
        if (year.isEmpty) year = v;
      case '语言':
        if (language.isEmpty) language = v;
      case '更新时间':
        if (updatedAt.isEmpty) updatedAt = v;
      case '更新状态' || '更新' || '状态' || '备注':
        // 备注 is only an update state when it reads like one;
        // anything else is dropped rather than mislabelled.
        if (update.isEmpty &&
            (label != '备注' || updateRe.hasMatch(v) || v.contains('集'))) {
          update = v;
        }
    }
  }

  for (final raw in description.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    final matches = labelRe.allMatches(line).toList();
    if (matches.isNotEmpty && matches.first.start == 0) {
      // One labelled line, possibly several labels packed into it
      // (`导演：王之 主演：王阳、孙千`).
      for (var i = 0; i < matches.length; i++) {
        final end = i + 1 < matches.length ? matches[i + 1].start : line.length;
        assign(matches[i].group(1)!, line.substring(matches[i].end, end));
      }
      continue;
    }
    if (line.length <= 24 && updateRe.hasMatch(line)) {
      if (update.isEmpty) update = line;
      continue;
    }
    synopsisLines.add(line);
  }
  return DetailMeta(
    area: area,
    type: type,
    year: year,
    language: language,
    director: director,
    actors: actors,
    updateLabel: update,
    updatedAt: updatedAt,
    synopsis: synopsisLines.join('\n'),
  );
}

/// FongMi meta line parts: 年份 · 地区 · 类型 · 更新状态/集数.
/// Only facts the entry actually carries — placeholders like
/// 未分组/点播 and a missing year are omitted, never faked.
List<String> detailMetaParts(
  MediaEntry entry,
  DetailMeta meta, {
  String countLabel = '',
}) {
  const placeholderGroups = {'未分组', '点播', '订阅节目', '离线下载', ''};
  final group = placeholderGroups.contains(entry.group.trim())
      ? ''
      : entry.group.trim();
  final remarks = entry.remarks.trim();
  final total = entry.totalEpisodes.trim();
  final parts = <String>[
    if (entry.year.trim().isNotEmpty) entry.year.trim() else meta.year,
    if (entry.area.trim().isNotEmpty) entry.area.trim() else meta.area,
    if (meta.type.isNotEmpty) meta.type else group,
    if (entry.language.trim().isNotEmpty)
      entry.language.trim()
    else
      meta.language,
    if (entry.isLive)
      '直播频道'
    else if (meta.updateLabel.isNotEmpty)
      meta.updateLabel
    else if (remarks.isNotEmpty)
      remarks
    else
      countLabel,
    // 备注 that is not the update label still shows (e.g. 高清修复版）.
    if (!entry.isLive && remarks.isNotEmpty && remarks != meta.updateLabel)
      remarks,
    if (!entry.isLive && total.isNotEmpty && total != '0') '共$total集',
  ].where((p) => p.isNotEmpty).toList();
  // De-dupe (e.g. group repeated as 类型） keeping first occurrence.
  final seen = <String>{};
  return [
    for (final p in parts)
      if (seen.add(p)) p,
  ];
}

/// `评分 8.5` row label, or null when there is no real score.
/// The rating field is a generic site score (vod_score), not a
/// confirmed 豆瓣 score, so it is never labelled 豆瓣； a `0.0`
/// placeholder is hidden instead of shown as a real rating.
String? detailRatingLabel(String rating, {String label = '评分'}) {
  final text = rating.trim();
  if (text.isEmpty) return null;
  final value = double.tryParse(text.replaceAll(RegExp(r'[^0-9.]'), ''));
  if (value != null && value <= 0) return null;
  return '$label $text';
}

/// Where the detail page's big play button goes (FongMi
/// 「继续播放」): the history episode at its saved position when
/// there is real progress, otherwise the first episode.
class ContinuePlayTarget {
  const ContinuePlayTarget({
    required this.label,
    required this.sideLabel,
    required this.episodeIndex,
    required this.resume,
  });

  /// 继续播放 / 播放.
  final String label;

  /// Episode name beside the button （第05集）, or 已看 mm:ss for a
  /// single-episode title; '' when there is nothing factual to add.
  final String sideLabel;

  /// Index into playableEpisodes, or -1 to stay on the episode
  /// already loaded (history episode no longer in the list).
  final int episodeIndex;

  /// True when [episodeIndex] should open at the saved position
  /// (the existing resume path), false for a from-start play.
  final bool resume;
}

ContinuePlayTarget resolveContinuePlay({
  required List<Episode> episodes,
  HistoryEntry? history,
}) {
  String clock(int ms) {
    final d = Duration(milliseconds: ms);
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  // Same threshold as AppState.resumePositionMs: under 5s is not
  // progress worth resuming.
  if (history != null && history.positionMs > 5000) {
    final idx = episodes.indexWhere((e) => e.name == history.episodeName);
    final name = idx >= 0 ? episodes[idx].name : history.episodeName;
    return ContinuePlayTarget(
      label: '继续播放',
      sideLabel: name.isNotEmpty && name != '播放'
          ? name
          : '已看 ${clock(history.positionMs)}',
      episodeIndex: idx,
      resume: true,
    );
  }
  final first = episodes.isEmpty ? '' : episodes.first.name;
  return ContinuePlayTarget(
    label: '播放',
    sideLabel: episodes.length > 1 && first.isNotEmpty && first != '播放'
        ? first
        : '',
    episodeIndex: 0,
    resume: false,
  );
}

/// Whether an episode/line is a 网盘 (cloud-drive) source:
/// [Episode.isPanShare] (panDriveId, added by the parallel v0.20
/// subtask) when present, else judged from the flag/line name and
/// the address host. This drives the 网盘 badge; playback stays on
/// the existing path until the parent wires the drive flow.
bool episodeLooksPan(Episode episode) {
  if (episode.isPanShare) return true;
  const nameHints = [
    '网盘',
    '夸克',
    '阿里云盘',
    '百度网盘',
    '迅雷云盘',
    '天翼云盘',
    '移动云盘',
    'UC网盘',
    '115网盘',
    'pan',
  ];
  final flag = episode.flag.toLowerCase();
  if (nameHints.any((h) => flag.contains(h.toLowerCase()))) return true;
  final host = Uri.tryParse(episode.url.trim())?.host.toLowerCase() ?? '';
  if (host.isEmpty) return false;
  const hostHints = [
    'pan.baidu',
    'drive.uc',
    'quark',
    'aliyundrive',
    'alipan',
    'cloud.189',
    '115.com',
    'drive.xunlei',
    'caiyun',
    'yun.139',
  ];
  return host.startsWith('pan.') ||
      host.contains('.pan.') ||
      hostHints.any(host.contains);
}

bool lineLooksPan(EpisodeLine line) {
  if (const ['网盘', '夸克', '阿里云盘', '百度网盘'].any(line.name.contains)) {
    return true;
  }
  if (line.items.isEmpty) return false;
  // Majority, not every: one episode may already carry a resolved
  // CDN address while the rest still point at the drive.
  final pan = line.items.where((i) => episodeLooksPan(i.episode)).length;
  return pan * 2 > line.items.length;
}

/// Detail-page horizontal swipe → line-tab delta: swipe left goes
/// to the next line (+1), swipe right to the previous (-1), null
/// for anything that is not a deliberate horizontal swipe. The
/// displacement threshold + direction ratio keep vertical detail
/// scrolling (and diagonal scroll flings) from switching lines;
/// the duration cap keeps slow drags/selection from counting.
/// Raw-pointer tracking in the page additionally excludes swipes
/// that start on the horizontally scrolling line/range tab rows,
/// so scrolling the tabs themselves never switches lines.
int? detailSwipeLineDelta({
  required double dx,
  required double dy,
  required Duration duration,
}) {
  if (duration > const Duration(milliseconds: 800)) return null;
  if (dx.abs() < 64) return null;
  if (dx.abs() < dy.abs() * 1.8) return null;
  return dx < 0 ? 1 : -1;
}

/// 片头/片尾 marker icon (FongMi bottom-bar language): a flag on a
/// timeline. 片头 = flag at the start with fast-forward chevrons
/// (jump past the intro to the mark); 片尾 = chevrons running into
/// the end flag (skip the credits into the next episode). Drawn
/// rather than borrowed from Material so it never reads as
/// 上一集/下一集 (skip_previous/skip_next) at a glance.
class SkipMarkIcon extends StatelessWidget {
  const SkipMarkIcon({
    super.key,
    required this.intro,
    required this.color,
    this.size = 22,
  });

  final bool intro;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: intro ? '片头标记' : '片尾标记',
      child: CustomPaint(
        size: Size.square(size),
        painter: _SkipMarkPainter(intro: intro, color: color),
      ),
    );
  }
}

class _SkipMarkPainter extends CustomPainter {
  const _SkipMarkPainter({required this.intro, required this.color});

  final bool intro;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 24;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2 * s
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()..color = color;
    // Timeline the mark sits on.
    canvas.drawLine(Offset(3 * s, 20 * s), Offset(21 * s, 20 * s), stroke);
    if (intro) {
      // Flag pole at the start, flag flying right, chevrons after it.
      canvas.drawLine(Offset(5 * s, 20 * s), Offset(5 * s, 4 * s), stroke);
      final flag = Path()
        ..moveTo(5 * s, 4 * s)
        ..lineTo(13 * s, 7 * s)
        ..lineTo(5 * s, 10 * s)
        ..close();
      canvas.drawPath(flag, fill);
      for (final dx in [14.0, 18.0]) {
        final chevron = Path()
          ..moveTo(dx * s, 11 * s)
          ..lineTo((dx + 3) * s, 14.5 * s)
          ..lineTo(dx * s, 18 * s);
        canvas.drawPath(chevron, stroke);
      }
    } else {
      // Chevrons running into the end flag (pole at the right,
      // flag flying left over the credits).
      for (final dx in [3.0, 7.0]) {
        final chevron = Path()
          ..moveTo(dx * s, 11 * s)
          ..lineTo((dx + 3) * s, 14.5 * s)
          ..lineTo(dx * s, 18 * s);
        canvas.drawPath(chevron, stroke);
      }
      canvas.drawLine(Offset(19 * s, 20 * s), Offset(19 * s, 4 * s), stroke);
      final flag = Path()
        ..moveTo(19 * s, 4 * s)
        ..lineTo(11 * s, 7 * s)
        ..lineTo(19 * s, 10 * s)
        ..close();
      canvas.drawPath(flag, fill);
    }
  }

  @override
  bool shouldRepaint(_SkipMarkPainter old) =>
      old.intro != intro || old.color != color;
}

/// FongMi-style detail header: banner poster with gradient + big
/// title, meta line （年份·地区·类型·更新状态）, rating row,
/// 导演/主演， then the big 继续播放/播放 button with the target
/// episode beside it. Presentational (like [PlayerBottomBar]) so
/// the layout is widget-testable without a player; the synopsis,
/// 选集 and download sections stay in the page below it.
class PlayerDetailHeader extends StatelessWidget {
  const PlayerDetailHeader({
    super.key,
    required this.entry,
    required this.meta,
    required this.metaParts,
    this.continueTarget,
    this.onContinue,
    this.nowPlaying,
    this.nextPlaying,
  });

  final MediaEntry entry;
  final DetailMeta meta;
  final List<String> metaParts;

  /// Null hides the big play button (live channels).
  final ContinuePlayTarget? continueTarget;
  final VoidCallback? onContinue;

  /// Live EPG lines, when known.
  final String? nowPlaying;
  final String? nextPlaying;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final muted = scheme.onSurface.withValues(alpha: 0.72);
    final rating = detailRatingLabel(entry.rating);
    final douban = detailRatingLabel(entry.doubanRating, label: '豆瓣');
    final director = entry.director.trim().isNotEmpty
        ? entry.director.trim()
        : meta.director;
    final actors = entry.actors.trim().isNotEmpty
        ? entry.actors.trim()
        : meta.actors;
    final credits = [
      if (director.isNotEmpty) '导演  $director',
      if (actors.isNotEmpty) '主演  $actors',
    ].join('  ·  ');
    final updatedAt = entry.updatedAt.trim().isNotEmpty
        ? entry.updatedAt.trim()
        : meta.updatedAt;
    final sourceLine = [
      if (entry.siteName.trim().isNotEmpty) '来源  ${entry.siteName.trim()}',
      if (updatedAt.isNotEmpty) '更新  $updatedAt',
    ].join('  ·  ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Banner: the poster stretched as a backdrop, dark gradient
        // rising from the bottom, big title on it (reference fig.2).
        ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: SizedBox(
            height: 148,
            width: double.infinity,
            child: Stack(
              fit: StackFit.expand,
              children: [
                PosterImage(
                  url: entry.poster,
                  title: entry.title,
                  decodeWidth: 900,
                ),
                const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Colors.transparent,
                        Color(0x33000000),
                        Color(0xB3000000),
                      ],
                      stops: [0.35, 0.65, 1],
                    ),
                  ),
                ),
                Positioned(
                  left: 16,
                  right: 16,
                  bottom: 12,
                  child: Text(
                    entry.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 26,
                      height: 1.15,
                      fontWeight: FontWeight.w900,
                      shadows: [Shadow(color: Colors.black54, blurRadius: 8)],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (metaParts.isNotEmpty) ...[
          const SizedBox(height: 14),
          Text(
            metaParts.join('  ·  '),
            style: TextStyle(fontSize: 13.5, color: muted, height: 1.4),
          ),
        ],
        if (rating != null || douban != null) ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 14,
            children: [
              for (final label in [rating, douban])
                if (label != null)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.star_rounded,
                        size: 16,
                        color: Color(0xFFE3C878),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        label,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w800,
                          color: MochiColors.coral,
                        ),
                      ),
                    ],
                  ),
            ],
          ),
        ],
        if (credits.isNotEmpty) ...[
          const SizedBox(height: 8),
          // Full credits, wrapped (v0.28): cast lists were cut at
          // two lines, hiding exactly who is in the title.
          Text(
            credits,
            style: TextStyle(fontSize: 13.5, color: muted, height: 1.5),
          ),
        ],
        if (sourceLine.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            sourceLine,
            style: TextStyle(fontSize: 12.5, color: muted, height: 1.45),
          ),
        ],
        if (nowPlaying != null) ...[
          const SizedBox(height: 10),
          Text(
            '正在播出：$nowPlaying',
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          if (nextPlaying != null)
            Text('接下来：$nextPlaying', style: TextStyle(color: muted)),
        ],
        if (continueTarget != null) ...[
          const SizedBox(height: 16),
          // Cap the button at the row width (v0.25): its 168dp
          // minimum plus a large text scaler could exceed a
          // narrow (320dp / split-screen) detail column and
          // overflow the Row; the side label keeps ≥48dp.
          LayoutBuilder(
            builder: (context, constraints) {
              final sideReserve = continueTarget!.sideLabel.isNotEmpty
                  ? 14.0 + 48.0
                  : 0.0;
              final buttonMax = math.max(
                0.0,
                constraints.maxWidth - sideReserve,
              );
              return Row(
                children: [
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: buttonMax),
                    child: FilledButton.icon(
                      onPressed: onContinue,
                      icon: const Icon(Icons.play_arrow_rounded, size: 22),
                      label: Text(
                        continueTarget!.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(168, 52),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                    ),
                  ),
                  if (continueTarget!.sideLabel.isNotEmpty) ...[
                    const SizedBox(width: 14),
                    Expanded(
                      child: Text(
                        continueTarget!.sideLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 14, color: muted),
                      ),
                    ),
                  ],
                ],
              );
            },
          ),
        ],
      ],
    );
  }
}

/// Playback rates offered by the bottom-bar cycle button and the
/// detailed chips in 更多 (same list, two depths).
const playbackRates = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0];

/// Next rate when tapping 倍速: step up, wrap from fastest to slowest.
double nextPlaybackRate(double current) {
  for (final r in playbackRates) {
    if (r > current + 0.001) return r;
  }
  return playbackRates.first;
}

/// 画面比例 modes, index-aligned with settings.playerAspect.
const playerAspectNames = ['默认', '填充', '16:9', '4:3', '原始'];

/// Top-bar subtitle, FongMi style: 第01集 · 主线路 · 1920×1080.
/// Unknown parts (resolution before first frame, placeholder episode
/// name) are omitted rather than faked.
String buildPlayerSubtitle({
  required String episodeName,
  required String lineLabel,
  int? width,
  int? height,
  bool isLive = false,
  String group = '',
}) {
  final parts = <String>[
    if (isLive) ...[
      if (group.isNotEmpty && group != '未分组') group,
      '直播',
    ] else if (episodeName.isNotEmpty && episodeName != '播放')
      episodeName,
    if (lineLabel.isNotEmpty) lineLabel,
    if (width != null && height != null && width > 0 && height > 0)
      '$width×$height',
  ];
  return parts.join(' · ');
}

/// Playback error panel: its own bounded, scrollable region so the
/// message never slides under the player controls (the controls are
/// hidden while this shows — see _buildVideoArea). Works in the
/// small portrait 16:9 window and fullscreen landscape alike: the
/// panel caps at [maxHeight] and scrolls internally instead of
/// overflowing. Headline is human-readable; the raw exception lives
/// behind the expandable 原始错误详情 with a copy button.
class PlayerErrorPanel extends StatefulWidget {
  const PlayerErrorPanel({
    super.key,
    required this.message,
    this.probeInfo,
    this.lineInfo,
    this.detail,
    this.maxHeight,
    this.onRetry,
    this.onSwitchLine,
    this.onPickEpisode,
    this.pickLabel = '选集',
    this.onExitFullscreen,
    this.copyableUrl,
    this.onCopied,
    this.useSafeArea = false,
  });

  final String message;
  final String? probeInfo;
  final String? lineInfo;

  /// Raw exception text for the expandable detail section.
  final String? detail;
  final double? maxHeight;
  final VoidCallback? onRetry;
  final VoidCallback? onSwitchLine;
  final VoidCallback? onPickEpisode;
  final String pickLabel;
  final VoidCallback? onExitFullscreen;
  final String? copyableUrl;
  final VoidCallback? onCopied;

  /// True only in fullscreen (notch avoidance); in the portrait
  /// window SafeArea would waste status-bar height inside the
  /// already-small 16:9 area.
  final bool useSafeArea;

  @override
  State<PlayerErrorPanel> createState() => _PlayerErrorPanelState();
}

class _PlayerErrorPanelState extends State<PlayerErrorPanel> {
  bool _detailExpanded = false;

  @override
  Widget build(BuildContext context) {
    final detail = widget.detail?.trim() ?? '';
    final outlineStyle = OutlinedButton.styleFrom(
      foregroundColor: Colors.white,
      side: const BorderSide(color: Colors.white70),
    );
    return Container(
      color: Colors.black.withValues(alpha: 0.88),
      child: SafeArea(
        left: widget.useSafeArea,
        right: widget.useSafeArea,
        top: widget.useSafeArea,
        bottom: widget.useSafeArea,
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 560,
              maxHeight: widget.maxHeight ?? double.infinity,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.cloud_off_rounded,
                    color: Color(0xFFFFC24B),
                    size: 30,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    widget.message,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      height: 1.45,
                    ),
                  ),
                  if (widget.probeInfo != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      widget.probeInfo!,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Color(0xFF8FE3D4),
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                  if (widget.lineInfo != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      widget.lineInfo!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 11,
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: [
                      if (widget.onRetry != null)
                        FilledButton.icon(
                          onPressed: widget.onRetry,
                          icon: const Icon(Icons.refresh_rounded, size: 18),
                          label: const Text('重新播放'),
                        ),
                      if (widget.onSwitchLine != null)
                        OutlinedButton.icon(
                          onPressed: widget.onSwitchLine,
                          icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                          label: const Text('切换线路'),
                          style: outlineStyle,
                        ),
                      if (widget.onPickEpisode != null)
                        OutlinedButton.icon(
                          onPressed: widget.onPickEpisode,
                          icon: const Icon(Icons.list_alt_rounded, size: 18),
                          label: Text(widget.pickLabel),
                          style: outlineStyle,
                        ),
                      if (widget.copyableUrl != null)
                        OutlinedButton.icon(
                          onPressed: () async {
                            await Clipboard.setData(
                              ClipboardData(text: widget.copyableUrl!),
                            );
                            widget.onCopied?.call();
                          },
                          icon: const Icon(Icons.copy_rounded, size: 18),
                          label: const Text('复制地址'),
                          style: outlineStyle,
                        ),
                      if (widget.onExitFullscreen != null)
                        OutlinedButton.icon(
                          onPressed: widget.onExitFullscreen,
                          icon: const Icon(
                            Icons.fullscreen_exit_rounded,
                            size: 18,
                          ),
                          label: const Text('退出全屏'),
                          style: outlineStyle,
                        ),
                    ],
                  ),
                  if (detail.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    TextButton.icon(
                      onPressed: () =>
                          setState(() => _detailExpanded = !_detailExpanded),
                      icon: Icon(
                        _detailExpanded
                            ? Icons.expand_less_rounded
                            : Icons.expand_more_rounded,
                        size: 18,
                        color: Colors.white70,
                      ),
                      label: Text(
                        _detailExpanded ? '收起原始错误详情' : '查看原始错误详情',
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 12,
                        ),
                      ),
                    ),
                    if (_detailExpanded) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: SelectableText(
                          detail,
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 11,
                            height: 1.4,
                          ),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(text: detail));
                          widget.onCopied?.call();
                        },
                        icon: const Icon(
                          Icons.copy_rounded,
                          size: 16,
                          color: Colors.white70,
                        ),
                        label: const Text(
                          '复制详情',
                          style: TextStyle(color: Colors.white70, fontSize: 12),
                        ),
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Full playback screen backed by libmpv (media_kit).
///
/// Gestures: tap = toggle controls, double-tap sides = ±10s,
/// vertical drag right half = volume, left half = brightness overlay,
/// horizontal drag = scrub.
class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    required this.entry,
    this.episodeIndex = 0,
    this.externalSubtitleUrl,
    this.externalSubtitleHeaders = const {},
    this.startFullscreen = false,
    this.startNightMode = false,
  });

  final MediaEntry entry;
  final int episodeIndex;

  /// Channel switching from fullscreen keeps the new page fullscreen.
  final bool startFullscreen;

  /// Night-mode filter carried over a channel switch.
  final bool startNightMode;

  /// Same-name subtitle found next to a WebDAV video, if any.
  final String? externalSubtitleUrl;
  final Map<String, String> externalSubtitleHeaders;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> with WidgetsBindingObserver {
  late final Player _player;
  late final VideoController _controller;
  late int _episodeIndex;

  bool _controlsVisible = true;
  bool _fullscreen = false;
  bool _playing = false;
  bool _buffering = true;

  /// User cancelled the current load (v0.28.29): the open seq is
  /// invalidated and late buffering=true events from the aborted
  /// stream must not resurrect the pill. Cleared on next open.
  bool _loadCancelled = false;
  String? _phaseLabel;
  // Position/duration/hint/brightness update many times per second;
  // they live in notifiers so only the progress bar / overlay rebuild,
  // never the whole page (v0.8 jank fix).
  final ValueNotifier<Duration> _positionN = ValueNotifier(Duration.zero);
  final ValueNotifier<Duration> _durationN = ValueNotifier(Duration.zero);
  final ValueNotifier<double?> _scrubN = ValueNotifier(null);
  final ValueNotifier<String?> _gestureHintN = ValueNotifier(null);
  final ValueNotifier<double> _brightnessShadeN = ValueNotifier(0);
  Duration get _position => _positionN.value;
  Duration get _duration => _durationN.value;
  double _rate = 1.0;
  double _volume = 100;
  int _aspectIndex = 0;
  int _lineIndex = 0;

  /// Detail 选集 browsing state (v0.17 line tabs): which line tab /
  /// range tab the user last picked, scoped to an entry id so a
  /// cross-site entry swap falls back to following the playing
  /// episode. Null = follow the current episode's line/range.
  int? _detailLineTab;
  int? _detailRangeStart;
  String? _detailTabEntryId;

  /// History as it stood when the page opened, for the detail
  /// 继续播放 button. Snapshotted because opening playback itself
  /// records history (current episode, position ~0), which would
  /// otherwise erase the resume point the button points at.
  HistoryEntry? _openedHistory;

  /// Detail swipe-to-switch-line raw pointer tracking (see
  /// [detailSwipeLineDelta]). Listener-based, not a drag
  /// recognizer, so it never enters the gesture arena against the
  /// vertical ListView, episode buttons, or the horizontal tab
  /// rows; it only observes and acts on pointer-up.
  int? _detailSwipePointer;
  Offset? _detailSwipeStart;
  DateTime? _detailSwipeStartAt;
  bool _detailSwipeExcluded = false;

  /// Bounds of the detail tab rows: a swipe starting there is
  /// scrolling the tabs, not switching lines. Only attached in the
  /// detail picker (heading != null), never in the 选集 sheet, so
  /// the keys are never in the tree twice.
  final _lineTabsKey = GlobalKey();
  final _rangeTabsKey = GlobalKey();
  String? _errorText;

  /// Raw exception text behind [_errorText], shown only in the
  /// error panel's expandable 详情 (copyable); headline stays human.
  String? _errorDetailText;

  /// Direct stream resolved from a needsResolve episode (remote /
  /// XPath / drpy play page), cached per episode so retries and
  /// soft-decode fallback don't re-resolve. Keyed by
  /// [_episodeCacheKey]; a different episode simply misses.
  Episode? _resolvedEpisode;
  String? _resolvedForKey;

  /// User-picked parses interface （更多 → 解析接口） and its result
  /// for the current episode+line. Null override = 直连. The key
  /// scopes the override: switching episode/line invalidates it.
  ParseInterface? _activeParse;
  ({String url, Map<String, String> headers})? _parseOverride;
  String? _parseOverrideKey;
  bool _resolvingParse = false;

  /// Cross-site fallback replaces the playing entry in place (same
  /// title/episode from another of the user's sites); null = the
  /// entry the page was opened with.
  MediaEntry? _entryOverride;

  /// Auto-recovery round (v0.23, see [RecoverySession]): every
  /// line / parses interface / site is claimed at most once
  /// per round and every automatic failure claims budget, so
  /// a dead source ends at the error panel instead of cycling
  /// through sources. Reset only by manual switch/refresh/
  /// retry, a new episode, or sustained playback — never by
  /// an automatic stage. (Pre-v0.23 the tried-line set was
  /// keyed by episode name and reset whenever rotation landed
  /// on a line naming the episode differently, and resolve
  /// failures inside open bypassed the attempt cap entirely:
  /// together they looped source switching forever.)
  bool _recovering = false;
  bool _crossSearchDone = false;

  /// Local header retry (v0.28.49, AI removed): on 403/401
  /// anti-hotlink rejections, retry with up to two alternate
  /// UA/Referer variants before the cross-source ladder.
  Map<String, String>? _headerOverride;
  int _headerVariantIndex = 0;
  RecoverySession _recovery = RecoverySession();
  final List<String> _recoveryNotes = [];

  /// Human final-panel message from an open-time failure
  /// （网盘 guidance / 解析失败 summary / unplayable address),
  /// preserved through the recovery ladder so giving up does
  /// not replace it with a classified raw error.
  String? _recoveryFinalMessage;
  String? _recoveryCopyableUrl;

  /// Sustained-playback tracking for [recoveryResetEarned].
  DateTime? _playingSince;
  Duration? _positionAtPlayingStart;

  /// Per-interface failure reasons from the recovery ladder, e.g.
  /// `「西瓜」证书有问题` — summarized in the error panel.
  final List<String> _parseFailureNotes = [];

  /// Episode key whose resolve chain already failed end-to-end:
  /// retries of it skip the WebView stage (no repeated UI popups);
  /// manual retry clears this.
  String? _chainFailedKey;

  /// Unplayable address (magnet/ed2k) shown in the error panel with
  /// a copy button; null for ordinary playback errors.
  String? _copyableUrl;
  String? _probeInfo;
  bool _opening = true;
  bool _longPressSpeed = false;

  /// Current drag started on the control chrome; video-area
  /// drag gestures must ignore it (v0.23).
  bool _dragFromControls = false;
  bool _skipOutroDone = false;

  /// Start position (片头 skip / resume) still being verified
  /// for the current open; see [startAtNeedsEnforce]. Cleared
  /// when reached, when the user seeks manually, or when the
  /// bounded window expires.
  Duration? _pendingStartAt;
  int _pendingStartSeq = -1;
  int _pendingStartAttempts = 0;
  DateTime? _pendingStartSince;
  DateTime? _pendingStartLastAttempt;

  /// Open sequence whose natural EOF already auto-advanced,
  /// so a repeated completed event cannot skip twice.
  int _completedHandledSeq = -1;

  /// Open sequence that already auto-advanced (片尾/EOF), so
  /// the outro position check and the completed listener
  /// firing for the same stream cannot advance twice and race
  /// two opens on one mpv handle (v0.23).
  int _advancedFromSeq = -1;

  /// Timestamps of recent automatic episode advances (EOF/outro)
  /// for the [autoAdvanceAllowed] circuit breaker.
  final List<DateTime> _recentAutoAdvances = [];
  static const _pipChannel = MethodChannel('mochiplay/pip');
  Timer? _hideTimer;
  final List<DateTime> _bufferStalls = [];
  bool _stallHintShown = false;

  /// Stall判死 tracking (v0.28.22): when the current buffering
  /// episode began + the position then (advance resets it —
  /// 顺读 alive), the timeout timer armed for it, and when the
  /// last automatic stall switch fired (cooldown).
  DateTime? _bufferingSince;
  Duration _bufferingStartPosition = Duration.zero;
  Timer? _stallTimer;
  DateTime? _lastAutoStallSwitchAt;
  bool _locked = false;
  bool _nightMode = false;

  /// Recorded-but-unconfirmed 片头/片尾 points (two-tap marking).
  /// At most one of each; both expire after [skipConfirmWindow]
  /// and are bound to the open they were recorded against
  /// ([skipPendingStillApplies]).
  int? _pendingIntroSeconds;
  int? _pendingOutroSeconds;
  DateTime? _pendingIntroAt;
  DateTime? _pendingOutroAt;
  int? _pendingIntroOpenSeq;
  int? _pendingOutroOpenSeq;
  Timer? _pendingSkipTimer;

  /// Coalesced 片头 seek (v0.23): 微调 tap bursts and seeks
  /// closer than [skipSeekMinInterval] collapse into one mpv
  /// seek, re-validated when it fires.
  Timer? _skipSeekTimer;
  DateTime? _lastSkipSeekAt;
  int? _queuedSkipSeekIntroSeconds;
  int _queuedSkipSeekOpenSeq = -1;

  /// Throttle for stream-listener error logging (position
  /// ticks ~4/s must not flood the error log).
  final Map<String, DateTime> _listenerErrorLoggedAt = {};

  /// Bumped whenever panel-visible state changes outside the sheet
  /// (pending skip marks, lock/night, rate/aspect, volume) so an
  /// open 更多 panel rebuilds immediately instead of going stale.
  final ValueNotifier<int> _panelVersionN = ValueNotifier(0);
  double _volumeBeforeMute = 100;
  int? _videoWidth;
  int? _videoHeight;

  /// Clarity (v0.16): per-episode temporary override from the
  /// 画质 sheet; null = settings (+ mobile saver). Reset on
  /// episode/channel change. [_effectiveQuality] is what the
  /// current open actually used.
  PlaybackQuality? _qualityOverride;
  PlaybackQuality _effectiveQuality = PlaybackQuality.auto;
  NetworkKind _networkKind = NetworkKind.unknown;

  /// True when handing over to a successor page that keeps our
  /// orientation (fullscreen channel switch): dispose must not reset
  /// the orientation the new page just set.
  bool _keepOrientationOnDispose = false;
  Timer? _sleepTimer;
  Timer? _hintTimer;
  Timer? _watchdog;
  ProxyPlayback? _proxyPlayback;

  /// First frame of the current open is on screen (v0.24): set
  /// ONLY by position advance / duration / video width arriving,
  /// never by media_kit's optimistic `playing=true` (which fires
  /// before any frame and used to cancel the start watchdog,
  /// leaving dead lines black-screened indefinitely).
  bool _startedPlaying = false;

  /// True between issuing mpv open and first frame; stale
  /// position/duration/width ticks from the previous stream
  /// (still playing while the next resolves) must not mark the
  /// new open as started (v0.24).
  bool _awaitingFirstFrame = false;

  /// When the current open was armed (watchdog / stall grace).
  DateTime? _openArmedAt;

  /// Position baseline for first-frame advance detection.
  Duration _positionBaseline = Duration.zero;
  Duration _lastPositionValue = Duration.zero;
  DateTime? _lastPositionAdvanceAt;
  DateTime? _firstFrameAt;
  int _cacheGrowMb = 0;
  DateTime? _lastSeekAt;

  /// mpv error fingerprints already handled for the current open
  /// (v0.24 burst de-duplication; cleared on every open).
  final Set<String> _handledErrorFingerprints = {};

  /// Most recent recovery/reconnect reason, shown in 播放信息 and
  /// mirrored to ErrorLog (v0.24).
  String? _lastReconnectReason;

  /// Extensionless live HLS probe results by URL (v0.24): probed
  /// in parallel with the first (direct) open; a positive result
  /// routes the NEXT open (refresh / reconnect / line switch)
  /// through the local proxy. Definitive answers only.
  final Map<String, bool> _extensionlessHlsCache = {};
  final Set<String> _extensionlessProbeInFlight = {};
  late final AppState _appState;
  Object? _playbackToken;
  Future<Object>? _acquireFuture;
  bool _disposed = false;
  bool _playerDisposed = false;
  bool _pipActive = false;
  DateTime? _pipEnteredAt;
  bool _pausedByLifecycle = false;

  /// Serial mpv op queue (v0.28.36): seeks coalesce, play/pause
  /// keep order against seeks instead of racing the demuxer.
  final MpvOpQueue _mpvOps = MpvOpQueue();
  Timer? _prewarmNextTimer;
  DateTime? _lastHistorySaveAt;
  int _lastHistorySaveMs = -1;
  int _openSeq = 0;

  /// Last applied mpv property signature (v0.28.48): reopen /
  /// episode switch with identical settings skips ~25 platform
  /// round trips on the first-frame path.
  String? _lastMpvSignature;
  bool _everOpened = false;
  Duration? _dragTarget;
  final List<StreamSubscription<dynamic>> _subs = [];

  MediaEntry get entry => _entryOverride ?? widget.entry;
  Episode get episode =>
      entry.playableEpisodes[_episodeIndex.clamp(
        0,
        entry.playableEpisodes.length - 1,
      )];
  List<String> get _lines => episode.lines;

  /// Single收口 for play addresses: every consumer (proxy, probe,
  /// mpv, error panel) sees the normalized form (thunder:// decoded,
  /// //host completed, unsafe chars encoded…).
  String get _currentUrl =>
      normalizePlayUrl(_lines[_lineIndex.clamp(0, _lines.length - 1)]);

  String get _episodeCacheKey =>
      '${entry.id}|$_episodeIndex|${episode.url}|${episode.flag}';
  String get _parseKey => '$_episodeCacheKey|$_lineIndex';

  /// Parse override in effect for the current episode+line, if any.
  ({String url, Map<String, String> headers})? get _effectiveParse =>
      _parseOverrideKey == _parseKey ? _parseOverride : null;

  /// This show's effective 片头/片尾 mark (v0.21 per-show,
  /// legacy global as default). Read fresh from settings so
  /// a mark saved mid-playback applies to the next episode
  /// without reopening the page. Keyed by site+title only:
  /// episode and line switches keep it.
  SkipMark get _skipMark => _appState.settings.effectiveSkipMark(
    siteKey: entry.siteKey,
    title: entry.title,
  );

  String get _lineLabel => _lines.length <= 1
      ? '主线路'
      : _lineIndex == 0
      ? '主线路 1/${_lines.length}'
      : '备用线路 $_lineIndex/${_lines.length}';

  @override
  void initState() {
    super.initState();
    _episodeIndex = math.min(
      math.max(widget.episodeIndex, 0),
      entry.playableEpisodes.length - 1,
    );
    _appState = context.read<AppState>();
    _openedHistory = _appState.history
        .where((h) => h.entry.id == entry.id)
        .firstOrNull;
    // Load persisted download tasks so the detail download section
    // and episode badges show real 已下载/下载中 state.
    unawaited(DownloadService.instance.ensureInitialized(state: _appState));
    _nightMode = widget.startNightMode;
    if (widget.startFullscreen) {
      _fullscreen = true;
      // ignore: unawaited_futures
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      // ignore: unawaited_futures
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    }
    WidgetsBinding.instance.addObserver(this);
    _aspectIndex = _appState.settings.playerAspect;
    if (_appState.settings.rememberRate) {
      _rate = _appState.settings.lastRate.clamp(0.5, 3.0);
    }
    _armSleepTimer();
    _player = Player();
    final settings = _appState.settings;
    _controller = VideoController(
      _player,
      configuration: VideoControllerConfiguration(hwdec: settings.hwdec),
    );
    _subs.addAll([
      _player.stream.playing.listen((v) {
        _guardListener('playing', () {
          if (!mounted || _disposed) return;
          if (v != _playing) {
            setState(() => _playing = v);
            _panelVersionN.value++;
          }
          if (v) {
            // v0.24: playing=true is optimistic (media_kit sets it
            // before the first frame). It must NOT cancel the
            // watchdog, mark started, or clear the opening state —
            // _markFirstFrame does that when a frame really lands.
            if (_startedPlaying) {
              if (_errorText != null || _opening) {
                setState(() {
                  _errorText = null;
                  _errorDetailText = null;
                  _opening = false;
                });
              }
              _playingSince ??= DateTime.now();
              _positionAtPlayingStart ??= _position;
            }
          } else {
            _playingSince = null;
            _positionAtPlayingStart = null;
          }
        });
      }),
      _player.stream.buffering.listen((v) {
        _guardListener('buffering', () {
          if (!mounted || _disposed) return;
          if (_loadCancelled && v) return;
          final was = _buffering;
          if (v != _buffering) setState(() => _buffering = v);
          // v0.24: count false→true transitions only, ignoring
          // opening and the 3s after a seek (see [shouldCountStall]).
          // Past stalls are NOT cleared on recovery — with
          // transition counting that would cap the count at 1 and
          // the hint could never fire; _noteStall prunes by age.
          final now = DateTime.now();
          // Stall判死 episode tracking (v0.28.22): a buffering
          // episode after first frame arms the timeout; recovery
          // (buffering=false) disarms it. Opening-phase buffering
          // is the start watchdog's job, not this one.
          if (v && !was && _startedPlaying && !_opening) {
            _armStallTimer();
          } else if (!v && was) {
            _disarmStallTimer();
          }
          if (_errorText == null &&
              shouldCountStall(
                wasBuffering: was,
                nowBuffering: v,
                opening: _opening,
                startedPlaying: _startedPlaying,
                sinceOpen: _openArmedAt == null
                    ? null
                    : now.difference(_openArmedAt!),
                sinceSeek: _lastSeekAt == null
                    ? null
                    : now.difference(_lastSeekAt!),
              )) {
            _noteStall();
          }
        });
      }),
      _player.stream.position.listen((v) {
        _guardListener('position', () {
          if (_disposed) return;
          // ~4 updates/sec is plenty for the progress bar; seeks jump
          // immediately via _seekTo. No setState: notifier only.
          final diff = (v - _positionN.value).inMilliseconds.abs();
          if (diff >= 250 || v < _positionN.value) _positionN.value = v;
          // First-frame / progress tracking (v0.24): real advance
          // past the open baseline is what proves a frame landed.
          if (v > _lastPositionValue + const Duration(milliseconds: 200)) {
            _lastPositionAdvanceAt = DateTime.now();
          }
          // 顺读判死 guard (v0.28.22): position advancing during
          // a buffering episode means the line is slow but alive
          // — restart the episode clock from here.
          if (_bufferingSince != null &&
              v > _bufferingStartPosition + const Duration(seconds: 2)) {
            _armStallTimer();
          }
          _lastPositionValue = v;
          if (!_startedPlaying &&
              v > _positionBaseline + const Duration(milliseconds: 500)) {
            _markFirstFrame();
          }
          _enforcePendingStartAt(v);
          _maybeEarnRecoveryReset(v);
          _maybeSkipOutro(v);
          _maybeSaveHistoryThrottled(v);
        });
      }),
      _player.stream.duration.listen((v) {
        _guardListener('duration', () {
          if (!_disposed && v != _durationN.value) _durationN.value = v;
          // A real duration arriving proves the demuxer opened the
          // stream (v0.24 first-frame signal).
          if (!_disposed && v > Duration.zero) _markFirstFrame();
          // Duration arriving is often the first moment a dropped
          // start seek can be detected and repaired.
          if (!_disposed) _enforcePendingStartAt(_position);
        });
      }),
      // Natural EOF: auto-advance even when the 片尾 check was
      // missed or no outro mark is set (v0.21; pre-v0.21
      // playback just stopped at the episode end).
      _player.stream.completed.listen((v) {
        _guardListener('completed', () {
          if (!v || _disposed || !mounted) return;
          if (!PlaybackManager.instance.isActive(_playbackToken)) return;
          if (!shouldAutoNextOnCompleted(
            isLive: entry.isLive,
            opening: _opening,
            recovering: _recovering,
            hasNext: _episodeIndex + 1 < entry.playableEpisodes.length,
            alreadyHandled: _completedHandledSeq == _openSeq,
          )) {
            return;
          }
          _completedHandledSeq = _openSeq;
          _advanceToNextEpisode('播放下一集');
        });
      }),
      // Real resolution for the top-bar subtitle (never guessed).
      _player.stream.width.listen((v) {
        if (mounted && !_disposed && v != _videoWidth) {
          setState(() => _videoWidth = v);
        }
        // Video size arriving = a frame exists (v0.24).
        if (!_disposed && v != null && v > 0) _markFirstFrame();
      }),
      _player.stream.height.listen((v) {
        if (mounted && !_disposed && v != _videoHeight) {
          setState(() => _videoHeight = v);
        }
        if (!_disposed && v != null && v > 0) _markFirstFrame();
      }),
      _player.stream.error.listen((e) {
        _guardListener('error', () {
          if (e.isEmpty || !mounted || _disposed) return;
          // A superseded player (stopped by its successor) must not
          // auto-retry/reopen and串音 over the new page.
          if (!PlaybackManager.instance.isActive(_playbackToken)) return;
          _handleMpvError(e);
        });
      }),
    ]);
    _openCurrent();
    _scheduleHide();
    if (!_appState.settings.gestureHintShown) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _showHint('手势：左右滑进度 · 右侧上下滑音量 · 左侧亮度 · 长按倍速');
        _appState.updateSettings(
          _appState.settings.copyWith(gestureHintShown: true),
        );
      });
    }
    _maybeResumePrompt();
  }

  /// Exception isolation for mpv stream listeners (v0.23): a
  /// throw inside a position/duration/completed callback must
  /// never escape into the stream machinery or take playback
  /// down with it. Logged to error_log, throttled per kind so
  /// a persistent fault at 4 ticks/s cannot flood the log.
  void _guardListener(String kind, void Function() body) {
    try {
      body();
    } catch (e, st) {
      final now = DateTime.now();
      final last = _listenerErrorLoggedAt[kind];
      if (last == null || now.difference(last) > const Duration(seconds: 10)) {
        _listenerErrorLoggedAt[kind] = now;
        unawaited(ErrorLog.record('playerListener:$kind', e, st));
      }
    }
  }

  /// Start a fresh automatic-recovery round. Only explicit
  /// user action (manual episode/line switch, refresh,
  /// retry), moving to another episode, or sustained
  /// playback may call this — automatic stages never do, or
  /// claim-once termination (see [RecoverySession]) breaks.
  void _resetRecoverySession() {
    _recovery = RecoverySession();
    _crossSearchDone = false;
    _headerOverride = null;
    _headerVariantIndex = 0;
    _handledErrorFingerprints.clear();
    _recoveryNotes.clear();
    _parseFailureNotes.clear();
    _recoveryFinalMessage = null;
    _recoveryCopyableUrl = null;
  }

  /// Sustained real playback earns a fresh recovery round
  /// (see [recoveryResetEarned]); a line that dies on its
  /// first frames keeps the round's claims.
  void _maybeEarnRecoveryReset(Duration position) {
    if (_recovery.isFresh || _recovering) return;
    final since = _playingSince;
    final startPos = _positionAtPlayingStart;
    if (since == null || startPos == null) return;
    if (recoveryResetEarned(
      playedFor: DateTime.now().difference(since),
      positionAdvance: position - startPos,
    )) {
      _resetRecoverySession();
    }
  }

  /// Become the single active player before opening any media.
  /// Stops (mute+pause+stop, then dispose) whatever player was
  /// active before — including one whose page is still mounted
  /// mid route-transition, which was the串音 root cause.
  Future<Object> _ensureActive() {
    return _acquireFuture ??= PlaybackManager.instance
        .acquire(onStop: _stopForSuccessor)
        .then((token) => _playbackToken = token);
  }

  /// Successor page is taking over: silence immediately, dispose
  /// shortly after (route transition may still be showing this
  /// page's texture; dispose() also runs _shutdownPlayer, guarded).
  Future<void> _stopForSuccessor() async {
    await PlaybackManager.silence(_player);
    // ignore: unawaited_futures
    Future<void>.delayed(const Duration(milliseconds: 900), () {
      if (!PlaybackManager.instance.isActive(_playbackToken)) {
        // ignore: unawaited_futures
        _shutdownPlayer();
      }
    });
  }

  Future<void> _shutdownPlayer() async {
    if (_playerDisposed) return;
    _playerDisposed = true;
    await PlaybackManager.silenceAndDispose(_player);
  }

  bool get _isActivePlayer =>
      !_disposed && PlaybackManager.instance.isActive(_playbackToken);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed) return;
    // PiP flag (v0.28.36): only the paused/inactive that the
    // PiP *entry transition itself* fires (within seconds of
    // entering) is ignored. The old sticky flag swallowed every
    // later lifecycle event, so dismissing the PiP window left
    // audio playing in background with no way to pause it.
    if (_pipActive &&
        (state == AppLifecycleState.paused ||
            state == AppLifecycleState.inactive) &&
        _pipEnteredAt != null &&
        DateTime.now().difference(_pipEnteredAt!) <
            const Duration(seconds: 3)) {
      return;
    }
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _pipActive = false;
      _pipEnteredAt = null;
    }
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
        if (_playing && !_appState.settings.backgroundPlay) {
          _pausedByLifecycle = true;
          // ignore: unawaited_futures
          _player.pause().catchError((_) {});
        }
      case AppLifecycleState.resumed:
        _pipActive = false;
        _pipEnteredAt = null;
        if (_pausedByLifecycle && _isActivePlayer) {
          _pausedByLifecycle = false;
          // ignore: unawaited_futures
          _player.play().catchError((_) {});
        }
      case AppLifecycleState.detached:
        // ignore: unawaited_futures
        PlaybackManager.silence(_player);
    }
  }

  /// First frame of the current open landed (v0.24): position
  /// advance / duration / video size proved it — only now may
  /// the watchdog stand down and the opening state clear.
  /// media_kit's optimistic playing=true never calls this.
  void _markFirstFrame() {
    if (_startedPlaying || _disposed || !_awaitingFirstFrame) return;
    _awaitingFirstFrame = false;
    _startedPlaying = true;
    _firstFrameAt = DateTime.now();
    StartupTrace.mark('first-frame');
    _watchdog?.cancel();
    if (_buffering) _armStallTimer();
    _appState.recordEntryPlaybackResult(entry.id, ok: true);
    // First frame is proof the site plays; write it back so
    // screening verdicts agree with reality (v0.28.3).
    final playedSite = _appState.allSites
        .where((s) => s.key == entry.siteKey)
        .firstOrNull;
    if (playedSite != null) {
      _appState.siteHealth.recordPlaybackSuccess(playedSite);
    }
    _prewarmNextEpisode();
    if (_cacheGrowMb > 0) {
      final growMb = _cacheGrowMb;
      _cacheGrowMb = 0;
      // Force next open to re-apply the small startup cache.
      _lastMpvSignature = null;
      final platform = _player.platform;
      if (platform is NativePlayer) {
        unawaited(
          platform
              .setProperty('demuxer-max-bytes', '${growMb * 1024 * 1024}')
              .catchError((_) {}),
        );
      }
    }
    if (_playing) {
      _playingSince ??= DateTime.now();
      _positionAtPlayingStart ??= _position;
    }
    if (mounted && (_errorText != null || _opening)) {
      setState(() {
        _errorText = null;
        _errorDetailText = null;
        _opening = false;
        _phaseLabel = null;
      });
    }
  }

  /// Buffered seconds ahead of the playhead, when mpv reports a
  /// buffer position; null when unknown (v0.24 diagnostics).
  double? get _bufferedAheadSecs {
    try {
      final ahead = _player.state.buffer - _position;
      if (ahead <= Duration.zero) return 0;
      return ahead.inMilliseconds / 1000;
    } catch (_) {
      return null;
    }
  }

  /// Record why a recovery stage fired (v0.24): ErrorLog line
  /// with stage / reason / buffered seconds, and the same text
  /// kept for the 播放信息 panel's 最近重连原因 row. No URLs.
  void _noteRecoveryReason(String stage, String reason) {
    final buffered = _bufferedAheadSecs;
    final text =
        '$stage：${_classifyError(reason)}'
        '${buffered == null ? '' : '（缓冲 ${buffered.toStringAsFixed(1)}s）'}';
    _lastReconnectReason = text;
    _panelVersionN.value++;
    unawaited(
      ErrorLog.record(
        'reconnect',
        'stage=$stage 原因=${_classifyError(reason)} '
            'bufferedSecs=${buffered?.toStringAsFixed(1) ?? '-'} '
            'pos=${_position.inSeconds}s live=${entry.isLive}',
        null,
      ),
    );
  }

  /// mpv error entry point with grading (v0.24): seek errors and
  /// non-fatal hiccups while frames are advancing are logged
  /// only (zero ladder attempts); a repeated fingerprint within
  /// one open is handled once. Everything else enters the ladder.
  void _handleMpvError(String e) {
    final now = DateTime.now();
    if (playbackErrorIsNonFatal(
      error: e,
      startedPlaying: _startedPlaying,
      lastPositionAdvanceAt: _lastPositionAdvanceAt,
      now: now,
    )) {
      unawaited(
        ErrorLog.record(
          'playerErrorNonFatal',
          'stage=忽略非致命错误 原因=${_classifyError(e)} '
              'bufferedSecs=${_bufferedAheadSecs?.toStringAsFixed(1) ?? '-'}',
          null,
        ),
      );
      return;
    }
    final fingerprint = playbackErrorFingerprint(e);
    if (!_handledErrorFingerprints.add(fingerprint)) {
      unawaited(
        ErrorLog.record(
          'playerErrorDuplicate',
          'stage=同指纹去重 原因=${_classifyError(e)}',
          null,
        ),
      );
      return;
    }
    _handlePlaybackError(e);
  }

  /// Periodic resume-position save, throttled (v0.28.36):
  /// history used to persist only on open/dispose, so a crash
  /// or kill lost the whole session's progress. At most one
  /// save per 15s and only after >=10s of movement; AppState
  /// additionally coalesces the notify/persist.
  void _maybeSaveHistoryThrottled(Duration v) {
    if (_disposed || entry.isLive || !_startedPlaying || _opening) return;
    final now = DateTime.now();
    final ms = v.inMilliseconds;
    if (ms < 5000) return;
    if (_lastHistorySaveAt != null &&
        now.difference(_lastHistorySaveAt!) < const Duration(seconds: 15)) {
      return;
    }
    if ((ms - _lastHistorySaveMs).abs() < 10000) return;
    _lastHistorySaveAt = now;
    _lastHistorySaveMs = ms;
    unawaited(
      _appState.recordHistory(entry, episode.name, ms).catchError((_) {}),
    );
  }

  /// Single seek path: update UI instantly, tell the proxy to
  /// rebuild its prefetch window at the target, then seek mpv.
  /// A manual seek is user intent: it cancels any pending
  /// start-position enforcement so scrubbing back into the
  /// intro to rewatch it is not fought.
  void _seekTo(Duration target) {
    if (_disposed || _playerDisposed) return;
    // Live streams are unseekable (v0.24): any seek — scrub,
    // double-tap, resume prompt, skip marks — is a no-op here,
    // the single choke point every seek path funnels through.
    if (entry.isLive) return;
    _lastSeekAt = DateTime.now();
    _pendingStartAt = null;
    // v0.28.64: scrubbing a playing source is not a stall.
    _bufferStalls.clear();
    _disarmStallTimer();
    // Never negative, never exact-EOF (see [clampSeekTarget]).
    final t = clampSeekTarget(target, _duration);
    try {
      _positionN.value = t;
    } catch (_) {}
    try {
      _proxyPlayback?.onSeek(t, _duration > Duration.zero ? _duration : null);
    } catch (_) {
      // Proxy window rebuild is best-effort; the mpv seek below
      // is the user-visible action and must still happen.
    }
    _mpvOps.enqueue(
      () => _player.seek(t).catchError((Object e, StackTrace st) {
        unawaited(ErrorLog.record('seek', e, st));
      }),
      coalesceKey: 'seek',
    );
  }

  /// Verify the open's start position actually landed
  /// (片头 skip / resume). Media.start should make mpv start
  /// there; if the position is still well before the target
  /// once the duration is known, re-seek (bounded attempts /
  /// window — see [startAtNeedsEnforce]).
  void _enforcePendingStartAt(Duration position) {
    // Live is unseekable (v0.25): this re-seek path bypasses
    // [_seekTo]'s guard, so it needs its own. Pre-v0.25 it relied
    // on [_pendingStartAt] always being null for live — true via
    // [resolveStartAt], but a leaked/stale target (entry swapped
    // in place, preserved start from a failed open) would have
    // seeked the live stream. Drop any such target outright.
    if (entry.isLive) {
      _pendingStartAt = null;
      return;
    }
    final target = _pendingStartAt;
    if (target == null || _disposed) return;
    if (_pendingStartSeq != _openSeq) {
      _pendingStartAt = null;
      return;
    }
    final since = _pendingStartSince;
    final sinceOpen = since == null
        ? const Duration(days: 1)
        : DateTime.now().difference(since);
    // A position far past the target in the first moments is
    // the previous episode's stale credits ticking during
    // open(), not proof this start landed — ignore it rather
    // than cancelling enforcement.
    if (position > target + const Duration(seconds: 30) &&
        sinceOpen < const Duration(seconds: 2)) {
      return;
    }
    if (position >= target - const Duration(seconds: 3)) {
      _pendingStartAt = null;
      return;
    }
    if (!startAtNeedsEnforce(
      target: target,
      position: position,
      duration: _duration,
      attempts: _pendingStartAttempts,
      sinceOpen: sinceOpen,
    )) {
      return;
    }
    // Throttle: position ticks ~4/s, a seek needs time to land
    // before burning the next attempt.
    final last = _pendingStartLastAttempt;
    if (last != null &&
        DateTime.now().difference(last) < const Duration(milliseconds: 1500)) {
      return;
    }
    _pendingStartLastAttempt = DateTime.now();
    _lastSeekAt = DateTime.now();
    _pendingStartAttempts++;
    final t = clampSeekTarget(target, _duration);
    try {
      _positionN.value = t;
    } catch (_) {}
    try {
      _proxyPlayback?.onSeek(t, _duration);
    } catch (_) {
      // Best-effort, as in _seekTo.
    }
    if (_playerDisposed) return;
    _mpvOps.enqueue(
      () => _player.seek(t).catchError((Object e, StackTrace st) {
        unawaited(ErrorLog.record('seek', e, st));
      }),
      coalesceKey: 'seek',
    );
  }

  /// Shared auto-advance for 片尾 skip and natural EOF:
  /// pause the old stream at once (its credits must not keep
  /// playing / re-firing while the next episode resolves),
  /// then open the next episode from its start, which applies
  /// this show's 片头 mark.
  void _advanceToNextEpisode(String hint) {
    if (!mounted || _disposed) return;
    // One advance per open (v0.23): 片尾 position check and
    // the completed listener can both fire for the same
    // stream while _openCurrent is still awaiting; without
    // this latch the episode advanced twice and two opens
    // raced on one mpv handle.
    if (_advancedFromSeq == _openSeq) return;
    if (_episodeIndex + 1 >= entry.playableEpisodes.length) return;
    final now = DateTime.now();
    _recentAutoAdvances.removeWhere(
      (t) => now.difference(t) >= const Duration(seconds: 15),
    );
    if (!autoAdvanceAllowed(_recentAutoAdvances, now)) {
      // Every episode is completing instantly (dead line): stop
      // instead of opening the whole series back to back.
      _skipOutroDone = true;
      _clearPendingSkip();
      // ignore: unawaited_futures
      _player.pause().catchError((_) {});
      _showHint('连续自动跳集已停止（线路异常），可手动选集或换线路', duration: _skipHintDuration);
      return;
    }
    _recentAutoAdvances.add(now);
    _advancedFromSeq = _openSeq;
    _skipOutroDone = true;
    _pendingStartAt = null;
    _clearPendingSkip();
    // Opening starts now, not when _openCurrentInner gets
    // there: stale position/completed events from the old
    // stream must see the opening state immediately.
    _opening = true;
    // New episode, new recovery round.
    _resetRecoverySession();
    // ignore: unawaited_futures
    _player.pause().catchError((_) {});
    _showHint(hint);
    setState(() => _episodeIndex++);
    _openCurrent(fromStart: true);
  }

  /// Warm the next episode's playlist + first segments in the local
  /// proxy so switching episodes starts without network wait.
  void _prewarmNextEpisode() {
    // Deferred (v0.28.36): first frame is exactly when the
    // current episode needs the whole pipe to build its buffer;
    // warming the next episode then competed with it. Wait
    // until playback is established (or the user switches —
    // the timer is cancelled on open/dispose).
    _prewarmNextTimer?.cancel();
    _prewarmNextTimer = Timer(const Duration(seconds: 25), () {
      if (_disposed || !_startedPlaying) return;
      _prewarmNextEpisodeNow();
    });
  }

  void _prewarmNextEpisodeNow() {
    if (entry.isLive) return;
    final settings = _appState.settings;
    if (!settings.localProxy) return;
    final next = _episodeIndex + 1;
    if (next >= entry.playableEpisodes.length) return;
    final ep = entry.playableEpisodes[next];
    HlsProxy.instance.prewarm(
      ep.url,
      headers: {...settings.networkHeaders, ...entry.headers, ...ep.headers},
      isLive: false,
      maxHeight: effectivePlaybackQuality(
        global: settings.playbackQuality,
        mobileSaverEnabled: settings.mobileDataSaver,
        mobileCap: settings.mobileQualityCap,
        network: NetworkTypeService.instance.lastKnown,
      ).maxHeight,
    );
  }

  String _classifyError(String e) {
    // Seek refusals are logged only (see [isSeekPlaybackError]);
    // label them plainly so the log never reads as a real failure.
    if (isSeekPlaybackError(e)) return '该流不支持 seek（直播/无索引，已忽略）';
    final lower = e.toLowerCase();
    final httpMatch = RegExp(r'http error (\d{3})|http/(?:1\.[01]|2) (\d{3})')
        .firstMatch(lower);
    final code = httpMatch?.group(1) ?? httpMatch?.group(2);
    if (code != null) return '服务器返回 HTTP $code（线路可能失效或需要特定请求头）';
    if (lower.contains('timed out') || lower.contains('timeout')) {
      return '连接超时（网络慢或该域名在当前网络不可达）';
    }
    if (lower.contains('failed to resolve') ||
        lower.contains('name or service not known') ||
        lower.contains('nodename nor servname')) {
      return '域名解析失败（DNS 问题或域名不存在）';
    }
    if (lower.contains('connection refused') ||
        lower.contains('connection reset') ||
        lower.contains('network is unreachable')) {
      return '网络不可达（连接被拒绝/重置，当前网络可能无法访问该源）';
    }
    if (lower.contains('tls') ||
        lower.contains('ssl') ||
        lower.contains('certificate') ||
        lower.contains('handshake')) {
      return '证书有问题（源站证书异常）';
    }
    if (lower.contains('403') || lower.contains('forbidden')) {
      return 'HTTP 403 被拒绝（可能需要 Referer/Cookie，可在设置里填写）';
    }
    if (lower.contains('404') || lower.contains('not found')) {
      return 'HTTP 404（资源不存在，线路已失效）';
    }
    if (lower.contains('failed to open') ||
        lower.contains('unrecognized file format') ||
        lower.contains('invalid data')) {
      return '打不开该地址（源不可达，或不是有效的音视频流）';
    }
    // Shared mapping (cert/timeout/DNS/HTTP…); raw text goes to the
    // panel's expandable 详情, not the headline.
    return '播放失败：${humanizeNetworkError(e)}';
  }

  /// Auto-rotate to the next untried play line (v0.22, claim
  /// model v0.23): covers every multi-line shape — flag/repeat
  /// lines (distinct list entries) and alternates lines. Each
  /// line of this entry is claimed in [_recovery] at most once
  /// per round, keyed by entry id + line index, so landing on
  /// a line that names the episode differently cannot reset
  /// the tried set (the v0.22 source-switching loop). Progress
  /// and the per-show intro mark are preserved by reopening
  /// with resume. Live keeps its alternate handling only.
  /// Returns true when a rotation was started.
  bool _rotateToNextLine({bool stallSwitch = false}) {
    if (entry.isLive || !mounted || _disposed) return false;
    final lines = groupEpisodeLines(entry.playableEpisodes);
    if (lines.length <= 1) return false;
    final currentTab = episodeLineIndexFor(
      lines,
      episodeIndex: _episodeIndex,
      alternateIndex: _lineIndex,
    );
    _recovery.markLineTried(entry.id, currentTab);
    final target = nextUntriedLine(
      lines: lines,
      currentEpisodeIndex: _episodeIndex,
      currentAlternateIndex: _lineIndex,
      triedLineIndexes: _recovery.triedLineIndexesFor(entry.id),
      currentUrl: episode.url,
    );
    if (target == null) return false;
    _recovery.markLineTried(entry.id, target.lineIndex);
    if (!_recoveryNotes.contains('线路轮换')) _recoveryNotes.add('线路轮换');
    final fromName = lines[currentTab].name;
    _noteRecoveryReason(
      stallSwitch ? '卡顿自动换线' : '线路轮换',
      stallSwitch ? '线路「$fromName」卡顿判死' : '线路「$fromName」播放失败',
    );
    _showHint(
      stallSwitch
          ? '当前线路卡顿，自动切换到「${target.lineName}」'
                '（${target.lineIndex + 1}/${lines.length}）'
          : '线路「$fromName」播放失败，切换到「${target.lineName}」'
                '（${target.lineIndex + 1}/${lines.length}）',
      duration: const Duration(seconds: 3),
    );
    final alternate = target.line.alternateIndex;
    setState(() {
      _errorText = null;
      _errorDetailText = null;
      _activeParse = null;
      _parseOverride = null;
      _parseOverrideKey = null;
      if (alternate != null) {
        _lineIndex = alternate;
      } else {
        _episodeIndex = target.item.index;
        _lineIndex = 0;
      }
    });
    _panelVersionN.value++;
    _openCurrent(resume: true, keepLine: true);
    return true;
  }

  /// Auto-recovery ladder (v0.15, finite-termination model
  /// v0.23, ordering v0.24): a mid-stream drop (this open already
  /// played >45s) reconnects the SAME line once first (0.5s,
  /// position kept) before abandoning it; a start-up failure
  /// keeps line rotation first. Then backup lines → untried
  /// parses interfaces → software decode → transient reconnect →
  /// cross-site same-title switch → error panel. Deterministic
  /// errors (404 / unsupported format) skip software decode and
  /// same-line reconnect — retrying identically cannot help.
  /// EVERY automatic failure
  /// funnels through here — mpv errors, the start watchdog,
  /// and open-time resolve/pan/bad-URL failures alike — and
  /// claims one [RecoverySession] attempt, so no path can
  /// cycle sources outside the budget. Each stage claims its
  /// slot once per round; when every stage is spent (or the
  /// budget is), playback stops at the error panel and late
  /// errors are ignored until the user acts. Async stages set
  /// [_recovering] so duplicate mpv errors / the watchdog
  /// can't re-enter mid-stage.
  void _handlePlaybackError(
    String e, {
    String? finalMessage,
    String? copyableUrl,

    /// Reopening this same line cannot succeed （磁力/空地址、
    /// 网盘未登录、解析链全败）: skip parse/soft-decode/
    /// reconnect stages, only line rotation and cross-site
    /// remain. Still claims budget like every failure.
    bool reopenFutile = false,
  }) {
    if (!mounted || !_isActivePlayer || _recovering) return;
    if (_recovery.exhausted) return;
    if (finalMessage != null) _recoveryFinalMessage = finalMessage;
    if (copyableUrl != null) _recoveryCopyableUrl = copyableUrl;
    final lineCount = entry.isLive
        ? _lines.length
        : groupEpisodeLines(entry.playableEpisodes).length;
    final budget = recoveryAttemptBudget(
      lineCount: lineCount,
      parseCount: _appState.parseInterfaces.length,
      maxCrossSiteSwitches: _recovery.maxCrossSiteSwitches,
    );
    if (!_recovery.claimAttempt(budget)) {
      _giveUpPlayback(e);
      return;
    }
    final deterministic = isDeterministicPlaybackError(e);
    // 0) Mid-stream drop (v0.24): this open really played (>45s
    // since first frame) and then broke — the line was working,
    // so reconnect it once (0.5s, progress kept, proxy session
    // force-refreshed) before rotating away or spending up to
    // 18s in parses interfaces. Start-up failures skip this and
    // keep rotation first. Deterministic errors never reconnect.
    final playedFor = _firstFrameAt == null
        ? Duration.zero
        : DateTime.now().difference(_firstFrameAt!);
    if (!reopenFutile &&
        !deterministic &&
        _startedPlaying &&
        playedFor > const Duration(seconds: 45) &&
        _recovery.reconnectCount(entry.id) == 0 &&
        _scheduleReconnect(
          e,
          delay: const Duration(milliseconds: 500),
          stage: '中途断流同线重连',
        )) {
      return;
    }
    // 1) Rotate through the other play lines first (all shapes;
    // live alternates keep the pre-v0.22 path below).
    if (_rotateToNextLine()) return;
    if (entry.isLive && _lineIndex + 1 < _lines.length) {
      _noteRecoveryReason('备用线路', e);
      final failed = _lineIndex + 1;
      setState(() => _lineIndex++);
      if (!_recoveryNotes.contains('备用线路')) _recoveryNotes.add('备用线路');
      _showHint('线路 $failed 失败，切换备用线路 ${_lineIndex + 1}/${_lines.length}');
      _openCurrent(resume: true, keepLine: true);
      return;
    }
    if (_lines.length > 1 || lineCount > 1) {
      PlaybackFallbackStats.recordFailure(FallbackStage.alternateLine);
    }
    // 1.4) Local header retry (v0.28.49): 403/401 anti-hotlink
    // rejections retry with alternate UA/Referer variants
    // (desktop UA + origin Referer, then TV UA + no Referer)
    // before cross-source search. Deterministic, no network
    // diagnosis. Each variant once per round.
    if (!reopenFutile &&
        _headerVariantIndex < 2 &&
        isHeaderRetryableError(e)) {
      _headerOverride = headerRetryVariants(_currentUrl)[_headerVariantIndex];
      _headerVariantIndex++;
      _noteRecoveryReason('改请求头', e);
      if (!_recoveryNotes.contains('改请求头')) _recoveryNotes.add('改请求头');
      _showHint('源站拒绝访问，换请求头重试（$_headerVariantIndex/2）…');
      _openCurrent(resume: true, keepLine: true, forceProxyRefresh: true);
      return;
    }
    // 1.5) ANY playback failure (v0.28.42 user rule: 影片无法
    // 播放一律搜寻其它源）: aggregate-search other sources
    // before parses/soft-decode/reconnect. On a miss the
    // ladder continues below (_crossSearchDone prevents a
    // second search this round).
    if (!_crossSearchDone &&
        !entry.isLive &&
        _recovery.crossSiteAllowed &&
        entry.title.trim().isNotEmpty &&
        _appState.supportedSites.length > 1) {
      // ignore: unawaited_futures
      _recoverViaCrossSite(e);
      return;
    }
    // 2) Untried user-configured parses interfaces, flag-matched
    // first. Each interface is claimed once per round, across
    // line switches too. Resolve failures fall through.
    if (!reopenFutile &&
        !entry.isLive &&
        _untriedParses().isNotEmpty &&
        _parseTarget() != null) {
      // ignore: unawaited_futures
      _recoverViaParse(e);
      return;
    }
    // 3) Software-decode retry once per entry (some
    // Honor/MediaTek hardware decoders reject valid streams).
    // Deterministic errors skip it: decoding differently cannot
    // resurrect a 404 or an unsupported container (v0.24).
    if (!reopenFutile &&
        !deterministic &&
        _recovery.claimSoftDecode(entry.id)) {
      _noteRecoveryReason('软解重试', e);
      _recoveryNotes.add('软解重试');
      _showHint('硬解失败，切换软解重试…');
      _openCurrent(resume: true, keepLine: true, softwareDecode: true);
      return;
    }
    // 4) Reconnect the same line a couple of times per entry
    // (transient network). Deterministic errors skip it (v0.24).
    if (!reopenFutile &&
        !deterministic &&
        _scheduleReconnect(
          e,
          delay: const Duration(seconds: 2),
          stage: '同线重连',
        )) {
      return;
    }
    // 5) Cross-site: same title + episode on another usable
    // site, each site searched/switched at most once per
    // round, switches capped (see RecoverySession).
    if (!_crossSearchDone &&
        !entry.isLive &&
        _recovery.crossSiteAllowed &&
        entry.title.trim().isNotEmpty &&
        _appState.supportedSites.length > 1) {
      // ignore: unawaited_futures
      _recoverViaCrossSite(e);
      return;
    }
    // 6) Every line/interface/site tried once: stop here.
    _giveUpPlayback(e);
  }

  /// Claim and schedule a same-line reconnect (v0.24): logs the
  /// reason (stage / cause / buffered seconds), waits [delay],
  /// then reopens keeping progress with the proxy session
  /// force-refreshed (release old + prepare new — a stale proxy
  /// session is a common cause of the drop itself). Returns
  /// false when the per-entry reconnect budget is spent.
  bool _scheduleReconnect(
    String e, {
    required Duration delay,
    required String stage,
  }) {
    if (!_recovery.claimReconnect(entry.id)) return false;
    final count = _recovery.reconnectCount(entry.id);
    _noteRecoveryReason(stage, e);
    if (!_recoveryNotes.contains('断流重连')) _recoveryNotes.add('断流重连');
    _recovering = true;
    _watchdog?.cancel();
    _showHint('断流重连中（$count/2）…');
    final session = _recovery;
    final seqAtSchedule = _openSeq;
    Future<void>.delayed(delay, () {
      _recovering = false;
      // User switched meanwhile (new session/open): the
      // scheduled reconnect must not reopen over them.
      if (mounted &&
          !_disposed &&
          identical(_recovery, session) &&
          _openSeq == seqAtSchedule &&
          !_recovery.exhausted) {
        _openCurrent(resume: true, keepLine: true, forceProxyRefresh: true);
      }
    });
    return true;
  }

  /// Terminal state of a recovery round (v0.23): latch the
  /// session exhausted, stop the watchdog and the stream, and
  /// show the error panel. Nothing automatic runs again —
  /// late mpv errors are ignored in [_handlePlaybackError] —
  /// until the user retries / switches / picks another
  /// episode. All lines/interfaces/sites have had their one
  /// try; there is no second lap.
  void _giveUpPlayback(String e) {
    _recovery.markExhausted();
    _watchdog?.cancel();
    _disarmStallTimer();
    _clearPendingSkip();
    _cancelQueuedSkipSeek();
    PlaybackFallbackStats.recordFailure(FallbackStage.direct);
    // Local-only diagnostics trail (stage labels, no URLs): the
    // settings diagnostics report mines these markers.
    // ignore: unawaited_futures
    ErrorLog.record(
      'playback',
      'stage=打开失败 已尝试：${_recoveryNotes.join('/')} '
          'attempts=${_recovery.attempts} '
          '错误：${_classifyError(e)}',
      null,
    );
    // Stop the dead stream thrashing the network behind the
    // panel; the user decides what happens next.
    // ignore: unawaited_futures
    _player.pause().catchError((_) {});
    if (!mounted || _disposed) return;
    setState(() {
      _errorText =
          '${_recoveryFinalMessage ?? _classifyError(e)}'
          '${_recoveryNotes.isEmpty ? '' : '\n已自动尝试：${_recoveryNotes.join(' → ')}，均未成功'}'
          '${_parseFailureNotes.isEmpty ? '' : '\n解析接口尝试结果：${_parseFailureNotes.join('；')}'}';
      _errorDetailText = e;
      _copyableUrl = _recoveryCopyableUrl;
      _opening = false;
      _buffering = false;
    });
  }

  /// Target a parses interface should resolve (v0.24): the
  /// original address when the episode needs resolving — opaque
  /// id, relative path and custom scheme included, interfaces
  /// often key off exactly those — else the current line. Null
  /// only when there is no address at all.
  String? _parseTarget() {
    final ep = episode;
    final target = ep.needsResolve && ep.url.trim().isNotEmpty
        ? normalizePlayUrl(ep.url)
        : _currentUrl;
    return target.trim().isEmpty ? null : target;
  }

  List<ParseInterface> _untriedParses() {
    // Claimed once per recovery round (v0.23): switching line
    // or entry must not resurrect interfaces already tried.
    // Same rotation order as the resolve chain (flag + success rate).
    return _appState
        .orderedParseInterfaces(episode.flag)
        .where((p) => !_recovery.parseTried('${p.name}|${p.url}'))
        .toList();
  }

  /// Recovery stage 2: rotate through the planned untried parses
  /// interfaces (v0.25: aggregates expanded, deduped, ≤8 requests
  /// inside kParseBudget) until one yields a link; that link
  /// reopens playback. Every outcome feeds the shared success-rate
  /// stats; failures are summarised in one note for the panel.
  Future<void> _recoverViaParse(String originalError) async {
    final session = _recovery;
    _recovering = true;
    _watchdog?.cancel();
    final target = _parseTarget()!;
    _noteRecoveryReason('解析接口', originalError);
    final key = _parseKey;
    if (!_recoveryNotes.contains('解析接口')) _recoveryNotes.add('解析接口');
    _showHint('正在换解析接口重试…', duration: const Duration(seconds: 2));
    var resolved = false;
    final untried = _untriedParses();
    final budgetSw = Stopwatch()..start();
    var tried = 0;
    var budgetHit = false;
    final failKinds = <String, int>{};
    void noteFail(String kind) => failKinds[kind] = (failKinds[kind] ?? 0) + 1;
    for (var i = 0; i < untried.length; i++) {
      // User reset the round meanwhile (manual switch): stop
      // claiming/trying interfaces against the new round.
      if (!identical(_recovery, session)) {
        _recovering = false;
        return;
      }
      final parse = untried[i];
      final remaining = kParseBudget - budgetSw.elapsed;
      if (i > 0 && remaining <= Duration.zero) {
        budgetHit = true;
        break;
      }
      tried++;
      _recovery.claimParse('${parse.name}|${parse.url}');
      try {
        final result = await _appState
            .resolveViaParse(parse, target)
            .timeout(
              remaining < const Duration(seconds: 8)
                  ? remaining
                  : const Duration(seconds: 8),
            );
        if (!mounted || _disposed) return;
        if (key != _parseKey) {
          _recovering = false; // episode/line changed meanwhile
          return;
        }
        final accepted = acceptedResolvedUrl(
          result.url,
          base: target,
          target: target,
        );
        if (accepted == null) {
          _appState.recordParseResult(parse, ok: false);
          noteFail('未返回直链');
          continue;
        }
        _appState.recordParseResult(parse, ok: true);
        setState(() {
          _activeParse = parse;
          _parseOverride = (url: accepted, headers: result.headers);
          _parseOverrideKey = key;
          _errorText = null;
          _errorDetailText = null;
        });
        _panelVersionN.value++;
        _showHint('已换解析接口：${parse.name}');
        resolved = true;
        break;
      } on TimeoutException {
        _appState.recordParseResult(parse, ok: false);
        noteFail('超时');
      } catch (e) {
        _appState.recordParseResult(parse, ok: false);
        noteFail('请求失败');
      }
    }
    if (!resolved && tried > 0) {
      PlaybackFallbackStats.recordFailure(FallbackStage.parseInterface);
      final kinds = [
        for (final k in const ['超时', '未返回直链', '请求失败'])
          if ((failKinds[k] ?? 0) > 0) '$k${failKinds[k]}',
      ].join('、');
      _parseFailureNotes.add(
        '试了 $tried 个接口均未成功'
        '${kinds.isEmpty ? '' : '（$kinds）'}'
        '${budgetHit ? '，已达${kParseBudget.inSeconds}秒上限' : ''}'
        '，总耗时 ${(budgetSw.elapsedMilliseconds / 1000).toStringAsFixed(1)}秒',
      );
    }
    _recovering = false;
    if (!mounted || _disposed) return;
    if (!identical(_recovery, session)) return;
    if (resolved) {
      _openCurrent(resume: true, keepLine: true);
    } else {
      // No interface produced a link: continue down the ladder
      // (soft decode / reconnect / cross-site / panel).
      _handlePlaybackError(originalError);
    }
  }

  /// Recovery stage 5: search the user's other usable sites for the
  /// same title/episode and switch playback to it, keeping position.
  /// One round only (v0.23): every site handed to the search is
  /// marked visited for this recovery round — searched sites are
  /// never searched again, switched-to sites never switched back
  /// to, and switches are capped — so A→B→A ping-pong and
  /// re-search loops cannot happen.
  Future<void> _recoverViaCrossSite(String originalError) async {
    final session = _recovery;
    _recovering = true;
    _watchdog?.cancel();
    _noteRecoveryReason('跨站兜底', originalError);
    if (!_recoveryNotes.contains('跨站兜底')) _recoveryNotes.add('跨站兜底');
    final fromSiteKey = entry.siteKey;
    final title = entry.title;
    _showHint('播放失败，正在聚合搜寻其它源《$title》…', duration: const Duration(seconds: 4));
    final epName = episode.name;
    final epIndex = _episodeIndex;
    CrossSiteMatch? match;
    // Batch loop (v0.28.41): 20 health-ranked sites per batch, up
    // to 3 batches — a miss in the first batch keeps searching the
    // next sources instead of giving up.
    final crossDeadline = DateTime.now().add(const Duration(seconds: 15));
    for (var batch = 0; batch < 5 && match == null; batch++) {
      final left = crossDeadline.difference(DateTime.now());
      if (left <= const Duration(seconds: 2)) break;
      final candidateSites = _appState.supportedSites
          .where((s) => !_recovery.visitedSiteKeys.contains(s.key))
          .toList();
      if (candidateSites.length <= 1) break;
      try {
        match = await searchAcrossSites(
          title: title,
          episodeName: epName,
          episodeIndex: epIndex,
          sites: candidateSites,
          clientFactory: _appState.siteClient,
          excludeSiteKey: fromSiteKey,
          concurrency: 3,
          perSiteTimeout: const Duration(seconds: 6),
          overallTimeout: left,
          rankOf: (s) => siteHealthTier(
            _appState.siteHealth.healthOf(s),
            DateTime.now(),
            _appState.siteHealth.ttl,
          ),
        );
      } catch (_) {
        match = null;
      }
      // Mark this batch searched (mirror searchAcrossSites pick).
      final ranked =
          candidateSites
              .where(
                (s) => s.key != fromSiteKey && s.searchable && s.isChangeable,
              )
              .toList()
            ..sort(
              (a, b) =>
                  siteHealthTier(
                    _appState.siteHealth.healthOf(a),
                    DateTime.now(),
                    _appState.siteHealth.ttl,
                  ).compareTo(
                    siteHealthTier(
                      _appState.siteHealth.healthOf(b),
                      DateTime.now(),
                      _appState.siteHealth.ttl,
                    ),
                  ),
            );
      for (final site in ranked.take(20)) {
        _recovery.visitedSiteKeys.add(site.key);
      }
      if (!mounted || _disposed || !identical(_recovery, session)) break;
    }
    _recovering = false;
    if (!mounted || _disposed) return;
    // User switched episode/title (or reset the round) while
    // searching: drop the result.
    if (!identical(_recovery, session)) return;
    if (entry.title != title || _episodeIndex != epIndex) return;
    if (match != null &&
        !_recovery.claimCrossSiteSwitch(
          fromSiteKey: fromSiteKey,
          toSiteKey: match.site.key,
        )) {
      // Cap reached or site already visited this round: stop.
      match = null;
    }
    // Whatever the outcome, the sites this search actually
    // contacted (mirror searchAcrossSites' candidate pick:
    // searchable + changeable, not the current site, first
    // 12) have had their one search this round and are never
    // searched again; unsearched sites remain for a later
    // round stage, bounded by the switch cap.
    if (fromSiteKey.isNotEmpty) _recovery.visitedSiteKeys.add(fromSiteKey);
    if (match == null) {
      PlaybackFallbackStats.recordFailure(FallbackStage.crossSite);
      _crossSearchDone = true;
      // No other source has it: continue the ladder
      // (parses / soft-decode / reconnect / panel).
      _handlePlaybackError(originalError);
      return;
    }
    _crossSearchDone = false;
    PlaybackFallbackStats.recordSuccess(FallbackStage.crossSite);
    setState(() {
      _entryOverride = match!.entry;
      _episodeIndex = match.episodeIndex.clamp(
        0,
        match.entry.playableEpisodes.length - 1,
      );
      _lineIndex = 0;
      _errorText = null;
      _errorDetailText = null;
      _activeParse = null;
      _parseOverride = null;
      _parseOverrideKey = null;
      _resolvedEpisode = null;
      _resolvedForKey = null;
    });
    _panelVersionN.value++;
    _showHint(
      '已切换到「${match.site.name}」的同名集数',
      duration: const Duration(seconds: 3),
    );
    _openCurrent(resume: true, keepLine: true);
  }

  void _armSleepTimer() {
    _sleepTimer?.cancel();
    final mins = _appState.settings.sleepTimerMinutes;
    if (mins <= 0) return;
    _sleepTimer = Timer(Duration(minutes: mins), () {
      if (_disposed) return;
      _player.pause().catchError((_) {});
      _showHint('定时关闭：已暂停播放');
    });
  }

  void _saveRate(double r) {
    if (_appState.settings.rememberRate) {
      _appState.updateSettings(_appState.settings.copyWith(lastRate: r));
    }
  }

  Future<void> _maybeResumePrompt() async {
    if (entry.isLive || !_appState.settings.resumePrompt) return;
    // Only this episode's own progress (matches resolveStartAt:
    // another episode's position neither resumes nor prompts).
    final pos =
        _appState.history
            .where(
              (h) => h.entry.id == entry.id && h.episodeName == episode.name,
            )
            .map((h) => h.positionMs)
            .firstOrNull ??
        0;
    if (pos < 30000) return;
    await Future<void>.delayed(const Duration(milliseconds: 600));
    if (!mounted || _disposed) return;
    final mins = (pos / 60000).floor();
    final secs = ((pos % 60000) / 1000).floor();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 5),
        content: Text('上次看到 $mins 分 $secs 秒，已自动续播'),
        action: SnackBarAction(
          label: '从头播放',
          onPressed: () => _seekTo(Duration.zero),
        ),
      ),
    );
  }

  /// Whether an untried backup line exists for a stall switch:
  /// VOD line tabs (claim-once aware) or a live alternate.
  bool get _hasBackupLine {
    if (entry.isLive) return _lineIndex + 1 < _lines.length;
    final lines = groupEpisodeLines(entry.playableEpisodes);
    if (lines.length <= 1) return false;
    return nextUntriedLine(
          lines: lines,
          currentEpisodeIndex: _episodeIndex,
          currentAlternateIndex: _lineIndex,
          triedLineIndexes: _recovery.triedLineIndexesFor(entry.id),
          currentUrl: episode.url,
        ) !=
        null;
  }

  /// Arm/restart the continuous-buffering判死 timer for the
  /// current episode (v0.28.22).
  void _armStallTimer() {
    _bufferingSince = DateTime.now();
    _bufferingStartPosition = _position;
    _stallTimer?.cancel();
    final seq = _openSeq;
    var delay = stallBufferTimeout(isLive: entry.isLive);
    final sinceSeek = _lastSeekAt == null
        ? null
        : DateTime.now().difference(_lastSeekAt!);
    if (sinceSeek != null && sinceSeek < seekStallGrace) {
      final rest = seekStallGrace - sinceSeek;
      if (rest > delay) delay = rest;
    }
    _stallTimer = Timer(delay, () {
      if (!mounted || _disposed || seq != _openSeq) return;
      _maybeAutoStallSwitch(continuous: true);
    });
  }

  void _disarmStallTimer() {
    _stallTimer?.cancel();
    _stallTimer = null;
    _bufferingSince = null;
  }

  /// Evaluate [stallAction] for the current episode and act
  /// (v0.28.22): switch to the backup line keeping position,
  /// or — no backup + continuous timeout — enter the recovery
  /// ladder. Returns true when it acted (hint suppressed).
  bool _maybeAutoStallSwitch({required bool continuous}) {
    if (!mounted || _disposed || !_isActivePlayer) return false;
    if (_recovering || _errorText != null || _recovery.exhausted) {
      return false;
    }
    final now = DateTime.now();
    final action = stallAction(
      opening: _opening,
      startedPlaying: _startedPlaying,
      userPaused: !_playing,
      isLive: entry.isLive,
      continuousBuffering: continuous && _bufferingSince != null
          ? now.difference(_bufferingSince!)
          : Duration.zero,
      positionAdvance: _position - _bufferingStartPosition,
      stallsInWindow: _bufferStalls.length,
      hasBackupLine: _hasBackupLine,
      sinceLastAutoSwitch: _lastAutoStallSwitchAt == null
          ? null
          : now.difference(_lastAutoStallSwitchAt!),
      sinceSeek: _lastSeekAt == null ? null : now.difference(_lastSeekAt!),
    );
    switch (action) {
      case StallAction.none:
        return false;
      case StallAction.switchLine:
        _lastAutoStallSwitchAt = now;
        _bufferStalls.clear();
        _disarmStallTimer();
        if (_rotateToNextLine(stallSwitch: true)) return true;
        // Live alternate (VOD rotation above is a no-op live).
        if (entry.isLive && _lineIndex + 1 < _lines.length) {
          _noteRecoveryReason('卡顿自动换线', '直播线路卡顿判死');
          final failed = _lineIndex + 1;
          setState(() => _lineIndex++);
          if (!_recoveryNotes.contains('备用线路')) {
            _recoveryNotes.add('备用线路');
          }
          _showHint(
            '当前线路卡顿，自动切换备用线路 ${_lineIndex + 1}/${_lines.length}'
            '（原线路 $failed）',
            duration: const Duration(seconds: 3),
          );
          _openCurrent(resume: true, keepLine: true);
          return true;
        }
        return false;
      case StallAction.recover:
        _lastAutoStallSwitchAt = now;
        _bufferStalls.clear();
        _disarmStallTimer();
        _handlePlaybackError(
          'buffering timeout （缓冲超时 '
          '${stallBufferTimeout(isLive: entry.isLive).inSeconds} 秒无进展）',
        );
        return true;
    }
  }

  /// Repeated buffering: auto-switch lines when a backup exists
  /// (v0.28.22, was hint-only); the hint remains for the
  /// no-backup / cooldown case.
  void _noteStall() {
    final now = DateTime.now();
    _bufferStalls.removeWhere((t) => now.difference(t) > stallBurstWindow);
    // Window drained: a future stall burst may hint again.
    if (_bufferStalls.length < stallBurstCount) _stallHintShown = false;
    _bufferStalls.add(now);
    if (_maybeAutoStallSwitch(continuous: false)) return;
    if (_bufferStalls.length >= stallBurstCount &&
        !_stallHintShown &&
        mounted &&
        !_disposed &&
        (ModalRoute.of(context)?.isCurrent ?? false)) {
      _stallHintShown = true;
      final messenger = ScaffoldMessenger.of(context);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 4),
          content: const Text('播放频繁卡顿，可能是当前线路慢'),
          action: _lines.length > 1
              ? SnackBarAction(
                  label: '换线路',
                  onPressed: () =>
                      _switchLine((_lineIndex + 1) % _lines.length),
                )
              : null,
        ),
      );
    }
  }

  void _retryFromStart() {
    // Manual retry: one fresh recovery round, user-initiated.
    _resetRecoverySession();
    _recentAutoAdvances.clear();
    _chainFailedKey = null;
    setState(() {
      _lineIndex = 0;
      _errorText = null;
      _errorDetailText = null;
    });
    _openCurrent(resume: true, keepLine: true);
  }

  /// Cancel the current load (v0.28.29): invalidate the open
  /// sequence so every in-flight resolve/open continuation
  /// discards its result (the seq checks already exist), pause
  /// the player, and drop the buffering pill. The page stays —
  /// the user can pick another episode/line or go back.
  void _cancelBuffering() {
    _openSeq++;
    _loadCancelled = true;
    _stallTimer?.cancel();
    _bufferingSince = null;
    // ignore: unawaited_futures
    _player.pause().catchError((_) {});
    if (mounted) {
      setState(() {
        _buffering = false;
        _opening = false;
        _phaseLabel = null;
      });
    }
    _showHint('已取消加载，可选集或换线路重试');
  }

  void _switchLine(int index) {
    // Manual line pick: fresh recovery round from this line.
    _resetRecoverySession();
    setState(() {
      _lineIndex = index;
      _errorText = null;
      _errorDetailText = null;
      // Explicit line switch goes back to 直连 for that line.
      _activeParse = null;
      _parseOverride = null;
      _parseOverrideKey = null;
    });
    _openCurrent(resume: true, keepLine: true);
  }

  /// 更多 → 解析接口： resolve the current episode address through
  /// a user-configured parses interface and reopen with the direct
  /// link (+ its headers); null goes back to 直连. Failure keeps the
  /// current playback untouched and reports via SnackBar.
  Future<void> _applyParse(ParseInterface? parse) async {
    if (parse == null) {
      if (_effectiveParse == null && _activeParse == null) return;
      setState(() {
        _activeParse = null;
        _parseOverride = null;
        _parseOverrideKey = null;
      });
      _panelVersionN.value++;
      _showHint('已切回直连');
      _openCurrent(resume: true, keepLine: true);
      return;
    }
    if (_resolvingParse) return;
    _resolvingParse = true;
    final key = _parseKey;
    final target = _currentUrl;
    _showHint('正在通过「${parse.name}」解析…');
    try {
      final result = await _appState.resolveViaParse(parse, target);
      if (!mounted || _disposed) return;
      // Episode/line changed while resolving: drop the stale result.
      if (key != _parseKey) return;
      final accepted = acceptedResolvedUrl(
        result.url,
        base: target,
        target: target,
      );
      if (accepted == null) {
        throw Exception('解析接口没有返回新的直链');
      }
      _appState.recordParseResult(parse, ok: true);
      setState(() {
        _activeParse = parse;
        _parseOverride = (url: accepted, headers: result.headers);
        _parseOverrideKey = key;
        _errorText = null;
        _errorDetailText = null;
      });
      _panelVersionN.value++;
      _showHint('已切换解析接口：${parse.name}');
      _openCurrent(resume: true, keepLine: true);
    } catch (e) {
      _appState.recordParseResult(parse, ok: false);
      if (mounted && !_disposed) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text('解析失败（${parse.name}）：${humanizeNetworkError(e)}'),
            ),
          );
      }
    } finally {
      _resolvingParse = false;
    }
  }

  Future<void> _openCurrent({
    bool resume = false,
    bool keepLine = false,
    bool softwareDecode = false,

    /// Episode switch: start the new episode at its beginning (plus
    /// skip-intro), never at the previous episode's resume position.
    bool fromStart = false,

    /// Release the current proxy session before prepare so the
    /// reopen gets a fresh session (refresh / reconnect, v0.24)
    /// instead of reusing the possibly-stale cached one.
    bool forceProxyRefresh = false,
  }) async {
    final seq = ++_openSeq;
    // 起播六点打点 (v0.28.62): tap here, prepare-done / mpv-open
    // below, first-seg bytes in the proxy, first-frame in
    // _markFirstFrame. Exportable via 设置 → 错误日志.
    StartupTrace.begin(seq);
    _prewarmNextTimer?.cancel();
    _mpvOps.clear();
    _loadCancelled = false;
    _disarmStallTimer();
    _awaitingFirstFrame = false;
    _handledErrorFingerprints.clear();
    // A pending 片头/片尾 point belongs to the stream it was
    // recorded on; any reopen invalidates it (v0.23).
    if (_pendingIntroSeconds != null || _pendingOutroSeconds != null) {
      _panelVersionN.value++;
    }
    _clearPendingSkip();
    _cancelQueuedSkipSeek();
    _playingSince = null;
    _positionAtPlayingStart = null;
    try {
      await _ensureActive();
      if (_disposed || !mounted || seq != _openSeq || !_isActivePlayer) {
        return;
      }
      await _openCurrentInner(
        resume: resume,
        keepLine: keepLine,
        softwareDecode: softwareDecode,
        fromStart: fromStart,
        forceProxyRefresh: forceProxyRefresh,
        seq: seq,
      );
    } catch (e, st) {
      // Opening must never bubble as an uncaught async error,
      // and must not bypass the recovery budget either: route
      // through the ladder like every other failure (v0.23).
      unawaited(ErrorLog.record('open', e, st));
      if (mounted && !_disposed && seq == _openSeq) {
        if (_recovery.exhausted) {
          _giveUpPlayback(e.toString());
        } else {
          _handlePlaybackError(e.toString());
        }
      }
    }
  }

  Future<void> _openCurrentInner({
    required bool resume,
    required bool keepLine,
    required bool softwareDecode,
    required bool fromStart,
    required bool forceProxyRefresh,
    required int seq,
  }) async {
    // A new episode (switch / first open / continue-play jump)
    // resets the outro latch and the stale position/duration
    // of the previous episode — pre-v0.21 they survived the
    // switch, so the old credits could re-fire 片尾 against
    // the new episode and history recorded the old position.
    // A same-episode reopen (resume: line switch / refresh)
    // keeps them: resetting the latch there would jump to
    // the next episode when switching line inside the credits.
    final newEpisode = fromStart || !resume;
    final positionBeforeOpen = _position;
    if (newEpisode) {
      _skipOutroDone = false;
      _pendingStartAt = null;
      _positionN.value = Duration.zero;
      _durationN.value = Duration.zero;
    }
    // Resolution belongs to the stream being opened; don't show the
    // previous episode/line's size until the new one reports.
    _videoWidth = null;
    _videoHeight = null;
    if (!keepLine) {
      _qualityOverride = null;
      _lineIndex = 0;
      // New episode starts 直连； a parse override is per-episode.
      _activeParse = null;
      _parseOverride = null;
      _parseOverrideKey = null;
    }
    _loadCancelled = false;
    if (mounted) {
      setState(() {
        _opening = true;
        _errorText = null;
        _errorDetailText = null;
        _copyableUrl = null;
      });
    }
    final state = _appState;
    final settings = state.settings;
    // Episodes whose address is empty, a play page, or marked
    // needsResolve go through the fallback chain (v0.15): site
    // play() → parses interfaces (flag-matched first) → scrape the
    // play page → WebView sniffing. Cached per episode so retries
    // and soft-decode fallback don't re-resolve. Backup lines are
    // already direct and skip this; live entries never enter it.
    var ep = episode;
    // 网盘线路：jar/drpy/remote/xpath 站点的网盘线路必须先走站点
    // 自己的 playerContent（FongMi/TVBox 就是这样：spider 内部用
    // 配置中心保存的网盘凭据完成转存解析）。v0.20 起这里在站点
    // 解析之前就拦截并走宿主骨架 resolve（永远 needTransfer），
    // 等于把所有网盘线路堵死。只有没有站点解析能力的线路
    // （MacCMS 采集等）才直接走宿主网盘解析。
    final epSite = state.allSites
        .where((s) => s.key == entry.siteKey)
        .firstOrNull;
    final siteCanResolvePan =
        epSite != null &&
        (epSite.kind == SiteKind.jar ||
            epSite.kind == SiteKind.drpy ||
            epSite.kind == SiteKind.remote ||
            epSite.kind == SiteKind.xpath);
    if (!entry.isLive &&
        !siteCanResolvePan &&
        ep.isPanShare &&
        (ep.url.trim().isEmpty || PanShare.detect(ep.url) != null)) {
      final result = await PanShare.resolveEpisode(
        ep,
        accounts: state.cloudAccounts,
      );
      // Persist rotated credentials (Aliyun/123) even on failure.
      await state.persistPanResolveAccount(result);
      if (_disposed || seq != _openSeq || !_isActivePlayer) return;
      if (result.isReady) {
        ep = ep.copyWith(
          url: result.url,
          headers: {...ep.headers, ...result.headers},
          needsResolve: false,
        );
      } else {
        // Another line may play without the drive account;
        // reopening this line before login cannot. Through
        // the ladder (budget-claimed), guidance preserved.
        _handlePlaybackError(
          result.message,
          finalMessage: result.message,
          copyableUrl: result.shareUrl.isEmpty ? null : result.shareUrl,
          reopenFutile: true,
        );
        return;
      }
    }
    final needsChain =
        !entry.isLive &&
        _lineIndex == 0 &&
        _effectiveParse == null &&
        (ep.needsResolve ||
            looksLikePlayPageUrl(ep.url) ||
            (ep.url.trim().isEmpty && entry.siteKey.isNotEmpty));
    if (needsChain) {
      final key = _episodeCacheKey;
      if (_resolvedEpisode != null && _resolvedForKey == key) {
        ep = _resolvedEpisode!;
      } else {
        try {
          final resolved = await _resolveViaFallbackChain(ep, key);
          if (_disposed || seq != _openSeq || !_isActivePlayer) return;
          ep = Episode(
            name: ep.name,
            url: resolved.url,
            alternates: resolved.alternates,
            headers: {...ep.headers, ...resolved.headers},
            flag: ep.flag,
          );
          if (resolved.stage != FallbackStage.sitePlay &&
              resolved.stage != FallbackStage.direct) {
            _showHint(
              '已通过${resolved.stage.label}'
              '${resolved.detail.isEmpty ? '' : resolved.detail}获取直链',
              duration: const Duration(seconds: 2),
            );
          }
        } on FallbackFailure catch (f) {
          _chainFailedKey = key;
          final lastStage = f.attempts.isEmpty
              ? '打开失败'
              : f.attempts.last.stage.label;
          // ignore: unawaited_futures
          ErrorLog.record('playback', 'stage=$lastStage ${f.summary}', null);
          if (seq != _openSeq) return;
          // The chain just tried the parses interfaces; claim
          // them so the ladder does not run them a second lap.
          for (final parse in _appState.orderedParseInterfaces(ep.flag)) {
            _recovery.claimParse('${parse.name}|${parse.url}');
          }
          _handlePlaybackError(
            f.detailSummary,
            finalMessage:
                '解析播放地址失败。已尝试：${f.summary}'
                '\n可换个站点，或在「更多」里试解析接口',
            reopenFutile: true,
          );
          return;
        }
        _resolvedEpisode = ep;
        _resolvedForKey = key;
      }
    }
    // Effective address: parse-interface direct link wins, then the
    // resolved main line, then the raw backup line — always through
    // normalizePlayUrl (see _currentUrl).
    final parseOverride = _effectiveParse;
    final effectiveUrl = parseOverride != null
        ? normalizePlayUrl(parseOverride.url)
        : _lineIndex == 0
        ? normalizePlayUrl(ep.url)
        : _currentUrl;
    // magnet/ed2k (and empty) never reach mpv: explain + offer copy.
    final problem = playUrlProblem(effectiveUrl);
    if (problem != null) {
      if (seq != _openSeq) return;
      // Through the ladder: another line (or site) may play;
      // this address never will. Budget-claimed (v0.23).
      _handlePlaybackError(
        problem,
        finalMessage: problem,
        copyableUrl: effectiveUrl,
        reopenFutile: true,
      );
      return;
    }
    // Anti-hotlink headers from the source config win over defaults:
    // entry headers (TVBox ua/header, EXTVLCOPT…) then episode headers
    // (`url|User-Agent=…` suffix). Sent on probe, proxy upstream and
    // direct mpv playback alike.
    final headers = HeaderUtils.sanitizeForPlayback({
      'User-Agent':
          'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36',
      ...settings.networkHeaders,
      ...entry.headers,
      ...ep.headers,
      // Parse-interface headers win last (they belong to the
      // resolved direct link, e.g. its Referer/Cookie).
      if (parseOverride != null) ...parseOverride.headers,
      // Local header-retry override wins over source headers.
      ...?_headerOverride,
    });
    if (_headerOverride?['Referer'] == '') headers.remove('Referer');
    // Probe in parallel with opening (never blocks first frame); the
    // result only feeds the error panel if playback fails.
    _probeInfo = null;
    // Extensionless live (live.php?id=…): a previous parallel
    // probe may already have proven this URL serves HLS — then
    // it goes through the proxy like a .m3u8 (v0.24).
    final probedHls = _extensionlessHlsCache[effectiveUrl] ?? false;
    final proxyAsHls = HlsProxy.looksLikeHlsUrl(effectiveUrl) || probedHls;
    // Go-service local proxy streams bypass the host proxy and
    // all parallel probes (v0.28.6, 咕噜首帧前闪退).
    final localProxyStream = isLocalProxyPlayUrl(effectiveUrl);
    final useProxy =
        !localProxyStream &&
        settings.localProxy &&
        effectiveUrl.startsWith('http') &&
        (proxyAsHls || HlsProxy.looksLikeFileUrl(effectiveUrl));
    if (!useProxy &&
        !localProxyStream &&
        settings.localProxy &&
        needsExtensionlessLiveProbe(effectiveUrl, isLive: entry.isLive) &&
        !_extensionlessHlsCache.containsKey(effectiveUrl)) {
      // Parallel probe, never blocking this open (v0.24 tradeoff:
      // a quick pre-open probe would add up to its timeout to
      // every first play of such a channel, while mpv plays the
      // HLS directly anyway; the probe result routes the NEXT
      // open — refresh/reconnect/line switch — via the proxy).
      unawaited(_probeExtensionlessLive(effectiveUrl, headers));
    }
    // 起播预热 (v0.28.22): backup-line hosts get DNS warmed now
    // so a stall/error switch does not pay lookup then. The
    // current line's connection is built by the parallel proxy
    // prepare below (or, direct, by the probe — a second warm
    // request against a possibly one-time signed URL is not
    // worth it). Local Go-service streams are never probed
    // (v0.28.6).
    if (!localProxyStream) {
      HlsProxy.instance.warmDnsForUrls(_lines);
    }
    if (!useProxy && !localProxyStream && effectiveUrl.startsWith('http')) {
      // ignore: unawaited_futures
      _probeUrl(effectiveUrl, headers).then((info) {
        if (mounted && seq == _openSeq) {
          setState(() => _probeInfo = info);
        }
      });
    }
    // Clarity: network type decides the mobile-saver cap; the
    // same effective quality drives mpv hls-bitrate (direct) and
    // the local proxy's variant filter, live included.
    // 300ms cap (v0.28.48): network kind only picks the quality
    // cap; a slow platform reply must not delay first frame.
    // Stale/unknown is fine for one open, refresh lands for next.
    _networkKind = await NetworkTypeService.instance.current().timeout(
      const Duration(milliseconds: 300),
      onTimeout: () => NetworkTypeService.instance.lastKnown,
    );
    if (_disposed || seq != _openSeq || !_isActivePlayer) return;
    // Low-end: free list poster memory before mpv owns the screen.
    if (PerfProfileService.instance.current.isSmooth) {
      releaseListImageCache();
    }
    _effectiveQuality = effectivePlaybackQuality(
      global: PerfProfileService.instance.current.effectiveQuality(
        settings.playbackQuality,
      ),
      mobileSaverEnabled: settings.mobileDataSaver,
      mobileCap: settings.mobileQualityCap,
      network: _networkKind,
      episodeOverride: _qualityOverride,
    );
    // Local HLS proxy prepare starts NOW, in parallel with the
    // mpv-settings round trips below (v0.28.22 起播预热）: playlist
    // fetch + segment/block prefetch + connection build overlap
    // instead of serialising after them. Concurrent segment
    // prefetch over keep-alive connections; mpv then reads from
    // localhost. Any failure falls back to the direct origin.
    final previousProxy = _proxyPlayback;
    _proxyPlayback = null;
    if (forceProxyRefresh && previousProxy != null) {
      // Release BEFORE prepare (v0.24): prepare() dedupes by
      // URL+headers and would hand back the same stale session;
      // releasing first forces a fresh playlist/session.
      HlsProxy.instance.release(previousProxy.sessionId);
    }
    final Future<ProxyPlayback?>? proxyFuture = !useProxy
        ? null
        : proxyAsHls
        ? HlsProxy.instance.prepare(
            effectiveUrl,
            headers: headers,
            isLive: entry.isLive,
            maxHeight: _effectiveQuality.maxHeight,
          )
        : HlsProxy.instance.prepareFile(effectiveUrl, headers: headers);
    await _applyMpvSettings(
      softwareDecode: softwareDecode,
      viaProxy: useProxy || localProxyStream,
    );
    if (_disposed || seq != _openSeq || !_isActivePlayer) {
      // Superseded while settings applied: release the session
      // the parallel prepare built instead of leaking it.
      unawaited(
        proxyFuture?.then(
          (p) => HlsProxy.instance.release(p?.sessionId),
          onError: (_) {},
        ),
      );
      return;
    }
    var playable = await _resolvePlayableUrl(effectiveUrl);
    if (proxyFuture != null) {
      // Foreground cap (v0.28.48 首帧优先）: proxy prepare that
      // has not answered in 2s loses to direct open instead of
      // holding first frame hostage; the session is released
      // when it eventually lands so prefetch stops competing.
      _proxyPlayback = await proxyFuture.timeout(
        const Duration(seconds: 2),
        onTimeout: () {
          unawaited(
            proxyFuture.then(
              (p) => HlsProxy.instance.release(p?.sessionId),
              onError: (_) {},
            ),
          );
          return null;
        },
      );
      if (_disposed || seq != _openSeq || !_isActivePlayer) {
        HlsProxy.instance.release(_proxyPlayback?.sessionId);
        _proxyPlayback = null;
        return;
      }
      if (_proxyPlayback != null) {
        playable = _proxyPlayback!.url;
      } else {
        _probeInfo = '本地代理不可用，已回退直连';
      }
    }
    StartupTrace.mark(
      'prepare-done',
      detail: _proxyPlayback != null ? 'proxy' : 'direct',
    );
    if (!forceProxyRefresh &&
        previousProxy != null &&
        previousProxy.sessionId != _proxyPlayback?.sessionId) {
      HlsProxy.instance.release(previousProxy.sessionId);
    }
    _startedPlaying = false;
    _awaitingFirstFrame = true;
    _firstFrameAt = null;
    _lastPositionAdvanceAt = null;
    _openArmedAt = DateTime.now();
    _watchdog?.cancel();
    // Live/VOD start watchdog: some dead lines never emit an mpv error,
    // they just buffer forever. After 12s without first frame, treat
    // as failure so backup lines / reconnect logic kicks in.
    _watchdog = Timer(const Duration(seconds: 9), () {
      // Only for the open that armed it, and never after the
      // recovery round has given up (v0.23).
      if (mounted &&
          seq == _openSeq &&
          !_startedPlaying &&
          _errorText == null &&
          !_recovering &&
          !_recovery.exhausted) {
        _handlePlaybackError('failed to open (起播超时 9 秒)');
      }
    });
    // Resume / 片头 target is known before opening: point the
    // proxy prefetch window there first, so it doesn't waste the
    // pipe prefetching from 0:00 while mpv seeks to 30:00.
    // History counts ONLY when it belongs to the episode being
    // opened (pre-v0.21 any episode's progress overrode 片头
    // on first open), and the mark is this show's, read fresh.
    final historyMs = state.history
        .where(
          (h) =>
              h.entry.id == entry.id &&
              h.episodeName == episode.name &&
              h.positionMs > 5000,
        )
        .map((h) => h.positionMs)
        .firstOrNull;
    // Recompute at open time (v0.28.36): positionBeforeOpen was
    // captured before the resolve chain ran; on a manual line
    // switch the old stream kept playing during those seconds,
    // so resuming from the stale capture rewound playback.
    final livePosition = resume && !newEpisode ? _position : positionBeforeOpen;
    final decision = resolveStartAt(
      isLive: entry.isLive,
      fromStart: fromStart,
      resume: resume,
      historyResumeMs: historyMs,
      currentPositionMs: livePosition.inMilliseconds,
      introSeconds: _skipMark.introSeconds,
      preservedStartMs: resume ? _pendingStartAt?.inMilliseconds : null,
    );
    // Belt and braces (v0.25): [resolveStartAt] already returns
    // null for live, but Media.start is a seek — never let any
    // future decision path hand a start target to a live open.
    // Clamp into the known duration (same-episode reopen): a
    // history/preserved target past the end (shorter cut on the
    // new line) must not start at/past EOF.
    final rawStartAt = entry.isLive ? null : decision.startAt;
    final startAt = rawStartAt == null
        ? null
        : clampSeekTarget(
            rawStartAt,
            resume && !newEpisode ? _duration : Duration.zero,
          );
    if (startAt != null) _proxyPlayback?.onSeek(startAt, null);
    // First-frame baseline (v0.24): position must advance past
    // where this open starts, not just be non-zero.
    _positionBaseline =
        startAt ?? (resume ? positionBeforeOpen : Duration.zero);
    _lastPositionValue = _position;
    // Media.start, not seek-after-open: open() returns once
    // loadlist is issued, before the file loads, so an
    // immediate seek raced the load and was dropped on slower
    // sources — the main reason 下一集不跳片头. mpv applies
    // `start` at file load. Pass null when there is no start
    // target (v0.24): start=0 is a seek, and unseekable (live)
    // streams error on it. To stop a previous episode's start
    // leaking through mpv's persistent `start` property, reset
    // it explicitly when startAt is null (best-effort).
    // _enforcePendingStartAt then verifies it landed.
    _pendingStartAt = startAt;
    _pendingStartSeq = seq;
    _pendingStartAttempts = 0;
    _pendingStartSince = DateTime.now();
    _pendingStartLastAttempt = null;
    // start-reset runs in parallel with stop() below (v0.28.48);
    // both only need to land before open().
    Future<void>? startReset;
    if (startAt == null) {
      final platform = _player.platform;
      if (platform is NativePlayer) {
        startReset = platform.setProperty('start', 'none').catchError((_) {});
      }
    }
    // Breadcrumb first (v0.28.6): if mpv/native crashes opening
    // this stream, the exported log still shows the last stage
    // and host (no signed query / credentials).
    playable = normalizeLocalProxyPlayUrl(playable);
    ErrorLog.breadcrumb(
      'mpv-open',
      'host=${Uri.tryParse(playable)?.host ?? ''} '
          'proxy=$useProxy headers=${headers.keys.join(',')}',
    );
    // Stop the previous stream before opening the next line /
    // episode: rapid line rotation used to overlap two native
    // opens on the same player. Best-effort, never blocks open.
    // First open has nothing to stop (v0.28.48); later opens cap
    // stop at 800ms (was 2s) — open() replaces the stream anyway.
    await Future.wait([
      if (_everOpened)
        _player
            .stop()
            .timeout(const Duration(milliseconds: 800))
            .catchError((_) {}),
      ?startReset,
    ]);
    if (_disposed || seq != _openSeq || !_isActivePlayer) return;
    _everOpened = true;
    StartupTrace.mark('mpv-open');
    await _player.open(
      Media(playable, httpHeaders: headers, start: startAt),
      play: true,
    );
    ErrorLog.breadcrumb('mpv-open-issued', 'seq=$seq');
    if (_disposed || seq != _openSeq || !_isActivePlayer) {
      // Superseded while opening: silence ourselves, successor wins.
      // ignore: unawaited_futures
      PlaybackManager.silence(_player);
      return;
    }
    if (widget.externalSubtitleUrl != null) {
      await _player.setSubtitleTrack(
        SubtitleTrack.uri(widget.externalSubtitleUrl!, title: '外挂字幕'),
      );
    }
    if (startAt != null) {
      if (decision.isIntroSkip) {
        _showHint('已跳过片头 ${_skipMark.introSeconds}s');
      } else {
        _showHint('已续播到 ${_fmt(startAt)}');
      }
    }
    if (mounted) {
      // Record where this episode actually starts, not the
      // previous episode's stale position.
      // ignore: unawaited_futures
      state.recordHistory(
        entry,
        episode.name,
        startAt?.inMilliseconds ??
            (newEpisode ? 0 : positionBeforeOpen.inMilliseconds),
      );
    }
  }

  /// Build and run the v0.15 fallback chain for [ep] from AppState's
  /// own site/parses/fetch — only user-configured endpoints are
  /// called. The WebView stage is skipped on repeats of an episode
  /// whose chain already failed (no UI popup loops).
  Future<ResolvedStream> _resolveViaFallbackChain(
    Episode ep,
    String episodeKey,
  ) {
    final state = _appState;
    final site = state.allSites
        .where((s) => s.key == entry.siteKey)
        .firstOrNull;
    final sniff = SniffService();
    final chain = PlaybackFallbackChain(
      sitePlay: site == null
          ? null
          : () => state.siteClient(site).play(entry, ep),
      panResolver: state.resolvePanEpisode,
      panEpisode: ep,
      parses: state.parseInterfaces,
      parseResolver: state.resolveViaParse,
      scrapePage: (pageUrl) async {
        final result = await sniff.staticScrape(
          pageUrl,
          fetch: state.fetchPage,
          extraHeaders: {...entry.headers, ...ep.headers},
        );
        return result.hits;
      },
      webViewSniff: _chainFailedKey == episodeKey
          ? null
          : (pageUrl) async {
              final result = await sniff.webViewScrape(
                pageUrl,
                userAgent: state.settings.userAgent,
              );
              return result?.hits;
            },
      onStageStart: (stage) {
        if (stage == FallbackStage.webViewSniff) {
          _showHint(
            '前几级解析未果，打开网页嗅探：点播放后点「完成」',
            duration: const Duration(seconds: 3),
          );
        }
      },
    );
    return PlaybackPreResolver.shared.resolve(
      chain: chain,
      rawUrl: ep.url,
      flag: ep.flag,
      needsResolve: ep.needsResolve,
      headers: {...entry.headers, ...ep.headers},
      identity: '${entry.siteKey}|${entry.id}|${ep.name}',
      onProgress: (p) {
        if (mounted && !_disposed && _phaseLabel != p.phase.hint) {
          setState(() => _phaseLabel = p.phase.hint);
        }
      },
    );
  }

  /// Read at most [maxBytes] of a response body, then disconnect
  /// (v0.24). Probes must never drain a whole stream/file when a
  /// server ignores the Range header — pre-v0.24 _probeUrl drained
  /// the entire body.
  Future<List<int>> _readHeadBytes(
    HttpClientResponse response, {
    int maxBytes = 4096,
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final bytes = <int>[];
    final done = Completer<void>();
    late StreamSubscription<List<int>> sub;
    sub = response.listen(
      (chunk) {
        final room = maxBytes - bytes.length;
        if (room > 0) bytes.addAll(chunk.take(room));
        if (bytes.length >= maxBytes && !done.isCompleted) {
          done.complete();
          unawaited(sub.cancel());
        }
      },
      onError: (Object _) {
        if (!done.isCompleted) done.complete();
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
      cancelOnError: true,
    );
    try {
      await done.future.timeout(timeout);
    } on TimeoutException {
      // Head (or partial head) is enough for classification.
    } finally {
      unawaited(sub.cancel());
    }
    return bytes;
  }

  /// Parallel extensionless-live HLS probe (v0.24): short
  /// timeouts, head-only read (4KB), definitive answers cached
  /// for the next open. Never blocks the current open and never
  /// reopens over a stream that is already playing direct.
  Future<void> _probeExtensionlessLive(
    String url,
    Map<String, String> headers,
  ) async {
    if (!_extensionlessProbeInFlight.add(url)) return;
    final client = sharedUserSourceHttpClient;
    try {
      final request = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 2));
      headers.forEach(request.headers.set);
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-4095');
      final response = await request.close().timeout(
        const Duration(seconds: 2),
      );
      final head = await _readHeadBytes(
        response,
        timeout: const Duration(seconds: 2),
      );
      if (response.statusCode >= 200 && response.statusCode < 400) {
        _extensionlessHlsCache[url] = probeHeadLooksLikeHls(
          contentType: response.headers.contentType?.toString(),
          bodyHead: String.fromCharCodes(head),
        );
      }
      // Non-2xx/3xx or errors: no cache entry, a later open may
      // probe again (transient failures must not stick).
    } catch (_) {
      // Best-effort only; direct playback is unaffected.
    } finally {
      _extensionlessProbeInFlight.remove(url);
      // Shared client: never close (connection reuse).
    }
  }

  Future<String> _probeUrl(String url, Map<String, String> headers) async {
    final sw = Stopwatch()..start();
    // User-source stream probe: tolerate bad certs like mpv
    // (tls-verify=no) and AppState's client, else the probe reports
    // 证书异常 for streams that would actually play.
    final client = sharedUserSourceHttpClient;
    try {
      final request = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 8));
      headers.forEach(request.headers.set);
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-4095');
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      // Head only (v0.24): disconnect after 4KB instead of
      // draining a body whose server ignored the Range header.
      await _readHeadBytes(response, timeout: const Duration(seconds: 4));
      sw.stop();
      final ok = response.statusCode >= 200 && response.statusCode < 400;
      return '网络探测：HTTP ${response.statusCode}，${sw.elapsedMilliseconds}ms'
          '${ok ? '（网络可达）' : '（服务器拒绝/资源不存在）'}';
    } on SocketException catch (e) {
      return '网络探测：连接失败（${e.message}），当前网络不可达该源';
    } on HandshakeException {
      return '网络探测：证书有问题（源站证书异常）';
    } on TimeoutException {
      return '网络探测：请求超时（8 秒无响应，域名在当前网络可能不可达）';
    } catch (e) {
      return '网络探测：失败（${humanizeNetworkError(e)}）';
    }
  }

  /// media_kit asset playback is unreliable on some devices; copy the
  /// bundled sample to a temp file and play that instead.
  Future<String> _resolvePlayableUrl(String url) async {
    if (!url.startsWith('asset://')) return url;
    final assetPath = url.substring('asset://'.length).replaceFirst('/', '');
    final file = File(
      '${Directory.systemTemp.path}/${assetPath.split('/').last}',
    );
    if (!await file.exists() || await file.length() == 0) {
      final data = await rootBundle.load(assetPath);
      await file.writeAsBytes(data.buffer.asUint8List(), flush: true);
    }
    return file.path;
  }

  Future<void> _applyMpvSettings({
    bool softwareDecode = false,

    /// Null = infer from the current playback (settings-panel
    /// reapplies must not reset a proxy stream to the direct
    /// cache plan).
    bool? viaProxy,
  }) async {
    final effectiveViaProxy = viaProxy ?? (_proxyPlayback != null);
    final settings = _appState.settings;
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    final smooth =
        settings.perfMode == PerfMode.smooth ||
        PerfProfileService.instance.current.isSmooth;
    final live = entry.isLive;
    final plan = mpvCachePlan(
      live: live,
      viaProxy: effectiveViaProxy,
      smooth: smooth,
      bufferMb: settings.bufferMb,
      bufferTier: settings.bufferTier,
    );
    final forwardMb = PerfProfileService.instance.current.clampMpvCacheMb(
      plan.forwardMb,
    );
    final backMb = math.min(plan.backMb, (forwardMb / 2).ceil());
    final startForwardMb = startupCacheMb(
      forwardMb: forwardMb,
      viaProxy: effectiveViaProxy,
    );
    _cacheGrowMb = startForwardMb < forwardMb ? forwardMb : 0;
    final referer =
        entry.headers['Referer'] ??
        episode.headers['Referer'] ??
        settings.referer;
    final c = settings.subtitleColor;
    // Property map applied in PARALLEL (v0.28.48 首帧优先）: the
    // old code awaited ~25 setProperty platform round trips
    // serially on every open. Identical signature (reopen /
    // episode switch, same settings) skips entirely.
    // Notes on values: cache-pause-initial=no + cache-pause-wait
    // 0.5/1s (was 1/2) = first frame / resume as soon as any
    // cache exists; hr-seek live off; tls-verify=no (bundled
    // libmpv has no CA bundle); hwdec always written (soft-
    // decode retry must not stick); http-proxy/referrer always
    // written (empty clears a stale value on the shared handle
    // — v0.28.48 playback-proxy migration relies on this);
    // demuxer-lavf-o: reconnect without reconnect_streamed
    // (per-segment EOF fake stall), persistent HTTP, small
    // probe for fast format detection.
    final props = <String, String>{
      'cache': 'yes',
      'demuxer-max-bytes': '${startForwardMb * 1024 * 1024}',
      'demuxer-max-back-bytes': '${backMb * 1024 * 1024}',
      'cache-secs': '${plan.cacheSecs}',
      'demuxer-readahead-secs': '${plan.readaheadSecs}',
      'cache-pause-initial': 'no',
      'cache-pause-wait': smooth ? '0.3' : '0.5',
      'hr-seek': live ? 'no' : 'yes',
      'force-seekable': 'no',
      'demuxer-seekable-cache': live ? 'no' : 'yes',
      'ytdl': 'no',
      'hls-bitrate': _effectiveQuality.mpvHlsBitrate,
      'audio-delay': (settings.audioDelayMs / 1000).toString(),
      'referrer': referer,
      if (settings.experimentalPerf) ...{
        'framedrop': smooth ? 'vo' : 'no',
        'video-sync': smooth ? 'display-resample' : 'audio',
        'hr-seek-framedrop': smooth ? 'yes' : 'no',
        'vo': 'gpu-next,gpu',
      },
      'network-timeout':
          '${settings.timeoutSeconds < 15 ? 15 : settings.timeoutSeconds}',
      'tls-verify': 'no',
      'hwdec': softwareDecode ? 'no' : settings.hwdec,
      'user-agent': settings.userAgent.isEmpty
          ? 'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36'
          : settings.userAgent,
      'demuxer-lavf-o':
          'reconnect=1,reconnect_delay_max=1,'
          'http_persistent=1,multiple_requests=1,'
          'probesize=262144,analyzeduration=200000',
      'http-proxy': settings.proxy,
      'sub-font-size': settings.subtitleSize.round().toString(),
      'sub-color':
          '#${(c & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}',
      'sub-delay': (settings.subtitleOffsetMs / 1000).toString(),
      'audio-spdif': 'ac3,dts,eac3',
      'sub-auto': 'fuzzy',
      'sub-codepage': 'auto',
      'embeddedfonts': 'yes',
    };
    final signature = props.entries.map((e) => '${e.key}=${e.value}').join('|');
    if (signature == _lastMpvSignature) return;
    _lastMpvSignature = signature;
    await Future.wait([
      for (final e in props.entries)
        platform.setProperty(e.key, e.value).catchError((_) {}),
    ]);
  }

  void _maybeSkipOutro(Duration position) {
    if (entry.isLive) return;
    final outro = _skipMark.outroSeconds;
    // Seeking back before the credits re-arms a spent mark.
    if (_skipOutroDone &&
        outroShouldRearm(
          outroSeconds: outro,
          position: position,
          duration: _duration,
        )) {
      _skipOutroDone = false;
    }
    if (!shouldSkipOutro(
      isLive: entry.isLive,
      alreadyDone: _skipOutroDone,
      opening: _opening,
      outroSeconds: outro,
      position: position,
      duration: _duration,
    )) {
      return;
    }
    if (_episodeIndex + 1 < entry.playableEpisodes.length) {
      _advanceToNextEpisode('跳过片尾，播放下一集');
    } else {
      _skipOutroDone = true;
      _clearPendingSkip();
      // ignore: unawaited_futures
      _player.pause().catchError((_) {});
      _showHint('已跳过片尾');
    }
  }

  Future<void> _enterPip() async {
    // PiP puts the activity in paused state; lifecycle handler must
    // not pause playback for it.
    _pipActive = true;
    _pipEnteredAt = DateTime.now();
    try {
      final ok = await _pipChannel.invokeMethod<bool>('enterPip');
      if (ok != true) {
        _pipActive = false;
        _pipEnteredAt = null;
      }
      if (ok != true && mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('当前设备不支持画中画')));
      }
    } catch (_) {
      _pipActive = false;
      _pipEnteredAt = null;
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('画中画不可用')));
      }
    }
  }

  Future<void> _castDlna() async {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const AlertDialog(
        content: Row(
          children: [
            CircularProgressIndicator(),
            SizedBox(width: 16),
            Flexible(
              child: Text(
                '正在搜索投屏设备…',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
    List<DlnaDevice> devices;
    try {
      devices = await DlnaService.discover();
    } catch (e) {
      devices = const [];
    }
    if (!mounted) return;
    Navigator.of(context).pop();
    if (devices.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('没找到 DLNA 设备，请确认电视与手机在同一 Wi-Fi')),
      );
      return;
    }
    final chosen = await showModalBottomSheet<DlnaDevice>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                '选择投屏设备（实验性）',
                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16),
              ),
            ),
            for (final d in devices)
              ListTile(
                leading: const Icon(Icons.tv_rounded),
                title: Text(d.name),
                subtitle: Text(
                  d.avTransportControlUrl == null
                      ? '无 AVTransport 接口，可能无法投放'
                      : 'DLNA MediaRenderer',
                ),
                onTap: () => Navigator.of(sheetContext).pop(d),
              ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    try {
      await DlnaService.cast(chosen, episode.url, title: entry.title);
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('已投放到 ${chosen.name}')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  /// 音轨 / 字幕轨 picker. Bottom-bar 字幕 and 音轨 each open only
  /// their own half; the combined form is not used anywhere else.
  Future<void> _showTrackMenu({bool audio = true, bool subtitle = true}) async {
    final tracks = _player.state.tracks;
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (audio) ...[
                const Padding(
                  padding: EdgeInsets.fromLTRB(20, 18, 20, 6),
                  child: Text(
                    '音轨',
                    style: TextStyle(fontWeight: FontWeight.w900, fontSize: 16),
                  ),
                ),
                if (tracks.audio.isEmpty)
                  const ListTile(title: Text('无可选音轨'))
                else
                  for (final t in tracks.audio)
                    ListTile(
                      leading: const Icon(Icons.audiotrack_rounded),
                      title: Text(t.title ?? t.language ?? '音轨 ${t.id}'),
                      subtitle: Text(
                        [t.language, t.codec].whereType<String>().join(' · '),
                      ),
                      onTap: () {
                        _player.setAudioTrack(t);
                        Navigator.of(sheetContext).pop();
                      },
                    ),
              ],
              if (subtitle) ...[
                const Padding(
                  padding: EdgeInsets.fromLTRB(20, 14, 20, 6),
                  child: Text(
                    '字幕轨',
                    style: TextStyle(fontWeight: FontWeight.w900, fontSize: 16),
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.subtitles_off_rounded),
                  title: const Text('关闭字幕'),
                  onTap: () {
                    _player.setSubtitleTrack(SubtitleTrack.no());
                    Navigator.of(sheetContext).pop();
                  },
                ),
                for (final t in tracks.subtitle)
                  ListTile(
                    leading: const Icon(Icons.subtitles_rounded),
                    title: Text(t.title ?? t.language ?? '字幕 ${t.id}'),
                    subtitle: Text(
                      [t.language, t.codec].whereType<String>().join(' · '),
                    ),
                    onTap: () {
                      _player.setSubtitleTrack(t);
                      Navigator.of(sheetContext).pop();
                    },
                  ),
                ListTile(
                  leading: const Icon(Icons.link_rounded),
                  title: const Text('加载外挂字幕（URL）'),
                  subtitle: const Text('支持 .srt / .ass / .vtt 直链'),
                  onTap: () async {
                    Navigator.of(sheetContext).pop();
                    final ctrl = TextEditingController();
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (dialogContext) => AlertDialog(
                        title: const Text('外挂字幕地址'),
                        content: TextField(
                          controller: ctrl,
                          keyboardType: TextInputType.url,
                          decoration: const InputDecoration(
                            hintText: 'https://example.com/sub.srt',
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () =>
                                Navigator.of(dialogContext).pop(false),
                            child: const Text('取消'),
                          ),
                          FilledButton(
                            onPressed: () =>
                                Navigator.of(dialogContext).pop(true),
                            child: const Text('加载'),
                          ),
                        ],
                      ),
                    );
                    final url = ctrl.text.trim();
                    disposeDialogController(ctrl);
                    if (ok == true && url.isNotEmpty && mounted && !_disposed) {
                      await _player.setSubtitleTrack(
                        SubtitleTrack.uri(url, title: '外挂字幕'),
                      );
                      _showHint('字幕已加载');
                    }
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.search_rounded),
                  title: const Text('在线字幕搜索'),
                  subtitle: const Text('主流字幕站 API 均需个人 token，暂无公开免 key 接口'),
                  onTap: () async {
                    Navigator.of(sheetContext).pop();
                    await showDialog<void>(
                      context: context,
                      builder: (dialogContext) => AlertDialog(
                        title: const Text('在线字幕'),
                        content: const Text(
                          'OpenSubtitles / 射手网等字幕 API 都需要个人开发者 token，'
                          '本应用不内置他人凭据。你可以在字幕站搜到字幕直链后，'
                          '用上面的「加载外挂字幕（URL）」加载；网盘同目录的同名字幕会自动匹配。',
                          style: TextStyle(height: 1.5),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.of(dialogContext).pop(),
                            child: const Text('知道了'),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ],
              const SizedBox(height: 16),
            ],
          ),
        ),
      ),
    );
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    // While a 片头/片尾 mark awaits its confirming tap, keep the
    // controls up for the whole confirm window.
    final pending =
        _pendingIntroSeconds != null || _pendingOutroSeconds != null;
    _hideTimer = Timer(
      pending
          ? skipConfirmWindow + const Duration(seconds: 1)
          : playerControlsAutoHide,
      () {
        if (mounted && _playing) setState(() => _controlsVisible = false);
      },
    );
  }

  void _showHint(
    String text, {
    Duration duration = const Duration(milliseconds: 800),
  }) {
    if (_disposed) return;
    try {
      _gestureHintN.value = text;
    } catch (_) {
      return;
    }
    _hintTimer?.cancel();
    _hintTimer = Timer(duration, () {
      if (_disposed) return;
      try {
        _gestureHintN.value = null;
      } catch (_) {}
    });
  }

  /// Show controls and restart the auto-hide countdown.
  void _pokeControls() {
    if (!mounted || _disposed) return;
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _scheduleHide();
  }

  /// Open a bottom sheet without the controls auto-hiding behind it;
  /// they come back (with a fresh countdown) when the sheet closes.
  Future<void> _openSheet(Future<void> Function() open) async {
    _hideTimer?.cancel();
    await open();
    _pokeControls();
  }

  void _toggleLock() {
    setState(() => _locked = !_locked);
    _panelVersionN.value++;
    _showHint(_locked ? '已锁定，点锁图标解锁' : '已解锁');
    _pokeControls();
  }

  void _toggleNight() {
    setState(() => _nightMode = !_nightMode);
    _panelVersionN.value++;
    _showHint(_nightMode ? '夜间模式已开' : '夜间模式已关');
    _pokeControls();
  }

  void _setVolume(double v) {
    _volume = v.clamp(0, 100);
    if (_volume > 0) _volumeBeforeMute = _volume;
    // ignore: unawaited_futures
    _player.setVolume(_volume).catchError((_) {});
  }

  /// 刷新: reload the current line at the current position.
  void _refresh() {
    _resetRecoverySession();
    setState(() {
      _errorText = null;
      _errorDetailText = null;
    });
    _showHint('正在刷新…');
    // Refresh must really refresh (v0.24): release the proxy
    // session so prepare() builds a new one instead of handing
    // back the stale cached session.
    _openCurrent(resume: true, keepLine: true, forceProxyRefresh: true);
    _pokeControls();
  }

  void _switchEpisodeTo(int index) {
    final episodes = entry.playableEpisodes;
    if (index < 0 || index >= episodes.length) return;
    _clearPendingSkip();
    _resetRecoverySession();
    _recentAutoAdvances.clear();
    setState(() => _episodeIndex = index);
    _showHint(episodes[index].name);
    _openCurrent(fromStart: true);
    _pokeControls();
  }

  /// Detail 继续播放/播放 button. The page already auto-plays on
  /// open, so this is a jump-to-resume-point: a different history
  /// episode opens through the normal path with the saved position
  /// applied (resume, not fromStart); the already-loaded episode
  /// just (re)plays, reopening only if it had errored. Without
  /// history it goes to the first episode from its start.
  void _playContinueTarget(ContinuePlayTarget target) {
    if (_locked) {
      _showHint('已锁定，先解锁');
      setState(() => _controlsVisible = true);
      return;
    }
    final index = target.episodeIndex;
    if (index >= 0 && index != _episodeIndex) {
      if (!target.resume) {
        _switchEpisodeTo(index);
        return;
      }
      _clearPendingSkip();
      _resetRecoverySession();
      setState(() => _episodeIndex = index);
      _showHint(episode.name);
      // Neither resume:true (that reuses the current position) nor
      // fromStart: the plain open applies resumePositionMs, i.e.
      // the history position this button advertises. Restore the
      // snapshot first — the initial autoplay's history record
      // (first episode, ~0) may have overwritten it meanwhile.
      final snap = _openedHistory;
      if (snap != null && snap.entry.id == entry.id) {
        unawaited(
          _appState.recordHistory(entry, snap.episodeName, snap.positionMs),
        );
      }
      _openCurrent();
      _pokeControls();
      return;
    }
    if (_errorText != null) {
      _resetRecoverySession();
      _openCurrent(resume: true, keepLine: true);
    } else {
      // ignore: unawaited_futures
      _player.play().catchError((_) {});
    }
    _pokeControls();
  }

  void _stepEpisode(int delta) {
    final target = _episodeIndex + delta;
    if (target < 0) {
      _showHint('已经是第一集');
      return;
    }
    if (target >= entry.playableEpisodes.length) {
      _showHint('已经是最后一集');
      return;
    }
    _switchEpisodeTo(target);
  }

  /// Breadcrumb for the skip-mark path (v0.23): if the
  /// process still dies around 片头/片尾， the error log shows
  /// the last action and the player state it acted on —
  /// native mpv crashes leave no other trace (the native
  /// handler only sees Java exceptions). State only, no URLs.
  void _skipBreadcrumb(String action) {
    unawaited(
      ErrorLog.record(
        'skipMark',
        '$action pos=${_position.inSeconds}s '
            'dur=${_duration.inSeconds}s opening=$_opening '
            'buffering=$_buffering started=$_startedPlaying '
            'seq=$_openSeq',
        null,
      ),
    );
  }

  /// Cancel any coalesced 片头 seek (episode switch, reopen,
  /// give-up, dispose).
  void _cancelQueuedSkipSeek() {
    _skipSeekTimer?.cancel();
    _skipSeekTimer = null;
    _queuedSkipSeekIntroSeconds = null;
  }

  /// Request the seek that follows confirming/tuning 片头，
  /// coalesced (v0.23): 微调 tap bursts debounce to the final
  /// value, and seeks closer than [skipSeekMinInterval]
  /// collapse into one. The seek re-validates everything
  /// when it fires — same open, stream started, position
  /// still before the mark, target inside the duration
  /// ([safeIntroSeekTarget]) — so a stale request can never
  /// seek a loading/replaced stream.
  void _requestIntroSeek(int introSeconds, {required bool debounce}) {
    _queuedSkipSeekIntroSeconds = clampSkipSeconds(introSeconds);
    _queuedSkipSeekOpenSeq = _openSeq;
    _skipSeekTimer?.cancel();
    final now = DateTime.now();
    var delay = debounce ? skipSeekDebounce : Duration.zero;
    if (skipSeekTooSoon(_lastSkipSeekAt, now)) {
      final wait = skipSeekMinInterval - now.difference(_lastSkipSeekAt!);
      if (wait > delay) delay = wait;
    }
    if (delay == Duration.zero) {
      _fireQueuedSkipSeek();
    } else {
      _skipSeekTimer = Timer(delay, _fireQueuedSkipSeek);
    }
  }

  void _fireQueuedSkipSeek() {
    _skipSeekTimer = null;
    final intro = _queuedSkipSeekIntroSeconds;
    _queuedSkipSeekIntroSeconds = null;
    if (intro == null || _disposed || !mounted) return;
    if (_queuedSkipSeekOpenSeq != _openSeq) return;
    try {
      final target = safeIntroSeekTarget(
        isLive: entry.isLive,
        opening: _opening,
        startedPlaying: _startedPlaying,
        introSeconds: intro,
        position: _position,
        duration: _duration,
      );
      if (target == null) return;
      _lastSkipSeekAt = DateTime.now();
      _skipBreadcrumb('seek intro=${intro}s');
      _seekTo(target);
      _showHint('已跳过片头');
    } catch (e, st) {
      unawaited(ErrorLog.record('skipMark', e, st));
    }
  }

  /// Save skip intro/outro and apply to the playing stream right
  /// away: extending the intro past the current position jumps to
  /// the new intro end (coalesced safe seek, see
  /// [_requestIntroSeek]); a new outro is re-evaluated immediately
  /// (even while paused) unless [applyOutroNow] is false — the
  /// two-tap outro confirm passes false so confirming at the
  /// credits start doesn't instantly jump to the next episode;
  /// it takes effect from the next episode on.
  /// [debounceSeek] is for 更多 微调 stepper bursts.
  void _saveSkip({
    int? intro,
    int? outro,
    bool applyOutroNow = true,
    bool debounceSeek = false,
    bool breadcrumb = true,
  }) {
    // Per-show (v0.21): saved under site+title, shared by all
    // episodes/lines of this show, invisible to other shows.
    // The legacy global stays as other shows' default.
    // v0.22/v0.23: the whole save is exception-isolated —
    // tapping 片头/片尾 must never crash playback, whatever
    // storage or listener state is underneath. Failures land
    // in error_log and surface as a hint.
    try {
      if (breadcrumb) {
        _skipBreadcrumb(
          'save ${intro != null ? 'intro=${clampSkipSeconds(intro)}s' : ''}'
          '${outro != null ? 'outro=${clampSkipSeconds(outro)}s' : ''}',
        );
      }
      final before = _skipMark;
      // updateSettings replaces settings synchronously, then
      // persists + notifies async; a persistence/listener failure
      // is logged, not left as an uncaught async error.
      unawaited(
        _appState
            .updateSettings(
              _appState.settings.withSkipMark(
                siteKey: entry.siteKey,
                title: entry.title,
                introSeconds: intro == null ? null : clampSkipSeconds(intro),
                outroSeconds: outro == null ? null : clampSkipSeconds(outro),
              ),
            )
            .catchError((Object e, StackTrace st) {
              unawaited(ErrorLog.record('skipMark', e, st));
              _showHint('片头片尾保存失败，已记录日志', duration: _skipHintDuration);
            }),
      );
      final after = _skipMark;
      if (mounted && !_disposed) setState(() {});
      if (!_disposed) _panelVersionN.value++;
      if (entry.isLive) return;
      if (intro != null &&
          after.introSeconds > clampSkipSeconds(before.introSeconds) &&
          safeIntroSeekTarget(
                isLive: entry.isLive,
                opening: _opening,
                startedPlaying: _startedPlaying,
                introSeconds: after.introSeconds,
                position: _position,
                duration: _duration,
              ) !=
              null) {
        _requestIntroSeek(after.introSeconds, debounce: debounceSeek);
      }
      if (outro != null && applyOutroNow) {
        _skipOutroDone = false;
        _maybeSkipOutro(_position);
      }
    } catch (e, st) {
      unawaited(ErrorLog.record('skipMark', e, st));
      _showHint('保存失败，请稍后再试', duration: _skipHintDuration);
    }
  }

  /// Shared guard for 片头/片尾 taps. Returns true when the tap
  /// may proceed; otherwise shows why not. Recording while the
  /// stream is still opening would capture a stale position (and
  /// confirming would seek into the mpv load race); an empty
  /// title has no per-show key to store under.
  bool _skipTapAllowed() {
    if (_disposed || !mounted) return false;
    if (entry.isLive) {
      _showHint('直播不支持去片头片尾');
      return false;
    }
    if (!skipMarkTitleUsable(entry.title)) {
      _showHint('剧名为空，无法按剧保存片头片尾', duration: _skipHintDuration);
      return false;
    }
    if (_opening || !_startedPlaying) {
      _showHint('正在加载，播放开始后再记录', duration: _skipHintDuration);
      return false;
    }
    return true;
  }

  void _clearPendingSkip() {
    _pendingIntroSeconds = null;
    _pendingOutroSeconds = null;
    _pendingIntroAt = null;
    _pendingOutroAt = null;
    _pendingIntroOpenSeq = null;
    _pendingOutroOpenSeq = null;
    _pendingSkipTimer?.cancel();
    _pendingSkipTimer = null;
  }

  void _armPendingSkipExpiry() {
    _pendingSkipTimer?.cancel();
    _pendingSkipTimer = Timer(skipConfirmWindow, () {
      if (_disposed || !mounted) return;
      try {
        _clearPendingSkip();
        _panelVersionN.value++;
        setState(() {});
      } catch (e, st) {
        unawaited(ErrorLog.record('skipMark', e, st));
      }
    });
  }

  static const _skipHintDuration = Duration(milliseconds: 2600);

  /// FongMi-style 片头 marking: first tap records the current
  /// position as the intro end, second tap (within
  /// [skipConfirmWindow], same open) confirms and saves.
  /// Long-press clears (see [_clearSkip]). Works identically
  /// from the fullscreen bottom bar and the portrait 更多
  /// panel. Fully exception-isolated (v0.23).
  void _tapSkipIntro() {
    try {
      if (!_skipTapAllowed()) return;
      final pending = _pendingIntroSeconds;
      if (pending != null &&
          skipPendingStillApplies(
            pendingOpenSeq: _pendingIntroOpenSeq,
            currentOpenSeq: _openSeq,
            recordedAt: _pendingIntroAt,
            now: DateTime.now(),
          )) {
        _pendingIntroSeconds = null;
        _pendingIntroAt = null;
        _pendingIntroOpenSeq = null;
        if (_pendingOutroSeconds == null) _pendingSkipTimer?.cancel();
        _saveSkip(intro: pending);
        _showHint('本剧片头已设为 ${pending}s，下一集自动跳过', duration: _skipHintDuration);
      } else {
        final candidate = skipIntroCandidate(_position, duration: _duration);
        if (candidate == null) {
          _showHint(
            _position.inSeconds <= 0
                ? '先播放到片头结束处，再点「片头」记录'
                : (_duration > Duration.zero &&
                          _position > _duration + const Duration(seconds: 2)
                      ? '当前进度异常，未记录'
                      : '片头点超过 600s 上限，未记录'),
            duration: _skipHintDuration,
          );
          return;
        }
        _pendingIntroSeconds = candidate;
        _pendingIntroAt = DateTime.now();
        _pendingIntroOpenSeq = _openSeq;
        _armPendingSkipExpiry();
        _panelVersionN.value++;
        if (mounted) setState(() {});
        _showHint(
          '已记录片头结束点 ${candidate}s，再点一次确认（长按清除）',
          duration: _skipHintDuration,
        );
      }
      _pokeControls();
    } catch (e, st) {
      unawaited(ErrorLog.record('skipMark', e, st));
      _showHint('片头操作失败，已记录日志', duration: _skipHintDuration);
    }
  }

  /// 片尾 marking: first tap records the time remaining to the
  /// end, second tap confirms. Confirming does not skip the
  /// current episode (see [_saveSkip] applyOutroNow).
  void _tapSkipOutro() {
    try {
      if (!_skipTapAllowed()) return;
      final pending = _pendingOutroSeconds;
      if (pending != null &&
          skipPendingStillApplies(
            pendingOpenSeq: _pendingOutroOpenSeq,
            currentOpenSeq: _openSeq,
            recordedAt: _pendingOutroAt,
            now: DateTime.now(),
          )) {
        _pendingOutroSeconds = null;
        _pendingOutroAt = null;
        _pendingOutroOpenSeq = null;
        if (_pendingIntroSeconds == null) _pendingSkipTimer?.cancel();
        _saveSkip(outro: pending, applyOutroNow: false);
        // Current episode plays out; the mark applies from the
        // next episode (flag resets when a new episode opens).
        _skipOutroDone = true;
        _showHint('本剧片尾已设为剩余 ${pending}s，下一集自动跳过', duration: _skipHintDuration);
      } else {
        final candidate = skipOutroCandidate(_position, _duration);
        if (candidate == null) {
          _showHint(
            _duration == Duration.zero
                ? '时长未知，暂不能记录片尾'
                : (_duration - _position).inSeconds > 600
                ? '距结尾还剩 ${(_duration - _position).inSeconds}s，请到片尾开始处再记录'
                : '已到结尾，无法记录片尾',
            duration: _skipHintDuration,
          );
          return;
        }
        _pendingOutroSeconds = candidate;
        _pendingOutroAt = DateTime.now();
        _pendingOutroOpenSeq = _openSeq;
        _armPendingSkipExpiry();
        _panelVersionN.value++;
        if (mounted) setState(() {});
        _showHint(
          '已记录片尾剩余 ${candidate}s，再点一次确认（长按清除）',
          duration: _skipHintDuration,
        );
      }
      _pokeControls();
    } catch (e, st) {
      unawaited(ErrorLog.record('skipMark', e, st));
      _showHint('片尾操作失败，已记录日志', duration: _skipHintDuration);
    }
  }

  /// Long-press 片头/片尾 (or 清除 in 更多): drop the saved mark
  /// and any pending one.
  void _clearSkip({required bool intro}) {
    try {
      if (_disposed || !mounted) return;
      if (entry.isLive) {
        _showHint('直播不支持去片头片尾');
        return;
      }
      _skipBreadcrumb('clear ${intro ? 'intro' : 'outro'}');
      final mark = _skipMark;
      final saved = intro ? mark.introSeconds : mark.outroSeconds;
      final hadPending = intro
          ? _pendingIntroSeconds != null
          : _pendingOutroSeconds != null;
      if (intro) {
        _pendingIntroSeconds = null;
        _pendingIntroAt = null;
        _pendingIntroOpenSeq = null;
        _cancelQueuedSkipSeek();
      } else {
        _pendingOutroSeconds = null;
        _pendingOutroAt = null;
        _pendingOutroOpenSeq = null;
      }
      if (_pendingIntroSeconds == null && _pendingOutroSeconds == null) {
        _pendingSkipTimer?.cancel();
      }
      if (saved > 0) {
        if (intro) {
          _saveSkip(intro: 0, breadcrumb: false);
        } else {
          _saveSkip(outro: 0, breadcrumb: false);
        }
      } else {
        _panelVersionN.value++;
        if (mounted) setState(() {});
      }
      _showHint(
        saved > 0 || hadPending
            ? '本剧${intro ? '片头' : '片尾'}已清除'
            : '${intro ? '片头' : '片尾'}未设置',
      );
      _pokeControls();
    } catch (e, st) {
      unawaited(ErrorLog.record('skipMark', e, st));
      _showHint('清除失败，已记录日志', duration: _skipHintDuration);
    }
  }

  /// Bottom-bar 倍速: tap cycles up through [playbackRates];
  /// 更多 keeps the detailed chips for direct selection.
  void _cycleRate() {
    final r = nextPlaybackRate(_rate);
    setState(() => _rate = r);
    _saveRate(r);
    // ignore: unawaited_futures
    _player.setRate(r).catchError((_) {});
    _panelVersionN.value++;
    _showHint('${r}x');
    _pokeControls();
  }

  /// Bottom-bar 比例: tap cycles the five modes; 更多 keeps chips.
  void _cycleAspect() {
    setState(
      () => _aspectIndex = (_aspectIndex + 1) % playerAspectNames.length,
    );
    _appState.updateSettings(
      _appState.settings.copyWith(playerAspect: _aspectIndex),
    );
    _panelVersionN.value++;
    _showHint('画面比例：${playerAspectNames[_aspectIndex]}');
    _pokeControls();
  }

  Future<void> _toggleFullscreen() async {
    if (!mounted || _disposed) return;
    setState(() => _fullscreen = !_fullscreen);
    if (_fullscreen) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _sleepTimer?.cancel();
    // Never let a player SnackBar outlive the player page
    // (v0.9: the stall bar stayed on other tabs / fullscreen).
    try {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
    } catch (_) {}
    WidgetsBinding.instance.removeObserver(this);
    // Persist resume position (history capped at 10 in AppState).
    // ignore: unawaited_futures
    _appState
        .recordHistory(entry, episode.name, _position.inMilliseconds)
        .catchError((_) {});
    if (!_keepOrientationOnDispose) {
      // ignore: unawaited_futures
      SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
      // ignore: unawaited_futures
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    _prewarmNextTimer?.cancel();
    _mpvOps.clear();
    _hideTimer?.cancel();
    _hintTimer?.cancel();
    _watchdog?.cancel();
    _stallTimer?.cancel();
    _pendingSkipTimer?.cancel();
    _cancelQueuedSkipSeek();
    HlsProxy.instance.release(_proxyPlayback?.sessionId);
    for (final sub in _subs) {
      // ignore: unawaited_futures
      sub.cancel();
    }
    // Anti-串音: mute+pause+stop BEFORE dispose, in that order.
    // (v0.7 fired an un-awaited dispose() with no stop, so audio
    // kept playing after exit and mixed with the next stream.)
    // Release only unregisters us if we are still the active player.
    PlaybackManager.instance.release(_playbackToken);
    // ignore: unawaited_futures
    _shutdownPlayer();
    _positionN.dispose();
    _durationN.dispose();
    _scrubN.dispose();
    _gestureHintN.dispose();
    _brightnessShadeN.dispose();
    _panelVersionN.dispose();
    super.dispose();
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final videoArea = _buildVideoArea(context);
    // Silence the moment the route pops, before dispose runs.
    Widget wrap(Widget child) => PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          // ignore: unawaited_futures
          PlaybackManager.silence(_player);
        }
      },
      child: child,
    );
    if (_fullscreen) {
      return wrap(Scaffold(backgroundColor: Colors.black, body: videoArea));
    }
    return wrap(
      Scaffold(
        body: MochiBackground(
          child: SafeArea(
            child: Column(
              children: [
                _buildTopBar(context, state),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(24),
                    child: AspectRatio(aspectRatio: 16 / 9, child: videoArea),
                  ),
                ),
                Expanded(child: _buildDetail(context, state)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopBar(BuildContext context, AppState state) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 16, 8),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back_rounded),
            onPressed: () => Navigator.of(context).pop(),
          ),
          Expanded(
            child: Text(
              entry.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
            ),
          ),
          IconButton(
            icon: Icon(
              state.isFavorite(entry)
                  ? Icons.favorite_rounded
                  : Icons.favorite_border_rounded,
              color: state.isFavorite(entry) ? MochiColors.coral : null,
            ),
            onPressed: () => state.toggleFavorite(entry),
          ),
        ],
      ),
    );
  }

  Widget _buildVideoArea(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return GestureDetector(
          onTap: () {
            setState(() => _controlsVisible = !_controlsVisible);
            if (_controlsVisible) _scheduleHide();
          },
          onDoubleTapDown: (details) {
            if (_locked) return;
            // Double-taps on the control chrome belong to the
            // chrome: a quick record→confirm on 片头/片尾 must
            // not fire the ±10s seek (v0.23, see
            // controlsGestureShielded).
            if (controlsGestureShielded(
              dy: details.localPosition.dy,
              height: constraints.maxHeight,
              fullscreen: _fullscreen,
            )) {
              return;
            }
            if (entry.isLive) {
              // ignore: unawaited_futures
              _player.playOrPause().catchError((_) {});
              return;
            }
            final dx = details.localPosition.dx;
            if (dx < constraints.maxWidth * 0.4) {
              _seekTo(_position - const Duration(seconds: 10));
              _showHint('-10s');
            } else if (dx > constraints.maxWidth * 0.6) {
              _seekTo(_position + const Duration(seconds: 10));
              _showHint('+10s');
            } else {
              // ignore: unawaited_futures
              _player.playOrPause().catchError((_) {});
            }
          },
          onVerticalDragStart: (details) {
            _dragFromControls = controlsGestureShielded(
              dy: details.localPosition.dy,
              height: constraints.maxHeight,
              fullscreen: _fullscreen,
            );
          },
          onVerticalDragUpdate: (details) {
            if (_locked || _dragFromControls) return;
            final rightSide =
                details.localPosition.dx > constraints.maxWidth / 2;
            final delta = -details.delta.dy / constraints.maxHeight;
            if (rightSide) {
              _volume = (_volume + delta * 130).clamp(0, 100);
              // ignore: unawaited_futures
              _player.setVolume(_volume).catchError((_) {});
              _showHint('音量 ${_volume.round()}%');
            } else {
              final shade = (_brightnessShadeN.value - delta).clamp(0.0, 0.75);
              _brightnessShadeN.value = shade;
              _showHint('亮度 ${((1 - shade / 0.75) * 100).round()}%');
            }
          },
          onLongPressStart: (details) {
            if (_locked) return;
            // Long-press on the chrome is the button's own
            // （片头/片尾 long-press clears), not 2x speed.
            if (controlsGestureShielded(
              dy: details.localPosition.dy,
              height: constraints.maxHeight,
              fullscreen: _fullscreen,
            )) {
              return;
            }
            _longPressSpeed = true;
            // ignore: unawaited_futures
            _player.setRate(2.0).catchError((_) {});
            _showHint('2.0x 快进中');
          },
          onLongPressEnd: (_) {
            if (_longPressSpeed) {
              _longPressSpeed = false;
              // ignore: unawaited_futures
              _player.setRate(_rate).catchError((_) {});
              _showHint('${_rate}x');
            }
          },
          onHorizontalDragStart: (details) {
            _dragFromControls = controlsGestureShielded(
              dy: details.localPosition.dy,
              height: constraints.maxHeight,
              fullscreen: _fullscreen,
            );
            // Live is unseekable (v0.24): never arm a scrub target,
            // so Update/End have nothing to seek to.
            if (!_locked && !_dragFromControls && !entry.isLive) {
              _dragTarget = _position;
            } else {
              _dragTarget = null;
            }
          },
          onHorizontalDragUpdate: (details) {
            if (_locked ||
                _dragFromControls ||
                entry.isLive ||
                _duration == Duration.zero) {
              return;
            }
            // Accumulate only; seek once on drag end. Seeking mpv on
            // every drag event thrashes the demuxer + proxy window.
            final deltaMs =
                details.delta.dx /
                constraints.maxWidth *
                _duration.inMilliseconds *
                0.6;
            final base = _dragTarget ?? _position;
            _dragTarget = Duration(
              milliseconds: (base.inMilliseconds + deltaMs).round().clamp(
                0,
                _duration.inMilliseconds,
              ),
            );
            _showHint('${_fmt(_dragTarget!)} / ${_fmt(_duration)}');
          },
          onHorizontalDragEnd: (_) {
            final target = _dragTarget;
            _dragTarget = null;
            // Live guard (v0.24) on top of _seekTo's own: a drag
            // that started before a channel switch to live must
            // not seek the live stream on release.
            if (!_locked && !entry.isLive && target != null) {
              _seekTo(target);
            }
          },
          onHorizontalDragCancel: () => _dragTarget = null,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Container(color: Colors.black),
              Video(
                controller: _controller,
                controls: NoVideoControls,
                fill: Colors.black,
                fit: _aspectIndex == 1 ? BoxFit.cover : BoxFit.contain,
                aspectRatio: switch (_aspectIndex) {
                  2 => 16 / 9,
                  3 => 4 / 3,
                  4 => 1.0,
                  _ => null,
                },
              ),
              ValueListenableBuilder<double>(
                valueListenable: _brightnessShadeN,
                builder: (_, shade, _) => shade <= 0
                    ? const SizedBox.shrink()
                    : IgnorePointer(
                        child: Container(
                          color: Colors.black.withValues(alpha: shade),
                        ),
                      ),
              ),
              // Night mode: fixed dark filter over the picture only
              // (controls above stay readable). Stacks with the
              // brightness-gesture shade.
              if (_nightMode)
                IgnorePointer(
                  child: Container(color: Colors.black.withValues(alpha: 0.45)),
                ),
              if ((_buffering || _opening) && _errorText == null)
                // Small centred pill (v0.19): 18dp spinner +
                // 11.5dp label, not a big spinner block.
                Center(
                  child: PlayerBufferingPill(
                    label: _phaseLabel ?? '正在缓冲…',
                    onCancel: _cancelBuffering,
                  ),
                ),
              // Error panel owns the whole video area (bounded +
              // scrollable); controls hide while it shows so text
              // and buttons never overlap the bottom bar, in the
              // small portrait window or fullscreen alike.
              if (_errorText != null)
                Positioned.fill(
                  child: PlayerErrorPanel(
                    message: _errorText!,
                    probeInfo: _probeInfo,
                    lineInfo:
                        '当前线路 ${_lineIndex + 1}/${_lines.length}：'
                        '${_copyableUrl ?? _currentUrl}',
                    detail: _errorDetailText,
                    maxHeight: constraints.maxHeight,
                    onRetry: _retryFromStart,
                    onSwitchLine: _lines.length > 1
                        ? () => _switchLine((_lineIndex + 1) % _lines.length)
                        : null,
                    onPickEpisode: () => _openSheet(
                      entry.isLive ? _showChannelSheet : _showEpisodeSheet,
                    ),
                    pickLabel: entry.isLive ? '选台' : '选集',
                    onExitFullscreen: _fullscreen ? _toggleFullscreen : null,
                    copyableUrl: _copyableUrl,
                    onCopied: () => _showHint('已复制'),
                    useSafeArea: _fullscreen,
                  ),
                ),
              ValueListenableBuilder<String?>(
                valueListenable: _gestureHintN,
                builder: (_, hint, _) => hint == null
                    ? const SizedBox.shrink()
                    : Center(
                        child: Container(
                          margin: const EdgeInsets.symmetric(horizontal: 24),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.82),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            hint,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
              ),
              // Hidden (and non-interactive) while the error panel
              // shows: no overlap, and the panel carries its own
              // retry / switch-line / pick-episode / exit actions.
              AnimatedOpacity(
                opacity: _controlsVisible && _errorText == null ? 1 : 0,
                duration: const Duration(milliseconds: 220),
                child: IgnorePointer(
                  ignoring: !_controlsVisible || _errorText != null,
                  child: _buildControls(context),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// Skin accent for player chrome (v0.19): the bar itself is
  /// always a translucent dark gradient (the old spring/crystal
  /// light panels covered half the picture); the skin only tints
  /// the accent (progress track / active key), kept light enough
  /// to read on black.
  ({Color fg, Color accent}) _skinColors(PlayerSkin skin) => switch (skin) {
    PlayerSkin.crystal => (fg: Colors.white, accent: const Color(0xFFFF4D55)),
    PlayerSkin.spring => (fg: Colors.white, accent: const Color(0xFFE50914)),
    PlayerSkin.classic ||
    PlayerSkin.follow => (fg: Colors.white, accent: const Color(0xFFE50914)),
  };

  Widget _barButton(
    ({Color fg, Color accent}) c, {
    required IconData icon,

    /// Custom-drawn icon (片头/片尾 marks) instead of [icon];
    /// receives the resolved button colour.
    Widget Function(Color color)? iconBuilder,
    required String label,
    required VoidCallback onTap,
    VoidCallback? onLongPress,
    bool active = false,
    bool dimmed = false,
    bool highlight = false,
    double iconSize = 22,
    double width = 54,
    String? tooltip,
  }) {
    // Highlight (全屏 / pending 片头片尾 mark) is accent-coloured
    // icon+label only (v0.19) — no solid colour-block button.
    final color = dimmed
        ? c.fg.withValues(alpha: 0.35)
        : (active || highlight)
        ? c.accent
        : c.fg;
    return SizedBox(
      width: width,
      child: Tooltip(
        message: tooltip ?? label,
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          onLongPress: onLongPress,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Scale down when the key shrinks below the icon
                // size in a tiny PiP/split sliver (v0.25).
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child:
                      iconBuilder?.call(color) ??
                      Icon(icon, size: iconSize, color: color),
                ),
                const SizedBox(height: 1),
                Text(
                  label,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: color,
                    fontSize: 9.5,
                    height: 1.1,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Progress row: current time and total time at the two ends,
  /// scrub locally and seek once on release. Live shows 正在直播
  /// (plus the current programme when EPG is known) instead.
  /// Layout lives in [PlayerProgressRow] (v0.25 extraction).
  Widget _buildProgressRow(BuildContext context, ({Color fg, Color accent}) c) {
    return PlayerProgressRow(
      isLive: entry.isLive,
      programTitle: entry.isLive
          ? _appState.currentProgram(entry)?.title
          : null,
      fg: c.fg,
      accent: c.accent,
      position: _positionN,
      duration: _durationN,
      scrub: _scrubN,
      formatTime: _fmt,
      introSeconds: _pendingIntroSeconds ?? _skipMark.introSeconds,
      outroSeconds: _pendingOutroSeconds ?? _skipMark.outroSeconds,
      onScrubStart: () => _hideTimer?.cancel(),
      onScrubChanged: (v) {
        _scrubN.value = v;
        _showHint(
          '${_fmt(Duration(milliseconds: (v * _duration.inMilliseconds).round()))} / ${_fmt(_duration)}',
        );
      },
      onScrubEnd: (v) {
        _scrubN.value = null;
        _seekTo(Duration(milliseconds: (v * _duration.inMilliseconds).round()));
        _scheduleHide();
      },
    );
  }

  /// Overlay chrome, de-duplicated (v0.12):
  ///
  /// Portrait small window: ONLY a slim bottom bar — 播放/暂停,
  /// 选集/选台, 更多, and 全屏 fixed at the bottom-right,
  /// highlighted. No overlay top bar (the page top bar already
  /// has back/title/收藏) and no toolbar card under the video;
  /// everything else lives in 更多.
  ///
  /// Fullscreen: top bar (exit / title / subtitle / LIVE) plus
  /// the full bottom row — 播放/暂停, 上一集/下一集 (live:
  /// 上一台/下一台), 选集/选台, 画质线路, 片头, 片尾, 倍速,
  /// 比例, 字幕, 音轨, 锁定, 夜间, 更多, 退出全屏 — compact
  /// icon+label buttons that shrink to fit one row; on very
  /// narrow screens the middle scrolls while 播放/暂停 and
  /// 退出全屏 stay fixed. Locked: only the unlock button remains
  /// and every video gesture except tap-to-show is shielded.
  Widget _buildControls(BuildContext context) {
    final skin = context.select<AppState, PlayerSkin>(
      (s) => s.settings.effectivePlayerSkin,
    );
    final c = _skinColors(skin);
    if (_locked) {
      return Align(
        alignment: Alignment.topRight,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Material(
            color: Colors.black.withValues(alpha: 0.55),
            shape: const CircleBorder(),
            child: IconButton(
              tooltip: '解锁',
              icon: const Icon(Icons.lock_rounded, color: Colors.white),
              onPressed: _toggleLock,
            ),
          ),
        ),
      );
    }
    final isLive = entry.isLive;
    final episodes = entry.playableEpisodes;
    final channelCount = isLive
        ? _appState.orderedEntries.where((e) => e.isLive).length
        : 0;

    Widget playButton(double w) => _barButton(
      c,
      icon: _playing
          ? Icons.pause_circle_filled_rounded
          : Icons.play_circle_filled_rounded,
      label: _playing ? '暂停' : '播放',
      iconSize: 22,
      width: w,
      onTap: () {
        _player.playOrPause();
        _pokeControls();
      },
    );
    Widget pickButton(double w) => _barButton(
      c,
      icon: Icons.list_alt_rounded,
      label: isLive ? '选台' : '选集',
      width: w,
      onTap: () => _openSheet(isLive ? _showChannelSheet : _showEpisodeSheet),
    );
    Widget moreButton(double w) => _barButton(
      c,
      icon: Icons.more_horiz_rounded,
      label: '更多',
      width: w,
      onTap: () => _openSheet(_showDebugPanel),
    );
    Widget skipIntroButton(double w) => _barButton(
      c,
      icon: Icons.fast_forward_rounded,
      iconBuilder: (color) => SkipMarkIcon(intro: true, color: color),
      label: skipMarkLabel(
        '片头',
        savedSeconds: _skipMark.introSeconds,
        pendingSeconds: _pendingIntroSeconds,
      ),
      width: w,
      dimmed: isLive,
      active: _skipMark.introSeconds > 0,
      highlight: _pendingIntroSeconds != null,
      tooltip: isLive ? '直播不支持去片头片尾' : '本剧片头：点按记录/确认，长按清除',
      onTap: _tapSkipIntro,
      onLongPress: () => _clearSkip(intro: true),
    );
    Widget skipOutroButton(double w) => _barButton(
      c,
      icon: Icons.last_page_rounded,
      iconBuilder: (color) => SkipMarkIcon(intro: false, color: color),
      label: skipMarkLabel(
        '片尾',
        savedSeconds: _skipMark.outroSeconds,
        pendingSeconds: _pendingOutroSeconds,
      ),
      width: w,
      dimmed: isLive,
      active: _skipMark.outroSeconds > 0,
      highlight: _pendingOutroSeconds != null,
      tooltip: isLive ? '直播不支持去片头片尾' : '本剧片尾：点按记录/确认，长按清除',
      onTap: _tapSkipOutro,
      onLongPress: () => _clearSkip(intro: false),
    );

    List<Widget> buttons(double w) {
      if (!_fullscreen) {
        // Portrait: never scrolls, never truncates. VOD adds
        // 片头/片尾 (v0.28) so marking works without fullscreen.
        return [
          playButton(w),
          pickButton(w),
          if (!isLive) skipIntroButton(w),
          if (!isLive) skipOutroButton(w),
          moreButton(w),
          _barButton(
            c,
            icon: Icons.fullscreen_rounded,
            label: '全屏',
            width: w,
            highlight: true,
            tooltip: '全屏播放',
            onTap: () {
              _toggleFullscreen();
              _pokeControls();
            },
          ),
        ];
      }
      return [
        playButton(w),
        _barButton(
          c,
          icon: Icons.skip_previous_rounded,
          label: isLive ? '上一台' : '上一集',
          width: w,
          dimmed: isLive ? channelCount < 2 : _episodeIndex <= 0,
          onTap: isLive
              ? (channelCount < 2
                    ? () => _showHint('没有其他直播频道')
                    : () => _switchChannel(_appState, -1))
              : () => _stepEpisode(-1),
        ),
        _barButton(
          c,
          icon: Icons.skip_next_rounded,
          label: isLive ? '下一台' : '下一集',
          width: w,
          dimmed: isLive
              ? channelCount < 2
              : _episodeIndex >= episodes.length - 1,
          onTap: isLive
              ? (channelCount < 2
                    ? () => _showHint('没有其他直播频道')
                    : () => _switchChannel(_appState, 1))
              : () => _stepEpisode(1),
        ),
        pickButton(w),
        _barButton(
          c,
          icon: Icons.swap_horiz_rounded,
          label: _videoHeight != null && _videoHeight! > 0
              ? qualityLabelForHeight(_videoHeight)
              : '画质线路',
          width: w,
          onTap: () => _openSheet(_showLineSheet),
        ),
        skipIntroButton(w),
        skipOutroButton(w),
        _barButton(
          c,
          icon: Icons.speed_rounded,
          label: _rate == 1.0 ? '倍速' : '${_rate}x',
          width: w,
          active: _rate != 1.0,
          tooltip: '倍速（点按切换，更多里可选）',
          onTap: _cycleRate,
        ),
        _barButton(
          c,
          icon: Icons.aspect_ratio_rounded,
          label: _aspectIndex == 0 ? '比例' : playerAspectNames[_aspectIndex],
          width: w,
          active: _aspectIndex != 0,
          tooltip: '画面比例（点按切换）',
          onTap: _cycleAspect,
        ),
        _barButton(
          c,
          icon: Icons.subtitles_rounded,
          label: '字幕',
          width: w,
          onTap: () => _openSheet(() => _showTrackMenu(audio: false)),
        ),
        _barButton(
          c,
          icon: Icons.audiotrack_rounded,
          label: '音轨',
          width: w,
          onTap: () => _openSheet(() => _showTrackMenu(subtitle: false)),
        ),
        _barButton(
          c,
          icon: Icons.lock_open_rounded,
          label: '锁定',
          width: w,
          tooltip: '锁定防误触',
          onTap: _toggleLock,
        ),
        _barButton(
          c,
          icon: _nightMode ? Icons.dark_mode_rounded : Icons.dark_mode_outlined,
          label: '夜间',
          width: w,
          active: _nightMode,
          tooltip: _nightMode ? '关闭夜间模式' : '夜间模式',
          onTap: _toggleNight,
        ),
        moreButton(w),
        _barButton(
          c,
          icon: Icons.fullscreen_exit_rounded,
          label: '退出全屏',
          width: w,
          onTap: () {
            _toggleFullscreen();
            _pokeControls();
          },
        ),
      ];
    }

    final bottomBar = PlayerBottomBar(
      progress: _buildProgressRow(context, c),
      buttonCount: playerBarLabels(
        fullscreen: _fullscreen,
        isLive: isLive,
      ).length,
      buttons: buttons,
      fullscreen: _fullscreen,
    );

    if (!_fullscreen) {
      // Portrait: bottom bar only — page top bar + detail below
      // already carry title/收藏/简介， no duplicated chrome.
      return Column(children: [const Spacer(), bottomBar]);
    }
    final subtitle = buildPlayerSubtitle(
      episodeName: episode.name,
      lineLabel: _lineLabel,
      width: _videoWidth,
      height: _videoHeight,
      isLive: isLive,
      group: entry.group,
    );
    // Top strip carries its own fading gradient; the bottom
    // strip (PlayerBottomBar) does the same at the other end —
    // no full-screen tint between them (v0.19).
    return Column(
      children: [
        Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.black.withValues(alpha: 0.5), Colors.transparent],
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(4, 2, 8, 12),
            child: Row(
              children: [
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: '退出全屏',
                  icon: const Icon(
                    Icons.arrow_back_rounded,
                    color: Colors.white,
                  ),
                  onPressed: _toggleFullscreen,
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        entry.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                          shadows: [
                            Shadow(color: Colors.black54, blurRadius: 6),
                          ],
                        ),
                      ),
                      if (subtitle.isNotEmpty)
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.78),
                            fontSize: 11,
                            shadows: const [
                              Shadow(color: Colors.black54, blurRadius: 6),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
                if (isLive)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: MochiColors.coral,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: const Text(
                      'LIVE',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                if (skin == PlayerSkin.spring)
                  const Padding(
                    padding: EdgeInsets.only(left: 2),
                    child: Icon(
                      Icons.eco_rounded,
                      color: Color(0xFFB9E7A8),
                      size: 18,
                    ),
                  ),
              ],
            ),
          ),
        ),
        const Spacer(),
        bottomBar,
      ],
    );
  }

  void _goChannel(MediaEntry next) {
    if (next.id == entry.id) return;
    _clearPendingSkip();
    // Silence now; the new page's PlaybackManager.acquire also
    // stops+disposes this player before opening the channel.
    // ignore: unawaited_futures
    PlaybackManager.silence(_player);
    // Fullscreen channel switch stays fullscreen; our dispose must
    // not reset the orientation the successor page sets.
    _keepOrientationOnDispose = _fullscreen;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (_) => PlayerPage(
          entry: next,
          startFullscreen: _fullscreen,
          startNightMode: _nightMode,
        ),
      ),
    );
  }

  void _switchChannel(AppState state, int delta) {
    final channels = state.orderedEntries.where((e) => e.isLive).toList();
    final idx = channels.indexWhere((e) => e.id == entry.id);
    if (idx < 0 || channels.length < 2) {
      _showHint('没有其他直播频道');
      return;
    }
    _goChannel(channels[(idx + delta) % channels.length]);
  }

  /// 选台: every live channel, current one highlighted, with the
  /// programme on air now when EPG data is available.
  Future<void> _showChannelSheet() async {
    final channels = _appState.orderedEntries.where((e) => e.isLive).toList();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(sheetContext).size.height * 0.75,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 18, 20, 8),
                child: Text(
                  '选台',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900),
                ),
              ),
              if (channels.isEmpty)
                const ListTile(title: Text('没有直播频道'))
              else
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: channels.length,
                    itemBuilder: (_, i) {
                      final ch = channels[i];
                      final now = _appState.currentProgram(ch);
                      final selected = ch.id == entry.id;
                      return ListTile(
                        dense: true,
                        leading: Icon(
                          selected
                              ? Icons.play_circle_filled_rounded
                              : Icons.live_tv_rounded,
                          color: selected ? MochiColors.coral : null,
                        ),
                        title: Text(
                          ch.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight: selected
                                ? FontWeight.w900
                                : FontWeight.w600,
                          ),
                        ),
                        subtitle: now == null
                            ? null
                            : Text(
                                now.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                        onTap: () {
                          Navigator.of(sheetContext).pop();
                          _goChannel(ch);
                        },
                      );
                    },
                  ),
                ),
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
    );
  }

  /// 音量: slider + mute toggle, applied to mpv immediately.
  Future<void> _showVolumeSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheet) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        '音量',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ),
                    Text(
                      '${_volume.round()}%',
                      style: const TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    IconButton(
                      tooltip: _volume <= 0 ? '取消静音' : '静音',
                      icon: Icon(
                        _volume <= 0
                            ? Icons.volume_off_rounded
                            : Icons.volume_up_rounded,
                      ),
                      onPressed: () {
                        _setVolume(_volume <= 0 ? _volumeBeforeMute : 0);
                        setSheet(() {});
                      },
                    ),
                    Expanded(
                      child: Slider(
                        value: _volume,
                        min: 0,
                        max: 100,
                        divisions: 20,
                        label: '${_volume.round()}%',
                        onChanged: (v) {
                          _setVolume(v);
                          setSheet(() {});
                        },
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    // 更多 panel volume label reflects the new level.
    _panelVersionN.value++;
    if (mounted) setState(() {});
  }

  /// Line tab (in [lines]) that the playing episode belongs to.
  int _currentLineTab(List<EpisodeLine> lines) => episodeLineIndexFor(
    lines,
    episodeIndex: _episodeIndex,
    alternateIndex: _lineIndex,
  );

  /// Item on tab [tab] matching the playing episode number, so
  /// switching line tabs keeps the current episode highlighted.
  EpisodeLineItem? _matchedIn(List<EpisodeLine> lines, int tab) {
    final currentTab = _currentLineTab(lines);
    final position = positionInLine(lines[currentTab], _episodeIndex);
    return matchedItemInLine(
      lines[tab],
      current: episode,
      currentPosition: position < 0 ? _episodeIndex : position,
    );
  }

  /// Play [item] from [line]. Flag/repeat lines are distinct list
  /// entries, so the existing episode switch applies; alternates
  /// lines additionally pin the per-episode line index (switching
  /// episode alone would reset it to the main line).
  void _playFromLine(EpisodeLine line, EpisodeLineItem item) {
    // 网盘线路 episodes open through _openCurrent's pan resolution.
    final alternate = line.alternateIndex;
    if (alternate == null) {
      if (item.index != _episodeIndex) _switchEpisodeTo(item.index);
      return;
    }
    if (item.index == _episodeIndex) {
      if (alternate != _lineIndex) _switchLine(alternate);
      return;
    }
    _clearPendingSkip();
    _resetRecoverySession();
    setState(() => _episodeIndex = item.index);
    _qualityOverride = null;
    _activeParse = null;
    _parseOverride = null;
    _parseOverrideKey = null;
    _lineIndex = alternate;
    _errorText = null;
    _errorDetailText = null;
    _showHint(item.episode.name);
    _openCurrent(fromStart: true, keepLine: true);
    _pokeControls();
  }

  /// Shared 选集 body for the detail area and the player sheet,
  /// FongMi layout (v0.20): optional `选集 N` heading, line tabs
  /// as a horizontally scrolling underline row (selected tab gets
  /// the accent underline; 网盘 lines carry a small badge), range
  /// tabs (`1-50` / `51-100`) when the line exceeds 50 episodes,
  /// then the episode grid — 4 columns of large buttons (more on
  /// wide sheets), current episode highlighted. Long-press
  /// reports the shown line for batch download; download corner
  /// badges ride on the grid buttons as before.
  Widget _buildEpisodeLinePicker({
    required List<EpisodeLine> lines,
    required int lineTab,
    required int rangeStart,
    required void Function(int lineTab, int rangeStart) onTabsChanged,
    required void Function(EpisodeLine line, EpisodeLineItem item) onPlay,
    required void Function(EpisodeLine line) onLongPress,

    /// e.g. `选集` in the detail area; the shown line's episode
    /// count is appended (`选集 20`). Null in the sheet, which has
    /// its own title.
    String? heading,
  }) {
    final tab = lineTab.clamp(0, lines.length - 1);
    final line = lines[tab];
    final matched = _matchedIn(lines, tab);
    final ranges = episodeRanges(line.count);
    final start = ranges.any((r) => r.start == rangeStart)
        ? rangeStart
        : rangeStartForPosition(matched?.position ?? 0);
    final scheme = Theme.of(context).colorScheme;
    final muted = scheme.onSurface.withValues(alpha: 0.62);

    Widget panBadge() => Container(
      margin: const EdgeInsets.only(left: 5),
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: MochiColors.blue.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(6),
      ),
      child: const Text(
        '网盘',
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w800,
          color: MochiColors.blue,
        ),
      ),
    );

    Widget lineTabWidget(int i) {
      final selected = i == tab;
      return Padding(
        padding: const EdgeInsets.only(right: 22),
        child: InkWell(
          onTap: () {
            if (i == tab) return;
            // Keep the current episode number on the new line:
            // land on its range tab.
            final target = _matchedIn(lines, i);
            onTabsChanged(i, rangeStartForPosition(target?.position ?? 0));
          },
          child: IntrinsicWidth(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 4, bottom: 5),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        lines[i].name,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: selected
                              ? FontWeight.w900
                              : FontWeight.w600,
                          color: selected ? scheme.onSurface : muted,
                        ),
                      ),
                      if (lineLooksPan(lines[i])) panBadge(),
                    ],
                  ),
                ),
                Container(
                  height: 2.5,
                  decoration: BoxDecoration(
                    color: selected ? MochiColors.coral : Colors.transparent,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    Widget rangeChip(EpisodeRange range) => Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        label: Text(range.label),
        selected: range.start == start,
        selectedColor: MochiColors.coral,
        labelStyle: TextStyle(
          color: range.start == start ? Colors.white : null,
          fontWeight: FontWeight.w700,
        ),
        onSelected: (_) => onTabsChanged(tab, range.start),
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (heading != null || lines.length > 1) ...[
          PlayerEpisodePickerHeading(
            heading: heading,
            count: line.count,
            muted: muted,
            tabs: lines.length > 1
                ? SingleChildScrollView(
                    // Detail only: swipe exclusion bounds (the sheet
                    // picker must not duplicate the GlobalKey).
                    key: heading != null ? _lineTabsKey : null,
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (var i = 0; i < lines.length; i++) lineTabWidget(i),
                      ],
                    ),
                  )
                : null,
            panLineName: lines.length <= 1 && lineLooksPan(line)
                ? line.name
                : null,
          ),
          const SizedBox(height: 14),
        ],
        if (line.count > episodeRangeSize) ...[
          SingleChildScrollView(
            key: heading != null ? _rangeTabsKey : null,
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [for (final range in ranges) rangeChip(range)],
            ),
          ),
          const SizedBox(height: 12),
        ],
        // Badges track download tasks live （已下载/下载中% corner
        // pill per episode on this line).
        ListenableBuilder(
          listenable: DownloadService.instance,
          builder: (context, _) => LayoutBuilder(
            builder: (context, constraints) {
              // 4 columns like the reference; wider sheets (landscape
              // 选集） get more instead of oversized buttons.
              final columns = constraints.maxWidth >= 640
                  ? 6
                  : constraints.maxWidth >= 480
                  ? 5
                  : 4;
              const spacing = 10.0;
              final itemWidth =
                  (constraints.maxWidth - spacing * (columns - 1)) / columns;
              return Wrap(
                spacing: spacing,
                runSpacing: 12,
                children: [
                  for (final item in line.items)
                    if (item.position >= start &&
                        item.position < start + episodeRangeSize)
                      Builder(
                        builder: (context) {
                          final task = downloadTaskForEpisode(
                            entry,
                            item.episode,
                            item.index,
                          );
                          final selected = item.index == matched?.index;
                          return SizedBox(
                            width: itemWidth,
                            child: Stack(
                              clipBehavior: Clip.none,
                              children: [
                                Material(
                                  color: selected
                                      ? MochiColors.coral.withValues(
                                          alpha: 0.18,
                                        )
                                      : scheme.onSurface.withValues(
                                          alpha: 0.06,
                                        ),
                                  borderRadius: BorderRadius.circular(12),
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(12),
                                    onTap: () => onPlay(line, item),
                                    onLongPress: () => onLongPress(line),
                                    child: SizedBox(
                                      height: 52,
                                      child: Center(
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                          ),
                                          child: Text(
                                            item.episode.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            textAlign: TextAlign.center,
                                            style: TextStyle(
                                              fontSize: 14.5,
                                              fontWeight: selected
                                                  ? FontWeight.w900
                                                  : FontWeight.w600,
                                              color: selected
                                                  ? MochiColors.coral
                                                  : scheme.onSurface,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                if (task != null)
                                  Positioned(
                                    top: -7,
                                    right: -6,
                                    child: IgnorePointer(
                                      child: downloadStatusBadge(task),
                                    ),
                                  ),
                              ],
                            ),
                          );
                        },
                      ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Future<void> _showEpisodeSheet() async {
    final lines = groupEpisodeLines(entry.playableEpisodes);
    var lineTab = _currentLineTab(lines);
    var rangeStart = rangeStartForPosition(
      _matchedIn(lines, lineTab)?.position ?? 0,
    );
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheet) => SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(sheetContext).size.height * 0.75,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    lines.length > 1
                        ? '选集（${lines.length} 条线路）'
                        : '选集（共 ${lines.first.count} 集）',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '长按集数可批量下载当前线路',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(sheetContext).colorScheme.onSurface
                          .withValues(alpha: 0.7),
                    ),
                  ),
                  const SizedBox(height: 12),
                  _buildEpisodeLinePicker(
                    lines: lines,
                    lineTab: lineTab,
                    rangeStart: rangeStart,
                    onTabsChanged: (tab, start) => setSheet(() {
                      lineTab = tab;
                      rangeStart = start;
                    }),
                    onPlay: (line, item) {
                      Navigator.of(sheetContext).pop();
                      _playFromLine(line, item);
                    },
                    onLongPress: (line) {
                      Navigator.of(sheetContext).pop();
                      showEpisodeDownloadSheet(
                        context,
                        entry,
                        _appState,
                        initialLineIndex: lines.indexOf(line),
                        initialEpisodeIndex: _episodeIndex,
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 画质 / 线路: backup lines for this episode/channel plus the
  /// clarity tiers. Changing quality reopens the current line at
  /// the current position so the new cap actually takes effect
  /// (mpv reads hls-bitrate when the stream loads).
  Future<void> _showLineSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheet) {
          final settings = _appState.settings;
          Widget section(String t) => Padding(
            padding: const EdgeInsets.only(top: 14, bottom: 8),
            child: Text(
              t,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w900),
            ),
          );
          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    '画质 / 线路',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900),
                  ),
                  section('播放线路（失败自动切换）'),
                  if (_lines.length <= 1)
                    const Text('只有一条线路', style: TextStyle(fontSize: 12.5)),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (var i = 0; i < _lines.length; i++)
                        ChoiceChip(
                          label: Text(i == 0 ? '主线路' : '备用线路 $i'),
                          selected: i == _lineIndex,
                          selectedColor: MochiColors.coral,
                          labelStyle: TextStyle(
                            color: i == _lineIndex ? Colors.white : null,
                            fontWeight: FontWeight.w700,
                          ),
                          onSelected: (_) {
                            Navigator.of(sheetContext).pop();
                            if (i != _lineIndex) _switchLine(i);
                          },
                        ),
                    ],
                  ),
                  section('清晰度'),
                  Text(
                    _videoHeight != null && _videoHeight! > 0
                        ? '当前实际：${qualityLabelForHeight(_videoHeight)}'
                              '（${_videoWidth ?? '?'}×$_videoHeight）'
                              ' · ${_networkKind.label}'
                              '${_qualityOverride != null ? ' · 本集临时 ${_qualityOverride!.label}' : ''}'
                        : '当前实际分辨率未知（尚未出画）· ${_networkKind.label}',
                    style: const TextStyle(fontSize: 12.5),
                  ),
                  const SizedBox(height: 8),
                  if (_proxyPlayback != null &&
                      _proxyPlayback!.variants.length > 1) ...[
                    const Text(
                      '可用档位（点选本集临时切换）',
                      style: TextStyle(fontSize: 12),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final v in _proxyPlayback!.variants)
                          ChoiceChip(
                            label: Text(v.label),
                            selected:
                                _proxyPlayback!.selectedVariant?.uri == v.uri ||
                                (_qualityOverride?.maxHeight != null &&
                                    _qualityOverride!.maxHeight == v.height),
                            selectedColor: MochiColors.coral,
                            labelStyle: TextStyle(
                              color:
                                  _proxyPlayback!.selectedVariant?.uri == v.uri
                                  ? Colors.white
                                  : null,
                              fontWeight: FontWeight.w700,
                            ),
                            onSelected: (_) {
                              // Cap at this tier's height (nearest
                              // named quality at/above it keeps the
                              // tier reachable; exact height tiers
                              // map 1:1 for 360/480/720/1080/4K).
                              _qualityOverride = PlaybackQuality.values
                                  .where(
                                    (q) =>
                                        q.maxHeight != null &&
                                        (v.height == null ||
                                            q.maxHeight! >= v.height!),
                                  )
                                  .firstOrNull;
                              Navigator.of(sheetContext).pop();
                              _showHint('本集切换为 ${v.label}，正在重开当前线路…');
                              _openCurrent(resume: true, keepLine: true);
                              _pokeControls();
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                  ] else
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Text(
                        _videoHeight != null && _videoHeight! > 0
                            ? '该源为单一码率，无法降低清晰度，'
                                  '当前实际 ${qualityLabelForHeight(_videoHeight)}。'
                            : '该源未提供多档位信息，无法切换清晰度。',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ChoiceChip(
                        label: Text(
                          '跟随设定（${settings.playbackQuality.label}'
                          '${settings.mobileDataSaver && _networkKind.isMetered ? ' · 移动省流 ${settings.mobileQualityCap.label}' : ''}）',
                        ),
                        selected: _qualityOverride == null,
                        selectedColor: MochiColors.coral,
                        labelStyle: TextStyle(
                          color: _qualityOverride == null ? Colors.white : null,
                          fontWeight: FontWeight.w700,
                        ),
                        onSelected: (_) {
                          if (_qualityOverride == null) return;
                          _qualityOverride = null;
                          Navigator.of(sheetContext).pop();
                          _showHint('已恢复跟随清晰度设定，正在重开…');
                          _openCurrent(resume: true, keepLine: true);
                          _pokeControls();
                        },
                      ),
                      for (final q in PlaybackQuality.values)
                        ChoiceChip(
                          label: Text(q.label),
                          selected: _qualityOverride == q,
                          selectedColor: MochiColors.coral,
                          labelStyle: TextStyle(
                            color: _qualityOverride == q ? Colors.white : null,
                            fontWeight: FontWeight.w700,
                          ),
                          onSelected: (_) {
                            if (_qualityOverride == q) return;
                            _qualityOverride = q;
                            Navigator.of(sheetContext).pop();
                            _showHint('本集临时切换为${q.label}，正在重开…');
                            _openCurrent(resume: true, keepLine: true);
                            _pokeControls();
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    '清晰度只对多码率 HLS 流有效（直播同样适用），'
                    '切换会从当前进度重开当前线路；全局设定在 设置 → 播放。',
                    style: TextStyle(fontSize: 11.5),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// 更多 panel — the single home for everything not on the
  /// bottom bar, so no function is stacked twice on screen:
  ///
  /// * Portrait bottom bar is minimal, so 常用 here carries
  ///   上一集/下一集 (live: 上一台/下一台), 画质/线路, 锁定, 夜间.
  /// * Fullscreen bottom bar already has those, so they are NOT
  ///   repeated here; 倍速/比例/片头尾 appear only as the detailed
  ///   version (chips / record-confirm / ±5s 微调 / 清除) of the
  ///   bottom-bar cycle/mark buttons.
  /// * Only here: 音量, 刷新, 解码, 缓冲, 音频/字幕延迟与字号,
  ///   定时关闭, 后台播放, 投屏, 画中画, 本地代理, 播放信息.
  ///   HLS 码率 lives only in the 画质/线路 sheet; 选集/选台 only
  ///   on the bottom bar (and the portrait detail list).
  /// Every control applies immediately and persists via AppSettings.
  Future<void> _showDebugPanel() async {
    final state = _appState;
    String info = '读取中…';
    Timer? infoTimer;
    Future<void> refreshInfo(
      BuildContext sheetContext,
      StateSetter setSheet,
    ) async {
      final platform = _player.platform;
      if (platform is! NativePlayer) return;
      Future<String> g(String k) async {
        try {
          return await platform.getProperty(k);
        } catch (_) {
          return '-';
        }
      }

      final w = await g('video-params/w');
      final h = await g('video-params/h');
      final fps = await g('container-fps');
      final vcodec = await g('video-codec');
      final acodec = await g('audio-codec');
      final vbr = await g('video-bitrate');
      final cache = await g('demuxer-cache-duration');
      final speed = await g('cache-speed');
      double kb(String v) => (double.tryParse(v) ?? 0) / 1000;
      final ps = _proxyPlayback?.stats();
      info =
          '分辨率 $w×$h · ${double.tryParse(fps)?.toStringAsFixed(1) ?? fps}fps\n'
          '视频 $vcodec ${kb(vbr).round()}kbps · 音频 $acodec\n'
          '已缓冲 ${double.tryParse(cache)?.toStringAsFixed(1) ?? cache}s · '
          '网速 ${kb(speed).round()}KB/s · 线路 ${_lineIndex + 1}/${_lines.length}'
          '${ps == null ? '\n本地代理：未启用/直连' : '\n本地代理：预取命中 ${(ps.hitRate * 100).round()}%（${ps.hits}/${ps.hits + ps.misses}）· '
                    '缓存 ${ps.cachedSegments} 分片 ${(ps.cachedBytes / 1048576).toStringAsFixed(1)}MB · '
                    '实测下载 ${(ps.speedBps / 1024).round()}KB/s · '
                    '首分片 ${ps.firstSegmentMs < 0 ? '-' : '${ps.firstSegmentMs}ms'}'}'
          '\n最近重连原因：${_lastReconnectReason ?? '无'}';
      if (sheetContext.mounted) setSheet(() {});
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheet) {
          infoTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
            if (sheetContext.mounted) refreshInfo(sheetContext, setSheet);
          });
          // Rebuild when state changes outside the sheet (pending
          // skip marks expiring, play/pause, lock/night, volume).
          return ValueListenableBuilder<int>(
            valueListenable: _panelVersionN,
            builder: (_, _, _) {
              final st = state.settings;
              void save(AppSettings next) {
                state.updateSettings(next);
                setSheet(() {});
              }

              Widget section(String t) => Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 6),
                child: Text(
                  t,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              );
              Widget chips(List<(String, bool, VoidCallback)> items) => Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final (label, sel, tap) in items)
                      ChoiceChip(
                        label: Text(label),
                        selected: sel,
                        selectedColor: MochiColors.coral,
                        labelStyle: TextStyle(
                          color: sel ? Colors.white : null,
                          fontWeight: FontWeight.w700,
                        ),
                        onSelected: (_) => tap(),
                      ),
                  ],
                ),
              );
              Widget stepper(
                String label,
                String value,
                VoidCallback dec,
                VoidCallback inc,
              ) => ListTile(
                dense: true,
                title: Text(label),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.remove_circle_outline),
                      onPressed: dec,
                    ),
                    SizedBox(
                      width: 64,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(value, textAlign: TextAlign.center),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.add_circle_outline),
                      onPressed: inc,
                    ),
                  ],
                ),
              );

              // 片头/片尾 detailed row: current value, two-tap
              // record/confirm (same flow as the fullscreen
              // bottom bar), ±5s 微调 and 清除.
              Widget skipRow({required bool intro}) {
                // This show's mark (v0.21); inherited legacy
                // global is labelled 默认 so it is clear the
                // value is not yet bound to this show.
                final mark = st.effectiveSkipMark(
                  siteKey: entry.siteKey,
                  title: entry.title,
                );
                final ownMark = st.hasOwnSkipMark(
                  siteKey: entry.siteKey,
                  title: entry.title,
                );
                final saved = intro ? mark.introSeconds : mark.outroSeconds;
                final pending = intro
                    ? _pendingIntroSeconds
                    : _pendingOutroSeconds;
                final name = intro ? '片头' : '片尾';
                void applyDelta(int delta) {
                  // Exception-isolated + seek-coalesced (v0.23):
                  // rapid ±5s taps save each value but only the
                  // final one seeks, once.
                  try {
                    if (intro) {
                      _saveSkip(
                        intro: saved + delta,
                        debounceSeek: true,
                        breadcrumb: false,
                      );
                    } else {
                      // Tuning inside the outro window must not
                      // jump episodes while the panel is open.
                      final next = clampSkipSeconds(saved + delta);
                      final within =
                          next > 0 &&
                          _duration > Duration.zero &&
                          (_duration - _position) <= Duration(seconds: next);
                      _saveSkip(
                        outro: next,
                        applyOutroNow: !within,
                        breadcrumb: false,
                      );
                      if (within) _skipOutroDone = true;
                    }
                  } catch (e, st) {
                    unawaited(ErrorLog.record('skipMark', e, st));
                    _showHint('保存失败，已记录日志', duration: _skipHintDuration);
                  }
                }

                return Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          // Same flag-on-timeline mark as the
                          // fullscreen bottom bar.
                          Container(
                            width: 38,
                            height: 38,
                            decoration: BoxDecoration(
                              color:
                                  (pending != null || saved > 0
                                          ? MochiColors.coral
                                          : Theme.of(sheetContext)
                                                .colorScheme
                                                .onSurface)
                                      .withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(11),
                            ),
                            child: Center(
                              child: SkipMarkIcon(
                                intro: intro,
                                size: 22,
                                color: pending != null || saved > 0
                                    ? MochiColors.coral
                                    : Theme.of(sheetContext)
                                          .colorScheme
                                          .onSurface
                                          .withValues(alpha: 0.75),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  intro ? '片头（跳过开头）' : '片尾（自动下一集）',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                Text(
                                  pending != null
                                      ? '已记录 ${pending}s，再点「确认保存」保存到本剧'
                                      : saved > 0
                                      ? ownMark
                                            ? '本剧 ${saved}s，下一集自动跳过'
                                            : '默认 ${saved}s（全局设置），下一集自动跳过；记录后改为本剧专属'
                                      : ownMark
                                      ? '本剧未设置（已清除，不用默认）'
                                      : '未设置',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: pending != null
                                        ? MochiColors.coral
                                        : Theme.of(sheetContext)
                                              .colorScheme
                                              .onSurface
                                              .withValues(alpha: 0.65),
                                    fontWeight: pending != null
                                        ? FontWeight.w800
                                        : FontWeight.normal,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          FilledButton.tonalIcon(
                            onPressed: intro ? _tapSkipIntro : _tapSkipOutro,
                            icon: Icon(
                              pending != null
                                  ? Icons.check_rounded
                                  : Icons.flag_rounded,
                              size: 17,
                            ),
                            label: Text(
                              pending != null ? '确认保存 ${pending}s' : '记录当前点',
                            ),
                          ),
                        ],
                      ),
                      Row(
                        children: [
                          const Text('微调', style: TextStyle(fontSize: 12.5)),
                          IconButton(
                            tooltip: '减少 5 秒',
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.remove_circle_outline),
                            onPressed: () => applyDelta(-5),
                          ),
                          SizedBox(
                            width: 52,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                saved > 0 ? '${saved}s' : '未设置',
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: '增加 5 秒',
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.add_circle_outline),
                            onPressed: () => applyDelta(5),
                          ),
                          // Flexible (v0.25): the fixed sum of this
                          // row （微调 + 2×compact IconButton + 52dp
                          // value + this button) overflowed narrow
                          // sheets / large text scalers.
                          Flexible(
                            child: TextButton(
                              onPressed: saved > 0 || pending != null
                                  ? () => _clearSkip(intro: intro)
                                  : null,
                              child: Text(
                                '清除$name',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                );
              }

              final isLive = entry.isLive;
              return SafeArea(
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.of(sheetContext).size.height * 0.82,
                  ),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.only(bottom: 20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Padding(
                          padding: EdgeInsets.fromLTRB(20, 18, 20, 0),
                          child: Text(
                            '更多',
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                        ),
                        section('常用'),
                        chips([
                          (
                            _playing ? '暂停' : '播放',
                            _playing,
                            () => _player.playOrPause(),
                          ),
                          if (!_fullscreen) ...[
                            (
                              isLive ? '上一台' : '上一集',
                              false,
                              () {
                                Navigator.of(sheetContext).pop();
                                if (isLive) {
                                  _switchChannel(state, -1);
                                } else {
                                  _stepEpisode(-1);
                                }
                              },
                            ),
                            (
                              isLive ? '下一台' : '下一集',
                              false,
                              () {
                                Navigator.of(sheetContext).pop();
                                if (isLive) {
                                  _switchChannel(state, 1);
                                } else {
                                  _stepEpisode(1);
                                }
                              },
                            ),
                            ('画质/线路 (${_lines.length})', false, _showLineSheet),
                          ],
                          (
                            '音量 ${_volume.round()}%',
                            _volume <= 0,
                            _showVolumeSheet,
                          ),
                          (
                            '刷新',
                            false,
                            () {
                              Navigator.of(sheetContext).pop();
                              _refresh();
                            },
                          ),
                          if (!_fullscreen) ...[
                            (
                              '锁定',
                              _locked,
                              () {
                                Navigator.of(sheetContext).pop();
                                _toggleLock();
                              },
                            ),
                            ('夜间', _nightMode, _toggleNight),
                          ],
                        ]),
                        // 解析接口 (user-configured parses): resolve
                        // the current episode through an interface
                        // instead of playing its address directly.
                        if (state.parseInterfaces.isNotEmpty) ...[
                          section('解析接口'),
                          chips([
                            (
                              '直连',
                              _effectiveParse == null,
                              () {
                                Navigator.of(sheetContext).pop();
                                _applyParse(null);
                              },
                            ),
                            for (final parse in state.parseInterfaces)
                              (
                                parse.name,
                                _effectiveParse != null &&
                                    _activeParse?.name == parse.name &&
                                    _activeParse?.url == parse.url,
                                () {
                                  Navigator.of(sheetContext).pop();
                                  _applyParse(parse);
                                },
                              ),
                          ]),
                          const Padding(
                            padding: EdgeInsets.fromLTRB(20, 6, 20, 0),
                            child: Text(
                              '直连打不开时可换解析接口；切集/换线路自动回到直连。',
                              style: TextStyle(fontSize: 11.5),
                            ),
                          ),
                        ],
                        section('去片头片尾'),
                        if (isLive)
                          const Padding(
                            padding: EdgeInsets.symmetric(horizontal: 20),
                            child: Text(
                              '直播不支持去片头片尾',
                              style: TextStyle(fontSize: 12.5),
                            ),
                          )
                        else ...[
                          const Padding(
                            padding: EdgeInsets.symmetric(horizontal: 20),
                            child: Text(
                              '播放到片头结束 / 片尾开始处点「记录当前点」，再点一次「确认保存」；'
                              '按本剧保存：同剧各集共用、换线路仍生效，不影响其它剧。'
                              '也可以先暂停再记录。',
                              style: TextStyle(fontSize: 12, height: 1.45),
                            ),
                          ),
                          skipRow(intro: true),
                          skipRow(intro: false),
                        ],
                        section('倍速'),
                        chips([
                          for (final r in playbackRates)
                            (
                              '${r}x',
                              _rate == r,
                              () {
                                setState(() => _rate = r);
                                _saveRate(r);
                                _player.setRate(r);
                                setSheet(() {});
                              },
                            ),
                        ]),
                        section('画面比例'),
                        chips([
                          for (var i = 0; i < playerAspectNames.length; i++)
                            (
                              playerAspectNames[i],
                              _aspectIndex == i,
                              () {
                                setState(() => _aspectIndex = i);
                                save(st.copyWith(playerAspect: i));
                              },
                            ),
                        ]),
                        section('音频 / 字幕'),
                        if (!_fullscreen)
                          chips([
                            (
                              '音轨切换',
                              false,
                              () => _showTrackMenu(subtitle: false),
                            ),
                            (
                              '字幕轨/开关',
                              false,
                              () => _showTrackMenu(audio: false),
                            ),
                          ]),
                        stepper(
                          '音频延迟',
                          '${st.audioDelayMs}ms',
                          () {
                            final v = st.audioDelayMs - 100;
                            save(st.copyWith(audioDelayMs: v));
                            _applyMpvSettings();
                          },
                          () {
                            final v = st.audioDelayMs + 100;
                            save(st.copyWith(audioDelayMs: v));
                            _applyMpvSettings();
                          },
                        ),
                        stepper(
                          '字幕延迟',
                          '${st.subtitleOffsetMs}ms',
                          () {
                            save(
                              st.copyWith(
                                subtitleOffsetMs: st.subtitleOffsetMs - 100,
                              ),
                            );
                            _applyMpvSettings();
                          },
                          () {
                            save(
                              st.copyWith(
                                subtitleOffsetMs: st.subtitleOffsetMs + 100,
                              ),
                            );
                            _applyMpvSettings();
                          },
                        ),
                        stepper(
                          '字幕字号',
                          '${st.subtitleSize.round()}',
                          () {
                            save(
                              st.copyWith(
                                subtitleSize: (st.subtitleSize - 1).clamp(
                                  10,
                                  32,
                                ),
                              ),
                            );
                            _applyMpvSettings();
                          },
                          () {
                            save(
                              st.copyWith(
                                subtitleSize: (st.subtitleSize + 1).clamp(
                                  10,
                                  32,
                                ),
                              ),
                            );
                            _applyMpvSettings();
                          },
                        ),
                        section('解码模式（切换后重开流）'),
                        chips([
                          (
                            '自动(硬解)',
                            st.hwdec == 'auto-safe',
                            () {
                              save(st.copyWith(hwdec: 'auto-safe'));
                              _openCurrent(resume: true, keepLine: true);
                            },
                          ),
                          (
                            '软解',
                            st.hwdec == 'no',
                            () {
                              save(st.copyWith(hwdec: 'no'));
                              _openCurrent(
                                resume: true,
                                keepLine: true,
                                softwareDecode: true,
                              );
                            },
                          ),
                        ]),
                        section('缓冲档位'),
                        chips([
                          for (var i = 0; i < 3; i++)
                            (
                              const ['小(低延迟)', '中', '大(抗卡顿)'][i],
                              st.bufferTier == i,
                              () {
                                save(st.copyWith(bufferTier: i));
                                _applyMpvSettings();
                              },
                            ),
                        ]),
                        section('定时 / 后台'),
                        chips([
                          for (final m in [0, 15, 30, 45, 60, 90])
                            (
                              m == 0 ? '关闭' : '$m 分钟',
                              st.sleepTimerMinutes == m,
                              () {
                                save(st.copyWith(sleepTimerMinutes: m));
                                _armSleepTimer();
                                _showHint(m == 0 ? '定时关闭已取消' : '$m 分钟后暂停播放');
                              },
                            ),
                        ]),
                        SwitchListTile(
                          dense: true,
                          title: const Text('后台播放'),
                          subtitle: const Text('切到后台或锁屏时继续播放声音'),
                          value: st.backgroundPlay,
                          onChanged: (v) =>
                              save(st.copyWith(backgroundPlay: v)),
                        ),
                        section('投屏 / 画中画'),
                        chips([
                          ('投屏', false, _castDlna),
                          ('画中画', false, _enterPip),
                          if (!entry.isLive)
                            (
                              '下载本集',
                              false,
                              () => downloadEpisodeWithFeedback(
                                context,
                                entry,
                                episode,
                                _appState,
                                episodeIndex: _episodeIndex,
                              ),
                            ),
                          if (!entry.isLive)
                            (
                              '批量下载',
                              false,
                              () {
                                final lines = groupEpisodeLines(
                                  entry.playableEpisodes,
                                );
                                showEpisodeDownloadSheet(
                                  context,
                                  entry,
                                  _appState,
                                  initialLineIndex: _currentLineTab(lines),
                                  initialEpisodeIndex: _episodeIndex,
                                );
                              },
                            ),
                        ]),
                        section('网络加速'),
                        SwitchListTile(
                          dense: true,
                          title: const Text('本地代理加速（分片预取）'),
                          subtitle: const Text('并发预取后续分片，mpv 从本地取流；失败自动回退直连'),
                          value: st.localProxy,
                          onChanged: (v) {
                            save(st.copyWith(localProxy: v));
                            _openCurrent(resume: true, keepLine: true);
                          },
                        ),
                        section('播放信息'),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 20),
                          child: Text(
                            info,
                            style: const TextStyle(height: 1.6, fontSize: 13),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          );
        },
      ),
    );
    infoTimer?.cancel();
  }

  /// Detail download section (above 选集）: download the playing
  /// episode (on its playing line), batch-download the line tab
  /// currently shown in 选集， pick download clarity (saved to the
  /// existing download-quality setting), and see downloaded state.
  /// Live status comes from [DownloadService] tasks.
  Widget _buildDownloadSection(
    AppState state,
    List<EpisodeLine> lines,
    int detailTab,
  ) {
    final playingLine = lines[_currentLineTab(lines)];
    final currentItem = playingLine.items
        .where((item) => item.index == _episodeIndex)
        .firstOrNull;
    final currentEpisode = currentItem?.episode ?? episode;
    final shownLine = lines[detailTab];
    return ListenableBuilder(
      listenable: DownloadService.instance,
      builder: (context, _) {
        final task = downloadTaskForEpisode(
          entry,
          currentEpisode,
          _episodeIndex,
        );
        var downloaded = 0;
        for (final item in shownLine.items) {
          final t = downloadTaskForEpisode(entry, item.episode, item.index);
          if (t != null && t.isFinished) downloaded++;
        }
        final statusText = switch (task?.status) {
          null => '本集未下载',
          DownloadStatus.completed => '本集已下载',
          DownloadStatus.downloading =>
            task!.progress == null
                ? '本集下载中'
                : '本集下载中 ${(task.progress! * 100).round()}%',
          DownloadStatus.resolving => '本集解析中',
          DownloadStatus.queued => '本集等待下载',
          DownloadStatus.paused => '本集下载已暂停',
          DownloadStatus.failed => '本集下载失败',
        };
        final (downloadLabel, downloadAction) = switch (task?.status) {
          DownloadStatus.completed => ('本集已下载', null),
          DownloadStatus.downloading ||
          DownloadStatus.resolving ||
          DownloadStatus.queued => ('本集下载中', null),
          DownloadStatus.paused => (
            '继续下载本集',
            () => DownloadService.instance.resume(task!.id),
          ),
          DownloadStatus.failed => (
            '重试下载本集',
            () => DownloadService.instance.retry(task!.id),
          ),
          null => (
            '下载本集',
            () => downloadEpisodeWithFeedback(
              context,
              entry,
              currentEpisode,
              state,
              episodeIndex: _episodeIndex,
              quality: state.settings.downloadQuality,
            ),
          ),
        };
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Text(
                  '下载',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '${currentEpisode.name} · $statusText · '
                    '${shownLine.name}已下载 $downloaded/${shownLine.count}集',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: Theme.of(context).colorScheme.onSurface
                          .withValues(alpha: 0.75),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  icon: Icon(
                    task != null && task.isFinished
                        ? Icons.download_done_rounded
                        : Icons.download_rounded,
                  ),
                  label: Text(downloadLabel),
                  onPressed: downloadAction,
                ),
                if (entry.playableEpisodes.length > 1)
                  OutlinedButton.icon(
                    icon: const Icon(Icons.list_alt_rounded),
                    label: const Text('批量下载'),
                    onPressed: () => showEpisodeDownloadSheet(
                      context,
                      entry,
                      state,
                      initialLineIndex: detailTab,
                      initialEpisodeIndex: _episodeIndex,
                    ),
                  ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.hd_rounded),
                  label: Text('清晰度：${state.settings.downloadQuality.label}'),
                  onPressed: () async {
                    final quality = await showDownloadQualityDialog(
                      context,
                      state,
                    );
                    if (quality != null &&
                        quality != state.settings.downloadQuality) {
                      await state.updateSettings(
                        state.settings.copyWith(downloadQuality: quality),
                      );
                    }
                  },
                ),
              ],
            ),
          ],
        );
      },
    );
  }

  bool _pointInKey(GlobalKey key, Offset global) {
    final box = key.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return false;
    final local = box.globalToLocal(global);
    return local.dx >= 0 &&
        local.dy >= 0 &&
        local.dx <= box.size.width &&
        local.dy <= box.size.height;
  }

  void _onDetailPointerDown(PointerDownEvent event) {
    if (_detailSwipePointer != null) {
      // Second finger: not a line swipe.
      _detailSwipePointer = null;
      _detailSwipeStart = null;
      return;
    }
    _detailSwipePointer = event.pointer;
    _detailSwipeStart = event.position;
    _detailSwipeStartAt = DateTime.now();
    // Swipes starting on the tab rows scroll the tabs themselves.
    _detailSwipeExcluded =
        _pointInKey(_lineTabsKey, event.position) ||
        _pointInKey(_rangeTabsKey, event.position);
  }

  void _onDetailPointerUp(
    PointerUpEvent event,
    List<EpisodeLine> lines,
    int detailTab,
  ) {
    if (event.pointer != _detailSwipePointer) return;
    final start = _detailSwipeStart;
    final startedAt = _detailSwipeStartAt;
    final excluded = _detailSwipeExcluded;
    _detailSwipePointer = null;
    _detailSwipeStart = null;
    if (start == null || startedAt == null || excluded || lines.length <= 1) {
      return;
    }
    final delta = detailSwipeLineDelta(
      dx: event.position.dx - start.dx,
      dy: event.position.dy - start.dy,
      duration: DateTime.now().difference(startedAt),
    );
    if (delta == null) return;
    final target = (detailTab + delta).clamp(0, lines.length - 1);
    if (target == detailTab) {
      _showHint(delta > 0 ? '已经是最后一条线路' : '已经是第一条线路');
      return;
    }
    setState(() {
      _detailTabEntryId = entry.id;
      _detailLineTab = target;
      _detailRangeStart = rangeStartForPosition(
        _matchedIn(lines, target)?.position ?? 0,
      );
    });
    _showHint(
      '线路：${lines[target].name}'
      '${lineLooksPan(lines[target]) ? '（网盘）' : ''}',
    );
  }

  void _onDetailPointerCancel(PointerCancelEvent event) {
    if (event.pointer == _detailSwipePointer) {
      _detailSwipePointer = null;
      _detailSwipeStart = null;
    }
  }

  Widget _buildDetail(BuildContext context, AppState state) {
    final episodes = entry.playableEpisodes;
    final lines = groupEpisodeLines(episodes);
    final now = state.currentProgram(entry);
    final next = state.nextProgram(entry);
    // Stacked lines would double-count episodes; the longest line
    // is the real episode count for the meta line.
    final maxCount = lines.map((l) => l.count).reduce(math.max);
    final meta = parseDetailMeta(entry.description);
    final continueTarget = entry.isLive
        ? null
        : resolveContinuePlay(
            episodes: episodes,
            history: _openedHistory?.entry.id == entry.id
                ? _openedHistory
                : null,
          );
    final browsing = _detailTabEntryId == entry.id && _detailLineTab != null;
    final detailTab = browsing
        ? _detailLineTab!.clamp(0, lines.length - 1)
        : _currentLineTab(lines);
    final detailRange = browsing && _detailRangeStart != null
        ? _detailRangeStart!
        : rangeStartForPosition(_matchedIn(lines, detailTab)?.position ?? 0);
    // Horizontal swipe anywhere in the detail (except on the tab
    // rows themselves) switches line tabs; vertical scrolling and
    // the player gestures above are untouched — the Listener only
    // observes raw pointers and acts on pointer-up.
    return Listener(
      onPointerDown: _onDetailPointerDown,
      onPointerUp: (event) => _onDetailPointerUp(event, lines, detailTab),
      onPointerCancel: _onDetailPointerCancel,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          // FongMi detail layout (v0.20): banner poster + big title,
          // meta line, rating, 导演/主演， big 继续播放 button — then
          // 选集， download, synopsis. No toolbar card (v0.12 de-dup):
          // playback controls live in the overlay bottom bar + 更多，
          // 收藏 in the page top bar.
          PlayerDetailHeader(
            entry: entry,
            meta: meta,
            metaParts: detailMetaParts(
              entry,
              meta,
              countLabel: maxCount > 1 ? '共$maxCount集' : '',
            ),
            continueTarget: continueTarget,
            onContinue: continueTarget == null
                ? null
                : () => _playContinueTarget(continueTarget),
            nowPlaying: now?.title,
            nextPlaying: next?.title,
          ),
          // Per-episode backup lines; hidden when the 选集 line tabs
          // below already are those alternates (multi-episode merged
          // lists), kept for single-episode entries and stacked lines
          // whose episodes carry their own alternates.
          if (_lines.length > 1 &&
              !(lines.length > 1 && lines.first.isAlternateLine)) ...[
            const SizedBox(height: 20),
            const Text(
              '播放线路（失败自动切换）',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w900),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var i = 0; i < _lines.length; i++)
                  ChoiceChip(
                    label: Text(i == 0 ? '主线路' : '备用线路 $i'),
                    selected: i == _lineIndex,
                    onSelected: (_) {
                      if (_locked) {
                        _showHint('已锁定，先解锁');
                        setState(() => _controlsVisible = true);
                        return;
                      }
                      _switchLine(i);
                    },
                  ),
              ],
            ),
          ],
          if (episodes.length > 1) ...[
            const SizedBox(height: 24),
            _buildEpisodeLinePicker(
              lines: lines,
              lineTab: detailTab,
              rangeStart: detailRange,
              heading: '选集',
              onTabsChanged: (tab, start) => setState(() {
                _detailTabEntryId = entry.id;
                _detailLineTab = tab;
                _detailRangeStart = start;
              }),
              onPlay: (line, item) {
                if (_locked) {
                  _showHint('已锁定，先解锁');
                  setState(() => _controlsVisible = true);
                  return;
                }
                _playFromLine(line, item);
              },
              onLongPress: (line) => showEpisodeDownloadSheet(
                context,
                entry,
                _appState,
                initialLineIndex: lines.indexOf(line),
                initialEpisodeIndex: _episodeIndex,
              ),
            ),
          ],
          // Download below 选集 (the reference layout flows header →
          // episodes); batch download is also on episode long-press.
          if (!entry.isLive && !episode.url.startsWith('file:')) ...[
            const SizedBox(height: 24),
            _buildDownloadSection(state, lines, detailTab),
          ],
          if (meta.synopsis.isNotEmpty) ...[
            const SizedBox(height: 24),
            const Divider(height: 1),
            const SizedBox(height: 14),
            Text(
              meta.synopsis,
              style: TextStyle(
                fontSize: 14,
                height: 1.65,
                color: Theme.of(context).colorScheme.onSurface
                    .withValues(alpha: 0.85),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
