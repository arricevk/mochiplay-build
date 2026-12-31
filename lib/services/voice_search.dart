import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

/// Voice search (v0.28.55): Alibaba SenseVoiceSmall int8
/// (FunASR, open source) via sherpa-onnx, fully offline after
/// a one-time model download. The int8 model is 239 MB, so
/// bundling it would triple the APK; instead it downloads on
/// first use (resumable, China mirror first) into filesDir and
/// the old bundled zh-14M streaming model is gone, shrinking
/// the APK. SenseVoice is non-streaming: record the utterance,
/// endpoint on trailing silence, decode the whole clip — much
/// more accurate for titles than the 14M streaming model.
class VoiceSearch {
  static const _channel = MethodChannel('mochiplay/voice_search');
  static const _audio = EventChannel('mochiplay/voice_audio');

  static String? lastError;

  static bool _bindingsReady = false;
  static sherpa.OfflineRecognizer? _recognizer;

  static Completer<String?>? _pending;
  static StreamSubscription<dynamic>? _sub;
  static Timer? _maxTimer;
  static void Function(String status)? _onStatus;
  static final List<double> _samples = [];
  static bool _heardSpeech = false;
  static int _silenceChunks = 0;
  static bool _decoding = false;

  // SenseVoiceSmall int8 (sherpa-onnx packaging of
  // FunAudioLLM/SenseVoiceSmall, 2024-07-17).
  static const _modelFiles = <String, int>{
    'model.int8.onnx': 239233841,
    'tokens.txt': 315894,
  };
  static const _modelBases = [
    'https://hf-mirror.com/csukuangfj/'
        'sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/',
    'https://huggingface.co/csukuangfj/'
        'sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/',
  ];

  static Future<sherpa.OfflineRecognizer> _ensureRecognizer(
    void Function(String status) onStatus,
  ) async {
    final cached = _recognizer;
    if (cached != null) return cached;
    final dirPath =
        await _channel.invokeMethod<String>('copyModel') ?? '';
    if (dirPath.isEmpty) {
      throw StateError('无法准备离线语音模型');
    }
    await _downloadModel(dirPath, onStatus);
    onStatus('正在加载 SenseVoice 模型…');
    await _stage('initBindings');
    if (!_bindingsReady) {
      sherpa.initBindings();
      _bindingsReady = true;
    }
    await _stage('createRecognizer');
    final recognizer = await sherpa.OfflineRecognizer.createAsync(
      sherpa.OfflineRecognizerConfig(
        model: sherpa.OfflineModelConfig(
          senseVoice: sherpa.OfflineSenseVoiceModelConfig(
            model: '$dirPath/model.int8.onnx',
            language: 'zh',
            useInverseTextNormalization: true,
          ),
          tokens: '$dirPath/tokens.txt',
          numThreads: 4,
          debug: false,
        ),
      ),
    );
    _recognizer = recognizer;
    return recognizer;
  }

  /// One-time 239 MB download with resume (.part + Range) and
  /// mirror fallback. Exact-size check before rename, so a
  /// truncated model never reaches sherpa (native abort).
  static Future<void> _downloadModel(
    String dirPath,
    void Function(String status) onStatus,
  ) async {
    for (final entry in _modelFiles.entries) {
      final dest = File('$dirPath/${entry.key}');
      if (await dest.exists() && await dest.length() == entry.value) {
        continue;
      }
      final part = File('${dest.path}.part');
      Object? lastErr;
      var done = false;
      for (final base in _modelBases) {
        try {
          await _downloadFile(
            '$base${entry.key}',
            part,
            entry.value,
            (got) {
              final pct = (got * 100 / entry.value).floor();
              final mb = (got / 1048576).toStringAsFixed(0);
              onStatus('首次使用需下载 SenseVoice 模型 $pct%（$mb/228 MB）…');
            },
          );
          done = true;
          break;
        } catch (e) {
          lastErr = e;
        }
      }
      if (!done) {
        throw StateError(
            'SenseVoice 模型下载失败（$lastErr），请检查网络后重试；已下载部分会断点续传');
      }
      if (await dest.exists()) await dest.delete();
      await part.rename(dest.path);
    }
  }

  static Future<void> _downloadFile(
    String url,
    File part,
    int total,
    void Function(int got) onProgress,
  ) async {
    var have = await part.exists() ? await part.length() : 0;
    if (have > total) {
      await part.delete();
      have = 0;
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..userAgent = 'MochiPlay';
    try {
      final req = await client.getUrl(Uri.parse(url));
      if (have > 0) req.headers.set('Range', 'bytes=$have-');
      final resp = await req.close();
      final append = have > 0 && resp.statusCode == 206;
      if (!append) have = 0;
      if (resp.statusCode != 200 && resp.statusCode != 206) {
        throw HttpException('HTTP ${resp.statusCode}');
      }
      final sink = part.openWrite(
          mode: append ? FileMode.append : FileMode.write);
      var got = have;
      var lastReport = 0;
      try {
        await for (final chunk in resp) {
          sink.add(chunk);
          got += chunk.length;
          if (got - lastReport > 1048576) {
            lastReport = got;
            onProgress(got);
          }
        }
      } finally {
        await sink.close();
      }
      onProgress(got);
      if (got != total) {
        throw HttpException('下载不完整 $got/$total');
      }
    } finally {
      client.close(force: true);
    }
  }

  /// Record until trailing silence (~1.1 s after speech),
  /// [finish], [cancel], or 15 s, then decode offline.
  static Future<String?> recognize({
    void Function(String partial)? onPartial,
    void Function(String status)? onStatus,
  }) async {
    final onStatusFn = onStatus ?? (_) {};
    _onStatus = onStatusFn;
    lastError = null;
    if (_pending != null) {
      lastError = '语音识别已打开';
      return null;
    }
    final completer = Completer<String?>();
    _pending = completer;
    _samples.clear();
    _heardSpeech = false;
    _silenceChunks = 0;
    _decoding = false;
    try {
      final granted =
          await _channel.invokeMethod<bool>('ensurePermission') ??
              false;
      if (!granted) {
        lastError = '语音搜索需要录音权限，请在系统设置里允许 MochiPlay 使用麦克风';
        _pending = null;
        return null;
      }
      await _ensureRecognizer(onStatusFn);
      if (_pending != completer) return await completer.future;
      onStatusFn('正在听…说出片名');
      _sub = _audio.receiveBroadcastStream().listen(
        (event) {
          if (_pending != completer || _decoding) return;
          final bytes = event as Uint8List;
          final view = ByteData.sublistView(bytes);
          var energy = 0.0;
          final n = bytes.length ~/ 2;
          for (var i = 0; i < n; i++) {
            final s = view.getInt16(i * 2, Endian.little) / 32768.0;
            _samples.add(s);
            energy += s * s;
          }
          final rms = n == 0 ? 0.0 : math.sqrt(energy / n);
          if (rms > 0.012) {
            _heardSpeech = true;
            _silenceChunks = 0;
          } else if (_heardSpeech) {
            // 100 ms chunks: 11 silent chunks ≈ 1.1 s endpoint.
            if (++_silenceChunks >= 11) _decodeAndComplete();
          }
        },
        onError: (Object e) {
          lastError = '录音失败：$e';
          _complete(null);
        },
      );
      await _stage('recording');
      await _channel.invokeMethod<void>('startRecording');
      _maxTimer = Timer(const Duration(seconds: 15), () {
        if (_heardSpeech) {
          _decodeAndComplete();
        } else {
          lastError = '没听清，请再说一次';
          _complete(null);
        }
      });
    } on PlatformException catch (e) {
      lastError = e.message ?? '语音识别失败';
      _cleanup();
      if (!completer.isCompleted) completer.complete(null);
    } catch (e) {
      lastError = '$e'.replaceFirst('Bad state: ', '');
      _cleanup();
      if (!completer.isCompleted) completer.complete(null);
    }
    final text = await completer.future;
    final cleaned = normalizeVoiceQuery(text ?? '');
    return cleaned.isEmpty ? null : cleaned;
  }

  static Future<void> _decodeAndComplete() async {
    if (_decoding || _pending == null) return;
    _decoding = true;
    _maxTimer?.cancel();
    _channel.invokeMethod<void>('stopRecording').catchError((_) {});
    _onStatus?.call('识别中…');
    try {
      final recognizer = _recognizer;
      if (recognizer == null || _samples.length < 1600) {
        lastError = '没听清，请再说一次';
        _complete(null);
        return;
      }
      await _stage('decode');
      final stream = recognizer.createStream();
      try {
        stream.acceptWaveform(
          samples: Float32List.fromList(_samples),
          sampleRate: 16000,
        );
        recognizer.decode(stream);
        final text = recognizer.getResult(stream).text.trim();
        if (text.isEmpty) lastError = '没听清，请再说一次';
        _complete(text.isEmpty ? null : text);
      } finally {
        stream.free();
      }
    } catch (e) {
      lastError = '识别失败：$e';
      _complete(null);
    }
  }

  /// User tapped “说完了”: decode whatever was heard.
  static void finish() {
    if (_heardSpeech || _samples.length >= 1600) {
      _decodeAndComplete();
    } else {
      lastError = '没听清，请再说一次';
      _complete(null);
    }
  }

  /// User cancelled: return null, no error message.
  static void cancel() => _complete(null);

  static void _complete(String? text) {
    final completer = _pending;
    if (completer == null) return;
    _cleanup();
    if (!completer.isCompleted) completer.complete(text);
  }

  static Future<void> _stage(String stage) async {
    try {
      await _channel.invokeMethod<void>('stage', stage);
    } catch (_) {}
  }

  static void _cleanup() {
    _stage('');
    _pending = null;
    _maxTimer?.cancel();
    _maxTimer = null;
    _sub?.cancel();
    _sub = null;
    _channel.invokeMethod<void>('stopRecording').catchError((_) {});
    _samples.clear();
    _decoding = false;
  }
}

/// SenseVoice appends punctuation and may emit spaces; a title
/// search wants neither. Also strip its language/emotion tags
/// if any leak into the text.
String normalizeVoiceQuery(String raw) {
  var q = raw.trim();
  q = q.replaceAll(RegExp(r'<\|[^|]*\|>'), '');
  q = q.replaceAll(RegExp(r'[\s。！？!?.,，、；;：:]+$'), '');
  q = q.replaceAll(RegExp(r'\s+'), '');
  return q.trim();
}
