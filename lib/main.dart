import 'dart:async';
import 'dart:isolate';
import 'dart:ui';

import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:provider/provider.dart';

import 'app_state.dart';
import 'pages/home_tab.dart';
import 'pages/live_tab.dart';
import 'pages/mine_tab.dart';
import 'pages/sniff_tab.dart';
import 'pages/sources_tab.dart';
import 'pages/vod_tab.dart';
import 'services/error_log.dart';
import 'services/hls_proxy.dart';
import 'services/perf_profile.dart';
import 'services/playback_manager.dart';
import 'services/site_engine.dart';
import 'services/store.dart';
import 'theme.dart';

Future<void> main() async {
  // v0.28.17: merge native crash/exit entries (cacheDir file)
  // into the exportable log before anything else, so the
  // previous process's death reason is the first thing in it.
  ErrorLog.mergeNativeCrashLog();
  // Isolate errors (v0.28.17): background isolates (screening /
  // parsing) had no handler at all; breadcrumb synchronously.
  Isolate.current.addErrorListener(
    RawReceivePort((dynamic pair) {
      try {
        final list = pair as List;
        ErrorLog.recordSync(
          'Isolate',
          list.isNotEmpty ? '${list[0]}' : 'unknown',
          list.length > 1 && list[1] != null
              ? StackTrace.fromString('${list[1]}')
              : null,
        );
      } catch (_) {}
    }).sendPort,
  );
  // Global async error capture (v0.8): uncaught zone errors are
  // logged instead of killing the app silently. Synchronous
  // breadcrumb first (v0.28.17) — async record may not flush
  // before process death.
  await runZonedGuarded(_main, (e, st) {
    ErrorLog.recordSync('Zone', e, st);
    // ignore: unawaited_futures
    ErrorLog.record('Zone', e, st);
  });
}

/// Main-isolate jank watchdog (v0.28.23): a 500ms heartbeat
/// whose drift exposes UI-thread stalls （卡死 reports). On a
/// >2s stall it breadcrumbs the gap and sheds the image cache
/// so the next frame is not competing with poster decodes.
void _startJankWatchdog() {
  var last = DateTime.now();
  var stalls = 0;
  Timer.periodic(const Duration(milliseconds: 500), (_) {
    final now = DateTime.now();
    final gap = now.difference(last);
    last = now;
    if (gap > const Duration(seconds: 2)) {
      stalls++;
      ErrorLog.breadcrumb(
        'jank-watchdog',
        '主线程停顿 ${gap.inMilliseconds}ms（第 $stalls 次）',
      );
      try {
        PaintingBinding.instance.imageCache.clear();
      } catch (_) {}
    }
  });
}

Future<void> _main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Bound poster memory by perf tier: standard 140 images/40MB
  // (v0.19 tightened from 200/64MB — big-RAM phones still pay GC
  // pressure for hundreds of decoded posters; the 1000/100MB
  // Flutter default thrashes on poster-heavy grids), smooth/流畅
  // drops to 80/24MB once settings load and the tier resolves
  // below. onTrimMemory from native evicts image + proxy caches
  // by severity on both tiers (halved caps, clear at critical);
  // the lifecycle observer restores full caps on resume.
  PerfProfile.standard.applyToImageCache();
  _startJankWatchdog();
  PerfProfileService.instance.installTrimHandler(HlsProxy.instance.trimCaches);
  WidgetsBinding.instance.addObserver(PerfProfileService.instance);
  // Friendly fallback instead of the red error screen. The raw
  // exception/stack goes to the error log only (v0.10) — the page
  // itself shows plain words, never a stack trace.
  final loggedErrors = <Object>{};
  ErrorWidget.builder = (details) {
    if (loggedErrors.length > 50) loggedErrors.clear();
    if (loggedErrors.add(details.exception)) {
      // ignore: unawaited_futures
      ErrorLog.record('ErrorWidget', details.exception, details.stack);
    }
    return const Material(
      color: Color(0xFFF8F7F4),
      child: Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline_rounded, size: 40, color: Colors.grey),
              SizedBox(height: 12),
              Text(
                '这一页出了点小问题\n返回上一页重试一下',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 8),
              Text(
                '错误详情已记入日志（设置 → 播放 → 查看最近错误日志）',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
            ],
          ),
        ),
      ),
    );
  };
  FlutterError.onError = (d) {
    ErrorLog.recordSync('FlutterError', d.exception, d.stack);
    FlutterError.presentError(d);
    // v0.27: carry library/context/screen width — a bare
    // 「RenderFlex overflowed by 6.8px」 with no widget info
    // survived three guessed fixes.
    final view = PlatformDispatcher.instance.views.firstOrNull;
    final size = view == null
        ? ''
        : 'screen=${(view.physicalSize.width / view.devicePixelRatio).toStringAsFixed(0)}'
              'x${(view.physicalSize.height / view.devicePixelRatio).toStringAsFixed(0)}dp '
              'dpr=${view.devicePixelRatio}';
    // ignore: unawaited_futures
    ErrorLog.record(
      'FlutterError',
      d.exception,
      d.stack,
      context: [
        if (d.library != null) 'library=${d.library}',
        if (d.context != null) 'context=${d.context}',
        size,
      ].join(' '),
    );
  };
  PlatformDispatcher.instance.onError = (e, st) {
    ErrorLog.recordSync('Platform', e, st);
    // ignore: unawaited_futures
    ErrorLog.record('Platform', e, st);
    return true;
  };
  try {
    MediaKit.ensureInitialized();
  } catch (e, st) {
    // Player engine init failure must not black-screen the app;
    // browsing/settings still work and the log says why.
    // ignore: unawaited_futures
    ErrorLog.record('MediaKitInit', e, st);
  }
  final Store store;
  try {
    store = await Store.open();
  } catch (e, st) {
    // ignore: unawaited_futures
    ErrorLog.record('StoreOpen', e, st);
    runApp(const _StartupErrorApp());
    return;
  }
  final state = AppState(store);
  // Resolve the perf tier once settings are loaded (smoothMode
  // auto/on/off + native low-RAM detection), then keep the proxy's
  // live sessions in sync with later tier changes from settings.
  PerfProfileService.instance.profile.addListener(() {
    HlsProxy.instance.applyPerfProfile(PerfProfileService.instance.current);
  });
  // ignore: unawaited_futures
  unawaited(() async {
    try {
      await state.init();
      await PerfProfileService.instance.applySmoothMode(
        state.settings.smoothMode,
      );
    } catch (e, st) {
      // ignore: unawaited_futures
      ErrorLog.record('AppStateInit', e, st);
    }
  }());
  runApp(
    ChangeNotifierProvider.value(value: state, child: const MochiPlayApp()),
  );
}

class MochiPlayApp extends StatelessWidget {
  const MochiPlayApp({super.key});

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final dark = state.darkMode;
    return MaterialApp(
      builder: (context, child) {
        final mq = MediaQuery.of(context);
        return MediaQuery(
          data: mq.copyWith(
            textScaler: TextScaler.linear(state.settings.fontScale),
          ),
          child: child ?? const SizedBox.shrink(),
        );
      },
      title: 'MochiPlay',
      debugShowCheckedModeBanner: false,
      // Playback releases list-poster memory on both tiers
      // (v0.19): player_page's own release is smooth-only, so the
      // observer watches for a player becoming active after a
      // route push. Standard keeps live (visible) posters.
      navigatorObservers: [
        _RouteLogger(),
        PlaybackImageCacheObserver(
          isPlaybackActive: () => PlaybackManager.instance.hasActive,
          onRelease: () {
            releaseImageCacheForPlayback(PerfProfileService.instance.current);
            // v0.24: screening leaves drpy WebViews resident
            // through playback (60-180MiB). Release them once
            // playback is established — delayed so an in-flight
            // episode resolve is not killed mid-call, and only
            // if a player is still active then.
            Timer(const Duration(seconds: 20), () {
              if (PlaybackManager.instance.hasActive) {
                unawaited(SiteEngine.releaseDrpySessions());
              }
            });
          },
        ),
      ],
      theme: mochiTheme(
        dark: false,
        style: state.settings.themeStyle,
        smooth: smoothVisualsEnabled(state.settings),
      ),
      darkTheme: mochiTheme(
        dark: true,
        style: state.settings.themeStyle,
        smooth: smoothVisualsEnabled(state.settings),
      ),
      themeMode: dark ? ThemeMode.dark : ThemeMode.light,
      home: const _Shell(),
    );
  }
}

class _Shell extends StatefulWidget {
  const _Shell();

  @override
  State<_Shell> createState() => _ShellState();
}

class _ShellState extends State<_Shell> {
  int _index = 0;

  /// VOD category-swipe handler registered by VodTab (v0.20):
  /// while 点播 is visible, a horizontal swipe first switches
  /// the category chip; it declines at the first/last category
  /// (and in local/search mode), and the swipe then switches
  /// the bottom tab.
  bool Function(int delta)? _vodSwipeHandler;

  // Horizontal-swipe tracking (v0.20). A raw Listener, not a
  // GestureDetector, so vertical scrolling and horizontal lists
  // keep their gestures untouched: the swipe is only judged on
  // pointer-up (see horizontalSwipeDelta: >60dp, horizontal
  // component >2× vertical), and vetoed if a horizontal
  // scrollable actually scrolled during the gesture （分类 chip
  // 行、海报横行等横滑列表区域不触发切页）.
  int? _swipePointer;
  Offset _swipeStart = Offset.zero;
  bool _swipeVetoed = false;

  void _onPointerDown(PointerDownEvent e) {
    if (_swipePointer != null) {
      _swipePointer = null; // second finger: not a swipe
      return;
    }
    _swipePointer = e.pointer;
    _swipeStart = e.position;
    _swipeVetoed = false;
  }

  void _onPointerUp(PointerUpEvent e) {
    if (e.pointer != _swipePointer) return;
    _swipePointer = null;
    if (_swipeVetoed) return;
    final delta = horizontalSwipeDelta(e.position - _swipeStart);
    if (delta == 0) return;
    if (_index == 1 && (_vodSwipeHandler?.call(delta) ?? false)) return;
    // 到边停： no wrap-around past 首页/我的.
    final next = (_index + delta).clamp(0, 5);
    if (next != _index) _go(next);
  }

  bool _onScrollNotification(ScrollNotification n) {
    if (_swipePointer != null &&
        n is ScrollUpdateNotification &&
        n.metrics.axis == Axis.horizontal &&
        (n.scrollDelta ?? 0) != 0) {
      _swipeVetoed = true;
    }
    return false;
  }

  /// Tabs are built lazily on first visit and kept alive after
  /// (v0.10 perf): IndexedStack used to build all six tabs up
  /// front, so every AppState notify rebuilt home+vod+live+…
  /// aggregations even for tabs never opened.
  final Set<int> _visited = {0};

  void _go(int i) {
    if (i == _index) return;
    _visited.add(i);
    // Safety net: leaving the current tab silences any active
    // player (PlayerPage normally covers the shell, so this only
    // fires if a player was somehow left running underneath).
    if (PlaybackManager.instance.hasActive) {
      // ignore: unawaited_futures
      PlaybackManager.instance.stopActive();
    }
    setState(() => _index = i);
  }

  @override
  Widget build(BuildContext context) {
    final pages = [
      HomeTab(
        onGoVod: () => _go(1),
        onGoLive: () => _go(2),
        onGoSources: () => _go(3),
        onGoMine: () => _go(5),
      ),
      VodTab(
        onGoSources: () => _go(3),
        swipeRegistrar: (handler) => _vodSwipeHandler = handler,
      ),
      LiveTab(onGoSources: () => _go(3)),
      const SourcesTab(),
      const SniffTab(),
      const MineTab(),
    ];
    return Scaffold(
      body: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: _onPointerDown,
        onPointerUp: _onPointerUp,
        onPointerCancel: (e) {
          if (e.pointer == _swipePointer) _swipePointer = null;
        },
        child: NotificationListener<ScrollNotification>(
          onNotification: _onScrollNotification,
          child: MochiBackground(
            child: SafeArea(
              bottom: false,
              minimum: const EdgeInsets.only(top: 6),
              child: IndexedStack(
                index: _index,
                children: [
                  for (var i = 0; i < pages.length; i++)
                    if (_visited.contains(i))
                      RepaintBoundary(child: pages[i])
                    else
                      const SizedBox.shrink(),
                ],
              ),
            ),
          ),
        ),
      ),
      extendBody: true,
      bottomNavigationBar: _FloatingNav(index: _index, onChanged: _go),
    );
  }
}

/// Floating bottom navigation (v0.18): 24dp capsule, hairline
/// outline, soft shadow, muted primaryContainer selection pill.
/// 流畅模式: opaque surface, no backdrop blur, no shadow, no
/// selection animation.
class _FloatingNav extends StatelessWidget {
  const _FloatingNav({required this.index, required this.onChanged});
  final int index;
  final ValueChanged<int> onChanged;

  static const _items = [
    (Icons.home_rounded, '首页'),
    (Icons.movie_rounded, '点播'),
    (Icons.live_tv_rounded, '直播'),
    (Icons.rss_feed_rounded, '订阅'),
    (Icons.travel_explore_rounded, '抓取'),
    (Icons.favorite_rounded, '我的'),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final smooth = context.select<AppState, bool>(
      (s) => smoothVisualsEnabled(s.settings),
    );
    final navRadius = BorderRadius.circular(MochiRadius.nav);
    final bar = Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      decoration: BoxDecoration(
        color: smooth
            ? theme.colorScheme.surface
            : theme.colorScheme.surface.withValues(alpha: 0.92),
        borderRadius: navRadius,
        border: Border.all(
          color: dark ? MochiColors.hairlineDark : MochiColors.hairlineLight,
          width: 1.2,
        ),
        boxShadow: smooth
            ? null
            : [
                BoxShadow(
                  color: theme.colorScheme.primary.withValues(
                    alpha: dark ? 0.25 : 0.18,
                  ),
                  blurRadius: 16,
                  offset: const Offset(0, 6),
                ),
              ],
      ),
      child: Row(
        children: [
          for (var i = 0; i < _items.length; i++)
            Expanded(
              child: GestureDetector(
                onTap: () => onChanged(i),
                child: AnimatedContainer(
                  duration: smooth
                      ? Duration.zero
                      : const Duration(milliseconds: 200),
                  curve: Curves.easeOutCubic,
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  decoration: BoxDecoration(
                    // Candy block selection (v0.28.24): each tab
                    // lights up in its own pastel block colour.
                    color: index == i
                        ? (dark
                              ? theme.colorScheme.primaryContainer
                              : MochiColors.candyFor(i))
                        : null,
                    borderRadius: BorderRadius.circular(22),
                    boxShadow: index == i && !smooth
                        ? [
                            BoxShadow(
                              color: MochiColors.candyFor(i)
                                  .withValues(alpha: 0.55),
                              blurRadius: 8,
                              offset: const Offset(0, 3),
                            ),
                          ]
                        : null,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _items[i].$1,
                        size: 22,
                        color: index == i
                            ? (dark
                                  ? theme.colorScheme.onPrimaryContainer
                                  : MochiColors.ink)
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _items[i].$2,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: index == i
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: index == i
                              ? (dark
                                    ? theme.colorScheme.onPrimaryContainer
                                    : MochiColors.ink)
                              : theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
    return Padding(
      // Bottom inset respects the gesture bar / nav bar safe area.
      padding: EdgeInsets.fromLTRB(
        12,
        0,
        12,
        12 + MediaQuery.paddingOf(context).bottom * 0.5,
      ),
      child: ClipRRect(
        borderRadius: navRadius,
        child: smooth
            ? bar
            : BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                child: bar,
              ),
      ),
    );
  }
}

/// Last-resort startup screen when local storage cannot open:
/// readable words + where the log lives, instead of a black
/// screen / silent exit.
class _StartupErrorApp extends StatelessWidget {
  const _StartupErrorApp();

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              '启动失败：本地存储打不开\n请重启应用；若仍失败，清除应用缓存后重试。\n错误详情已记入日志。',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      ),
    );
  }
}

/// Stamps the current route name into the error log (v0.27) so
/// layout errors say which page overflowed.
class _RouteLogger extends NavigatorObserver {
  void _update(Route<dynamic>? route) {
    ErrorLog.currentRoute =
        route?.settings.name ?? route?.runtimeType.toString() ?? '';
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _update(route);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _update(previousRoute);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) =>
      _update(newRoute);
}
