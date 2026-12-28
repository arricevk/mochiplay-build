package com.zephyr.mochiplay

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.github.catvod.crawler.Spider
import com.github.catvod.utils.SpiderHostState
import com.github.catvod.utils.SpiderHttp
import com.github.catvod.utils.SpiderJson
import dalvik.system.DexClassLoader
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.lang.reflect.InvocationTargetException
import java.lang.reflect.Method
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URL
import java.net.URLDecoder
import java.security.MessageDigest
import java.util.HashMap
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.zip.ZipFile

/**
 * Native engine for user-supplied TVBox spider jars.
 *
 * The jar comes from the user's own subscription config and is only
 * ever loaded after the user enabled spider-jar support and approved
 * that exact jar (approval lives in Dart/settings; this engine just
 * executes what it is handed). Multiple jars (global spider,
 * site-level overrides, several warehouses) coexist: class loaders
 * are cached per jar file and instances per jar+api+ext+siteKey.
 *
 * Delegation is hybrid (see [SpiderClassLoader]): platform/app
 * classes and the catvod crawler contract package are parent-first
 * so the host's Spider base class is the one spiders extend, while
 * everything else is child-first so dependencies bundled in the jar
 * (okhttp3, gson, jsoup, catvod utils/bean/xpath, ...) win over
 * host stubs, which only fill gaps when the jar lacks a class.
 *
 * Channel `mochiplay/spider_jar` protocol (see spider_jar.dart):
 * - ensureJar {url, md5} -> {ok, path, md5Actual, cached}
 * - call {jarPath, api, ext, method, args, siteKey?} -> {result}
 * - clearCache {} -> {ok}
 * - jarInfo {url, md5} -> {cached, path, md5Actual}
 * - proxyInfo {} -> {url, port}: local proxy base URL (starts the
 *   proxy server). Spider proxy/localProxy methods are served over
 *   HTTP at that base; see the proxy section below.
 * All failures reply with error code `spider_error` and a readable
 * Chinese message. Work runs on background threads; `call` times
 * out after 20s (the jar thread itself cannot be force-stopped, so
 * a timed-out instance is evicted and the next call starts fresh).
 */
object SpiderJarEngine {

    private const val TAG = "SpiderJar"
    private const val CHANNEL = "mochiplay/spider_jar"
    private const val CALL_TIMEOUT_MS = 20_000L
    private const val DOWNLOAD_TIMEOUT_MS = 120_000L
    private const val MAX_JAR_BYTES = 64L * 1024 * 1024
    private const val MAX_RESULT_CHARS = 8 * 1024 * 1024

    /** LRU caps (v0.24): screening hundreds of jar sites used to
     * keep every instance + class loader (dex, static state)
     * alive for the process lifetime. */
    private const val MAX_INSTANCES = 12
    private const val MAX_LOADERS = 6

    /** Materialised proxy body cap for the method-call JSON path
     * and proxy request bodies (v0.24). Streamed HTTP proxy
     * bodies stay uncapped: they are forwarded in chunks for
     * playback/download and never materialised. */
    private const val MAX_PROXY_BODY_BYTES = 16 * 1024 * 1024

    // Bounded pools (v0.22): the old unbounded cached pool let a
    // screening batch / download segment workers spawn a thread
    // per jar call and per proxy connection, all running
    // third-party code at once — a memory crash amplifier now
    // that jar support defaults on. Excess work is rejected with
    // a readable error / closed socket instead.
    private val executor = ThreadPoolExecutor(
        2, 12, 60, TimeUnit.SECONDS, LinkedBlockingQueue(64)
    ) { runnable -> Thread(runnable, "spider-jar").apply { isDaemon = true } }
    private val proxyExecutor = ThreadPoolExecutor(
        2, 8, 60, TimeUnit.SECONDS, LinkedBlockingQueue(64)
    ) { runnable ->
        Thread(runnable, "spider-proxy").apply { isDaemon = true }
    }
    private val mainHandler = Handler(Looper.getMainLooper())

    /** Timeout waiter (v0.24): previously the waiter blocked on
     * future.get() on the SAME bounded pool as dispatch — with
     * 2 core threads busy running jar code, the waiter queued
     * behind them and the 20s timeout never fired. A dedicated
     * single-thread scheduler only arms timers, never blocks. */
    private val waiterScheduler =
        Executors.newSingleThreadScheduledExecutor { runnable ->
            Thread(runnable, "spider-waiter").apply { isDaemon = true }
        }

    @Volatile
    private var appContext: Context? = null

    /** Class loaders keyed by jar path+length+mtime (one per jar),
     * access-ordered LRU capped at [MAX_LOADERS]; guarded by
     * [cacheLock]. Evicting a loader does not break live
     * instances (they hold their classes), it only means the
     * next create reloads the jar. */
    private val loaders =
        LinkedHashMap<String, SpiderClassLoader>(16, 0.75f, true)

    /** Live spider instances keyed by jar+api+ext+siteKey,
     * access-ordered LRU capped at [MAX_INSTANCES]; guarded by
     * [cacheLock]. */
    private val instances = LinkedHashMap<String, Any>(16, 0.75f, true)
    private val instanceLocks = ConcurrentHashMap<String, Any>()
    private val cacheLock = Any()

    private fun instanceGet(key: String): Any? =
        synchronized(cacheLock) { instances[key] }

    /** Insert (first writer wins) + evict LRU overflow, cleaning
     * the evicted keys' creation locks. Returns the live entry. */
    private fun instancePut(key: String, instance: Any): Any {
        synchronized(cacheLock) {
            instances[key]?.let { return it }
            instances[key] = instance
            while (instances.size > MAX_INSTANCES) {
                val eldest = instances.entries.firstOrNull() ?: break
                instances.remove(eldest.key)
                instanceLocks.remove(eldest.key)
                if (lastUsedInstance === eldest.value) {
                    lastUsedInstance = null
                }
            }
            return instances[key] ?: instance
        }
    }

    private fun instanceRemove(key: String) {
        synchronized(cacheLock) { instances.remove(key) }
        instanceLocks.remove(key)
    }

    private fun instancesSnapshot(): List<Pair<String, Any>> =
        synchronized(cacheLock) {
            instances.entries.map { it.key to it.value }
        }

    /** Most recently used instance; default target for proxy calls. */
    @Volatile
    private var lastUsedInstance: Any? = null

    @Volatile
    private var proxyServerSocket: ServerSocket? = null

    fun register(messenger: BinaryMessenger, context: Context) {
        appContext = context.applicationContext
        SpiderHostState.context = appContext
        SpiderHostState.proxyStarter = { ensureProxyServer() }
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            handle(call, result)
        }
    }

    // ------------------------------------------------------------ channel

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        val timeoutMs = when (call.method) {
            "call" -> CALL_TIMEOUT_MS
            "ensureJar" -> DOWNLOAD_TIMEOUT_MS
            else -> 30_000L
        }
        val replied = AtomicBoolean(false)
        fun success(value: Any?) {
            if (replied.compareAndSet(false, true)) {
                mainHandler.post { result.success(value) }
            }
        }
        fun error(message: String) {
            if (replied.compareAndSet(false, true)) {
                mainHandler.post { result.error("spider_error", message, null) }
            }
        }
        // Dispatch + reply on the jar pool; the timeout timer
        // runs on the dedicated scheduler (never the dispatch
        // pool), so it fires at timeoutMs even when every jar
        // thread is wedged in third-party code. success/error
        // CAS on `replied`, so timer vs completion races reply
        // exactly once.
        val future = try {
            executor.submit {
                try {
                    success(dispatch(call))
                } catch (t: Throwable) {
                    error(readable(t))
                }
            }
        } catch (_: RejectedExecutionException) {
            error("spider 正忙（并发已达上限），请稍后再试")
            return
        }
        waiterScheduler.schedule({
            if (!replied.get()) {
                future.cancel(true)
                if (call.method == "call") evictInstance(call)
                error(
                    if (call.method == "call") {
                        "spider 调用超时（${timeoutMs / 1000}s），站点可能无响应"
                    } else {
                        "spider jar 操作超时（${timeoutMs / 1000}s）"
                    }
                )
            }
        }, timeoutMs, TimeUnit.MILLISECONDS)
    }

    private fun dispatch(call: MethodCall): Any? {
        val args = (call.arguments as? Map<*, *>) ?: emptyMap<Any, Any>()
        return when (call.method) {
            "ensureJar" -> ensureJar(
                args["url"]?.toString() ?: "",
                args["md5"]?.toString() ?: ""
            )
            "jarInfo" -> jarInfo(
                args["url"]?.toString() ?: "",
                args["md5"]?.toString() ?: ""
            )
            "clearCache" -> clearCache()
            "proxyInfo" -> proxyInfo()
            "call" -> callSpider(args)
            else -> throw SpiderException("未知方法：${call.method}")
        }
    }

    private class SpiderException(message: String) : Exception(message)

    private fun context(): Context = appContext
        ?: throw SpiderException("spider 引擎未初始化（register 未调用）")

    // ------------------------------------------------------------ jar files

    private fun jarDir(): File =
        File(context().filesDir, "spider_jars").apply { mkdirs() }

    /**
     * TVBox configs write the spider field as `url;md5;xxxx`. The
     * caller normally splits that already; accept the raw form too.
     */
    private fun normalizeJarRef(url: String, md5: String): Pair<String, String> {
        val trimmed = url.trim()
        val marker = ";md5;"
        val idx = trimmed.lowercase().indexOf(marker)
        if (idx > 0) {
            val embedded = trimmed.substring(idx + marker.length).trim()
            return trimmed.substring(0, idx).trim() to
                md5.trim().lowercase().ifEmpty { embedded.lowercase() }
        }
        return trimmed to md5.trim().lowercase()
    }

    private fun jarFile(url: String, md5: String): File {
        val name = if (md5.matches(Regex("[0-9a-f]{32}"))) {
            md5
        } else {
            sha256Hex(url)
        }
        return File(jarDir(), "$name.jar")
    }

    private fun ensureJar(rawUrl: String, rawMd5: String): Map<String, Any?> {
        val (url, md5) = normalizeJarRef(rawUrl, rawMd5)
        if (!url.startsWith("http://") && !url.startsWith("https://")) {
            throw SpiderException("spider jar 地址无效：$url")
        }
        val target = jarFile(url, md5)
        if (target.isFile && target.length() > 0 && looksLikeJar(target)) {
            val actual = md5File(target)
            if (md5.isEmpty() || md5 == actual) {
                if (target.canWrite()) target.setReadOnly()
                return mapOf(
                    "ok" to true,
                    "path" to target.absolutePath,
                    "md5Actual" to actual,
                    "cached" to true
                )
            }
            Log.w(TAG, "cached jar md5 mismatch, re-downloading: $url")
            deleteQuietly(target)
        } else if (target.exists()) {
            deleteQuietly(target)
        }

        val temp = File(jarDir(), "${target.name}.tmp-${System.nanoTime()}")
        try {
            val actual = download(url, temp)
            if (!looksLikeJar(temp)) {
                throw SpiderException(
                    "下载到的不是 jar 文件（服务器返回的可能是网页或拦截页）：$url"
                )
            }
            if (md5.isNotEmpty() && md5 != actual) {
                throw SpiderException(
                    "spider jar md5 校验失败：配置声明 $md5，实际下载 $actual。" +
                        "配置可能已更新，请刷新订阅源后重试"
                )
            }
            if (target.exists()) deleteQuietly(target)
            if (!temp.renameTo(target)) {
                temp.copyTo(target, overwrite = true)
                temp.delete()
            }
            // Android 14+ refuses to load writable dex/jar files.
            target.setReadOnly()
            return mapOf(
                "ok" to true,
                "path" to target.absolutePath,
                "md5Actual" to actual,
                "cached" to false
            )
        } finally {
            if (temp.exists()) deleteQuietly(temp)
        }
    }

    private fun jarInfo(rawUrl: String, rawMd5: String): Map<String, Any?> {
        val (url, md5) = normalizeJarRef(rawUrl, rawMd5)
        if (url.isEmpty()) {
            return mapOf("cached" to false, "path" to null, "md5Actual" to null)
        }
        val target = jarFile(url, md5)
        if (!target.isFile || target.length() == 0L) {
            return mapOf("cached" to false, "path" to null, "md5Actual" to null)
        }
        return mapOf(
            "cached" to true,
            "path" to target.absolutePath,
            "md5Actual" to md5File(target)
        )
    }

    private fun clearCache(): Map<String, Any?> {
        synchronized(cacheLock) {
            instances.clear()
            loaders.clear()
        }
        instanceLocks.clear()
        lastUsedInstance = null
        jarDir().listFiles()?.forEach { deleteQuietly(it) }
        return mapOf("ok" to true)
    }

    /** Downloads [url] to [dest], following redirects; returns md5 hex. */
    private fun download(url: String, dest: File): String {
        var current = url
        repeat(6) { hop ->
            val conn = URL(current).openConnection() as HttpURLConnection
            try {
                conn.instanceFollowRedirects = false
                conn.connectTimeout = 15_000
                conn.readTimeout = 30_000
                conn.setRequestProperty("User-Agent", SpiderHttp.USER_AGENT)
                conn.setRequestProperty("Accept", "*/*")
                val code = conn.responseCode
                if (code in 301..308 && code != 304) {
                    val location = conn.getHeaderField("Location")
                    if (!location.isNullOrBlank() && hop < 5) {
                        current = URL(URL(current), location).toString()
                        return@repeat
                    }
                }
                if (code !in 200..299) {
                    throw SpiderException("下载 spider jar 失败：HTTP $code（$current）")
                }
                val digest = MessageDigest.getInstance("MD5")
                var total = 0L
                conn.inputStream.use { input ->
                    FileOutputStream(dest).use { output ->
                        val buffer = ByteArray(64 * 1024)
                        while (true) {
                            val read = input.read(buffer)
                            if (read < 0) break
                            total += read
                            if (total > MAX_JAR_BYTES) {
                                throw SpiderException(
                                    "spider jar 过大（超过 ${MAX_JAR_BYTES / 1024 / 1024}MB），已中止下载"
                                )
                            }
                            digest.update(buffer, 0, read)
                            output.write(buffer, 0, read)
                        }
                    }
                }
                if (total == 0L) {
                    throw SpiderException("下载 spider jar 失败：服务器返回空内容（$current）")
                }
                return digest.digest().joinToString("") { "%02x".format(it) }
            } catch (e: SpiderException) {
                throw e
            } catch (t: Throwable) {
                throw SpiderException("下载 spider jar 失败：${t.message ?: t.javaClass.simpleName}（$current）")
            } finally {
                conn.disconnect()
            }
        }
        throw SpiderException("下载 spider jar 失败：重定向次数过多（$url）")
    }

    private fun looksLikeJar(file: File): Boolean = try {
        file.inputStream().use { input ->
            val head = ByteArray(4)
            val read = input.read(head)
            // Zip jar (possibly disguised as .jpg/.png) or a bare
            // dex file renamed .jar (v0.28.1).
            read == 4 && ((head[0] == 'P'.code.toByte() &&
                head[1] == 'K'.code.toByte()) ||
                (head[0] == 'd'.code.toByte() &&
                    head[1] == 'e'.code.toByte() &&
                    head[2] == 'x'.code.toByte()))
        }
    } catch (_: Throwable) {
        false
    }

    private fun md5File(file: File): String {
        val digest = MessageDigest.getInstance("MD5")
        file.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                digest.update(buffer, 0, read)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    private fun sha256Hex(text: String): String =
        MessageDigest.getInstance("SHA-256")
            .digest(text.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }

    private fun deleteQuietly(file: File) {
        try {
            if (file.isDirectory) {
                file.listFiles()?.forEach { deleteQuietly(it) }
            }
            file.setWritable(true)
            file.delete()
        } catch (_: Throwable) {
            // Best effort; a leftover cache file is harmless.
        }
    }

    // ------------------------------------------------------------ spider calls

    private fun instanceKey(
        jarPath: String,
        api: String,
        ext: String,
        siteKey: String
    ): String {
        val file = File(jarPath)
        return "$jarPath|${file.length()}|${file.lastModified()}|$api|$ext|$siteKey"
    }

    private fun evictInstance(call: MethodCall) {
        try {
            val args = (call.arguments as? Map<*, *>) ?: return
            val key = instanceKey(
                args["jarPath"]?.toString() ?: "",
                args["api"]?.toString() ?: "",
                args["ext"]?.toString() ?: "",
                args["siteKey"]?.toString() ?: ""
            )
            instanceRemove(key)
        } catch (_: Throwable) {
            // Eviction is best effort.
        }
    }

    /**
     * Pan credential sync (v0.28.5, fixed v0.28.7): Dart writes
     * the 网盘页 login credentials to cacheDir/pan_sync.json as
     * flat spider preference keys (Wex_quark_cookie, …). Wex Guard
     * spiders read them from the hardcoded SharedPreferences file
     * `NewWexFnw_preferences`; catvod generic Prefers reads
     * `<package>_preferences`. v0.28.5 wrote a made-up
     * `spider_jar_prefers` file no spider opens, so pan lines kept
     * answering “还没有配置夸克 Cookie” despite 网盘页 login. Write
     * every known file. Runs before every spider call and proxy
     * request, mtime-throttled, so credentials are in place before
     * spider Init and a login during the session takes effect
     * without restart. The incremental package carries the same
     * logic in SpiderNativeFix.syncPanConfig.
     */
    @Volatile
    private var panSyncMtime = -1L

    @Volatile
    private var panSyncHash: String? = null

    /** Preference files spiders may read pan credentials from. */
    private fun panPrefFiles(ctx: Context): List<String> = listOf(
        "NewWexFnw_preferences",
        "AiWex_preferences",
        "WexFnw_preferences",
        ctx.packageName + "_preferences",
        "spider_jar_prefers"
    )

    /** Every credential key sync may write; removed on logout.
     * Mirrors PanConfigSync.knownKeys (current + legacy + bare
     * drive ids). The seed key is not in this list. */
    private val panKnownKeys = listOf(
        "Wex_quark_cookie", "Wex_Quark_Cookie", "quark_cookie",
        "Wex_ucpan_cookie", "Wex_uc_cookie", "uc_cookie",
        "Wex_baidu_cookie", "baidu_cookie",
        "Wex_pan115_cookie", "Wex_115_cookie", "115_cookie",
        "Wex_ali_token", "Wex_alipan_token", "aliyun_token",
        "Wex_123_Login", "Wex_pan123_cookie", "123_cookie",
        "thunderCfg", "Wex_thunder_token",
        "Wex_pan189_cookie", "Wex_tianyi_cookie", "tianyi_cookie",
        "Wex_139_cookie", "Wex_ydyun_cookie", "139_cookie",
        "Wex_GuangYa_Cache", "Wex_guangya_token",
        "Wex_aliyun_token", "alitoken", "Wex_123_cookie",
        "Wex_xunlei_cookie", "xunlei_cookie",
        "Wex_guangya_cookie", "guangya_cookie",
        "quark", "uc", "baidu", "pan115", "aliyun", "pan123",
        "xunlei", "tianyi", "mobile139", "guangya"
    )

    private val panSeedKey = "pan.thread_proxy_mode"

    /** Cookie segment value, segment-exact (__pus != __puus). */
    private fun cookieSegment(cookie: String, name: String): String? {
        for (part in cookie.split(';')) {
            val eq = part.indexOf('=')
            if (eq <= 0) continue
            if (part.substring(0, eq).trim() == name) {
                return part.substring(eq + 1).trim()
            }
        }
        return null
    }

    /**
     * Keep the spider-rotated __puus segment already in prefs:
     * quark/UC spiders rotate __puus and write it back, and
     * overwriting it with the stale login-time value breaks the
     * session. A differing existing __puus wins over [synced].
     */
    private fun mergeRotatedPuus(synced: String, existing: String?): String {
        if (existing.isNullOrEmpty()) return synced
        val rotated = cookieSegment(existing, "__puus")
        if (rotated.isNullOrEmpty()) return synced
        if (cookieSegment(synced, "__puus") == rotated) return synced
        val parts = synced.split(';').map { it.trim() }
            .filter { it.isNotEmpty() }.toMutableList()
        var replaced = false
        for (i in parts.indices) {
            val eq = parts[i].indexOf('=')
            if (eq > 0 && parts[i].substring(0, eq).trim() == "__puus") {
                parts[i] = "__puus=$rotated"
                replaced = true
            }
        }
        if (!replaced) parts.add("__puus=$rotated")
        return parts.joinToString("; ")
    }

    @Synchronized
    private fun syncPanConfig() {
        try {
            val ctx = appContext ?: return
            val file = File(ctx.cacheDir, "pan_sync.json")
            if (!file.isFile) return
            val mtime = file.lastModified()
            if (mtime == panSyncMtime) return
            val text = file.readText()
            // Parse first; mtime/hash are recorded only after a
            // successful parse+write, so a torn read retries on
            // the next call instead of being throttled away.
            val json = org.json.JSONObject(text)
            val values = LinkedHashMap<String, String>()
            val keys = json.keys()
            while (keys.hasNext()) {
                val key = keys.next()
                val value = json.optString(key)
                if (value.isNotEmpty()) values[key] = value
            }
            val hasCredentials = values.keys.any { it != panSeedKey }
            for (name in panPrefFiles(ctx)) {
                val prefs = ctx.getSharedPreferences(
                    name, Context.MODE_PRIVATE
                )
                val editor = prefs.edit()
                if (!hasCredentials) {
                    // Logout: seed-only file clears every known
                    // credential key (seed itself is rewritten).
                    for (key in panKnownKeys) editor.remove(key)
                }
                for ((key, value) in values) {
                    val merged = if (
                        key.contains("quark", ignoreCase = true) ||
                        key.contains("uc", ignoreCase = true)
                    ) {
                        mergeRotatedPuus(value, prefs.getString(key, null))
                    } else {
                        value
                    }
                    editor.putString(key, merged)
                }
                editor.apply()
            }
            // Credential change: cached spider shells read prefs
            // into memory at init, so evict every instance; the
            // next call re-creates it with fresh credentials.
            val hash = sha256Hex(text)
            val changed = panSyncHash != null && panSyncHash != hash
            panSyncHash = hash
            panSyncMtime = mtime
            if (changed) {
                synchronized(cacheLock) { instances.clear() }
                lastUsedInstance = null
                Log.i(TAG, "pan credentials changed; spider instances evicted")
            }
            // Lengths only, never credential material.
            Log.i(
                TAG,
                "pan config synced: " + values.entries
                    .filter { it.key != panSeedKey }
                    .joinToString(" ") { "${it.key}:len=${it.value.length}" }
                    .ifEmpty { "(cleared)" }
            )
        } catch (t: Throwable) {
            Log.w(TAG, "pan config sync failed: ${readable(t)}")
        }
    }

    private fun callSpider(args: Map<*, *>): Map<String, Any?> {
        syncPanConfig()
        val jarPath = args["jarPath"]?.toString() ?: ""
        val api = args["api"]?.toString() ?: ""
        val ext = args["ext"]?.toString() ?: ""
        val method = args["method"]?.toString() ?: ""
        val siteKey = args["siteKey"]?.toString() ?: ""
        @Suppress("UNCHECKED_CAST")
        val methodArgs = (args["args"] as? Map<String, Any?>) ?: emptyMap()
        if (jarPath.isEmpty() || api.isEmpty() || method.isEmpty()) {
            throw SpiderException("spider 调用参数不完整（jarPath/api/method 不能为空）")
        }
        val jarFile = File(jarPath)
        if (!jarFile.isFile) {
            throw SpiderException("spider jar 文件不存在，请清除缓存后重新加载：$jarPath")
        }
        val key = instanceKey(jarPath, api, ext, siteKey)
        val instance = instanceFor(key, jarFile, api, ext, siteKey)
        lastUsedInstance = instance
        // Spiders may hand out local-proxy URLs from any method;
        // make sure the proxy server exists before they ask for it.
        ensureProxyServer()
        // Spiders are generally not thread-safe; serialise per instance.
        val result = synchronized(instance) {
            withContextClassLoader(instance.javaClass.classLoader) {
                invokeSpiderMethod(instance, api, method, methodArgs, key)
            }
        }
        if (result.length > MAX_RESULT_CHARS) {
            throw SpiderException("spider 返回数据过大，已拒绝（站点异常）")
        }
        return mapOf("result" to result)
    }

    private fun instanceFor(
        key: String,
        jarFile: File,
        api: String,
        ext: String,
        siteKey: String
    ): Any {
        instanceGet(key)?.let { return it }
        val lock = instanceLocks.computeIfAbsent(key) { Any() }
        return synchronized(lock) {
            instanceGet(key)
                ?: instancePut(
                    key,
                    createInstance(jarFile, api, ext, siteKey)
                )
        }
    }

    /** Init-hook failures per loader key, surfaced in later error
     * messages instead of only Logcat (v0.28.1): a Guard jar whose
     * Init died (native lib missing, package check) otherwise
     * reports a misleading "class not found". */
    private val initHookErrors = ConcurrentHashMap<String, String>()

    /**
     * Extract native .so libraries bundled in the jar (Guard-native
     * jars ship their decryptor this way) so DexClassLoader gets
     * a real librarySearchPath. Previously null was passed, so
     * System.loadLibrary inside Init always failed and the real
     * spider classes never materialised (v0.28.1).
     */
    private fun extractNativeLibs(jarFile: File): String? {
        return try {
            val abis = Build.SUPPORTED_ABIS.toList()
            val destDir = File(
                context().codeCacheDir,
                "spider_native/${jarFile.nameWithoutExtension}"
            )
            var extracted = false
            ZipFile(jarFile).use { zip ->
                val entries = zip.entries()
                while (entries.hasMoreElements()) {
                    val entry = entries.nextElement()
                    val name = entry.name
                    if (entry.isDirectory || !name.endsWith(".so")) {
                        continue
                    }
                    val abi = abis.firstOrNull {
                        name == "lib/$it/${File(name).name}" ||
                            name.startsWith("lib/$it/")
                    } ?: continue
                    val out = File(destDir, File(name).name)
                    if (!out.isFile || out.length() != entry.size) {
                        destDir.mkdirs()
                        zip.getInputStream(entry).use { input ->
                            FileOutputStream(out).use { output ->
                                input.copyTo(output)
                            }
                        }
                        out.setReadable(true, false)
                        out.setExecutable(true, false)
                    }
                    extracted = true
                    Log.i(TAG, "extracted native lib $name ($abi)")
                }
            }
            // Extracted dir first, then the jar!/lib/<abi> form so
            // STORED+aligned .so entries can also load in place.
            // A bare jar path is silently dropped by DexPathList.
            val inJar = abis.joinToString(File.pathSeparator) {
                "${jarFile.absolutePath}!/lib/$it"
            }
            if (extracted) {
                destDir.absolutePath + File.pathSeparator + inJar
            } else {
                inJar
            }
        } catch (t: Throwable) {
            Log.w(TAG, "native lib extraction failed: ${readable(t)}")
            null
        }
    }

    private fun loaderFor(jarFile: File): SpiderClassLoader {
        val key = "${jarFile.absolutePath}|${jarFile.length()}|${jarFile.lastModified()}"
        synchronized(cacheLock) { loaders[key] }?.let { return it }
        if (jarFile.canWrite()) jarFile.setReadOnly()
        val optimizedDir = File(context().codeCacheDir, "spider_dex")
            .apply { mkdirs() }
        val created = SpiderClassLoader(
            jarFile.absolutePath,
            optimizedDir.absolutePath,
            extractNativeLibs(jarFile),
            SpiderJarEngine::class.java.classLoader
        ).also { runJarInitHook(it, key) }
        synchronized(cacheLock) {
            loaders[key]?.let { return it }
            loaders[key] = created
            while (loaders.size > MAX_LOADERS) {
                val eldest = loaders.entries.firstOrNull() ?: break
                loaders.remove(eldest.key)
            }
            return loaders[key] ?: created
        }
    }

    /**
     * FongMi-style jars expose `com.github.catvod.spider.Init` with a
     * static init(Context) the host must call once per jar (it wires
     * the jar's own OkHttp/utils). Best effort: absence is normal.
     */
    private fun runJarInitHook(loader: ClassLoader, loaderKey: String) {
        try {
            val initClass = loader.loadClass("com.github.catvod.spider.Init")
            val method = initClass.declaredMethods.firstOrNull {
                it.name == "init" &&
                    java.lang.reflect.Modifier.isStatic(it.modifiers) &&
                    (it.parameterTypes.contentEquals(
                        arrayOf(Context::class.java)
                    ) || it.parameterCount == 0)
            } ?: return
            method.isAccessible = true
            // Guard Init decrypts its payload and builds an inner
            // class loader; it (and the code it spawns) expects
            // the jar loader as thread context class loader, as
            // in FongMi/TVBox hosts (v0.28.1).
            withContextClassLoader(loader) {
                if (method.parameterCount == 1) {
                    method.invoke(null, context())
                } else {
                    method.invoke(null)
                }
            }
        } catch (_: ClassNotFoundException) {
            // Most jars have no Init hook.
        } catch (t: Throwable) {
            val cause =
                (t as? InvocationTargetException)?.targetException ?: t
            initHookErrors[loaderKey] = readable(cause)
            Log.w(TAG, "spider Init hook failed: ${readable(cause)}")
        }
    }

    private inline fun <T> withContextClassLoader(
        loader: ClassLoader?,
        block: () -> T
    ): T {
        if (loader == null) return block()
        val thread = Thread.currentThread()
        val previous = thread.contextClassLoader
        thread.contextClassLoader = loader
        return try {
            block()
        } finally {
            thread.contextClassLoader = previous
        }
    }

    /**
     * Hybrid delegation: parent-first for platform/app classes and
     * the catvod crawler contract (so spiders extend the host Spider
     * base and cannot shadow app classes), child-first for the rest
     * so jar-bundled dependencies win and host stubs only fill gaps.
     */
    private class SpiderClassLoader(
        dexPath: String,
        optimizedDirectory: String,
        librarySearchPath: String?,
        parent: ClassLoader?
    ) : DexClassLoader(
        dexPath, optimizedDirectory, librarySearchPath, parent
    ) {

        // Android's ClassLoader has no getClassLoadingLock; keep a
        // per-name lock table (parallel-capable loading).
        private val loadLocks = ConcurrentHashMap<String, Any>()

        override fun loadClass(name: String, resolve: Boolean): Class<*> {
            synchronized(loadLocks.computeIfAbsent(name) { Any() }) {
                var cls = findLoadedClass(name)
                if (cls == null) {
                    cls = if (isHostFirst(name)) {
                        super.loadClass(name, false)
                    } else {
                        try {
                            findClass(name)
                        } catch (_: ClassNotFoundException) {
                            super.loadClass(name, false)
                        }
                    }
                }
                if (resolve) resolveClass(cls)
                return cls
            }
        }

        private fun isHostFirst(name: String): Boolean =
            HOST_FIRST_PREFIXES.any { name.startsWith(it) }

        companion object {
            private val HOST_FIRST_PREFIXES = listOf(
                "java.", "javax.", "android.", "androidx.", "dalvik.",
                "kotlin.", "kotlinx.", "io.flutter.",
                "com.zephyr.mochiplay.",
                "com.github.catvod.crawler."
            )
        }
    }

    private fun classCandidates(api: String): List<String> {
        val trimmed = api.trim()
        val out = LinkedHashSet<String>()
        if (trimmed.contains('.')) out += trimmed
        val name = trimmed.removePrefix("csp_")
        out += "com.github.catvod.spider.$name"
        out += "com.github.catvod.crawler.$name"
        // Guard jars name the outer class XxxGuard while configs
        // may write either form (v0.28.1).
        if (name.endsWith("Guard")) {
            out += "com.github.catvod.spider.${name.removeSuffix("Guard")}"
        } else {
            out += "com.github.catvod.spider.${name}Guard"
        }
        if (name != trimmed) {
            out += "com.github.catvod.spider.$trimmed"
            out += trimmed
        }
        out += name
        return out.toList()
    }

    /**
     * Guard-native jars keep the real spider classes in an
     * encrypted payload; after Init.init decrypts it, instances
     * come from a factory (`DexNative.getSpider` in the
     * mainstream Guard runtime) instead of loadClass on the
     * outer dex. Probe the known factory shapes reflectively
     * (v0.28.1); returns null when the jar has no factory.
     */
    private fun guardFactoryInstance(
        loader: ClassLoader,
        api: String
    ): Any? {
        val name = api.trim().removePrefix("csp_")
        val argSets = listOf(
            arrayOf<Any?>(api),
            arrayOf<Any?>(name),
            arrayOf<Any?>(api, context()),
            arrayOf<Any?>(context(), api),
            emptyArray()
        )
        val factoryClasses = listOf(
            "com.github.catvod.spider.DexNative",
            "com.github.catvod.spider.Init",
            "com.github.catvod.crawler.DexNative"
        )
        for (factoryName in factoryClasses) {
            val factory = try {
                loader.loadClass(factoryName)
            } catch (_: Throwable) {
                continue
            }
            // Static factory methods first, then a singleton
            // instance from Init.get() style accessors.
            val targets = mutableListOf<Any?>(null)
            for (accessor in listOf("get", "getInstance", "instance")) {
                try {
                    val m = factory.declaredMethods.firstOrNull {
                        it.name == accessor && it.parameterCount == 0 &&
                            java.lang.reflect.Modifier.isStatic(it.modifiers)
                    } ?: continue
                    m.isAccessible = true
                    m.invoke(null)?.let { targets += it }
                } catch (_: Throwable) {
                    // Not a singleton accessor; keep probing.
                }
            }
            for (target in targets) {
                for (methodName in listOf(
                    "getSpider", "createSpider", "spider", "newSpider"
                )) {
                    val methods = factory.declaredMethods.filter {
                        it.name == methodName &&
                            (target != null ||
                                java.lang.reflect.Modifier.isStatic(
                                    it.modifiers
                                ))
                    }
                    for (method in methods) {
                        for (args in argSets) {
                            if (method.parameterCount != args.size) {
                                continue
                            }
                            val typesOk = method.parameterTypes
                                .indices.all { i ->
                                    val type = method.parameterTypes[i]
                                    val arg = args[i]
                                    arg == null ||
                                        type.isInstance(arg) ||
                                        type == String::class.java
                                }
                            if (!typesOk) continue
                            try {
                                method.isAccessible = true
                                val instance = withContextClassLoader(
                                    loader
                                ) { method.invoke(target, *args) }
                                if (instance != null) return instance
                            } catch (t: Throwable) {
                                val cause = (t as?
                                    InvocationTargetException)
                                    ?.targetException ?: t
                                Log.w(
                                    TAG,
                                    "guard factory $factoryName." +
                                        "$methodName failed: " +
                                        readable(cause)
                                )
                            }
                        }
                    }
                }
            }
        }
        return null
    }

    private fun createInstance(
        jarFile: File,
        api: String,
        ext: String,
        siteKey: String
    ): Any {
        val loader = loaderFor(jarFile)
        val candidates = classCandidates(api)
        var spiderClass: Class<*>? = null
        for (candidate in candidates) {
            try {
                spiderClass = loader.loadClass(candidate)
                break
            } catch (_: ClassNotFoundException) {
                // Try the next candidate name.
            } catch (e: NoClassDefFoundError) {
                val missing = missingClassName(e)
                if (missing == candidate) continue
                throw SpiderException(
                    "加载 spider 类 $candidate 失败：缺少依赖类 $missing" +
                        "（jar 未打包该依赖，宿主也未提供）"
                )
            } catch (e: LinkageError) {
                throw SpiderException(
                    "加载 spider 类 $candidate 失败：${readable(e)}"
                )
            }
        }
        if (spiderClass == null) {
            // Guard-native fallback: the class lives in the
            // encrypted payload, not the outer dex (v0.28.1).
            val guarded = guardFactoryInstance(loader, api)
            if (guarded != null) {
                (guarded as? Spider)?.let {
                    if (siteKey.isNotEmpty()) it.siteKey = siteKey
                    it.ext = ext
                }
                withContextClassLoader(loader) {
                    initInstance(guarded, guarded.javaClass, ext)
                }
                return guarded
            }
            val loaderKey =
                "${jarFile.absolutePath}|${jarFile.length()}|" +
                    "${jarFile.lastModified()}"
            val initError = initHookErrors[loaderKey]
            throw SpiderException(
                "jar 中找不到 spider 类（api=$api，已尝试 " +
                    "${candidates.joinToString("、")}）" +
                    (initError?.let {
                        "；jar 的 Init 初始化曾失败：$it"
                    } ?: "")
            )
        }
        val cls = spiderClass
        val instance = try {
            withContextClassLoader(loader) {
                cls.getDeclaredConstructor()
                    .apply { isAccessible = true }
                    .newInstance()
            }
        } catch (e: InvocationTargetException) {
            throw SpiderException(
                "spider 类 ${cls.name} 初始化失败：${readable(e.targetException ?: e)}"
            )
        } catch (e: NoClassDefFoundError) {
            throw SpiderException(
                "spider 类 ${cls.name} 初始化失败：缺少依赖类 ${missingClassName(e)}" +
                    "（jar 未打包该依赖，宿主也未提供）"
            )
        } catch (t: Throwable) {
            throw SpiderException("spider 类 ${cls.name} 实例化失败：${readable(t)}")
        }
        // Host fields first: init() may read siteKey/ext.
        (instance as? Spider)?.let {
            if (siteKey.isNotEmpty()) it.siteKey = siteKey
            it.ext = ext
        }
        withContextClassLoader(loader) {
            initInstance(instance, cls, ext)
        }
        return instance
    }

    /**
     * Probes init signatures declared by jar classes (the stub base
     * class is excluded, so a jar overriding only init(Context) is
     * not shadowed by the base init(Context, String) no-op).
     * Preference: (Context, String) > (Context) > (String) > ().
     */
    private fun initInstance(instance: Any, cls: Class<*>, ext: String) {
        val declared = mutableListOf<Method>()
        var current: Class<*>? = cls
        while (current != null &&
            current.name != "com.github.catvod.crawler.Spider" &&
            current != Any::class.java
        ) {
            declared += current.declaredMethods.filter {
                it.name == "init" || it.name == "Init"
            }
            current = current.superclass
        }
        val ctx = context()
        val preferences: List<Array<Class<*>>> = listOf(
            arrayOf(Context::class.java, String::class.java),
            arrayOf(Context::class.java),
            arrayOf(String::class.java),
            emptyArray()
        )
        for (signature in preferences) {
            val method = declared.firstOrNull {
                it.parameterTypes.contentEquals(signature)
            } ?: continue
            val callArgs = signature.map { type ->
                if (type == Context::class.java) ctx else ext
            }.toTypedArray()
            try {
                method.isAccessible = true
                method.invoke(instance, *callArgs)
            } catch (e: InvocationTargetException) {
                throw SpiderException(
                    "spider ${cls.name} 的 ${method.name} 初始化失败：" +
                        readable(e.targetException ?: e)
                )
            } catch (e: NoClassDefFoundError) {
                throw SpiderException(
                    "spider ${cls.name} 初始化失败：缺少依赖类 ${missingClassName(e)}" +
                        "（jar 未打包该依赖，宿主也未提供）"
                )
            }
            ensureBaseContext(instance, ctx)
            return
        }
        // No jar-declared init: run the stub base init so its fields set.
        (instance as? Spider)?.init(ctx, ext)
    }

    /** If the jar init never called super, fill the base context field. */
    private fun ensureBaseContext(instance: Any, ctx: Context) {
        try {
            val field = Spider::class.java.getDeclaredField("context")
            field.isAccessible = true
            if (field.get(instance) == null) field.set(instance, ctx)
        } catch (_: Throwable) {
            // Instance does not extend the stub base; nothing to fill.
        }
    }

    private fun invokeSpiderMethod(
        instance: Any,
        api: String,
        method: String,
        args: Map<String, Any?>,
        instanceKey: String
    ): String {
        val logical: List<Any?> = when (method) {
            "homeContent" -> listOf(args["filter"] ?: true)
            "homeVideoContent" -> emptyList()
            "categoryContent" -> listOf(
                args["tid"]?.toString() ?: "",
                args["pg"] ?: 1,
                args["filter"] ?: true,
                args["extend"] ?: emptyMap<String, String>()
            )
            "detailContent" -> listOf(args["ids"] ?: emptyList<String>())
            "searchContent" -> listOf(
                args["key"]?.toString() ?: "",
                args["quick"] ?: false,
                args["pg"] ?: 1
            )
            "playerContent" -> listOf(
                args["flag"]?.toString() ?: "",
                args["id"]?.toString() ?: "",
                args["vipFlags"] ?: emptyList<String>()
            )
            "manualVideoCheck" -> emptyList()
            "isVideoFormat" -> listOf(args["url"]?.toString() ?: "")
            "proxy", "localProxy" -> listOf(
                args["params"] ?: emptyMap<String, String>()
            )
            else -> throw SpiderException("不支持的 spider 方法：$method")
        }

        val candidates = findMethods(instance.javaClass, method)
        if (candidates.isEmpty()) {
            throw SpiderException(
                "spider 类 ${instance.javaClass.name} 没有方法 $method（api=$api）；" +
                    "该类声明的方法：${declaredMethodNames(instance.javaClass)}"
            )
        }
        // Exact arity first, then shorter (trailing args dropped, e.g.
        // searchContent(key, quick) without pg). Subclass-declared
        // methods come first within each arity from findMethods.
        val ordered = candidates.sortedWith(
            compareByDescending<Method> { it.parameterCount == logical.size }
                .thenByDescending { it.parameterCount }
        )
        var lastConversionError: String? = null
        for (candidate in ordered) {
            if (candidate.parameterCount > logical.size) continue
            val converted = try {
                candidate.parameterTypes.mapIndexed { index, type ->
                    convertArg(logical[index], type)
                }.toTypedArray()
            } catch (e: IllegalArgumentException) {
                lastConversionError = e.message
                continue
            }
            return try {
                candidate.isAccessible = true
                val value = candidate.invoke(instance, *converted)
                resultToString(method, value)
            } catch (e: InvocationTargetException) {
                val cause = e.targetException ?: e
                // Linkage errors and hard Errors (OOM/stack) poison
                // the instance; evict so the next call starts fresh.
                if (cause is LinkageError || cause is Error) {
                    instanceRemove(instanceKey)
                }
                throw SpiderException(
                    "spider 方法 $api.$method 执行失败：${readable(cause)}"
                )
            } catch (e: LinkageError) {
                instanceRemove(instanceKey)
                throw SpiderException(
                    "spider 方法 $api.$method 执行失败：${readable(e)}"
                )
            }
        }
        throw SpiderException(
            "spider 类 ${instance.javaClass.name} 的 $method 签名不兼容" +
                "（找到 ${candidates.joinToString("、") { signatureOf(it) }}" +
                (lastConversionError?.let { "；$it" } ?: "") + "）"
        )
    }

    /**
     * Spider replies are JSON strings in the mainstream contract,
     * but some spiders return Map/List/bean objects; serialise those
     * to JSON instead of leaking Java toString forms. Proxy replies
     * (Object[] of code/contentType/body/headers) become a JSON
     * description with the body as text when it decodes as UTF-8.
     */
    private fun resultToString(method: String, value: Any?): String =
        when {
            value == null -> ""
            value is String -> value
            method == "proxy" || method == "localProxy" ->
                proxyResultToJson(value)
            value is Map<*, *> || value is Iterable<*> ||
                value.javaClass.isArray -> SpiderJson.stringify(value)
            value is Boolean || value is Number -> value.toString()
            else -> {
                val text = value.toString()
                // Bean without a JSON toString: dump its fields.
                if (Regex("""[\w.$]+@[0-9a-fA-F]+""").matches(text)) {
                    SpiderJson.stringify(value)
                } else {
                    text
                }
            }
        }

    private fun proxyResultToJson(value: Any): String {
        val parts = proxyResultParts(value)
        // Method-call path (not HTTP): body is described as text,
        // capped so a stream body cannot be pulled whole into RAM.
        val truncated = (parts.bodyBytes?.size ?: 0) > MAX_PROXY_BODY_BYTES
        val bodyText = when {
            parts.bodyBytes != null -> String(
                parts.bodyBytes,
                0,
                minOf(parts.bodyBytes.size, MAX_PROXY_BODY_BYTES),
                Charsets.UTF_8
            ) + if (truncated) {
                "\n…（proxy body 超过 ${MAX_PROXY_BODY_BYTES / 1024 / 1024}MB，已截断）"
            } else {
                ""
            }
            parts.bodyStream != null -> parts.bodyStream.use { stream ->
                val buf = ByteArray(1024 * 1024)
                var total = 0
                while (total < buf.size) {
                    val n = stream.read(buf, total, buf.size - total)
                    if (n < 0) break
                    total += n
                }
                String(buf, 0, total, Charsets.UTF_8)
            }
            else -> ""
        }
        return SpiderJson.stringify(
            mapOf(
                "code" to parts.code,
                "contentType" to parts.contentType,
                "body" to bodyText,
                "truncated" to truncated,
                "headers" to parts.headers
            )
        )
    }

    /**
     * Proxy reply body: either already-materialised bytes or a
     * stream that MUST be forwarded incrementally. The old shape
     * read every InputStream whole (`readBytes()`): downloading
     * through a spider/go proxy line therefore pulled the entire
     * file/segment into heap and OOM-crashed (v0.22 fix).
     */
    private class ProxyParts(
        val code: Int,
        val contentType: String,
        val bodyBytes: ByteArray?,
        val bodyStream: InputStream?,
        val headers: Map<String, String>
    ) {
        constructor(
            code: Int,
            contentType: String,
            body: ByteArray,
            headers: Map<String, String>
        ) : this(code, contentType, body, null, headers)
    }

    /** Normalises the mainstream proxy return shapes. */
    private fun proxyResultParts(value: Any?): ProxyParts {
        fun parts(code: Int, type: String, body: Any?, headers: Map<String, String>) =
            when (body) {
                null -> ProxyParts(code, type, ByteArray(0), headers)
                is ByteArray -> ProxyParts(code, type, body, headers)
                is InputStream -> ProxyParts(code, type, null, body, headers)
                is String -> ProxyParts(
                    code, type, body.toByteArray(Charsets.UTF_8), headers
                )
                else -> ProxyParts(
                    code, type, body.toString().toByteArray(Charsets.UTF_8),
                    headers
                )
            }
        return when (value) {
            is Array<*> -> parts(
                code = (value.getOrNull(0) as? Number)?.toInt() ?: 200,
                type = value.getOrNull(1)?.toString()
                    ?: "application/octet-stream",
                body = value.getOrNull(2),
                headers = (value.getOrNull(3) as? Map<*, *>)
                    ?.mapKeys { it.key?.toString() ?: "" }
                    ?.mapValues { it.value?.toString() ?: "" }
                    ?: emptyMap()
            )
            is ByteArray -> parts(200, "application/octet-stream", value, emptyMap())
            is InputStream -> parts(200, "application/octet-stream", value, emptyMap())
            null -> ProxyParts(
                404, "text/plain; charset=utf-8", ByteArray(0), emptyMap()
            )
            else -> parts(200, "text/plain; charset=utf-8", value, emptyMap())
        }
    }

    /** Content-method names a spider class declares, for diagnostics. */
    private fun declaredMethodNames(cls: Class<*>): String {
        val names = sortedSetOf<String>()
        var current: Class<*>? = cls
        while (current != null &&
            current.name != "com.github.catvod.crawler.Spider" &&
            current != Any::class.java
        ) {
            current.declaredMethods
                .filter { !it.isSynthetic && !it.isBridge }
                .forEach { names += signatureOf(it) }
            current = current.superclass
        }
        return if (names.isEmpty()) "（无）" else names.joinToString("、")
    }

    /** Declared methods by name, subclass first, de-duplicated by signature. */
    private fun findMethods(cls: Class<*>, name: String): List<Method> {
        // Spelling variants seen in the wild.
        val aliases = when (name) {
            "homeVideoContent" -> setOf(name, "homeVodContent")
            "proxy" -> setOf(name, "localProxy")
            "localProxy" -> setOf(name, "proxy")
            else -> setOf(name)
        }
        val out = mutableListOf<Method>()
        val seen = mutableSetOf<String>()
        var current: Class<*>? = cls
        while (current != null && current != Any::class.java) {
            for (method in current.declaredMethods) {
                if (method.isBridge || method.isSynthetic) continue
                if (aliases.none { method.name.equals(it, ignoreCase = true) }) {
                    continue
                }
                val signature = method.name + method.parameterTypes
                    .joinToString(",", "(", ")") { it.name }
                if (seen.add(signature)) out += method
            }
            current = current.superclass
        }
        // Exact-case matches before case-insensitive fallbacks; the
        // sort is stable, so subclass-first order survives within each.
        return out.sortedBy { if (it.name == name) 0 else 1 }
    }

    private fun signatureOf(method: Method): String =
        method.name + method.parameterTypes
            .joinToString(",", "(", ")") { it.simpleName }

    private fun convertArg(value: Any?, type: Class<*>): Any? = when {
        type == String::class.java -> when (value) {
            // detailContent(String id) variant of the List signature.
            is List<*> -> value.joinToString(",") { it?.toString() ?: "" }
            else -> value?.toString() ?: ""
        }
        type == Int::class.javaPrimitiveType || type == Int::class.javaObjectType ->
            (value as? Number)?.toInt()
                ?: value?.toString()?.toIntOrNull()
                ?: throw IllegalArgumentException("参数 $value 不是整数")
        type == Long::class.javaPrimitiveType || type == Long::class.javaObjectType ->
            (value as? Number)?.toLong()
                ?: value?.toString()?.toLongOrNull()
                ?: throw IllegalArgumentException("参数 $value 不是整数")
        type == Boolean::class.javaPrimitiveType ||
            type == Boolean::class.javaObjectType -> when (value) {
                is Boolean -> value
                is Number -> value.toInt() != 0
                else -> value?.toString()?.toBooleanStrictOrNull()
                    ?: throw IllegalArgumentException("参数 $value 不是布尔值")
            }
        type == Context::class.java -> context()
        List::class.java.isAssignableFrom(type) ->
            ArrayList((value as? List<*>)?.map { it?.toString() ?: "" }
                ?: listOf(value?.toString() ?: ""))
        Map::class.java.isAssignableFrom(type) -> {
            val map = HashMap<String, String>()
            (value as? Map<*, *>)?.forEach { (k, v) ->
                map[k?.toString() ?: ""] = v?.toString() ?: ""
            }
            map
        }
        type.isArray && type.componentType == String::class.java ->
            ((value as? List<*>)?.map { it?.toString() ?: "" }
                ?: emptyList()).toTypedArray()
        type == Any::class.java -> value
        type.isInstance(value) -> value
        else -> throw IllegalArgumentException(
            "无法把参数转换为 ${type.simpleName}"
        )
    }

    // ------------------------------------------------------------ local proxy

    private fun proxyInfo(): Map<String, Any?> {
        val url = ensureProxyServer()
        return mapOf(
            "url" to url,
            "port" to (proxyServerSocket?.localPort ?: 0)
        )
    }

    /**
     * Starts the loopback proxy server spiders expect (TVBox hosts
     * serve spider.proxy/localProxy at http://127.0.0.1:9978/proxy).
     * Tries the mainstream port 9978 first so hardcoded spider URLs
     * work, falls back to an ephemeral port; Proxy.getUrl() in the
     * stub layer reports the actual base either way. Returns the
     * base URL, or "" when binding failed (proxy is best-effort).
     */
    @Synchronized
    private fun ensureProxyServer(): String {
        proxyServerSocket?.let {
            if (!it.isClosed) return SpiderHostState.proxyBaseUrl
        }
        val socket = try {
            ServerSocket(9978, 50, InetAddress.getByName("127.0.0.1"))
        } catch (_: Throwable) {
            try {
                ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
            } catch (t: Throwable) {
                Log.w(TAG, "local proxy bind failed: ${t.message}")
                return ""
            }
        }
        proxyServerSocket = socket
        val baseUrl = "http://127.0.0.1:${socket.localPort}/proxy"
        SpiderHostState.proxyBaseUrl = baseUrl
        Thread({
            while (!socket.isClosed) {
                try {
                    val client = socket.accept()
                    try {
                        proxyExecutor.execute { handleProxyConnection(client) }
                    } catch (_: RejectedExecutionException) {
                        try {
                            client.close()
                        } catch (_: Throwable) {
                        }
                    }
                } catch (_: Throwable) {
                    break
                }
            }
        }, "spider-proxy-accept").apply { isDaemon = true }.start()
        Log.i(TAG, "spider local proxy at $baseUrl")
        return baseUrl
    }

    /**
     * One HTTP request -> spider proxy/localProxy call. Query
     * parameters become the params map (the mainstream contract).
     * The target instance is the most recently used spider, unless
     * the URL carries __siteKey/__api selecting a cached instance —
     * that is how multi-jar setups disambiguate.
     */
    private fun handleProxyConnection(socket: Socket) {
        try {
            socket.soTimeout = 30_000
            val input = socket.getInputStream()
            val headerBytes = readUntilHeaderEnd(input)
            if (headerBytes.isEmpty()) return
            val headerText = String(headerBytes, Charsets.UTF_8)
            val lines = headerText.split("\r\n")
            val requestLine = lines.firstOrNull() ?: return
            val parts = requestLine.split(" ")
            if (parts.size < 2) return
            val target = parts[1]
            val query = target.substringAfter('?', "")
            val params = HashMap<String, String>()
            for (pair in query.split('&')) {
                if (pair.isEmpty()) continue
                val eq = pair.indexOf('=')
                val rawKey = if (eq >= 0) pair.substring(0, eq) else pair
                val rawValue = if (eq >= 0) pair.substring(eq + 1) else ""
                params[urlDecode(rawKey)] = urlDecode(rawValue)
            }
            // Drain a request body if present so the socket closes
            // cleanly; mainstream proxy params come from the query.
            val contentLength = lines.drop(1).firstNotNullOfOrNull { line ->
                val colon = line.indexOf(':')
                if (colon > 0 &&
                    line.substring(0, colon).trim()
                        .equals("Content-Length", ignoreCase = true)
                ) {
                    line.substring(colon + 1).trim().toIntOrNull()
                } else {
                    null
                }
            } ?: 0
            if (contentLength > MAX_PROXY_BODY_BYTES) {
                writeProxyResponse(
                    socket,
                    ProxyParts(
                        413,
                        "text/plain; charset=utf-8",
                        "proxy request body too large"
                            .toByteArray(Charsets.UTF_8),
                        emptyMap()
                    ),
                    null
                )
                return
            }
            if (contentLength > 0) {
                val body = ByteArray(contentLength.coerceAtMost(1024 * 1024))
                var read = 0
                while (read < body.size) {
                    val n = input.read(body, read, body.size - read)
                    if (n < 0) break
                    read += n
                }
                if (read > 0) {
                    params.putIfAbsent(
                        "body",
                        String(body, 0, read, Charsets.UTF_8)
                    )
                }
            }

            // All request headers merge into params with
            // lower-cased keys, overwriting query values (v0.28.7,
            // FongMi contract). v0.28.6 forwarded only Range, so
            // spiders keying off user-agent/cookie/referer headers
            // saw an empty request. Range is also honoured
            // host-side in writeProxyResponse when the spider
            // returns a plain 200 body.
            for (line in lines.drop(1)) {
                val colon = line.indexOf(':')
                if (colon <= 0) continue
                val name = line.substring(0, colon).trim().lowercase()
                if (name.isEmpty()) continue
                params[name] = line.substring(colon + 1).trim()
            }
            val rangeHeader = params["range"]
            // do=ck is the spiders' proxy liveness probe: always
            // 200, even with no instance loaded (v0.28.7). The old
            // 404 made pan spiders conclude the proxy was dead and
            // return no play address.
            val partsResult = if (params["do"] == "ck") {
                ProxyParts(
                    200,
                    "text/plain; charset=utf-8",
                    ByteArray(0),
                    emptyMap()
                )
            } else {
                try {
                    syncPanConfig()
                    proxyResultParts(invokeProxy(params))
                } catch (t: Throwable) {
                    ProxyParts(
                        500,
                        "text/plain; charset=utf-8",
                        readable(t).toByteArray(Charsets.UTF_8),
                        emptyMap()
                    )
                }
            }
            // Streaming the body happens outside the instance lock
            // (only invocation is serialised), so a long download
            // cannot block playback proxy calls behind it.
            writeProxyResponse(socket, partsResult, rangeHeader)
        } catch (t: Throwable) {
            Log.d(TAG, "proxy connection failed: ${t.message}")
        } finally {
            try {
                socket.close()
            } catch (_: Throwable) {
                // Already closed.
            }
        }
    }

    private fun proxyTargetInstance(params: Map<String, String>): Any? {
        val siteKey = params["__siteKey"]
        val api = params["__api"]
        if (!siteKey.isNullOrEmpty() || !api.isNullOrEmpty()) {
            val match = instancesSnapshot().firstOrNull { (key, _) ->
                val segments = key.split('|')
                // key = jarPath|length|mtime|api|ext|siteKey; ext may
                // itself contain '|', so match api/siteKey loosely.
                (siteKey.isNullOrEmpty() || key.endsWith("|$siteKey")) &&
                    (api.isNullOrEmpty() || segments.getOrNull(3) == api)
            }
            if (match != null) return match.second
        }
        return lastUsedInstance
    }

    private fun loadersSnapshot(): List<ClassLoader> =
        synchronized(cacheLock) { loaders.values.toList() }

    /**
     * Proxy dispatch (v0.28.7, FongMi order): a siteKey parameter
     * selects a cached instance; otherwise each loaded jar's
     * static `ProxyOrigin.proxy(Map)` is tried, then each jar's
     * static `Proxy.proxy(Map)`, then the most recently used
     * instance. v0.28.6 only ever called the last instance, so
     * jars whose proxy lives in the static class (the mainstream
     * pan shape) never answered. A static proxy returning null
     * means “not mine” and the next jar is tried. Every call runs
     * with the jar loader as TCCL.
     */
    private fun invokeProxy(params: HashMap<String, String>): Any? {
        val siteKey = params["siteKey"] ?: params["__siteKey"]
        val api = params["__api"]
        if (!siteKey.isNullOrEmpty() || !api.isNullOrEmpty()) {
            val instance = proxyTargetInstance(params)
                ?: throw SpiderException(
                    "no spider instance for proxy request"
                )
            return synchronized(instance) {
                withContextClassLoader(instance.javaClass.classLoader) {
                    invokeProxyMethod(instance, params)
                }
            }
        }
        var lastError: Throwable? = null
        for (className in listOf(
            "com.github.catvod.spider.ProxyOrigin",
            "com.github.catvod.spider.Proxy"
        )) {
            for (loader in loadersSnapshot()) {
                val cls = try {
                    loader.loadClass(className)
                } catch (_: Throwable) {
                    continue
                }
                val method = cls.declaredMethods.firstOrNull {
                    it.name == "proxy" && it.parameterCount == 1 &&
                        java.lang.reflect.Modifier.isStatic(it.modifiers) &&
                        Map::class.java.isAssignableFrom(
                            it.parameterTypes[0]
                        )
                } ?: continue
                try {
                    method.isAccessible = true
                    val value = withContextClassLoader(loader) {
                        method.invoke(null, HashMap(params))
                    }
                    if (value != null) return value
                } catch (t: Throwable) {
                    lastError =
                        (t as? InvocationTargetException)
                            ?.targetException ?: t
                    Log.w(
                        TAG,
                        "static proxy $className failed: " +
                            readable(lastError)
                    )
                }
            }
        }
        val instance = lastUsedInstance
        if (instance != null) {
            return synchronized(instance) {
                withContextClassLoader(instance.javaClass.classLoader) {
                    invokeProxyMethod(instance, params)
                }
            }
        }
        if (lastError != null) throw SpiderException(readable(lastError))
        throw SpiderException("no spider instance for proxy request")
    }

    private fun invokeProxyMethod(
        instance: Any,
        params: HashMap<String, String>
    ): Any? {
        val candidates = findMethods(instance.javaClass, "proxy")
        val method = candidates.firstOrNull { it.parameterCount == 1 }
            ?: candidates.firstOrNull { it.parameterCount == 0 }
            ?: throw SpiderException(
                "spider 类 ${instance.javaClass.name} 没有 proxy/localProxy 方法"
            )
        method.isAccessible = true
        return try {
            if (method.parameterCount == 1) {
                method.invoke(instance, params)
            } else {
                method.invoke(instance)
            }
        } catch (e: InvocationTargetException) {
            throw SpiderException(readable(e.targetException ?: e))
        }
    }

    private fun readUntilHeaderEnd(input: InputStream): ByteArray {
        val out = ByteArrayOutputStream()
        var matched = 0
        val terminator = byteArrayOf(13, 10, 13, 10)
        while (out.size() < 64 * 1024) {
            val byte = input.read()
            if (byte < 0) break
            out.write(byte)
            matched = if (byte.toByte() == terminator[matched]) {
                matched + 1
            } else if (byte.toByte() == terminator[0]) {
                1
            } else {
                0
            }
            if (matched == terminator.size) break
        }
        return out.toByteArray()
    }

    /**
     * Write a proxy reply, streaming stream bodies in 64 KiB
     * chunks (chunked transfer encoding) and honouring a single
     * Range when the spider returned a plain 200 without its own
     * Content-Range. Never materialises the whole body.
     */
    private fun writeProxyResponse(
        socket: Socket,
        parts: ProxyParts,
        rangeHeader: String? = null
    ) {
        var code = parts.code
        var contentRange: String? = null
        var skipBytes = 0L
        var limitBytes = -1L
        val spiderSliced = parts.headers.keys.any {
            it.equals("Content-Range", ignoreCase = true)
        }
        val range = if (code == 200 && !spiderSliced) {
            parseSingleRange(rangeHeader, parts.bodyBytes?.size?.toLong())
        } else {
            null
        }
        if (range != null) {
            code = 206
            skipBytes = range.first
            limitBytes = if (range.second >= 0) {
                range.second - range.first + 1
            } else {
                -1
            }
            val total = parts.bodyBytes?.size?.toString() ?: "*"
            val endText = if (range.second >= 0) {
                range.second.toString()
            } else {
                (parts.bodyBytes?.let { it.size - 1 }?.toString() ?: "*")
            }
            contentRange = "bytes ${range.first}-$endText/$total"
        }
        val reason = when (code) {
            200 -> "OK"
            206 -> "Partial Content"
            302 -> "Found"
            404 -> "Not Found"
            416 -> "Range Not Satisfiable"
            500 -> "Internal Server Error"
            else -> "Status"
        }
        val bytesBody = parts.bodyBytes
        val knownLength: Long? = when {
            bytesBody != null -> {
                val available = bytesBody.size - skipBytes
                if (limitBytes >= 0) minOf(limitBytes, available) else available
            }
            // Stream bodies: length is never trusted (the spider
            // stream may end before a Range end), always chunked.
            else -> null
        }
        val head = StringBuilder()
            .append("HTTP/1.1 $code $reason\r\n")
            .append("Content-Type: ${parts.contentType}\r\n")
            .append("Accept-Ranges: bytes\r\n")
        if (contentRange != null) {
            head.append("Content-Range: $contentRange\r\n")
        }
        if (knownLength != null) {
            head.append("Content-Length: $knownLength\r\n")
        } else {
            head.append("Transfer-Encoding: chunked\r\n")
        }
        head.append("Connection: close\r\n")
        for ((name, value) in parts.headers) {
            if (name.equals("Content-Length", true) ||
                name.equals("Content-Type", true) ||
                name.equals("Connection", true) ||
                name.equals("Transfer-Encoding", true) ||
                (contentRange != null &&
                    name.equals("Content-Range", true))
            ) {
                continue
            }
            // Header injection guard: spider-supplied names/values
            // must not smuggle extra response headers.
            if (name.any { it == '\r' || it == '\n' || it == ':' } ||
                value.any { it == '\r' || it == '\n' }
            ) {
                continue
            }
            head.append("$name: $value\r\n")
        }
        head.append("\r\n")
        val output = socket.getOutputStream()
        output.write(head.toString().toByteArray(Charsets.UTF_8))
        val chunked = knownLength == null
        fun writeChunk(buf: ByteArray, off: Int, len: Int) {
            if (len <= 0) return
            if (chunked) {
                output.write(
                    (len.toString(16) + "\r\n").toByteArray(Charsets.UTF_8)
                )
                output.write(buf, off, len)
                output.write("\r\n".toByteArray(Charsets.UTF_8))
            } else {
                output.write(buf, off, len)
            }
        }
        try {
            if (bytesBody != null) {
                val start = skipBytes.toInt().coerceIn(0, bytesBody.size)
                val len = (knownLength ?: 0).toInt()
                    .coerceIn(0, bytesBody.size - start)
                writeChunk(bytesBody, start, len)
            } else if (parts.bodyStream != null) {
                parts.bodyStream.use { stream ->
                    var toSkip = skipBytes
                    val skipBuf = ByteArray(64 * 1024)
                    while (toSkip > 0) {
                        val skipped = stream.skip(toSkip)
                        if (skipped > 0) {
                            toSkip -= skipped
                        } else {
                            val n = stream.read(
                                skipBuf, 0,
                                minOf(skipBuf.size.toLong(), toSkip).toInt()
                            )
                            if (n < 0) break
                            toSkip -= n
                        }
                    }
                    var remaining = limitBytes
                    val buf = ByteArray(64 * 1024)
                    while (remaining != 0L) {
                        val want = if (remaining > 0) {
                            minOf(buf.size.toLong(), remaining).toInt()
                        } else {
                            buf.size
                        }
                        val n = stream.read(buf, 0, want)
                        if (n < 0) break
                        writeChunk(buf, 0, n)
                        if (remaining > 0) remaining -= n
                    }
                }
            }
            if (chunked) output.write("0\r\n\r\n".toByteArray(Charsets.UTF_8))
            output.flush()
        } catch (t: Throwable) {
            // Client went away mid-download / spider stream broke:
            // closing the socket is the whole failure mode.
            Log.d(TAG, "proxy response write failed: ${t.message}")
            try {
                parts.bodyStream?.close()
            } catch (_: Throwable) {
            }
        }
    }

    /**
     * Parse `bytes=start-end` / `bytes=start-` / `bytes=-suffix`.
     * Returns (start, endInclusive or -1). Suffix ranges need a
     * known total; without one they are ignored (full body).
     * Multi-range and malformed values are ignored.
     */
    private fun parseSingleRange(
        header: String?,
        total: Long?
    ): Pair<Long, Long>? {
        val value = header?.trim()?.lowercase() ?: return null
        if (!value.startsWith("bytes=") || value.contains(',')) return null
        val spec = value.substring(6).trim()
        val dash = spec.indexOf('-')
        if (dash < 0) return null
        val startText = spec.substring(0, dash).trim()
        val endText = spec.substring(dash + 1).trim()
        if (startText.isEmpty()) {
            val suffix = endText.toLongOrNull() ?: return null
            if (suffix <= 0 || total == null || total <= 0) return null
            val start = maxOf(0L, total - suffix)
            return start to (total - 1)
        }
        val start = startText.toLongOrNull() ?: return null
        if (start < 0) return null
        if (total != null && start >= total) return null
        var end = if (endText.isEmpty()) -1L else endText.toLongOrNull()
            ?: return null
        if (end >= 0 && end < start) return null
        if (total != null && end >= total) end = total - 1
        return start to end
    }

    private fun urlDecode(text: String): String = try {
        URLDecoder.decode(text, "UTF-8")
    } catch (_: Throwable) {
        text
    }

    // ------------------------------------------------------------ errors

    /** Deepest cause, formatted readably with linkage-error hints. */
    private fun readable(t: Throwable): String {
        if (t is SpiderException) return t.message ?: "spider 错误"
        var cause: Throwable = t
        while (cause.cause != null && cause.cause !== cause) {
            cause = cause.cause!!
        }
        return when (cause) {
            is NoClassDefFoundError ->
                "缺少依赖类 ${missingClassName(cause)}" +
                    "（jar 未打包该依赖，宿主也未提供）"
            is NoSuchMethodError ->
                "jar 调用的方法不存在：${cause.message}" +
                    "（宿主兼容层未提供该签名）"
            is NoSuchFieldError ->
                "jar 访问的字段不存在：${cause.message}" +
                    "（宿主兼容层未提供该字段）"
            is ClassNotFoundException ->
                "找不到类 ${cause.message}"
            else -> {
                val message = cause.message?.takeIf { it.isNotBlank() }
                if (message != null) {
                    "${cause.javaClass.simpleName}：$message"
                } else {
                    cause.javaClass.name
                }
            }
        }
    }

    /** ART reports missing classes as `Failed resolution of: Lcom/foo/Bar;`. */
    private fun missingClassName(e: NoClassDefFoundError): String {
        val message = e.message ?: return "未知类"
        val match = Regex("""L([\w/$]+);""").find(message)
        return match?.groupValues?.get(1)?.replace('/', '.')
            ?: message.replace('/', '.')
    }
}
