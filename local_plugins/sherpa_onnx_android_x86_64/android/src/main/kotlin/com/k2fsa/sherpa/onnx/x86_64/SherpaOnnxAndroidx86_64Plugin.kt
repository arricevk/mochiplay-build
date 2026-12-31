package com.k2fsa.sherpa.onnx.x86_64

import io.flutter.embedding.engine.plugins.FlutterPlugin

/** No-op: sherpa-onnx is used via Dart FFI; native libs ship in
 * the app jniLibs (downloaded at build time). */
class SherpaOnnxAndroidx86_64Plugin : FlutterPlugin {
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {}
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {}
}
