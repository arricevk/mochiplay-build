plugins {
    id("com.android.library")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.k2fsa.sherpa.onnx.x86_64"
    compileSdk = 36

    defaultConfig {
        minSdk = 21
    }
}
