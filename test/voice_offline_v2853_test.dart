import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/voice_search.dart';

void main() {
  test('normalize drops model spacing and punctuation', () {
    expect(normalizeVoiceQuery('云 初 令'), '云初令');
    expect(normalizeVoiceQuery('霍元甲。'), '霍元甲');
    expect(normalizeVoiceQuery('  沙 丘 3 '), '沙丘3');
    expect(normalizeVoiceQuery(''), '');
  });
}
