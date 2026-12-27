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
  static const double card = 16;
  static const double button = 10;

  /// Chips / small labels share the button radius.
  static const double label = 10;

  /// Bottom floating navigation capsule.
  static const double nav = 24;

  /// Tiny poster corner badges.
  static const double badge = 8;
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
  static const coral = Color(0xFF4F6B55); // 鼠尾草绿 (was terracotta)
  static const tangerine = Color(0xFF7A6650); // 柔和焦糖灰
  static const sunny = Color(0xFF8A764F); // 灰沙金
  static const teal = Color(0xFF4C7268); // 灰桉叶
  static const blue = Color(0xFF4E687E); // 雾霾蓝
  static const violet = Color(0xFF666E7E); // 石板灰紫
  static const magenta = Color(0xFF7D6570); // 灰玫瑰
  static const cream = Color(0xFFF8F7F4); // 中性暖白底
  static const paper = Color(0xFFFFFFFF); // 纯白卡面
  static const ink = Color(0xFF23252A); // 中性深灰正文 (not brown)
  static const inkSoft = Color(0xFF5F646B); // 次要文字 (light)
  static const offWhite = Color(0xFFECEEF0); // 深色正文 (not pure white)
  static const offWhiteSoft = Color(0xFFAEB4BA); // 次要文字 (dark)
  static const night = Color(0xFF141517); // 深色底
  static const nightCard = Color(0xFF1E2024); // 深色卡面
  static const nightCard2 = Color(0xFF26292E); // 深色次级面

  /// 0.5dp hairline colours (card / input / chip outlines).
  static const hairlineLight = Color(0xFFE8E6E1);
  static const hairlineDark = Color(0xFF2C2F34);

  static const peach = tangerine;
  static const mint = teal;
  static const sky = blue;
  static const lavender = violet;

  /// Soft gradient pairs for poster placeholders: sage, haze blue,
  /// mist blue-grey, caramel grey, slate. Every end keeps >= 3.5
  /// contrast against the white placeholder letter.
  /// (Name kept from v3 for API compatibility.)
  static const boldPairs = <(Color, Color)>[
    (Color(0xFF4F6B55), Color(0xFF5F7A63)), // sage
    (Color(0xFF4E687E), Color(0xFF5B7186)), // haze blue
    (Color(0xFF446A7A), Color(0xFF52798A)), // mist blue-grey
    (Color(0xFF6B5B47), Color(0xFF7A6650)), // caramel grey
    (Color(0xFF52705F), Color(0xFF5F7A63)), // grey-green
    (Color(0xFF5E646B), Color(0xFF70767E)), // slate
  ];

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
  // 可爱: warm-white + sage / caramel grey.
  ThemeStyle.cute: (
    background: Color(0xFFF8F7F4),
    surface: Color(0xFFFFFFFF),
    primary: Color(0xFF4F6B55),
    secondary: Color(0xFF7A6650),
  ),
  // 通透: cool-white + haze blue / slate grey.
  ThemeStyle.glass: (
    background: Color(0xFFF5F7F8),
    surface: Color(0xFFFFFFFF),
    primary: Color(0xFF4E687E),
    secondary: Color(0xFF5E6872),
  ),
  // 晶莹剔透: mist white + mist blue-grey / grey-green.
  ThemeStyle.crystal: (
    background: Color(0xFFF4F7F7),
    surface: Color(0xFFFAFCFC),
    primary: Color(0xFF446A7A),
    secondary: Color(0xFF52705F),
  ),
  // 如沐春风: pale sprout white + deeper sage / caramel grey.
  ThemeStyle.spring: (
    background: Color(0xFFF6F8F3),
    surface: Color(0xFFFFFFFF),
    primary: Color(0xFF435F3E),
    secondary: Color(0xFF75644A),
  ),
};

const _darkPalettes = <ThemeStyle, _Palette>{
  // One near-black ground (#141517 family) + #1E2024-family cards;
  // only a faint tint and the muted primary tell themes apart.
  ThemeStyle.cute: (
    background: Color(0xFF141517),
    surface: Color(0xFF1E2024),
    primary: Color(0xFF9DB3A0), // muted sage
    secondary: Color(0xFFABA28E), // muted caramel grey
  ),
  ThemeStyle.glass: (
    background: Color(0xFF141618),
    surface: Color(0xFF1E2124),
    primary: Color(0xFF97ACB9), // muted haze blue
    secondary: Color(0xFFA2AAB3),
  ),
  ThemeStyle.crystal: (
    background: Color(0xFF141718),
    surface: Color(0xFF1E2224),
    primary: Color(0xFF94AEB6), // muted mist blue-grey
    secondary: Color(0xFF9CA99E),
  ),
  ThemeStyle.spring: (
    background: Color(0xFF141714),
    surface: Color(0xFF1E221E),
    primary: Color(0xFF9DB48F), // muted deeper sage
    secondary: Color(0xFFB0B48E),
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
    appBarTheme: AppBarTheme(
      backgroundColor: Colors.transparent,
      foregroundColor: onSurface,
      elevation: 0,
      scrolledUnderElevation: 0,
    ),
    cardTheme: CardThemeData(
      color: palette.surface,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MochiRadius.card),
        side: hairlineSide,
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: palette.surface,
      hintStyle: TextStyle(color: onSurfaceVariant),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(MochiRadius.button),
        borderSide: hairlineSide,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(MochiRadius.button),
        borderSide: hairlineSide,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(MochiRadius.button),
        borderSide: BorderSide(color: palette.primary, width: 1.2),
      ),
    ),
    chipTheme: ChipThemeData(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MochiRadius.label),
      ),
      side: hairlineSide,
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
        elevation: 0,
        textStyle: const TextStyle(fontWeight: FontWeight.w600),
      ),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        shape: buttonShape,
        elevation: smooth ? 0 : 1,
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
    ThemeStyle.cute: [Color(0xFFF8F7F4), Color(0xFFF4F5F1)],
    ThemeStyle.glass: [Color(0xFFF5F7F8), Color(0xFFF2F4F5)],
    ThemeStyle.crystal: [Color(0xFFF4F7F7), Color(0xFFF1F5F4)],
    ThemeStyle.spring: [Color(0xFFF6F8F3), Color(0xFFF3F6EE)],
  };

  static const _darkGradients = <ThemeStyle, List<Color>>{
    ThemeStyle.cute: [Color(0xFF141517), Color(0xFF121315)],
    ThemeStyle.glass: [Color(0xFF141618), Color(0xFF121416)],
    ThemeStyle.crystal: [Color(0xFF141718), Color(0xFF121517)],
    ThemeStyle.spring: [Color(0xFF141714), Color(0xFF121511)],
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
