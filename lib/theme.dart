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
  static const ink = Color(0xFF3E2723); // 中性深灰正文 (not brown)
  static const inkSoft = Color(0xFF6D4C41); // 次要文字 (light)
  static const offWhite = Color(0xFFECEEF0); // 深色正文 (not pure white)
  static const offWhiteSoft = Color(0xFFAEB4BA); // 次要文字 (dark)
  static const night = Color(0xFF211A24); // 深色底
  static const nightCard = Color(0xFF2E2433); // 深色卡面
  static const nightCard2 = Color(0xFF3A2E42); // 深色次级面

  /// 0.5dp hairline colours (card / input / chip outlines).
  static const hairlineLight = Color(0xFFF3D9C8);
  static const hairlineDark = Color(0xFF4A3548);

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
    Color(0xFFF8BBD0),
    Color(0xFFFFE082),
    Color(0xFFBBDEFB),
    Color(0xFFC8E6C9),
    Color(0xFFE1BEE7),
    Color(0xFFFFCCBC),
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
  ThemeStyle.cute: (
    background: Color(0xFFFFF6EC),
    surface: Color(0xFFFFFDF8),
    primary: Color(0xFFC2185B),
    secondary: Color(0xFF6A4C93),
  ),
  ThemeStyle.glass: (
    background: Color(0xFFF3F8FF),
    surface: Color(0xFFFFFDF8),
    primary: Color(0xFF1565C0),
    secondary: Color(0xFFC2185B),
  ),
  ThemeStyle.crystal: (
    background: Color(0xFFF0FAF8),
    surface: Color(0xFFFFFDF8),
    primary: Color(0xFF00695C),
    secondary: Color(0xFFAD1457),
  ),
  ThemeStyle.spring: (
    background: Color(0xFFF4FAEC),
    surface: Color(0xFFFFFDF8),
    primary: Color(0xFF2E7D32),
    secondary: Color(0xFFBF360C),
  ),
};

const _darkPalettes = <ThemeStyle, _Palette>{
  ThemeStyle.cute: (
    background: Color(0xFF211A24),
    surface: Color(0xFF2E2433),
    primary: Color(0xFFF48FB1),
    secondary: Color(0xFFCE93D8),
  ),
  ThemeStyle.glass: (
    background: Color(0xFF18202B),
    surface: Color(0xFF243040),
    primary: Color(0xFF90CAF9),
    secondary: Color(0xFFF48FB1),
  ),
  ThemeStyle.crystal: (
    background: Color(0xFF162625),
    surface: Color(0xFF223836),
    primary: Color(0xFF80CBC4),
    secondary: Color(0xFFF48FB1),
  ),
  ThemeStyle.spring: (
    background: Color(0xFF1B2618),
    surface: Color(0xFF2A3826),
    primary: Color(0xFFA5D6A7),
    secondary: Color(0xFFFFCC80),
  ),
};

ThemeData mochiTheme({
  required bool dark,
  ThemeStyle style = ThemeStyle.cute,

  /// 流畅模式 visual downgrade (see [smoothVisualsEnabled]).
  bool smooth = false,
}) {
  final palette = (dark ? _darkPalettes : _lightPalettes)[style]!;
  final onSurface = dark ? MochiColors.offWhite : MochiColors.ink;
  final onSurfaceVariant = dark
      ? MochiColors.offWhiteSoft
      : MochiColors.inkSoft;
  // Light: white on the deep primary. Dark: ink on the muted primary.
  final onPrimary = dark ? MochiColors.ink : Colors.white;
  final hairline = dark ? MochiColors.hairlineDark : MochiColors.hairlineLight;
  final scheme =
      ColorScheme.fromSeed(
        seedColor: palette.primary,
        brightness: dark ? Brightness.dark : Brightness.light,
      ).copyWith(
        primary: palette.primary,
        onPrimary: onPrimary,
        primaryContainer: Color.lerp(
          palette.primary,
          palette.background,
          dark ? 0.78 : 0.86,
        ),
        onPrimaryContainer: dark
            ? Color.lerp(palette.primary, Colors.white, 0.25)
            : Color.lerp(palette.primary, MochiColors.ink, 0.45),
        secondary: palette.secondary,
        onSecondary: onPrimary,
        secondaryContainer: Color.lerp(
          palette.secondary,
          palette.background,
          dark ? 0.78 : 0.86,
        ),
        onSecondaryContainer: dark
            ? Color.lerp(palette.secondary, Colors.white, 0.25)
            : Color.lerp(palette.secondary, MochiColors.ink, 0.45),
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
        side: BorderSide(color: hairline, width: 1.2),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: palette.surface,
      hintStyle: TextStyle(color: onSurfaceVariant),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(24),
        borderSide: BorderSide(color: hairline, width: 1.2),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(24),
        borderSide: BorderSide(color: hairline, width: 1.2),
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
      backgroundColor: dark ? palette.surface : const Color(0xFFFFF1DE),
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
    ThemeStyle.cute: [Color(0xFFFFF6EC), Color(0xFFFFE8F0)],
    ThemeStyle.glass: [Color(0xFFF3F8FF), Color(0xFFFFF0E6)],
    ThemeStyle.crystal: [Color(0xFFF0FAF8), Color(0xFFFFF3E0)],
    ThemeStyle.spring: [Color(0xFFF4FAEC), Color(0xFFFFF6EC)],
  };

  static const _darkGradients = <ThemeStyle, List<Color>>{
    ThemeStyle.cute: [Color(0xFF211A24), Color(0xFF2A1E2E)],
    ThemeStyle.glass: [Color(0xFF18202B), Color(0xFF1E2A38)],
    ThemeStyle.crystal: [Color(0xFF162625), Color(0xFF1C3331)],
    ThemeStyle.spring: [Color(0xFF1B2618), Color(0xFF24331F)],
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
