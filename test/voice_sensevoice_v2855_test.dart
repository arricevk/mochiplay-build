import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/voice_search.dart';

void main() {
  test('SenseVoice output normalization', () {
    expect(normalizeVoiceQuery('<|zh|><|NEUTRAL|>云初令。'), '云初令');
    expect(normalizeVoiceQuery('沙丘 3！'), '沙丘3');
    expect(normalizeVoiceQuery(''), '');
  });
}
