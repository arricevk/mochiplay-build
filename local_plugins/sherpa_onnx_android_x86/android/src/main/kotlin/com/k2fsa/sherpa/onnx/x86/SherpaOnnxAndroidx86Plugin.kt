package com.k2fsa.sherpa.onnx.x86

import io.flutter.embedding.engine.plugins.FlutterPlugin

/** No-op: sherpa-onnx is used via Dart FFI; native libs ship in
 * the app jniLibs (downloaded at build time). */
class SherpaOnnxAndroidx86Plugin : FlutterPlugin {
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {}
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {}
}
