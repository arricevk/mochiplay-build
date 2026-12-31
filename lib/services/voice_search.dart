class VoiceSearch {
  static String? lastError;
  static Future<String?> recognize({
    required void Function(String partial) onPartial,
    required void Function(String status) onStatus,
  }) async {
    lastError = 'bisect';
    return null;
  }
  static void finish() {}
  static void cancel() {}
}
String normalizeVoiceQuery(String raw) =>
    raw.trim().replaceAll(RegExp(r'\s+'), '');
