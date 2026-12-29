import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../services/app_info.dart';
import '../services/cloud_drives.dart';
import '../services/pan_config_sync.dart';
import '../services/pan_host_client.dart';
import '../services/xunlei_self.dart';
import '../theme.dart';

/// 网盘凭据同步自检 (v0.28.10): source credentials, sync file,
/// prefs XML and bare-cookie file channel readback — lengths
/// only. Screenshot this page to locate which segment is broken
/// instead of exporting logs and guessing.
class PanSelfCheckPage extends StatefulWidget {
  const PanSelfCheckPage({super.key});

  @override
  State<PanSelfCheckPage> createState() => _PanSelfCheckPageState();
}

class _PanSelfCheckPageState extends State<PanSelfCheckPage> {
  String _report = '';
  String _panDiag = '';
  bool _busy = false;
  bool _diagBusy = false;

  @override
  void initState() {
    super.initState();
    _report = PanConfigSync.selfCheckReport();
  }

  Future<void> _resync() async {
    setState(() => _busy = true);
    final state = context.read<AppState>();
    PanConfigSync.update(state.cloudAccounts);
    PanConfigSync.resyncNow();
    // Refresh quark/uc/baidu sessions so rotated segments land
    // before the next spider call.
    for (final id in const ['quark', 'uc', 'baidu']) {
      await PanConfigSync.refreshSession(id);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _report = PanConfigSync.selfCheckReport();
    });
  }

  /// 三盘宿主自解析诊断 (v0.28.32): credential field presence
  /// + lengths only, never values. Screenshot-safe.
  String _fieldReport(List<CloudAccount> accounts) {
    String len(String v) => v.isEmpty ? '缺失' : '长${v.length}';
    final lines = <String>['【三盘宿主自解析 · 凭据字段（只记长度）】'];
    for (final kind in hostPanKinds) {
      CloudAccount? a;
      for (final x in accounts) {
        if (x.kind == kind) a = x;
      }
      if (a == null) {
        lines.add('${kind.label}：未登录');
        continue;
      }
      final usable = MyPanHostClient.accountUsable(a) ? '可用' : '不可用';
      switch (kind) {
        case CloudKind.pan123:
          lines.add(
            '123 云盘[$usable]：账号${len(a.credential)} 密码${len(a.password)} '
            'token${len(a.extra['token'] ?? '')}',
          );
        case CloudKind.mobile139:
          final host = a.extra['routeHost'] ?? '';
          lines.add(
            '移动139[$usable]：凭据${len(a.credential)} '
            'authorization${len(mobile139Authorization(a.credential))} '
            'authForm=${a.extra['authForm'] ?? '未缓存'} '
            'routeHost=${host.isEmpty ? '未缓存（将现查）' : Uri.tryParse(host)?.host ?? '已缓存'}',
          );
        case CloudKind.xunlei:
          final c = parseXunleiCredential(a.credential).mergeExtra(a.extra);
          final profile = xlProfileForClientId(c.clientId);
          lines.add(
            '迅雷云盘[$usable]：access${len(c.accessToken)} '
            'refresh${len(c.refreshToken)} captcha${len(c.captchaToken)} '
            'device${len(c.deviceId)} client_id${len(c.clientId)}'
            '（profile=${profile?.name ?? '未知→web兜底'}） user${len(c.userId)}',
          );
        default:
          lines.add('${kind.label}[$usable]：凭据${len(a.credential)}');
      }
    }
    return lines.join('\n');
  }

  /// One-tap live test per drive: list root (status/count/
  /// truncated raw error), then resolve one video's direct
  /// link and report only its host + header presence — no
  /// playback, no file names, no credential values.
  Future<void> _runPanDiag() async {
    setState(() => _diagBusy = true);
    final state = context.read<AppState>();
    final lines = <String>[_fieldReport(state.cloudAccounts), '', '【实测】'];
    for (final kind in hostPanKinds) {
      CloudAccount? account;
      for (final x in state.cloudAccounts) {
        if (x.kind == kind) account = x;
      }
      if (account == null) {
        lines.add('${kind.label}：跳过（未登录）');
        continue;
      }
      final driver = CloudDriver.of(account);
      final sw = Stopwatch()..start();
      try {
        final files = await driver
            .list(driver.rootId)
            .timeout(const Duration(seconds: 30));
        final dirs = files.where((f) => f.isDirectory).length;
        final videos = files.where((f) => !f.isDirectory && f.isVideo).length;
        lines.add(
          '${kind.label}列根目录：成功 ${files.length} 条'
          '（文件夹$dirs 视频$videos）${sw.elapsedMilliseconds}ms',
        );
        final video = files.where((f) => !f.isDirectory && f.isVideo);
        if (video.isEmpty) {
          lines.add('${kind.label}取链：根目录无视频文件，跳过');
        } else {
          try {
            final stream = await driver
                .streamUrl(video.first)
                .timeout(const Duration(seconds: 30));
            final host = Uri.tryParse(stream.url)?.host ?? '未知host';
            lines.add(
              '${kind.label}取链：成功 host=$host '
              'Referer=${stream.headers.containsKey('Referer') ? '有' : '无'} '
              'UA=${stream.headers.containsKey('User-Agent') ? '有' : '无'}',
            );
          } catch (e) {
            lines.add('${kind.label}取链：失败 ${_truncate('$e')}');
          }
        }
      } catch (e) {
        lines.add(
          '${kind.label}列根目录：失败（${sw.elapsedMilliseconds}ms）${_truncate('$e')}',
        );
      } finally {
        // Persist rotated credential / generated deviceId.
        final after = driver.account;
        if (after.credential != account.credential ||
            after.extra.toString() != account.extra.toString()) {
          try {
            await state.saveCloudAccount(after);
          } catch (_) {}
        }
      }
    }
    if (!mounted) return;
    setState(() {
      _diagBusy = false;
      _panDiag = lines.join('\n');
    });
  }

  String _truncate(String s) {
    final flat = s.replaceAll('\n', ' ');
    return flat.length > 300 ? '${flat.substring(0, 300)}…' : flat;
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    return Scaffold(
      body: MochiBackground(
        child: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 48),
            children: [
              Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.arrow_back_rounded),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                  const Expanded(
                    child: Text(
                      '网盘凭据自检',
                      style: TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '构建标记：${AppInfo.buildMarker} · 已登录 '
                '${state.cloudAccounts.length} 个网盘账号。'
                '下面只显示长度与路径，不显示凭据内容。'
                '夸克键长度为 -1 或文件不存在，说明同步没写到蜘蛛读取的位置；'
                '__puus 缺失说明登录收获不完整，请到网盘页重新登录夸克。',
                style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(context).colorScheme.onSurface
                      .withValues(alpha: 0.75),
                ),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: _busy ? null : _resync,
                icon: const Icon(Icons.sync_rounded),
                label: Text(_busy ? '同步中…' : '一键重新同步（含会话刷新）'),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: _diagBusy ? null : _runPanDiag,
                icon: const Icon(Icons.fact_check_rounded),
                label: Text(
                  _diagBusy ? '三盘实测中…' : '一键实测三盘（123/移动139/迅雷列目录+取链）',
                ),
              ),
              if (_panDiag.isNotEmpty) ...[
                const SizedBox(height: 12),
                SelectableText(
                  _panDiag,
                  style: const TextStyle(fontSize: 12.5, height: 1.6),
                ),
              ],
              const SizedBox(height: 16),
              SelectableText(
                _report,
                style: const TextStyle(fontSize: 12.5, height: 1.6),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
