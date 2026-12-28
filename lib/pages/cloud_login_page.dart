import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../services/cloud_drives.dart';
import '../services/cloud_sms.dart';
import '../theme.dart';
import '../widgets/glass.dart';

/// Official login page opened directly in the native WebView
/// (v0.20). Where a drive has a dedicated login URL we go straight
/// there instead of landing on its homepage and making the user
/// hunt for the login entry on a desktop page:
/// - 阿里 / 天翼 already had dedicated login pages.
/// - 百度: passport login with the netdisk template, returning to
///   pan.baidu.com after login (BDUSS cookie is harvested as before).
/// - 123: `/login` instead of the homepage.
/// - 夸克 / 115 / 移动 / 迅雷 / UC: the official root *is* the
///   login surface (SPA login form/modal when signed out; no
///   separate login path is published), and the native side taps
///   the page's own 「登录」 entry if the form isn't showing yet.
/// - 光鸭 (v0.28.28): no web login page at all (www root is a
///   download-App page) and no device-code authorization; login
///   is in-app SMS direct, so the URL is '' and no route opens it.
/// - 哔哩哔哩: passport login page directly.
/// Hosts must stay within the native allow-list in
/// CloudLoginActivity (uc.cn / bilibili.com / guangyapan.com need
/// to be allow-listed there for the three v0.22 additions).
String officialCloudLoginUrl(CloudKind kind) => switch (kind) {
  CloudKind.aliyun => 'https://www.aliyundrive.com/sign/in',
  CloudKind.quark => 'https://pan.quark.cn/',
  CloudKind.pan115 => 'https://115.com/',
  CloudKind.tianyi => 'https://cloud.189.cn/web/login.html',
  CloudKind.baidu =>
    'https://passport.baidu.com/v2/?login&tpl=netdisk'
        '&u=https%3A%2F%2Fpan.baidu.com%2Fdisk%2Fmain',
  CloudKind.pan123 => 'https://www.123pan.com/login',
  CloudKind.mobile139 => 'https://yun.139.com/',
  CloudKind.xunlei => 'https://pan.xunlei.com/',
  CloudKind.uc => 'https://drive.uc.cn/',
  CloudKind.bilibili => 'https://passport.bilibili.com/login',
  CloudKind.guangya => '',
  // Spider-source slots: no official login page, paste-only.
  CloudKind.yihaopan ||
  CloudKind.panlian ||
  CloudKind.guazai ||
  CloudKind.woniu4k => '',
};

/// Login page for one cloud drive, styled like a mainstream SMS login.
///
/// - 阿里云盘 / 光鸭云盘: real in-app phone + SMS code form
///   (official endpoint; 光鸭 has no web login page to fall back to).
/// - 123 云盘: phone + password direct; SMS via official page.
/// - Others: SMS login happens on the drive's official page in a
///   native WebView (slider/risk checks are completed by the user
///   there); no fake in-app code form is shown for them.
/// Token/Cookie paste stays as an advanced fallback for every drive.
class CloudLoginPage extends StatefulWidget {
  const CloudLoginPage({
    super.key,
    required this.kind,
    this.initialPasteOpen = false,
  });

  final CloudKind kind;

  /// Open with the manual Cookie/token paste section expanded
  /// (account page's 「粘贴 Cookie」/「手动 Cookie」 entries).
  final bool initialPasteOpen;

  @override
  State<CloudLoginPage> createState() => _CloudLoginPageState();
}

class _CloudLoginPageState extends State<CloudLoginPage> {
  final _phoneCtrl = TextEditingController();
  final _codeCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  final _pasteCtrl = TextEditingController();
  final _sms = AliyunSmsLogin();
  final _guangyaSms = GuangyaSmsLogin();

  Timer? _timer;
  int _countdown = 0;
  bool _busy = false;
  bool _sending = false;
  bool _officialFailed = false;
  String? _error;
  String? _notice;

  CloudKind get kind => widget.kind;

  @override
  void dispose() {
    _timer?.cancel();
    _phoneCtrl.dispose();
    _codeCtrl.dispose();
    _passwordCtrl.dispose();
    _pasteCtrl.dispose();
    super.dispose();
  }

  String get _phone => _phoneCtrl.text.trim();

  bool get _phoneValid => RegExp(r'^1[3-9]\d{9}$').hasMatch(_phone);

  void _startCountdown() {
    _timer?.cancel();
    setState(() => _countdown = 60);
    _timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) return t.cancel();
      setState(() => _countdown--);
      if (_countdown <= 0) t.cancel();
    });
  }

  /// Saves [account] first, then verifies (v0.28.28): a completed
  /// login must never be discarded because the verification call
  /// hit an interface error （天翼 listFiles HTTP 400 / 123 list
  /// HTTP 404 after a successful official-page login). On verify
  /// failure the credential stays saved, the page stays open with
  /// a readable warning, and the user can retry reading the drive
  /// or log in again. Spider slots keep validate-then-save (their
  /// login() is a local format check, no network).
  Future<void> _verifyAndSave(CloudAccount account) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final appState = context.read<AppState>();
    if (kind.isSpiderSlot) {
      try {
        final verified = await CloudDriver.of(account).login();
        if (!mounted) return;
        await appState.saveCloudAccount(verified);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('${kind.label} Cookie 已保存（蜘蛛源取流槽位，未联网验证）'),
            duration: const Duration(seconds: 4),
          ),
        );
        Navigator.of(context).pop(true);
      } catch (e) {
        if (!mounted) return;
        setState(() => _error = _readable(e));
      } finally {
        if (mounted) setState(() => _busy = false);
      }
      return;
    }
    // 1) Persist the just-obtained credential before any verify.
    try {
      await appState.saveCloudAccount(account);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '凭据保存失败：${_readable(e)}';
      });
      return;
    }
    if (!mounted) return;
    // 2) Verify; success re-saves the driver's updated account
    // (fresh tokens / rotated cookies / display name).
    final driver = CloudDriver.of(account);
    try {
      final verified = await driver.login();
      if (!mounted) return;
      final warnings = await appState.saveCloudAccount(verified);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            warnings.isEmpty
                ? '${kind.label}登录成功'
                : '${kind.label}登录成功，但${warnings.join('；')}',
          ),
          duration: Duration(seconds: warnings.isEmpty ? 4 : 8),
        ),
      );
      Navigator.of(context).pop(true);
    } catch (e) {
      // Keep whatever the driver managed to refresh before the
      // failure (e.g. a fresh 123 token), then warn — the saved
      // credential from step 1 is NOT rolled back.
      try {
        final partial = driver.account;
        if (partial.credential.isNotEmpty ||
            (partial.extra['token']?.isNotEmpty ?? false)) {
          await appState.saveCloudAccount(partial);
        }
      } catch (_) {}
      if (!mounted) return;
      setState(
        () => _error =
            '凭据已保存，但验证未通过：${_readable(e)}。'
            '本次登录凭据已保留（不会因验证失败被丢弃），'
            '可先到网盘页重试读取；若仍失败，再重新登录。',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _readable(Object e) {
    final s = e.toString().replaceFirst('Exception: ', '');
    if (s.contains('TimeoutException')) return '请求超时，请检查网络后重试';
    if (s.contains('SocketException') || s.contains('Failed host lookup')) {
      return '网络连接失败，请检查网络后重试';
    }
    return s;
  }

  Future<void> _sendCode() async {
    if (!_phoneValid) {
      setState(() => _error = '请输入正确的 11 位手机号');
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
      _notice = null;
    });
    try {
      if (kind == CloudKind.guangya) {
        await _guangyaSms.sendCode(_phone);
      } else {
        await _sms.sendCode(_phone);
      }
      if (!mounted) return;
      _startCountdown();
      setState(() => _notice = '验证码已发送到 $_phone，请查收短信');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = _readable(e));
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _loginWithSms() async {
    if (!_phoneValid) {
      setState(() => _error = '请输入正确的 11 位手机号');
      return;
    }
    final code = _codeCtrl.text.trim();
    if (code.length < 4) {
      setState(() => _error = '请输入短信验证码');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final credential = kind == CloudKind.guangya
          ? await _guangyaSms.loginWithCode(_phone, code)
          : await _sms.loginWithCode(_phone, code);
      if (!mounted) return;
      await _verifyAndSave(CloudAccount(kind: kind, credential: credential));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = _readable(e);
      });
    }
  }

  Future<void> _loginWithPassword() async {
    final account = _phone;
    if (account.isEmpty || _passwordCtrl.text.isEmpty) {
      setState(() => _error = '请输入手机号和密码');
      return;
    }
    await _verifyAndSave(
      CloudAccount(
        kind: kind,
        credential: account,
        password: _passwordCtrl.text,
      ),
    );
  }

  /// Opens the drive's official login page directly (see
  /// [officialCloudLoginUrl]) in the native WebView. Cookie URLs,
  /// success markers and the token-extraction script are unchanged
  /// from cloud_sms.dart; only the landing URL is the direct login
  /// page instead of the homepage.
  Future<void> _openOfficialPage() async {
    if (kind == CloudKind.guangya) {
      // No web login page exists (download-App page only); SMS
      // direct above is the route. Never open that page again.
      setState(() => _error = '光鸭没有网页登录页，请用上方手机号 + 短信验证码登录');
      return;
    }
    setState(() {
      _busy = true;
      _officialFailed = false;
      _error = null;
      _notice =
          '正在打开${kind.label}官网登录页…'
          '页面可双指缩放、滑动，验证码输入框点按后键盘不会遮挡。';
    });
    try {
      const channel = MethodChannel('mochiplay/cloud_login');
      final r = await channel.invokeMapMethod<String, dynamic>(
        'openLoginPage',
        {
          'url': officialCloudLoginUrl(kind),
          'title': '${kind.label}官网登录',
          'cookieUrls': kind.cookieUrls,
          // Auto-return waits for the full paired marker set
          // （夸克 __pus+__puus 等）; manual 完成 is unaffected.
          'markers': kind.autoReturnCookieMarkers,
          'jsExtract': kind.jsExtract,
        },
      );
      if (!mounted) return;
      if (r == null) {
        setState(() {
          _busy = false;
          _notice = null;
        });
        return; // user cancelled
      }
      final result = CloudWebLoginResult(
        cookie: r['cookie']?.toString() ?? '',
        jsValue: r['jsValue']?.toString() ?? '',
      );
      setState(() => _notice = '已从官网页面返回，正在验证登录…');
      await _verifyAndSave(accountFromWebResult(kind, result));
      if (mounted && _error != null) {
        setState(() => _officialFailed = true);
      }
    } on MissingPluginException {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _notice = null;
        _officialFailed = true;
        _error = '当前平台不支持打开官方登录页，请用下方高级选项粘贴凭据';
      });
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _notice = null;
        _officialFailed = true;
        _error = '打开官网登录页失败：${e.message ?? e.code}，可点下方重试';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _notice = null;
        _officialFailed = true;
        _error = _readable(e);
      });
    }
  }

  Future<void> _loginWithPaste() async {
    final credential = _pasteCtrl.text.trim();
    if (credential.isEmpty) {
      setState(() => _error = '请先粘贴${kind.credentialLabel}');
      return;
    }
    // 123 advanced paste accepts a raw token (JWT) instead of account.
    if (kind == CloudKind.pan123 && credential.startsWith('eyJ')) {
      await _verifyAndSave(
        CloudAccount(kind: kind, credential: '', extra: {'token': credential}),
      );
      return;
    }
    await _verifyAndSave(CloudAccount(kind: kind, credential: credential));
  }

  @override
  Widget build(BuildContext context) {
    final mode = kind.loginMode;
    // Current saved account (v0.28): when re-logging in after an
    // expiry, say so plainly instead of looking like a first login.
    final existing = context
        .watch<AppState>()
        .cloudAccounts
        .where((a) => a.kind == kind)
        .firstOrNull;
    return Scaffold(
      body: MochiBackground(
        child: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 40),
            children: [
              Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.arrow_back_rounded),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                  Expanded(
                    child: Text(
                      kind.isSpiderSlot
                          ? '${kind.label} · 蜘蛛源取流槽位'
                          : '登录${kind.label}',
                      style: const TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              GlassCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                      child: Container(
                        width: 64,
                        height: 64,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(20),
                          gradient: const LinearGradient(
                            colors: [MochiColors.coral, Color(0xFF7A0C12)],
                          ),
                        ),
                        child: const Icon(
                          Icons.cloud_rounded,
                          color: Colors.white,
                          size: 34,
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    Text(
                      kind.label,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    if (existing != null && !kind.isSpiderSlot) ...[
                      const SizedBox(height: 8),
                      Text(
                        '当前已登录${existing.displayName.isEmpty ? '' : ' · ${existing.displayName}'}。'
                        '若提示登录失效或想换账号，在下方重新走一遍官网登录即可，'
                        '新凭据保存后会覆盖旧的（先保存、后验证，验证失败也不会丢弃）。',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 12.5,
                          height: 1.45,
                          color: MochiColors.teal,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    Text(
                      kind.loginModeNote,
                      style: TextStyle(
                        height: 1.45,
                        color: Theme.of(context).colorScheme.onSurface
                            .withValues(alpha: 0.82),
                      ),
                    ),
                    if (!kind.isSpiderSlot &&
                        officialCloudLoginUrl(kind).isNotEmpty)
                      const SizedBox(height: 8),
                    if (!kind.isSpiderSlot &&
                        officialCloudLoginUrl(kind).isNotEmpty)
                      Text(
                        '官网登录页直达：${officialCloudLoginUrl(kind)}',
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.4,
                          color: Theme.of(context).colorScheme.onSurface
                              .withValues(alpha: 0.65),
                        ),
                      ),
                    const SizedBox(height: 20),
                    if (mode == CloudLoginMode.pasteOnly)
                      ..._slotPasteForm(context)
                    else if (mode == CloudLoginMode.smsDirect)
                      ..._smsForm(context)
                    else if (mode == CloudLoginMode.passwordDirect)
                      ..._passwordForm(context)
                    else
                      ..._officialPageForm(context),
                    if (_notice != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        _notice!,
                        style: const TextStyle(color: MochiColors.teal),
                      ),
                    ],
                    if (_busy) ...[
                      const SizedBox(height: 12),
                      const LinearProgressIndicator(),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                          height: 1.4,
                        ),
                      ),
                      if (_officialFailed) ...[
                        const SizedBox(height: 10),
                        OutlinedButton.icon(
                          onPressed: _busy ? null : _openOfficialPage,
                          icon: const Icon(Icons.refresh_rounded),
                          label: const Text('重试打开官网登录页'),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size.fromHeight(48),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                            ),
                          ),
                        ),
                      ],
                    ],
                    const SizedBox(height: 16),
                    Text(
                      kind.isSpiderSlot
                          ? '凭据经本机系统加密后保存，仅用于蜘蛛源取流；'
                                '导出配置默认不包含。'
                          : '凭据只保存在本机，导出配置默认不包含。'
                                '登录即表示你同意${kind.label}官方服务协议。',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(context).colorScheme.onSurface
                            .withValues(alpha: 0.65),
                      ),
                    ),
                  ],
                ),
              ),
              if (!kind.isSpiderSlot) ...[
                const SizedBox(height: 12),
                _advancedPaste(context),
              ],
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _phoneField({String hint = '请输入手机号', bool digitsOnly = true}) =>
      [
        TextField(
          controller: _phoneCtrl,
          keyboardType: digitsOnly ? TextInputType.phone : TextInputType.text,
          maxLength: digitsOnly ? 11 : null,
          inputFormatters: digitsOnly
              ? [FilteringTextInputFormatter.digitsOnly]
              : null,
          decoration: InputDecoration(
            hintText: hint,
            counterText: '',
            prefixIcon: const Padding(
              padding: EdgeInsets.only(left: 12, right: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('+86', style: TextStyle(fontWeight: FontWeight.w700)),
                  Icon(Icons.arrow_drop_down_rounded, size: 18),
                ],
              ),
            ),
            prefixIconConstraints: const BoxConstraints(minWidth: 0),
            border: const OutlineInputBorder(),
          ),
        ),
      ];

  List<Widget> _smsForm(BuildContext context) => [
    ..._phoneField(),
    const SizedBox(height: 12),
    Row(
      children: [
        Expanded(
          child: TextField(
            controller: _codeCtrl,
            keyboardType: TextInputType.number,
            maxLength: 8,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: const InputDecoration(
              hintText: '请输入验证码',
              counterText: '',
              prefixIcon: Icon(Icons.sms_rounded),
              border: OutlineInputBorder(),
            ),
          ),
        ),
        const SizedBox(width: 10),
        OutlinedButton(
          onPressed: (_busy || _sending || _countdown > 0) ? null : _sendCode,
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(118, 56),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
          child: Text(
            _sending
                ? '发送中…'
                : _countdown > 0
                ? '$_countdown 秒后重发'
                : '获取验证码',
          ),
        ),
      ],
    ),
    const SizedBox(height: 16),
    FilledButton(
      onPressed: _busy ? null : _loginWithSms,
      style: FilledButton.styleFrom(
        minimumSize: const Size.fromHeight(52),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      child: Text(_busy ? '正在登录…' : '登录'),
    ),
    if (kind != CloudKind.guangya) ...[
      const SizedBox(height: 10),
      OutlinedButton.icon(
        onPressed: _busy ? null : _openOfficialPage,
        icon: const Icon(Icons.open_in_browser_rounded),
        label: const Text('直达官网登录页（短信/扫码）'),
        style: OutlinedButton.styleFrom(
          minimumSize: const Size.fromHeight(48),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
      ),
    ],
  ];

  List<Widget> _passwordForm(BuildContext context) => [
    ..._phoneField(hint: '请输入手机号（或邮箱账号）', digitsOnly: false),
    const SizedBox(height: 12),
    TextField(
      controller: _passwordCtrl,
      obscureText: true,
      decoration: const InputDecoration(
        hintText: '请输入密码',
        prefixIcon: Icon(Icons.lock_rounded),
        border: OutlineInputBorder(),
      ),
    ),
    const SizedBox(height: 16),
    FilledButton(
      onPressed: _busy ? null : _loginWithPassword,
      style: FilledButton.styleFrom(
        minimumSize: const Size.fromHeight(52),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      child: Text(_busy ? '正在登录…' : '登录'),
    ),
    const SizedBox(height: 10),
    OutlinedButton.icon(
      onPressed: _busy ? null : _openOfficialPage,
      icon: const Icon(Icons.sms_rounded),
      label: const Text('短信验证码登录（直达官网登录页）'),
      style: OutlinedButton.styleFrom(
        minimumSize: const Size.fromHeight(48),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
    ),
  ];

  List<Widget> _officialPageForm(BuildContext context) => [
    const _StepRow(n: '1', text: '点下方按钮，直达官网登录页（不经官网首页绕路）'),
    const _StepRow(
      n: '2',
      text: '在官方页面完成登录（手机号短信验证码/扫码/密码，如有滑块验证请一并完成）；页面可双指缩放、上下左右滑动',
    ),
    const _StepRow(n: '3', text: '登录成功后自动返回；若没自动返回，点官方页右上角「完成」'),
    const SizedBox(height: 16),
    FilledButton.icon(
      onPressed: _busy ? null : _openOfficialPage,
      icon: const Icon(Icons.sms_rounded),
      label: Text(_busy ? '正在打开官网登录页…' : '官网登录（直达官网登录页）'),
      style: FilledButton.styleFrom(
        minimumSize: const Size.fromHeight(52),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
    ),
  ];

  /// Slot form: paste Cookie + save. No official page, no fake
  /// verification — the note says exactly that.
  List<Widget> _slotPasteForm(BuildContext context) => [
    Align(
      alignment: Alignment.centerLeft,
      child: Text(kind.loginHint, style: const TextStyle(height: 1.45)),
    ),
    const SizedBox(height: 12),
    TextField(
      controller: _pasteCtrl,
      maxLines: 4,
      decoration: const InputDecoration(
        labelText: 'Cookie',
        hintText: 'name=value; name2=value2',
        border: OutlineInputBorder(),
      ),
    ),
    const SizedBox(height: 12),
    FilledButton(
      onPressed: _busy ? null : _loginWithPaste,
      style: FilledButton.styleFrom(
        minimumSize: const Size.fromHeight(52),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      child: Text(_busy ? '正在保存…' : '保存 Cookie'),
    ),
  ];

  Widget _advancedPaste(BuildContext context) {
    return GlassCard(
      padding: EdgeInsets.zero,
      child: ExpansionTile(
        shape: const Border(),
        initiallyExpanded: widget.initialPasteOpen,
        title: const Text(
          '高级选项：粘贴 token / Cookie',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
        subtitle: const Text('官方页登录失败时才需要，一般不用'),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: Text(kind.loginHint, style: const TextStyle(height: 1.45)),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _pasteCtrl,
            maxLines: 4,
            decoration: InputDecoration(
              labelText: kind == CloudKind.pan123
                  ? 'token（eyJ… 开头）'
                  : kind == CloudKind.xunlei
                  ? 'Cookie + Authorization / token JSON'
                  : kind == CloudKind.guangya
                  ? 'token JSON / access_token / Cookie'
                  : kind.credentialLabel,
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: _busy ? null : _loginWithPaste,
            style: OutlinedButton.styleFrom(
              minimumSize: const Size.fromHeight(48),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
            child: const Text('用粘贴的凭据登录'),
          ),
        ],
      ),
    );
  }
}

class _StepRow extends StatelessWidget {
  const _StepRow({required this.n, required this.text});
  final String n;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CircleAvatar(
            radius: 11,
            backgroundColor: MochiColors.coral,
            child: Text(
              n,
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: const TextStyle(height: 1.4))),
        ],
      ),
    );
  }
}
