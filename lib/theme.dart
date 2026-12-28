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
  // v0.28.26 Netflix 风二：海报小圆角、无厚框，卡片/按钮统一小半径。
  static const double card = 8;
  static const double button = 8;

  /// Chips / small labels share the button radius.
  static const double label = 8;

  /// Bottom navigation bar (full-width black bar, no capsule).
  static const double nav = 0;

  /// Tiny poster corner badges.
  static const double badge = 4;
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
  /// Netflix red accent (v0.28.26).
  static const netflixRed = Color(0xFFE50914);
  static const coral = netflixRed;
  static const tangerine = Color(0xFFB3B3B3);
  static const sunny = Color(0xFFF5C518); // rating gold
  static const teal = Color(0xFF8C8C8C);
  static const blue = Color(0xFFB3B3B3);
  static const violet = Color(0xFF737373);
  static const magenta = netflixRed;
  static const cream = Color(0xFF141414); // dark surface (legacy name)
  static const paper = Color(0xFF1A1A1A); // dark card (legacy name)
  static const ink = Color(0xFF141414); // near-black text on light fills
  static const inkSoft = Color(0xFFB3B3B3); // secondary text
  static const offWhite = Color(0xFFFFFFFF); // primary text on black
  static const offWhiteSoft = Color(0xFFB3B3B3); // secondary text on black
  static const night = Color(0xFF000000); // pure black ground
  static const nightCard = Color(0xFF141414); // dark card
  static const nightCard2 = Color(0xFF1F1F1F); // dark secondary surface

  /// Hairline colours (card / input / chip outlines): quiet dark grey.
  static const hairlineLight = Color(0xFF262626);
  static const hairlineDark = Color(0xFF262626);

  static const peach = tangerine;
  static const mint = teal;
  static const sky = blue;
  static const lavender = violet;

  /// Soft gradient pairs for poster placeholders: sage, haze blue,
  /// mist blue-grey, caramel grey, slate. Every end keeps >= 3.5
  /// contrast against the white placeholder letter.
  /// (Name kept from v3 for API compatibility.)
  static const boldPairs = <(Color, Color)>[
    (Color(0xFF262626), Color(0xFF141414)),
    (Color(0xFF3A0A0E), Color(0xFF1A0507)),
    (Color(0xFF2E2E2E), Color(0xFF181818)),
    (Color(0xFF421016), Color(0xFF20080B)),
    (Color(0xFF333333), Color(0xFF1C1C1C)),
    (Color(0xFF4A0E14), Color(0xFF24070A)),
  ];

  /// Legacy category/nav tile fills: now flat dark greys so the
  /// posters and the red accent carry the colour (v0.28.26).
  static const candyBlocks = <Color>[
    Color(0xFF1F1F1F),
    Color(0xFF262626),
    Color(0xFF1A1A1A),
    Color(0xFF2E2E2E),
    Color(0xFF222222),
    Color(0xFF333333),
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

// v0.28.26 Netflix 风二：所有风格统一纯黑/深黑底 + 红色强调，
// 风格之间只差底色/卡面深浅与红色色阶，选中态一律红色。
const _lightPalettes = <ThemeStyle, _Palette>{
  ThemeStyle.cute: (
    background: Color(0xFF0D0D0D),
    surface: Color(0xFF1A1A1A),
    primary: Color(0xFFE50914),
    secondary: Color(0xFFB3B3B3),
  ),
  ThemeStyle.glass: (
    background: Color(0xFF0A0A0A),
    surface: Color(0xFF1F1F1F),
    primary: Color(0xFFDB202C),
    secondary: Color(0xFFA6A6A6),
  ),
  ThemeStyle.crystal: (
    background: Color(0xFF111111),
    surface: Color(0xFF242424),
    primary: Color(0xFFD81F26),
    secondary: Color(0xFFBFBFBF),
  ),
  ThemeStyle.spring: (
    background: Color(0xFF080808),
    surface: Color(0xFF181818),
    primary: Color(0xFFEC0E1A),
    secondary: Color(0xFF999999),
  ),
};

const _darkPalettes = <ThemeStyle, _Palette>{
  ThemeStyle.cute: (
    background: Color(0xFF000000),
    surface: Color(0xFF141414),
    primary: Color(0xFFE50914),
    secondary: Color(0xFFB3B3B3),
  ),
  ThemeStyle.glass: (
    background: Color(0xFF050505),
    surface: Color(0xFF181818),
    primary: Color(0xFFDB202C),
    secondary: Color(0xFFA6A6A6),
  ),
  ThemeStyle.crystal: (
    background: Color(0xFF0A0A0A),
    surface: Color(0xFF1F1F1F),
    primary: Color(0xFFD81F26),
    secondary: Color(0xFFBFBFBF),
  ),
  ThemeStyle.spring: (
    background: Color(0xFF030303),
    surface: Color(0xFF121212),
    primary: Color(0xFFEC0E1A),
    secondary: Color(0xFF999999),
  ),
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
  final onPrimary = Colors.white; // white on Netflix red
  final hairline = dark ? MochiColors.hairlineDark : MochiColors.hairlineLight;
  final scheme =
      ColorScheme.fromSeed(
        seedColor: palette.primary,
        brightness: Brightness.dark, // scheme1 navy always
      ).copyWith(
        primary: palette.primary,
        onPrimary: onPrimary,
        primaryContainer: Color.lerp(palette.primary, palette.background, 0.78),
        onPrimaryContainer: Color.lerp(palette.primary, Colors.white, 0.35),
        secondary: palette.secondary,
        onSecondary: Colors.black, // black on grey secondary
        secondaryContainer: Color.lerp(
          palette.secondary,
          palette.background,
          0.78,
        ),
        onSecondaryContainer: Color.lerp(palette.secondary, Colors.white, 0.35),
        surface: palette.surface,
        onSurface: onSurface,
        onSurfaceVariant: onSurfaceVariant,
        outline: const Color(0xFF333333),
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
      elevation: 0, // flat Netflix surfaces: no shadows (fluency)
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MochiRadius.card),
        side: BorderSide(color: hairline, width: 0.5),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: palette.surface,
      hintStyle: TextStyle(color: onSurfaceVariant),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: hairline, width: 0.5),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: hairline, width: 0.5),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: palette.primary, width: 1.5),
      ),
    ),
    chipTheme: ChipThemeData(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MochiRadius.label),
      ),
      side: BorderSide(color: hairline, width: 0.5),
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
        elevation: 0,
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
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MochiRadius.card),
        side: hairlineSide,
      ),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: palette.surface,
      elevation: 0,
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
      backgroundColor: MochiColors.nightCard2,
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
    ThemeStyle.cute: [Color(0xFF0D0D0D), Color(0xFF0D0D0D)],
    ThemeStyle.glass: [Color(0xFF0A0A0A), Color(0xFF0A0A0A)],
    ThemeStyle.crystal: [Color(0xFF111111), Color(0xFF111111)],
    ThemeStyle.spring: [Color(0xFF080808), Color(0xFF080808)],
  };

  static const _darkGradients = <ThemeStyle, List<Color>>{
    ThemeStyle.cute: [Color(0xFF000000), Color(0xFF000000)],
    ThemeStyle.glass: [Color(0xFF050505), Color(0xFF050505)],
    ThemeStyle.crystal: [Color(0xFF0A0A0A), Color(0xFF0A0A0A)],
    ThemeStyle.spring: [Color(0xFF030303), Color(0xFF030303)],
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
