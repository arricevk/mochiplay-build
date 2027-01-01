import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/pages/player_page.dart';
import 'package:mochiplay/services/hls_proxy.dart';
import 'package:mochiplay/widgets/glass.dart';

void main() {
  test('startup ramp: only first segment before first serve (v62)', () {
    // Prepare phase: one prefetch (the first segment) may run.
    expect(startupPrefetchLimit(limit: 8, demandServed: 0), 1);
    expect(startupPrefetchLimit(limit: 12, demandServed: 0), 1);
    expect(startupPrefetchLimit(limit: 1, demandServed: 0), 1);
    // mpv blocked on first demand: no new prefetch starts, the
    // first segment owns the whole pipe.
    expect(
      startupPrefetchLimit(limit: 8, demandServed: 0, demandInFlight: 1),
      0,
    );
  });
  test('full concurrency resumes after first segment served', () {
    expect(startupPrefetchLimit(limit: 8, demandServed: 1), 8);
    expect(startupPrefetchLimit(limit: 3, demandServed: 5), 3);
  });

  test('startup cache small via proxy, full direct', () {
    expect(startupCacheMb(forwardMb: 96, viaProxy: true), 32);
    expect(startupCacheMb(forwardMb: 96, viaProxy: false), 96);
    expect(startupCacheMb(forwardMb: 16, viaProxy: true), 16);
  });
  test('poster limit yields during playback', () {
    expect(posterLimitDuringPlayback(base: 6, playing: true), 2);
    expect(posterLimitDuringPlayback(base: 6, playing: false), 6);
    expect(posterLimitDuringPlayback(base: 1, playing: true), 1);
  });
}
