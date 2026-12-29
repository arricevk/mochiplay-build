import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../settings.dart';
import '../theme.dart';
import '../services/app_info.dart';
import '../services/error_log.dart';
import '../services/hls_proxy.dart';
import '../services/perf_profile.dart';
import '../services/playback_fallback.dart';
import '../services/site_engine.dart';
import '../services/site_health.dart' show ScreeningSpeedPlan;
import '../services/site_diagnostics.dart';
import '../services/spider_jar.dart';
import '../widgets/glass.dart';
import 'cloud_page.dart';
import 'pan_self_check_page.dart';
import 'webdav_page.dart';

/// Appearance / filter / network / playback / backup settings.
class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final s = state.settings;
    void update(AppSettings next) => state.updateSettings(next);

    return Scaffold(
      body: MochiBackground(
        child: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 32),
            children: [
              Row(
                children: [
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 36,
                      height: 36,
                    ),
                    icon: const Icon(Icons.arrow_back_rounded, size: 22),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                  const Expanded(
                    child: Text(
                      '设置',
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 5),
              _section(context, '外观', [
                _label('主题风格（全 App）'),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final (style, title, sub) in [
                      (ThemeStyle.cute, 'Netflix经典', '纯黑底 · 红色强调'),
                      (ThemeStyle.glass, '深黑影院', '深黑底 · 红色强调'),
                      (ThemeStyle.crystal, '炭黑', '炭黑底 · 红色强调'),
                      (ThemeStyle.spring, '影院黑', '近黑底 · 红色强调'),
                    ])
                      SizedBox(
                        width: (MediaQuery.of(context).size.width - 56) / 2,
                        child: _styleCard(
                          context,
                          title: title,
                          subtitle: sub,
                          selected: s.themeStyle == style,
                          onTap: () => update(s.copyWith(themeStyle: style)),
                        ),
                      ),
                  ],
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('深色模式'),
                  value: s.darkMode,
                  onChanged: (v) => update(s.copyWith(darkMode: v)),
                ),
                _label('主色调'),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  children: [
                    for (var i = 0; i < AppSettings.accents.length; i++)
                      GestureDetector(
                        onTap: () => update(s.copyWith(accentIndex: i)),
                        child: Column(
                          children: [
                            Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: LinearGradient(
                                  colors: [
                                    AppSettings.accents[i].$2,
                                    AppSettings.accents[i].$3,
                                  ],
                                ),
                                border: Border.all(
                                  color: s.accentIndex == i
                                      ? Theme.of(context).colorScheme.onSurface
                                      : Colors.transparent,
                                  width: 2.5,
                                ),
                              ),
                              child: s.accentIndex == i
                                  ? const Icon(
                                      Icons.check_rounded,
                                      color: Colors.white,
                                    )
                                  : null,
                            ),
                            const SizedBox(height: 3),
                            Text(
                              AppSettings.accents[i].$1,
                              style: const TextStyle(fontSize: 11),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
                _slider(
                  label: '圆角大小',
                  value: s.radiusScale,
                  min: 0.4,
                  max: 1.8,
                  display: s.radiusScale.toStringAsFixed(1),
                  onChanged: (v) => update(s.copyWith(radiusScale: v)),
                ),
                _fontScaleControl(context, s, update),
                _slider(
                  label: '背景透明度（通透风）',
                  value: s.bgOpacity,
                  min: 0.2,
                  max: 0.9,
                  display: s.bgOpacity.toStringAsFixed(2),
                  onChanged: (v) => update(s.copyWith(bgOpacity: v)),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.wallpaper_rounded),
                  title: const Text('背景图片'),
                  subtitle: const Text('入口已预留，后续版本支持从相册选择'),
                  trailing: const Text('即将支持'),
                ),
              ]),
              _section(context, '内容过滤', [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    '内容过滤模式',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800),
                  ),
                  subtitle: Text(
                    s.filterEnabled ? '已开启：隐藏含敏感词的标题与分组' : '已关闭：显示全部内容',
                  ),
                  value: s.filterEnabled,
                  onChanged: (v) => update(s.copyWith(filterEnabled: v)),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.block_rounded),
                  title: const Text('自定义过滤词'),
                  subtitle: Text(
                    s.customFilterWords.isEmpty
                        ? '未添加（内置词表始终生效）'
                        : s.customFilterWords.join('、'),
                  ),
                  trailing: const Icon(Icons.edit_rounded),
                  onTap: () => _editFilterWords(context, state),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('隐藏失效频道'),
                  subtitle: const Text('测速后标记为失效的频道不再显示'),
                  value: s.hideDeadChannels,
                  onChanged: (v) => update(s.copyWith(hideDeadChannels: v)),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('同名聚合'),
                  subtitle: const Text('首页/点播把同名条目合并成一张卡片，点开选源'),
                  value: s.aggregateByTitle,
                  onChanged: (v) => update(s.copyWith(aggregateByTitle: v)),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('隐藏无海报/失效源条目'),
                  subtitle: const Text('没有海报图、或来自已判定失效站点的条目不显示'),
                  value: s.hideNoPosterOrDead,
                  onChanged: (v) => update(s.copyWith(hideNoPosterOrDead: v)),
                ),
              ]),
              _section(context, '订阅与网络', [
                _label('自动更新间隔'),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 6,
                  children: [
                    for (final (label, hours) in [
                      ('不自动', 0),
                      ('6 小时', 6),
                      ('12 小时', 12),
                      ('24 小时', 24),
                      ('7 天', 168),
                    ])
                      ChoiceChip(
                        label: Text(label),
                        selected: s.autoUpdateHours == hours,
                        onSelected: (_) =>
                            update(s.copyWith(autoUpdateHours: hours)),
                      ),
                  ],
                ),
                const SizedBox(height: 5),
                _textSetting(
                  context,
                  title: '自定义 User-Agent',
                  value: s.userAgent,
                  hint: '留空使用默认 UA',
                  onSave: (v) => update(s.copyWith(userAgent: v)),
                ),
                _textSetting(
                  context,
                  title: 'Referer',
                  value: s.referer,
                  hint: '留空不发送',
                  onSave: (v) => update(s.copyWith(referer: v)),
                ),
                _textSetting(
                  context,
                  title: 'Cookie',
                  value: s.cookie.isEmpty ? '' : '已设置（点击修改）',
                  hint: 'name=value; …',
                  onSave: (v) => update(s.copyWith(cookie: v)),
                ),
                _textSetting(
                  context,
                  title: '代理（播放与抓取）',
                  value: s.proxy,
                  hint: 'http://127.0.0.1:7890',
                  onSave: (v) => update(s.copyWith(proxy: v)),
                ),
                _slider(
                  label: '请求超时（秒）',
                  value: s.timeoutSeconds.toDouble(),
                  min: 5,
                  max: 60,
                  divisions: 11,
                  display: '${s.timeoutSeconds}',
                  onChanged: (v) =>
                      update(s.copyWith(timeoutSeconds: v.round())),
                ),
                _slider(
                  label: '失败重试次数',
                  value: s.retries.toDouble(),
                  min: 0,
                  max: 5,
                  divisions: 5,
                  display: '${s.retries}',
                  onChanged: (v) => update(s.copyWith(retries: v.round())),
                ),
              ]),
              _section(context, '播放', [
                _label('播放器外观'),
                const SizedBox(height: 5),
                Row(
                  children: [
                    for (final (skin, title, sub) in [
                      (PlayerSkin.follow, '跟随主题', '随全 App 主题'),
                      (PlayerSkin.classic, '经典', '深色控件栏'),
                      (PlayerSkin.crystal, '晶莹剔透', '冰蓝毛玻璃'),
                      (PlayerSkin.spring, '如沐春风', '浅绿奶油春日'),
                    ]) ...[
                      Expanded(
                        child: _styleCard(
                          context,
                          title: title,
                          subtitle: sub,
                          selected: s.playerSkin == skin,
                          onTap: () => update(s.copyWith(playerSkin: skin)),
                        ),
                      ),
                      if (skin != PlayerSkin.spring) const SizedBox(width: 8),
                    ],
                  ],
                ),
                const SizedBox(height: 8),
                _label('播放档位'),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 6,
                  children: [
                    ChoiceChip(
                      label: const Text('流畅优先（大缓冲·防卡顿）'),
                      selected: s.perfMode == PerfMode.smooth,
                      onSelected: (_) =>
                          update(s.copyWith(perfMode: PerfMode.smooth)),
                    ),
                    ChoiceChip(
                      label: const Text('画质优先（不丢帧）'),
                      selected: s.perfMode == PerfMode.quality,
                      onSelected: (_) =>
                          update(s.copyWith(perfMode: PerfMode.quality)),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                _label('播放清晰度'),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final q in PlaybackQuality.values)
                      ChoiceChip(
                        label: Text(q.label),
                        selected: s.playbackQuality == q,
                        onSelected: (_) =>
                            update(s.copyWith(playbackQuality: q)),
                      ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  '多码率 HLS 按上限选档；单一码率源无法降低，播放页会显示实际分辨率。',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: Theme.of(context).colorScheme.onSurface
                        .withValues(alpha: 0.7),
                  ),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('移动网络省流'),
                  subtitle: const Text('用移动数据时自动限制清晰度，Wi-Fi 用上面的设定'),
                  value: s.mobileDataSaver,
                  onChanged: (v) => update(s.copyWith(mobileDataSaver: v)),
                ),
                if (s.mobileDataSaver)
                  Wrap(
                    spacing: 6,
                    children: [
                      for (final q in const [
                        PlaybackQuality.p360,
                        PlaybackQuality.p480,
                      ])
                        ChoiceChip(
                          label: Text('移动网络上限 ${q.label}'),
                          selected: s.mobileQualityCap == q,
                          onSelected: (_) =>
                              update(s.copyWith(mobileQualityCap: q)),
                        ),
                    ],
                  ),
                const SizedBox(height: 6),
                _label('下载清晰度'),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final q in DownloadQuality.values)
                      ChoiceChip(
                        label: Text(q.label),
                        selected: s.downloadQuality == q,
                        onSelected: (_) =>
                            update(s.copyWith(downloadQuality: q)),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                _label('定时关闭'),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 6,
                  children: [
                    for (final m in [0, 15, 30, 60, 90])
                      ChoiceChip(
                        label: Text(m == 0 ? '关闭' : '$m 分钟'),
                        selected: s.sleepTimerMinutes == m,
                        onSelected: (_) =>
                            update(s.copyWith(sleepTimerMinutes: m)),
                      ),
                  ],
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('后台播放'),
                  subtitle: const Text('切到其他应用时继续播放声音'),
                  value: s.backgroundPlay,
                  onChanged: (v) => update(s.copyWith(backgroundPlay: v)),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('倍速记忆'),
                  subtitle: const Text('下次播放沿用上次倍速'),
                  value: s.rememberRate,
                  onChanged: (v) => update(s.copyWith(rememberRate: v)),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('续播提示'),
                  subtitle: const Text('打开看过的影片时提示上次进度'),
                  value: s.resumePrompt,
                  onChanged: (v) => update(s.copyWith(resumePrompt: v)),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('实验性播放优化'),
                  subtitle: const Text('gpu-next/丢帧同步，个别机型可能闪退，默认关'),
                  value: s.experimentalPerf,
                  onChanged: (v) => update(s.copyWith(experimentalPerf: v)),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('查看最近错误日志'),
                  subtitle: const Text('闪退/报错记录，可复制反馈'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () async {
                    final log = await ErrorLog.read();
                    if (!context.mounted) return;
                    await showDialog<void>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: const Text('最近错误'),
                        content: SingleChildScrollView(
                          child: SelectableText(
                            log.length > 6000
                                ? log.substring(log.length - 6000)
                                : log,
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () {
                              Clipboard.setData(ClipboardData(text: log));
                              Navigator.of(ctx).pop();
                            },
                            child: const Text('复制'),
                          ),
                          TextButton(
                            onPressed: () => Navigator.of(ctx).pop(),
                            child: const Text('关闭'),
                          ),
                        ],
                      ),
                    );
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.ios_share_rounded),
                  title: const Text('导出 / 分享错误日志'),
                  subtitle: const Text('崩溃日志已落盘保存，可存成文件或分享反馈'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => _errorLogExportSheet(context),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('导出站点诊断报告'),
                  subtitle: const Text('站点分布/健康度/播放失败阶段，可复制反馈'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => _showDiagnosticsDialog(context, state),
                ),
                const SizedBox(height: 8),
                _label('解码方式'),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 6,
                  children: [
                    for (final (label, value) in [
                      ('硬解优先', 'auto'),
                      ('硬解（安全）', 'auto-safe'),
                      // Zero-copy mediacodec (v0.28, opt-in):
                      // frames stay on GPU instead of the
                      // mediacodec-copy CPU readback; some
                      // boxes green-screen / lose 10-bit colour,
                      // so it is never the default.
                      ('硬解零拷贝', 'mediacodec'),
                      ('软解', 'no'),
                    ])
                      ChoiceChip(
                        label: Text(label),
                        selected: s.hwdec == value,
                        onSelected: (_) => update(s.copyWith(hwdec: value)),
                      ),
                  ],
                ),
                _slider(
                  label: '默认跳过片头（秒，新剧）',
                  value: s.skipIntroSeconds.toDouble(),
                  min: 0,
                  max: 180,
                  divisions: 36,
                  display: '${s.skipIntroSeconds}',
                  onChanged: (v) =>
                      update(s.copyWith(skipIntroSeconds: v.round())),
                ),
                _slider(
                  label: '默认跳过片尾（秒，新剧）',
                  value: s.skipOutroSeconds.toDouble(),
                  min: 0,
                  max: 180,
                  divisions: 36,
                  display: '${s.skipOutroSeconds}',
                  onChanged: (v) =>
                      update(s.copyWith(skipOutroSeconds: v.round())),
                ),
                _slider(
                  label: '单源频道上限（条）',
                  value: s.maxEntriesPerSource.toDouble(),
                  min: 1000,
                  max: 20000,
                  divisions: 19,
                  display: '${s.maxEntriesPerSource}',
                  onChanged: (v) =>
                      update(s.copyWith(maxEntriesPerSource: v.round())),
                ),
                _slider(
                  label: '缓冲大小（MB）',
                  value: s.bufferMb.toDouble(),
                  min: 16,
                  max: 512,
                  divisions: 31,
                  display: '${s.bufferMb}',
                  onChanged: (v) => update(s.copyWith(bufferMb: v.round())),
                ),
                _slider(
                  label: '字幕大小',
                  value: s.subtitleSize,
                  min: 12,
                  max: 28,
                  divisions: 16,
                  display: s.subtitleSize.toStringAsFixed(0),
                  onChanged: (v) => update(s.copyWith(subtitleSize: v)),
                ),
                _slider(
                  label: '字幕偏移（毫秒）',
                  value: s.subtitleOffsetMs.toDouble(),
                  min: -5000,
                  max: 5000,
                  divisions: 20,
                  display: '${s.subtitleOffsetMs}',
                  onChanged: (v) =>
                      update(s.copyWith(subtitleOffsetMs: v.round())),
                ),
                _label('字幕颜色'),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final color in [
                      0xFFFFFFFF,
                      0xFFFFC400,
                      0xFF40C4FF,
                      0xFF00E5C0,
                      0xFFFF8A00,
                    ])
                      GestureDetector(
                        onTap: () => update(s.copyWith(subtitleColor: color)),
                        child: Container(
                          width: 32,
                          height: 32,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: Color(color),
                            border: Border.all(
                              color: s.subtitleColor == color
                                  ? Theme.of(context).colorScheme.onSurface
                                  : Colors.grey.withValues(alpha: 0.4),
                              width: 2.5,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ]),
              _section(context, '流畅模式（低内存）', [
                _label('流畅模式'),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 6,
                  children: [
                    for (final (mode, label) in [
                      (SmoothMode.auto, '自动（低内存机型开启）'),
                      (SmoothMode.on, '开'),
                      (SmoothMode.off, '关'),
                    ])
                      ChoiceChip(
                        label: Text(label),
                        selected: s.smoothMode == mode,
                        onSelected: (_) async {
                          update(s.copyWith(smoothMode: mode));
                          await PerfProfileService.instance.applySmoothMode(
                            mode,
                          );
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 5),
                FutureBuilder<DeviceMemoryInfo>(
                  future: PerfProfileService.instance.deviceInfo(),
                  builder: (_, snap) {
                    final profile = PerfProfile.resolve(
                      s.smoothMode,
                      snap.data,
                    );
                    return Text(
                      '本机：${snap.data?.summary ?? '检测中…'}\n'
                      '当前档位：${profile.label}'
                      '${profile.isSmooth ? '（图片缓存 ${profile.imageCacheMaxImages} 张/'
                                '${profile.imageCacheMaxBytes >> 20}MB · '
                                '预取 ${profile.prefetchSegments} 片/并发 '
                                '${profile.prefetchConcurrency} · '
                                '代理缓存 ${profile.proxyCacheCapBytes >> 20}MB · '
                                '清晰度默认上限 720p）' : '（全量缓存与预取）'}',
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(context).colorScheme.onSurface
                            .withValues(alpha: 0.75),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 3),
                Text(
                  '流畅模式为低内存机型降低图片/代理/mpv 缓存、海报解码尺寸、'
                  '预取与后台梳理并发；自动档仅在检测到低内存设备时开启，'
                  '不会覆盖你手动选的清晰度。',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: Theme.of(context).colorScheme.onSurface
                        .withValues(alpha: 0.7),
                  ),
                ),
              ]),
              _section(context, '网盘与备份', [
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.cloud_rounded),
                  title: const Text('WebDAV / OpenList 挂载'),
                  subtitle: Text('已添加 ${state.webDavServers.length} 台服务器'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => Navigator.of(
                    context,
                  ).push(MaterialPageRoute(builder: (_) => const WebDavPage())),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.cloud_circle_rounded),
                  title: const Text('国内网盘'),
                  subtitle: Text(
                    '阿里/夸克/115/天翼/百度/123/移动/迅雷 · 已登录 ${state.cloudAccounts.length} 个',
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => Navigator.of(
                    context,
                  ).push(MaterialPageRoute(builder: (_) => const CloudPage())),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.fact_check_rounded),
                  title: const Text('网盘凭据自检'),
                  subtitle: const Text('同步通道回读与一键重新同步，截图即可定位断点'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const PanSelfCheckPage()),
                  ),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.save_alt_rounded),
                  title: const Text('导出配置到文件'),
                  subtitle: const Text(
                    '保存 JSON 文件（系统文件选择器），含订阅源/外观/历史/网盘；'
                    '大配置推荐用文件，剪贴板可能截断',
                  ),
                  onTap: () => _exportDialog(context, state, toFile: true),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.upload_rounded),
                  title: const Text('导出配置 JSON（剪贴板）'),
                  subtitle: const Text('复制到剪贴板，含订阅源/外观/历史/网盘'),
                  onTap: () => _exportDialog(context, state),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.file_open_rounded),
                  title: const Text('从文件导入配置'),
                  subtitle: const Text('选择之前导出的 JSON 文件导入'),
                  onTap: () => _importFromFile(context, state),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.download_rounded),
                  title: const Text('导入配置 JSON（粘贴）'),
                  subtitle: const Text('粘贴之前导出的配置'),
                  onTap: () => _importDialog(context, state),
                ),
              ]),
              _section(context, 'Spider jar', [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Spider jar 支持'),
                  subtitle: const Text(
                    '默认开启，点选 jar 站点直接使用，不再逐个确认。'
                    'jar 站点会运行你订阅配置声明的 spider jar 代码'
                    '（以应用权限运行，可读应用数据、联网，且 jar 可远程更新）；'
                    '下载时仍校验配置声明的 md5。网盘凭据已加密存储。'
                    '不需要时可在这里关闭。',
                  ),
                  value: s.spiderJarEnabled,
                  onChanged: (v) {
                    if (!v) SessionCodeApprovals.clearJar();
                    update(s.copyWith(spiderJarEnabled: v));
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.cleaning_services_rounded),
                  title: const Text('清除 jar 缓存'),
                  subtitle: const Text('删除已下载的 jar，下次使用时重新下载并校验 md5'),
                  onTap: () async {
                    await state.clearSpiderJars();
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(
                      context,
                    ).showSnackBar(const SnackBar(content: Text('jar 缓存已清除')));
                  },
                ),
              ]),
              _section(context, '站点筛选', [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('自动屏蔽不可用站点'),
                  subtitle: const Text(
                    '默认开启：jar/JS 支持已在设置关闭、探测确认无资源的站点不出现在列表与计数里，'
                    '可在站点选择器顶部关闭查看全部并恢复。',
                  ),
                  value: s.autoHideUnavailableSites,
                  onChanged: (v) =>
                      update(s.copyWith(autoHideUnavailableSites: v)),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('JS 规则支持（drpy）'),
                  subtitle: const Text(
                    '默认开启，点选 JS 规则站点直接使用，不再逐个确认。'
                    'JS 规则站点会运行你订阅配置声明的 drpy 规则代码'
                    '（WebView JS 引擎隔离执行，可联网）。不需要时可在这里关闭。',
                  ),
                  value: s.spiderJsEnabled,
                  onChanged: (v) {
                    if (!v) {
                      SessionCodeApprovals.clearDrpy();
                      SiteEngine.resetDrpyClients();
                    }
                    update(s.copyWith(spiderJsEnabled: v));
                  },
                ),
                const SizedBox(height: 5),
                _label('源梳理速度（站点筛选）'),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final speed in ScreeningSpeed.values)
                      ChoiceChip(
                        label: Text(speed.label),
                        selected: s.screeningSpeed == speed,
                        onSelected: (_) =>
                            update(s.copyWith(screeningSpeed: speed)),
                      ),
                  ],
                ),
                const SizedBox(height: 3),
                Builder(
                  builder: (context) {
                    final plan = ScreeningSpeedPlan.forSpeed(s.screeningSpeed);
                    final perf = PerfProfileService.instance.current;
                    final effectiveQuick = perf.effectiveScreeningConcurrency(
                      plan.quickConcurrency,
                    );
                    final capped = effectiveQuick < plan.quickConcurrency;
                    return Text(
                      '${s.screeningSpeed.description}。'
                      '先快速筛有资源的站（并发 ${plan.quickConcurrency}'
                      '${capped ? '，流畅模式实际上限 $effectiveQuick' : ''}，'
                      '首请求约 ${plan.firstRequestTimeout.inSeconds} 秒判待测不剔除），'
                      '再后台深度验播（并发 ${perf.effectiveScreeningDeepConcurrency(plan.deepConcurrency)}，'
                      '单站上限 ${plan.deepTimeout.inSeconds} 秒）。'
                      '已验证能播的站不重复验；超时/403 只判待测，不会误杀。',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: Theme.of(context).colorScheme.onSurface
                            .withValues(alpha: 0.7),
                      ),
                    );
                  },
                ),
              ]),
              _section(context, '关于', [
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.info_rounded),
                  title: const Text('版本号'),
                  subtitle: FutureBuilder<String>(
                    future: AppInfo.version(),
                    builder: (_, snap) => Text(
                      'MochiPlay v${snap.data ?? AppInfo.fallbackVersion}',
                    ),
                  ),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.system_update_rounded),
                  title: const Text('检查更新'),
                  subtitle: const Text('当前版本 vs 最新版本、变更说明与配置兼容提示'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => _checkUpdateDialog(context),
                ),
              ]),
            ],
          ),
        ),
      ),
    );
  }

  /// One dense theme for everything inside a section (tiles,
  /// switches, chips, sliders) so the page packs more rows per
  /// screen without shrinking each call site by hand. Dialogs are
  /// opened with the page context, so they keep the normal theme.
  Widget _section(BuildContext context, String title, List<Widget> children) {
    final theme = Theme.of(context);
    final onSurface = theme.colorScheme.onSurface;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: GlassCard(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        child: Theme(
          data: theme.copyWith(
            visualDensity: VisualDensity.compact,
            iconTheme: theme.iconTheme.copyWith(size: 20),
            listTileTheme: theme.listTileTheme.copyWith(
              dense: true,
              minVerticalPadding: 2,
              minLeadingWidth: 24,
              horizontalTitleGap: 10,
              contentPadding: EdgeInsets.zero,
              titleTextStyle: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: onSurface,
              ),
              subtitleTextStyle: TextStyle(
                fontSize: 12,
                height: 1.3,
                color: onSurface.withValues(alpha: 0.72),
              ),
            ),
            chipTheme: theme.chipTheme.copyWith(
              labelStyle: theme.chipTheme.labelStyle?.copyWith(fontSize: 12.5),
              secondaryLabelStyle: theme.chipTheme.secondaryLabelStyle
                  ?.copyWith(fontSize: 12.5),
              padding: const EdgeInsets.symmetric(horizontal: 4),
              labelPadding: const EdgeInsets.symmetric(horizontal: 4),
            ),
            sliderTheme: theme.sliderTheme.copyWith(
              trackHeight: 3,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
            ),
            switchTheme: theme.switchTheme.copyWith(
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w900,
                ),
              ),
              const SizedBox(height: 6),
              ...children,
            ],
          ),
        ),
      ),
    );
  }

  Widget _label(String text) => Text(
    text,
    style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
  );

  Widget _styleCard(
    BuildContext context, {
    required String title,
    required String subtitle,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return GlassCard(
      radius: 20,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontWeight: FontWeight.w900,
                    fontSize: 14,
                  ),
                ),
              ),
              if (selected)
                const Icon(
                  Icons.check_circle_rounded,
                  size: 18,
                  color: MochiColors.coral,
                ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11,
              color: Theme.of(context).colorScheme.onSurface
                  .withValues(alpha: 0.82),
            ),
          ),
        ],
      ),
    );
  }

  Widget _slider({
    required String label,
    required double value,
    required double min,
    required double max,
    required String display,
    required ValueChanged<double> onChanged,
    int? divisions,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: _label(label)),
              Text(
                display,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
          SizedBox(
            height: 32,
            child: Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              divisions: divisions,
              onChanged: onChanged,
            ),
          ),
        ],
      ),
    );
  }

  /// Font size: named tiers for one-tap choice, a 5%-step slider
  /// (85%–130%) for fine tuning, and a live preview line. The
  /// value is the persisted [AppSettings.fontScale] that main
  /// applies app-wide via textScaler; the preview multiplies it
  /// explicitly with noScaling so it shows the absolute size.
  Widget _fontScaleControl(
    BuildContext context,
    AppSettings s,
    ValueChanged<AppSettings> update,
  ) {
    const tiers = [('小', 0.9), ('标准', 1.0), ('大', 1.15), ('特大', 1.3)];
    final scale = s.fontScale.clamp(0.85, 1.3);
    final pct = (scale * 100).round();
    String? tierName;
    for (final (name, value) in tiers) {
      if ((value - scale).abs() < 0.001) tierName = name;
    }
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: _label('字体大小')),
              Text(
                tierName == null ? '$pct%' : '$tierName · $pct%',
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (name, value) in tiers)
                ChoiceChip(
                  label: Text('$name ${(value * 100).round()}%'),
                  selected: tierName == name,
                  onSelected: (_) => update(s.copyWith(fontScale: value)),
                ),
            ],
          ),
          Row(
            children: [
              const Text('A', style: TextStyle(fontSize: 11)),
              Expanded(
                child: SizedBox(
                  height: 32,
                  child: Slider(
                    value: scale,
                    min: 0.85,
                    max: 1.3,
                    divisions: 9,
                    label: '$pct%',
                    onChanged: (v) => update(s.copyWith(fontScale: v)),
                  ),
                ),
              ),
              const Text(
                'A',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
            ],
          ),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.onSurface
                  .withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              '预览：流浪地球 · 科幻 · 4K HDR',
              textScaler: TextScaler.noScaling,
              style: TextStyle(fontSize: 15 * scale, height: 1.25),
            ),
          ),
        ],
      ),
    );
  }

  Widget _textSetting(
    BuildContext context, {
    required String title,
    required String value,
    required String hint,
    required ValueChanged<String> onSave,
  }) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(title),
      subtitle: Text(
        value.isEmpty ? hint : value,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: const Icon(Icons.edit_rounded),
      onTap: () async {
        final ctrl = TextEditingController(
          text: value.startsWith('已设置') ? '' : value,
        );
        final ok = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(28),
            ),
            title: Text(title),
            content: TextField(
              controller: ctrl,
              decoration: InputDecoration(hintText: hint),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('保存'),
              ),
            ],
          ),
        );
        if (ok == true) onSave(ctrl.text.trim());
        disposeDialogController(ctrl);
      },
    );
  }

  Future<void> _editFilterWords(BuildContext context, AppState state) async {
    final ctrl = TextEditingController(
      text: state.settings.customFilterWords.join('\n'),
    );
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        title: const Text('自定义过滤词'),
        content: TextField(
          controller: ctrl,
          maxLines: 6,
          decoration: const InputDecoration(hintText: '一行一个词，标题或分组包含即隐藏'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (ok == true) {
      final words = ctrl.text
          .split(RegExp(r'[\n,，]'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      await state.updateSettings(
        state.settings.copyWith(customFilterWords: words),
      );
    }
    disposeDialogController(ctrl);
  }

  /// 站点诊断报告 (v0.15): counts/health/failure stages/jar gaps,
  /// copyable or saved to a file. No site URLs or credentials.
  /// Wiring point: [SiteDiagnostics.buildReport]'s filteredSites is
  /// left empty here until the auto-filter state is exposed on
  /// AppState; pass the blocked list (name + reason) there.
  Future<void> _showDiagnosticsDialog(
    BuildContext context,
    AppState state,
  ) async {
    final version = await AppInfo.version();
    final log = await ErrorLog.read();
    // Memory + proxy/reconnect sections (v0.24): device memory
    // snapshot, HlsProxy diagnostics summary (weak wiring — any
    // failure degrades to a placeholder line), and the reconnect
    // / native-crash excerpt from the error log.
    var memorySection = '内存：未知';
    try {
      final mem = await PerfProfileService.instance.deviceInfo();
      String gib(int bytes) =>
          bytes <= 0 ? '未知' : '${(bytes / 1073741824).toStringAsFixed(1)} GiB';
      memorySection =
          '内存：${mem.summary} · 可用 ${gib(mem.availMemBytes)} / '
          '总 ${gib(mem.totalMemBytes)} · memoryClass '
          '${mem.memoryClassMb}MB · largeMemoryClass '
          '${mem.largeMemoryClassMb}MB'
          '${mem.lowMemory ? ' · 系统低内存中' : ''}';
    } catch (_) {}
    var proxySection = '播放代理：无诊断数据';
    try {
      proxySection = '播放代理：${HlsProxy.instance.diagnostics.summary}';
    } catch (_) {}
    final reconnectLines = log
        .split('\n')
        .where(
          (line) =>
              line.contains('重连') ||
              line.toLowerCase().contains('reconnect') ||
              line.contains('PreviousExit') ||
              line.contains('RendererGone') ||
              line.contains('NativeCrash') ||
              line.contains('DownloadFgsTimeout'),
        )
        .toList();
    final reconnectSection =
        '重连/原生退出记录（错误日志摘录）：'
        '${reconnectLines.isEmpty ? '无' : '\n${reconnectLines.take(20).join('\n')}'}';
    if (!context.mounted) return;
    final baseReport = SiteDiagnostics.buildReport(
      sites: state.allSites,
      appVersion: version,
      supportedCount: state.supportedSites.length,
      parseCount: state.parseInterfaces.length,
      health: {
        for (final e in state.siteHealth.snapshot.entries)
          e.key: e.value.isOk ? (e.value.latencyMs ?? 0) : -1,
      },
      playbackFailureStages: PlaybackFallbackStats.failureSnapshot(),
      playbackSuccessStages: PlaybackFallbackStats.successSnapshot(),
      errorLogText: log,
      filteredSites: [
        for (final r in state.filteredSites)
          FilteredSiteInfo(
            name: r.name,
            kindLabel: r.kindLabel,
            reason: r.diagnosticReason,
          ),
      ],
    );
    // Screening state (v0.27): after a 梳理闪退 the report must
    // say how far the run got — checkpoint done/total per
    // source + last completed summary. Counts only, no URLs.
    final screeningLines = <String>[];
    final liveProgress = state.screeningNotifier.value;
    if (liveProgress != null && liveProgress.running) {
      screeningLines.add(
        '梳理进行中：${liveProgress.done}/${liveProgress.total}'
        '（${liveProgress.label}）',
      );
    }
    for (final source in state.sources) {
      final checkpoint = state.screeningCheckpointFor(source.id);
      final record = state.screeningRecordFor(source.id);
      if (checkpoint != null) {
        screeningLines.add(
          '梳理中断（可断点续梳）：已完成 '
          '${checkpoint.done}/${checkpoint.total}',
        );
      } else if (record != null) {
        screeningLines.add('上次梳理 ${record.timeLabel}：${record.summary}');
      }
    }
    final screeningSection =
        '梳理状态：${screeningLines.isEmpty ? '无梳理记录' : '\n${screeningLines.join('\n')}'}';
    final report =
        '$baseReport\n$memorySection\n$proxySection\n'
        '$screeningSection\n$reconnectSection\n';
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('站点诊断报告'),
        content: SingleChildScrollView(
          child: SelectableText(report, style: const TextStyle(fontSize: 11)),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: report));
              if (!ctx.mounted) return;
              Navigator.of(ctx).pop();
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: Text('诊断报告已复制到剪贴板')));
            },
            child: const Text('复制到剪贴板'),
          ),
          TextButton(
            onPressed: () async {
              final stamp = DateTime.now().toIso8601String().replaceAll(
                RegExp(r'[:.]'),
                '-',
              );
              final file = File(
                '${Directory.systemTemp.path}/mochiplay_diagnostics_$stamp.txt',
              );
              var message = '已保存：${file.path}';
              try {
                await file.writeAsString(report, flush: true);
              } catch (e) {
                message = '保存失败：$e（可用复制到剪贴板）';
              }
              if (!ctx.mounted) return;
              Navigator.of(ctx).pop();
              ScaffoldMessenger.of(context)
                  .showSnackBar(SnackBar(content: Text(message)));
            },
            child: const Text('保存文件'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  /// Export options shared by clipboard + SAF file export. File
  /// export (ACTION_CREATE_DOCUMENT via `mochiplay/saf_file`) is
  /// the large-config-safe path: no clipboard size/truncation risk.
  Future<void> _exportDialog(
    BuildContext context,
    AppState state, {
    bool toFile = false,
  }) async {
    var includePasswords = false;
    var includeScreening = true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(28),
          ),
          title: const Text('导出配置'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                toFile
                    ? '配置 JSON 会保存为文件（你选择保存位置），请妥善保管。'
                    : '配置 JSON 会复制到剪贴板，请妥善保管。大配置建议改用「导出配置到文件」，避免剪贴板截断。',
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('包含 WebDAV 密码'),
                subtitle: const Text('关闭时导出不含密码，更安全'),
                value: includePasswords,
                onChanged: (v) => setState(() => includePasswords = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('包含源梳理结果'),
                subtitle: const Text('导入后恢复剔除/能播判定，不用重新梳理'),
                value: includeScreening,
                onChanged: (v) => setState(() => includeScreening = v),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(toFile ? '选择保存位置' : '复制到剪贴板'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !context.mounted) return;
    final json = state.exportConfig(
      includePasswords: includePasswords,
      includeScreening: includeScreening,
    );
    if (toFile) {
      final stamp = DateTime.now()
          .toIso8601String()
          .replaceAll(RegExp(r'[-:T.]'), '')
          .substring(0, 14);
      try {
        final saved = await _safChannel.invokeMethod<bool>('createDocument', {
          'fileName': 'mochiplay_config_$stamp.json',
          'mimeType': 'application/json',
          'text': json,
        });
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              saved == true
                  ? '配置已保存到文件（${(json.length / 1024).toStringAsFixed(1)} KB'
                        '${includePasswords ? '，含 WebDAV 密码，请妥善保管' : '，不含 WebDAV 密码'}）'
                  : '已取消导出',
            ),
          ),
        );
      } on PlatformException catch (e) {
        if (!context.mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('导出失败：${e.message ?? e.code}')));
      } on MissingPluginException {
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('当前平台不支持文件导出（仅 Android 可用）')),
        );
      }
      return;
    }
    await Clipboard.setData(ClipboardData(text: json));
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            includePasswords ? '已复制（含 WebDAV 密码，请妥善保管）' : '已复制（不含 WebDAV 密码）',
          ),
        ),
      );
    }
  }

  static const _safChannel = MethodChannel('mochiplay/saf_file');

  /// SAF import (ACTION_OPEN_DOCUMENT): pick a config JSON file,
  /// preview what it carries, then hand it to the same
  /// [AppState.importConfig] the paste path uses.
  Future<void> _importFromFile(BuildContext context, AppState state) async {
    final Map<dynamic, dynamic>? picked;
    try {
      picked = await _safChannel.invokeMapMethod<dynamic, dynamic>(
        'openDocument',
        {
          'mimeTypes': ['application/json', 'text/plain'],
        },
      );
    } on PlatformException catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('打开文件失败：${e.message ?? e.code}')),
        );
      }
      return;
    } on MissingPluginException {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('当前平台不支持文件导入（仅 Android 可用）')),
        );
      }
      return;
    }
    if (picked == null || !context.mounted) return; // cancelled
    final name = picked['name']?.toString() ?? '配置文件';
    final text = picked['text']?.toString() ?? '';
    // Preview + validate before touching live state.
    final String summary;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) throw const FormatException('不是 JSON 对象');
      final map = decoded.cast<String, dynamic>();
      int count(String k) => map[k] is List ? (map[k] as List).length : 0;
      summary =
          '文件：$name（${(text.length / 1024).toStringAsFixed(1)} KB）\n'
          '订阅源 ${count('sources')} 个 · 收藏 ${count('favorites')} 条 · '
          '历史 ${count('history')} 条 · WebDAV ${count('webdav')} 台'
          '${map['settings'] is Map ? '\n含外观/播放设置（将覆盖当前设置）' : ''}'
          '${map['exportedAt'] != null ? '\n导出时间：${map['exportedAt']}' : ''}\n\n'
          '旧版本导出的配置可直接导入：缺失的新字段自动用默认值补齐，'
          '订阅源按地址去重合并，不会清空现有订阅。';
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('不是有效的配置文件：$e')));
      }
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('导入这个配置？'),
        content: Text(summary),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('导入'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    try {
      await state.importConfig(text);
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('导入成功，正在刷新订阅源')));
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('导入失败：$e')));
      }
    }
  }

  Future<void> _importDialog(BuildContext context, AppState state) async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        title: const Text('导入配置'),
        content: TextField(
          controller: ctrl,
          maxLines: 8,
          decoration: const InputDecoration(hintText: '粘贴配置 JSON…'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('导入'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) {
      disposeDialogController(ctrl);
      return;
    }
    try {
      await state.importConfig(ctrl.text);
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('导入成功，正在刷新订阅源')));
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('导入失败：$e')));
      }
    } finally {
      disposeDialogController(ctrl);
    }
  }

  /// Error-log export/share sheet (log is already persisted on
  /// disk by ErrorLog.record; this is the way out of the app).
  Future<void> _errorLogExportSheet(BuildContext context) async {
    final size = await ErrorLog.sizeBytes();
    if (!context.mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: const Text('错误日志'),
              subtitle: Text(
                size == 0
                    ? '暂无错误记录'
                    : '${(size / 1024).toStringAsFixed(1)} KB · ${ErrorLog.filePath}',
              ),
            ),
            ListTile(
              leading: const Icon(Icons.save_alt_rounded),
              title: const Text('导出为文件'),
              onTap: () async {
                Navigator.of(ctx).pop();
                try {
                  final saved = await ErrorLog.exportToFile();
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(saved ? '错误日志已保存' : '已取消导出')),
                  );
                } on PlatformException catch (e) {
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('导出失败：${e.message ?? e.code}')),
                  );
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.share_rounded),
              title: const Text('分享日志'),
              onTap: () async {
                Navigator.of(ctx).pop();
                try {
                  await ErrorLog.share();
                } on PlatformException catch (e) {
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('分享失败：${e.message ?? e.code}')),
                  );
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.copy_rounded),
              title: const Text('复制日志'),
              onTap: () async {
                final text = await ErrorLog.exportText();
                await Clipboard.setData(ClipboardData(text: text));
                if (!ctx.mounted) return;
                Navigator.of(ctx).pop();
                if (!context.mounted) return;
                ScaffoldMessenger.of(context)
                    .showSnackBar(const SnackBar(content: Text('错误日志已复制')));
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline_rounded),
              title: const Text('清空日志'),
              onTap: () async {
                await ErrorLog.clear();
                if (!ctx.mounted) return;
                Navigator.of(ctx).pop();
                if (!context.mounted) return;
                ScaffoldMessenger.of(context)
                    .showSnackBar(const SnackBar(content: Text('错误日志已清空')));
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 检查更新： current vs latest (GitHub Releases), release notes,
  /// and the config backward-compatibility promise. Fetch/parse
  /// lives here because app_info.dart is outside this change; the
  /// pure helpers below ([compareVersionStrings] etc.) are tested.
  Future<void> _checkUpdateDialog(BuildContext context) async {
    final currentRaw = await AppInfo.version();
    final current = parseVersionString(currentRaw);
    String latestLine;
    String notes = '';
    String? releaseUrl;
    var hasUpdate = false;
    try {
      final r = await http
          .get(
            Uri.parse(
              'https://api.github.com/repos/arricevk/mochiplay/releases/latest',
            ),
            headers: {'Accept': 'application/vnd.github+json'},
          )
          .timeout(const Duration(seconds: 12));
      if (r.statusCode == 404) {
        latestLine = '仓库尚未发布 Release，当前为开发版';
      } else if (r.statusCode != 200) {
        latestLine = '检查失败：HTTP ${r.statusCode}';
      } else {
        final j = jsonDecode(r.body) as Map<String, dynamic>;
        final tag = (j['tag_name'] ?? '').toString();
        final latest = parseVersionString(tag);
        releaseUrl = j['html_url']?.toString();
        notes = (j['body'] ?? '').toString().trim();
        final published = (j['published_at'] ?? '').toString();
        if (latest.isEmpty) {
          latestLine = '最新 Release 未标注版本号（$tag）';
        } else {
          final cmp = compareVersionStrings(current, latest);
          hasUpdate = cmp < 0;
          latestLine =
              '最新版本：v$latest'
              '${published.isEmpty ? '' : '（${published.substring(0, 10)} 发布）'}\n'
              '${cmp < 0
                  ? '有新版本可更新'
                  : cmp > 0
                  ? '当前版本比最新 Release 还新（开发版）'
                  : '当前已是最新版'}';
        }
      }
    } catch (e) {
      latestLine = '检查失败：网络不可达';
    }
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('检查更新'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '当前版本：v${current.isEmpty ? currentRaw : current}',
                style: const TextStyle(fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 4),
              Text(
                latestLine,
                style: TextStyle(
                  fontWeight: hasUpdate ? FontWeight.w800 : null,
                  color: hasUpdate ? Theme.of(ctx).colorScheme.primary : null,
                ),
              ),
              if (notes.isNotEmpty) ...[
                const SizedBox(height: 12),
                const Text(
                  '变更说明',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 4),
                SelectableText(
                  notes.length > 4000 ? '${notes.substring(0, 4000)}…' : notes,
                  style: const TextStyle(fontSize: 12.5),
                ),
              ],
              const SizedBox(height: 12),
              const Text(
                '配置向后兼容',
                style: TextStyle(fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 4),
              const Text(
                '· 升级不丢订阅：订阅源、收藏、历史、网盘与设置都保存在本机，'
                '覆盖安装新版后原样保留。\n'
                '· 旧配置自动迁移：新版新增字段（如流畅模式、梳理并发、'
                '同名聚合）缺失时用默认值补齐，未知字段忽略，不会因旧配置报错。\n'
                '· jar/JS 支持默认开启、点选直接使用，可在设置里关闭；'
                '旧版默认关闭的升级后自动开启。\n'
                '· 旧版导出的配置 JSON 可直接在新版导入；升级前建议先'
                '「导出配置到文件」备份一份。',
                style: TextStyle(fontSize: 12.5),
              ),
              if (releaseUrl != null && releaseUrl.isNotEmpty) ...[
                const SizedBox(height: 12),
                SelectableText(
                  releaseUrl,
                  style: const TextStyle(fontSize: 12),
                ),
              ],
            ],
          ),
        ),
        actions: [
          if (releaseUrl != null && releaseUrl.isNotEmpty)
            TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: releaseUrl!));
                Navigator.of(ctx).pop();
              },
              child: const Text('复制下载链接'),
            ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('好'),
          ),
        ],
      ),
    );
  }
}

/// Extract a dotted version from strings like `v0.18.0`,
/// `0.17.0 (17)` (AppInfo format) or `release-1.2`. '' when none.
String parseVersionString(String raw) {
  final m = RegExp(r'(\d+(?:\.\d+){0,3})').firstMatch(raw.trim());
  return m?.group(1) ?? '';
}

/// Semver-ish compare of dotted versions: negative when [a] is
/// older than [b], 0 when equal, positive when newer. Missing
/// segments count as 0 (`1.2` == `1.2.0`).
int compareVersionStrings(String a, String b) {
  List<int> parts(String v) => [
    for (final p in parseVersionString(v).split('.')) int.tryParse(p) ?? 0,
  ];
  final pa = parts(a);
  final pb = parts(b);
  final n = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < n; i++) {
    final x = i < pa.length ? pa[i] : 0;
    final y = i < pb.length ? pb[i] : 0;
    if (x != y) return x.compareTo(y);
  }
  return 0;
}
