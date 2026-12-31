import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/header_retry.dart';
import 'package:mochiplay/services/voice_search.dart';
import 'package:mochiplay/settings.dart';

void main() {
  group('AI removed v0.28.49, local recovery kept', () {
    test('header retry variants: desktop+origin, then TV+no referer', () {
      final v = headerRetryVariants('https://cdn.example.com/a/b.m3u8');
      expect(v, hasLength(2));
      expect(v[0]['User-Agent'], contains('Windows NT'));
      expect(v[0]['Referer'], 'https://cdn.example.com/');
      expect(v[1]['User-Agent'], contains('Android 11; TV'));
      expect(v[1]['Referer'], '');
    });
    test('only 403/401 are header-retryable', () {
      expect(isHeaderRetryableError('HTTP 403 Forbidden'), isTrue);
      expect(isHeaderRetryableError('401 Unauthorized'), isTrue);
      expect(isHeaderRetryableError('HTTP 404'), isFalse);
      expect(isHeaderRetryableError('timeout'), isFalse);
    });
    test('settings JSON carries no AI fields/key', () {
      final j = const AppSettings().toJson();
      for (final k in [
        'aiRepairEnabled',
        'aiProvider',
        'aiApiKey',
        'aiBaseUrl',
        'aiModel',
        'aiProxy',
      ]) {
        expect(j.containsKey(k), isFalse, reason: k);
      }
    });
    test('pre-v48 playback proxy cleared once, then refill persists', () {
      final migrated = AppSettings.fromJson({
        'proxy': 'http://127.0.0.1:7890',
      });
      expect(migrated.proxy, '');
      final refilled = migrated.copyWith(proxy: 'http://127.0.0.1:1080');
      final round = AppSettings.fromJson(refilled.toJson());
      expect(round.proxy, 'http://127.0.0.1:1080');
    });
    test('voice query normalization strips punctuation', () {
      expect(normalizeVoiceQuery('云初令。'), '云初令');
      expect(normalizeVoiceQuery('  沙丘3！ '), '沙丘3');
      expect(normalizeVoiceQuery(''), '');
    });
    test('v48 settings keep playback proxy as stored', () {
      final s = AppSettings.fromJson({
        'proxy': '',
        'aiProxy': 'http://127.0.0.1:7890',
        'aiApiKey': 'should-be-dropped',
      });
      expect(s.proxy, '');
      expect(s.toJson().containsKey('aiApiKey'), isFalse);
    });
  });
}
