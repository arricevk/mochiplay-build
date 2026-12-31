import 'package:flutter/services.dart';

/// System speech recognition for voice search (v0.28.49).
/// Delegates to the device's recognizer UI via
/// RecognizerIntent (native side), so no RECORD_AUDIO
/// permission and no bundled model. Returns the recognized
/// text, or null when cancelled/unavailable — callers show a
/// hint instead of failing silently.
class VoiceSearch {
  static const _channel = MethodChannel('mochiplay/voice_search');

  static Future<String?> recognize() async {
    try {
      final text = await _channel.invokeMethod<String>('recognize');
      final cleaned = normalizeVoiceQuery(text ?? '');
      return cleaned.isEmpty ? null : cleaned;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}

/// Recognizers append sentence punctuation （。！？) and spaces;
/// a title search wants neither.
String normalizeVoiceQuery(String raw) {
  var q = raw.trim();
  q = q.replaceAll(RegExp(r'[\s。！？!?.,，、；;：:]+$'), '');
  return q.trim();
}
