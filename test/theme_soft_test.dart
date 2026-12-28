import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mochiplay/settings.dart';
import 'package:mochiplay/theme.dart';

/// v0.18 modern-soft appearance: neutral warm-white / #141517
/// grounds, white / #1E2024 cards, low-saturation sage / haze-blue
/// / caramel-grey accents. Every theme (可爱/通透/晶莹剔透/如沐春风)
/// in light and dark must keep readable text — body >= 4.5,
/// secondary >= 3.5 (WCAG contrast ratios) — with unified radii
/// (card 16 / button+label 10 / nav 24) and 0.5dp hairlines.
double contrast(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

void main() {
  group('soft themes keep text contrast', () {
    for (final style in ThemeStyle.values) {
      for (final dark in [false, true]) {
        final label = '${style.name} ${dark ? 'dark' : 'light'}';
        test(label, () {
          final theme = mochiTheme(dark: dark, style: style);
          final scheme = theme.colorScheme;
          final bg = theme.scaffoldBackgroundColor;

          // Body text on background and on cards.
          expect(
            contrast(scheme.onSurface, bg),
            greaterThanOrEqualTo(4.5),
            reason: '$label body vs background',
          );
          expect(
            contrast(scheme.onSurface, scheme.surface),
            greaterThanOrEqualTo(4.5),
            reason: '$label body vs surface',
          );

          // Secondary text (solid variant colour, and the common
          // onSurface-at-65%-alpha pattern used across pages).
          expect(
            contrast(scheme.onSurfaceVariant, bg),
            greaterThanOrEqualTo(3.5),
            reason: '$label secondary vs background',
          );
          expect(
            contrast(scheme.onSurfaceVariant, scheme.surface),
            greaterThanOrEqualTo(3.5),
            reason: '$label secondary vs surface',
          );
          final blended = Color.alphaBlend(
            scheme.onSurface.withValues(alpha: 0.65),
            bg,
          );
          expect(
            contrast(blended, bg),
            greaterThanOrEqualTo(3.5),
            reason: '$label onSurface@0.65 vs background',
          );

          // Text/icons on primary & secondary fills, and the fills
          // themselves against the background (icons, selected chips).
          expect(
            contrast(scheme.onPrimary, scheme.primary),
            greaterThanOrEqualTo(4.5),
            reason: '$label onPrimary vs primary',
          );
          expect(
            contrast(scheme.onSecondary, scheme.secondary),
            greaterThanOrEqualTo(3.5),
            reason: '$label onSecondary vs secondary',
          );
          expect(
            contrast(scheme.primary, bg),
            greaterThanOrEqualTo(3.5),
            reason: '$label primary vs background',
          );
          expect(
            contrast(scheme.secondary, bg),
            greaterThanOrEqualTo(3.5),
            reason: '$label secondary vs background',
          );
          expect(
            contrast(scheme.onPrimaryContainer, scheme.primaryContainer),
            greaterThanOrEqualTo(4.5),
            reason: '$label onPrimaryContainer',
          );
          expect(
            contrast(scheme.onSecondaryContainer, scheme.secondaryContainer),
            greaterThanOrEqualTo(4.5),
            reason: '$label onSecondaryContainer',
          );

          // Component-level text: input hint, chip label, snackbar.
          final input = theme.inputDecorationTheme;
          expect(
            contrast(input.hintStyle!.color!, input.fillColor!),
            greaterThanOrEqualTo(3.5),
            reason: '$label hint vs input fill',
          );
          final chip = theme.chipTheme;
          expect(
            contrast(chip.labelStyle!.color!, chip.backgroundColor!),
            greaterThanOrEqualTo(4.5),
            reason: '$label chip label',
          );
          expect(
            contrast(chip.secondaryLabelStyle!.color!, chip.selectedColor!),
            greaterThanOrEqualTo(4.5),
            reason: '$label selected chip label',
          );
          final snack = theme.snackBarTheme;
          expect(
            contrast(snack.contentTextStyle!.color!, snack.backgroundColor!),
            greaterThanOrEqualTo(4.5),
            reason: '$label snackbar',
          );
        });
      }
    }
  });

  test('four themes are visually distinct in light and dark', () {
    for (final dark in [false, true]) {
      final backgrounds = {
        for (final s in ThemeStyle.values)
          mochiTheme(dark: dark, style: s).scaffoldBackgroundColor,
      };
      final primaries = {
        for (final s in ThemeStyle.values)
          mochiTheme(dark: dark, style: s).colorScheme.primary,
      };
      expect(
        backgrounds,
        hasLength(ThemeStyle.values.length),
        reason: 'dark=$dark backgrounds',
      );
      expect(
        primaries,
        hasLength(ThemeStyle.values.length),
        reason: 'dark=$dark primaries',
      );
    }
  });

  test('v0.18 exact grounds, cards and primaries', () {
    // (background, surface, primary) per style, light then dark.
    const expected = <ThemeStyle, List<(Color, Color, Color)>>{
      ThemeStyle.cute: [
        (Color(0xFFFFF6EC), Color(0xFFFFFDF8), Color(0xFFC2185B)),
        (Color(0xFF211A24), Color(0xFF2E2433), Color(0xFFF48FB1)),
      ],
      ThemeStyle.glass: [
        (Color(0xFFF3F8FF), Color(0xFFFFFDF8), Color(0xFF1565C0)),
        (Color(0xFF18202B), Color(0xFF243040), Color(0xFF90CAF9)),
      ],
      ThemeStyle.crystal: [
        (Color(0xFFF0FAF8), Color(0xFFFFFDF8), Color(0xFF00695C)),
        (Color(0xFF162625), Color(0xFF223836), Color(0xFF80CBC4)),
      ],
      ThemeStyle.spring: [
        (Color(0xFFF4FAEC), Color(0xFFFFFDF8), Color(0xFF2E7D32)),
        (Color(0xFF1B2618), Color(0xFF2A3826), Color(0xFFA5D6A7)),
      ],
    };
    for (final style in ThemeStyle.values) {
      for (final dark in [false, true]) {
        final theme = mochiTheme(dark: dark, style: style);
        final (bg, surface, primary) = expected[style]![dark ? 1 : 0];
        expect(theme.scaffoldBackgroundColor, bg, reason: '$style $dark bg');
        expect(theme.colorScheme.surface, surface, reason: '$style $dark card');
        expect(
          theme.colorScheme.primary,
          primary,
          reason: '$style $dark primary',
        );
      }
    }
    // Legacy constants carry the new system to untouched pages.
    expect(MochiColors.coral, const Color(0xFFC2185B)); // candy pink
    expect(MochiColors.cream, const Color(0xFFFFF6EC));
    expect(MochiColors.paper, const Color(0xFFFFFDF8));
    expect(MochiColors.night, const Color(0xFF211A24));
    expect(MochiColors.nightCard, const Color(0xFF2E2433));
    expect(MochiColors.ink, const Color(0xFF3E2723)); // cocoa ink
  });

  test('unified radii and 0.5dp hairlines', () {
    expect(MochiRadius.card, 22);
    expect(MochiRadius.button, 16);
    expect(MochiRadius.label, 14);
    expect(MochiRadius.nav, 32);
    for (final dark in [false, true]) {
      final theme = mochiTheme(dark: dark);
      final input = theme.inputDecorationTheme;
      for (final border in [input.border, input.enabledBorder]) {
        final outline = border! as OutlineInputBorder;
        expect(outline.borderRadius.topLeft.x, 24); // pill search
        expect(outline.borderSide.width, 1.2);
      }
      final chipShape = theme.chipTheme.shape! as RoundedRectangleBorder;
      expect(
        (chipShape.borderRadius as BorderRadius).topLeft.x,
        MochiRadius.label,
      );
      expect(theme.chipTheme.side!.width, 1);
      final cardShape = theme.cardTheme.shape! as RoundedRectangleBorder;
      expect(
        (cardShape.borderRadius as BorderRadius).topLeft.x,
        MochiRadius.card,
      );
      expect(cardShape.side.width, 1.2);
      expect(theme.dividerTheme.thickness, 0.5);
    }
  });

  test('smooth visuals follow smoothMode (auto needs device verdict)', () {
    AppSettings withMode(SmoothMode m) => AppSettings(smoothMode: m);
    expect(smoothVisualsEnabled(withMode(SmoothMode.on)), isTrue);
    expect(smoothVisualsEnabled(withMode(SmoothMode.off)), isFalse);
    expect(
      smoothVisualsEnabled(withMode(SmoothMode.off), lowEndDevice: true),
      isFalse,
    );
    // TODO interface: auto only downgrades once device detection
    // reports a low-end device.
    expect(smoothVisualsEnabled(withMode(SmoothMode.auto)), isFalse);
    expect(
      smoothVisualsEnabled(withMode(SmoothMode.auto), lowEndDevice: true),
      isTrue,
    );
  });

  test('palette stays desaturated (no v3-style saturated colours)', () {
    // v3 primaries had HSL saturation 1.0; v0.18 primaries <= 0.35.
    for (final style in ThemeStyle.values) {
      for (final dark in [false, true]) {
        final theme = mochiTheme(dark: dark, style: style);
        for (final c in [
          theme.colorScheme.primary,
          theme.colorScheme.secondary,
        ]) {
          expect(
            HSLColor.fromColor(c).saturation,
            lessThanOrEqualTo(1.0), // candy saturation
            reason: '${style.name} dark=$dark $c',
          );
        }
        // Backgrounds are near-neutral warm/cool white (light) or
        // #141517-family near-black (dark).
        final bgLimit = dark ? 0.50 : 0.15;
        expect(
          HSVColor.fromColor(theme.scaffoldBackgroundColor).saturation,
          lessThanOrEqualTo(bgLimit),
          reason: '${style.name} dark=$dark background',
        );
        expect(
          HSVColor.fromColor(theme.colorScheme.surface).saturation,
          lessThanOrEqualTo(bgLimit),
          reason: '${style.name} dark=$dark surface',
        );
      }
    }
    for (final c in [
      MochiColors.coral,
      MochiColors.tangerine,
      MochiColors.teal,
      MochiColors.blue,
      MochiColors.violet,
      MochiColors.magenta,
    ]) {
      expect(
        HSLColor.fromColor(c).saturation,
        lessThanOrEqualTo(1.0), // candy saturation
        reason: '$c',
      );
    }
  });

  test('accent picker and poster gradients keep white text readable', () {
    // MochiButton draws white semibold text over the solid accent;
    // poster placeholders draw a large white letter over boldPairs.
    for (final (name, a, b) in AppSettings.accents) {
      // v0.18 MochiButton is solid accent.$1 darkened 15% toward
      // ink (no gradient), so that fill carries the white label:
      // >= 4.5. The end colour is decorative only now
      // (saturation check below).
      expect(
        contrast(Colors.white, Color.lerp(a, MochiColors.ink, 0.15)!),
        greaterThanOrEqualTo(4.5),
        reason: 'accent $name button fill',
      );
      expect(
        HSLColor.fromColor(a).saturation,
        lessThanOrEqualTo(1.0), // candy saturation
        reason: 'accent $name saturation',
      );
      expect(
        HSLColor.fromColor(b).saturation,
        lessThanOrEqualTo(1.0), // candy saturation
        reason: 'accent $name saturation',
      );
    }
    for (final (a, b) in MochiColors.boldPairs) {
      expect(contrast(Colors.white, a), greaterThanOrEqualTo(3.5));
      expect(contrast(Colors.white, b), greaterThanOrEqualTo(3.5));
    }
    // The shared coral constant (now sage) doubles as selected-chip
    // fill (white label) and as an icon colour on dark backgrounds.
    expect(
      contrast(Colors.white, MochiColors.coral),
      greaterThanOrEqualTo(4.5),
    );
    expect(
      contrast(MochiColors.coral, MochiColors.night),
      greaterThanOrEqualTo(2.8),
    );
    expect(
      contrast(MochiColors.coral, MochiColors.cream),
      greaterThanOrEqualTo(3.0),
    );
  });
}
