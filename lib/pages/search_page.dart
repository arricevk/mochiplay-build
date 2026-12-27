import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../theme.dart';
import '../widgets/entry_card.dart';
import '../widgets/mochi_mascot.dart';

class SearchPage extends StatefulWidget {
  const SearchPage({super.key});

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  String _query = '';
  Timer? _debounce;
  final _ctrl = TextEditingController();

  @override
  void dispose() {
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
    return Scaffold(
      body: MochiBackground(
        child: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 10, 16, 10),
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_back_rounded),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                    Expanded(
                      child: TextField(
                        controller: _ctrl,
                        autofocus: true,
                        onChanged: _onChanged,
                        onSubmitted: _submit,
                        decoration: const InputDecoration(
                          hintText: '搜索频道、影片、分组…',
                          prefixIcon: Icon(Icons.search_rounded),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: _query.trim().isEmpty
                    ? _historyView(context, state)
                    : results.isEmpty
                    ? MochiEmpty(message: '没找到「$_query」相关的内容')
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(16, 6, 16, 32),
                        itemExtent: 84,
                        itemCount: results.length,
                        itemBuilder: (context, i) => Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: ChannelTile(entry: results[i]),
                        ),
                      ),
              ),
            ],
          ),
        ),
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
