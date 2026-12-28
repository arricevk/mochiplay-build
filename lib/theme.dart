import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import 'app_state.dart';
import 'services/perf_profile.dart';
import 'settings.dart';

/// MochiPlay visual identity v5 (v0.18): modern, soft, unobtrusive.
///
/// Replaces the cream + deep-brown-outline look. Light mode is a
/// neutral warm-white ground (#F8F7F4) with pure-white cards;
/// dark mode is #141517 with #1E2024 cards. Accents are
/// low-saturation sage / haze-blue / caramel-grey — never large
/// areas of saturated brown-red. The four theme styles keep a
/// distinct primary + a whisper of background tint, but all live
/// in this one system:
///   cute    = sage        glass   = haze blue
///   crystal = mist blue-grey      spring  = deeper sage
///
/// Shapes: cards 16, buttons/labels 10, floating nav 24 capsule.
/// Outlines are 0.5dp hairlines (or a soft shadow), never the old
/// 1.2–1.8dp coloured borders.
///
/// Contrast (asserted in test/theme_soft_test.dart): body >= 4.5,
/// secondary >= 3.5, onPrimary vs primary >= 4.5 in every
/// style/brightness.

/// Unified corner radii (v0.18).
abstract final class MochiRadius {
  static const double card = 22;
  static const double button = 16;

  /// Chips / small labels share the button radius.
  static const double label = 14;

  /// Bottom floating navigation capsule.
  static const double nav = 32;

  /// Tiny poster corner badges.
  static const double badge = 10;
}

/// Whether the 流畅模式 (smooth / low-end) visual downgrade is on:
/// no backdrop blur, no shadows, no decorative gradient/animation.
///
/// `on`/`off` are the user override. `auto` needs a low-end device
/// verdict from the device-detection route, which does not exist
/// yet — until it lands, auto keeps full visuals unless a caller
/// passes [lowEndDevice].
/// TODO(v0.18): feed the real low-RAM detection into [lowEndDevice]
/// (e.g. from AppState) so SmoothMode.auto downgrades on its own.
bool smoothVisualsEnabled(AppSettings settings, {bool? lowEndDevice}) =>
    switch (settings.smoothMode) {
      SmoothMode.on => true,
      SmoothMode.off => false,
      SmoothMode.auto =>
        lowEndDevice ?? PerfProfileService.instance.current.isSmooth,
    };

class MochiColors {
  // Legacy names kept for existing widgets; values are the new
  // low-saturation system, so untouched pages follow automatically.
  static const coral = Color(0xFFC2185B); // 鼠尾草绿 (was terracotta)
  static const tangerine = Color(0xFF6A4C93); // 柔和焦糖灰
  static const sunny = Color(0xFFF9A825); // 灰沙金
  static const teal = Color(0xFF00897B); // 灰桉叶
  static const blue = Color(0xFF1976D2); // 雾霾蓝
  static const violet = Color(0xFF7B1FA2); // 石板灰紫
  static const magenta = Color(0xFFD81B60); // 灰玫瑰
  static const cream = Color(0xFFFFF6EC); // 中性暖白底
  static const paper = Color(0xFFFFFDF8); // 纯白卡面
  static const ink = Color(0xFF1B2A4A); // 中性深灰正文 (not brown)
  static const inkSoft = Color(0xFFB9C6E4); // 次要文字 (light)
  static const offWhite = Color(0xFFFFF3D6); // 深色正文 (not pure white)
  static const offWhiteSoft = Color(0xFFB9C6E4); // 次要文字 (dark)
  static const night = Color(0xFF211A24); // 深色底
  static const nightCard = Color(0xFF2E2433); // 深色卡面
  static const nightCard2 = Color(0xFF3A2E42); // 深色次级面

  /// 0.5dp hairline colours (card / input / chip outlines).
  static const hairlineLight = Color(0xFFF5E6C8);
  static const hairlineDark = Color(0xFFF5E6C8);

  static const peach = tangerine;
  static const mint = teal;
  static const sky = blue;
  static const lavender = violet;

  /// Soft gradient pairs for poster placeholders: sage, haze blue,
  /// mist blue-grey, caramel grey, slate. Every end keeps >= 3.5
  /// contrast against the white placeholder letter.
  /// (Name kept from v3 for API compatibility.)
  static const boldPairs = <(Color, Color)>[
    (Color(0xFFC2185B), Color(0xFFAD1457)),
    (Color(0xFF1565C0), Color(0xFF0D47A1)),
    (Color(0xFF00796B), Color(0xFF00695C)),
    (Color(0xFFD84315), Color(0xFFBF360C)),
    (Color(0xFF7B1FA2), Color(0xFF6A1B9A)),
    (Color(0xFF2E7D32), Color(0xFF1B5E20)),
  ];

  /// Candy block palette (v0.28.24 方案二）: category / nav tiles
  /// cycle these pastel fills with deep ink text.
  static const candyBlocks = <Color>[
    Color(0xFFFFD166), Color(0xFFFF8A65), Color(0xFF64B5F6),
    Color(0xFF81C784), Color(0xFFBA68C8), Color(0xFFF06292),
  ];
  static Color candyFor(int index) =>
      candyBlocks[index.abs() % candyBlocks.length];

  static (Color, Color) pairFor(String seed) {
    var hash = 0;
    for (final unit in seed.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    return boldPairs[hash % boldPairs.length];
  }
}

/// Per-theme palette. Light primaries are deep enough for white
/// text (>= 4.5); dark primaries are muted pastels (lowered
/// lightness/saturation so they do not glare at night) with ink
/// text, and read clearly on the dark background (>= 7).
typedef _Palette = ({
  Color background,
  Color surface,
  Color primary,
  Color secondary,
});

const _lightPalettes = <ThemeStyle, _Palette>{
  ThemeStyle.cute: (background: Color(0xFF0D1730), surface: Color(0xFF18264A), primary: Color(0xFFFFD166), secondary: Color(0xFF7FB2F0)),
  ThemeStyle.glass: (background: Color(0xFF0B1B33), surface: Color(0xFF16294D), primary: Color(0xFF8EC5FF), secondary: Color(0xFFFFD166)),
  ThemeStyle.crystal: (background: Color(0xFF0A2426), surface: Color(0xFF14373A), primary: Color(0xFF7FE0C3), secondary: Color(0xFFFFD166)),
  ThemeStyle.spring: (background: Color(0xFF12261A), surface: Color(0xFF1D3A28), primary: Color(0xFFA5D6A7), secondary: Color(0xFFFFCC80)),
};

const _darkPalettes = <ThemeStyle, _Palette>{
  ThemeStyle.cute: (background: Color(0xFF081126), surface: Color(0xFF122040), primary: Color(0xFFFFD166), secondary: Color(0xFF7FB2F0)),
  ThemeStyle.glass: (background: Color(0xFF07162B), surface: Color(0xFF10233F), primary: Color(0xFF8EC5FF), secondary: Color(0xFFFFD166)),
  ThemeStyle.crystal: (background: Color(0xFF061D1F), surface: Color(0xFF0F2F31), primary: Color(0xFF7FE0C3), secondary: Color(0xFFFFD166)),
  ThemeStyle.spring: (background: Color(0xFF0C1F13), surface: Color(0xFF17301F), primary: Color(0xFFA5D6A7), secondary: Color(0xFFFFCC80)),
};

ThemeData mochiTheme({
  required bool dark,
  ThemeStyle style = ThemeStyle.cute,

  /// 流畅模式 visual downgrade (see [smoothVisualsEnabled]).
  bool smooth = false,
}) {
  final palette = (dark ? _darkPalettes : _lightPalettes)[style]!;
  final onSurface = MochiColors.offWhite;
  final onSurfaceVariant = MochiColors.offWhiteSoft;
  // Light: white on the deep primary. Dark: ink on the muted primary.
  final onPrimary = MochiColors.ink;
  final hairline = dark ? MochiColors.hairlineDark : MochiColors.hairlineLight;
  final scheme =
      ColorScheme.fromSeed(
        seedColor: palette.primary,
        brightness: Brightness.dark, // scheme1 navy always
      ).copyWith(
        primary: palette.primary,
        onPrimary: onPrimary,
        primaryContainer: Color.lerp(
          palette.primary,
          palette.background,
          0.78,
        ),
onPrimaryContainer: Color.lerp(palette.primary, Colors.white, 0.35),
        secondary: palette.secondary,
        onSecondary: onPrimary,
        secondaryContainer: Color.lerp(
          palette.secondary,
          palette.background,
          0.78,
        ),
onSecondaryContainer: Color.lerp(palette.secondary, Colors.white, 0.35),
        surface: palette.surface,
        onSurface: onSurface,
        onSurfaceVariant: onSurfaceVariant,
        outline: dark ? const Color(0xFF3A3E44) : const Color(0xFFD8D5CF),
        outlineVariant: hairline,
      );
  final hairlineSide = BorderSide(color: hairline, width: 0.5);
  final buttonShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(MochiRadius.button),
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: palette.background,
    fontFamilyFallback: const ['Noto Sans CJK SC', 'PingFang SC', 'sans-serif'],
    textTheme: const TextTheme(
      headlineSmall: TextStyle(fontWeight: FontWeight.w800, letterSpacing: 0.2),
      titleLarge: TextStyle(fontWeight: FontWeight.w800, letterSpacing: 0.2),
      titleMedium: TextStyle(fontWeight: FontWeight.w700),
      bodyMedium: TextStyle(height: 1.35),
    ),
    appBarTheme: AppBarTheme(
      titleTextStyle: TextStyle(
        color: onSurface,
        fontSize: 20,
        fontWeight: FontWeight.w800,
        letterSpacing: 0.3,
      ),
      backgroundColor: Colors.transparent,
      foregroundColor: onSurface,
      elevation: 0,
      scrolledUnderElevation: 0,
    ),
    cardTheme: CardThemeData(
      color: palette.surface,
      elevation: smooth ? 0 : 3,
      shadowColor: palette.primary.withValues(alpha: 0.18),
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MochiRadius.card),
        side: BorderSide(color: hairline, width: 3),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: palette.surface,
      hintStyle: TextStyle(color: onSurfaceVariant),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(28),
        borderSide: BorderSide(color: hairline, width: 3),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(28),
        borderSide: BorderSide(color: hairline, width: 3),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(24),
        borderSide: BorderSide(color: palette.primary, width: 2),
      ),
    ),
    chipTheme: ChipThemeData(
      elevation: smooth ? 0 : 2,
      shadowColor: palette.primary.withValues(alpha: 0.25),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MochiRadius.label),
      ),
      side: BorderSide(color: hairline, width: 1),
      backgroundColor: palette.surface,
      selectedColor: palette.primary,
      labelStyle: TextStyle(fontWeight: FontWeight.w600, color: onSurface),
      secondaryLabelStyle: TextStyle(
        fontWeight: FontWeight.w600,
        color: onPrimary,
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: buttonShape,
        elevation: smooth ? 0 : 3,
        shadowColor: palette.primary.withValues(alpha: 0.35),
        textStyle: const TextStyle(fontWeight: FontWeight.w600),
      ),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        shape: buttonShape,
        elevation: smooth ? 0 : 3,
        shadowColor: palette.primary.withValues(alpha: 0.3),
        textStyle: const TextStyle(fontWeight: FontWeight.w600),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        shape: buttonShape,
        side: hairlineSide,
        textStyle: const TextStyle(fontWeight: FontWeight.w600),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        shape: buttonShape,
        textStyle: const TextStyle(fontWeight: FontWeight.w600),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(shape: buttonShape),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: palette.surface,
      elevation: smooth ? 0 : 2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MochiRadius.card),
        side: hairlineSide,
      ),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: palette.surface,
      elevation: smooth ? 0 : 2,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(MochiRadius.card),
        ),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.selected) ? onPrimary : palette.surface,
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.selected)
            ? palette.primary
            : dark
            ? MochiColors.offWhite.withValues(alpha: 0.18)
            : MochiColors.ink.withValues(alpha: 0.12),
      ),
      trackOutlineColor: WidgetStateProperty.all(hairline),
      trackOutlineWidth: WidgetStateProperty.all(0.5),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: dark ? MochiColors.nightCard2 : MochiColors.ink,
      contentTextStyle: const TextStyle(
        color: MochiColors.offWhite,
        fontWeight: FontWeight.w600,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MochiRadius.label),
      ),
    ),
    dividerTheme: DividerThemeData(color: hairline, thickness: 0.5, space: 1),
  );
}

/// Backdrop: a near-flat ground per theme — just a whisper of
/// gradient so white cards separate from it. No confetti dots.
/// In 流畅模式 it is a solid colour (no gradient pass at all).
class MochiBackground extends StatelessWidget {
  const MochiBackground({super.key, required this.child});
  final Widget child;

  static const _lightGradients = <ThemeStyle, List<Color>>{
    ThemeStyle.cute: [Color(0xFF0D1730), Color(0xFF13234A)],
    ThemeStyle.glass: [Color(0xFF0B1B33), Color(0xFF10294D)],
    ThemeStyle.crystal: [Color(0xFF0A2426), Color(0xFF103638)],
    ThemeStyle.spring: [Color(0xFF12261A), Color(0xFF1A3624)],
  };

  static const _darkGradients = <ThemeStyle, List<Color>>{
    ThemeStyle.cute: [Color(0xFF081126), Color(0xFF0E1E42)],
    ThemeStyle.glass: [Color(0xFF07162B), Color(0xFF0D2445)],
    ThemeStyle.crystal: [Color(0xFF061D1F), Color(0xFF0B2E30)],
    ThemeStyle.spring: [Color(0xFF0C1F13), Color(0xFF14301D)],
  };

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final settings = context.select<AppState, AppSettings>((s) => s.settings);
    if (smoothVisualsEnabled(settings)) {
      return ColoredBox(
        color: Theme.of(context).scaffoldBackgroundColor,
        child: child,
      );
    }
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: (dark
              ? _darkGradients
              : _lightGradients)[settings.themeStyle]!,
        ),
      ),
      child: child,
    );
  }
}

/// Checkerboard / polka pattern used on poster placeholders.
/// Kept very faint in v0.18; PosterImage no longer draws it.
class PatternPainter extends CustomPainter {
  PatternPainter({required this.color, this.checker = false});
  final Color color;
  final bool checker;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color.withValues(alpha: 0.07);
    if (checker) {
      const cell = 22.0;
      for (var y = 0.0; y < size.height; y += cell) {
        for (var x = 0.0; x < size.width; x += cell) {
          if (((x / cell).floor() + (y / cell).floor()).isEven) {
            canvas.drawRect(Rect.fromLTWH(x, y, cell, cell), paint);
          }
        }
      }
    } else {
      const gap = 26.0;
      var row = 0;
      for (var y = gap / 2; y < size.height; y += gap, row++) {
        for (
          var x = gap / 2 + (row.isOdd ? gap / 2 : 0);
          x < size.width;
          x += gap
        ) {
          canvas.drawCircle(Offset(x, y), 3.2, paint);
        }
      }
    }
  }

  @override
  bool shouldRepaint(PatternPainter old) =>
      old.color != color || old.checker != checker;
}
