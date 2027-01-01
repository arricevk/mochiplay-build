import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models.dart';
import '../settings.dart' show ScreeningSpeed;
import 'maccms.dart';
import 'pan_config_sync.dart';

/// Site health (v0.15, content-level upgrade): background probing
/// for VOD sites so the picker surfaces sites that actually play.
///
/// A site can answer its API perfectly yet carry no playable
/// resource （格式对、没资源）, so the deep check walks the whole
/// chain on a sample: home/category entries → one detail with
/// episodes → one episode resolved to a stream URL → the stream
/// URL itself probed (playlist / Range). Verdicts are graded:
///
/// - [SiteHealthLevel.playable] 已验证能播： full chain passed.
/// - [SiteHealthLevel.hasContent] 有资源未验播： entries + episodes
///   exist, but resolving/probing was inconclusive (timeout, WAF…).
/// - [SiteHealthLevel.pending] 待测： not checked yet, or the check
///   timed out before content was proven. Never shielded.
/// - [SiteHealthLevel.noResource] 无资源已剔除： definitively empty
///   or dead at some stage (recorded in [SiteHealth.stage]).
///
/// 防误杀： a single failure is retried, several entries are
/// sampled, and only definitive evidence (empty content, HTTP
/// 404/410, DNS failure, dead stream after retry) removes a site.
/// Timeouts and ambiguous errors (403/5xx/certificate…) downgrade
/// to pending/hasContent instead of killing the site.
///
/// Policy (v0.16, user request): screening is MANUAL only.
/// Nothing probes on app start, on source refresh/auto-update, or
/// when the picker opens/scrolls; callers run a batch only from an
/// explicit 梳理源 / 重新梳理 / 测速 tap. Verdicts persist
/// indefinitely (memory + SharedPreferences JSON blob) keyed by
/// the site's content fingerprint ([VodSite.fingerprint]): a
/// removed site stays removed across restarts until the source
/// content changes (new fingerprint → 待测） or the user manually
/// restores / re-screens it. There is no TTL expiry anymore;
/// [ttl] is kept only as a legacy constructor parameter.
/// Locked jar/JS sites are never executed just to probe them —
/// callers only pass supported sites, and a client that refuses to
/// build (locked jar) yields a pending verdict, not a removal.

enum SiteHealthStatus { unknown, checking, ok, partial, fail }

/// Graded verdict, best first (index = sort rank).
enum SiteHealthLevel {
  /// 已验证能播： sampled episode resolved and its stream probed alive.
  playable,

  /// 有资源未验播： entries/episodes exist; playback not proven.
  hasContent,

  /// 待测： unchecked, stale, or timed out before content was proven.
  pending,

  /// 无资源已剔除： definitively empty/dead; see stage + reason.
  noResource,
}

extension SiteHealthLevelLabel on SiteHealthLevel {
  String get label => switch (this) {
    SiteHealthLevel.playable => '已验证能播',
    SiteHealthLevel.hasContent => '有资源未验播',
    SiteHealthLevel.pending => '待测',
    SiteHealthLevel.noResource => '无资源已剔除',
  };
}

/// Stage of the validation chain where a verdict was decided.
/// [name] is the stable machine value diagnostics reports use
/// (categories/list/detail/episodes/resolve/probe).
enum SiteCheckStage { categories, list, detail, episodes, resolve, probe }

extension SiteCheckStageLabel on SiteCheckStage {
  String get label => switch (this) {
    SiteCheckStage.categories => '分类',
    SiteCheckStage.list => '首页列表',
    SiteCheckStage.detail => '详情',
    SiteCheckStage.episodes => '集数',
    SiteCheckStage.resolve => '播放地址解析',
    SiteCheckStage.probe => '播放地址探活',
  };
}

/// quick = home list only （有条目 → hasContent, fast, for visible
/// picker rows); deep = full sampled chain to a probed stream
/// (screening default and 深度验证 in the picker).
enum SiteCheckDepth { quick, deep }

/// Sites whose checks execute third-party code (spider jar /
/// drpy JS). Screening serialises those executions behind the
/// code-exec guard (cap 1 per engine), so they must not be
/// launched at HTTP-site concurrency with HTTP-site timeouts:
/// v0.28.2 quick screening fired 12 jar sites at once, 11 sat
/// in the guard queue past the 5s first-request cap, and a
/// 99-site all-jar source landed 能播0/有资源0/待测99
/// （超时42+其他55=排队/正忙） while the same sites played
/// fine manually. Code sites get their own lane + budgets.
bool isCodeExecSite(VodSite site) =>
    site.kind == SiteKind.jar || site.kind == SiteKind.drpy;

/// Non-content sites (v0.28.12): TVBox configs ship pseudo-sites
/// that carry no browsable catalogue — the Wex 配置中心 (pan
/// login), 更新日期/公告/说明 banners, donation/about entries.
/// FongMi/MisaTV keep them in the site list for manual entry but
/// never treat them as a browsable default; MochiPlay used to
/// auto-switch INTO them (and screen them), producing the
/// 配置中心加载失败→追剧秒播→更新日期 chain in the user's
/// screenshot. Manual picks still open them; automatic paths
/// (fallback candidates, screening, health sorting head) skip.
bool isNonContentSite(VodSite site) {
  final api = site.api.toLowerCase();
  if (api.contains('wexconfig') || api.contains('configcenter')) {
    return true;
  }
  // Strip decoration (emoji/brackets/separators) before matching
  // so 🐮配置|中心🐮 and 【更新日期:20261224】 both hit.
  final name = site.name.replaceAll(
    RegExp(r'[\s【】\[\]（）()|｜·•\-—_🐮💗💥✨⭐🌟🔥🎬📺⚙️🛠]'),
    '',
  );
  const markers = [
    '配置中心',
    '更新日期',
    '更新时间',
    '公告',
    '使用说明',
    '免责声明',
    '关于我们',
    '捐赠',
    '打赏',
    '官方网站',
    '备用地址',
    '防失联',
    '扫码登录',
    '网盘登录',
  ];
  return markers.any(name.contains);
}

/// Known native-crash suspects (v0.28.40): device log SIGSEGV
/// (status=11) inside AiNewGuanYing homeVideoContent during a
/// background chain. Automatic paths (fallback, screening,
/// pending retest) never execute it; a manual pick still can.
bool isKnownCrashSuspectSite(VodSite site) =>
    site.api.toLowerCase().contains('ainewguanying');

/// Whether a manual 梳理 run should (re-)check a site
/// (v0.28.49). Screening now deep-verifies playback, so a
/// hasContent verdict that never went through the deep chain
/// (quick home-only, or browsing) is NOT done — it queues for
/// deep verification. Fresh playable / noResource verdicts are
/// reused; stale ones expire (hasContent/pending 24h,
/// playable 7d) instead of standing forever — verdicts used
/// to never age out, so 梳理 results drifted from reality.
bool screeningNeedsCheck(SiteHealth h, DateTime now, {bool force = false}) {
  if (force || h.restored) return true;
  final at = h.checkedAt;
  if (at == null || h.status == SiteHealthStatus.unknown) return true;
  final age = now.difference(at);
  return switch (h.effectiveLevel) {
    SiteHealthLevel.pending => true,
    SiteHealthLevel.hasContent =>
      h.depth != SiteCheckDepth.deep || age > const Duration(hours: 24),
    SiteHealthLevel.playable => age > const Duration(days: 7),
    SiteHealthLevel.noResource => false,
  };
}

class SiteHealth {
  const SiteHealth({
    this.status = SiteHealthStatus.unknown,
    this.level,
    this.stage,
    this.depth,
    this.latencyMs,
    this.reason,
    this.checkedAt,
    this.restored = false,
    this.successCount = 0,
    this.failCount = 0,
  });

  static const unknown = SiteHealth();

  final SiteHealthStatus status;

  /// Graded verdict. Null in legacy cache entries / hand-built
  /// values; [effectiveLevel] infers it from [status] then.
  final SiteHealthLevel? level;

  /// Chain stage that decided the verdict (failures/partial).
  final SiteCheckStage? stage;

  /// Depth that produced this verdict; a quick verdict does not
  /// satisfy a later deep check.
  final SiteCheckDepth? depth;

  /// Probe round-trip in ms (ok/partial only).
  final int? latencyMs;

  /// Short reason (fail/partial), e.g. 首页无条目 / 探活超时.
  final String? reason;

  final DateTime? checkedAt;

  /// User manually restored this site from 已屏蔽 (v0.16): the
  /// restore persists across restarts and the site stays visible
  /// as 待测 until the next manual 梳理 re-evaluates it.
  final bool restored;

  /// Historical probe/browse outcomes (v0.28): sorting playable
  /// sites by latency alone promoted fast-but-flaky sites; the
  /// success rate over past checks breaks that tie honestly.
  final int successCount;
  final int failCount;

  int get sampleCount => successCount + failCount;

  /// 0..1, or null with no samples yet.
  double? get successRate =>
      sampleCount == 0 ? null : successCount / sampleCount;

  bool get isOk => status == SiteHealthStatus.ok;
  bool get isFail => status == SiteHealthStatus.fail;
  bool get isChecking => status == SiteHealthStatus.checking;
  bool get isPlayable => effectiveLevel == SiteHealthLevel.playable;
  bool get isNoResource => effectiveLevel == SiteHealthLevel.noResource;

  /// Legacy mapping: an old `ok` only proved the home list had
  /// content, so it reads as hasContent (never playable); an old
  /// `fail` was a confirmed removal, so noResource.
  SiteHealthLevel get effectiveLevel =>
      level ??
      switch (status) {
        SiteHealthStatus.ok => SiteHealthLevel.hasContent,
        SiteHealthStatus.fail => SiteHealthLevel.noResource,
        _ => SiteHealthLevel.pending,
      };

  /// Whether a recorded verdict applies. v0.16: verdicts never
  /// expire by age — they stand until the site fingerprint
  /// changes, the user restores the site, or a manual 梳理
  /// re-checks it. ([now]/[ttl] kept for call-site compatibility.)
  bool isFresh(DateTime now, Duration ttl) =>
      checkedAt != null && status != SiteHealthStatus.unknown && !isChecking;

  SiteHealth copyWith({
    SiteHealthStatus? status,
    SiteHealthLevel? level,
    SiteCheckStage? stage,
    SiteCheckDepth? depth,
    int? latencyMs,
    String? reason,
    DateTime? checkedAt,
    bool? restored,
    int? successCount,
    int? failCount,
  }) => SiteHealth(
    status: status ?? this.status,
    level: level ?? this.level,
    stage: stage ?? this.stage,
    depth: depth ?? this.depth,
    latencyMs: latencyMs ?? this.latencyMs,
    reason: reason ?? this.reason,
    checkedAt: checkedAt ?? this.checkedAt,
    restored: restored ?? this.restored,
    successCount: successCount ?? this.successCount,
    failCount: failCount ?? this.failCount,
  );

  Map<String, dynamic> toJson() => {
    's': status.name,
    if (level != null) 'lv': level!.name,
    if (stage != null) 'st': stage!.name,
    if (depth != null) 'dep': depth!.name,
    if (latencyMs != null) 'ms': latencyMs,
    if (reason != null) 'r': reason,
    if (checkedAt != null) 'at': checkedAt!.millisecondsSinceEpoch,
    if (restored) 'rs': 1,
    if (successCount > 0) 'okc': successCount,
    if (failCount > 0) 'fc': failCount,
  };

  /// Tolerant reader: pre-upgrade cache JSON ({s,ms,r,at}) loads
  /// with level/stage/depth null and [effectiveLevel] inference;
  /// unknown enum names degrade instead of throwing.
  factory SiteHealth.fromJson(Map<String, dynamic> j) => SiteHealth(
    status: SiteHealthStatus.values.firstWhere(
      (e) => e.name == j['s'],
      orElse: () => SiteHealthStatus.unknown,
    ),
    level: SiteHealthLevel.values.where((e) => e.name == j['lv']).firstOrNull,
    stage: SiteCheckStage.values.where((e) => e.name == j['st']).firstOrNull,
    depth: SiteCheckDepth.values.where((e) => e.name == j['dep']).firstOrNull,
    latencyMs: (j['ms'] as num?)?.toInt(),
    reason: j['r']?.toString(),
    checkedAt: j['at'] is num
        ? DateTime.fromMillisecondsSinceEpoch((j['at'] as num).toInt())
        : null,
    restored: j['rs'] == 1 || j['rs'] == true,
    successCount: (j['okc'] as num?)?.toInt() ?? 0,
    failCount: (j['fc'] as num?)?.toInt() ?? 0,
  );
}

/// How a probe error should be judged. Only [definitive] evidence
/// may remove a site; [timeout] and [inconclusive] never do.
enum HealthErrorKind { timeout, definitive, inconclusive }

HealthErrorKind classifyHealthError(Object e) {
  if (e is TimeoutException) return HealthErrorKind.timeout;
  final msg = e.toString().toLowerCase();
  if (msg.contains('timeout') ||
      msg.contains('timed out') ||
      msg.contains('超时')) {
    return HealthErrorKind.timeout;
  }
  // Definitive: the endpoint/stream is gone or unresolvable.
  if (RegExp(r'http[ /]?404\b|http[ /]?410\b|statuscode[= ]404')
          .hasMatch(msg) ||
      msg.contains('failed host lookup') ||
      msg.contains('no address associated with hostname') ||
      msg.contains('name or service not known') ||
      msg.contains('nodename nor servname') ||
      msg.contains('connection refused')) {
    return HealthErrorKind.definitive;
  }
  // 401/403 (WAF/anti-hotlink), 5xx, TLS, resets, parse errors:
  // the site may well work in the player — do not kill it.
  return HealthErrorKind.inconclusive;
}

/// Whether a failed stage is worth ONE retry (v0.19 快速判定）.
/// Only transient transport/server hiccups (5xx, reset/closed
/// connections) retry. Timeouts never retry — a slow site stays
/// slow and the retry just burns another slot budget; it is
/// judged 待测/未验播 instead. Definitive 404/410/DNS, WAF
/// 401/403 and format/parse errors are answers, not hiccups:
/// retrying them cannot change the verdict.
bool isTransientHealthError(Object e) {
  if (classifyHealthError(e) != HealthErrorKind.inconclusive) return false;
  final msg = e.toString().toLowerCase();
  if (RegExp(r'http[ /]?40[13]\b|statuscode[= ]40[13]').hasMatch(msg) ||
      msg.contains('formatexception') ||
      msg.contains('格式') ||
      msg.contains('json') ||
      msg.contains('certificate') ||
      msg.contains('handshake')) {
    return false;
  }
  return true;
}

/// User-facing failure bucket for screening progress (v0.18):
/// 超时 / 403 / 格式不支持 / 无资源 / DNS / 其他. Derived from the
/// verdict's level + reason so counts can be rebuilt from persisted
/// verdicts/checkpoints without extra storage per site.
enum ScreeningFailureCategory {
  timeout,
  forbidden,
  // v0.26: 格式不支持 split into actionable subclasses — a jar
  // site without a declared jar, an unknown type, a probe that
  // found no collect API, and a malformed response are different
  // problems and must not read as one 378-strong bucket.
  jarNoPackage,
  jarOff,
  unknownType,
  probeMiss,
  formatError,
  unsupported,
  noResource,
  dns,
  busy,
  other,
}

extension ScreeningFailureCategoryLabel on ScreeningFailureCategory {
  String get label => switch (this) {
    ScreeningFailureCategory.timeout => '超时',
    ScreeningFailureCategory.forbidden => '403',
    ScreeningFailureCategory.jarNoPackage => 'jar无包',
    ScreeningFailureCategory.jarOff => 'jar已关闭',
    ScreeningFailureCategory.unknownType => '未知类型',
    ScreeningFailureCategory.probeMiss => '未探测到接口',
    ScreeningFailureCategory.formatError => '响应格式异常',
    ScreeningFailureCategory.unsupported => '格式不支持',
    ScreeningFailureCategory.noResource => '无资源',
    ScreeningFailureCategory.dns => 'DNS',
    ScreeningFailureCategory.busy => '排队未测',
    ScreeningFailureCategory.other => '其他',
  };
}

/// Whether a verdict counts as a screening failure worth retrying:
/// pending / noResource, plus hasContent whose playback stayed
/// unproven because of an error (reason recorded). Playable and
/// clean hasContent are successes; unknown/checking/restored and
/// never-tested pending (no reason, no timestamp) are not failures.
bool isScreeningFailure(SiteHealth health) {
  if (health.isChecking || health.restored) return false;
  if (health.checkedAt == null || health.status == SiteHealthStatus.unknown) {
    return false;
  }
  return switch (health.effectiveLevel) {
    SiteHealthLevel.playable => false,
    SiteHealthLevel.hasContent => (health.reason ?? '').trim().isNotEmpty,
    SiteHealthLevel.pending || SiteHealthLevel.noResource => true,
  };
}

/// Bucket one failure verdict. Keyword order matters: a 403 page
/// that also says 无资源 is a 403; a DNS error is never 无资源.
ScreeningFailureCategory classifyScreeningFailure(SiteHealth health) {
  final reason = (health.reason ?? '').toLowerCase();
  if (reason.contains('正忙') || reason.contains('排队')) {
    return ScreeningFailureCategory.busy;
  }
  if (reason.contains('超时') ||
      reason.contains('timeout') ||
      reason.contains('timed out')) {
    return ScreeningFailureCategory.timeout;
  }
  if (RegExp(r'\b40[13]\b').hasMatch(reason) ||
      reason.contains('防盗链') ||
      reason.contains('forbidden')) {
    return ScreeningFailureCategory.forbidden;
  }
  if (reason.contains('failed host lookup') ||
      reason.contains('域名') ||
      reason.contains('dns') ||
      reason.contains('no address associated') ||
      reason.contains('name or service not known') ||
      reason.contains('nodename nor servname')) {
    return ScreeningFailureCategory.dns;
  }
  if (reason.contains('未探测到采集接口')) {
    return ScreeningFailureCategory.probeMiss;
  }
  if (reason.contains('未声明 spider jar')) {
    return ScreeningFailureCategory.jarNoPackage;
  }
  if (reason.contains('jar 支持已在设置关闭')) {
    return ScreeningFailureCategory.jarOff;
  }
  if (reason.contains('未知站点类型') || reason.contains('不支持的站点类型')) {
    return ScreeningFailureCategory.unknownType;
  }
  if (reason.contains('不是预期的 json') ||
      reason.contains('不是有效的规则 json') ||
      reason.contains('规则文件不是 json') ||
      reason.contains('格式')) {
    return ScreeningFailureCategory.formatError;
  }
  if (reason.contains('不支持') ||
      reason.contains('未解锁') ||
      reason.contains('未开启') ||
      reason.contains('尚未确认') ||
      reason.contains('非 http') ||
      reason.contains('js 规则')) {
    return ScreeningFailureCategory.unsupported;
  }
  // A jar that ran and failed (missing class/method, exception)
  // is an execution failure, not an unsupported format.
  if (reason.contains('jar')) {
    return ScreeningFailureCategory.other;
  }
  if (health.effectiveLevel == SiteHealthLevel.noResource ||
      reason.contains('无资源') ||
      reason.contains('无条目') ||
      reason.contains('无集数') ||
      reason.contains('无内容') ||
      reason.contains('没有可播放') ||
      reason.contains('未得到播放地址')) {
    return ScreeningFailureCategory.noResource;
  }
  return ScreeningFailureCategory.other;
}

/// Failure-category counts over [sites]' current verdicts.
Map<ScreeningFailureCategory, int> screeningFailureCounts(
  Iterable<VodSite> sites, {
  required SiteHealthLookup healthOf,
}) {
  final counts = <ScreeningFailureCategory, int>{};
  for (final site in sites) {
    final health = healthOf(site);
    if (!isScreeningFailure(health)) continue;
    final category = classifyScreeningFailure(health);
    counts[category] = (counts[category] ?? 0) + 1;
  }
  return counts;
}

/// Compact 失败分类 label, e.g. `失败：超时 3 · 403 2 · 无资源 5`.
/// Empty string when there are no failures.
String screeningFailureLabel(Map<ScreeningFailureCategory, int> counts) {
  final parts = [
    for (final category in ScreeningFailureCategory.values)
      if ((counts[category] ?? 0) > 0) '${category.label} ${counts[category]}',
  ];
  return parts.isEmpty ? '' : '失败：${parts.join(' · ')}';
}

/// A capped download exceeded its byte ceiling (v0.28.22).
/// Deterministic: retrying the same URL re-downloads the same
/// oversized body, so retry loops must not retry it.
class OversizedBodyException implements Exception {
  OversizedBodyException(this.message, {required this.maxBytes});
  final String message;
  final int maxBytes;
  @override
  String toString() => message;
}

/// Collect a response body stream with a hard byte cap
/// (v0.25 screening fetch): aborts as soon as [maxBytes] is
/// exceeded instead of buffering an unbounded body per worker
/// (16 quick workers × unbounded list replies, each then copied
/// by decode + JSON parse, was a screening memory peak). The
/// error is inconclusive by design — the site lands as 待测，
/// never removed for answering too much.
Future<List<int>> collectCappedBytes(
  Stream<List<int>> stream, {
  required int maxBytes,
  Duration? timeout,

  /// What is being downloaded, for the oversized message
  /// (v0.28.22 config/site caps), e.g. `配置`. Null keeps the
  /// original screening wording （待测， never removed).
  String? label,
}) {
  final completer = Completer<List<int>>();
  final chunks = <List<int>>[];
  var total = 0;
  Timer? timer;
  late final StreamSubscription<List<int>> sub;
  void finish(void Function() complete) {
    timer?.cancel();
    // Cancelling releases the socket instead of letting a
    // slow/oversized body keep buffering after we gave up.
    // ignore: unawaited_futures
    sub.cancel();
    if (!completer.isCompleted) complete();
  }

  sub = stream.listen(
    (chunk) {
      total += chunk.length;
      if (total > maxBytes) {
        finish(
          () => completer.completeError(
            OversizedBodyException(
              label == null
                  ? '站点返回数据过大（超过 '
                        '${(maxBytes / (1024 * 1024)).toStringAsFixed(0)}MB），'
                        '梳理时已跳过，未判定'
                  : '$label数据过大（超过 '
                        '${(maxBytes / (1024 * 1024)).toStringAsFixed(0)}MB），'
                        '已中止下载',
              maxBytes: maxBytes,
            ),
          ),
        );
        return;
      }
      chunks.add(chunk);
    },
    onError: (Object e, StackTrace st) =>
        finish(() => completer.completeError(e, st)),
    onDone: () => finish(
      () => completer.complete(
        chunks.length == 1 ? chunks.single : [for (final c in chunks) ...c],
      ),
    ),
    cancelOnError: true,
  );
  if (timeout != null) {
    timer = Timer(
      timeout,
      () => finish(
        () => completer.completeError(TimeoutException('梳理请求超时', timeout)),
      ),
    );
  }
  return completer.future;
}

/// Screening parallelism clamp: v0.19 widened 8 → 16 for the
/// 快速 tier's quick phase (one list request per site, short
/// first-request cap — cheap enough to run 16-wide on a big
/// source). The deep chain stays narrower via
/// [ScreeningSpeedPlan.deepConcurrency], and 流畅模式 caps the
/// effective value far below this on low-RAM devices
/// (PerfProfile.effectiveScreeningConcurrency, applied by
/// AppState before the value reaches checkAll).
int clampScreeningConcurrency(int value) => value.clamp(1, 32);

/// Effective screening worker cap while playback is pulling
/// traffic (v0.20 mutual exclusion): screening/测速 must yield
/// the pipe to the playing stream instead of competing with it
/// at full concurrency (a 16-worker 梳理 during playback was a
/// real cause of "播放卡"). Quick phase caps at 2, deep at 1 —
/// progress continues, just politely. Not playing: unchanged.
int screeningWorkerCap({
  required int workers,
  required bool playbackActive,
  required bool deep,
}) {
  if (!playbackActive) return workers;
  final cap = deep ? 1 : 2;
  return workers < cap ? workers : cap;
}

/// Per-site screening timeout clamp (seconds): below 3s everything
/// reads as 超时 on mobile data; above 30s one dead site stalls a
/// worker slot for too long.
int clampScreeningTimeoutSeconds(int value) => value.clamp(3, 30);

/// Which half of a two-phase screening run is walking (v0.19).
/// Quick proves list/categories content for every site first, so
/// a usable 有资源名单 appears early; deep then verifies playback
/// (detail → resolve → probe) only for sites with content, and
/// verdicts upgrade in place as it lands.
enum ScreeningPhase { quick, deep }

extension ScreeningPhaseLabel on ScreeningPhase {
  String get label => switch (this) {
    ScreeningPhase.quick => '快速阶段',
    ScreeningPhase.deep => '深度验播',
  };
}

/// Concrete numbers behind a [ScreeningSpeed] tier (v0.19).
///
/// | tier | quick conc | deep conc | first req | quick cap | deep/site | DNS warmup |
/// |------|-----------|-----------|-----------|-----------|-----------|------------|
/// | 快速 | 16 | 8 | ~5s | 8s | 12s | 48 hosts |
/// | 均衡 | 8 | 4 | ~6s | 10s | 15s | 24 hosts |
/// | 省电 | 3 | 2 | ~8s | 12s | 20s | 8 hosts |
///
/// [firstRequestTimeout] is what the validator derives from the
/// per-site total (see SiteContentValidator.effectiveFirstTimeout);
/// it is recorded here for display/tests. [quickTimeout] caps the
/// whole quick check (list + possible categories fallback) at the
/// service level. Dead/slow sites normally exit at the first
/// request, well under either cap, as 待测 — never removed.
class ScreeningSpeedPlan {
  const ScreeningSpeedPlan({
    required this.speed,
    required this.quickConcurrency,
    required this.deepConcurrency,
    required this.firstRequestTimeout,
    required this.quickTimeout,
    required this.deepTimeout,
    required this.dnsWarmupLimit,
    required this.persistBatchSize,
  });

  final ScreeningSpeed speed;
  final int quickConcurrency;
  final int deepConcurrency;
  final Duration firstRequestTimeout;
  final Duration quickTimeout;
  final Duration deepTimeout;

  /// Top hosts whose DNS is pre-resolved when a run starts
  /// (fire-and-forget, failures ignored).
  final int dnsWarmupLimit;

  /// Verdicts between batched persistence flushes during a run,
  /// so a 1778-site screening neither rewrites the whole verdict
  /// blob per site nor keeps a second full copy in memory.
  final int persistBatchSize;

  static ScreeningSpeedPlan forSpeed(ScreeningSpeed speed) => switch (speed) {
    ScreeningSpeed.fast => const ScreeningSpeedPlan(
      speed: ScreeningSpeed.fast,
      quickConcurrency: 24,
      deepConcurrency: 8,
      firstRequestTimeout: Duration(seconds: 3),
      quickTimeout: Duration(seconds: 5),
      deepTimeout: Duration(seconds: 12),
      dnsWarmupLimit: 48,
      persistBatchSize: 50,
    ),
    ScreeningSpeed.balanced => const ScreeningSpeedPlan(
      speed: ScreeningSpeed.balanced,
      quickConcurrency: 16,
      deepConcurrency: 4,
      firstRequestTimeout: Duration(seconds: 4),
      quickTimeout: Duration(seconds: 6),
      deepTimeout: Duration(seconds: 15),
      dnsWarmupLimit: 24,
      persistBatchSize: 50,
    ),
    ScreeningSpeed.eco => const ScreeningSpeedPlan(
      speed: ScreeningSpeed.eco,
      quickConcurrency: 8,
      deepConcurrency: 2,
      firstRequestTimeout: Duration(seconds: 5),
      quickTimeout: Duration(seconds: 8),
      deepTimeout: Duration(seconds: 20),
      dnsWarmupLimit: 8,
      persistBatchSize: 25,
    ),
  };

  /// Cap this plan by the perf profile's background budgets
  /// （流畅模式： quick 2 / deep 1). Plain ints so this file does
  /// not import perf_profile (which imports settings); callers
  /// pass `profile.backgroundConcurrency` /
  /// `profile.deepBackgroundConcurrency` when smooth, null when
  /// standard. The tier stays selected — it is throttled, not
  /// overridden — so leaving 流畅模式 restores full speed.
  ScreeningSpeedPlan cappedByPerf({int? maxQuick, int? maxDeep}) {
    final quick = maxQuick == null
        ? quickConcurrency
        : quickConcurrency.clamp(1, maxQuick.clamp(1, 32));
    final deep = maxDeep == null
        ? deepConcurrency
        : deepConcurrency.clamp(1, maxDeep.clamp(1, 32));
    if (quick == quickConcurrency && deep == deepConcurrency) return this;
    return ScreeningSpeedPlan(
      speed: speed,
      quickConcurrency: quick,
      deepConcurrency: deep,
      firstRequestTimeout: firstRequestTimeout,
      quickTimeout: quickTimeout,
      deepTimeout: deepTimeout,
      dnsWarmupLimit: dnsWarmupLimit,
      persistBatchSize: persistBatchSize,
    );
  }

  /// Plan inferred from a bare concurrency override, for callers
  /// that predate the tier (AppState passes the settings mirror
  /// through the perf cap): 16 → 快速， 8/6 → 均衡 (quick capped to
  /// the override), ≤2 （流畅模式 cap) → 省电 numbers with deep
  /// narrowed to 1. An explicit plan always wins over inference.
  static ScreeningSpeedPlan inferredFromConcurrency(int concurrency) {
    final speed = concurrency >= 12
        ? ScreeningSpeed.fast
        : concurrency >= 5
        ? ScreeningSpeed.balanced
        : ScreeningSpeed.eco;
    return forSpeed(
      speed,
    ).cappedByPerf(maxQuick: concurrency, maxDeep: concurrency <= 2 ? 1 : null);
  }
}

/// ETA from completed work units (v0.19). A quick site is 1 unit,
/// a deep verification ~3 (several requests at lower
/// concurrency); the run state feeds weighted units so the
/// estimate survives the phase switch. Null until at least 2
/// units landed (rate would be noise); zero when nothing remains.
Duration? estimateScreeningEta({
  required double completedUnits,
  required double totalUnits,
  required Duration elapsed,
}) {
  final remaining = totalUnits - completedUnits;
  if (remaining <= 0) return Duration.zero;
  if (completedUnits < 2 || elapsed <= Duration.zero) return null;
  final ratePerSecond = completedUnits / (elapsed.inMilliseconds / 1000);
  if (ratePerSecond <= 0) return null;
  return Duration(seconds: (remaining / ratePerSecond).ceil());
}

/// `约 45 秒` / `约 3 分钟` / `约 1 小时 5 分`; '' for null.
String formatScreeningEta(Duration? eta) {
  if (eta == null) return '';
  final seconds = eta.inSeconds;
  if (seconds < 60) return '约 $seconds 秒';
  final minutes = (seconds / 60).ceil();
  if (minutes < 60) return '约 $minutes 分钟';
  return '约 ${minutes ~/ 60} 小时 ${minutes % 60} 分';
}

/// Incremental 失败分类计数 (v0.19): O(1) per verdict instead of
/// rescanning every site's verdict on each progress tick (the
/// old publish path was O(n) per site → O(n²) on a big source).
/// [replace] handles the deep phase upgrading a quick verdict.
class ScreeningFailureCounter {
  final Map<ScreeningFailureCategory, int> _counts = {};

  void add(SiteHealth health) {
    if (!isScreeningFailure(health)) return;
    final category = classifyScreeningFailure(health);
    _counts[category] = (_counts[category] ?? 0) + 1;
  }

  void remove(SiteHealth health) {
    if (!isScreeningFailure(health)) return;
    final category = classifyScreeningFailure(health);
    final next = (_counts[category] ?? 0) - 1;
    if (next <= 0) {
      _counts.remove(category);
    } else {
      _counts[category] = next;
    }
  }

  void replace(SiteHealth? previous, SiteHealth next) {
    if (previous != null) remove(previous);
    add(next);
  }

  Map<ScreeningFailureCategory, int> get counts => Map.unmodifiable(_counts);
  String get label => screeningFailureLabel(_counts);
}

/// Most frequent API hosts among [sites], for DNS pre-warming at
/// screening start (v0.19). Only http(s) api/probedApi endpoints
/// count (jar class names, drpy rules etc. have no host to warm);
/// ties keep first-seen order. Capped at [limit] so warmup stays
/// a background nicety, never a second screening.
List<String> topScreeningHosts(Iterable<VodSite> sites, {required int limit}) {
  if (limit <= 0) return const [];
  final counts = <String, int>{};
  final firstSeen = <String, int>{};
  var order = 0;
  for (final site in sites) {
    for (final raw in [site.probedApi, site.api]) {
      final uri = Uri.tryParse(raw.trim());
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty) {
        continue;
      }
      counts[uri.host] = (counts[uri.host] ?? 0) + 1;
      firstSeen.putIfAbsent(uri.host, () => order++);
      break; // one host per site: probedApi wins over api
    }
  }
  final hosts = counts.keys.toList()
    ..sort((a, b) {
      final byCount = counts[b]!.compareTo(counts[a]!);
      return byCount != 0 ? byCount : firstSeen[a]!.compareTo(firstSeen[b]!);
    });
  return hosts.take(limit).toList();
}

/// Live state of a two-phase screening run (v0.19), published on
/// [SiteHealthService.runState] so progress UI can show phase +
/// ETA without AppState's progress model changing. [done]/[total]
/// count final verdicts (what checkpoint/progress bars use);
/// [phaseDone]/[phaseTotal] count the current phase's walks.
class ScreeningRunState {
  const ScreeningRunState({
    required this.phase,
    required this.phaseDone,
    required this.phaseTotal,
    required this.done,
    required this.total,
    required this.speed,
    this.eta,
    this.failureCounts = const {},
    this.running = true,
  });

  final ScreeningPhase phase;
  final int phaseDone;
  final int phaseTotal;
  final int done;
  final int total;
  final ScreeningSpeed speed;
  final Duration? eta;
  final Map<ScreeningFailureCategory, int> failureCounts;
  final bool running;

  String get etaLabel => formatScreeningEta(eta);
  String get failureLabel => screeningFailureLabel(failureCounts);

  /// e.g. `快速阶段 640/1129 · 预计还需约 2 分钟 · 失败：超时 31`.
  String get label {
    final parts = <String>[
      '${phase.label} $phaseDone/$phaseTotal',
      if (running && etaLabel.isNotEmpty) '预计还需$etaLabel',
      if (failureLabel.isNotEmpty) failureLabel,
    ];
    return parts.join(' · ');
  }
}

/// Network-environment bucket key for speed/screening results
/// (v0.18): 直连/代理 × Wi-Fi/蜂窝/其他. [networkKind] is a
/// NetworkKind name from quality.dart; ethernet/vpn/none/unknown
/// fold into `other` so buckets stay few and stable.
String screeningEnvKey({required bool viaProxy, required String networkKind}) {
  final net = switch (networkKind) {
    'wifi' => 'wifi',
    'cellular' => 'cellular',
    _ => 'other',
  };
  return '${viaProxy ? 'proxy' : 'direct'}|$net';
}

String screeningEnvLabel(String envKey) {
  final parts = envKey.split('|');
  final route = parts.firstOrNull == 'proxy' ? '代理' : '直连';
  final net = switch (parts.length > 1 ? parts[1] : '') {
    'wifi' => 'Wi-Fi',
    'cellular' => '蜂窝',
    _ => '其他网络',
  };
  return '$route · $net';
}

/// Stream-probe verdict for one resolved playback URL.
enum StreamProbeVerdict { alive, dead, inconclusive }

class StreamProbeResult {
  const StreamProbeResult(this.verdict, {this.reason, this.statusCode});

  const StreamProbeResult.alive({int? statusCode})
    : this(StreamProbeVerdict.alive, statusCode: statusCode);
  const StreamProbeResult.dead(String reason, {int? statusCode})
    : this(StreamProbeVerdict.dead, reason: reason, statusCode: statusCode);
  const StreamProbeResult.inconclusive(String reason, {int? statusCode})
    : this(
        StreamProbeVerdict.inconclusive,
        reason: reason,
        statusCode: statusCode,
      );

  final StreamProbeVerdict verdict;
  final String? reason;
  final int? statusCode;

  bool get isAlive => verdict == StreamProbeVerdict.alive;
  bool get isDead => verdict == StreamProbeVerdict.dead;
}

/// Probe one stream URL (Range request / playlist head read).
/// Implementations must read only a few KB and time out fast;
/// the validator additionally caps the wait and retries `dead`.
typedef StreamProbeFn = Future<StreamProbeResult> Function(
  String url,
  Map<String, String> headers,
);

/// Pure classification of a stream-probe HTTP response head, so
/// the rules are unit-testable with fake responses. [headText] is
/// the first few KB decoded lossily; [byteCount] how many bytes
/// were actually read.
StreamProbeResult classifyStreamResponse({
  required String url,
  required int statusCode,
  String? contentType,
  String headText = '',
  int byteCount = 0,
}) {
  if (statusCode == 404 || statusCode == 410) {
    return StreamProbeResult.dead(
      '播放地址 HTTP $statusCode',
      statusCode: statusCode,
    );
  }
  if (statusCode == 401 || statusCode == 403) {
    // Anti-hotlink/WAF may block the probe yet allow the player
    // (different headers/session): inconclusive, never removal.
    return StreamProbeResult.inconclusive(
      '播放地址 HTTP $statusCode（可能防盗链，未判定）',
      statusCode: statusCode,
    );
  }
  if (statusCode < 200 || statusCode >= 300) {
    return StreamProbeResult.inconclusive(
      '播放地址 HTTP $statusCode（未判定）',
      statusCode: statusCode,
    );
  }
  final type = (contentType ?? '').toLowerCase();
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
  final isPlaylist =
      path.endsWith('.m3u8') ||
      type.contains('mpegurl') ||
      headText.trimLeft().startsWith('#EXTM3U');
  if (isPlaylist) {
    if (!headText.contains('#EXTM3U')) {
      return StreamProbeResult.dead(
        '播放列表内容无效（无 #EXTM3U）',
        statusCode: statusCode,
      );
    }
    final hasSegments =
        headText.contains('#EXTINF') ||
        headText.contains('#EXT-X-STREAM-INF') ||
        RegExp(r'\.(ts|m4s|mp4|aac)(\?|$)', multiLine: true).hasMatch(headText);
    if (!hasSegments) {
      return StreamProbeResult.dead('播放列表无分片', statusCode: statusCode);
    }
    return StreamProbeResult.alive(statusCode: statusCode);
  }
  if (byteCount <= 0) {
    return StreamProbeResult.dead('播放地址返回空内容', statusCode: statusCode);
  }
  if (type.contains('text/html')) {
    // An HTML page where a stream should be: error/landing page.
    return StreamProbeResult.dead('播放地址返回网页而非媒体流', statusCode: statusCode);
  }
  // video/*, audio/*, octet-stream, or an unlabelled binary body
  // with bytes behind a 200/206 Range answer: alive.
  return StreamProbeResult.alive(statusCode: statusCode);
}

/// Resolve a needsResolve episode through the app's existing
/// resolution chain (site play() → scrape → parses interfaces).
typedef EpisodeResolverFn = Future<Episode> Function(
  VodSite site,
  MediaEntry entry,
  Episode episode,
);

/// Content-level sampled validation of one site. All I/O is
/// injected (fake SiteClient / resolver / stream probe in tests);
/// this class only orchestrates stages, retries and grading.
class SiteContentValidator {
  SiteContentValidator({
    required this.clientFor,
    required this.resolveEpisode,
    required this.probeStream,
    this.stageTimeout = const Duration(seconds: 8),
    this.probeTimeout = const Duration(seconds: 5),
    this.totalTimeout = const Duration(seconds: 25),
    this.firstRequestTimeout,
    this.maxSamples = 3,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final SiteClient Function(VodSite site) clientFor;
  final EpisodeResolverFn resolveEpisode;
  final StreamProbeFn probeStream;

  /// Cap per API stage (list/detail/resolve).
  final Duration stageTimeout;

  /// Cap per stream probe.
  final Duration probeTimeout;

  /// Hard budget for the whole chain of one site.
  final Duration totalTimeout;

  /// Short cap for the FIRST request (home list) so dead/slow
  /// sites exit fast as 待测 (v0.19 超时分级）. Null derives it
  /// from [totalTimeout] — see [effectiveFirstTimeout] — which
  /// is how the speed tier reaches the validator today: the
  /// tier syncs the per-site total (12/15/20s), and the first
  /// request gets ~5/6/8s of it. Later stages keep the normal
  /// [stageTimeout].
  final Duration? firstRequestTimeout;

  Duration get effectiveFirstTimeout {
    final derived = Duration(
      milliseconds: (totalTimeout.inMilliseconds * 0.42).round(),
    );
    var cap = firstRequestTimeout ?? derived;
    if (cap < const Duration(seconds: 3) && firstRequestTimeout == null) {
      cap = const Duration(seconds: 3);
    }
    if (cap > const Duration(seconds: 8) && firstRequestTimeout == null) {
      cap = const Duration(seconds: 8);
    }
    // Never wider than a normal stage (also keeps small test
    // budgets honest).
    return cap < stageTimeout ? cap : stageTimeout;
  }

  /// Entries sampled downstream before a site is judged empty.
  final int maxSamples;

  /// Home entries from the quick phase, reused by the deep
  /// phase of the same screening run (v0.28.49): deep used to
  /// re-walk home→detail→resolve, paying a third serial jar
  /// call per site for entries quick had just fetched.
  final Map<String, (List<MediaEntry>, DateTime)> _homeCache = {};
  final DateTime Function() _now;

  Future<SiteHealth> validate(
    VodSite site, {
    SiteCheckDepth depth = SiteCheckDepth.deep,
    void Function(SiteCheckStage stage)? onStage,
  }) async {
    final watch = Stopwatch()..start();
    SiteHealth verdict(
      SiteHealthLevel level, {
      SiteCheckStage? stage,
      String? reason,
    }) => SiteHealth(
      status: switch (level) {
        SiteHealthLevel.playable => SiteHealthStatus.ok,
        SiteHealthLevel.noResource => SiteHealthStatus.fail,
        _ => SiteHealthStatus.partial,
      },
      level: level,
      stage: stage,
      depth: depth,
      latencyMs: level == SiteHealthLevel.noResource
          ? null
          : watch.elapsedMilliseconds,
      reason: reason,
      checkedAt: _now(),
    );

    // Code-exec sites: first call pays jar download + Init +
    // homeContent network; HTTP budgets (5s first / 12s total)
    // misjudge them wholesale. Give them real budgets.
    final codeSite = isCodeExecSite(site);
    // v0.28.40 fast screening: quick is home-only with short
    // budgets for every site kind (jar serial lane: a 45s code
    // budget × 99 sites was the half-hour 梳理). Deep keeps the
    // generous code budgets.
    final quick = depth == SiteCheckDepth.quick;
    // v0.28.49 budgets: quick code sites get 8s/6s (4s first
    // request misjudged slow-but-playable Guard homes as 待测）;
    // deep code sites cap at 30s total / 15s stage (was
    // 45/20/25 — one dead site stalled the serial jar lane).
    final siteTotal = quick
        ? (codeSite
              ? const Duration(seconds: 8)
              : (totalTimeout < const Duration(seconds: 6)
                    ? totalTimeout
                    : const Duration(seconds: 6)))
        : codeSite && totalTimeout < const Duration(seconds: 30)
        ? const Duration(seconds: 30)
        : totalTimeout;
    final siteStage = quick
        ? const Duration(seconds: 6)
        : codeSite && stageTimeout < const Duration(seconds: 15)
        ? const Duration(seconds: 15)
        : stageTimeout;
    final siteFirst = quick
        ? (codeSite ? const Duration(seconds: 6) : const Duration(seconds: 4))
        : codeSite
        ? const Duration(seconds: 15)
        : effectiveFirstTimeout;
    Future<T> capped<T>(Future<T> future, Duration cap) {
      final remaining = siteTotal - watch.elapsed;
      if (remaining <= Duration.zero) {
        throw TimeoutException('单站验证超时（${siteTotal.inSeconds}s）');
      }
      return future.timeout(remaining < cap ? remaining : cap);
    }

    // One retry for a stage that is a single point of failure
    // (list/categories), but ONLY for transient errors (v0.19):
    // timeouts, 404/403 and format errors are judged immediately
    // instead of burning a second budget on the same answer.
    Future<T> withRetry<T>(
      Future<T> Function() run, {
      Duration? firstCap,
    }) async {
      try {
        return await capped(run(), firstCap ?? siteStage);
      } catch (e) {
        if (!isTransientHealthError(e)) rethrow;
        return capped(run(), siteStage);
      }
    }

    final SiteClient client;
    try {
      client = clientFor(site);
    } catch (e) {
      // Locked jar/JS site: never execute code to probe it, and
      // never judge it — it stays pending behind its unlock flow.
      return verdict(
        SiteHealthLevel.pending,
        stage: SiteCheckStage.list,
        reason: readableHealthReason(e),
      );
    }

    // --- Stage: home list (→ categories fallback) ----------------
    onStage?.call(SiteCheckStage.list);
    List<MediaEntry> entries = const [];
    Object? listError;
    final cachedHome = _homeCache[site.fingerprint];
    if (!quick &&
        cachedHome != null &&
        cachedHome.$1.isNotEmpty &&
        _now().difference(cachedHome.$2) < const Duration(minutes: 15)) {
      // Deep phase of the same run: quick just proved home and
      // fetched these entries — go straight to detail sampling.
      entries = cachedHome.$1;
    } else {
      try {
        entries = (await withRetry(
          () => client.list(page: 1),
          firstCap: siteFirst,
        )).items;
      } catch (e) {
        listError = e;
      }
      if (entries.isNotEmpty) {
        // LRU cap (v0.28.56): evict oldest instead of clearing
        // all 512 — a full clear forced deep re-checks to
        // refetch every home list it had just proven.
        _homeCache.remove(site.fingerprint);
        _homeCache[site.fingerprint] = (entries, _now());
        while (_homeCache.length > 256) {
          _homeCache.remove(_homeCache.keys.first);
        }
      }
    }
    if (entries.isEmpty && listError != null) {
      // v0.19 fast judgement: a list error is already an answer
      // (timeout → 待测， 404 → 无资源， 403/格式 → 待测）. Walking
      // categories + a category list against the same host only
      // multiplies the wait on exactly the sites that are slow
      // or dead, and 防误杀 is preserved because only definitive
      // evidence removes the site.
      if (classifyHealthError(listError) != HealthErrorKind.definitive) {
        return verdict(
          SiteHealthLevel.pending,
          stage: SiteCheckStage.list,
          reason: listError is TimeoutException
              ? '首页加载超时，未判定'
              : readableHealthReason(listError),
        );
      }
      return verdict(
        SiteHealthLevel.noResource,
        stage: SiteCheckStage.list,
        reason: readableHealthReason(listError),
      );
    }
    if (entries.isEmpty) {
      onStage?.call(SiteCheckStage.categories);
      List<MacCmsCategory> cats = const [];
      Object? catError;
      try {
        cats = await withRetry(() => client.categories());
      } catch (e) {
        catError = e;
      }
      if (cats.isNotEmpty) {
        try {
          entries = (await withRetry(
            () => client.list(typeId: cats.first.id, page: 1),
          )).items;
          listError = null;
        } catch (e) {
          listError = e;
        }
      }
      if (entries.isEmpty) {
        final error = listError ?? catError;
        if (error != null &&
            classifyHealthError(error) != HealthErrorKind.definitive) {
          // Timeout/403/5xx before any content was proven: pending.
          return verdict(
            SiteHealthLevel.pending,
            stage: SiteCheckStage.list,
            reason: error is TimeoutException
                ? '首页加载超时，未判定'
                : readableHealthReason(error),
          );
        }
        return verdict(
          SiteHealthLevel.noResource,
          stage: cats.isEmpty && listError == null
              ? SiteCheckStage.categories
              : SiteCheckStage.list,
          reason: error != null
              ? readableHealthReason(error)
              : cats.isEmpty
              ? '无分类且首页无条目'
              : '分类下无条目',
        );
      }
    }

    if (depth == SiteCheckDepth.quick) {
      // v0.28.40: quick = home only for ALL sites. No detail
      // sampling, no resolve/probe — playable verdicts come
      // from browsing/playback or explicit deep verification.
      return verdict(
        SiteHealthLevel.hasContent,
        stage: SiteCheckStage.list,
        reason: '首页有条目，未验播（快速梳理只测首页）',
      );
    }

    // --- Stages: detail → episodes → resolve → probe, sampled ---
    final samples = _spreadSamples(entries, maxSamples);
    final failures = <SiteHealth>[];
    for (final entry in samples) {
      final result = await _validateEntry(
        site,
        client,
        entry,
        capped: capped,
        stageCap: siteStage,
        onStage: onStage,
        verdict: verdict,
      );
      if (result.isPlayable) return result;
      failures.add(result);
    }
    // Aggregate 防误杀： any inconclusive sample (hasContent, then
    // pending) outranks definitive emptiness of the others; only
    // when every sample definitively failed is the site removed,
    // reported at the furthest stage reached.
    for (final level in [SiteHealthLevel.hasContent, SiteHealthLevel.pending]) {
      final hit = failures.where((f) => f.effectiveLevel == level).firstOrNull;
      if (hit != null) return hit;
    }
    failures.sort(
      (a, b) => (b.stage?.index ?? 0).compareTo(a.stage?.index ?? 0),
    );
    return failures.first;
  }

  Future<SiteHealth> _validateEntry(
    VodSite site,
    SiteClient client,
    MediaEntry entry, {
    required Future<T> Function<T>(Future<T>, Duration) capped,
    required Duration stageCap,
    required void Function(SiteCheckStage)? onStage,
    required SiteHealth Function(
      SiteHealthLevel, {
      SiteCheckStage? stage,
      String? reason,
    })
    verdict,
  }) async {
    var full = entry;
    if (full.episodes.isEmpty) {
      onStage?.call(SiteCheckStage.detail);
      try {
        // v0.28.18: code sites get the raised siteStage here
        // too — the old 6-8s stageTimeout abandoned the future
        // while the Guard detail chain kept running underneath.
        full = await capped(client.detail(entry), stageCap);
      } catch (e) {
        final kind = classifyHealthError(e);
        if (kind != HealthErrorKind.definitive &&
            !e.toString().contains('没有可播放') &&
            !e.toString().contains('播放地址')) {
          return verdict(
            SiteHealthLevel.pending,
            stage: SiteCheckStage.detail,
            reason: e is TimeoutException
                ? '详情加载超时，未判定'
                : readableHealthReason(e),
          );
        }
        return verdict(
          SiteHealthLevel.noResource,
          stage: SiteCheckStage.episodes,
          reason: readableHealthReason(e),
        );
      }
    }
    final episodes = full.episodes
        .where((e) => e.url.trim().isNotEmpty)
        .toList();
    if (episodes.isEmpty) {
      return verdict(
        SiteHealthLevel.noResource,
        stage: SiteCheckStage.episodes,
        reason: '详情无集数/播放地址',
      );
    }
    // First + last episode: a dead first episode must not condemn
    // a site whose other episodes play.
    final picks = <Episode>[episodes.first];
    if (episodes.length > 1) picks.add(episodes.last);
    final failures = <SiteHealth>[];
    for (final episode in picks) {
      final result = await _validateEpisode(
        site,
        full,
        episode,
        capped: capped,
        stageCap: stageCap,
        onStage: onStage,
        verdict: verdict,
      );
      if (result.isPlayable) return result;
      failures.add(result);
    }
    for (final level in [SiteHealthLevel.hasContent, SiteHealthLevel.pending]) {
      final hit = failures.where((f) => f.effectiveLevel == level).firstOrNull;
      if (hit != null) return hit;
    }
    failures.sort(
      (a, b) => (b.stage?.index ?? 0).compareTo(a.stage?.index ?? 0),
    );
    return failures.first;
  }

  Future<SiteHealth> _validateEpisode(
    VodSite site,
    MediaEntry entry,
    Episode episode, {
    required Future<T> Function<T>(Future<T>, Duration) capped,
    required Duration stageCap,
    required void Function(SiteCheckStage)? onStage,
    required SiteHealth Function(
      SiteHealthLevel, {
      SiteCheckStage? stage,
      String? reason,
    })
    verdict,
  }) async {
    var resolved = episode;
    if (episode.needsResolve) {
      onStage?.call(SiteCheckStage.resolve);
      try {
        resolved = await capped(resolveEpisode(site, entry, episode), stageCap);
      } catch (e) {
        // Episodes exist; resolution merely unproven on timeout /
        // ambiguous errors, definitively absent only on a clear
        // "no address" outcome after the full fallback chain.
        final kind = classifyHealthError(e);
        if (kind == HealthErrorKind.timeout) {
          return verdict(
            SiteHealthLevel.hasContent,
            stage: SiteCheckStage.resolve,
            reason: '播放地址解析超时，未验播',
          );
        }
        // Episodes exist, so an inconclusive resolve failure
        // (403/WAF/5xx/format) is 未验播， never a removal
        // (v0.19: 403 判待测不剔除 applies at every stage). Only
        // definitive evidence — or the resolver explicitly
        // reporting no address — removes the site.
        final msg = e.toString();
        if (PanConfigSync.isPanAuthError(msg)) {
          // Pan line exists; only the drive login/sync is missing.
          // Never a removal, and not evidence against the site.
          return verdict(
            SiteHealthLevel.hasContent,
            stage: SiteCheckStage.resolve,
            reason: '网盘线路需登录对应网盘（凭据自动同步后可播）',
          );
        }
        if (kind == HealthErrorKind.inconclusive &&
            !msg.contains('没有可播放') &&
            !msg.contains('未得到播放地址') &&
            !msg.contains('没有返回直链')) {
          return verdict(
            SiteHealthLevel.hasContent,
            stage: SiteCheckStage.resolve,
            reason: readableHealthReason(e),
          );
        }
        return verdict(
          SiteHealthLevel.noResource,
          stage: SiteCheckStage.resolve,
          reason: readableHealthReason(e),
        );
      }
    }
    final url = resolved.url.trim();
    if (resolved.needsResolve || url.isEmpty) {
      return verdict(
        SiteHealthLevel.noResource,
        stage: SiteCheckStage.resolve,
        reason: '解析未得到播放地址',
      );
    }
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      // magnet/ed2k/… cannot be probed over HTTP; content exists.
      return verdict(
        SiteHealthLevel.hasContent,
        stage: SiteCheckStage.probe,
        reason: '播放地址非 HTTP，未验播',
      );
    }
    onStage?.call(SiteCheckStage.probe);
    final headers = {...entry.headers, ...resolved.headers};
    final lines = resolved.lines
        .map((u) => u.trim())
        .where((u) => u.startsWith('http'))
        .toSet()
        .take(2)
        .toList();
    SiteHealth? inconclusive;
    SiteHealth? dead;
    var probeAntiHotlink = false;
    for (final line in lines) {
      var result = await _probeOnce(line, headers, capped);
      if (result.isDead && _isRetryableDead(result)) {
        // Retry a network-level dead verdict once before
        // believing it (transient reset/refusal). An HTTP-level
        // or content-level dead answer (404/410, empty/invalid
        // playlist, HTML page) is definitive — retrying it only
        // slows the deep phase (v0.19 明确 404/格式错不重试）.
        result = await _probeOnce(line, headers, capped);
      }
      if (result.isAlive) {
        return verdict(SiteHealthLevel.playable, stage: SiteCheckStage.probe);
      }
      if (result.isDead) {
        dead = verdict(
          SiteHealthLevel.noResource,
          stage: SiteCheckStage.probe,
          reason: result.reason ?? '播放地址不可达',
        );
      } else {
        if (result.statusCode == 401 ||
            result.statusCode == 403 ||
            (result.reason ?? '').contains('403') ||
            (result.reason ?? '').contains('401')) {
          probeAntiHotlink = true;
        }
        inconclusive = verdict(
          SiteHealthLevel.hasContent,
          stage: SiteCheckStage.probe,
          reason: result.reason ?? '播放地址探活未判定',
        );
      }
    }
    // v0.28.49: only an anti-hotlink refusal (401/403) still
    // counts as playable evidence — pan CDN links refuse Range
    // probes while mpv plays them with the same headers. A
    // probe timeout / 5xx is NOT evidence the stream plays;
    // calling it playable was a false-positive source, so it
    // stays hasContent 未验播.
    if (inconclusive != null && dead == null && probeAntiHotlink) {
      return verdict(SiteHealthLevel.playable, stage: SiteCheckStage.probe);
    }
    return inconclusive ?? dead!;
  }

  /// A dead probe worth one retry: only a transient transport
  /// break (reset/closed mid-flight) with no HTTP status. HTTP
  /// or content dead answers and DNS/refused are definitive.
  static bool _isRetryableDead(StreamProbeResult result) {
    if (result.statusCode != null) return false;
    final reason = (result.reason ?? '').toLowerCase();
    return reason.contains('reset') ||
        reason.contains('closed') ||
        reason.contains('中断') ||
        reason.contains('被重置');
  }

  Future<StreamProbeResult> _probeOnce(
    String url,
    Map<String, String> headers,
    Future<T> Function<T>(Future<T>, Duration) capped,
  ) async {
    try {
      return await capped(probeStream(url, headers), probeTimeout);
    } catch (e) {
      return switch (classifyHealthError(e)) {
        HealthErrorKind.definitive => StreamProbeResult.dead(
          readableHealthReason(e),
        ),
        HealthErrorKind.timeout => const StreamProbeResult.inconclusive(
          '播放地址探活超时，未验播',
        ),
        HealthErrorKind.inconclusive => StreamProbeResult.inconclusive(
          readableHealthReason(e),
        ),
      };
    }
  }

  /// Deterministic spread (first/middle/last) instead of three
  /// neighbours that likely share the same dead line.
  static List<MediaEntry> _spreadSamples(List<MediaEntry> entries, int max) {
    if (entries.length <= max) return entries;
    final picks = <MediaEntry>[];
    for (var i = 0; i < max; i++) {
      final index = (i * (entries.length - 1) / (max - 1)).round();
      if (!picks.contains(entries[index])) picks.add(entries[index]);
    }
    return picks;
  }
}

/// Sample live entries for stream probing: round-robin across
/// groups so one huge group cannot crowd out the rest, capped at
/// [max] (default 20/source — never bulk-probe thousands).
List<MediaEntry> sampleLiveEntries(List<MediaEntry> entries, {int max = 20}) {
  final byGroup = <String, List<MediaEntry>>{};
  for (final e in entries) {
    if (e.isLive && e.url.trim().startsWith('http')) {
      byGroup.putIfAbsent(e.group, () => []).add(e);
    }
  }
  final groups = byGroup.values.toList();
  final picked = <MediaEntry>[];
  var round = 0;
  while (picked.length < max) {
    var progressed = false;
    for (final group in groups) {
      if (picked.length >= max) break;
      if (round < group.length) {
        picked.add(group[round]);
        progressed = true;
      }
    }
    if (!progressed) break;
    round++;
  }
  return picked;
}

/// One site automatic filtering removed, for the diagnostics
/// report's filteredSites wiring. [stage] is the machine stage
/// name (categories/list/detail/episodes/resolve/probe).
class FilteredSiteRecord {
  const FilteredSiteRecord({required this.site, required this.health});

  final VodSite site;
  final SiteHealth health;

  String get name => site.name;
  String get kindLabel => site.kindLabel;
  String get stage => health.stage?.name ?? '';
  String get stageLabel => health.stage?.label ?? '';
  String get reason => health.reason ?? '无资源';

  /// One-line reason incl. stage, ready for FilteredSiteInfo.
  String get diagnosticReason =>
      '无资源已剔除（stage=$stage${stageLabel.isEmpty ? '' : '·$stageLabel'}）：$reason';
}

/// Fresh noResource sites among [sites], in list order.
List<FilteredSiteRecord> filteredSiteRecords(
  Iterable<VodSite> sites, {
  required SiteHealthLookup healthOf,
  required DateTime now,
  Duration ttl = const Duration(hours: 6),
}) => [
  for (final site in sites)
    if (healthOf(site).isFresh(now, ttl) &&
        healthOf(site).isNoResource &&
        !healthOf(site).restored)
      FilteredSiteRecord(site: site, health: healthOf(site)),
];

/// One site check. Returns the graded verdict; throwing is treated
/// as an ungraded failure (retried, then classified — timeouts and
/// ambiguous errors become pending, never a removal).
typedef SiteProbe = Future<SiteHealth> Function(
  VodSite site,
  SiteCheckDepth depth,
  void Function(SiteCheckStage stage) onStage,
);

typedef SiteHealthLookup = SiteHealth Function(VodSite site);

class SiteHealthService extends ChangeNotifier {
  SiteHealthService({
    required this.probe,
    this.concurrency = 6,
    this.deepConcurrency = 3,
    this.timeout = const Duration(seconds: 8),
    this.deepTimeout,
    this.failureRetries = 0,
    this.ttl = const Duration(hours: 6),
    DateTime Function()? now,
    Future<String?> Function()? loadRaw,
    Future<void> Function(String raw)? saveRaw,
    Future<void> Function(String host)? dnsLookup,
  }) : _now = now ?? DateTime.now,
       _loadRaw = loadRaw ?? _defaultLoad,
       _saveRaw = saveRaw ?? _defaultSave,
       _dnsLookup = dnsLookup ?? _defaultDnsLookup;

  /// DNS pre-warm lookup (v0.19): resolves [host] into the OS
  /// resolver cache so the first screening request to a frequent
  /// host skips the lookup latency. The screening requests
  /// themselves already reuse AppState's shared keep-alive
  /// user-source HTTP client (user_source_http.dart), so warmup
  /// only needs DNS, not connections. Failures are ignored by
  /// the caller — a dead host will be judged by its probe.
  static Future<void> _defaultDnsLookup(String host) async {
    await InternetAddress.lookup(host)
        .timeout(const Duration(seconds: 2), onTimeout: () => const []);
  }

  static const _prefsKey = 'site_health_v1';

  static Future<String?> _defaultLoad() async =>
      (await SharedPreferences.getInstance()).getString(_prefsKey);

  static Future<void> _defaultSave(String raw) async {
    await (await SharedPreferences.getInstance()).setString(_prefsKey, raw);
  }

  final SiteProbe probe;
  final DateTime Function() _now;
  final Future<String?> Function() _loadRaw;
  final Future<void> Function(String raw) _saveRaw;
  final Future<void> Function(String host) _dnsLookup;

  /// Live two-phase run state (v0.19): phase, phase progress,
  /// ETA and incremental failure counts for progress UI. Null
  /// when no batch is running. Separate notifier so ticks do
  /// not rebuild listeners of the verdict map itself.
  final ValueNotifier<ScreeningRunState?> runState = ValueNotifier(null);

  /// Quick-check parallelism; deep checks use [deepConcurrency]
  /// (the full chain is several requests per site).
  final int concurrency;
  final int deepConcurrency;

  /// Whole-probe cap for quick checks; deep checks get
  /// [deepTimeout] (validator budget + margin) when set.
  final Duration timeout;
  final Duration? deepTimeout;
  final Duration ttl;

  /// Extra attempts when the probe throws before a verdict is
  /// recorded. (The validator retries stages/samples itself and
  /// returns verdicts instead of throwing.)
  final int failureRetries;

  /// Verdicts per network environment (v0.18): a site that times
  /// out on 直连·蜂窝 may play fine via 代理·Wi-Fi, so results are
  /// bucketed by [screeningEnvKey] and switching environment reads
  /// that bucket instead of forcing a full re-screen. Legacy
  /// (pre-env) verdicts land in [defaultEnvKey].
  static const defaultEnvKey = 'direct|other';
  final Map<String, Map<String, SiteHealth>> _byEnv = {};
  String _envKey = defaultEnvKey;

  /// Active environment bucket; see [setEnvironment].
  String get envKey => _envKey;

  Map<String, SiteHealth> get _byKey => _byEnv.putIfAbsent(_envKey, () => {});

  /// Switch the active verdict bucket. Returns true when it
  /// actually changed (callers then refresh counts/caches). The
  /// previous bucket stays persisted untouched.
  bool setEnvironment(String envKey) {
    if (envKey.isEmpty || envKey == _envKey) return false;
    _envKey = envKey;
    _changed();
    _schedulePersist();
    return true;
  }

  final Map<String, Future<SiteHealth>> _inFlight = {};
  Timer? _persistTimer;

  /// Batch mode (v0.19): while a checkAll run is active, verdict
  /// notifies are throttled and persistence flushes in batches
  /// of [ScreeningSpeedPlan.persistBatchSize] instead of a
  /// debounce timer racing 16 concurrent workers. Readers use
  /// [healthOf] directly, so throttling only coalesces rebuilds.
  int _batchDepth = 0;
  int _dirtySincePersist = 0;
  bool _persistInFlight = false;
  bool _persistQueued = false;
  Completer<void>? _persistDone;
  DateTime _lastBatchNotify = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastStageNotify = DateTime.fromMillisecondsSinceEpoch(0);

  /// Bumps on every state change; lets the picker memo key on it
  /// instead of diffing the whole map per rebuild.
  int version = 0;

  /// Verdicts are keyed by content fingerprint (v0.16); verdicts
  /// persisted by older versions under the plain site key are
  /// still honoured as a fallback and migrate on next write.
  SiteHealth healthOf(VodSite site) =>
      _byKey[site.fingerprint] ?? _byKey[site.key] ?? SiteHealth.unknown;

  Map<String, SiteHealth> get snapshot => Map.unmodifiable(_byKey);

  bool _fresh(SiteHealth h) => h.isFresh(_now(), ttl);

  /// Whether a fresh cached verdict already answers [depth]: a
  /// quick hasContent must not block a deep upgrade, while a deep
  /// verdict (or a definitive removal) answers both.
  bool _satisfies(SiteHealth h, SiteCheckDepth depth) {
    if (!_fresh(h)) return false;
    if (depth == SiteCheckDepth.quick) return true;
    return h.depth == SiteCheckDepth.deep ||
        h.effectiveLevel == SiteHealthLevel.playable ||
        h.effectiveLevel == SiteHealthLevel.noResource;
  }

  /// Load persisted verdicts. v0.16: no age expiry — last
  /// screening's removals must still apply on this launch.
  /// v0.18 format: `{v:2, envs:{envKey:{fingerprint:verdict}}}`;
  /// the legacy flat `{fingerprint:verdict}` map loads into
  /// [defaultEnvKey] and migrates on next write.
  Future<void> load() async {
    try {
      final raw = await _loadRaw();
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      void absorb(String env, Map<dynamic, dynamic> bucket) {
        final target = _byEnv.putIfAbsent(env, () => {});
        bucket.forEach((key, value) {
          if (value is! Map) return;
          final health = SiteHealth.fromJson(value.cast<String, dynamic>());
          if (health.status != SiteHealthStatus.unknown && !health.isChecking) {
            target[key.toString()] = health;
          }
        });
      }

      final envs = decoded['envs'];
      if (decoded['v'] == 2 && envs is Map) {
        envs.forEach((env, bucket) {
          if (bucket is Map) absorb(env.toString(), bucket);
        });
      } else {
        absorb(defaultEnvKey, decoded);
      }
      if (_byEnv.values.any((b) => b.isNotEmpty)) _changed();
    } catch (_) {
      // Corrupt cache must never block startup; probing refills it.
    }
  }

  /// Check one site. Satisfying fresh verdicts and in-flight
  /// checks are reused unless [force] (explicit 测速 / restore).
  Future<SiteHealth> check(
    VodSite site, {
    bool force = false,
    SiteCheckDepth depth = SiteCheckDepth.deep,
    Duration? timeoutOverride,
  }) {
    final cached = healthOf(site);
    // v0.28.19 timeout circuit: a code-exec site that just
    // timed out is not retried for 5 minutes, even under
    // screening force — the wedged Guard thread may still be
    // running underneath and re-entry stacks native state
    // (switch/screening crash exposure). Manual browsing is
    // unaffected (it does not go through check()).
    if (isCodeExecSite(site) &&
        (cached.reason ?? '').contains('超时') &&
        cached.checkedAt != null &&
        _now().difference(cached.checkedAt!) < const Duration(minutes: 5)) {
      return Future.value(cached);
    }
    if (!force && _satisfies(cached, depth)) return Future.value(cached);
    final running = _inFlight[site.fingerprint];
    if (running != null) return running;
    final future = _runProbe(site, depth, timeoutOverride: timeoutOverride);
    _inFlight[site.fingerprint] = future;
    return future.whenComplete(() => _inFlight.remove(site.fingerprint));
  }

  Future<SiteHealth> _runProbe(
    VodSite site,
    SiteCheckDepth depth, {
    Duration? timeoutOverride,
  }) async {
    final previous = healthOf(site);
    _byKey[site.fingerprint] = SiteHealth(
      status: SiteHealthStatus.checking,
      level: previous.level,
      stage: previous.stage,
      depth: depth,
      checkedAt: _now(),
      successCount: previous.successCount,
      failCount: previous.failCount,
    );
    _changed();
    // v0.18: an explicit per-site cap (settings
    // screeningTimeoutSeconds, clamped by the caller) wins over
    // the constructor defaults for both depths.
    var cap =
        timeoutOverride ??
        (depth == SiteCheckDepth.deep ? (deepTimeout ?? timeout) : timeout);
    if (isCodeExecSite(site)) {
      // v0.28.49: floors aligned to validator budgets (was
      // 60/30s, which silently overrode every plan cap).
      final floor = depth == SiteCheckDepth.deep
          ? const Duration(seconds: 35)
          : const Duration(seconds: 12);
      if (cap < floor) cap = floor;
    }
    SiteHealth result;
    var attempt = 0;
    while (true) {
      final start = _now();
      try {
        final verdict = await probe(site, depth, (stage) {
          final current = healthOf(site);
          if (!current.isChecking || current.stage == stage) return;
          _byKey[site.fingerprint] = current.copyWith(stage: stage);
          // Stage ticks are progress cosmetics; throttle notifies
          // so a screening batch cannot rebuild the picker per stage.
          final now = _now();
          if (now.difference(_lastStageNotify).inMilliseconds >= 500) {
            _lastStageNotify = now;
            _changed();
          }
        }).timeout(cap);
        result = verdict.copyWith(
          depth: verdict.depth ?? depth,
          latencyMs:
              verdict.latencyMs ??
              (verdict.isFail ? null : _now().difference(start).inMilliseconds),
          // Service clock stamps the verdict (TTL/cache math
          // must not depend on the probe's own clock).
          checkedAt: _now(),
        );
        break;
      } catch (e) {
        if (attempt++ < failureRetries) continue;
        final kind = classifyHealthError(e);
        result = SiteHealth(
          status: kind == HealthErrorKind.definitive
              ? SiteHealthStatus.fail
              : SiteHealthStatus.partial,
          level: kind == HealthErrorKind.definitive
              ? SiteHealthLevel.noResource
              : SiteHealthLevel.pending,
          stage: SiteCheckStage.list,
          depth: depth,
          reason: e is TimeoutException
              ? '检测超时（${cap.inSeconds}s），未判定'
              : readableHealthReason(e),
          checkedAt: _now(),
        );
        break;
      }
    }
    // Tally the outcome into the success-rate history (v0.28),
    // capped so ancient history cannot outweigh recent behaviour
    // forever: at 200 samples both counters halve.
    var okc = previous.successCount;
    var fc = previous.failCount;
    final busyReason = result.reason ?? '';
    if (result.effectiveLevel == SiteHealthLevel.playable ||
        result.effectiveLevel == SiteHealthLevel.hasContent) {
      okc++;
    } else if (busyReason.contains('正忙') || busyReason.contains('排队')) {
      // Never actually executed (guard queue): not evidence
      // about the site, must not drag its success rate down.
    } else {
      fc++;
    }
    if (okc + fc > 200) {
      okc ~/= 2;
      fc ~/= 2;
    }
    result = result.copyWith(successCount: okc, failCount: fc);
    _byKey[site.fingerprint] = result;
    _byKey.remove(site.key); // migrated off the legacy key
    _changed();
    _schedulePersist();
    return result;
  }

  /// Check a batch. Deep batches run TWO-PHASE (v0.19):
  ///
  /// 1. 快速阶段： every queued site gets a quick list/categories
  ///    check at the plan's quick concurrency with a short cap.
  ///    Sites with content land as hasContent immediately — the
  ///    usable list appears long before verification finishes.
  ///    Pending （超时/403) and noResource verdicts are final for
  ///    this run: deep-walking a site that just timed out only
  ///    burns the deep budget, and 防误杀 keeps it 待测.
  /// 2. 深度验播： only hasContent sites (plus sites that already
  ///    carried a hasContent verdict, e.g. from an interrupted
  ///    run's quick phase) get the detail→resolve→probe chain at
  ///    the narrower deep concurrency, upgrading verdicts in
  ///    place (playable / hasContent未验播 / noResource).
  ///
  /// Already-playable sites are skipped even under [force]
  /// (v0.19: 已验证能播不重复验）, but still reported through
  /// [onSiteDone]/[onProgress] so checkpoint accounting in the
  /// caller completes. [onSiteDone] fires exactly once per site
  /// with its FINAL verdict — quick hasContent is deliberately
  /// not checkpointed as completed, so cancelling/killing during
  /// the deep phase resumes by deep-verifying those sites (their
  /// quick verdict persists via batched flushes) instead of
  /// treating them as done. [onProgress] counts final verdicts.
  ///
  /// Quick-depth batches stay single-phase. Cancellation stops
  /// new checks in either phase; in-flight ones finish, the rest
  /// keep their previous/quick verdict （待测/有资源）, never removed.
  Future<void> checkAll(
    Iterable<VodSite> sites, {
    bool force = false,
    SiteCheckDepth depth = SiteCheckDepth.deep,
    int? concurrencyOverride,
    Duration? timeoutOverride,
    ScreeningSpeedPlan? plan,
    void Function(int done, int total)? onProgress,
    void Function(VodSite site, SiteHealth health)? onSiteDone,
    bool Function()? isCancelled,
    bool Function()? playbackActive,
    bool dnsWarmup = true,
    // v0.28.18: deep verification of code-exec sites is
    // explicit opt-in only (picker 深度验证). Default
    // screening stops code sites at quick home-level
    // hasContent; HTTP sites still deep-verify automatically.
    bool deepCodeSites = false,
  }) async {
    final seen = <String>{};
    final deduped = <VodSite>[
      for (final site in sites)
        // 配置中心/公告 pseudo-sites carry no catalogue; screening
        // them only burns jar-serial time and skews counts.
        // v0.28.65: known SIGSEGV suspects are never executed
        // by automatic paths — checkAll backs manual 测速 too,
        // and force:true used to re-run AiNewGuanYing anyway.
        if (!isNonContentSite(site) &&
            !isKnownCrashSuspectSite(site) &&
            seen.add(site.fingerprint))
          site,
    ];
    // Playable skip (deep only): a verified site is not
    // re-walked even on 重新梳理； it still counts as done.
    final skippedPlayable = <VodSite>[];
    final queue = <VodSite>[];
    for (final site in deduped) {
      final health = healthOf(site);
      if (depth == SiteCheckDepth.deep &&
          _fresh(health) &&
          health.effectiveLevel == SiteHealthLevel.playable &&
          !health.restored) {
        if (force) skippedPlayable.add(site);
        continue;
      }
      if (force || !_satisfies(health, depth)) queue.add(site);
    }
    final total = queue.length + skippedPlayable.length;
    if (total == 0) {
      onProgress?.call(0, 0);
      return;
    }
    // Plan resolution: explicit plan > inferred from a bare
    // concurrency override (AppState's perf-capped settings
    // mirror) > constructor concurrency/deepConcurrency caps.
    final effectivePlan =
        plan ??
        (concurrencyOverride != null
            ? ScreeningSpeedPlan.inferredFromConcurrency(concurrencyOverride)
            : ScreeningSpeedPlan.inferredFromConcurrency(
                concurrency,
              ).cappedByPerf(maxQuick: concurrency, maxDeep: deepConcurrency));
    final deepCap =
        timeoutOverride ??
        (plan != null ? effectivePlan.deepTimeout : (deepTimeout ?? timeout));
    var quickCap = deepCap < effectivePlan.quickTimeout
        ? deepCap
        : effectivePlan.quickTimeout;
    if (plan == null && timeoutOverride == null && timeout < quickCap) {
      quickCap = timeout;
    }

    _batchDepth++;
    final stopwatch = Stopwatch()..start();
    final failures = ScreeningFailureCounter();
    // Last verdict counted into [failures] per site, so a deep
    // upgrade replaces (not double-counts) its quick verdict.
    final counted = <String, SiteHealth>{};
    var done = 0;
    var quickDone = 0;
    var quickTotal = 0;
    var deepDone = 0;
    var deepTotal = 0;
    var hasContentSeen = 0;
    var phase = ScreeningPhase.quick;

    // Progress publishes are throttled (v0.25): recordFinal
    // fires per site, and at 16 quick workers that rebuilt the
    // progress listeners (sources tab + picker) per verdict on
    // top of the workers' own CPU/GC load. 4/sec is plenty for
    // a progress bar; phase changes and the final publish force.
    var lastRunStatePublish = DateTime.fromMillisecondsSinceEpoch(0);
    void publishRunState({bool running = true, bool force = false}) {
      final now = _now();
      if (!force &&
          running &&
          now.difference(lastRunStatePublish).inMilliseconds < 250) {
        return;
      }
      lastRunStatePublish = now;
      final phaseTotal = phase == ScreeningPhase.quick ? quickTotal : deepTotal;
      final phaseDone = phase == ScreeningPhase.quick ? quickDone : deepDone;
      // Weighted work units for ETA: quick site = 1, deep = 3.
      // During quick, deep candidates are extrapolated from the
      // hasContent rate so far (50% before any data).
      final estimatedDeep = phase == ScreeningPhase.deep
          ? deepTotal.toDouble()
          : quickDone == 0
          ? quickTotal * 0.5 + (queue.length - quickTotal)
          : hasContentSeen / quickDone * quickTotal +
                (queue.length - quickTotal);
      final totalUnits = quickTotal + estimatedDeep * 3;
      final completedUnits = quickDone + deepDone * 3.0;
      runState.value = ScreeningRunState(
        phase: phase,
        phaseDone: phaseDone,
        phaseTotal: phaseTotal,
        done: done,
        total: total,
        speed: effectivePlan.speed,
        eta: running
            ? estimateScreeningEta(
                completedUnits: completedUnits,
                totalUnits: totalUnits,
                elapsed: stopwatch.elapsed,
              )
            : Duration.zero,
        failureCounts: failures.counts,
        running: running,
      );
    }

    void recordFinal(VodSite site, SiteHealth health) {
      failures.replace(counted[site.fingerprint], health);
      counted[site.fingerprint] = health;
      done++;
      onSiteDone?.call(site, health);
      onProgress?.call(done, total);
      publishRunState();
      _maybeBatchPersist(effectivePlan.persistBatchSize);
    }

    try {
      onProgress?.call(0, total);
      for (final site in skippedPlayable) {
        recordFinal(site, healthOf(site));
      }
      if (queue.isEmpty) return;

      // DNS pre-warm for frequent hosts, fire-and-forget: it
      // races ahead of the workers and must never delay or fail
      // the run. Requests reuse the shared keep-alive client.
      if (dnsWarmup && queue.length >= 8 && effectivePlan.dnsWarmupLimit > 0) {
        // ignore: unawaited_futures
        _warmDns(topScreeningHosts(queue, limit: effectivePlan.dnsWarmupLimit));
      }

      if (depth == SiteCheckDepth.quick) {
        quickTotal = queue.length;
        deepTotal = 0;
        publishRunState(force: true);
        await _runWorkers(
          queue,
          workers: clampScreeningConcurrency(
            concurrencyOverride ?? effectivePlan.quickConcurrency,
          ),
          isCancelled: isCancelled,
          playbackActive: playbackActive,
          deep: false,
          task: (site) async {
            final health = await check(
              site,
              force: true,
              depth: SiteCheckDepth.quick,
              timeoutOverride: timeoutOverride ?? quickCap,
            );
            quickDone++;
            recordFinal(site, health);
          },
        );
        return;
      }

      // Partition: sites already carrying hasContent (previous
      // run's quick phase / browsing) go straight to deep;
      // everything else is quick-checked first.
      final quickQueue = <VodSite>[];
      final deepQueue = <VodSite>[];
      for (final site in queue) {
        final health = healthOf(site);
        if (_fresh(health) &&
            health.effectiveLevel == SiteHealthLevel.hasContent &&
            !health.restored &&
            (deepCodeSites || !isCodeExecSite(site))) {
          deepQueue.add(site);
          counted[site.fingerprint] = health;
          failures.add(health);
          hasContentSeen++;
        } else {
          quickQueue.add(site);
        }
      }
      // Quick phase progress counts only sites it walks; direct
      // deep sites join the deep phase total below.
      quickTotal = quickQueue.length;
      quickDone = 0;
      publishRunState(force: true);
      await _runWorkers(
        quickQueue,
        workers: clampScreeningConcurrency(effectivePlan.quickConcurrency),
        isCancelled: isCancelled,
        playbackActive: playbackActive,
        deep: false,
        task: (site) async {
          final health = await check(
            site,
            force: true,
            depth: SiteCheckDepth.quick,
            timeoutOverride: quickCap,
          );
          quickDone++;
          if (health.effectiveLevel == SiteHealthLevel.hasContent &&
              (deepCodeSites || !isCodeExecSite(site))) {
            // Usable now, verified later: publish the verdict
            // (check() already stored it) but do NOT checkpoint
            // it as completed.
            hasContentSeen++;
            counted[site.fingerprint] = health;
            failures.add(health);
            deepQueue.add(site);
            publishRunState();
            _maybeBatchPersist(effectivePlan.persistBatchSize);
          } else {
            recordFinal(site, health);
          }
        },
      );

      phase = ScreeningPhase.deep;
      deepTotal = deepQueue.length;
      publishRunState(force: true);
      await _runWorkers(
        deepQueue,
        workers: clampScreeningConcurrency(effectivePlan.deepConcurrency),
        isCancelled: isCancelled,
        playbackActive: playbackActive,
        deep: true,
        task: (site) async {
          final health = await check(
            site,
            force: true,
            depth: SiteCheckDepth.deep,
            timeoutOverride: deepCap,
          );
          deepDone++;
          recordFinal(site, health);
        },
      );
    } finally {
      _batchDepth--;
      publishRunState(running: false, force: true);
      // Final flush + unthrottled notify so every verdict landed
      // in this run is durable and visible.
      _changed(force: true);
      // ignore: unawaited_futures
      flushPersistence();
    }
  }

  /// Bounded worker pool over [queue]; cancellation stops new
  /// tasks, in-flight tasks finish. Workers are capped by the
  /// queue length so a 3-site batch does not spawn 16 workers.
  Future<void> _runWorkers(
    List<VodSite> queue, {
    required int workers,
    required Future<void> Function(VodSite site) task,
    bool Function()? isCancelled,
    bool Function()? playbackActive,
    bool deep = false,
  }) async {
    if (queue.isEmpty) return;
    // Lane split (v0.28.3): code-exec sites run in a narrow
    // lane matching the guard cap (jar 1 + drpy 1); HTTP sites
    // keep full plan concurrency. Launching 12 jar sites into
    // a serial guard just manufactures queue timeouts.
    final codeQueue = queue.where(isCodeExecSite).toList();
    if (codeQueue.isNotEmpty && codeQueue.length < queue.length) {
      final httpQueue = queue.where((s) => !isCodeExecSite(s)).toList();
      await Future.wait([
        _runWorkers(
          httpQueue,
          workers: workers,
          task: task,
          isCancelled: isCancelled,
          playbackActive: playbackActive,
          deep: deep,
        ),
        _runWorkers(
          codeQueue,
          // v0.28.18: code lane 2 -> 1. Jar execution is
          // globally serial anyway; a second lane worker only
          // stacked drpy + queued jar calls against it.
          workers: 1,
          task: task,
          isCancelled: isCancelled,
          playbackActive: playbackActive,
          deep: deep,
        ),
      ]);
      return;
    }
    final effectiveWorkers = codeQueue.isNotEmpty && workers > 1 ? 1 : workers;
    var next = 0;
    var running = 0;
    Future<void> worker() async {
      while (next < queue.length) {
        if (isCancelled?.call() ?? false) return;
        // Playback mutual exclusion (v0.20): while a stream is
        // playing, only [screeningWorkerCap] workers may run;
        // the rest wait (polling, so they resume promptly when
        // playback stops and still honour cancellation).
        final cap = screeningWorkerCap(
          workers: effectiveWorkers,
          playbackActive: playbackActive?.call() ?? false,
          deep: deep,
        );
        if (running >= cap) {
          await Future<void>.delayed(const Duration(milliseconds: 300));
          continue;
        }
        running++;
        try {
          await task(queue[next++]);
        } finally {
          running--;
        }
      }
    }

    final count = effectiveWorkers.clamp(1, queue.length);
    await Future.wait([for (var i = 0; i < count; i++) worker()]);
  }

  /// Pre-resolve [hosts] with bounded parallelism; every failure
  /// is ignored (the probe itself judges dead hosts).
  Future<void> _warmDns(List<String> hosts) async {
    var next = 0;
    Future<void> worker() async {
      while (next < hosts.length) {
        final host = hosts[next++];
        try {
          await _dnsLookup(host);
        } catch (_) {
          // Warmup is best-effort only.
        }
      }
    }

    // 8 lookups at a time (v0.25; was 16): warmup races the
    // quick workers' own first requests and must not add its
    // own socket/thread burst on top of them.
    final count = hosts.length.clamp(0, 8);
    await Future.wait([for (var i = 0; i < count; i++) worker()]);
  }

  /// Batched persistence during a run (v0.19): flush every
  /// [batchSize] dirty verdicts, coalescing overlapping flushes
  /// instead of queueing a full-blob write per site.
  void _maybeBatchPersist(int batchSize) {
    if (_dirtySincePersist < batchSize) return;
    // ignore: unawaited_futures
    flushPersistence();
  }

  /// Drop a site's verdict entirely (shows as 待测）.
  void clear(VodSite site) {
    final a = _byKey.remove(site.fingerprint);
    final b = _byKey.remove(site.key);
    if (a != null || b != null) {
      _changed();
      _schedulePersist();
    }
  }

  /// Manually restore a shielded/removed site (v0.16): records a
  /// persistent restored-pending verdict, so the site stays
  /// visible across restarts until the next manual 梳理
  /// re-evaluates it. Restoring never triggers a probe by itself.
  void restore(VodSite site) {
    _byKey[site.fingerprint] = SiteHealth(
      status: SiteHealthStatus.partial,
      level: SiteHealthLevel.pending,
      reason: '已手动恢复，下次梳理时重新评估',
      checkedAt: _now(),
      restored: true,
    );
    _byKey.remove(site.key);
    _changed();
    _schedulePersist();
  }

  /// Export the active environment's verdicts for config backup
  /// (v0.16 flat shape, kept for import compatibility).
  Map<String, dynamic> exportVerdicts() => {
    for (final e in _byKey.entries)
      if (!e.value.isChecking) e.key: e.value.toJson(),
  };

  /// Export every environment bucket (v0.18).
  Map<String, dynamic> exportVerdictsByEnv() => {
    for (final env in _byEnv.entries)
      env.key: {
        for (final e in env.value.entries)
          if (!e.value.isChecking) e.key: e.value.toJson(),
      },
  };

  /// Merge verdicts exported by [exportVerdictsByEnv]; unknown
  /// shapes are ignored per-bucket.
  void importVerdictsByEnv(Map<String, dynamic> raw) {
    var changed = false;
    raw.forEach((env, bucket) {
      if (bucket is! Map) return;
      final target = _byEnv.putIfAbsent(env, () => {});
      bucket.forEach((key, value) {
        if (value is! Map) return;
        final health = SiteHealth.fromJson(value.cast<String, dynamic>());
        if (health.status == SiteHealthStatus.unknown || health.isChecking) {
          return;
        }
        target[key.toString()] = health;
        changed = true;
      });
    });
    if (changed) {
      _changed();
      _schedulePersist();
    }
  }

  /// Merge verdicts from an imported config; existing verdicts
  /// for the same fingerprint are overwritten by the import.
  void importVerdicts(Map<String, dynamic> raw) {
    var changed = false;
    raw.forEach((key, value) {
      if (value is! Map) return;
      final health = SiteHealth.fromJson(value.cast<String, dynamic>());
      if (health.status == SiteHealthStatus.unknown || health.isChecking) {
        return;
      }
      _byKey[key] = health;
      changed = true;
    });
    if (changed) {
      _changed();
      _schedulePersist();
    }
  }

  bool _incrementalRunning = false;

  /// Background incremental retest of the 待测 backlog (v0.28):
  /// one bounded quick batch, low concurrency, results cached
  /// through the normal verdict store. No-op while a screening
  /// batch or another incremental batch is running, so opening
  /// the picker repeatedly cannot stack probe storms. Returns
  /// how many sites were queued.
  Future<int> retestPendingIncrementally(
    List<VodSite> sites, {
    int limit = 32,
    Duration minAge = const Duration(hours: 1),
    bool Function()? playbackActive,
    int concurrency = 4,
  }) async {
    if (_incrementalRunning || _batchDepth > 0) return 0;
    final targets = incrementalRetestTargets(
      sites,
      healthOf: healthOf,
      now: _now(),
      limit: limit,
      minAge: minAge,
    );
    if (targets.isEmpty) return 0;
    _incrementalRunning = true;
    try {
      await checkAll(
        targets,
        force: true,
        depth: SiteCheckDepth.quick,
        // Yield to playback like manual screening (v0.28.56):
        // this background batch previously ran 4-wide even
        // while a stream was pulling.
        concurrencyOverride: screeningWorkerCap(
          workers: concurrency,
          playbackActive: playbackActive?.call() ?? false,
          deep: false,
        ),
        // Small batch: DNS pre-warm costs more than it saves.
        dnsWarmup: false,
      );
    } finally {
      _incrementalRunning = false;
    }
    return targets.length;
  }

  /// Feed a real browsing result (VOD tab home load) into the
  /// cache so auto-switching learns from actual use. A home load
  /// only proves content exists (hasContent) — it never upgrades
  /// to playable, and a single ambiguous failure only marks the
  /// site pending; removal needs definitive evidence.
  void recordResult(
    VodSite site, {
    required bool ok,
    int? latencyMs,
    String? reason,
    SiteHealthLevel? level,
    SiteCheckStage stage = SiteCheckStage.list,
  }) {
    final previous = healthOf(site);
    // A manually restored site stays restored until the next
    // manual 梳理， even if a browse attempt fails meanwhile.
    if (!ok && previous.restored) return;
    if (ok) {
      final keepPlayable =
          _fresh(previous) &&
          previous.effectiveLevel == SiteHealthLevel.playable;
      _byKey[site.fingerprint] = SiteHealth(
        status: SiteHealthStatus.ok,
        level:
            level ??
            (keepPlayable
                ? SiteHealthLevel.playable
                : SiteHealthLevel.hasContent),
        stage: stage,
        depth: (keepPlayable || level == SiteHealthLevel.playable)
            ? SiteCheckDepth.deep
            : previous.depth,
        latencyMs: latencyMs ?? previous.latencyMs,
        checkedAt: _now(),
        successCount: previous.successCount + 1,
        failCount: previous.failCount,
      );
    } else {
      final definitive =
          level == SiteHealthLevel.noResource ||
          (level == null &&
              classifyHealthError(reason ?? '') == HealthErrorKind.definitive);
      _byKey[site.fingerprint] = SiteHealth(
        status: definitive ? SiteHealthStatus.fail : SiteHealthStatus.partial,
        level:
            level ??
            (definitive ? SiteHealthLevel.noResource : SiteHealthLevel.pending),
        stage: stage,
        depth: previous.depth,
        reason: reason ?? '加载失败',
        checkedAt: _now(),
        successCount: previous.successCount,
        failCount: previous.failCount + 1,
      );
    }
    _changed();
    _schedulePersist();
  }

  /// Real playback reached first frame: strongest evidence a
  /// site plays. Screening must not contradict it — record
  /// playable so later 梳理 skips/reuses it instead of
  /// re-judging a proven site as 待测 from a queue timeout.
  void recordPlaybackSuccess(VodSite site) {
    recordResult(
      site,
      ok: true,
      level: SiteHealthLevel.playable,
      stage: SiteCheckStage.probe,
    );
  }

  void _changed({bool force = false}) {
    version++;
    // During a screening batch, coalesce rebuilds to ~5/sec:
    // 16 workers landing verdicts must not rebuild the picker
    // per site. healthOf() reads are unaffected; the batch end
    // forces a final notify.
    if (_batchDepth > 0 && !force) {
      final now = _now();
      if (now.difference(_lastBatchNotify).inMilliseconds < 200) return;
      _lastBatchNotify = now;
    }
    notifyListeners();
  }

  void _schedulePersist() {
    _dirtySincePersist++;
    if (_batchDepth > 0) {
      // Batch mode flushes by count (see _maybeBatchPersist)
      // plus a final flush; a debounce timer per verdict would
      // just race the workers.
      return;
    }
    _persistTimer?.cancel();
    _persistTimer = Timer(const Duration(milliseconds: 600), () {
      // ignore: unawaited_futures
      flushPersistence();
    });
  }

  /// Write the cache now (also the test hook for persistence).
  /// Encoded by streaming entries into a buffer instead of
  /// building a nested map-of-maps copy of every verdict first
  /// (v0.19 memory: a big source's verdicts should not exist
  /// twice). Overlapping calls coalesce: one write in flight,
  /// at most one queued re-write for verdicts that landed
  /// meanwhile.
  Future<void> flushPersistence() async {
    _persistTimer?.cancel();
    _persistTimer = null;
    if (_persistInFlight) {
      // Coalesce into the running flush, but WAIT for it
      // (v0.25): callers that persist dependent state after
      // this (the screening checkpoint) rely on verdicts
      // reaching the prefs map first.
      _persistQueued = true;
      await _persistDone?.future;
      return;
    }
    _persistInFlight = true;
    final done = _persistDone = Completer<void>();
    try {
      do {
        _persistQueued = false;
        _dirtySincePersist = 0;
        final buffer = StringBuffer('{"v":2,"envs":{');
        var firstEnv = true;
        for (final env in _byEnv.entries) {
          if (!firstEnv) buffer.write(',');
          firstEnv = false;
          buffer
            ..write(jsonEncode(env.key))
            ..write(':{');
          var first = true;
          for (final e in env.value.entries) {
            if (e.value.isChecking ||
                e.value.status == SiteHealthStatus.unknown) {
              continue;
            }
            if (!first) buffer.write(',');
            first = false;
            buffer
              ..write(jsonEncode(e.key))
              ..write(':')
              ..write(jsonEncode(e.value.toJson()));
          }
          buffer.write('}');
        }
        buffer.write('}}');
        try {
          await _saveRaw(buffer.toString());
        } catch (_) {
          // Persistence is best-effort; memory cache still serves.
        }
      } while (_persistQueued);
    } finally {
      _persistInFlight = false;
      _persistDone = null;
      if (!done.isCompleted) done.complete();
    }
  }

  @override
  void dispose() {
    _persistTimer?.cancel();
    runState.dispose();
    super.dispose();
  }
}

/// Short, user-readable failure reason from a probe error.
String readableHealthReason(Object e, {int maxLength = 48}) {
  var msg = e.toString();
  if (msg.startsWith('Exception: ')) msg = msg.substring(11);
  msg = msg.split('\n').first.trim();
  // The site clients already phrase errors for users
  // (「站点返回 HTTP 403，可换个站点试试」); keep the head of it.
  msg = msg.replaceAll('，可换个站点试试', '').replaceAll('，可换个站点', '');
  if (msg.length > maxLength) msg = '${msg.substring(0, maxLength)}…';
  return msg.isEmpty ? '加载失败' : msg;
}

/// Health tier for sorting = graded level rank when fresh
/// (playable 0 < hasContent 1 < pending 2 < noResource 3);
/// stale/checking/unknown read as pending.
int siteHealthTier(SiteHealth health, DateTime now, Duration ttl) {
  if (!health.isFresh(now, ttl) || health.restored) {
    return SiteHealthLevel.pending.index;
  }
  return health.effectiveLevel.index;
}

/// Incremental retest targets (v0.28): pending/never-checked
/// sites whose verdict is at least [minAge] old, oldest first,
/// capped at [limit]. Playable/hasContent/noResource verdicts and
/// manually restored sites are never auto-retested — a full
/// 梳理 stays a manual decision, this only chips away at the
/// 待测 backlog (1042 in the user's screenshot) a batch at a time.
List<VodSite> incrementalRetestTargets(
  List<VodSite> sites, {
  required SiteHealthLookup healthOf,
  required DateTime now,
  int limit = 32,
  Duration minAge = const Duration(hours: 1),
}) {
  final candidates = <(DateTime, int, VodSite)>[];
  for (var i = 0; i < sites.length; i++) {
    final h = healthOf(sites[i]);
    if (isKnownCrashSuspectSite(sites[i])) continue;
    if (h.restored || h.isChecking) continue;
    if (h.checkedAt != null && h.effectiveLevel != SiteHealthLevel.pending) {
      continue;
    }
    final at = h.checkedAt;
    if (at != null && now.difference(at) < minAge) continue;
    candidates.add((at ?? DateTime.fromMillisecondsSinceEpoch(0), i, sites[i]));
  }
  candidates.sort((a, b) {
    final byAge = a.$1.compareTo(b.$1);
    return byAge != 0 ? byAge : a.$2.compareTo(b.$2);
  });
  return [for (final c in candidates.take(limit)) c.$3];
}

/// Picker order: favorites first, then playable, hasContent,
/// pending, noResource; inside playable/hasContent the historical
/// success rate decides first (v0.28, no samples = neutral 0.5),
/// then latency; original order breaks remaining ties (stable).
/// Inside the favorite tier the same health order applies, so a
/// dead favorite sinks below a live one but stays pinned as a group.
List<VodSite> sortSitesByHealth(
  List<VodSite> sites, {
  required Set<String> favoriteKeys,
  required SiteHealthLookup healthOf,
  required DateTime now,
  Duration ttl = const Duration(hours: 6),
}) {
  // Decorate-sort-undecorate (v0.28.36): healthOf() hashes the
  // site fingerprint; calling it inside the comparator repeated
  // that O(n log n) times per picker build. Compute every sort
  // key once per site instead.
  final decorated = [
    for (var i = 0; i < sites.length; i++)
      (
        index: i,
        site: sites[i],
        nonContent:
            isNonContentSite(sites[i]) && !favoriteKeys.contains(sites[i].key)
            ? 1
            : 0,
        favorite: favoriteKeys.contains(sites[i].key) ? 0 : 1,
        tier: siteHealthTier(healthOf(sites[i]), now, ttl),
        rate: healthOf(sites[i]).successRate ?? 0.5,
        latency: healthOf(sites[i]).latencyMs ?? 1 << 30,
      ),
  ];
  decorated.sort((a, b) {
    if (a.nonContent != b.nonContent) {
      return a.nonContent.compareTo(b.nonContent);
    }
    if (a.favorite != b.favorite) return a.favorite.compareTo(b.favorite);
    if (a.tier != b.tier) return a.tier.compareTo(b.tier);
    if (a.tier <= SiteHealthLevel.hasContent.index) {
      final byRate = b.rate.compareTo(a.rate);
      if (byRate != 0) return byRate;
      if (a.latency != b.latency) return a.latency.compareTo(b.latency);
    }
    return a.index.compareTo(b.index);
  });
  return [for (final e in decorated) e.site];
}

/// Auto-switch candidates after the current site failed: fresh
/// playable first (fastest first), then hasContent, then pending
/// in the caller's order. Fresh noResource sites and [excludeKeys]
/// (already tried) are never retried automatically.
List<VodSite> fallbackCandidates(
  List<VodSite> sites, {
  required Set<String> excludeKeys,
  required SiteHealthLookup healthOf,
  required DateTime now,
  Duration ttl = const Duration(hours: 6),
  int limit = 3,
}) {
  final buckets = <int, List<VodSite>>{
    for (var i = 0; i < SiteHealthLevel.noResource.index; i++) i: [],
  };
  for (final site in sites) {
    if (excludeKeys.contains(site.key)) continue;
    if (isNonContentSite(site)) continue; // 配置中心/公告 never auto
    if (isKnownCrashSuspectSite(site)) continue; // SIGSEGV suspect
    // changeable tri-state (v0.28.13): config-locked (0) and
    // user-closed (2) sites are never auto-switch targets.
    if (!site.isChangeable) continue;
    final tier = siteHealthTier(healthOf(site), now, ttl);
    // Recently-failed pending sites cool down (v0.28.12): the
    // chain used to hop straight back into a site that failed
    // minutes ago.
    if (tier == 2) {
      final h = healthOf(site);
      final at = h.checkedAt;
      if (h.failCount > 0 &&
          at != null &&
          now.difference(at) < const Duration(minutes: 10)) {
        continue;
      }
    }
    buckets[tier]?.add(site); // noResource: skipped
  }
  for (final tier in [0, 1]) {
    // Decorated (v0.28.36): one healthOf per site, not per compare.
    final decorated =
        [
          for (var i = 0; i < buckets[tier]!.length; i++)
            (
              index: i,
              site: buckets[tier]![i],
              rate: healthOf(buckets[tier]![i]).successRate ?? 0.5,
              latency: healthOf(buckets[tier]![i]).latencyMs ?? 1 << 30,
            ),
        ]..sort((a, b) {
          final byRate = b.rate.compareTo(a.rate);
          if (byRate != 0) return byRate;
          final byLatency = a.latency.compareTo(b.latency);
          return byLatency != 0 ? byLatency : a.index.compareTo(b.index);
        });
    buckets[tier]!.setAll(0, [for (final e in decorated) e.site]);
  }
  // Verified sites exist: never gamble on pending (v0.28.12).
  final verified = [...buckets[0]!, ...buckets[1]!];
  return (verified.isNotEmpty ? verified : buckets[2]!).take(limit).toList();
}

/// Background screening progress for one refreshed source
/// （手动梳理， deep content-level checks + live-entry
/// sampling): playable = full chain verified, hasContent =
/// resource present but playback unproven, removed = noResource
/// (shielded), pending = not yet judged (still shown, demoted +
/// tagged 待测 — never removed untested).
class SiteScreeningProgress {
  const SiteScreeningProgress({
    this.sourceId = '',
    required this.sourceName,
    required this.done,
    required this.total,
    required this.kept,
    required this.removed,
    required this.pending,
    required this.running,
    this.cancelled = false,
    this.playable = 0,
    this.hasContent = 0,
    this.liveSampled = 0,
    this.liveDead = 0,
    this.failureCounts = const {},
    this.resumable = false,
    this.phase,
    this.eta,
  });

  final String sourceId;
  final String sourceName;
  final int done;
  final int total;

  /// playable + hasContent.
  final int kept;
  final int removed;
  final int pending;
  final bool running;
  final bool cancelled;
  final int playable;
  final int hasContent;

  /// Live entries sampled for stream probing in this run, and how
  /// many were definitively dead (written back to entry health).
  final int liveSampled;
  final int liveDead;

  /// 失败分类计数 (v0.18), shown beside the progress.
  final Map<ScreeningFailureCategory, int> failureCounts;

  /// An interrupted run restored from its checkpoint: done/total
  /// already landed and 断点续梳 can pick up the rest.
  final bool resumable;

  /// Two-phase run state (v0.19), when the caller wires it from
  /// [SiteHealthService.runState]. Null keeps the legacy label.
  final ScreeningPhase? phase;
  final Duration? eta;

  int get failureTotal => failureCounts.values.fold(0, (a, b) => a + b);

  String get failureLabel => screeningFailureLabel(failureCounts);

  String get _liveSuffix =>
      liveSampled > 0 ? ' · 直播抽样 $liveSampled 条死 $liveDead' : '';

  String get _failureSuffix => failureLabel.isEmpty ? '' : ' · $failureLabel';

  String get label {
    if (resumable && !running) {
      return '梳理中断：已完成 $done/$total，可断点续梳$_failureSuffix';
    }
    if (running) {
      final breakdown = playable + hasContent + removed > 0
          ? ' · 能播 $playable · 有资源 $hasContent · 无资源 $removed'
          : '';
      final phaseSuffix = phase == null ? '' : ' · ${phase!.label}';
      final etaText = formatScreeningEta(eta);
      final etaSuffix = etaText.isEmpty ? '' : ' · 预计还需$etaText';
      return '正在梳理站点 $done/$total$phaseSuffix$breakdown'
          '$etaSuffix$_failureSuffix';
    }
    return '${cancelled ? '梳理已取消（已完成部分已保存）' : '梳理完成'}：'
        '能播 $playable · 有资源未验播 $hasContent · '
        '无资源剔除 $removed · 待测 $pending$_liveSuffix$_failureSuffix';
  }
}

/// Persisted summary of the last manual 梳理 of one source
/// (v0.16): shown on the subscription card / picker so the user
/// sees when screening last ran and what it decided, without
/// re-running it. Stored per source id in SharedPreferences by
/// AppState; included in config export/import.
class ScreeningRecord {
  const ScreeningRecord({
    required this.sourceId,
    required this.at,
    required this.playable,
    required this.hasContent,
    required this.removed,
    required this.pending,
    this.cancelled = false,
    this.failureCounts = const {},
    this.envKey = '',
  });

  final String sourceId;
  final DateTime at;
  final int playable;
  final int hasContent;
  final int removed;
  final int pending;
  final bool cancelled;

  /// 失败分类计数 at finish time (v0.18).
  final Map<ScreeningFailureCategory, int> failureCounts;

  /// Network environment the run measured (v0.18), '' for legacy.
  final String envKey;

  int get failureTotal => failureCounts.values.fold(0, (a, b) => a + b);

  String get summary {
    final failures = screeningFailureLabel(failureCounts);
    return '能播 $playable · 有资源 $hasContent · 剔除 $removed · 待测 $pending'
        '${failures.isEmpty ? '' : ' · $failures'}'
        '${envKey.isEmpty ? '' : '（${screeningEnvLabel(envKey)}）'}'
        '${cancelled ? '（已取消）' : ''}';
  }

  String get timeLabel {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${at.month}/${at.day} ${two(at.hour)}:${two(at.minute)}';
  }

  Map<String, dynamic> toJson() => {
    'sourceId': sourceId,
    'at': at.millisecondsSinceEpoch,
    'playable': playable,
    'hasContent': hasContent,
    'removed': removed,
    'pending': pending,
    if (cancelled) 'cancelled': true,
    if (failureCounts.isNotEmpty)
      'failures': {for (final e in failureCounts.entries) e.key.name: e.value},
    if (envKey.isNotEmpty) 'env': envKey,
  };

  factory ScreeningRecord.fromJson(Map<String, dynamic> j) => ScreeningRecord(
    sourceId: j['sourceId']?.toString() ?? '',
    at: j['at'] is num
        ? DateTime.fromMillisecondsSinceEpoch((j['at'] as num).toInt())
        : DateTime.fromMillisecondsSinceEpoch(0),
    playable: (j['playable'] as num?)?.toInt() ?? 0,
    hasContent: (j['hasContent'] as num?)?.toInt() ?? 0,
    removed: (j['removed'] as num?)?.toInt() ?? 0,
    pending: (j['pending'] as num?)?.toInt() ?? 0,
    cancelled: j['cancelled'] == true,
    failureCounts: _failureCountsFromJson(j['failures']),
    envKey: j['env']?.toString() ?? '',
  );
}

Map<ScreeningFailureCategory, int> _failureCountsFromJson(Object? raw) {
  if (raw is! Map) return const {};
  final counts = <ScreeningFailureCategory, int>{};
  raw.forEach((key, value) {
    final category = ScreeningFailureCategory.values
        .where((c) => c.name == key)
        .firstOrNull;
    final count = (value as num?)?.toInt() ?? 0;
    if (category != null && count > 0) counts[category] = count;
  });
  return counts;
}

/// Persisted in-progress screening state for one source (v0.18):
/// the queue's site fingerprints plus which of them already
/// landed, so backgrounding / process death loses nothing
/// already measured and 断点续梳 only walks the remainder.
/// Cleared when a run finishes; kept (with the summary record)
/// when cancelled or interrupted.
///
/// v0.25 slim format: the checkpoint no longer duplicates every
/// completed verdict. Verdicts already persist separately
/// (SiteHealthService.flushPersistence, flushed BEFORE the
/// checkpoint in the same save — same SharedPreferences file,
/// so a checkpoint that reached disk implies its verdicts did).
/// The old format re-encoded queue + all verdicts (~200KB+ for
/// 1331 sites, nested-map copy + JSON string + platform-channel
/// copy) every second of a run, on top of the verdict flush
/// doing the same; the slim form is queue + done fingerprints
/// + failure counts (~1/4 the bytes) and streams into a buffer
/// via [encodeScreeningCheckpoints]. Legacy checkpoints with a
/// `completed` verdict map still load (their verdicts are kept
/// in [completed] for the resume merge); a v0.24 build reading
/// a slim checkpoint sees done=0 and simply re-walks — safe.
///
/// Reliability edge: if the process dies after the checkpoint
/// write but the verdict flush was lost, a done site keeps its
/// previous/quick verdict （待测/有资源， never removed) and the
/// next normal 梳理 re-checks it. 防误杀 holds either way.
class ScreeningCheckpoint {
  ScreeningCheckpoint({
    required this.sourceId,
    required this.queueFingerprints,
    Map<String, SiteHealth>? completed,
    Set<String>? completedFingerprints,
    Map<ScreeningFailureCategory, int>? failureCounts,
    required this.updatedAt,
    this.envKey = '',
  }) : completed = completed ?? {},
       completedFingerprints = {...?completedFingerprints, ...?completed?.keys},
       // Derive from in-memory verdicts when counts were not
       // supplied (legacy construction / resume merge).
       _failureCounts = failureCounts != null
           ? {...failureCounts}
           : _deriveFailureCounts(completed);

  final String sourceId;

  /// Fingerprints queued for this run, in walk order.
  final List<String> queueFingerprints;

  /// fingerprint → verdict for sites measured this run, in
  /// memory (and from legacy persisted checkpoints). Not
  /// written by [toJson] anymore — see class doc.
  final Map<String, SiteHealth> completed;

  /// Every fingerprint already measured this run (superset of
  /// [completed] keys after a slim-format reload).
  final Set<String> completedFingerprints;

  final Map<ScreeningFailureCategory, int> _failureCounts;

  DateTime updatedAt;
  final String envKey;

  int get done => completedFingerprints.length;
  int get total => queueFingerprints.length;
  bool get isComplete => done >= total;

  bool isDone(String fingerprint) =>
      completedFingerprints.contains(fingerprint);

  /// Failure-category counts for the landed verdicts. Tracked
  /// incrementally by [recordCompleted] and persisted in the
  /// slim format; legacy checkpoints derive them from
  /// [completed] on load.
  Map<ScreeningFailureCategory, int> get failureCounts =>
      Map.unmodifiable(_failureCounts);

  static Map<ScreeningFailureCategory, int> _deriveFailureCounts(
    Map<String, SiteHealth>? completed,
  ) {
    final counter = ScreeningFailureCounter();
    for (final health in completed?.values ?? const <SiteHealth>[]) {
      counter.add(health);
    }
    return {...counter.counts};
  }

  /// Record one landed verdict in place — O(1). (The old
  /// withCompleted copied the whole completed map per site:
  /// O(n²) entry copies + GC churn over a 1331-site run.)
  /// Re-recording the same fingerprint replaces its failure
  /// bucket instead of double-counting.
  void recordCompleted(
    String fingerprint,
    SiteHealth health, {
    required DateTime at,
  }) {
    final previous = completed[fingerprint];
    if (previous != null && isScreeningFailure(previous)) {
      final cat = classifyScreeningFailure(previous);
      final next = (_failureCounts[cat] ?? 0) - 1;
      if (next <= 0) {
        _failureCounts.remove(cat);
      } else {
        _failureCounts[cat] = next;
      }
    }
    completed[fingerprint] = health;
    completedFingerprints.add(fingerprint);
    if (isScreeningFailure(health)) {
      final cat = classifyScreeningFailure(health);
      _failureCounts[cat] = (_failureCounts[cat] ?? 0) + 1;
    }
    updatedAt = at;
  }

  /// Copy with one more completed verdict (kept for callers
  /// that treat checkpoints immutably; the screening loop uses
  /// [recordCompleted]).
  ScreeningCheckpoint withCompleted(
    String fingerprint,
    SiteHealth health, {
    required DateTime at,
  }) {
    final copy = ScreeningCheckpoint(
      sourceId: sourceId,
      queueFingerprints: queueFingerprints,
      completed: {...completed},
      completedFingerprints: {...completedFingerprints},
      failureCounts: _failureCounts,
      updatedAt: updatedAt,
      envKey: envKey,
    );
    copy.recordCompleted(fingerprint, health, at: at);
    return copy;
  }

  Map<String, dynamic> toJson() => {
    'v': 2,
    'sourceId': sourceId,
    'queue': queueFingerprints,
    'done': completedFingerprints.toList(),
    if (_failureCounts.isNotEmpty)
      'failures': {for (final e in _failureCounts.entries) e.key.name: e.value},
    'at': updatedAt.millisecondsSinceEpoch,
    if (envKey.isNotEmpty) 'env': envKey,
  };

  factory ScreeningCheckpoint.fromJson(Map<String, dynamic> j) {
    final completed = <String, SiteHealth>{};
    final rawCompleted = j['completed'];
    if (rawCompleted is Map) {
      rawCompleted.forEach((key, value) {
        if (value is Map) {
          completed[key.toString()] = SiteHealth.fromJson(
            value.cast<String, dynamic>(),
          );
        }
      });
    }
    final done = <String>{
      for (final e in (j['done'] as List? ?? const [])) e.toString(),
      ...completed.keys,
    };
    // Slim format persists the counts; legacy derives them.
    var failures = _failureCountsFromJson(j['failures']);
    if (failures.isEmpty && completed.isNotEmpty) {
      final counter = ScreeningFailureCounter();
      for (final health in completed.values) {
        counter.add(health);
      }
      failures = counter.counts;
    }
    return ScreeningCheckpoint(
      sourceId: j['sourceId']?.toString() ?? '',
      queueFingerprints: [
        for (final e in (j['queue'] as List? ?? const [])) e.toString(),
      ],
      completed: completed,
      completedFingerprints: done,
      failureCounts: failures,
      updatedAt: j['at'] is num
          ? DateTime.fromMillisecondsSinceEpoch((j['at'] as num).toInt())
          : DateTime.fromMillisecondsSinceEpoch(0),
      envKey: j['env']?.toString() ?? '',
    );
  }
}

/// Stream-encode the checkpoint map for SharedPreferences
/// (v0.25): writes straight into a buffer instead of building
/// a nested map-of-maps/lists copy of every checkpoint first,
/// so a mid-run save holds one string, not three copies of the
/// same fingerprints. Output shape matches
/// `{sourceId: checkpoint.toJson()}` and loads through the
/// existing fromJson path.
String encodeScreeningCheckpoints(
  Map<String, ScreeningCheckpoint> checkpoints,
) {
  final b = StringBuffer('{');
  var firstSource = true;
  for (final e in checkpoints.entries) {
    if (!firstSource) b.write(',');
    firstSource = false;
    final cp = e.value;
    b
      ..write(jsonEncode(e.key))
      ..write(':{"v":2,"sourceId":')
      ..write(jsonEncode(cp.sourceId))
      ..write(',"queue":[');
    var first = true;
    for (final fp in cp.queueFingerprints) {
      if (!first) b.write(',');
      first = false;
      b.write(jsonEncode(fp));
    }
    b.write('],"done":[');
    first = true;
    for (final fp in cp.completedFingerprints) {
      if (!first) b.write(',');
      first = false;
      b.write(jsonEncode(fp));
    }
    b.write(']');
    final failures = cp.failureCounts;
    if (failures.isNotEmpty) {
      b.write(',"failures":{');
      first = true;
      for (final f in failures.entries) {
        if (!first) b.write(',');
        first = false;
        b
          ..write(jsonEncode(f.key.name))
          ..write(':${f.value}');
      }
      b.write('}');
    }
    b.write(',"at":${cp.updatedAt.millisecondsSinceEpoch}');
    if (cp.envKey.isNotEmpty) {
      b
        ..write(',"env":')
        ..write(jsonEncode(cp.envKey));
    }
    b.write('}');
  }
  b.write('}');
  return b.toString();
}
