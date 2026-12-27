import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/main.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/store.dart';

void main() {
  testWidgets('add source with chinese url path does not crash', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await Store.open();
    final state = AppState(store);
    await state.init();
    await tester.pumpWidget(
      ChangeNotifierProvider.value(value: state, child: const MochiPlayApp()),
    );
    await tester.pumpAndSettle();
    // Go to sources tab.
    await tester.tap(find.text('订阅').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加订阅源'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(
      fields.at(1),
      'https://raw.githubusercontent.com/example/main/output/多仓订阅.json',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加并解析'));
    // Let dialog exit animation + async add/refresh run.
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('add source dialog cancel does not crash', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await Store.open();
    final state = AppState(store);
    await state.init();
    await tester.pumpWidget(
      ChangeNotifierProvider.value(value: state, child: const MochiPlayApp()),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('订阅').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加订阅源'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(1), 'https://example.com/x.json');
    await tester.tap(find.text('取消'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(tester.takeException(), isNull);
    expect(state.sources, isEmpty);
  });

  test('chinese url path is percent-encoded by Uri.parse', () {
    final uri = Uri.parse(
      'https://raw.githubusercontent.com/example/main/output/多仓订阅.json',
    );
    expect(uri.toString(), contains('%E5%A4%9A'));
    expect(uri.host, 'raw.githubusercontent.com');
  });

  test('search uses index and cache survives unrelated notify', () async {
    SharedPreferences.setMockInitialValues({});
    final store = await Store.open();
    final state = AppState(store);
    await state.init();
    await state.addSource(
      name: 't',
      url: 'local://pasted',
      inlineContent: '#EXTM3U\n#EXTINF:-1 group-title="新闻",CCTV1\nhttps://example.com/1.m3u8\n',
    );
    expect(state.search('cctv').length, 1);
    expect(state.search('新闻').length, 1);
    final before = state.allEntries;
    // Unrelated notify (history/favorites path) must not drop caches.
    state.notifyListeners();
    expect(identical(before, state.allEntries), isTrue);
    // Filter-relevant settings change must invalidate.
    await state.updateSettings(
      state.settings.copyWith(filterEnabled: true, customFilterWords: ['CCTV']),
    );
    expect(state.allEntries, isEmpty);
    expect(state.search('cctv'), isEmpty);
  });

  test('models roundtrip for isolate catalog decode', () {
    const e = MediaEntry(id: '1', title: 'a', url: 'https://x/1.m3u8');
    expect(MediaEntry.fromJson(e.toJson()).title, 'a');
  });
}
