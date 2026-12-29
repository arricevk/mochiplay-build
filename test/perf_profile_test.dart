import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/pages/settings_page.dart'
    show compareVersionStrings, parseVersionString;
import 'package:mochiplay/services/drpy_engine.dart';
import 'package:mochiplay/services/hls_proxy.dart';
import 'package:mochiplay/services/perf_profile.dart';
import 'package:mochiplay/services/spider_jar.dart';
import 'package:mochiplay/services/store.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mochiplay/settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PerfProfile tiers', () {
    test('standard v0.19 tightened parameter table (proxy cap v0.24)', () {
      const p = PerfProfile.standard;
      expect(p.isSmooth, isFalse);
      // Tightened in v0.19 (was 200 / 64 MiB / 360 / 900 / 128 MiB
      // / Flutter-default 250 cacheExtent). Proxy cap 96 -> 64 MiB
      // in v0.24 and is now global across sessions.
      expect(p.imageCacheMaxImages, 100);
      expect(p.imageCacheMaxBytes, 28 << 20);
      expect(p.posterDecodeWidth, 260);
      expect(p.heroDecodeWidth, 640);
      expect(p.proxyCacheCapBytes, 96 << 20);
      expect(p.listCacheExtent, 160);
      // Playback-network budgets unchanged.
      expect(p.prefetchSegments, HlsProxy.prefetchAhead);
      expect(p.prefetchMaxSegments, 24);
      expect(p.prefetchConcurrency, HlsProxy.prefetchConcurrency);
      expect(p.prefetchMaxConcurrency, 12);
      expect(p.filePrefetchBlocks, HlsProxy.filePrefetchBlocks);
      expect(p.mpvCacheCapMb, 384);
      expect(p.defaultQualityCapHeight, isNull);
      expect(p.backgroundConcurrency, 4);
      expect(p.deepBackgroundConcurrency, 2);
      expect(p.maxConnectionsPerHost, 16);
      expect(p.nestedCacheMaxChars, 12 << 20);
    });

    test('smooth parameter table unchanged (no low-end regression)', () {
      const s = PerfProfile.smooth;
      expect(s.imageCacheMaxImages, 60);
      expect(s.imageCacheMaxBytes, 16 << 20);
      expect(s.posterDecodeWidth, 160);
      expect(s.heroDecodeWidth, 420);
      expect(s.prefetchSegments, 6);
      expect(s.prefetchMaxSegments, 8);
      expect(s.prefetchConcurrency, 3);
      expect(s.prefetchMaxConcurrency, 4);
      expect(s.proxyCacheCapBytes, 32 << 20);
      expect(s.filePrefetchBlocks, 2);
      expect(s.mpvCacheCapMb, 96);
      expect(s.defaultQualityCapHeight, 720);
      expect(s.backgroundConcurrency, 2);
      expect(s.deepBackgroundConcurrency, 1);
      expect(s.maxConnectionsPerHost, 8);
      // New in v0.19 (was Flutter's 250 default).
      expect(s.listCacheExtent, 120);
      expect(s.nestedCacheMaxChars, 6 << 20);
    });

    test('nested cache eviction: count + total-char budgets', () {
      // Under both budgets: keep all.
      expect(
        nestedCacheEvictCount(
          [100, 200, 300],
          maxEntries: 32,
          maxChars: 12 << 20,
        ),
        0,
      );
      // Count cap (unchanged 32).
      expect(
        nestedCacheEvictCount(
          List.filled(35, 10),
          maxEntries: PerfProfile.nestedCacheMaxEntries,
          maxChars: 12 << 20,
        ),
        3,
      );
      // Char budget: 4 x 4M chars into 12M -> evict oldest 1.
      // (Was count-only: 32 entries x up to 32 MiB text each.)
      expect(
        nestedCacheEvictCount(
          [4 << 20, 4 << 20, 4 << 20, 4 << 20],
          maxEntries: 32,
          maxChars: 12 << 20,
        ),
        1,
      );
      // A single oversized newest entry is kept (evicting it
      // only forces re-downloading the list just fetched).
      expect(
        nestedCacheEvictCount([20 << 20], maxEntries: 32, maxChars: 12 << 20),
        0,
      );
      expect(
        nestedCacheEvictCount(
          [20 << 20, 20 << 20],
          maxEntries: 32,
          maxChars: 12 << 20,
        ),
        1,
      );
    });

    test('smooth shrinks every budget', () {
      const s = PerfProfile.smooth;
      const p = PerfProfile.standard;
      expect(s.isSmooth, isTrue);
      expect(s.imageCacheMaxBytes, lessThan(p.imageCacheMaxBytes));
      expect(s.imageCacheMaxImages, lessThan(p.imageCacheMaxImages));
      expect(s.posterDecodeWidth, lessThan(p.posterDecodeWidth));
      expect(s.heroDecodeWidth, lessThan(p.heroDecodeWidth));
      expect(s.prefetchMaxSegments, lessThan(p.prefetchSegments));
      expect(s.prefetchMaxConcurrency, lessThan(p.prefetchConcurrency));
      expect(s.proxyCacheCapBytes, lessThan(p.proxyCacheCapBytes));
      expect(s.filePrefetchBlocks, lessThan(p.filePrefetchBlocks));
      expect(s.mpvCacheCapMb, lessThan(p.mpvCacheCapMb));
      expect(s.defaultQualityCapHeight, 720);
      expect(s.backgroundConcurrency, lessThan(p.backgroundConcurrency));
      expect(s.listCacheExtent, lessThan(p.listCacheExtent));
    });
  });

  group('SmoothMode resolution', () {
    const lowRam = DeviceMemoryInfo(isLowRamDevice: true);
    const twoGb = DeviceMemoryInfo(totalMemBytes: 2 * 1024 * 1024 * 1024);
    const threeGb = DeviceMemoryInfo(totalMemBytes: 3 * 1024 * 1024 * 1024);
    const eightGb = DeviceMemoryInfo(
      totalMemBytes: 8 * 1024 * 1024 * 1024,
      memoryClassMb: 512,
    );
    const smallClass = DeviceMemoryInfo(
      totalMemBytes: 8 * 1024 * 1024 * 1024,
      memoryClassMb: 128,
    );
    // v0.24 widened thresholds: nominal-4 GB phone (~3.6 GiB
    // reported, e.g. Redmi Note 9) and 256 MiB memory class are
    // low-end now; 6 GB / 512 MiB class stays standard.
    const fourGb = DeviceMemoryInfo(
      totalMemBytes: 36 * 1024 * 1024 * 1024 ~/ 10,
      memoryClassMb: 256,
    );
    const sixGb = DeviceMemoryInfo(
      totalMemBytes: 6 * 1024 * 1024 * 1024,
      memoryClassMb: 512,
    );

    test('auto enables smooth only on low-end devices', () {
      expect(PerfProfile.resolve(SmoothMode.auto, lowRam).isSmooth, isTrue);
      expect(PerfProfile.resolve(SmoothMode.auto, twoGb).isSmooth, isTrue);
      expect(PerfProfile.resolve(SmoothMode.auto, threeGb).isSmooth, isTrue);
      expect(PerfProfile.resolve(SmoothMode.auto, smallClass).isSmooth, isTrue);
      expect(fourGb.isLowEnd, isTrue);
      expect(PerfProfile.resolve(SmoothMode.auto, fourGb).isSmooth, isTrue);
      expect(sixGb.isLowEnd, isFalse);
      expect(PerfProfile.resolve(SmoothMode.auto, sixGb).isSmooth, isFalse);
      expect(PerfProfile.resolve(SmoothMode.auto, eightGb).isSmooth, isFalse);
      // Unmeasured hardware must not be punished.
      expect(PerfProfile.resolve(SmoothMode.auto, null).isSmooth, isFalse);
      expect(
        PerfProfile.resolve(SmoothMode.auto, DeviceMemoryInfo.unknown).isSmooth,
        isFalse,
      );
    });

    test('on/off override detection', () {
      expect(PerfProfile.resolve(SmoothMode.on, eightGb).isSmooth, isTrue);
      expect(PerfProfile.resolve(SmoothMode.off, lowRam).isSmooth, isFalse);
    });

    test('device info parses native map', () {
      final info = DeviceMemoryInfo.fromMap({
        'isLowRamDevice': true,
        'totalMemBytes': 2 * 1024 * 1024 * 1024,
        'availMemBytes': 512 * 1024 * 1024,
        'memoryClassMb': 128,
        'largeMemoryClassMb': 256,
        'lowMemory': false,
      });
      expect(info.isLowRamDevice, isTrue);
      expect(info.isLowEnd, isTrue);
      expect(info.summary, contains('低内存'));
    });
  });

  group('tier helpers', () {
    test('720p default never overrides a user choice', () {
      const s = PerfProfile.smooth;
      expect(s.effectiveQuality(PlaybackQuality.auto), PlaybackQuality.p720);
      expect(s.effectiveQuality(PlaybackQuality.p1080), PlaybackQuality.p1080);
      expect(
        s.effectiveQuality(PlaybackQuality.auto, userExplicitlyChose: true),
        PlaybackQuality.auto,
      );
      expect(
        PerfProfile.standard.effectiveQuality(PlaybackQuality.auto),
        PlaybackQuality.auto,
      );
    });

    test('screening concurrency capped only in smooth mode', () {
      expect(PerfProfile.smooth.effectiveScreeningConcurrency(6), 2);
      expect(PerfProfile.smooth.effectiveScreeningConcurrency(1), 1);
      expect(PerfProfile.standard.effectiveScreeningConcurrency(12), 4);
      expect(PerfProfile.standard.effectiveScreeningConcurrency(99), 4);
    });

    test('mpv cache clamp', () {
      expect(PerfProfile.smooth.clampMpvCacheMb(512), 96);
      expect(PerfProfile.smooth.clampMpvCacheMb(64), 64);
      expect(PerfProfile.standard.clampMpvCacheMb(512), 384);
      expect(PerfProfile.standard.clampMpvCacheMb(1), 16);
    });

    test('trim severity mapping', () {
      expect(trimSeverity(0), 0);
      expect(trimSeverity(TrimLevel.runningModerate), 1);
      expect(trimSeverity(TrimLevel.runningLow), 1);
      // v0.19: critical clears outright (was severity 1).
      expect(trimSeverity(TrimLevel.runningCritical), 2);
      expect(trimSeverity(TrimLevel.uiHidden), 2);
      expect(trimSeverity(TrimLevel.background), 2);
      expect(trimSeverity(TrimLevel.complete), 2);
    });

    test('decode width = display x dpr clamped to tier cap', () {
      const p = PerfProfile.standard;
      // 3-col grid card ~117dp: DPR 2 fits, DPR 3 clamps to 300.
      expect(p.posterDecodeWidthFor(117, 2), 234);
      expect(p.posterDecodeWidthFor(117, 3), 260);
      // Channel thumb 46dp.
      expect(p.posterDecodeWidthFor(46, 3), 138);
      expect(p.posterDecodeWidthFor(46, 1), 48); // floor
      // Hero ~366dp wide.
      expect(p.heroDecodeWidthFor(366, 1.5), 549);
      expect(p.heroDecodeWidthFor(366, 3), 640);
      // Unknown geometry falls back to the cap.
      expect(p.posterDecodeWidthFor(0, 3), 260);
      expect(p.heroDecodeWidthFor(double.nan, 2), 640);
      // Smooth caps bind sooner.
      expect(PerfProfile.smooth.posterDecodeWidthFor(117, 3), 160);
      expect(PerfProfile.smooth.heroDecodeWidthFor(366, 3), 420);
    });

    test('clampDecodeWidth mirrors PosterImage request classes', () {
      const p = PerfProfile.standard;
      expect(p.clampDecodeWidth(144), 144); // channel thumb
      expect(p.clampDecodeWidth(360), 260); // grid default request
      expect(p.clampDecodeWidth(900), 640); // hero request
      expect(p.clampDecodeWidth(0), 260);
      expect(PerfProfile.smooth.clampDecodeWidth(360), 160);
      expect(PerfProfile.smooth.clampDecodeWidth(900), 420);
    });
  });

  group('v0.19 standard-tier memory behaviour', () {
    tearDown(() => PerfProfile.standard.applyToImageCache());

    test('trim halves standard caps, resume restores them', () {
      final service = PerfProfileService(
        const MethodChannel('mochiplay/perf_trim_test'),
      );
      PerfProfile.standard.applyToImageCache();
      final cache = PaintingBinding.instance.imageCache;
      expect(cache.maximumSize, 100);
      expect(cache.maximumSizeBytes, 28 << 20);

      service.handleTrimMemory(TrimLevel.runningLow);
      expect(cache.maximumSize, 50);
      expect(cache.maximumSizeBytes, 14 << 20);
      // Repeated trim is idempotent (halves the tier caps, not
      // the already-halved cache values).
      service.handleTrimMemory(TrimLevel.runningModerate);
      expect(cache.maximumSize, 50);

      service.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(cache.maximumSize, 100);
      expect(cache.maximumSizeBytes, 28 << 20);
    });

    test('critical trim clears and halves; ignore level is a no-op', () {
      final service = PerfProfileService(
        const MethodChannel('mochiplay/perf_trim_test2'),
      );
      PerfProfile.standard.applyToImageCache();
      service.handleTrimMemory(0);
      final cache = PaintingBinding.instance.imageCache;
      expect(cache.maximumSize, 100);
      service.handleTrimMemory(TrimLevel.runningCritical);
      expect(cache.currentSize, 0);
      expect(cache.maximumSize, 50);
    });

    testWidgets('playback observer releases only when player active', (
      tester,
    ) async {
      var active = false;
      var releases = 0;
      final observer = PlaybackImageCacheObserver(
        isPlaybackActive: () => active,
        onRelease: () => releases++,
        recheckDelay: Duration.zero,
      );
      final route = MaterialPageRoute<void>(builder: (_) => const SizedBox());
      // Non-playback push (settings etc.): no release.
      observer.didPush(route, null);
      await tester.pump();
      expect(releases, 0);
      // Player became active: release on push and on replace
      // (channel switch), never on pop.
      active = true;
      observer.didPush(route, null);
      await tester.pump();
      expect(releases, 1);
      observer.didReplace(newRoute: route, oldRoute: route);
      await tester.pump();
      expect(releases, 2);
      observer.didPop(route, null);
      await tester.pump();
      expect(releases, 2);
    });
  });

  group('v0.19 aggregation cache + chunked encode', () {
    MediaEntry entry(String id, String title) => MediaEntry(
      id: id,
      title: title,
      url: 'https://example.com/$id.m3u8',
      kind: MediaKind.vod,
      poster: 'p.jpg',
      group: '国产剧',
      sourceId: 'src1',
    );

    test('displayEntries reuses result for same elements', () async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState(await Store.open());
      final a = entry('1', '庆余年');
      final b = entry('2', '繁花');
      final first = state.displayEntries([a, b]);
      // Fresh list, same element identities (the .where().toList()
      // pattern in home/vod): identical result, no re-allocation.
      final second = state.displayEntries([a, b]);
      expect(identical(first, second), isTrue);
      expect(identical(first.first, second.first), isTrue);
      // Different elements/order recompute.
      final third = state.displayEntries([b, a]);
      expect(identical(first, third), isFalse);
      expect(third.first.representative.id, '2');
      // cardEntry/sourceCount are computed once and cached.
      final agg = AggregatedEntry(representative: a, entries: [a, b]);
      expect(identical(agg.cardEntry, agg.cardEntry), isTrue);
      expect(agg.sourceCount, 1);
    });

    test('chunked JSON encode is byte-identical to one-shot', () {
      final items = [
        for (var i = 0; i < 1000; i++) {'i': i, 't': '剧$i'},
      ];
      expect(
        encodeJsonListChunked(items, (e) => e, chunkSize: 256),
        jsonEncode(items),
      );
      expect(encodeJsonListChunked(<int>[], (e) => {'e': e}), '[]');
      expect(
        encodeJsonListChunked([1, 2, 3], (e) => {'e': e}, chunkSize: 2),
        '[{"e":1},{"e":2},{"e":3}]',
      );
    });
  });

  group('SegmentCache trim/cap', () {
    test('setCapBytes and trimToBytes evict LRU first', () {
      final cache = SegmentCache(10);
      cache.put('a', Uint8List(4));
      cache.put('b', Uint8List(4));
      cache.put('c', Uint8List(4)); // evicts a
      expect(cache.contains('a'), isFalse);
      expect(cache.bytes, 8);
      cache.trimToBytes(4);
      expect(cache.contains('b'), isFalse);
      expect(cache.contains('c'), isTrue);
      cache.put('d', Uint8List(4));
      cache.setCapBytes(4);
      expect(cache.bytes, 4);
      expect(cache.contains('d'), isTrue);
    });
  });

  group('approval digests + session grants', () {
    test('hash digest is first8…last4', () {
      expect(
        approvalHashDigest('0123456789abcdef0123456789abcdef'),
        '01234567…cdef',
      );
      expect(approvalHashDigest('short'), 'short');
      expect(approvalHashDigest(''), '未声明');
      expect(
        approvalSourceHost('https://cdn.example.com/a/b.jar'),
        'cdn.example.com',
      );
      expect(approvalSourceHost(''), '未知域名');
    });

    test('jar changed detection is conservative', () {
      const site = VodSite(
        key: 'k',
        name: 'n',
        api: 'csp_X',
        type: 3,
        jarUrl: 'https://x.example/spider.jar',
        jarMd5: 'aaaaaaaabbbbbbbbccccccccdddddddd',
      );
      expect(jarApprovalChanged(site, const []), isFalse);
      expect(
        jarApprovalChanged(site, const ['url:https://x.example/spider.jar']),
        isTrue,
      );
      expect(jarApprovalChanged(site, [site.jarApprovalKey]), isFalse);
    });

    test('session-only grants are memory-only and revocable', () {
      SessionCodeApprovals.clearAll();
      SessionCodeApprovals.grantJarOnce('md5:abc');
      SessionCodeApprovals.grantDrpyOnce('https://r.example/rule.js');
      expect(SessionCodeApprovals.jarOnceApproved('md5:abc'), isTrue);
      expect(
        SessionCodeApprovals.drpyOnceApproved('https://r.example/rule.js'),
        isTrue,
      );
      // A changed jar/rule is a different key and asks again.
      expect(SessionCodeApprovals.jarOnceApproved('md5:def'), isFalse);
      SessionCodeApprovals.revokeJarOnce('md5:abc');
      expect(SessionCodeApprovals.jarOnceApproved('md5:abc'), isFalse);
      SessionCodeApprovals.clearAll();
      expect(SessionCodeApprovals.drpyOnceKeys, isEmpty);
    });

    test('drpy rule hash is stable and URL-sensitive', () {
      final a = drpyRuleUrlHash('https://r.example/rule.js');
      expect(a, drpyRuleUrlHash('https://r.example/rule.js'));
      expect(a.length, 16);
      expect(a, isNot(drpyRuleUrlHash('https://r.example/other.js')));
      expect(approvalHashDigest(a), '${a.substring(0, 8)}…${a.substring(12)}');
    });

    test('drpy gate honours session grants', () {
      const site = VodSite(
        key: 'k',
        name: 'n',
        api: 'https://r.example/drpy.js',
        type: 3,
        ext: 'https://r.example/rule.js',
      );
      expect(site.kind, SiteKind.drpy);
      expect(
        drpyGateState(site, enabled: true, approved: const []),
        DrpyGateState.needsApproval,
      );
      expect(
        drpyGateState(
          site,
          enabled: true,
          approved: const [],
          sessionApproved: {drpyApprovalKeyOf(site)},
        ),
        DrpyGateState.approved,
      );
      expect(
        drpyGateState(
          site,
          enabled: false,
          approved: const [],
          sessionApproved: {drpyApprovalKeyOf(site)},
        ),
        DrpyGateState.disabled,
      );
    });
  });

  group('update version compare', () {
    test('parse extracts dotted version', () {
      expect(parseVersionString('v0.18.0'), '0.18.0');
      expect(parseVersionString('0.17.0 (17)'), '0.17.0');
      expect(parseVersionString(''), '');
      expect(parseVersionString('dev'), '');
    });

    test('compare orders versions', () {
      expect(compareVersionStrings('0.17.0', '0.18.0'), lessThan(0));
      expect(compareVersionStrings('0.18.0', '0.17.9'), greaterThan(0));
      expect(compareVersionStrings('1.2', '1.2.0'), 0);
      expect(compareVersionStrings('v2.0.0', '10.0.0'), lessThan(0));
    });
  });

  group('approval dialogs', () {
    Future<CodeApprovalDecision?> pumpJar(WidgetTester tester) async {
      CodeApprovalDecision? result;
      const site = VodSite(
        key: 'k',
        name: '测试站',
        api: 'csp_X',
        type: 3,
        jarUrl: 'https://cdn.example.com/spider.jar',
        jarMd5: '0123456789abcdef0123456789abcdef',
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async =>
                  result = await showJarApprovalDialog(context, site: site),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      return result;
    }

    testWidgets('jar dialog shows host + md5 digest + 3 choices', (
      tester,
    ) async {
      await pumpJar(tester);
      expect(find.text('cdn.example.com'), findsOneWidget);
      expect(find.text('01234567…cdef'), findsOneWidget);
      expect(find.text('仅本次允许'), findsOneWidget);
      expect(find.text('始终允许'), findsOneWidget);
      expect(find.text('取消'), findsOneWidget);
    });

    testWidgets('drpy dialog shows host + rule hash digest', (tester) async {
      const site = VodSite(
        key: 'k',
        name: '规则站',
        api: 'https://rules.example.com/drpy.js',
        type: 3,
        ext: 'https://rules.example.com/rule.js',
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDrpyApprovalDialog(context, site: site),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('rules.example.com'), findsOneWidget);
      expect(
        find.text(
          approvalHashDigest(
            drpyRuleUrlHash('https://rules.example.com/rule.js'),
          ),
        ),
        findsOneWidget,
      );
      expect(find.text('仅本次允许'), findsOneWidget);
    });
  });

  group('PerfProfileService channel', () {
    test('applySmoothMode resolves via native snapshot', () async {
      const channel = MethodChannel('mochiplay/perf_test');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getMemoryInfo') {
          return {
            'isLowRamDevice': true,
            'totalMemBytes': 2 * 1024 * 1024 * 1024,
            'memoryClassMb': 128,
          };
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final service = PerfProfileService(channel);
      final auto = await service.applySmoothMode(SmoothMode.auto);
      expect(auto.isSmooth, isTrue);
      expect(service.current.isSmooth, isTrue);
      final off = await service.applySmoothMode(SmoothMode.off);
      expect(off.isSmooth, isFalse);
    });
  });
}
