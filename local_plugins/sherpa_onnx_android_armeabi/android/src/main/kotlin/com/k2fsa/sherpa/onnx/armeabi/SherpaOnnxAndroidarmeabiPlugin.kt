package com.k2fsa.sherpa.onnx.armeabi

import io.flutter.embedding.engine.plugins.FlutterPlugin

/** No-op: sherpa-onnx is used via Dart FFI; native libs ship in
 * the app jniLibs (downloaded at build time). */
class SherpaOnnxAndroidarmeabiPlugin : FlutterPlugin {
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {}
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {}
}
