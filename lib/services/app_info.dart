import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

/// Version read from the installed package (Android PackageInfo via
/// platform channel), with a compile-time fallback for tests.
class AppInfo {
  static const fallbackVersion = '0.28.49';
  static const buildMarker = 'v0.28.49-no-ai-screening';
  static const _channel = MethodChannel('mochiplay/app_info');
  static String? _cached;

  static Future<String> version() async {
    if (_cached != null) return _cached!;
    try {
      final r = await _channel.invokeMapMethod<String, dynamic>('getVersion');
      final name = r?['versionName']?.toString() ?? '';
      final code = r?['versionCode'];
      _cached = name.isEmpty
          ? fallbackVersion
          : (code == null ? name : '$name ($code)');
    } catch (_) {
      _cached = fallbackVersion;
    }
    return _cached!;
  }

  /// Check GitHub Releases of the project repo. Returns a human
  /// readable result; never throws.
  static Future<String> checkUpdate() async {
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
        return '仓库尚未发布 Release，当前已是最新开发版 v$fallbackVersion';
      }
      if (r.statusCode != 200) return '检查更新失败：HTTP ${r.statusCode}';
      final j = jsonDecode(r.body) as Map<String, dynamic>;
      final tag = (j['tag_name'] ?? '').toString().replaceFirst('v', '');
      if (tag.isEmpty || tag == fallbackVersion) {
        return '当前已是最新版 v$fallbackVersion';
      }
      return '发现新版本 v$tag，可到 GitHub Releases 下载：\n${j['html_url'] ?? ''}';
    } catch (e) {
      return '检查更新失败：网络不可达（$e）';
    }
  }
}
