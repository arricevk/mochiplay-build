import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/perf_profile.dart';

void main() {
  group('v0.28.57 layout-sized poster decode', () {
    test('small tile decodes below tier cap, quantized to 32', () {
      // 46dp tile @ DPR 2.75 = 127px -> quantized 128, not 144/260.
      expect(
        PerfProfile.standard.sizedDecodeWidth(
          requested: 144,
          layoutWidthDp: 46,
          devicePixelRatio: 2.75,
        ),
        128,
      );
    });
    test('grid poster still capped by tier', () {
      expect(
        PerfProfile.standard.sizedDecodeWidth(
          requested: 360,
          layoutWidthDp: 120,
          devicePixelRatio: 3,
        ),
        260, // tier cap, quantization never exceeds it
      );
      expect(
        PerfProfile.smooth.sizedDecodeWidth(
          requested: 360,
          layoutWidthDp: 120,
          devicePixelRatio: 3,
        ),
        160,
      );
    });
    test('hero uses hero cap; unknown layout falls back', () {
      expect(
        PerfProfile.standard.sizedDecodeWidth(
          requested: 900,
          layoutWidthDp: 390,
          devicePixelRatio: 2.75,
        ),
        640,
      );
      expect(
        PerfProfile.standard.sizedDecodeWidth(
          requested: 360,
          layoutWidthDp: null,
          devicePixelRatio: null,
        ),
        260,
      );
    });
  });
}
