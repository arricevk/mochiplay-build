import 'package:flutter/services.dart';

/// Failure to encrypt/decrypt a credential via the native secure store.
///
/// Thrown instead of ever falling back to plaintext: a silent fallback
/// would quietly undo the whole point of encrypting credentials at rest
/// (v0.14 spider jars run with app permissions and can read files).
/// Callers decide what a failure means — e.g. keep the ciphertext and
/// ask the user to log in again — but must not overwrite stored
/// ciphertext with an empty/plaintext value on failure.
class SecureStoreException implements Exception {
  const SecureStoreException(this.message, {this.cause});

  /// Human-readable (Chinese) description, safe to show in the UI.
  final String message;

  /// The underlying [PlatformException]/[MissingPluginException], if any.
  final Object? cause;

  @override
  String toString() => 'SecureStoreException: $message';
}

/// Dart side of the Android Keystore credential store
/// (`SecureStore.kt`, AES-256-GCM, key alias `mochiplay_credentials`).
///
/// Stored form: `enc:v1:` + Base64(iv + ciphertext). The prefix lets
/// readers tell encrypted values from legacy plaintext (pre-v0.14
/// `cloud_accounts_v1`) so migration is just: decrypt-if-needed on load,
/// encrypt-if-needed on save.
///
/// Failure policy: no plaintext fallback, ever. On a platform without
/// the native side (tests, desktop) or when the Keystore rejects the
/// operation, methods throw [SecureStoreException]; widget/unit tests
/// inject a mock [MethodChannel] instead. The one pass-through is the
/// empty string: there is no secret to protect, and preserving `''`
/// keeps "no credential" semantics intact without a channel round-trip.
class SecureStoreService {
  SecureStoreService({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  final MethodChannel _channel;

  static const channelName = 'mochiplay/secure_store';

  /// Marker prefix of an encrypted stored value. Bump the version if
  /// the native format ever changes; [isEncrypted] keys off this.
  static const prefix = 'enc:v1:';

  /// Whether [value] is in encrypted stored form. Note a plaintext
  /// credential literally starting with `enc:v1:` would be mistaken
  /// for ciphertext — acceptable for tokens/cookies/JSON blobs (none
  /// start that way), and decryption of such a value fails loudly
  /// rather than silently.
  static bool isEncrypted(String value) => value.startsWith(prefix);

  /// Encrypt [plain] into stored form (`enc:v1:...`).
  /// `''` passes through unchanged. Throws [SecureStoreException] on
  /// any native failure — never returns the plaintext.
  Future<String> encrypt(String plain) async {
    if (plain.isEmpty) return plain;
    final encoded = await _invoke('encrypt', plain, '加密');
    return '$prefix$encoded';
  }

  /// Decrypt a stored-form value back to plaintext. A value without
  /// the prefix is treated as raw Base64(iv + ciphertext) (the native
  /// wire format). `''` passes through unchanged. Throws
  /// [SecureStoreException] when the ciphertext is corrupt, tampered,
  /// or was encrypted under a key this device no longer has (e.g.
  /// data restored onto a new phone) — the caller should keep the
  /// ciphertext and prompt re-login, not discard it silently.
  Future<String> decrypt(String stored) async {
    if (stored.isEmpty) return stored;
    final payload = isEncrypted(stored)
        ? stored.substring(prefix.length)
        : stored;
    if (payload.isEmpty) {
      throw const SecureStoreException('凭据解密失败：密文为空，数据可能已损坏');
    }
    return _invoke('decrypt', payload, '解密');
  }

  /// Encrypt unless [value] is already encrypted (or empty).
  /// Idempotent: safe to run on every save, including over values
  /// loaded from an already-migrated store.
  Future<String> encryptIfNeeded(String value) =>
      (value.isEmpty || isEncrypted(value))
      ? Future.value(value)
      : encrypt(value);

  /// Decrypt if [value] is encrypted; legacy plaintext passes through
  /// unchanged (that's what makes pre-v0.14 data readable for
  /// migration). Encrypted-but-undecryptable values throw
  /// [SecureStoreException] — see [decrypt].
  Future<String> decryptIfNeeded(String value) =>
      isEncrypted(value) ? decrypt(value) : Future.value(value);

  Future<String> _invoke(String method, String text, String verb) async {
    final String? result;
    try {
      result = await _channel.invokeMethod<String>(method, {'text': text});
    } on MissingPluginException catch (e) {
      throw SecureStoreException(
        '凭据$verb失败：当前平台没有安全存储（未注册 $channelName 通道）',
        cause: e,
      );
    } on PlatformException catch (e) {
      throw SecureStoreException('凭据$verb失败：${e.message ?? e.code}', cause: e);
    }
    if (result == null || result.isEmpty) {
      // Native side returned nothing usable. For decrypt, an empty
      // plaintext can't occur here ('' short-circuits above), so an
      // empty result is a failure, not a value.
      throw SecureStoreException('凭据$verb失败：原生层未返回结果');
    }
    return result;
  }
}
