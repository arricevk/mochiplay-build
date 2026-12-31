import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/hls_proxy.dart';

void main() {
  test('startup ramp caps prefetch at 2 before first serve', () {
    expect(startupPrefetchLimit(limit: 8, demandServed: 0), 2);
    expect(startupPrefetchLimit(limit: 12, demandServed: 0), 2);
    expect(startupPrefetchLimit(limit: 1, demandServed: 0), 1);
  });
  test('full concurrency resumes after first segment served', () {
    expect(startupPrefetchLimit(limit: 8, demandServed: 1), 8);
    expect(startupPrefetchLimit(limit: 3, demandServed: 5), 3);
  });
}
