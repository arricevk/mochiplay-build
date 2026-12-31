package com.zephyr.mochiplay

import android.Manifest
import android.app.Activity
import android.app.ActivityManager
import android.app.AlertDialog
import android.content.ComponentName
import android.app.ActivityManager.RunningAppProcessInfo
import android.app.ApplicationExitInfo
import android.app.PictureInPictureParams
import android.content.ComponentCallbacks2
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.speech.RecognitionListener
import android.speech.RecognitionService
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.os.Bundle
import android.util.Rational
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.PrintWriter
import java.io.StringWriter
import java.util.Date
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private var pendingFileResult: MethodChannel.Result? = null
    private var pendingCloudLoginResult: MethodChannel.Result? = null
    private var pendingSniffResult: MethodChannel.Result? = null

    // v0.18 SAF config/log file export+import + perf bridge.
    private var pendingSafCreateResult: MethodChannel.Result? = null
    private var pendingSafCreateText: String? = null
    private var pendingSafOpenResult: MethodChannel.Result? = null
    private var pendingVoiceResult: MethodChannel.Result? = null
    private var voiceRecognizer: SpeechRecognizer? = null
    private var voiceDialog: AlertDialog? = null
    private var voiceCandidates: List<ComponentName> = emptyList()
    private var voiceCandidateIndex: Int = 0
    private var voiceAllPackages: List<String> = emptyList()
    private var voiceTimeout: Runnable? = null
    private var perfChannel: MethodChannel? = null

    /** SAF / file-picker IO off the main thread (v0.24): reading a
     * picked file with readBytes() on the UI thread froze / OOMed
     * low-end phones. Replies are posted back to main. */
    private val ioExecutor = Executors.newCachedThreadPool { runnable ->
        Thread(runnable, "mochiplay-io").apply { isDaemon = true }
    }
    private val mainHandler = Handler(Looper.getMainLooper())

    private fun replySuccess(result: MethodChannel.Result, value: Any?) {
        mainHandler.post {
            try {
                result.success(value)
            } catch (_: Throwable) {
            }
        }
    }

    private fun replyError(
        result: MethodChannel.Result,
        code: String,
        message: String?
    ) {
        mainHandler.post {
            try {
                result.error(code, message, null)
            } catch (_: Throwable) {
            }
        }
    }

    /**
     * startActivityForResult unified guard (v0.24): a missing /
     * disabled handler activity (some OEM SAF pickers) threw
     * ActivityNotFoundException straight through the channel
     * handler and crashed the app, leaving the pending Dart
     * future hanging forever.
     */
    private fun launchForResult(
        intent: Intent,
        requestCode: Int,
        result: MethodChannel.Result,
        clearPending: () -> Unit
    ) {
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, requestCode)
        } catch (e: Exception) {
            clearPending()
            result.error(
                "launch_failed",
                "无法打开系统页面：${e.message ?: e.javaClass.simpleName}",
                null
            )
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        installNativeCrashLog()
        logPreviousExitReason()
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "mochiplay/pip")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "enterPip" -> result.success(enterPip())
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "mochiplay/app_info")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getVersion" -> try {
                        val info = packageManager.getPackageInfo(packageName, 0)
                        result.success(
                            mapOf(
                                "versionName" to (info.versionName ?: ""),
                                "versionCode" to
                                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P)
                                        info.longVersionCode.toInt()
                                    else @Suppress("DEPRECATION") info.versionCode,
                                // For the error-log export header
                                // (v0.24): which phone / Android.
                                "manufacturer" to (Build.MANUFACTURER ?: ""),
                                "model" to (Build.MODEL ?: ""),
                                "sdkInt" to Build.VERSION.SDK_INT,
                                "androidRelease" to
                                    (Build.VERSION.RELEASE ?: "")
                            )
                        )
                    } catch (e: Exception) {
                        result.error("version_failed", e.message, null)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "mochiplay/file_picker"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "pickFile" -> pickFile(result)
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "mochiplay/cloud_login"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "openLoginPage" -> openCloudLogin(call.arguments, result)
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "mochiplay/sniff"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "openSniffPage" -> openSniffPage(call.arguments, result)
                else -> result.notImplemented()
            }
        }
        // v0.16: network type for clarity (mobile-data saver cap).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "mochiplay/network")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getNetworkType" -> result.success(networkType())
                    else -> result.notImplemented()
                }
            }
        // v0.14: Keystore credential encryption + spider jar engine
        // (jar loading only after explicit user opt-in in settings).
        SecureStore.register(flutterEngine.dartExecutor.binaryMessenger, this)
        SpiderJarEngine.register(flutterEngine.dartExecutor.binaryMessenger, this)
        // v0.15: drpy JS rule engine (hidden WebView; rule execution
        // only after explicit user opt-in + per-rule approval).
        DrpyJsEngine.register(flutterEngine.dartExecutor.binaryMessenger, this)
        // v0.15: offline download foreground service + helpers.
        DownloadService.register(flutterEngine.dartExecutor.binaryMessenger, this)
        // v0.18: low-end perf profile — ActivityManager memory
        // snapshot for SmoothMode.auto; onTrimMemory is pushed
        // back to Dart on the same channel (see onTrimMemory).
        perfChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "mochiplay/perf"
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "getMemoryInfo" -> result.success(memoryInfo())
                    else -> result.notImplemented()
                }
            }
        }
        // v0.28.49: voice search via the system recognizer UI
        // (RecognizerIntent; no RECORD_AUDIO permission).
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "mochiplay/voice_search"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "recognize" -> recognizeSpeech(result)
                else -> result.notImplemented()
            }
        }
        // v0.18: SAF file export/import/share (config JSON, error
        // log) so large payloads never ride the clipboard.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "mochiplay/saf_file"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "createDocument" -> createDocument(call.arguments, result)
                "openDocument" -> openDocument(call.arguments, result)
                "shareText" -> shareText(call.arguments, result)
                else -> result.notImplemented()
            }
        }
    }

    /** ActivityManager snapshot for the Dart perf profile. */
    private fun memoryInfo(): Map<String, Any> {
        val am = getSystemService(ActivityManager::class.java)
        val info = ActivityManager.MemoryInfo()
        am?.getMemoryInfo(info)
        return mapOf(
            "isLowRamDevice" to (am?.isLowRamDevice ?: false),
            "totalMemBytes" to info.totalMem,
            "availMemBytes" to info.availMem,
            "memoryClassMb" to (am?.memoryClass ?: 0),
            "largeMemoryClassMb" to (am?.largeMemoryClass ?: 0),
            "lowMemory" to info.lowMemory
        )
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        // Dart evicts image + proxy caches per level severity.
        perfChannel?.invokeMethod("onTrimMemory", mapOf("level" to level))
    }

    @Deprecated("Deprecated in Java")
    override fun onLowMemory() {
        @Suppress("DEPRECATION")
        super.onLowMemory()
        perfChannel?.invokeMethod(
            "onTrimMemory",
            mapOf("level" to ComponentCallbacks2.TRIM_MEMORY_COMPLETE)
        )
    }

    /** ACTION_CREATE_DOCUMENT: user picks where the file lands;
     * [text] is written on result. Replies true=saved,
     * false=cancelled. */
    private fun createDocument(arguments: Any?, result: MethodChannel.Result) {
        if (pendingSafCreateResult != null) {
            result.error("busy", "文件保存对话框已打开", null)
            return
        }
        val args = arguments as? Map<*, *> ?: emptyMap<Any, Any>()
        val text = args["text"] as? String
        if (text == null) {
            result.error("bad_args", "缺少要保存的内容", null)
            return
        }
        pendingSafCreateResult = result
        pendingSafCreateText = text
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = args["mimeType"] as? String ?: "application/json"
            putExtra(
                Intent.EXTRA_TITLE,
                args["fileName"] as? String ?: "mochiplay_config.json"
            )
        }
        launchForResult(intent, REQUEST_SAF_CREATE, result) {
            pendingSafCreateResult = null
            pendingSafCreateText = null
        }
    }

    /** ACTION_OPEN_DOCUMENT: replies {name, text} (UTF-8, capped)
     * or null when cancelled. */
    private fun openDocument(arguments: Any?, result: MethodChannel.Result) {
        if (pendingSafOpenResult != null) {
            result.error("busy", "文件选择器已打开", null)
            return
        }
        val args = arguments as? Map<*, *> ?: emptyMap<Any, Any>()
        val mimeTypes = (args["mimeTypes"] as? List<*>)
            ?.mapNotNull { it as? String }?.toTypedArray()
        pendingSafOpenResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            if (!mimeTypes.isNullOrEmpty()) {
                putExtra(Intent.EXTRA_MIME_TYPES, mimeTypes)
            }
        }
        launchForResult(intent, REQUEST_SAF_OPEN, result) {
            pendingSafOpenResult = null
        }
    }

    /** ACTION_SEND chooser for text payloads (error log). */
    private fun shareText(arguments: Any?, result: MethodChannel.Result) {
        val args = arguments as? Map<*, *> ?: emptyMap<Any, Any>()
        val text = args["text"] as? String
        if (text.isNullOrEmpty()) {
            result.error("bad_args", "缺少要分享的内容", null)
            return
        }
        val title = args["title"] as? String ?: "MochiPlay"
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_SUBJECT, title)
            putExtra(Intent.EXTRA_TEXT, text)
        }
        try {
            startActivity(Intent.createChooser(intent, title))
            result.success(true)
        } catch (e: Exception) {
            result.error("share_failed", e.message, null)
        }
    }

    /** Opens SniffActivity (WebView media sniffer for a user page). */
    private fun openSniffPage(arguments: Any?, result: MethodChannel.Result) {
        if (pendingSniffResult != null) {
            result.error("busy", "网页嗅探已打开", null)
            return
        }
        val args = arguments as? Map<*, *> ?: emptyMap<Any, Any>()
        val url = args["url"] as? String
        if (url.isNullOrEmpty()) {
            result.error("bad_args", "缺少网页地址", null)
            return
        }
        pendingSniffResult = result
        val intent = Intent(this, SniffActivity::class.java).apply {
            putExtra(SniffActivity.EXTRA_URL, url)
            putExtra(SniffActivity.EXTRA_USER_AGENT, args["userAgent"] as? String ?: "")
        }
        launchForResult(intent, REQUEST_SNIFF, result) {
            pendingSniffResult = null
        }
    }

    /** Opens CloudLoginActivity (official drive login page WebView). */
    private fun openCloudLogin(arguments: Any?, result: MethodChannel.Result) {
        if (pendingCloudLoginResult != null) {
            result.error("busy", "官方登录页已打开", null)
            return
        }
        val args = arguments as? Map<*, *> ?: emptyMap<Any, Any>()
        val url = args["url"] as? String
        if (url.isNullOrEmpty()) {
            result.error("bad_args", "缺少登录地址", null)
            return
        }
        fun stringList(key: String): ArrayList<String> =
            ArrayList((args[key] as? List<*>)?.mapNotNull { it as? String } ?: emptyList())
        pendingCloudLoginResult = result
        val intent = Intent(this, CloudLoginActivity::class.java).apply {
            putExtra(CloudLoginActivity.EXTRA_URL, url)
            putExtra(CloudLoginActivity.EXTRA_TITLE, args["title"] as? String ?: "登录")
            putStringArrayListExtra(
                CloudLoginActivity.EXTRA_COOKIE_URLS, stringList("cookieUrls")
            )
            putStringArrayListExtra(
                CloudLoginActivity.EXTRA_MARKERS, stringList("markers")
            )
            putExtra(CloudLoginActivity.EXTRA_JS_EXTRACT, args["jsExtract"] as? String ?: "")
        }
        launchForResult(intent, REQUEST_CLOUD_LOGIN, result) {
            pendingCloudLoginResult = null
        }
    }

    /**
     * Voice search (v0.28.52): enumerate on-device
     * RecognitionService providers and drive a domestic one
     * (Honor/Huawei/iFlytek/Baidu/...) directly via
     * SpeechRecognizer. The previous ACTION_RECOGNIZE_SPEECH
     * intent silently picked Google, which needs a VPN in
     * mainland China ("未连接到网络"). Google packages are
     * excluded; a network/client error on one provider falls
     * through to the next. When only Google exists we say so
     * and list what was found instead of opening Google.
     */
    private fun recognizeSpeech(result: MethodChannel.Result) {
        if (pendingVoiceResult != null) {
            result.error("busy", "语音识别已打开", null)
            return
        }
        pendingVoiceResult = result
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(
                arrayOf(Manifest.permission.RECORD_AUDIO),
                REQUEST_RECORD_AUDIO
            )
            return
        }
        startVoiceRecognition()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQUEST_RECORD_AUDIO) return
        val result = pendingVoiceResult ?: return
        if (grantResults.firstOrNull() ==
            PackageManager.PERMISSION_GRANTED
        ) {
            startVoiceRecognition()
        } else {
            pendingVoiceResult = null
            result.error(
                "permission_denied",
                "语音搜索需要录音权限，请在系统设置里允许 MochiPlay 使用麦克风",
                null
            )
        }
    }

    private fun voicePriority(packageName: String): Int {
        val domestic = listOf(
            "com.hihonor", "com.huawei", "com.iflytek",
            "com.baidu", "com.sogou", "com.tencent",
            "com.xiaomi", "com.miui", "com.oppo",
            "com.coloros", "com.vivo", "com.bbk",
            "com.samsung", "com.meizu", "com.oneplus",
            "com.realme", "com.nubia", "com.zte"
        )
        val idx = domestic.indexOfFirst { packageName.startsWith(it) }
        return if (idx >= 0) idx else domestic.size
    }

    private fun startVoiceRecognition() {
        val result = pendingVoiceResult ?: return
        val services = try {
            @Suppress("DEPRECATION")
            packageManager.queryIntentServices(
                Intent(RecognitionService.SERVICE_INTERFACE), 0
            )
        } catch (_: Exception) {
            emptyList()
        }
        val activities = try {
            @Suppress("DEPRECATION")
            packageManager.queryIntentActivities(
                Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH), 0
            )
        } catch (_: Exception) {
            emptyList()
        }
        voiceAllPackages = (
            services.map { it.serviceInfo.packageName } +
                activities.map { it.activityInfo.packageName }
            ).distinct().sorted()
        voiceCandidates = services
            .map {
                ComponentName(
                    it.serviceInfo.packageName, it.serviceInfo.name
                )
            }
            .filter { !it.packageName.startsWith("com.google") }
            .distinct()
            .sortedWith(
                compareBy(
                    { voicePriority(it.packageName) },
                    { it.packageName }
                )
            )
        if (voiceCandidates.isEmpty()) {
            pendingVoiceResult = null
            val found = if (voiceAllPackages.isEmpty()) {
                "未枚举到任何语音服务"
            } else {
                "本机语音服务：${voiceAllPackages.joinToString("、")}"
            }
            result.error(
                "no_domestic_recognizer",
                "本机只有 Google 语音（需开梯子），或荣耀语音未开放给第三方。" +
                    "可装讯飞输入法等国内语音后再试。$found",
                null
            )
            return
        }
        voiceCandidateIndex = 0
        tryVoiceCandidate()
    }

    private fun tryVoiceCandidate() {
        val result = pendingVoiceResult ?: return
        if (voiceCandidateIndex >= voiceCandidates.size) {
            finishVoiceError(
                "国内语音服务都连不上（已试 " +
                    voiceCandidates.joinToString("、") { it.packageName } +
                    "）。本机语音服务：" +
                    voiceAllPackages.joinToString("、")
            )
            return
        }
        val component = voiceCandidates[voiceCandidateIndex]
        val recognizer = try {
            SpeechRecognizer.createSpeechRecognizer(this, component)
        } catch (e: Exception) {
            voiceCandidateIndex++
            tryVoiceCandidate()
            return
        }
        voiceRecognizer = recognizer
        showVoiceDialog(component.packageName, "正在听…说出片名")
        val timeout = Runnable {
            // A hung provider must not trap the user: move on.
            voiceCandidateIndex++
            destroyVoiceRecognizer()
            tryVoiceCandidate()
        }
        voiceTimeout = timeout
        mainHandler.postDelayed(timeout, 15000)
        recognizer.setRecognitionListener(object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) {}
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onBufferReceived(buffer: ByteArray?) {}
            override fun onEndOfSpeech() {
                voiceDialog?.setMessage("识别中…")
            }
            override fun onError(error: Int) {
                val retryable = error ==
                    SpeechRecognizer.ERROR_NETWORK ||
                    error == SpeechRecognizer.ERROR_NETWORK_TIMEOUT ||
                    error == SpeechRecognizer.ERROR_CLIENT ||
                    error == SpeechRecognizer.ERROR_SERVER ||
                    error == SpeechRecognizer.ERROR_RECOGNIZER_BUSY ||
                    error == SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS
                destroyVoiceRecognizer()
                if (retryable &&
                    voiceCandidateIndex + 1 < voiceCandidates.size
                ) {
                    voiceCandidateIndex++
                    tryVoiceCandidate()
                } else if (retryable) {
                    finishVoiceError(
                        "国内语音服务连不上（${component.packageName} " +
                            "错误码 $error）。本机语音服务：" +
                            voiceAllPackages.joinToString("、")
                    )
                } else {
                    // No match / speech timeout: nothing heard.
                    finishVoice(null)
                }
            }
            override fun onResults(results: Bundle?) {
                val text = results
                    ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                    ?.firstOrNull()
                destroyVoiceRecognizer()
                finishVoice(text)
            }
            override fun onPartialResults(partialResults: Bundle?) {
                val text = partialResults
                    ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                    ?.firstOrNull()
                if (!text.isNullOrBlank()) {
                    voiceDialog?.setMessage("正在听…$text")
                }
            }
            override fun onEvent(eventType: Int, params: Bundle?) {}
        })
        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(
                RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                RecognizerIntent.LANGUAGE_MODEL_FREE_FORM
            )
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, "zh-CN")
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
        }
        try {
            recognizer.startListening(intent)
        } catch (e: Exception) {
            destroyVoiceRecognizer()
            voiceCandidateIndex++
            tryVoiceCandidate()
        }
    }

    private fun showVoiceDialog(packageName: String, message: String) {
        voiceDialog?.dismiss()
        voiceDialog = AlertDialog.Builder(this)
            .setTitle("语音搜索（$packageName）")
            .setMessage(message)
            .setNegativeButton("取消") { _, _ ->
                destroyVoiceRecognizer()
                finishVoice(null)
            }
            .setOnCancelListener {
                destroyVoiceRecognizer()
                finishVoice(null)
            }
            .show()
    }

    private fun destroyVoiceRecognizer() {
        voiceTimeout?.let { mainHandler.removeCallbacks(it) }
        voiceTimeout = null
        try {
            voiceRecognizer?.cancel()
            voiceRecognizer?.destroy()
        } catch (_: Exception) {
        }
        voiceRecognizer = null
    }

    private fun finishVoice(text: String?) {
        val result = pendingVoiceResult ?: return
        pendingVoiceResult = null
        voiceDialog?.dismiss()
        voiceDialog = null
        result.success(text)
    }

    private fun finishVoiceError(message: String) {
        val result = pendingVoiceResult ?: return
        pendingVoiceResult = null
        voiceDialog?.dismiss()
        voiceDialog = null
        result.error("voice_failed", message, null)
    }

    private fun pickFile(result: MethodChannel.Result) {
        if (pendingFileResult != null) {
            result.error("busy", "文件选择器已打开", null)
            return
        }
        pendingFileResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
        }
        launchForResult(intent, REQUEST_PICK_FILE, result) {
            pendingFileResult = null
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_SNIFF) {
            val result = pendingSniffResult ?: return
            pendingSniffResult = null
            if (resultCode != Activity.RESULT_OK || data == null) {
                result.success(null) // user cancelled
            } else {
                result.success(
                    mapOf(
                        "hitsJson" to (data.getStringExtra(
                            SniffActivity.EXTRA_RESULT_HITS_JSON
                        ) ?: "[]"),
                        "pageUrl" to (data.getStringExtra(
                            SniffActivity.EXTRA_RESULT_PAGE_URL
                        ) ?: ""),
                        "title" to (data.getStringExtra(
                            SniffActivity.EXTRA_RESULT_TITLE
                        ) ?: ""),
                        "userAgent" to (data.getStringExtra(
                            SniffActivity.EXTRA_RESULT_USER_AGENT
                        ) ?: "")
                    )
                )
            }
            return
        }
        if (requestCode == REQUEST_CLOUD_LOGIN) {
            val result = pendingCloudLoginResult ?: return
            pendingCloudLoginResult = null
            if (resultCode != Activity.RESULT_OK || data == null) {
                result.success(null) // user cancelled
            } else {
                result.success(
                    mapOf(
                        "cookie" to (data.getStringExtra(
                            CloudLoginActivity.EXTRA_RESULT_COOKIE
                        ) ?: ""),
                        "jsValue" to (data.getStringExtra(
                            CloudLoginActivity.EXTRA_RESULT_JS
                        ) ?: "")
                    )
                )
            }
            return
        }
        if (requestCode == REQUEST_SAF_CREATE) {
            val result = pendingSafCreateResult ?: return
            val text = pendingSafCreateText ?: ""
            pendingSafCreateResult = null
            pendingSafCreateText = null
            val uri: Uri? = data?.data
            if (resultCode != Activity.RESULT_OK || uri == null) {
                result.success(false) // user cancelled
                return
            }
            ioExecutor.execute {
                try {
                    val stream = contentResolver.openOutputStream(uri, "wt")
                        ?: throw IllegalStateException("无法打开所选文件写入")
                    stream.use { it.write(text.toByteArray(Charsets.UTF_8)) }
                    replySuccess(result, true)
                } catch (e: Exception) {
                    replyError(result, "write_failed", e.message)
                }
            }
            return
        }
        if (requestCode == REQUEST_SAF_OPEN) {
            val result = pendingSafOpenResult ?: return
            pendingSafOpenResult = null
            val uri: Uri? = data?.data
            if (resultCode != Activity.RESULT_OK || uri == null) {
                result.success(null) // user cancelled
                return
            }
            ioExecutor.execute {
            try {
                var name = "导入文件"
                contentResolver.query(uri, null, null, null, null)?.use { cursor ->
                    val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0 && cursor.moveToFirst()) {
                        name = cursor.getString(idx) ?: name
                    }
                }
                // Cap the read: a config/log is text, and an
                // unbounded readBytes() on a huge pick would OOM
                // exactly the low-end devices this serves.
                val bytes = contentResolver.openInputStream(uri)?.use { input ->
                    val buffer = ByteArray(64 * 1024)
                    val out = java.io.ByteArrayOutputStream()
                    while (true) {
                        val n = input.read(buffer)
                        if (n < 0) break
                        out.write(buffer, 0, n)
                        if (out.size() > MAX_SAF_TEXT_BYTES) {
                            throw IllegalStateException(
                                "文件过大（超过 ${MAX_SAF_TEXT_BYTES / 1024 / 1024} MB），" +
                                    "不是有效的配置文件"
                            )
                        }
                    }
                    out.toByteArray()
                } ?: throw IllegalStateException("无法读取所选文件")
                replySuccess(
                    result,
                    mapOf(
                        "name" to name,
                        "text" to String(bytes, Charsets.UTF_8)
                    )
                )
            } catch (e: Exception) {
                replyError(result, "read_failed", e.message)
            }
            }
            return
        }
        if (requestCode == REQUEST_VOICE_SEARCH) {
            val result = pendingVoiceResult ?: return
            pendingVoiceResult = null
            val text = if (resultCode == Activity.RESULT_OK && data != null) {
                data.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)
                    ?.firstOrNull()
            } else {
                null // cancelled / nothing heard
            }
            result.success(text)
            return
        }
        if (requestCode != REQUEST_PICK_FILE) return
        val result = pendingFileResult ?: return
        pendingFileResult = null
        val uri: Uri? = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return
        }
        // Streamed, capped, off the main thread (v0.24): the old
        // main-thread readBytes() had no size limit — picking a
        // huge file froze then OOM-crashed the app.
        ioExecutor.execute {
            try {
                var name = "导入文件"
                contentResolver.query(uri, null, null, null, null)
                    ?.use { cursor ->
                        val idx =
                            cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        if (idx >= 0 && cursor.moveToFirst()) {
                            name = cursor.getString(idx) ?: name
                        }
                    }
                val bytes = contentResolver.openInputStream(uri)
                    ?.use { input ->
                        val buffer = ByteArray(64 * 1024)
                        val out = java.io.ByteArrayOutputStream()
                        while (true) {
                            val n = input.read(buffer)
                            if (n < 0) break
                            out.write(buffer, 0, n)
                            if (out.size() > MAX_PICK_BYTES) {
                                throw IllegalStateException(
                                    "文件过大（超过 " +
                                        "${MAX_PICK_BYTES / 1024 / 1024} MB），" +
                                        "无法导入"
                                )
                            }
                        }
                        out.toByteArray()
                    }
                if (bytes == null) {
                    replyError(result, "read_failed", "无法读取所选文件")
                } else {
                    replySuccess(result, mapOf("name" to name, "bytes" to bytes))
                }
            } catch (e: Exception) {
                replyError(result, "read_failed", e.message)
            }
        }
    }

    override fun onDestroy() {
        // Pending channel results must not hang forever when the
        // activity is destroyed/recreated mid-picker (v0.24).
        val pendings = listOfNotNull(
            pendingFileResult,
            pendingCloudLoginResult,
            pendingSniffResult,
            pendingSafCreateResult,
            pendingSafOpenResult,
            pendingVoiceResult
        )
        pendingFileResult = null
        pendingCloudLoginResult = null
        pendingSniffResult = null
        pendingSafCreateResult = null
        pendingSafCreateText = null
        pendingSafOpenResult = null
        pendingVoiceResult = null
        destroyVoiceRecognizer()
        voiceDialog?.dismiss()
        voiceDialog = null
        for (pending in pendings) {
            try {
                pending.error("destroyed", "页面已关闭，操作已取消", null)
            } catch (_: Throwable) {
            }
        }
        super.onDestroy()
    }

    private fun enterPip(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        if (!packageManager.hasSystemFeature(
                PackageManager.FEATURE_PICTURE_IN_PICTURE
            )
        ) {
            return false
        }
        return try {
            val params = PictureInPictureParams.Builder()
                .setAspectRatio(Rational(16, 9))
                .build()
            enterPictureInPictureMode(params)
        } catch (e: Exception) {
            // Some OEMs throw IllegalStateException here (activity
            // not resumed / PiP disabled per-app): degrade to
            // "no PiP", never crash playback.
            NativeErrorLog.append(cacheDir, "EnterPip", "进入画中画失败：$e")
            false
        }
    }

    companion object {
        private const val REQUEST_PICK_FILE = 4711
        private const val REQUEST_CLOUD_LOGIN = 4712
        private const val REQUEST_SNIFF = 4713
        private const val REQUEST_SAF_CREATE = 4714
        private const val REQUEST_SAF_OPEN = 4715
        private const val REQUEST_VOICE_SEARCH = 4716
        private const val REQUEST_RECORD_AUDIO = 4717

        /** 32 MiB text cap for SAF import (config JSON / log). */
        private const val MAX_SAF_TEXT_BYTES = 32 * 1024 * 1024

        /** 32 MiB cap for the generic file picker (jar/config). */
        private const val MAX_PICK_BYTES = 32 * 1024 * 1024
    }

    /** wifi / cellular / ethernet / vpn / none / unknown. A VPN
     * over Wi-Fi/cellular reports the underlying transport first
     * when visible; pure VPN (underlying hidden) reports vpn. */
    private fun networkType(): String {
        return try {
            val cm = getSystemService(ConnectivityManager::class.java)
                ?: return "unknown"
            val network = cm.activeNetwork ?: return "none"
            val caps = cm.getNetworkCapabilities(network) ?: return "unknown"
            when {
                caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) -> "vpn"
                else -> "unknown"
            }
        } catch (e: Exception) {
            "unknown"
        }
    }

    /**
     * Native uncaught-exception log (v0.22): Dart handlers cannot
     * see jar-thread / WebView / mpv native crashes, so those
     * flash-crashes left no trace in 设置 → 错误日志. Append a
     * bounded entry to the same file ErrorLog reads
     * (codeCacheDir/mochiplay_errors.log == Dart systemTemp;
     * v0.28.17: was cacheDir, which Dart never reads), then delegate to the previous handler so the
     * crash behaviour itself is unchanged.
     */
    private fun installNativeCrashLog() {
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        if (previous is NativeCrashLogHandler) return
        Thread.setDefaultUncaughtExceptionHandler(
            NativeCrashLogHandler(codeCacheDir, previous)
        )
    }

    /**
     * Previous-process exit reason (v0.24): a true native crash /
     * LMK kill / ANR leaves no Dart or Java trace, so on the next
     * launch read ApplicationExitInfo (API 30+) and append the
     * most recent abnormal exit to the error log. Benign exits
     * (user swiped away / exited self) are skipped; a
     * SharedPreferences marker prevents re-logging the same exit
     * on every launch.
     */
    private fun logPreviousExitReason() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        ioExecutor.execute {
            try {
                val am = getSystemService(ActivityManager::class.java)
                    ?: return@execute
                val exit = am.getHistoricalProcessExitReasons(
                    packageName, 0, 1
                ).firstOrNull() ?: return@execute
                val key = "${exit.timestamp}|${exit.pid}|${exit.reason}|" +
                    "${exit.status}"
                val prefs = getSharedPreferences(
                    "mochiplay_diag", MODE_PRIVATE
                )
                if (prefs.getString("lastExitKey", null) == key) {
                    return@execute
                }
                prefs.edit().putString("lastExitKey", key).apply()
                val benign = exit.reason ==
                    ApplicationExitInfo.REASON_USER_REQUESTED ||
                    exit.reason == ApplicationExitInfo.REASON_EXIT_SELF ||
                    exit.reason == ApplicationExitInfo.REASON_USER_STOPPED ||
                    exit.reason ==
                        ApplicationExitInfo.REASON_PACKAGE_UPDATED ||
                    exit.reason ==
                        ApplicationExitInfo.REASON_PACKAGE_STATE_CHANGE ||
                    exit.reason == ApplicationExitInfo.REASON_FREEZER ||
                    exit.reason == ApplicationExitInfo.REASON_UNKNOWN
                if (benign) return@execute
                val reasonName = when (exit.reason) {
                    ApplicationExitInfo.REASON_CRASH -> "CRASH（Java 崩溃）"
                    ApplicationExitInfo.REASON_CRASH_NATIVE ->
                        "CRASH_NATIVE（原生崩溃）"
                    ApplicationExitInfo.REASON_ANR -> "ANR（无响应）"
                    ApplicationExitInfo.REASON_LOW_MEMORY ->
                        "LOW_MEMORY（系统低内存杀进程）"
                    ApplicationExitInfo.REASON_SIGNALED -> "SIGNALED（被信号杀死）"
                    ApplicationExitInfo.REASON_INITIALIZATION_FAILURE ->
                        "INITIALIZATION_FAILURE（初始化失败）"
                    ApplicationExitInfo.REASON_PERMISSION_CHANGE ->
                        "PERMISSION_CHANGE（权限变更）"
                    ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE ->
                        "EXCESSIVE_RESOURCE_USAGE（资源超限）"
                    ApplicationExitInfo.REASON_DEPENDENCY_DIED ->
                        "DEPENDENCY_DIED（依赖进程死亡）"
                    ApplicationExitInfo.REASON_OTHER -> "OTHER（其它）"
                    else -> "reason=${exit.reason}"
                }
                val importance = when (exit.importance) {
                    RunningAppProcessInfo.IMPORTANCE_FOREGROUND -> "前台"
                    RunningAppProcessInfo.IMPORTANCE_VISIBLE -> "可见"
                    RunningAppProcessInfo.IMPORTANCE_SERVICE -> "服务"
                    RunningAppProcessInfo.IMPORTANCE_CACHED -> "缓存"
                    else -> "${exit.importance}"
                }
                NativeErrorLog.append(
                    codeCacheDir,
                    "PreviousExit",
                    "上次进程退出：$reasonName 时间=${Date(exit.timestamp)} " +
                        "进程=${exit.processName} pid=${exit.pid} " +
                        "status=${exit.status} 重要性=$importance " +
                        "描述=${exit.description ?: "（无）"}"
                )
            } catch (_: Throwable) {
                // Diagnostics must never break startup.
            }
        }
    }

    private class NativeCrashLogHandler(
        private val cacheDir: File,
        private val previous: Thread.UncaughtExceptionHandler?
    ) : Thread.UncaughtExceptionHandler {
        override fun uncaughtException(thread: Thread, error: Throwable) {
            try {
                val sw = StringWriter()
                error.printStackTrace(PrintWriter(sw))
                NativeErrorLog.append(
                    cacheDir,
                    "NativeCrash thread=${thread.name}",
                    "$error\n$sw"
                )
            } catch (_: Throwable) {
                // Logging must never mask the original crash.
            }
            previous?.uncaughtException(thread, error)
        }
    }
}

/**
 * Shared native-side append to the Dart error log file
 * (codeCacheDir/mochiplay_errors.log == Dart systemTemp),
 * bounded per entry and capped overall exactly like
 * ErrorLog._record, so native crash / renderer-death / previous
 * exit entries show up in 设置 → 错误日志. Never throws.
 */
internal object NativeErrorLog {
    @Synchronized
    fun append(cacheDir: File, kind: String, message: String) {
        try {
            var entry = "[${Date()}] $kind: $message\n---\n"
            if (entry.length > 8192) {
                entry = entry.substring(0, 8192) + "\n…（已截断）\n---\n"
            }
            val file = File(cacheDir, "mochiplay_errors.log")
            file.appendText(entry)
            if (file.length() > 256 * 1024) {
                val text = file.readText()
                file.writeText(
                    if (text.length > 128 * 1024) {
                        text.substring(text.length - 128 * 1024)
                    } else {
                        text
                    }
                )
            }
        } catch (_: Throwable) {
            // Logging must never mask the original failure.
        }
    }
}
