import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

/// Voice search (v0.28.53): fully offline, on-device Chinese
/// ASR. The Honor phone exposes no domestic RecognitionService
/// (only Claude/Facebook/Google-TTS packages enumerate, and
/// Google speech needs a VPN in mainland China), so the app
/// bundles the sherpa-onnx streaming Zipformer zh-14M int8
/// model (~25 MB, Apache-2.0) and records 16 kHz PCM natively.
/// No network, no API key, no system recognizer UI — the
/// search page shows its own native bottom sheet.
class VoiceSearch {
  static const _channel = MethodChannel('mochiplay/voice_search');
  static const _audio = EventChannel('mochiplay/voice_audio');

  static String? lastError;

  static bool _bindingsReady = false;
  static sherpa.OnlineRecognizer? _recognizer;

  static Completer<String?>? _pending;
  static StreamSubscription<dynamic>? _sub;
  static sherpa.OnlineStream? _stream;
  static Timer? _maxTimer;
  static String _partial = '';

  static const _modelFiles = <String, int>{
    'encoder.int8.onnx': 21621684,
    'decoder.int8.onnx': 1888682,
    'joiner.int8.onnx': 1795562,
    'tokens.txt': 48697,
  };

  /// Copy bundled model assets to filesDir/asr once (sherpa
  /// needs real file paths) and create the recognizer.
  static Future<sherpa.OnlineRecognizer> _ensureRecognizer(
    void Function(String status) onStatus,
  ) async {
    final cached = _recognizer;
    if (cached != null) return cached;
    onStatus('正在准备离线语音模型…');
    final dirPath =
        await _channel.invokeMethod<String>('modelDir') ?? '';
    if (dirPath.isEmpty) {
      throw StateError('无法获取模型目录');
    }
    final dir = Directory(dirPath);
    await dir.create(recursive: true);
    for (final entry in _modelFiles.entries) {
      final file = File('$dirPath/${entry.key}');
      if (await file.exists() && await file.length() == entry.value) {
        continue;
      }
      final data = await rootBundle.load('assets/asr/${entry.key}');
      await file.writeAsBytes(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        flush: true,
      );
    }
    if (!_bindingsReady) {
      sherpa.initBindings();
      _bindingsReady = true;
    }
    final recognizer = sherpa.OnlineRecognizer(
      sherpa.OnlineRecognizerConfig(
        model: sherpa.OnlineModelConfig(
          transducer: sherpa.OnlineTransducerModelConfig(
            encoder: '$dirPath/encoder.int8.onnx',
            decoder: '$dirPath/decoder.int8.onnx',
            joiner: '$dirPath/joiner.int8.onnx',
          ),
          tokens: '$dirPath/tokens.txt',
          numThreads: 2,
          debug: false,
          modelType: 'zipformer2',
        ),
        enableEndpoint: true,
        rule1MinTrailingSilence: 2.4,
        rule2MinTrailingSilence: 1.2,
        rule3MinUtteranceLength: 20,
      ),
    );
    _recognizer = recognizer;
    return recognizer;
  }

  /// Listen until endpoint (silence), [finish], [cancel], or
  /// 15 s. [onPartial] receives live text, [onStatus] phases.
  static Future<String?> recognize({
    required void Function(String partial) onPartial,
    required void Function(String status) onStatus,
  }) async {
    lastError = null;
    if (_pending != null) {
      lastError = '语音识别已打开';
      return null;
    }
    final completer = Completer<String?>();
    _pending = completer;
    _partial = '';
    try {
      final granted =
          await _channel.invokeMethod<bool>('ensurePermission') ??
              false;
      if (!granted) {
        lastError = '语音搜索需要录音权限，请在系统设置里允许 MochiPlay 使用麦克风';
        _pending = null;
        return null;
      }
      final recognizer = await _ensureRecognizer(onStatus);
      if (_pending != completer) return await completer.future;
      final stream = recognizer.createStream();
      _stream = stream;
      onStatus('正在听…说出片名');
      _sub = _audio.receiveBroadcastStream().listen(
        (event) {
          if (_pending != completer) return;
          final bytes = event as Uint8List;
          final samples = Float32List(bytes.length ~/ 2);
          final view = ByteData.sublistView(bytes);
          for (var i = 0; i < samples.length; i++) {
            samples[i] = view.getInt16(i * 2, Endian.little) / 32768.0;
          }
          stream.acceptWaveform(samples: samples, sampleRate: 16000);
          while (recognizer.isReady(stream)) {
            recognizer.decode(stream);
          }
          final text = recognizer.getResult(stream).text.trim();
          if (text != _partial) {
            _partial = text;
            onPartial(text);
          }
          if (text.isNotEmpty && recognizer.isEndpoint(stream)) {
            _complete(text);
          }
        },
        onError: (Object e) {
          lastError = '录音失败：$e';
          _complete(null);
        },
      );
      await _channel.invokeMethod<void>('startRecording');
      _maxTimer = Timer(const Duration(seconds: 15), () {
        _complete(_partial.isEmpty ? null : _partial);
      });
    } on PlatformException catch (e) {
      lastError = e.message ?? '语音识别失败';
      _cleanup();
      if (!completer.isCompleted) completer.complete(null);
    } catch (e) {
      lastError = '离线语音初始化失败：$e';
      _cleanup();
      if (!completer.isCompleted) completer.complete(null);
    }
    final text = await completer.future;
    final cleaned = normalizeVoiceQuery(text ?? '');
    return cleaned.isEmpty ? null : cleaned;
  }

  /// User tapped “说完了”: return whatever was heard.
  static void finish() =>
      _complete(_partial.isEmpty ? null : _partial);

  /// User cancelled: return null, no error message.
  static void cancel() => _complete(null);

  static void _complete(String? text) {
    final completer = _pending;
    if (completer == null) return;
    _cleanup();
    if (!completer.isCompleted) completer.complete(text);
  }

  static void _cleanup() {
    _pending = null;
    _maxTimer?.cancel();
    _maxTimer = null;
    _sub?.cancel();
    _sub = null;
    _channel.invokeMethod<void>('stopRecording').catchError((_) {});
    _stream?.free();
    _stream = null;
  }
}

/// Recognizers append sentence punctuation （。！？) and spaces;
/// a title search wants neither. The zh-14M model emits
/// space-separated characters, so drop inner spaces too.
String normalizeVoiceQuery(String raw) {
  var q = raw.trim();
  q = q.replaceAll(RegExp(r'[\s。！？!?.,，、；;：:]+$'), '');
  q = q.replaceAll(RegExp(r'\s+'), '');
  return q.trim();
}
