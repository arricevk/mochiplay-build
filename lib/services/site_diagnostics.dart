import '../models.dart';

/// Site diagnostics report (v0.15): a plain-text summary the user can
/// copy/save and hand to whoever helps debug 「源都播不了」 — site
/// counts by kind, health/latency stats, recent playback-failure
/// stages, and jar missing class/method names extracted from the
/// error log.
///
/// Privacy: counts and class names only. Site names, URLs, keys and
/// credentials are never included, and the raw error log is not
/// embedded (it may contain stream URLs).
/// A site removed/blocked by automatic filtering, with the reason.
/// Supplied by the caller (the filtering logic lives elsewhere);
/// diagnostics only lists them. Name + reason only, never the URL.
class FilteredSiteInfo {
  const FilteredSiteInfo({
    required this.name,
    required this.reason,
    this.kindLabel = '',
  });

  final String name;
  final String reason;
  final String kindLabel;
}

class SiteDiagnostics {
  /// Build the report. All inputs are parameters so this is pure and
  /// unit-testable; settings_page wires AppState/ErrorLog/AppInfo in.
  ///
  /// - [sites]: every configured site (AppState.allSites).
  /// - [supportedCount]: sites browsable right now
  ///   (AppState.supportedSites.length); null = unknown.
  /// - [parseCount]: user-configured parses interfaces.
  /// - [health]: entry/channel latency map (id → ms, -1 = dead),
  ///   AppState.health. Null/empty = no health data yet; the section
  ///   says so instead of inventing numbers. (Interface reserved for
  ///   a future per-site health map with the same shape.)
  /// - [playbackFailureStages]: stage label → count this session
  ///   (PlaybackFallbackStats.failureSnapshot); counts found in
  ///   [errorLogText] from previous sessions are merged in.
  /// - [errorLogText]: ErrorLog.read() output, mined for jar missing
  ///   class/method names and past playback-failure stages.
  /// - [filteredSites]: sites automatic filtering removed/blocked,
  ///   with reasons. Wiring point: whoever owns the filter state
  ///   passes its list here (settings_page currently passes none —
  ///   see the recovery note in the report).
  static String buildReport({
    required List<VodSite> sites,
    required String appVersion,
    int? supportedCount,
    int parseCount = 0,
    List<FilteredSiteInfo> filteredSites = const [],
    Map<String, int>? health,
    Map<String, int> playbackFailureStages = const {},
    Map<String, int> playbackSuccessStages = const {},
    String errorLogText = '',
    DateTime? now,
  }) {
    final b = StringBuffer();
    final at = now ?? DateTime.now();
    b.writeln('MochiPlay 站点诊断报告');
    b.writeln('生成时间：${at.toIso8601String()}');
    b.writeln('App 版本：$appVersion');
    b.writeln('（本报告只含统计与类名，不含站点地址、账号或凭据）');
    b.writeln();

    // --- Sites ---------------------------------------------------
    b.writeln('【站点】');
    b.writeln('站点总数：${sites.length}');
    if (supportedCount != null) {
      b.writeln('当前可用：$supportedCount');
      b.writeln('不可用（jar 未授权/未知类型等）：${sites.length - supportedCount}');
    }
    final byKind = <SiteKind, int>{};
    for (final s in sites) {
      byKind[s.kind] = (byKind[s.kind] ?? 0) + 1;
    }
    if (sites.isEmpty) {
      b.writeln('类型分布：无站点（请先添加订阅源并刷新）');
    } else {
      final parts = [
        for (final kind in SiteKind.values)
          if ((byKind[kind] ?? 0) > 0)
            '${_kindName(kind)}(${kind.name}) ${byKind[kind]}',
      ];
      b.writeln('类型分布：${parts.join('，')}');
    }
    final searchable = sites.where((s) => s.searchable).length;
    final jarWithUrl = sites
        .where((s) => s.kind == SiteKind.jar && s.jarUrl.isNotEmpty)
        .length;
    final jarNoUrl = sites
        .where((s) => s.kind == SiteKind.jar && s.jarUrl.isEmpty)
        .length;
    b.writeln('可搜索站点：$searchable');
    if (jarWithUrl + jarNoUrl > 0) {
      b.writeln('jar 站点：带 jar 地址 $jarWithUrl，无 jar 地址 $jarNoUrl');
    }
    b.writeln('解析接口（parses）：$parseCount 个');
    b.writeln();

    // --- Filtered / blocked sites --------------------------------
    b.writeln('【被筛选剔除/屏蔽的站点】');
    if (filteredSites.isEmpty) {
      b.writeln('无（或筛选状态未接入诊断，清单为空）');
    } else {
      b.writeln('共 ${filteredSites.length} 个：');
      for (final f in filteredSites) {
        final kind = f.kindLabel.isEmpty ? '' : '（${f.kindLabel}）';
        b.writeln('- ${f.name}$kind：${f.reason}');
      }
    }
    b.writeln('恢复入口：站点选择器的「已屏蔽」区可逐个恢复被屏蔽站点。');
    b.writeln();

    // --- Health --------------------------------------------------
    b.writeln('【健康度】');
    if (health == null || health.isEmpty) {
      b.writeln('暂无健康度数据（尚未测速，或当前版本未采集站点级健康度）');
    } else {
      final dead = health.values.where((v) => v < 0).length;
      final alive = health.values.where((v) => v >= 0).toList()..sort();
      b.writeln('已测条目：${health.length}，不可达：$dead，可达：${alive.length}');
      if (alive.isNotEmpty) {
        final avg = alive.reduce((a, c) => a + c) ~/ alive.length;
        final median = alive[alive.length ~/ 2];
        final fast = alive.where((v) => v < 500).length;
        final mid = alive.where((v) => v >= 500 && v < 2000).length;
        final slow = alive.where((v) => v >= 2000).length;
        b.writeln(
          '延迟：平均 ${avg}ms，中位 ${median}ms，最快 ${alive.first}ms，'
          '最慢 ${alive.last}ms',
        );
        b.writeln('延迟分布：<500ms $fast，500–2000ms $mid，≥2000ms $slow');
      }
    }
    b.writeln();

    // --- Playback failures ---------------------------------------
    b.writeln('【播放失败阶段】');
    final failures = {...playbackFailureStages};
    extractFailureStages(errorLogText).forEach((stage, count) {
      failures[stage] = (failures[stage] ?? 0) + count;
    });
    if (failures.isEmpty) {
      b.writeln('暂无播放失败记录（本次运行与错误日志中均无）');
    } else {
      final sorted = failures.entries.toList()
        ..sort((a, c) => c.value.compareTo(a.value));
      for (final e in sorted) {
        b.writeln('${e.key}：失败 ${e.value} 次');
      }
    }
    if (playbackSuccessStages.isNotEmpty) {
      final sorted = playbackSuccessStages.entries.toList()
        ..sort((a, c) => c.value.compareTo(a.value));
      b.writeln(
        '本次运行解析成功：${sorted.map((e) => '${e.key} ${e.value} 次').join('，')}',
      );
    }
    b.writeln();

    // --- Previous process exit (v0.25) ----------------------------
    // ApplicationExitInfo entries the native side appends to the
    // error log on the launch after a crash/LMK/ANR. Previously
    // they only existed in the raw error log, so a copied
    // diagnostic report after a 梳理闪退 showed no exit reason.
    b.writeln();
    b.writeln('【上次进程退出】');
    final exits = extractPreviousExits(errorLogText);
    if (exits.isEmpty) {
      b.writeln('错误日志中无异常退出记录（低内存/原生崩溃/ANR 等）');
    } else {
      for (final exit in exits) {
        b.writeln('- $exit');
      }
    }

    // --- Jar missing classes/methods -----------------------------
    b.writeln();
    b.writeln('【jar 缺失类/方法】');
    final missing = extractJarMissing(errorLogText);
    if (missing.isEmpty) {
      b.writeln('错误日志中未发现 jar 缺失类/方法记录');
    } else {
      final sorted = missing.entries.toList()
        ..sort((a, c) => c.value.compareTo(a.value));
      for (final e in sorted.take(30)) {
        b.writeln('${e.key} ×${e.value}');
      }
      if (sorted.length > 30) {
        b.writeln('…另有 ${sorted.length - 30} 项未列出');
      }
    }
    return b.toString().trimRight();
  }

  static String _kindName(SiteKind kind) => switch (kind) {
    SiteKind.maccmsJson => '采集JSON',
    SiteKind.maccmsXml => '采集XML',
    SiteKind.remote => '远程协议',
    SiteKind.xpath => 'XPath',
    SiteKind.drpy => 'JS规则',
    SiteKind.collectProbe => '采集探测',
    SiteKind.jar => 'jar',
    SiteKind.unknown => '未知',
  };

  /// Stage labels the player writes into ErrorLog as `stage=<label>`
  /// on final playback give-up (see player_page). Kept in sync with
  /// FallbackStageLabel by string value to avoid an import cycle of
  /// concerns — diagnostics only mines text.
  static const knownStageLabels = [
    '直链',
    '站点解析',
    '解析接口',
    '抓页提取',
    'WebView嗅探',
    '备用线路',
    '跨站兜底',
    '打开失败',
  ];

  /// Count `stage=<label>` markers in error-log text.
  static Map<String, int> extractFailureStages(String logText) {
    final counts = <String, int>{};
    for (final m in RegExp(r'stage=([^\s；;，,]+)').allMatches(logText)) {
      final label = m.group(1)!;
      if (!knownStageLabels.contains(label)) continue;
      counts[label] = (counts[label] ?? 0) + 1;
    }
    return counts;
  }

  /// Previous-process exit lines mined from the error log
  /// (v0.25): the native side writes
  /// `PreviousExit: 上次进程退出：LOW_MEMORY（系统低内存杀进程） 时间=…
  /// 进程=… pid=… status=… 重要性=… 描述=…`. Only the reason +
  /// time are surfaced (pid/description may carry noise or
  /// paths); newest last in the log, report shows the latest
  /// [limit] in log order.
  static List<String> extractPreviousExits(String logText, {int limit = 5}) {
    final exits = <String>[];
    final pattern = RegExp(
      r'上次进程退出：([^\s]+(?:（[^）]*）)?)(?:\s+时间=(.+?))?\s+进程=',
    );
    for (final m in pattern.allMatches(logText)) {
      final reason = m.group(1)!.trim();
      final at = m.group(2)?.trim() ?? '';
      exits.add(at.isEmpty ? reason : '$reason · $at');
    }
    return exits.length <= limit ? exits : exits.sublist(exits.length - limit);
  }

  /// Extract jar/spider missing class and method names from error
  /// log text, with occurrence counts. Covers the usual JVM shapes:
  /// ClassNotFoundException / NoClassDefFoundError (dotted or
  /// slash-separated), NoSuchMethodError / NoSuchFieldError, and
  /// `csp_Xxx` spider classes reported as not found.
  static Map<String, int> extractJarMissing(String logText) {
    final counts = <String, int>{};
    void add(String kind, String name) {
      final cleaned = name.replaceAll('/', '.').trim();
      if (cleaned.isEmpty) return;
      final key = '$kind $cleaned';
      counts[key] = (counts[key] ?? 0) + 1;
    }

    for (final m in RegExp(
      r'(?:ClassNotFoundException|NoClassDefFoundError)[:\s]+([\w.$/]+)',
    ).allMatches(logText)) {
      add('缺失类', m.group(1)!);
    }
    for (final m in RegExp(
      r'NoSuchMethodError[:\s]+(?:[\w.$/]+\.)?(\w+)\s*\(',
    ).allMatches(logText)) {
      add('缺失方法', m.group(1)!);
    }
    for (final m in RegExp(
      r'NoSuchFieldError[:\s]+(?:[\w.$/]+\.)?(\w+)',
    ).allMatches(logText)) {
      add('缺失字段', m.group(1)!);
    }
    // Spider classes the native loader could not find, phrased in
    // Chinese by SpiderJarService/native side.
    for (final m in RegExp(
      r'(csp_\w+)[^\n]{0,24}(?:找不到|不存在|未找到|not found)',
      caseSensitive: false,
    ).allMatches(logText)) {
      add('缺失类', m.group(1)!);
    }
    return counts;
  }
}
