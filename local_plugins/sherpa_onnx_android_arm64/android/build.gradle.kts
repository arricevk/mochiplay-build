plugins {
    id("com.android.library")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.k2fsa.sherpa.onnx.arm64"
    compileSdk = 36

    defaultConfig {
        minSdk = 21
    }
}
