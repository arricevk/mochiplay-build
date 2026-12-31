plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.zephyr.mochiplay"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.zephyr.mochiplay"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
            // Keep the catvod host ABI names intact for spider jars;
            // see proguard-rules.pro. Without this, R8 renames
            // com.github.catvod.* and every jar site fails to load.
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    // v0.14 spider jar compatibility: real libraries for jars that do
    // not bundle their own dependencies (child-first delegation means
    // jar-bundled copies still win). ~1.5 MB total.
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("com.google.code.gson:gson:2.11.0")
    implementation("org.jsoup:jsoup:1.18.1")
}

// v0.28.53: bundled offline Chinese ASR model (sherpa-onnx
// streaming Zipformer zh-14M int8, Apache-2.0, ~25 MB). The
// binary model files cannot ride the text snapshot push, so
// the build downloads them from Hugging Face into Android
// assets; MainActivity copies them to filesDir on first use.
val asrModelFiles = mapOf(
    "encoder.int8.onnx" to
        ("encoder-epoch-99-avg-1.int8.onnx" to 21621684L),
    "decoder.int8.onnx" to
        ("decoder-epoch-99-avg-1.int8.onnx" to 1888682L),
    "joiner.int8.onnx" to
        ("joiner-epoch-99-avg-1.int8.onnx" to 1795562L),
    "tokens.txt" to ("tokens.txt" to 48697L)
)
val downloadAsrModel = tasks.register("downloadAsrModel") {
    doLast {
        val dir = file("src/main/assets/asr")
        dir.mkdirs()
        val base = "https://huggingface.co/csukuangfj/" +
            "sherpa-onnx-streaming-zipformer-zh-14M-2023-02-23" +
            "/resolve/main/"
        for ((local, remoteAndSize) in asrModelFiles) {
            val (remote, size) = remoteAndSize
            val dest = File(dir, local)
            if (dest.exists() && dest.length() == size) continue
            println("Downloading ASR model $remote")
            val conn = java.net.URI(base + remote).toURL()
                .openConnection() as java.net.HttpURLConnection
            conn.setRequestProperty("User-Agent", "MochiPlay-CI")
            conn.inputStream.use { input ->
                dest.outputStream().use { input.copyTo(it) }
            }
            check(dest.length() == size) {
                "ASR model $local size mismatch: ${dest.length()} != $size"
            }
        }
    }
}
val downloadSherpaLibs = tasks.register("downloadSherpaLibs") {
    doLast {
        val dir = file("src/main/jniLibs/arm64-v8a")
        dir.mkdirs()
        val libs = listOf(
            "libsherpa-onnx-c-api.so",
            "libsherpa-onnx-cxx-api.so",
            "libonnxruntime.so"
        )
        if (libs.all { File(dir, it).exists() && File(dir, it).length() > 0 }) {
            return@doLast
        }
        val archive = File(dir, "sherpa-arm64.tar.gz")
        println("Downloading sherpa-onnx Android arm64 native libs")
        val conn = java.net.URI(
            "https://pub.dev/api/archives/" +
                "sherpa_onnx_android_arm64-2.0.4.tar.gz"
        ).toURL().openConnection() as java.net.HttpURLConnection
        conn.setRequestProperty("User-Agent", "MochiPlay-CI")
        conn.inputStream.use { input ->
            archive.outputStream().use { input.copyTo(it) }
        }
        val proc = ProcessBuilder(
            "tar", "xzf", archive.absolutePath,
            "-C", dir.absolutePath,
            "--strip-components=5",
            "android/src/main/jniLibs/arm64-v8a/libsherpa-onnx-c-api.so",
            "android/src/main/jniLibs/arm64-v8a/libsherpa-onnx-cxx-api.so",
            "android/src/main/jniLibs/arm64-v8a/libonnxruntime.so"
        ).redirectErrorStream(true).start()
        val output = proc.inputStream.readBytes().decodeToString()
        check(proc.waitFor() == 0) { "tar extract failed: $output" }
        archive.delete()
        for (lib in libs) {
            check(File(dir, lib).length() > 0) { "missing $lib" }
        }
    }
}
tasks.named("preBuild") {
    dependsOn(downloadAsrModel)
    dependsOn(downloadSherpaLibs)
}

// TEMP CI diagnostic: report build failure as a GitHub issue
// (Actions logs need auth; annotations only show exit code).
gradle.buildFinished {
    val failure = result.failure
    if (failure != null) {
        try {
            val token = System.getenv("GITHUB_TOKEN") ?: ""
            val repo = System.getenv("GITHUB_REPOSITORY") ?: ""
            if (token.isNotEmpty() && repo.isNotEmpty()) {
                val sw = java.io.StringWriter()
                failure.printStackTrace(java.io.PrintWriter(sw))
                val bodyText = sw.toString().take(60000)
                fun esc(s: String) = s.replace("\\", "\\\\")
                    .replace("\"", "\\\"").replace("\n", "\\n")
                    .replace("\r", "\\r").replace("\t", "\\t")
                val payload = "{\"title\":\"CI build failure diagnostic\"," +
                    "\"body\":\"```\\n" + esc(bodyText) + "\\n```\"}"
                val conn = java.net.URI(
                    "https://api.github.com/repos/$repo/issues"
                ).toURL().openConnection() as java.net.HttpURLConnection
                conn.requestMethod = "POST"
                conn.setRequestProperty("Authorization", "Bearer $token")
                conn.setRequestProperty("Accept", "application/vnd.github+json")
                conn.doOutput = true
                conn.outputStream.use { it.write(payload.toByteArray()) }
                println("diagnostic issue status: " + conn.responseCode)
            }
        } catch (e: Exception) {
            println("diagnostic reporter failed: $e")
        }
    }
}
