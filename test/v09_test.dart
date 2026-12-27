import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/cloud_drives.dart';
import 'package:mochiplay/services/store.dart';
import 'package:mochiplay/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('v0.9 cloud accounts', () {
    test('export JSON excludes credential by default', () {
      const account = CloudAccount(
        kind: CloudKind.aliyun,
        credential: 'secret-refresh-token',
        displayName: 'tester',
        extra: {'accessToken': 'secret-access'},
      );
      final exported = jsonEncode(account.toJson());
      expect(exported.contains('secret'), isFalse);
      final withCred = jsonEncode(account.toJson(includeCredential: true));
      expect(withCred.contains('secret-refresh-token'), isTrue);
    });

    test('account round-trips through JSON', () {
      const account = CloudAccount(
        kind: CloudKind.quark,
        credential: 'cookie-value',
        displayName: 'nick',
      );
      final back = CloudAccount.fromJson(
        account.toJson(includeCredential: true),
      );
      expect(back.kind, CloudKind.quark);
      expect(back.credential, 'cookie-value');
      expect(back.displayName, 'nick');
    });

    test('every drive has a login hint and label', () {
      for (final kind in CloudKind.values) {
        expect(kind.label, isNotEmpty);
        expect(kind.loginHint, isNotEmpty);
        expect(kind.credentialLabel, isNotEmpty);
      }
    });

    test('cloud file type detection', () {
      const v = CloudFile(id: '1', name: 'Movie.MKV', isDirectory: false);
      const s = CloudFile(id: '2', name: 'Movie.zh.srt', isDirectory: false);
      expect(v.isVideo, isTrue);
      expect(s.isSubtitle, isTrue);
      expect(v.isSubtitle, isFalse);
    });
  });

  group('v0.9 settings', () {
    test('new fields round-trip', () {
      const s = AppSettings(
        sleepTimerMinutes: 30,
        backgroundPlay: true,
        rememberRate: false,
        lastRate: 1.5,
        resumePrompt: false,
        searchHistory: ['a', 'b'],
        gestureHintShown: true,
      );
      final back = AppSettings.fromJson(s.toJson());
      expect(back.sleepTimerMinutes, 30);
      expect(back.backgroundPlay, isTrue);
      expect(back.rememberRate, isFalse);
      expect(back.lastRate, 1.5);
      expect(back.resumePrompt, isFalse);
      expect(back.searchHistory, ['a', 'b']);
      expect(back.gestureHintShown, isTrue);
    });
  });

  group('v0.9 builtin sample removal', () {
    test('upgrade strips builtin sources, keeps user sources', () async {
      SharedPreferences.setMockInitialValues({
        'seeded_v1': true,
        'sources_v1': jsonEncode([
          const SubscriptionSource(
            id: 'builtin-catalog',
            name: '糯米精选（开放素材）',
            url: 'asset://assets/sample_catalog.json',
            type: SourceType.asset,
            builtin: true,
          ).toJson(),
          const SubscriptionSource(
            id: 'builtin-live',
            name: '官方测试直播流',
            url: 'asset://assets/sample_live.m3u',
            type: SourceType.asset,
            builtin: true,
          ).toJson(),
          const SubscriptionSource(
            id: 'user-1',
            name: '我的源',
            url: 'https://example.com/list.m3u',
          ).toJson(),
        ]),
      });
      final state = AppState(await Store.open());
      await state.init();
      expect(state.sources.map((s) => s.id), ['user-1']);
    });

    test('fresh install has no builtin sources', () async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState(await Store.open());
      await state.init();
      expect(state.sources, isEmpty);
    });
  });
}
