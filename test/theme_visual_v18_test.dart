import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/app_state.dart';
import 'package:mochiplay/models.dart';
import 'package:mochiplay/services/store.dart';
import 'package:mochiplay/settings.dart';
import 'package:mochiplay/theme.dart';
import 'package:mochiplay/widgets/entry_card.dart';
import 'package:mochiplay/widgets/glass.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v0.18 visual widgets: hairline cards, lightweight poster badge,
/// 10dp buttons, and the 流畅模式 downgrade (no shadow/blur).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<AppState> stateWith(SmoothMode mode) async {
    SharedPreferences.setMockInitialValues({});
    final state = AppState(await Store.open());
    state.settings = AppSettings(smoothMode: mode);
    return state;
  }

  Widget host(AppState state, Widget child, {bool dark = false}) {
    return ChangeNotifierProvider<AppState>.value(
      value: state,
      child: MaterialApp(
        theme: mochiTheme(
          dark: dark,
          smooth: smoothVisualsEnabled(state.settings),
        ),
        home: Scaffold(body: Center(child: child)),
      ),
    );
  }

  BoxDecoration cardDecoration(WidgetTester tester) {
    // Outer GlassCard container carries radius + shadow.
    final containers = tester.widgetList<Container>(
      find.descendant(
        of: find.byType(GlassCard),
        matching: find.byType(Container),
      ),
    );
    return containers.first.decoration! as BoxDecoration;
  }

  testWidgets('GlassCard: 16dp, 0.5dp hairline, soft shadow', (tester) async {
    final state = await stateWith(SmoothMode.off);
    await tester.pumpWidget(host(state, const GlassCard(child: Text('card'))));
    final outer = cardDecoration(tester);
    expect((outer.borderRadius! as BorderRadius).topLeft.x, MochiRadius.card);
    expect(outer.boxShadow, isNotEmpty);
    final inner =
        tester
                .widgetList<Container>(
                  find.descendant(
                    of: find.byType(GlassCard),
                    matching: find.byType(Container),
                  ),
                )
                .last
                .decoration!
            as BoxDecoration;
    expect(inner.border!.top.width, 0.5);
    expect(inner.border!.top.color, MochiColors.hairlineLight);
  });

  testWidgets('流畅模式: GlassCard opaque and shadowless', (tester) async {
    final state = await stateWith(SmoothMode.on);
    await tester.pumpWidget(host(state, const GlassCard(child: Text('card'))));
    expect(cardDecoration(tester).boxShadow, isNull);
    final material = tester.widget<Material>(
      find.descendant(
        of: find.byType(GlassCard),
        matching: find.byType(Material),
      ),
    );
    expect(material.color, const Color(0xFFFFFFFF));
    expect(material.color!.a, 1.0);
  });

  testWidgets('PosterCard: translucent corner badge, tap opens', (
    tester,
  ) async {
    final state = await stateWith(SmoothMode.off);
    var tapped = false;
    const entry = MediaEntry(
      id: '1',
      title: '示例剧',
      url: 'https://example.com/1.m3u8',
      group: '电视剧',
      episodes: [
        Episode(name: '第1集', url: 'https://example.com/1.m3u8'),
        Episode(name: '第2集', url: 'https://example.com/2.m3u8'),
        Episode(name: '第3集', url: 'https://example.com/3.m3u8'),
      ],
    );
    await tester.pumpWidget(
      host(
        state,
        SizedBox(
          width: 120,
          height: 180,
          child: PosterCard(entry: entry, onTap: () => tapped = true),
        ),
      ),
    );
    // Small triangle + episode count in the corner badge…
    final play = tester.widget<Icon>(find.byIcon(Icons.play_arrow_rounded));
    expect(play.size, lessThanOrEqualTo(14));
    expect(find.text('3集'), findsOneWidget);
    // …and no circular play button anywhere on the card.
    for (final c in tester.widgetList<Container>(
      find.descendant(
        of: find.byType(PosterCard),
        matching: find.byType(Container),
      ),
    )) {
      final d = c.decoration;
      if (d is BoxDecoration) expect(d.shape, isNot(BoxShape.circle));
    }
    await tester.tap(find.byType(PosterCard));
    expect(tapped, isTrue);
  });

  testWidgets('MochiButton/MochiIconButton use 10dp corners', (tester) async {
    final state = await stateWith(SmoothMode.on);
    await tester.pumpWidget(
      host(
        state,
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            MochiButton(label: '播放', onPressed: () {}),
            const SizedBox(width: 8),
            MochiIconButton(icon: Icons.search_rounded, onPressed: () {}),
          ],
        ),
      ),
    );
    final buttonBox =
        tester
                .widget<Container>(
                  find.descendant(
                    of: find.byType(MochiButton),
                    matching: find.byType(Container),
                  ),
                )
                .decoration!
            as BoxDecoration;
    expect(
      (buttonBox.borderRadius! as BorderRadius).topLeft.x,
      MochiRadius.button,
    );
    // 流畅模式 also drops the button shadow.
    expect(buttonBox.boxShadow, isNull);
    final iconShape =
        tester
                .widget<Material>(
                  find.descendant(
                    of: find.byType(MochiIconButton),
                    matching: find.byType(Material),
                  ),
                )
                .shape!
            as RoundedRectangleBorder;
    expect(
      (iconShape.borderRadius as BorderRadius).topLeft.x,
      MochiRadius.button,
    );
    expect(iconShape.side.width, 0.5);
  });
}
