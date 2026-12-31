import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/perf_profile.dart';
import 'package:mochiplay/services/site_health.dart';
import 'package:mochiplay/widgets/glass.dart';

void main() {
  group('v0.28.56 network/memory tuning', () {
    test('poster concurrency caps per tier', () {
      expect(PerfProfile.standard.posterConcurrency, 6);
      expect(PerfProfile.smooth.posterConcurrency, 3);
    });

    test('poster gate admits up to limit, then queues FIFO', () async {
      final gate = PosterLoadGate();
      await gate.acquire(2);
      await gate.acquire(2);
      expect(gate.active, 2);
      var thirdGranted = false;
      final third = gate.acquire(2).then((_) => thirdGranted = true);
      await Future<void>.delayed(Duration.zero);
      expect(thirdGranted, isFalse);
      expect(gate.waiting, 1);
      gate.release();
      await third;
      expect(thirdGranted, isTrue);
      expect(gate.active, 2); // slot handed over, not freed
      gate.release();
      gate.release();
      expect(gate.active, 0);
    });

    test('background retest yields to playback', () {
      expect(
        screeningWorkerCap(workers: 4, playbackActive: true, deep: false),
        2,
      );
      expect(
        screeningWorkerCap(workers: 4, playbackActive: false, deep: false),
        4,
      );
    });
  });
}
