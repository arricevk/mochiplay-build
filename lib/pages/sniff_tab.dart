import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import '../parsers/web_scraper.dart';
import '../services/sniff_service.dart';
import '../theme.dart';
import '../widgets/entry_card.dart';
import '../widgets/glass.dart';
import '../widgets/mochi_mascot.dart';

/// Web sniffing: paste a public page URL and extract playable streams,
/// either statically (fetch HTML, parse it, recurse into iframes) or by
/// opening the page in an embedded WebView that records the media
/// requests the page itself makes. Only user-supplied public pages —
/// no login/paywall/DRM bypassing.
class SniffTab extends StatefulWidget {
  const SniffTab({super.key});

  @override
  State<SniffTab> createState() => _SniffTabState();
}

class _SniffTabState extends State<SniffTab> {
  final _urlCtrl = TextEditingController();
  final _service = SniffService();
  bool _busy = false;
  String? _error;
  String? _note;
  List<ScrapeHit> _hits = const [];
  final Set<String> _addingUrls = {};

  String? _normalizedUrl() {
    var url = _urlCtrl.text.trim();
    if (url.isEmpty) return null;
    if (!url.contains('://')) url = 'https://$url';
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      setState(() => _error = '地址看起来不对，只支持 http/https 网页');
      return null;
    }
    return url;
  }

  void _applyResult(SniffResult result, {required String emptyMessage}) {
    // Merge with earlier runs so static + WebView results combine.
    final merged = SniffService.mergeHits(_hits, result.hits);
    setState(() {
      _hits = merged;
      _error = result.hits.isEmpty ? emptyMessage : null;
      _note = [
        if (result.pagesFetched > 1) '共抓了 ${result.pagesFetched} 个页面（含内嵌页）',
        if (result.pagesFailed > 0) '${result.pagesFailed} 个内嵌页没打开，已跳过',
      ].join('，');
      if (_note!.isEmpty) _note = null;
    });
  }

  Future<void> _sniffStatic() async {
    final url = _normalizedUrl();
    if (url == null) return;
    final state = context.read<AppState>();
    setState(() {
      _busy = true;
      _error = null;
      _note = null;
    });
    try {
      final ua = state.settings.userAgent;
      final result = await _service.staticScrape(
        url,
        fetch: state.fetchPage,
        extraHeaders: {if (ua.isNotEmpty) 'User-Agent': ua},
      );
      if (!mounted) return;
      _applyResult(
        result,
        emptyMessage:
            '这个页面里没找到可直接播放的视频流。'
            '可以试试「打开网页嗅探」，让页面自己加载出视频再抓；'
            '需要登录或加密播放器的站点，MochiPlay 不会绕过那些限制。',
      );
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _sniffWebView() async {
    final url = _normalizedUrl();
    if (url == null) return;
    final ua = context.read<AppState>().settings.userAgent;
    setState(() {
      _busy = true;
      _error = null;
      _note = null;
    });
    try {
      final result = await _service.webViewScrape(url, userAgent: ua);
      if (!mounted) return;
      if (result == null) return; // user cancelled in the WebView
      _applyResult(
        result,
        emptyMessage:
            '没抓到视频流。可以再打开一次，点一下页面里的播放按钮，'
            '等视频开始加载后再点「完成」。',
      );
    } on MissingPluginException {
      if (mounted) {
        setState(() => _error = '当前平台不支持网页嗅探，请用「静态抓取」。');
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    super.dispose();
  }

  MediaEntry _toEntry(ScrapeHit hit) => MediaEntry(
    id: 'sniff|${hit.url}',
    title: hit.title.isEmpty ? '抓取到的视频' : hit.title,
    url: hit.url,
    poster: hit.poster,
    group: '网络抓取',
    description: hit.url,
    // Replay the page's Referer/UA/Cookie so anti-hotlink CDNs serve
    // the stream the same way they served the page. Favorites persist
    // these locally only.
    headers: hit.headers,
  );

  Future<void> _copyLink(ScrapeHit hit) async {
    await Clipboard.setData(ClipboardData(text: hit.url));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('链接已复制')));
  }

  Future<void> _addAsSubscription(ScrapeHit hit) async {
    if (_addingUrls.contains(hit.url)) return;
    setState(() => _addingUrls.add(hit.url));
    try {
      final name = hit.title.isNotEmpty
          ? hit.title
          : (hit.host.isEmpty ? '抓取的订阅' : hit.host);
      final source = await context.read<AppState>().addSource(
        name: name,
        url: hit.url,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(source.summary ?? '已添加为订阅：$name')));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('添加订阅失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _addingUrls.remove(hit.url));
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final muted = Theme.of(context).colorScheme.onSurface
        .withValues(alpha: 0.82);
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 110),
      children: [
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            '网络抓取',
            style: TextStyle(fontSize: 23, fontWeight: FontWeight.w900),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 4, 4, 16),
          child: Text(
            '粘贴一个公开网页地址。静态抓取直接解析页面（含内嵌播放页、'
            'JSON/Base64 里藏的直链）；网页嗅探会打开页面，记录它自己请求的视频流。',
            style: TextStyle(color: muted, height: 1.45),
          ),
        ),
        GlassCard(
          child: Column(
            children: [
              TextField(
                controller: _urlCtrl,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.search,
                onSubmitted: (_) => _sniffStatic(),
                decoration: const InputDecoration(
                  hintText: 'https://example.com/video-page',
                  prefixIcon: Icon(Icons.link_rounded),
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: MochiButton(
                      label: _busy ? '正在抓取…' : '静态抓取',
                      icon: Icons.travel_explore_rounded,
                      expand: true,
                      onPressed: _busy ? null : _sniffStatic,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: MochiButton(
                      label: '打开网页嗅探',
                      icon: Icons.open_in_browser_rounded,
                      expand: true,
                      onPressed: _busy ? null : _sniffWebView,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        if (_busy)
          const Center(
            child: Padding(
              padding: EdgeInsets.all(24),
              child: CircularProgressIndicator(color: MochiColors.coral),
            ),
          )
        else if (_error != null && _hits.isEmpty)
          GlassCard(
            child: Row(
              children: [
                const MochiMascot(size: 56, sleepy: true),
                const SizedBox(width: 14),
                Expanded(
                  child: Text(_error!, style: const TextStyle(height: 1.45)),
                ),
              ],
            ),
          )
        else if (_hits.isEmpty)
          const MochiEmpty(message: '还没有抓取结果\n试试粘贴一个带视频的公开网页')
        else ...[
          Row(
            children: [
              Expanded(
                child: Text(
                  '找到 ${_hits.length} 个可播放的流',
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              TextButton(
                onPressed: () => setState(() {
                  _hits = const [];
                  _error = null;
                  _note = null;
                }),
                child: const Text('清空'),
              ),
            ],
          ),
          if (_note != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                _note!,
                style: TextStyle(fontSize: 12.5, color: muted),
              ),
            ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                _error!,
                style: TextStyle(fontSize: 12.5, color: muted, height: 1.4),
              ),
            ),
          const SizedBox(height: 4),
          for (final hit in _hits) ...[
            _hitCard(context, state, hit, muted),
            const SizedBox(height: 10),
          ],
        ],
      ],
    );
  }

  Widget _hitCard(
    BuildContext context,
    AppState state,
    ScrapeHit hit,
    Color muted,
  ) {
    final entry = _toEntry(hit);
    final favorite = state.isFavorite(entry);
    return GlassCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      radius: 20,
      onTap: () async => openPlayer(context, entry),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: SizedBox(
                  width: 64,
                  height: 48,
                  child: PosterImage(url: hit.poster, title: hit.title),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      hit.title.isEmpty ? '视频流' : hit.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w800),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      hit.url,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: muted),
                    ),
                    const SizedBox(height: 5),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        _chip(hit.kindLabel, MochiColors.mint),
                        if (hit.host.isNotEmpty) _chip(hit.host, null),
                        if (hit.source.isNotEmpty) _chip(hit.source, null),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              IconButton(
                tooltip: '播放',
                icon: const Icon(Icons.play_circle_fill_rounded),
                color: MochiColors.coral,
                onPressed: () async => openPlayer(context, entry),
              ),
              IconButton(
                tooltip: '复制链接',
                icon: const Icon(Icons.content_copy_rounded),
                onPressed: () => _copyLink(hit),
              ),
              if (hit.isPlaylist)
                IconButton(
                  tooltip: '加为订阅',
                  icon: _addingUrls.contains(hit.url)
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.playlist_add_rounded),
                  onPressed: () => _addAsSubscription(hit),
                ),
              IconButton(
                tooltip: favorite ? '取消收藏' : '收藏',
                icon: Icon(
                  favorite
                      ? Icons.favorite_rounded
                      : Icons.favorite_border_rounded,
                  color: favorite ? MochiColors.coral : null,
                ),
                onPressed: () => state.toggleFavorite(entry),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _chip(String label, Color? tint) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: (tint ?? MochiColors.sky).withValues(alpha: 0.30),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800),
      ),
    );
  }
}
