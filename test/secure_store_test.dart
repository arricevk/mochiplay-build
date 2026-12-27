import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mochiplay/services/secure_store.dart';

/// Fake native side: reversible stand-in for the Keystore cipher.
/// encrypt -> Base64('fake:' + text), decrypt -> inverse. Records
/// every call so tests can prove pass-throughs never hit the channel.
class _FakeNative {
  final calls = <MethodCall>[];

  /// When set, the handler throws this instead of answering.
  Object? failure;

  /// When true, the handler answers null (broken native side).
  bool returnNull = false;

  Future<Object?> handle(MethodCall call) async {
    calls.add(call);
    final f = failure;
    if (f != null) throw f;
    if (returnNull) return null;
    final text = (call.arguments as Map)['text'] as String;
    return switch (call.method) {
      'encrypt' => base64Encode(utf8.encode('fake:$text')),
      'decrypt' => utf8.decode(base64Decode(text)).replaceFirst('fake:', ''),
      _ => throw PlatformException(code: 'not_implemented'),
    };
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('mochiplay/secure_store_test');
  late _FakeNative native;
  late SecureStoreService service;

  setUp(() {
    native = _FakeNative();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, native.handle);
    service = SecureStoreService(channel: channel);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('isEncrypted', () {
    test('recognises the enc:v1: prefix only', () {
      expect(SecureStoreService.isEncrypted('enc:v1:aGVsbG8='), isTrue);
      // Prefix alone still counts: decrypt must fail loudly on it,
      // not treat it as plaintext and re-encrypt / pass it through.
      expect(SecureStoreService.isEncrypted('enc:v1:'), isTrue);
      expect(SecureStoreService.isEncrypted(''), isFalse);
      expect(SecureStoreService.isEncrypted('[{"kind":"aliyun"}]'), isFalse);
      expect(SecureStoreService.isEncrypted('refresh-token-abc'), isFalse);
      expect(SecureStoreService.isEncrypted('ENC:V1:aGVsbG8='), isFalse);
      expect(SecureStoreService.isEncrypted(' enc:v1:aGVsbG8='), isFalse);
      expect(SecureStoreService.isEncrypted('enc:v2:aGVsbG8='), isFalse);
    });
  });

  group('encrypt / decrypt', () {
    test('encrypt returns prefixed stored form, decrypt round-trips', () async {
      final stored = await service.encrypt('token-秘密-123');
      expect(stored, startsWith(SecureStoreService.prefix));
      expect(stored, isNot(contains('token')));
      expect(native.calls.single.method, 'encrypt');
      expect((native.calls.single.arguments as Map)['text'], 'token-秘密-123');

      expect(await service.decrypt(stored), 'token-秘密-123');
      // Native side receives the raw Base64 payload, prefix stripped.
      expect(
        (native.calls.last.arguments as Map)['text'],
        stored.substring(SecureStoreService.prefix.length),
      );
    });

    test('decrypt also accepts raw Base64 without the prefix', () async {
      final raw = base64Encode(utf8.encode('fake:abc'));
      expect(await service.decrypt(raw), 'abc');
    });

    test(
      'empty string passes through both ways without channel calls',
      () async {
        expect(await service.encrypt(''), '');
        expect(await service.decrypt(''), '');
        expect(native.calls, isEmpty);
      },
    );
  });

  group('encryptIfNeeded', () {
    test('encrypts plaintext once, then is idempotent', () async {
      final once = await service.encryptIfNeeded('cookie=xyz');
      expect(SecureStoreService.isEncrypted(once), isTrue);
      expect(native.calls, hasLength(1));

      final twice = await service.encryptIfNeeded(once);
      expect(twice, once);
      expect(native.calls, hasLength(1), reason: 'no double encryption');
    });

    test('empty value passes through without a channel call', () async {
      expect(await service.encryptIfNeeded(''), '');
      expect(native.calls, isEmpty);
    });
  });

  group('decryptIfNeeded', () {
    test('legacy plaintext passes through without a channel call', () async {
      const legacy = '[{"kind":"quark","credential":"old-token"}]';
      expect(await service.decryptIfNeeded(legacy), legacy);
      expect(await service.decryptIfNeeded(''), '');
      expect(native.calls, isEmpty);
    });

    test('encrypted value is decrypted', () async {
      final stored = await service.encrypt('s3cret');
      expect(await service.decryptIfNeeded(stored), 's3cret');
    });
  });

  group('failure policy: throw, never fall back to plaintext', () {
    test('native decrypt failure throws SecureStoreException', () async {
      native.failure = PlatformException(
        code: 'decrypt_failed',
        message: '凭据解密失败：AEADBadTagException',
      );
      await expectLater(
        service.decryptIfNeeded('enc:v1:dGFtcGVyZWQ='),
        throwsA(
          isA<SecureStoreException>().having(
            (e) => e.message,
            'message',
            contains('解密失败'),
          ),
        ),
      );
    });

    test(
      'native encrypt failure throws instead of returning plaintext',
      () async {
        native.failure = PlatformException(
          code: 'encrypt_failed',
          message: '凭据加密失败：KeyStoreException',
        );
        await expectLater(
          service.encryptIfNeeded('token'),
          throwsA(isA<SecureStoreException>()),
        );
      },
    );

    test('missing native channel throws SecureStoreException', () async {
      final orphan = SecureStoreService(
        channel: const MethodChannel('mochiplay/secure_store_absent'),
      );
      await expectLater(
        orphan.encrypt('token'),
        throwsA(
          isA<SecureStoreException>().having(
            (e) => e.message,
            'message',
            contains('没有安全存储'),
          ),
        ),
      );
    });

    test('null native result throws SecureStoreException', () async {
      native.returnNull = true;
      await expectLater(
        service.encrypt('token'),
        throwsA(isA<SecureStoreException>()),
      );
    });

    test('prefix with empty payload throws without a channel call', () async {
      await expectLater(
        service.decrypt('enc:v1:'),
        throwsA(isA<SecureStoreException>()),
      );
      expect(native.calls, isEmpty);
    });
  });
}
