import 'package:flutter/services.dart';

/// Voice search (v0.28.52): native side enumerates on-device
/// RecognitionService providers, prefers domestic ones
/// (Honor/Huawei/iFlytek/...) and excludes Google, which
/// needs a VPN in mainland China. Returns the recognized
/// text, or null when cancelled/nothing heard; on failure
/// [lastError] carries the native explanation (including the
/// provider packages found) for the caller to show.
class VoiceSearch {
  static const _channel = MethodChannel('mochiplay/voice_search');

  static String? lastError;

  static Future<String?> recognize() async {
    lastError = null;
    try {
      final text = await _channel.invokeMethod<String>('recognize');
      final cleaned = normalizeVoiceQuery(text ?? '');
      return cleaned.isEmpty ? null : cleaned;
    } on PlatformException catch (e) {
      lastError = e.message;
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
