import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import '../services/aggregate_search.dart';
import '../services/perf_profile.dart';
import '../services/site_health.dart';
import '../services/voice_search.dart';
import '../theme.dart';
import '../widgets/cancellable_resolve_dialog.dart';
import '../widgets/entry_card.dart';
import '../widgets/mochi_mascot.dart';

class SearchPage extends StatefulWidget {
  const SearchPage({super.key, this.embedded = false});

  /// Bottom-tab form (v0.28.42, replaces 抓取): no back button,
  /// no autofocus (keyboard must not pop on tab switch).
  final bool embedded;

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  String _query = '';
  Timer? _debounce;

  /// Cross-site aggregate search (v0.28.12, MisaTV-style):
  /// concurrent site search with streaming results + cancel.
  /// Local catalog results stay instant; site results append
  /// as each site answers.
  final List<MediaEntry> _siteResults = [];
  bool _siteSearching = false;
  int _searchGen = 0;

  /// Same-query result cache (v0.28.48): re-searching a title
  /// within 5 minutes reuses site results instantly instead of
  /// re-firing 40 site searches. Keyed by query, capped.
  final Map<String, ({List<MediaEntry> results, int sites, DateTime at})>
  _searchCache = {};
  String _siteSearchNote = '';
  final _ctrl = TextEditingController();
  bool _listening = false;

  @override
  void dispose() {
    _searchGen++; // cancel in-flight aggregate search
    _ctrl.dispose();
    _debounce?.cancel();
    super.dispose();
  }

  void _submit(String v) {
    final q = v.trim();
    if (q.isEmpty) return;
    final state = context.read<AppState>();
    final history = [
      q,
      ...state.settings.searchHistory.where((h) => h != q),
    ].take(12).toList();
    state.updateSettings(state.settings.copyWith(searchHistory: history));
    setState(() => _query = q);
    _aggregateSearch(q);
  }

  Future<void> _aggregateSearch(String q) async {
    final gen = ++_searchGen;
    final state = context.read<AppState>();
    final sites = sortSitesByHealth(
      state.supportedSites
          // searchable:0 / 配置中心 never join aggregate search.
          // changeable:0 is the ecosystem default on content
          // sites and must NOT exclude them (v0.28.47).
          .where((s) => s.searchable && s.isChangeable && !isNonContentSite(s))
          .toList(),
      favoriteKeys: state.settings.favoriteSiteKeys.toSet(),
      healthOf: state.siteHealth.healthOf,
      now: DateTime.now(),
    ).take(40).toList();
    setState(() {
      _siteResults.clear();
      _siteSearching = sites.isNotEmpty;
      _siteSearchNote = sites.isEmpty ? '' : '正在跨 ${sites.length} 个站点搜索…';
    });
    if (sites.isEmpty) return;
    final cached = _searchCache[q];
    if (cached != null &&
        DateTime.now().difference(cached.at) < const Duration(minutes: 5)) {
      setState(() {
        _siteResults.addAll(cached.results);
        _siteSearching = false;
        _siteSearchNote =
            '跨站搜索 ${cached.sites}/${cached.sites} · 已找到 ${_hits.length} 部（缓存）';
      });
      return;
    }
    var next = 0;
    var answered = 0;
    Future<void> worker() async {
      while (next < sites.length) {
        if (gen != _searchGen || !mounted) return;
        final site = sites[next++];
        try {
          final page = await state
              .siteClient(site)
              .search(q)
              .timeout(const Duration(seconds: 10));
          if (gen != _searchGen || !mounted) return;
          answered++;
          if (page.items.isNotEmpty) {
            setState(() => _siteResults.addAll(page.items.take(20)));
          }
        } catch (_) {
          answered++;
        }
        if (mounted && gen == _searchGen) {
          setState(
            () => _siteSearchNote =
                '跨站搜索 $answered/${sites.length} · 已找到 ${_hits.length} 部（去重后）',
          );
        }
      }
    }

    // 3 workers (v0.28.48, was 2): jar calls stay serial in
    // their queue, but MacCMS/drpy sites search in parallel;
    // per-site timeout 10s (was 15s) frees dead sites sooner.
    await Future.wait([for (var i = 0; i < 3; i++) worker()]);
    if (gen == _searchGen) {
      _searchCache[q] = (
        results: List.of(_siteResults),
        sites: sites.length,
        at: DateTime.now(),
      );
      while (_searchCache.length > 16) {
        _searchCache.remove(_searchCache.keys.first);
      }
    }
    if (mounted && gen == _searchGen) {
      setState(() => _siteSearching = false);
    }
  }

  /// Deduped + ranked cross-site hits (v0.28.23), recomputed
  /// per build from the streaming raw results — cheap at this
  /// size and keeps ordering live as sites answer.
  List<AggregateHit> get _hits => shapeAggregateResults(_query, _siteResults);

  Future<void> _openSiteResult(MediaEntry entry) async {
    final state = context.read<AppState>();
    if (entry.hasPlayableAddress) {
      openPlayer(context, entry);
      return;
    }
    // Cancellable (v0.28.29): see vod_tab — 取消/返回只关弹窗，
    // 底层 detail 结果丢弃，不误 pop 搜索页。
    try {
      final full = await showCancellableResolveDialog<MediaEntry>(
        context,
        label: '正在获取播放地址，失败将搜寻其它源…',
        task: () => state.resolveEntryWithCrossSource(entry),
      );
      if (!mounted || full == null) return;
      openPlayer(context, full);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('已搜寻其它源仍失败，可换个结果试试')));
    }
  }

  /// Voice search (v0.28.53): bundled offline Chinese ASR
  /// (sherpa-onnx zh-14M) with our own native bottom sheet —
  /// no Google/system recognizer UI, no network.
  Future<void> _voiceSearch() async {
    if (_listening) return;
    setState(() => _listening = true);
    final partial = ValueNotifier<String>('');
    final status = ValueNotifier<String>('正在准备离线语音模型…');
    final sheet = showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF141414),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 14, 24, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 22),
              TweenAnimationBuilder<double>(
                tween: Tween(begin: 0.92, end: 1.08),
                duration: const Duration(milliseconds: 700),
                curve: Curves.easeInOut,
                builder: (context, scale, child) =>
                    Transform.scale(scale: scale, child: child),
                child: Container(
                  width: 76,
                  height: 76,
                  decoration: const BoxDecoration(
                    color: Color(0xFFE50914),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.mic_rounded,
                    color: Colors.white,
                    size: 38,
                  ),
                ),
              ),
              const SizedBox(height: 18),
              ValueListenableBuilder<String>(
                valueListenable: partial,
                builder: (context, text, _) => Text(
                  text.isEmpty ? '说出片名' : text,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: text.isEmpty ? Colors.white54 : Colors.white,
                    fontSize: 22,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              ValueListenableBuilder<String>(
                valueListenable: status,
                builder: (context, text, _) => Text(
                  text,
                  style: const TextStyle(
                    color: Colors.white54,
                    fontSize: 13,
                  ),
                ),
              ),
              const SizedBox(height: 22),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () {
                        VoiceSearch.cancel();
                        Navigator.of(sheetContext).pop();
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white70,
                        side: const BorderSide(color: Colors.white24),
                        padding: const EdgeInsets.symmetric(vertical: 13),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      child: const Text('取消'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      onPressed: () => VoiceSearch.finish(),
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFFE50914),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 13),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      child: const Text('说完了'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    var sheetOpen = true;
    sheet.then((_) {
      sheetOpen = false;
      VoiceSearch.cancel();
    });
    final text = await VoiceSearch.recognize(
      onPartial: (t) => partial.value = t,
      onStatus: (t) => status.value = t,
    );
    if (mounted && sheetOpen) Navigator.of(context).pop();
    await sheet;
    partial.dispose();
    status.dispose();
    if (!mounted) return;
    setState(() => _listening = false);
    if (text == null) {
      if (VoiceSearch.lastError != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(VoiceSearch.lastError!),
            duration: const Duration(seconds: 6),
          ),
        );
      }
      return;
    }
    _ctrl.text = text;
    _ctrl.selection = TextSelection.collapsed(offset: text.length);
    _submit(text);
  }

  void _onChanged(String v) {
    // Debounce: searching the full catalog per keystroke janks IME.
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () {
      if (mounted) setState(() => _query = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final results = state.search(_query);
    final hits = _hits;
    return Scaffold(
      body: MochiBackground(
        child: SafeArea(
          child: Column(
            children: [
              Expanded(
                child: _query.trim().isEmpty
                    ? _historyView(context, state)
                    // Lazy builder (v0.28.22): up to ~440 tiles
                    // (240 cross-site + 200 local) used to all
                    // build — posters included — on the first
                    // frame. Only viewport + cacheExtent tiles
                    // exist now; scrolling builds the rest.
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                        scrollCacheExtent: ScrollCacheExtent.pixels(
                          PerfProfileService.instance.current.listCacheExtent,
                        ),
                        itemCount:
                            (_siteSearchNote.isNotEmpty ? 1 : 0) +
                            hits.length +
                            results.length +
                            (!_siteSearching && hits.isEmpty && results.isEmpty
                                ? 1
                                : 0),
                        itemBuilder: (context, index) {
                          var i = index;
                          if (_siteSearchNote.isNotEmpty) {
                            if (i == 0) return _siteSearchHeader();
                            i--;
                          }
                          if (i < hits.length) {
                            final hit = hits[i];
                            final e = hit.entry;
                            return Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: ChannelTile(
                                entry: e,
                                subtitle: [
                                  if (e.siteName.isNotEmpty) e.siteName,
                                  if (e.year.isNotEmpty) e.year,
                                  if (e.area.isNotEmpty) e.area,
                                  if (e.remarks.isNotEmpty) e.remarks,
                                  if (hit.sourceCount > 1)
                                    '${hit.sourceCount} 个站点有此片',
                                ].join(' · '),
                                onTap: () => _openSiteResult(e),
                              ),
                            );
                          }
                          i -= hits.length;
                          if (i < results.length) {
                            return Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: ChannelTile(entry: results[i]),
                            );
                          }
                          return MochiEmpty(message: '没找到「$_query」相关的内容');
                        },
                      ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(
                  8,
                  8,
                  16,
                  widget.embedded ? 84 : 12,
                ),
                child: Row(
                  children: [
                    if (!widget.embedded)
                      IconButton(
                        icon: const Icon(Icons.arrow_back_rounded),
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    Expanded(
                      child: TextField(
                        controller: _ctrl,
                        autofocus: !widget.embedded,
                        onChanged: _onChanged,
                        onSubmitted: _submit,
                        decoration: InputDecoration(
                          hintText: '搜电影 / 电视剧名，跨站聚合搜索…',
                          prefixIcon: const Icon(Icons.search_rounded),
                          suffixIcon: IconButton(
                            tooltip: '语音搜索',
                            iconSize: 32,
                            padding: const EdgeInsets.all(10),
                            constraints: const BoxConstraints(
                              minWidth: 56,
                              minHeight: 56,
                            ),
                            icon: Icon(
                              _listening
                                  ? Icons.mic_rounded
                                  : Icons.mic_none_rounded,
                              color: _listening
                                  ? const Color(0xFFE50914)
                                  : null,
                            ),
                            onPressed: _voiceSearch,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _siteSearchHeader() {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          if (_siteSearching)
            const SizedBox(
              width: 13,
              height: 13,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          const SizedBox(width: 7),
          Expanded(child: Text(_siteSearchNote)),
          if (_siteSearching)
            TextButton(
              onPressed: () => setState(() {
                _searchGen++;
                _siteSearching = false;
                _siteSearchNote = '跨站搜索已取消 · 已找到 ${_siteResults.length} 条';
              }),
              child: const Text('取消'),
            ),
        ],
      ),
    );
  }

  Widget _historyView(BuildContext context, AppState state) {
    final history = state.settings.searchHistory;
    if (history.isEmpty) {
      return const MochiEmpty(message: '输入关键词，MochiPlay 帮你在所有订阅源里找');
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      children: [
        Row(
          children: [
            const Expanded(
              child: Text(
                '搜索历史',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
              ),
            ),
            TextButton(
              onPressed: () => state.updateSettings(
                state.settings.copyWith(searchHistory: const []),
              ),
              child: const Text('清空'),
            ),
          ],
        ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final h in history)
              ActionChip(
                label: Text(h),
                onPressed: () {
                  _ctrl.text = h;
                  _submit(h);
                },
              ),
          ],
        ),
      ],
    );
  }
}
