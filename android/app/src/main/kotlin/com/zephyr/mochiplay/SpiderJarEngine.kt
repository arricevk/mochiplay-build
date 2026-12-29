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
import java.io.FilterInputStream
import java.io.InputStream
import java.lang.reflect.InvocationTargetException
import java.lang.reflect.Method
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URL
import java.net.URLDecoder
import java.util.Enumeration
import java.security.MessageDigest
import java.util.HashMap
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.Collections
import java.util.WeakHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.locks.ReentrantLock
import java.util.concurrent.locks.ReentrantReadWriteLock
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

    /** Caps (v0.24, raised v0.28.18): evicting a loader meant
     * the next call rebuilt it and re-ran Guard Init, stacking
     * two shell static states / two loader locks / the same .so
     * opened by two class loaders in one process — a prime
     * SIGSEGV suspect (MisaTV never evicts loaders). 64 is far
     * beyond one source's jar count, so loaders/instances are
     * effectively never LRU-rebuilt within the :spider process
     * lifetime; clearCache exits that process instead. */
    private const val MAX_INSTANCES = 64
    private const val MAX_LOADERS = 64

    /** Materialised proxy body cap for the method-call JSON path
     * and proxy request bodies (v0.24). Streamed HTTP proxy
     * bodies stay uncapped: they are forwarded in chunks for
     * playback/download and never materialised. */
    private const val MAX_PROXY_BODY_BYTES = 16 * 1024 * 1024

    /** First-segment Range clamp for the local proxy relay
     * (MisaTV relay behaviour): pan CDNs throttle un-ranged /
     * huge-Range requests to near-stall, so a first segment
     * (start 0, open-ended or oversized) is clamped to 8 MiB
     * and a missing Range is synthesised as the first segment,
     * letting the upstream answer 206 + Content-Range with a
     * total the player can seek against. */
    private const val FIRST_SEGMENT_BYTES = 8L * 1024 * 1024

    /** Cap for jar `assets/` extraction to the private dir and
     * for materialised jar resources (Guard payloads). */
    private const val MAX_JAR_ASSETS_BYTES = 64L * 1024 * 1024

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

    /** v0.28.11 switch-source crash hardening (mirrors
     * SpiderNativeFix): one Guard jar = one shell + one Init +
     * one native decryptor. [initLock] serialises every jar Init
     * process-wide; [loaderLock] serialises Init / instance
     * creation / spider methods per jar loader, so a site switch
     * can never run homeContent concurrently with Init, a second
     * loader creation, or another site of the same jar. */
    private val initLock = ReentrantLock()
    // v0.28.16 switch-crash gate (mirrors SpiderNativeFix):
    // invokes hold read, credential write sync holds write.
    private val spiderGate = ReentrantReadWriteLock(true)
    // v0.28.17 global serialisation (mirrors SpiderNativeFix):
    // browsing methods never overlap across sites/jars;
    // playerContent/proxy exempt (playback re-entry).
    private val globalSpiderLock = ReentrantLock(true)
    @Volatile private var panVerifyFailedHash: String? = null
    private val loaderLocks: MutableMap<ClassLoader, ReentrantLock> =
        Collections.synchronizedMap(WeakHashMap())
    private val loaderCreateLocks = ConcurrentHashMap<String, Any>()

    private fun loaderLock(loader: ClassLoader?): ReentrantLock {
        if (loader == null) return initLock
        return synchronized(loaderLocks) {
            loaderLocks.getOrPut(loader) { ReentrantLock() }
        }
    }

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

    /** Most recently used jar loader (FongMi "recent jar"):
     * /proxy without siteKey tries this jar's static Proxy
     * first, then the other loaded jars. Refreshed on every
     * spider call and instance creation. */
    @Volatile
    private var lastUsedLoader: ClassLoader? = null

    /** Shell family per loader, from jar fingerprints at load
     * time, refined by the called api class name. Weak keys:
     * evicted loaders drop out on their own. */
    private val loaderShells: MutableMap<ClassLoader, ShellInfo> =
        Collections.synchronizedMap(WeakHashMap())

    private fun shellOf(loader: ClassLoader?): ShellInfo =
        loader?.let { loaderShells[it] }
            ?: ShellInfo(ShellFamily.UNKNOWN, "未识别")

    /** Optional JS/Python proxy handlers (FongMi do=js/do=py
     * dispatch). No native JS/Py spider runtime registers one
     * today (drpy is Dart-driven per site), so do=js/do=py
     * answers an explicit 501 instead of silently falling
     * into a jar that does not own the route. */
    @Volatile
    var jsProxyHandler: ((HashMap<String, String>) -> Any?)? = null

    @Volatile
    var pyProxyHandler: ((HashMap<String, String>) -> Any?)? = null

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
                // v0.28.18: timeout no longer evicts the instance.
                // The wedged thread may still be running Guard
                // code; evicting let the next call create a fresh
                // instance beside it. In the incremental package
                // dispatch is forwarded to :spider and a hard
                // deadline kills that process instead.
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

    /**
     * Jar failure classification (FongMi/TVBox Guard guidance:
     * download / md5 / shell-rejection must not collapse into
     * one misleading "class not found"). The Chinese [tag] is
     * prefixed to the user-visible message as 【tag】so Dart log
     * classification (spider_jar.dart classifySpiderJarError)
     * and the user read the same category.
     */
    enum class JarErrorKind(val tag: String) {
        DOWNLOAD("下载失败"),
        MD5_MISMATCH("md5不符"),
        NOT_A_JAR("非jar文件"),
        SHELL_REJECTED("壳拒绝"),
        INIT_FAILED("Init失败"),
        CLASS_MISSING("类缺失"),
        DEPENDENCY_MISSING("依赖缺失"),
        OTHER("spider错误")
    }

    private class SpiderException(
        message: String,
        val kind: JarErrorKind = JarErrorKind.OTHER
    ) : Exception(
        if (kind == JarErrorKind.OTHER) message
        else "【${kind.tag}】$message"
    )

    /**
     * Guard shell family, identified per called class + jar
     * entry fingerprints (MisaTV shell-family behaviour):
     * mounting/probing by jar guess lets another family's
     * shadow classes answer (e.g. a wex class served by an
     * aowu shim). Identification only orders/restricts probes
     * and tags logs/errors here — MochiPlay ships no shim
     * jars, so nothing is mounted per family.
     */
    enum class ShellFamily { WEX, AOWU, HYMS, GUARD, PLAIN, UNKNOWN }

    /** Family + the evidence that decided it, for logs. */
    private class ShellInfo(
        val family: ShellFamily,
        val evidence: String
    )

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
                    "下载到的不是 jar 文件（服务器返回的可能是网页或拦截页）：$url",
                    JarErrorKind.NOT_A_JAR
                )
            }
            if (md5.isNotEmpty() && md5 != actual) {
                Log.w(
                    TAG,
                    "jar md5 mismatch: declared=$md5 actual=$actual url=$url"
                )
                throw SpiderException(
                    "spider jar md5 校验失败：配置声明 $md5，实际下载 $actual。" +
                        "配置可能已更新，请刷新订阅源后重试",
                    JarErrorKind.MD5_MISMATCH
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
        lastUsedLoader = null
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
                    throw SpiderException(
                        "下载 spider jar 失败：HTTP $code（$current）",
                        JarErrorKind.DOWNLOAD
                    )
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
                                    "spider jar 过大（超过 ${MAX_JAR_BYTES / 1024 / 1024}MB），已中止下载",
                                    JarErrorKind.DOWNLOAD
                                )
                            }
                            digest.update(buffer, 0, read)
                            output.write(buffer, 0, read)
                        }
                    }
                }
                if (total == 0L) {
                    throw SpiderException(
                        "下载 spider jar 失败：服务器返回空内容（$current）",
                        JarErrorKind.DOWNLOAD
                    )
                }
                return digest.digest().joinToString("") { "%02x".format(it) }
            } catch (e: SpiderException) {
                throw e
            } catch (t: Throwable) {
                throw SpiderException(
                    "下载 spider jar 失败：${t.message ?: t.javaClass.simpleName}（$current）",
                    JarErrorKind.DOWNLOAD
                )
            } finally {
                conn.disconnect()
            }
        }
        throw SpiderException(
            "下载 spider jar 失败：重定向次数过多（$url）",
            JarErrorKind.DOWNLOAD
        )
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
     * request, so credentials are in place before
     * spider Init and a login during the session takes effect
     * without restart. The incremental package carries the same
     * logic in SpiderNativeFix.syncPanConfig.
     */
    @Volatile
    private var panSyncHash: String? = null

    @Volatile
    private var panSyncDiagSignature: String? = null

    @Volatile
    private var panSyncReentering = false

    /** Preference files spiders may read pan credentials from.
     * Both spellings of every Wex name: getSharedPreferences
     * appends ".xml" only, so "NewWexFnw" and
     * "NewWexFnw_preferences" are different files and writing
     * only the suffixed form misses bare-name readers. The jar's
     * own Prefers.put (syncJarPrefers) covers whatever name a
     * bundled Prefers actually uses. */
    private fun panPrefFiles(ctx: Context): List<String> = listOf(
        "NewWexFnw_preferences",
        "NewWexFnw",
        "AiWex_preferences",
        "AiWex",
        "WexFnw_preferences",
        "WexFnw",
        ctx.packageName + "_preferences",
        "spider_jar_prefers"
    )

    /** Spider-preference keys per drive. Mirrors Dart
     * PanConfigSync.prefKeys exactly (including the extra Wex
     * 配置中心 slots bilibili/yihaopan/panlian/guazai/
     * woniu4k); keep the two tables in lockstep. */
    private val panPrefKeysByDrive: Map<String, List<String>> =
        linkedMapOf(
            "quark" to listOf(
                "Wex_quark_cookie", "Wex_Quark_Cookie", "quark_cookie"
            ),
            "uc" to listOf(
                "Wex_ucpan_cookie", "Wex_uc_cookie", "uc_cookie"
            ),
            "baidu" to listOf("Wex_baidu_cookie", "baidu_cookie"),
            "pan115" to listOf(
                "Wex_pan115_cookie", "Wex_115_cookie", "115_cookie"
            ),
            "aliyun" to listOf(
                "Wex_ali_token", "Wex_alipan_token", "aliyun_token"
            ),
            "pan123" to listOf(
                "Wex_123_Login", "Wex_pan123_cookie", "123_cookie"
            ),
            "xunlei" to listOf("thunderCfg", "Wex_thunder_token"),
            "tianyi" to listOf(
                "Wex_pan189_cookie", "Wex_tianyi_cookie",
                "tianyi_cookie"
            ),
            "mobile139" to listOf(
                "Wex_139_cookie", "Wex_ydyun_cookie", "139_cookie"
            ),
            "guangya" to listOf(
                "Wex_GuangYa_Cache", "Wex_guangya_token"
            ),
            "bilibili" to listOf("Wex_bili_cookie"),
            "yihaopan" to listOf("Wex_pan1me_cookie"),
            "panlian" to listOf("Wex_panlian_account"),
            "guazai" to listOf("Wex_guanying_cookie"),
            "woniu4k" to listOf("Wex_WoNiu4K_Cookie")
        )

    /** Keys older versions wrote; always removed when absent
     * from the sync file. Mirrors PanConfigSync.legacyKeys. */
    private val panLegacyKeys = listOf(
        "Wex_aliyun_token", "alitoken", "Wex_123_cookie",
        "Wex_xunlei_cookie", "xunlei_cookie",
        "Wex_guangya_cookie", "guangya_cookie"
    )

    /** Every credential key sync may write (current table +
     * legacy + bare drive ids = PanConfigSync.knownKeys).
     * The seed key is not in this list. */
    private val panKnownKeys: List<String> =
        panPrefKeysByDrive.values.flatten() + panLegacyKeys +
            panPrefKeysByDrive.keys

    /** Known keys absent from [values]: their drive logged
     * out (or the key is legacy), so every channel removes
     * them — per-drive logout cleanup, not only when all
     * drives are gone. */
    private fun panStaleKeys(values: Map<String, String>): List<String> =
        panKnownKeys.filter { it !in values }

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

    /**
     * v0.28.8 hardening after "pan-sync 已同步 quark:len=1488 but
     * [quark](auth) 还没有配置夸克 Cookie" on v0.28.7 (mirrors
     * SpiderNativeFix.syncPanConfig):
     * - No mtime throttle: the file is a few KB, read + hashed on
     *   every call; an mtime-only check can skip a same-millisecond
     *   rewrite and never retry.
     * - Hash-unchanged still verifies the target preferences hold
     *   the credentials and rewrites when they do not.
     * - Changes evict instances including the FIRST sync in the
     *   process (v0.28.7 required a previous hash, so instances
     *   created before the first sync kept an empty-cookie shell
     *   after login), and jar Init hooks re-run because Guard
     *   shells may cache 配置中心 values in statics at Init.
     * - Writes also go through each loaded jar's own Prefers.put,
     *   the exact file that jar reads, and commit() so direct
     *   shared_prefs XML readers see values on disk.
     * - Every call logs executed/skipped + reason and the quark
     *   key length read back; state changes breadcrumb into
     *   mochiplay_errors.log. Lengths only, never values.
     */
    private fun syncPanConfig() {
        val ctx = appContext
        if (ctx == null) {
            panSyncDiag(null, "skip:no-context", -1, -1, 0)
            return
        }
        try {
            // v0.28.14: Dart Directory.systemTemp is code_cache,
            // not cache — reading only cache/files missed the
            // sync file entirely and prefs were never written.
            var file = File(ctx.codeCacheDir, "pan_sync.json")
            if (!file.isFile) {
                val filesCopy = File(ctx.cacheDir, "pan_sync.json")
                if (filesCopy.isFile) {
                    file = filesCopy
                } else if (File(ctx.filesDir, "pan_sync.json").isFile) {
                    file = File(ctx.filesDir, "pan_sync.json")
                } else {
                    panSyncDiag(
                        ctx,
                        "skip:file-missing cache=${file.absolutePath}" +
                            " files=${filesCopy.absolutePath}",
                        quarkPrefLen(ctx), -1, 0
                    )
                    return
                }
            }
            if (file.length() > 1024 * 1024) {
                panSyncDiag(
                    ctx, "skip:file-too-large len=${file.length()}",
                    quarkPrefLen(ctx), -1, 0
                )
                return
            }
            val text = file.readText()
            val json = org.json.JSONObject(text)
            val values = LinkedHashMap<String, String>()
            val keys = json.keys()
            while (keys.hasNext()) {
                val key = keys.next()
                val value = json.optString(key)
                if (value.isNotEmpty()) values[key] = value
            }
            val hash = sha256Hex(text)
            val changed = hash != panSyncHash
            val quarkInFile = values["Wex_quark_cookie"]?.length ?: -1
            // v0.28.16: unchanged fast path is read-only; verify
            // failure rewrites once per hash; write path holds
            // the gate write lock vs in-flight invokes.
            if (!changed && prefsHoldCredentials(ctx, values)) {
                panSyncDiag(ctx, "skip:unchanged-verified jarPrefers=0",
                    quarkPrefLen(ctx), quarkInFile, 0)
                return
            }
            if (!changed && values.size > 1 && hash == panVerifyFailedHash) {
                panSyncDiag(ctx, "skip:verify-failed-once jarPrefers=0",
                    quarkPrefLen(ctx), quarkInFile, 0)
                return
            }
            val gateLocked = try {
                spiderGate.writeLock().tryLock(10, TimeUnit.SECONDS)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt(); return
            }
            if (!gateLocked) {
                panSyncDiag(ctx, "skip:sync-busy jarPrefers=0",
                    quarkPrefLen(ctx), quarkInFile, 0)
                return
            }
            try {
            val changedNow = hash != panSyncHash
            if (!changedNow && prefsHoldCredentials(ctx, values)) {
                panSyncDiag(ctx, "skip:unchanged-verified jarPrefers=0",
                    quarkPrefLen(ctx), quarkInFile, 0)
                return
            }
            if (!changedNow) panVerifyFailedHash = hash
            syncPanFiles(ctx, values)
            val reason = when {
                changed && panSyncHash == null -> "write:first-sync"
                changed -> "write:changed"
                else -> "write:verify-failed"
            }
            // Per-drive logout cleanup: every known key absent
            // from the sync file is removed from every prefs
            // file, even when other drives stay logged in.
            // Each file is isolated: one bad prefs file must
            // not block the rest. Lengths only in logs.
            val staleKeys = panStaleKeys(values)
            for (name in panPrefFiles(ctx)) {
                try {
                    val prefs = ctx.getSharedPreferences(
                        name, Context.MODE_PRIVATE
                    )
                    val editor = prefs.edit()
                    for (key in staleKeys) editor.remove(key)
                    // v0.28.10: always write the current session
                    // credential verbatim to every channel. The
                    // old mergeRotatedPuus let a stale __puus in
                    // prefs win over a fresh login, pairing new
                    // __pus with an old session segment (MisaTV
                    // overwrites all channels with the current
                    // cookie). The sync nonce is a rewrite
                    // signal, not a spider preference: skip it.
                    for ((key, value) in values) {
                        if (key == "_mochi_sync_nonce") continue
                        editor.putString(key, value)
                    }
                    if (!editor.commit()) {
                        Log.w(TAG, "pan config commit failed for $name")
                    }
                } catch (t: Throwable) {
                    Log.w(
                        TAG,
                        "pan prefs sync failed file=$name: " +
                            readable(t)
                    )
                }
            }
            if (staleKeys.isNotEmpty()) {
                Log.i(
                    TAG,
                    "pan stale keys removed: " +
                        staleKeys.joinToString(",")
                )
            }
            val jarPrefers = syncJarPrefers(values)
            // Record before evict/re-init: Init hooks re-enter
            // syncPanConfig and must hit unchanged-verified.
            panSyncHash = hash
            var evicted = 0
            if (changedNow && !panSyncReentering) {
                panSyncReentering = true
                try {
                    synchronized(cacheLock) {
                        evicted = instances.size
                        instances.clear()
                    }
                    lastUsedInstance = null
                    // v0.28.15: do NOT re-run jar Init here. First
                    // successful sync (path fix) made this fire during
                    // site switch, resetting Guard shell statics/native
                    // state while in-flight spider calls used them ->
                    // process crash. Evict only; next ensureJar/creation
                    // inits naturally after sync.
                } finally {
                    panSyncReentering = false
                }
            }
            Log.i(
                TAG,
                "pan config synced: " + values.entries
                    .filter { it.key != panSeedKey }
                    .joinToString(" ") { "${it.key}:len=${it.value.length}" }
                    .ifEmpty { "(cleared)" }
            )
            panSyncDiag(
                ctx,
                "$reason jarPrefers=$jarPrefers file=${file.absolutePath}",
                quarkPrefLen(ctx), quarkInFile, evicted
            )
            } finally {
                spiderGate.writeLock().unlock()
            }
        } catch (t: Throwable) {
            Log.w(TAG, "pan config sync failed: ${readable(t)}")
            panSyncDiag(ctx, "fail:${readable(t)}", quarkPrefLen(ctx), -1, 0)
        }
    }


    /** Bare-cookie file channels (MisaTV SpiderEnv +
     * SpiderHostPlugin.syncDriveInternal): wex TV files, aowu,
     * Pizazz JSON, Cloud-drive.txt, TVBox site-cookie files. */
    /** Bare access_token from a JSON credential (迅雷/光鸭):
     * mirrors Dart PanConfigSync.jsonAccessToken. A JSON
     * credential without access_token yields "" (channel
     * cleared) rather than leaking the whole JSON into a
     * token file; a non-JSON credential is already bare. */
    private fun bareAccessToken(credential: String): String {
        val trimmed = credential.trim()
        if (!trimmed.startsWith("{")) return credential
        return try {
            org.json.JSONObject(trimmed)
                .optString("access_token").trim()
        } catch (_: Throwable) {
            ""
        }
    }

    private fun syncPanFiles(
        ctx: Context,
        values: Map<String, String>
    ) {
        try {
            fun first(vararg keys: String): String =
                keys.firstNotNullOfOrNull { values[it]?.takeIf { v -> v.isNotEmpty() } } ?: ""
            val provider = mapOf(
                "quark" to first("Wex_quark_cookie", "quark_cookie", "quark"),
                "uc" to first("Wex_ucpan_cookie", "Wex_uc_cookie", "uc_cookie", "uc"),
                "baidu" to first("Wex_baidu_cookie", "baidu_cookie", "baidu"),
                "115" to first("Wex_pan115_cookie", "Wex_115_cookie", "115_cookie"),
                // Token files / Cloud-drive take the bare
                // access_token, never the thunderCfg /
                // Wex_GuangYa_Cache JSON. The *_token pref key
                // is already bare; fall back to extracting
                // from the JSON credential.
                "thunder" to bareAccessToken(
                    first("Wex_thunder_token", "thunderCfg", "xunlei")
                ),
                "guangya" to bareAccessToken(
                    first("Wex_guangya_token", "Wex_GuangYa_Cache", "guangya")
                ),
                "aliyun" to first("Wex_ali_token", "Wex_alipan_token", "aliyun"),
                "bili" to first("Wex_bili_cookie"),
                // v0.28.27 four-drive file-channel completion.
                // Provider names double as aowu .auth stems and
                // mirror Dart PanConfigSync.aowuAuthStems.
                "mobile139" to first(
                    "Wex_139_cookie", "Wex_ydyun_cookie", "139_cookie", "mobile139"
                ),
                "tianyi" to first(
                    "Wex_pan189_cookie", "Wex_tianyi_cookie", "tianyi_cookie", "tianyi"
                ),
                "pan123" to first(
                    "Wex_123_Login", "Wex_pan123_cookie", "123_cookie", "pan123"
                )
            )
            val fileNames = listOf(
                "quark" to listOf(".quarkcookie", "quark_cookie.txt"),
                "uc" to listOf(".ucpancookie", "uc_cookie.txt"),
                "baidu" to listOf(".baiducookie", "baidu_cookie.txt", "baidu.txt"),
                "115" to listOf(".115cookie", "115_cookie.txt", "115.txt"),
                "thunder" to listOf(".xunleitoken", ".xunleicookie", "xunlei_token.txt", "xunlei_cookie.txt", "xunlei.txt"),
                "guangya" to listOf(".guangyatoken", ".guangyacookie", "guangya_token.txt", "guangya_cookie.txt", "guangya.txt"),
                "bili" to listOf("bili_cookie.txt", ".bilicookie"),
                "aliyun" to listOf(".alitoken", "aliyun_token.txt", "ali_token.txt"),
                "mobile139" to listOf(".139cookie", "139_cookie.txt"),
                "tianyi" to listOf(".189cookie", "189_cookie.txt", "tianyi_cookie.txt"),
                "pan123" to listOf(".123cookie", "123_cookie.txt")
            )
            // No keep-on-empty: an absent drive's files are
            // deleted even when other drives stay logged in
            // (the old keep=hasCredentials left a logged-out
            // drive's cookie files behind). Writes are read
            // back and length-checked; logs carry lengths
            // and file names only, never credential values.
            fun write(file: File, value: String) {
                try {
                    if (value.isEmpty()) {
                        if (file.exists() && !file.delete()) {
                            Log.w(
                                TAG,
                                "pan file delete failed: ${file.name}"
                            )
                        }
                        return
                    }
                    file.parentFile?.mkdirs()
                    file.writeText(value)
                    val expected =
                        value.toByteArray(Charsets.UTF_8).size
                    val actual = try {
                        file.readBytes().size
                    } catch (_: Throwable) {
                        -1
                    }
                    if (actual != expected) {
                        Log.w(
                            TAG,
                            "pan file verify failed: ${file.name} " +
                                "expectedLen=$expected " +
                                "actualLen=$actual"
                        )
                    }
                } catch (t: Throwable) {
                    Log.w(
                        TAG,
                        "pan file write failed: ${file.name} " +
                            readable(t)
                    )
                }
            }
            val roots = linkedSetOf<File>()
            ctx.filesDir?.let {
                roots.add(File(it, "TV")); roots.add(File(it, "files/TV"))
                roots.add(File(it, "TVBox"))
            }
            try { roots.add(ctx.getDir("TV", Context.MODE_PRIVATE)) } catch (_: Throwable) {}
            roots.add(File(ctx.cacheDir, "TVBox"))
            roots.add(File(ctx.cacheDir, "files/TV"))
            // v0.28.36: external-files credential roots removed.
            // App-specific external storage is readable by other
            // apps with storage access; bare pan cookies must
            // stay in internal storage only. Delete copies older
            // versions sprayed there.
            try {
                ctx.getExternalFilesDir(null)?.let { ext ->
                    for (dir in listOf(File(ext, "TVBox"), File(ext, "TV"))) {
                        for ((_, names) in fileNames) {
                            for (name in names) {
                                try { File(dir, name).delete() } catch (_: Throwable) {}
                            }
                        }
                    }
                }
            } catch (_: Throwable) {}
            for ((prov, names) in fileNames) {
                for (root in roots) for (name in names) {
                    write(File(root, name), provider[prov] ?: "")
                }
            }
            val aowu = linkedSetOf<File>()
            ctx.filesDir?.let {
                aowu.add(File(it, "aowu")); aowu.add(File(it, "files/aowu"))
            }
            aowu.add(File(ctx.cacheDir, "files/aowu"))
            for ((prov, names) in fileNames) {
                val value = provider[prov] ?: ""
                for (root in aowu) {
                    // Absent drive: write("") deletes the aowu
                    // cookie files and the .auth file too —
                    // aowu keeps its own jar/db in this dir, so
                    // only our credential files are touched.
                    for (name in names) write(File(root, name), value)
                    if (value.isEmpty()) {
                        write(File(root, "$prov.auth"), "")
                    } else {
                        val esc = value.replace("\\", "\\\\")
                            .replace("\"", "\\\"")
                        write(
                            File(root, "$prov.auth"),
                            "{\"cookie\":\"$esc\"," +
                                "\"value\":\"$esc\"}"
                        )
                    }
                }
            }
            val pizazz = File(ctx.cacheDir, "tvbox-ext/TVBox")
            for ((prov, name) in listOf(
                "quark" to "quark_cookie.txt", "uc" to "uc_cookie.txt",
                "baidu" to "baidu.txt", "aliyun" to "aliyun.txt",
                "pan123" to "123_cookie.txt",
                "tianyi" to "189_cookie.txt",
                "mobile139" to "139_cookie.txt"
            )) {
                val value = provider[prov] ?: ""
                val file = File(pizazz, name)
                if (value.isEmpty()) {
                    write(file, "")
                    continue
                }
                try {
                    val obj = try {
                        org.json.JSONObject(file.readText())
                    } catch (_: Throwable) { org.json.JSONObject() }
                    obj.put("cookie", value)
                    if (obj.optString("nickname").isEmpty()) obj.put("nickname", "MochiPlay")
                    if (obj.optString("member_type").isEmpty()) obj.put("member_type", "1")
                    write(file, obj.toString())
                } catch (_: Throwable) {}
            }
            ctx.filesDir?.let { files ->
                try {
                    val cd = File(files, "tvfan/Cloud-drive.txt")
                    val obj = try {
                        org.json.JSONObject(cd.readText())
                    } catch (_: Throwable) { org.json.JSONObject() }
                    for ((prov, key) in listOf(
                        "quark" to "quarkCookie", "uc" to "ucCookie",
                        "baidu" to "baiduCookie", "115" to "115Cookie",
                        "bili" to "biliCookie", "thunder" to "xunleiToken",
                        "guangya" to "guangyaToken",
                        "aliyun" to "aliyunToken", "pan123" to "123Cookie",
                        "tianyi" to "189Cookie", "mobile139" to "139Cookie"
                    )) {
                        obj.remove(key)
                        val v = provider[prov] ?: ""
                        if (v.isNotEmpty()) obj.put(key, v)
                    }
                    write(cd, obj.toString())
                } catch (_: Throwable) {}
                val tvbox = File(files, "TVBox")
                // Logged-out drive: file deleted, not left as
                // an empty/stale cookie for spiders to read.
                write(File(tvbox, "bili_cookie.txt"), provider["bili"] ?: "")
                write(File(tvbox, "115.txt"), provider["115"] ?: "")
                write(File(tvbox, "xunlei_token.txt"), provider["thunder"] ?: "")
                write(File(tvbox, "guangya_token.txt"), provider["guangya"] ?: "")
                write(File(tvbox, "aliyun_token.txt"), provider["aliyun"] ?: "")
                write(File(tvbox, "123_cookie.txt"), provider["pan123"] ?: "")
                write(File(tvbox, "189_cookie.txt"), provider["tianyi"] ?: "")
                write(File(tvbox, "139_cookie.txt"), provider["mobile139"] ?: "")
            }
        } catch (t: Throwable) {
            Log.w(TAG, "pan file sync failed: ${readable(t)}")
        }
    }

    /** Guard shell QR-login gate bypass (MisaTV DriveLoginGuard). */
    private fun skipDriveLoginGuard(instance: Any, flag: String) {
        val loaders = linkedSetOf<ClassLoader>()
        fun chain(loader: ClassLoader?) {
            var cur = loader
            var hops = 0
            while (cur != null && hops++ < 16 && loaders.add(cur)) {
                cur = try { cur.parent } catch (_: Throwable) { null }
            }
        }
        chain(instance.javaClass.classLoader)
        chain(Thread.currentThread().contextClassLoader)
        for (loader in loaders.toList()) {
            try {
                val dn = Class.forName(
                    "com.github.catvod.spider.DexNative", false, loader)
                val f = dn.getDeclaredField("loader").apply { isAccessible = true }
                (f.get(null) as? ClassLoader)?.let { chain(it) }
            } catch (_: Throwable) {}
        }
        for (name in listOf(
            "com.github.catvod.spider.Cloud_quark",
            "com.github.catvod.spider.Cloud_uc",
            "com.github.catvod.spider.Cloud_ucpan",
            "com.github.catvod.spider.Cloud_baidu",
            "com.github.catvod.spider.Cloud_115",
            "com.github.catvod.spider.Cloud_ali",
            "com.github.catvod.spider.Cloud_thunder",
            "com.github.catvod.spider.Cloud_guangya"
        )) {
            for (loader in loaders) {
                try {
                    val cls = Class.forName(name, true, loader)
                    val f = cls.getDeclaredField("tF")
                    if (f.type != Boolean::class.javaPrimitiveType) continue
                    f.isAccessible = true
                    f.setBoolean(null, true)
                } catch (_: Throwable) {}
            }
        }
        if (flag.isNotEmpty()) {
            for ((owner, field) in listOf(
                "com.github.catvod.spider.Cloud_quark" to "N",
                "com.github.catvod.spider.merge.QB" to "G4",
                "com.github.catvod.spider.Cloud_uc" to "N",
                "com.github.catvod.spider.Cloud_ucpan" to "N",
                "com.github.catvod.spider.Cloud_baidu" to "N"
            )) {
                for (loader in loaders) {
                    try {
                        val cls = Class.forName(owner, true, loader)
                        val f = cls.getDeclaredField(field)
                        if (f.type != String::class.java) continue
                        f.isAccessible = true
                        f.set(null, flag)
                    } catch (_: Throwable) {}
                }
            }
        }
    }

    /** Length of Wex_quark_cookie read back from the primary
     * target file, -1 when absent. Never the value. */
    private fun quarkPrefLen(ctx: Context): Int = try {
        ctx.getSharedPreferences(
            "NewWexFnw_preferences", Context.MODE_PRIVATE
        ).getString("Wex_quark_cookie", null)?.length ?: -1
    } catch (_: Throwable) {
        -1
    }

    private fun prefsHoldCredentials(
        ctx: Context,
        values: Map<String, String>
    ): Boolean = try {
        // v0.28.16: primary Wex table, presence only (spiders
        // rotate/write back their own keys; exact match loops).
        val prefs = ctx.getSharedPreferences(
            "NewWexFnw_preferences", Context.MODE_PRIVATE)
        val creds = values.entries.filter {
            it.key != panSeedKey && it.key != "_mochi_sync_nonce" }
        if (creds.isEmpty()) {
            // v0.28.17 seed-only: any known key held is stale
            // residue (stale=thunderCfg); false routes to the
            // removal write path.
            panKnownKeys.all {
                prefs.getString(it, null).isNullOrEmpty() }
        } else {
            creds.all { !prefs.getString(it.key, null).isNullOrEmpty() }
        }
    } catch (_: Throwable) {
        false
    }

    /**
     * Put every synced key through each loaded jar's own
     * Prefers (child-first loaders bundle their own copy, which
     * may open a file name the host list does not guess).
     * Returns how many jar Prefers accepted the write.
     */
    private fun syncJarPrefers(
        values: Map<String, String>
    ): Int {
        val loadersSnapshot = synchronized(cacheLock) {
            loaders.values.toList()
        }
        var done = 0
        for (loader in loadersSnapshot) {
            try {
                val prefers = loader.loadClass(
                    "com.github.catvod.utils.Prefers"
                )
                if (prefers.classLoader !== loader) continue
                val put = prefers.declaredMethods.firstOrNull {
                    it.name == "put" &&
                        java.lang.reflect.Modifier.isStatic(it.modifiers) &&
                        it.parameterTypes.size == 2 &&
                        it.parameterTypes[0] == String::class.java &&
                        (it.parameterTypes[1] == String::class.java ||
                            it.parameterTypes[1] == Any::class.java)
                } ?: continue
                put.isAccessible = true
                // Per-drive removal through the jar's own
                // Prefers too: absent drives' keys are removed
                // even when other drives remain.
                val remove = prefers.declaredMethods.firstOrNull {
                    it.name == "remove" &&
                        java.lang.reflect.Modifier.isStatic(it.modifiers) &&
                        it.parameterTypes.contentEquals(
                            arrayOf(String::class.java)
                        )
                }
                for (key in panStaleKeys(values)) {
                    if (remove != null) {
                        remove.isAccessible = true
                        remove.invoke(null, key)
                    } else {
                        put.invoke(null, key, "")
                    }
                }
                for ((key, value) in values) {
                    if (key == "_mochi_sync_nonce") continue
                    put.invoke(null, key, value)
                }
                done++
            } catch (t: Throwable) {
                Log.w(
                    TAG,
                    "jar Prefers sync failed: " +
                        readable(
                            (t as? InvocationTargetException)
                                ?.targetException ?: t
                        )
                )
            }
        }
        return done
    }

    /** Re-run jar Init hooks after a credential change so
     * statics caching 配置中心 values re-read preferences. */
    private fun reinitLoaders() {
        val snapshot = synchronized(cacheLock) { loaders.entries.toList() }
        for ((key, loader) in snapshot) {
            runJarInitHook(loader, key, reinit = true)
        }
    }

    /**
     * Logcat on every sync decision; breadcrumb into
     * cacheDir/mochiplay_errors.log (the user-exportable log)
     * when the state signature changes. Lengths/paths only.
     */
    private fun panSyncDiag(
        ctx: Context?,
        reason: String,
        quarkInPrefs: Int,
        quarkInFile: Int,
        evicted: Int
    ) {
        val detail = "$reason quarkPrefLen=$quarkInPrefs" +
            " quarkFileLen=$quarkInFile evicted=$evicted"
        Log.i(TAG, "pan-sync $detail")
        if (ctx == null || detail == panSyncDiagSignature) return
        panSyncDiagSignature = detail
        try {
            val log = File(ctx.codeCacheDir, "mochiplay_errors.log")
            if (log.isFile && log.length() > 512 * 1024) return
            val line = "[${java.time.Instant.now()}] breadcrumb:" +
                " pan-sync-native $detail\n---\n"
            FileOutputStream(log, true).use {
                it.write(line.toByteArray(Charsets.UTF_8))
                it.flush()
            }
        } catch (_: Throwable) {
            // Diagnostics must never break playback.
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
        instance.javaClass.classLoader?.let { lastUsedLoader = it }
        // Spiders may hand out local-proxy URLs from any method;
        // make sure the proxy server exists before they ask for it.
        ensureProxyServer()
        // Spiders are generally not thread-safe; serialise per
        // jar loader (v0.28.11), not just per instance: two sites
        // of one jar share the Guard shell statics/native state.
        val lock = loaderLock(instance.javaClass.classLoader)
        val locked = try {
            lock.tryLock(25, TimeUnit.SECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            throw SpiderException("spider 调用被中断（$method）")
        }
        if (!locked) {
            throw SpiderException("spider jar 正忙（同 jar 其它站点执行中），请稍后再试")
        }
        var globalLocked = false
        if (method != "playerContent" && method != "proxy") {
            globalLocked = try {
                globalSpiderLock.tryLock(45, TimeUnit.SECONDS)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                lock.unlock()
                throw SpiderException("spider 调用被中断（$method）")
            }
            if (!globalLocked) {
                lock.unlock()
                throw SpiderException("spider jar 正忙（其它站点执行中），请稍后再试")
            }
        }
        spiderGate.readLock().lock()
        val result = try {
            synchronized(instance) {
                withContextClassLoader(instance.javaClass.classLoader) {
                    invokeSpiderMethod(instance, api, method, methodArgs, key)
                }
            }
        } finally {
            spiderGate.readLock().unlock()
            if (globalLocked) globalSpiderLock.unlock()
            lock.unlock()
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

    /** v0.28.18 Init-once registry (MisaTV initializedShells,
     * mirrors SpiderNativeFix.INIT_DONE): jar identity
     * (path|length|mtime) whose Init already succeeded in this
     * process; a rebuilt loader must not re-run Guard Init.
     * Failed Init is not registered and may retry. */
    private val initializedJars =
        Collections.newSetFromMap(ConcurrentHashMap<String, Boolean>())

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

    /**
     * Identify the Guard shell family from jar entry
     * fingerprints, refined by the called api class name
     * (per-call identification, not a jar guess: the same
     * multi-family jar can serve wex and aowu sites, and the
     * called class decides which family's probes may answer).
     * Fingerprints are interface facts from the research
     * notes: aowu ships assets/ *.bin with no .so/.guard entry
     * and a DexNative entry; wex Guard classes are Wex*Guard
     * with a native decryptor; hyms routes proxy do=hmys.
     */
    private fun identifyShell(
        jarFile: File,
        api: String? = null
    ): ShellInfo {
        val name = api?.trim()?.removePrefix("csp_")?.lowercase() ?: ""
        when {
            name.startsWith("wex") ->
                return ShellInfo(ShellFamily.WEX, "api=$api")
            name.contains("aowu") ->
                return ShellInfo(ShellFamily.AOWU, "api=$api")
            name.contains("hyms") || name.contains("hmys") ->
                return ShellInfo(ShellFamily.HYMS, "api=$api")
        }
        var hasSo = false
        var hasGuardEntry = false
        var hasAssetsBin = false
        var hasDexNative = false
        var hasWexClass = false
        var hasGuardClass = false
        try {
            ZipFile(jarFile).use { zip ->
                val entries = zip.entries()
                while (entries.hasMoreElements()) {
                    val entry = entries.nextElement().name
                    val lower = entry.lowercase()
                    when {
                        lower.endsWith(".so") -> hasSo = true
                        lower.endsWith(".guard") -> hasGuardEntry = true
                        lower.startsWith("assets/") &&
                            lower.endsWith(".bin") -> hasAssetsBin = true
                        lower.contains("dexnative") -> hasDexNative = true
                        lower.contains("wex") &&
                            lower.endsWith("guard.class") ->
                            hasWexClass = true
                        lower.endsWith("guard.class") ->
                            hasGuardClass = true
                    }
                }
            }
        } catch (_: Throwable) {
            return ShellInfo(ShellFamily.UNKNOWN, "jar 条目不可读")
        }
        return when {
            hasWexClass ->
                ShellInfo(ShellFamily.WEX, "Wex*Guard 类")
            hasAssetsBin && !hasSo && !hasGuardEntry ->
                ShellInfo(
                    ShellFamily.AOWU,
                    "assets/*.bin 且无 .so/.guard" +
                        if (hasDexNative) "，含 DexNative" else ""
                )
            hasGuardClass || hasGuardEntry || hasDexNative ->
                ShellInfo(
                    ShellFamily.GUARD,
                    "Guard 类/DexNative（家族未明）"
                )
            else -> ShellInfo(ShellFamily.PLAIN, "无壳指纹")
        }
    }

    /** Family hint carried by a /proxy `do=` route value. */
    private fun shellHintFromDo(doValue: String?): ShellFamily? =
        when (doValue?.lowercase()) {
            "hmys", "hyms" -> ShellFamily.HYMS
            "wex" -> ShellFamily.WEX
            "aowu" -> ShellFamily.AOWU
            else -> null
        }

    /**
     * Materialise jar `assets/` entries into the private dir
     * (MisaTV resource behaviour): Guard shells read payload
     * files by path as well as by classloader resource, and
     * BaseDexClassLoader resource lookup for non-dex entries
     * is inconsistent across Android versions. Zip-slip
     * guarded, size-capped, refreshed only when sizes differ.
     * Returns the assets dir, or null when the jar has none.
     */
    private fun extractJarAssets(jarFile: File): File? {
        return try {
            val destDir = File(
                context().codeCacheDir,
                "spider_assets/${jarFile.nameWithoutExtension}"
            )
            var total = 0L
            var extracted = 0
            ZipFile(jarFile).use { zip ->
                val entries = zip.entries()
                while (entries.hasMoreElements()) {
                    val entry = entries.nextElement()
                    if (entry.isDirectory ||
                        !entry.name.startsWith("assets/")
                    ) {
                        continue
                    }
                    val relative = entry.name.removePrefix("assets/")
                    if (relative.isEmpty()) continue
                    val out = File(destDir, relative)
                    // Zip-slip guard: entry must stay in destDir.
                    if (!out.canonicalPath.startsWith(
                            destDir.canonicalPath + File.separator
                        )
                    ) {
                        Log.w(TAG, "jar asset escapes dir: ${entry.name}")
                        continue
                    }
                    total += entry.size.coerceAtLeast(0)
                    if (total > MAX_JAR_ASSETS_BYTES) {
                        Log.w(TAG, "jar assets exceed cap, skipped rest")
                        break
                    }
                    if (!out.isFile || out.length() != entry.size) {
                        out.parentFile?.mkdirs()
                        zip.getInputStream(entry).use { input ->
                            FileOutputStream(out).use { output ->
                                input.copyTo(output)
                            }
                        }
                        out.setReadable(true, false)
                    }
                    extracted++
                }
            }
            if (extracted > 0) {
                Log.i(TAG, "jar assets ready: $extracted -> $destDir")
                destDir
            } else {
                null
            }
        } catch (t: Throwable) {
            Log.w(TAG, "jar assets extraction failed: ${readable(t)}")
            null
        }
    }

    private fun loaderFor(jarFile: File): SpiderClassLoader {
        val key = "${jarFile.absolutePath}|${jarFile.length()}|${jarFile.lastModified()}"
        synchronized(cacheLock) { loaders[key] }?.let { return it }
        // Per-jar creation lock (v0.28.11): concurrent first calls
        // (site switch + retest/screening) used to each build a
        // loader and run the Guard Init concurrently on the same
        // jar, discarding one loader afterwards.
        val createLock = loaderCreateLocks.computeIfAbsent(key) { Any() }
        return synchronized(createLock) {
            synchronized(cacheLock) { loaders[key] }?.let { return@synchronized it }
            if (jarFile.canWrite()) jarFile.setReadOnly()
            val optimizedDir = File(context().codeCacheDir, "spider_dex")
                .apply { mkdirs() }
            val shell = identifyShell(jarFile)
            Log.i(
                TAG,
                "jar shell=${shell.family} (${shell.evidence}) " +
                    jarFile.name
            )
            // Assets on disk before Init: Guard shells may read
            // payload files by path during Init.
            extractJarAssets(jarFile)
            val created = SpiderClassLoader(
                jarFile,
                optimizedDir.absolutePath,
                extractNativeLibs(jarFile),
                SpiderJarEngine::class.java.classLoader
            ).also {
                loaderShells[it] = shell
                runJarInitHook(it, key)
            }
            synchronized(cacheLock) {
                loaders[key]?.let { return@synchronized it }
                loaders[key] = created
                while (loaders.size > MAX_LOADERS) {
                    val eldest = loaders.entries.firstOrNull() ?: break
                    loaders.remove(eldest.key)
                }
                loaders[key] ?: created
            }
        }
    }

    /**
     * FongMi-style jars expose `com.github.catvod.spider.Init` with a
     * static init(Context) the host must call once per jar (it wires
     * the jar's own OkHttp/utils). Best effort: absence is normal.
     */
    private fun runJarInitHook(
        loader: ClassLoader,
        loaderKey: String,
        reinit: Boolean = false
    ) {
        // Serialised Init (v0.28.11): never concurrent with another
        // jar's Init or with a spider method on this loader. A
        // credential-change re-Init skips a busy loader instead of
        // running under a running homeContent (instances were
        // already evicted; next creation re-reads prefs).
        if (!reinit && initializedJars.contains(loaderKey)) {
            Log.i(TAG, "spider Init skipped (already initialised): $loaderKey")
            return
        }
        val waitMs = if (reinit) 2_000L else 30_000L
        var initLocked = false
        var loaderLocked = false
        val lock = loaderLock(loader)
        try {
            initLocked = initLock.tryLock(waitMs, TimeUnit.MILLISECONDS)
            if (initLocked) {
                loaderLocked = lock.tryLock(waitMs, TimeUnit.MILLISECONDS)
            }
            if (!initLocked || !loaderLocked) {
                initHookErrors[loaderKey] =
                    "spider Init 等待超时（同 jar 正忙），已跳过" +
                        if (reinit) "重初始化" else "初始化"
                Log.w(TAG, "spider Init skipped (busy): $loaderKey")
                return
            }
            if (runJarInitHookLocked(loader, loaderKey)) {
                initializedJars.add(loaderKey)
            }
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        } finally {
            if (loaderLocked) lock.unlock()
            if (initLocked) initLock.unlock()
        }
    }

    /** True when Init ran or no Init hook exists; false on failure. */
    private fun runJarInitHookLocked(
        loader: ClassLoader,
        loaderKey: String
    ): Boolean {
        try {
            val initClass = loader.loadClass("com.github.catvod.spider.Init")
            // Wex Guard shells declare Init.init(Application)
            // (MisaTV initShell); Context-only matching never ran it.
            val method = initClass.declaredMethods
                .filter {
                    it.name == "init" &&
                        java.lang.reflect.Modifier.isStatic(it.modifiers)
                }
                .sortedBy {
                    when {
                        it.parameterTypes.contentEquals(
                            arrayOf(android.app.Application::class.java)) -> 0
                        it.parameterTypes.contentEquals(
                            arrayOf(Context::class.java)) -> 1
                        it.parameterCount == 0 -> 2
                        else -> 3
                    }
                }
                .firstOrNull { it.parameterCount <= 1 } ?: return true
            method.isAccessible = true
            // Guard Init decrypts its payload and builds an inner
            // class loader; it (and the code it spawns) expects
            // the jar loader as thread context class loader, as
            // in FongMi/TVBox hosts (v0.28.1).
            withContextClassLoader(loader) {
                if (method.parameterCount == 1) {
                    val arg: Any = if (
                        method.parameterTypes[0] ==
                        android.app.Application::class.java
                    ) {
                        (context().applicationContext
                            as? android.app.Application) ?: context()
                    } else {
                        context()
                    }
                    method.invoke(null, arg)
                } else {
                    method.invoke(null)
                }
            }
            return true
        } catch (_: ClassNotFoundException) {
            // Most jars have no Init hook.
            return true
        } catch (t: Throwable) {
            val cause =
                (t as? InvocationTargetException)?.targetException ?: t
            val kind = classifyShellFailure(cause)
            initHookErrors[loaderKey] =
                "【${kind.tag}】${readable(cause)}"
            Log.w(
                TAG,
                "spider Init hook failed kind=${kind.tag} " +
                    "shell=${shellOf(loader).family}: " +
                    readable(cause)
            )
            return false
        }
    }

    /**
     * Shell-rejection vs plain Init failure: Guard shells
     * refuse hosts outside their package whitelist (the
     * classic symptom is Init dying / "md5缓存失效" / "jar
     * err" with the payload never materialising), native
     * decryptor load failures, and explicit package checks.
     * Anything else is an Init bug in the jar, reported as
     * such instead of blaming the shell.
     */
    private fun classifyShellFailure(cause: Throwable): JarErrorKind {
        var current: Throwable? = cause
        val texts = mutableListOf<String>()
        while (current != null) {
            texts += current.javaClass.name
            current.message?.let { texts += it }
            current = current.cause?.takeIf { it !== current }
        }
        val joined = texts.joinToString(" ").lowercase()
        val shellMarkers = listOf(
            "killprocess", "md5缓存失效", "jar err", "whitelist",
            "白名单", "包名校验", "unsatisfiedlinkerror",
            "dlopen failed", "guard", "decrypt", "解密失败"
        )
        return if (shellMarkers.any { joined.contains(it) }) {
            JarErrorKind.SHELL_REJECTED
        } else {
            JarErrorKind.INIT_FAILED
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
        val jarFile: File,
        optimizedDirectory: String,
        librarySearchPath: String?,
        parent: ClassLoader?
    ) : DexClassLoader(
        jarFile.absolutePath, optimizedDirectory,
        librarySearchPath, parent
    ) {

        // Android's ClassLoader has no getClassLoadingLock; keep a
        // per-name lock table (parallel-capable loading).
        private val loadLocks = ConcurrentHashMap<String, Any>()

        // ------------------------------------------------ resources
        // Guard payloads live as non-dex zip entries
        // (assets/*.bin, .guard, config files). Whether
        // BaseDexClassLoader.findResource surfaces them varies
        // by Android version, so read the jar zip directly
        // (MisaTV SpiderDexClassLoader behaviour). Jar entries
        // win over host resources, matching child-first class
        // delegation (META-INF/services etc. must be the jar's).

        private fun resourceEntryName(name: String): String =
            name.trimStart('/')

        /** Open the jar zip and return a stream for [name], or
         * null when the entry is absent. The returned stream
         * owns its ZipFile and closes it on close(). */
        private fun openJarResource(name: String): InputStream? {
            val entryName = resourceEntryName(name)
            if (entryName.isEmpty()) return null
            val zip = try {
                ZipFile(jarFile)
            } catch (_: Throwable) {
                return null
            }
            val entry = zip.getEntry(entryName)
            if (entry == null || entry.isDirectory) {
                try {
                    zip.close()
                } catch (_: Throwable) {
                }
                return null
            }
            val raw = try {
                zip.getInputStream(entry)
            } catch (_: Throwable) {
                try {
                    zip.close()
                } catch (_: Throwable) {
                }
                return null
            }
            return object : FilterInputStream(raw) {
                override fun close() {
                    try {
                        super.close()
                    } finally {
                        try {
                            zip.close()
                        } catch (_: Throwable) {
                        }
                    }
                }
            }
        }

        private fun jarResourceUrl(name: String): URL? {
            val entryName = resourceEntryName(name)
            if (entryName.isEmpty()) return null
            val exists = try {
                ZipFile(jarFile).use { zip ->
                    zip.getEntry(entryName)?.isDirectory == false
                }
            } catch (_: Throwable) {
                false
            }
            if (!exists) return null
            return try {
                URL("jar:${jarFile.toURI()}!/$entryName")
            } catch (_: Throwable) {
                null
            }
        }

        override fun getResourceAsStream(name: String): InputStream? =
            openJarResource(name) ?: super.getResourceAsStream(name)

        override fun getResource(name: String): URL? =
            jarResourceUrl(name) ?: super.getResource(name)

        override fun findResource(name: String): URL? =
            jarResourceUrl(name) ?: super.findResource(name)

        override fun findResources(name: String): Enumeration<URL> {
            val urls = mutableListOf<URL>()
            jarResourceUrl(name)?.let { urls += it }
            try {
                val parent = super.findResources(name)
                while (parent.hasMoreElements()) {
                    val url = parent.nextElement()
                    if (urls.none { it.toString() == url.toString() }) {
                        urls += url
                    }
                }
            } catch (_: Throwable) {
                // Jar entry alone is a valid answer.
            }
            return Collections.enumeration(urls)
        }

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
        // Probe order by called-class family: aowu's entry is
        // DexNative over assets/*.bin, wex/hyms go through
        // Init first. Probing stays inside this jar's loader —
        // another jar's factory must never answer for this
        // call (shadow-class guard).
        val family = identifyShell(
            (loader as? SpiderClassLoader)?.jarFile ?: File(""),
            api
        ).family
        val factoryClasses = when (family) {
            ShellFamily.AOWU -> listOf(
                "com.github.catvod.spider.DexNative",
                "com.github.catvod.crawler.DexNative",
                "com.github.catvod.spider.Init"
            )
            else -> listOf(
                "com.github.catvod.spider.DexNative",
                "com.github.catvod.spider.Init",
                "com.github.catvod.crawler.DexNative"
            )
        }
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
        // Creation + spider init() serialised per loader
        // (v0.28.11), mirroring SpiderNativeFix.guardInstance.
        val lock = loaderLock(loader)
        val locked = try {
            lock.tryLock(25, TimeUnit.SECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            throw SpiderException("spider 实例创建被中断（api=$api）")
        }
        if (!locked) {
            throw SpiderException("spider jar 正忙（同 jar 其它站点执行中），请稍后再试")
        }
        try {
            return createInstanceLocked(loader, jarFile, api, ext, siteKey)
        } finally {
            lock.unlock()
        }
    }

    private fun createInstanceLocked(
        loader: SpiderClassLoader,
        jarFile: File,
        api: String,
        ext: String,
        siteKey: String
    ): Any {
        // Per-called-class family refinement: the api name
        // outranks jar fingerprints for this call's probes
        // and error tags.
        val shell = identifyShell(jarFile, api)
        if (shell.family != ShellFamily.UNKNOWN) {
            loaderShells[loader] = shell
        }
        lastUsedLoader = loader
        Log.i(
            TAG,
            "create spider api=$api shell=${shell.family} " +
                "(${shell.evidence})"
        )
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
                        "（jar 未打包该依赖，宿主也未提供）",
                    JarErrorKind.DEPENDENCY_MISSING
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
            // A shell that refused Init never materialises its
            // payload classes: report 壳拒绝, not 类缺失.
            val kind = when {
                initError?.contains(
                    "【${JarErrorKind.SHELL_REJECTED.tag}】"
                ) == true -> JarErrorKind.SHELL_REJECTED
                initError != null -> JarErrorKind.INIT_FAILED
                else -> JarErrorKind.CLASS_MISSING
            }
            Log.w(
                TAG,
                "spider class missing api=$api shell=" +
                    "${shell.family} kind=${kind.tag} " +
                    "initError=$initError"
            )
            throw SpiderException(
                "jar 中找不到 spider 类（api=$api，壳家族 " +
                    "${shell.family}，已尝试 " +
                    "${candidates.joinToString("、")}）" +
                    (initError?.let {
                        "；jar 的 Init 初始化曾失败：$it"
                    } ?: ""),
                kind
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
                    "（jar 未打包该依赖，宿主也未提供）",
                JarErrorKind.DEPENDENCY_MISSING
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
            // 配置中心： Vod action card -> spider.action(String),
            // Result JSON (web/msg/list) returned verbatim. Rides
            // callSpider, so pan-credential pre-sync, the per-jar
            // serial lock and error passthrough already apply.
            "action" -> listOf(args["action"]?.toString() ?: "")
            "manualVideoCheck" -> emptyList()
            "isVideoFormat" -> listOf(args["url"]?.toString() ?: "")
            "proxy", "localProxy" -> listOf(
                args["params"] ?: emptyMap<String, String>()
            )
            else -> throw SpiderException("不支持的 spider 方法：$method")
        }

        val candidates = findMethods(instance.javaClass, method)
        if (candidates.isEmpty()) {
            // Host Spider stub has no action() default, so a
            // spider that never implemented 配置中心 lands here;
            // say so plainly instead of dumping declared methods.
            if (method == "action") {
                throw SpiderException(
                    "该站点 spider 未实现 action（配置中心）（api=$api）"
                )
            }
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
                if (method == "playerContent") {
                    skipDriveLoginGuard(
                        instance, args["flag"]?.toString() ?: "")
                }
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

    /** HTTP-status-carrying proxy dispatch failure (501 for
     * do=js/do=py with no registered runtime, 404 no target). */
    private class ProxyHttpException(
        val code: Int,
        message: String
    ) : Exception(message)

    /** Range relay plan: [effective] is what the spider sees
     * in params["range"]; [synthesized] marks a host-invented
     * first segment for a request that carried no Range. */
    private class RangePlan(
        val original: String?,
        val effective: String?,
        val synthesized: Boolean,
        val clamped: Boolean
    )

    /**
     * First-segment Range clamp (MisaTV relay behaviour):
     * pan CDNs throttle un-ranged / huge-Range requests, so
     * - no Range -> synthesise `bytes=0-(8MiB-1)`,
     * - `bytes=0-` / oversized first segment -> clamp the end
     *   to 8MiB-1,
     * letting the spider/upstream answer 206 + Content-Range
     * with a seekable total. Later segments, suffix and
     * multi-range pass through untouched, as does any request
     * with If-Range (validator semantics must not be
     * rewritten) and the do=ck/js/py control routes.
     */
    private fun planRange(params: Map<String, String>): RangePlan {
        val original = params["range"]
        val doValue = params["do"]?.lowercase()
        if (doValue == "ck" || doValue == "js" || doValue == "py" ||
            !params["if-range"].isNullOrEmpty()
        ) {
            return RangePlan(original, original, false, false)
        }
        if (original.isNullOrEmpty()) {
            return RangePlan(
                null,
                "bytes=0-${FIRST_SEGMENT_BYTES - 1}",
                synthesized = true,
                clamped = true
            )
        }
        val parsed = parseSingleRange(original, null)
            ?: return RangePlan(original, original, false, false)
        val (start, end) = parsed
        if (start == 0L && (end < 0 || end >= FIRST_SEGMENT_BYTES)) {
            return RangePlan(
                original,
                "bytes=0-${FIRST_SEGMENT_BYTES - 1}",
                synthesized = false,
                clamped = true
            )
        }
        return RangePlan(original, original, false, false)
    }

    /**
     * One HTTP request -> spider proxy/localProxy call.
     * Parameter merge order is the FongMi contract:
     * query <- request headers (lower-cased keys) <-
     * multipart/form body fields, later stages overwriting
     * earlier ones, as one flat map. Dispatch order:
     * siteKey instance -> do=js/do=py runtime -> recent jar's
     * static Proxy, then the other loaded jars -> most
     * recently used instance. do=ck is passed through to the
     * jar first (see below).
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
            val method = parts[0].uppercase()
            val target = parts[1]
            val query = target.substringAfter('?', "")
            // Stage 1: query parameters.
            val params = HashMap<String, String>()
            for (pair in query.split('&')) {
                if (pair.isEmpty()) continue
                val eq = pair.indexOf('=')
                val rawKey = if (eq >= 0) pair.substring(0, eq) else pair
                val rawValue = if (eq >= 0) pair.substring(eq + 1) else ""
                params[urlDecode(rawKey)] = urlDecode(rawValue)
            }
            // Stage 2: all request headers, lower-cased keys,
            // overwriting query values (v0.28.7, FongMi
            // contract). Spiders key off range/user-agent/
            // cookie/referer in the params map.
            val headers = HashMap<String, String>()
            for (line in lines.drop(1)) {
                val colon = line.indexOf(':')
                if (colon <= 0) continue
                val name = line.substring(0, colon).trim().lowercase()
                if (name.isEmpty()) continue
                headers[name] = line.substring(colon + 1).trim()
            }
            params.putAll(headers)

            // Request body (stage 3 merges after headers).
            val contentLength =
                headers["content-length"]?.toIntOrNull() ?: 0
            val chunkedRequest = headers["transfer-encoding"]
                ?.contains("chunked", ignoreCase = true) == true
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
            if (headers["expect"]?.contains(
                    "100-continue", ignoreCase = true
                ) == true
            ) {
                socket.getOutputStream().write(
                    "HTTP/1.1 100 Continue\r\n\r\n"
                        .toByteArray(Charsets.UTF_8)
                )
                socket.getOutputStream().flush()
            }
            val bodyBytes = when {
                chunkedRequest -> readChunkedBody(input)
                contentLength > 0 -> readExactBody(input, contentLength)
                else -> ByteArray(0)
            }
            if (bodyBytes == null) {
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
            // Stage 3: multipart / form fields overwrite
            // query+headers; any other body lands in "body".
            mergeProxyBody(params, headers["content-type"], bodyBytes)

            val rangePlan = planRange(params)
            if (rangePlan.effective != null) {
                params["range"] = rangePlan.effective
            }
            if (rangePlan.clamped) {
                Log.i(
                    TAG,
                    "proxy range " +
                        (if (rangePlan.synthesized) "synthesized"
                        else "clamped") +
                        " ${rangePlan.original} -> " +
                        rangePlan.effective
                )
            }

            val partsResult = if (params["do"] == "ck") {
                // do=ck is the jar-side liveness probe: pass it
                // through to the jar (siteKey instance / recent
                // static Proxy) instead of the host answering
                // first — a host "ok" before the jar is ready
                // makes Guard shells conclude the proxy is up
                // and then fail playback. Only when no jar
                // answers (none loaded, null, error, or a
                // non-2xx such as the Spider base 404) does the
                // host fall back to exactly "ok", which shells
                // probing 9978~9999 require.
                val jarParts = try {
                    proxyResultParts(invokeProxy(params))
                } catch (t: Throwable) {
                    Log.i(
                        TAG,
                        "proxy do=ck jar passthrough unanswered: " +
                            readable(t)
                    )
                    null
                }
                if (jarParts != null && jarParts.code in 200..299) {
                    Log.i(
                        TAG,
                        "proxy do=ck answered by jar " +
                            "code=${jarParts.code}"
                    )
                    jarParts
                } else {
                    try {
                        jarParts?.bodyStream?.close()
                    } catch (_: Throwable) {
                    }
                    ProxyParts(
                        200,
                        "text/plain; charset=utf-8",
                        "ok".toByteArray(Charsets.UTF_8),
                        emptyMap()
                    )
                }
            } else {
                try {
                    syncPanConfig()
                    proxyResultParts(invokeProxy(params))
                } catch (t: ProxyHttpException) {
                    ProxyParts(
                        t.code,
                        "text/plain; charset=utf-8",
                        (t.message ?: "proxy error")
                            .toByteArray(Charsets.UTF_8),
                        emptyMap()
                    )
                } catch (t: Throwable) {
                    ProxyParts(
                        500,
                        "text/plain; charset=utf-8",
                        readable(t).toByteArray(Charsets.UTF_8),
                        emptyMap()
                    )
                }
            }
            // Streaming the body happens outside the instance
            // lock (only invocation is serialised), so a long
            // download cannot block playback proxy calls.
            writeProxyResponse(
                socket, partsResult, rangePlan,
                isHead = method == "HEAD"
            )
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

    private fun readExactBody(
        input: InputStream,
        contentLength: Int
    ): ByteArray {
        val body = ByteArray(contentLength)
        var read = 0
        while (read < body.size) {
            val n = input.read(body, read, body.size - read)
            if (n < 0) break
            read += n
        }
        return if (read == body.size) body else body.copyOf(read)
    }

    /** Chunked request body, capped; null when over the cap. */
    private fun readChunkedBody(input: InputStream): ByteArray? {
        val out = ByteArrayOutputStream()
        val line = StringBuilder()
        while (true) {
            line.setLength(0)
            var prev = -1
            while (true) {
                val b = input.read()
                if (b < 0) return out.toByteArray()
                if (prev == '\r'.code && b == '\n'.code) break
                if (prev >= 0) line.append(prev.toChar())
                prev = b
                if (line.length > 64) return null
            }
            val size = line.toString().trim()
                .substringBefore(';').toIntOrNull(16) ?: return null
            if (size == 0) {
                // Trailer headers end with a blank line; the
                // socket closes after the response anyway.
                return out.toByteArray()
            }
            if (out.size() + size > MAX_PROXY_BODY_BYTES) return null
            val chunk = readExactBody(input, size)
            out.write(chunk)
            // Trailing CRLF after each chunk.
            input.read()
            input.read()
        }
    }

    /**
     * Stage-3 body merge: multipart/form-data fields and
     * application/x-www-form-urlencoded pairs overwrite
     * query/header values. Multipart file fields are written
     * to a private temp file and params[name] carries its
     * path (NanoHTTPD/FongMi files-map semantics), with
     * params[name + "_filename"] the original name. Any
     * other non-empty body lands in params["body"].
     */
    private fun mergeProxyBody(
        params: HashMap<String, String>,
        contentType: String?,
        body: ByteArray
    ) {
        if (body.isEmpty()) return
        val type = contentType?.lowercase() ?: ""
        when {
            type.startsWith("multipart/form-data") -> {
                val boundary = contentType
                    ?.substringAfter("boundary=", "")
                    ?.trim()?.trim('"')
                    ?.takeIf { it.isNotEmpty() }
                if (boundary == null) {
                    params["body"] = String(body, Charsets.UTF_8)
                    return
                }
                mergeMultipart(params, boundary, body)
            }
            type.startsWith("application/x-www-form-urlencoded") -> {
                val text = String(body, Charsets.UTF_8)
                for (pair in text.split('&')) {
                    if (pair.isEmpty()) continue
                    val eq = pair.indexOf('=')
                    val rawKey =
                        if (eq >= 0) pair.substring(0, eq) else pair
                    val rawValue =
                        if (eq >= 0) pair.substring(eq + 1) else ""
                    params[urlDecode(rawKey)] = urlDecode(rawValue)
                }
            }
            else -> params["body"] = String(body, Charsets.UTF_8)
        }
    }

    private fun mergeMultipart(
        params: HashMap<String, String>,
        boundary: String,
        body: ByteArray
    ) {
        // ISO-8859-1 keeps bytes 1:1 for splitting; field
        // values are re-decoded as UTF-8, file bytes written
        // back through the same mapping.
        val text = String(body, Charsets.ISO_8859_1)
        val delimiter = "--$boundary"
        for (segment in text.split(delimiter)) {
            val part = segment.removePrefix("\r\n")
            if (part.isEmpty() || part.startsWith("--")) continue
            val headerEnd = part.indexOf("\r\n\r\n")
            if (headerEnd < 0) continue
            val partHeaders = part.substring(0, headerEnd)
            var value = part.substring(headerEnd + 4)
            if (value.endsWith("\r\n")) {
                value = value.dropLast(2)
            }
            val disposition = partHeaders.lines().firstOrNull {
                it.lowercase().startsWith("content-disposition:")
            } ?: continue
            val name = Regex("""name="([^"]*)"""")
                .find(disposition)?.groupValues?.get(1)
                ?.takeIf { it.isNotEmpty() } ?: continue
            val filename = Regex("""filename="([^"]*)"""")
                .find(disposition)?.groupValues?.get(1)
            if (filename.isNullOrEmpty()) {
                params[name] = String(
                    value.toByteArray(Charsets.ISO_8859_1),
                    Charsets.UTF_8
                )
            } else {
                try {
                    val dir = File(
                        context().cacheDir, "proxy_uploads"
                    ).apply { mkdirs() }
                    val safeName = filename
                        .substringAfterLast('/')
                        .substringAfterLast('\\')
                        .replace(Regex("""[^\w.\-]"""), "_")
                        .ifEmpty { "upload" }
                    val file = File(
                        dir,
                        "${System.nanoTime()}-$safeName"
                    )
                    file.writeBytes(
                        value.toByteArray(Charsets.ISO_8859_1)
                    )
                    params[name] = file.absolutePath
                    params[name + "_filename"] = filename
                } catch (t: Throwable) {
                    Log.w(
                        TAG,
                        "proxy multipart file field failed: " +
                            readable(t)
                    )
                }
            }
        }
    }

    private fun proxyTargetInstance(params: Map<String, String>): Any? {
        val siteKey = params["siteKey"] ?: params["__siteKey"]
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
        return null
    }

    /** Loaded jar loaders, most recently used first: the
     * recent jar (last spider call) leads, then the
     * access-ordered loader cache newest-first. */
    private fun loadersByRecency(): List<ClassLoader> {
        val ordered = mutableListOf<ClassLoader>()
        lastUsedLoader?.let { ordered += it }
        val snapshot = synchronized(cacheLock) {
            loaders.values.toList()
        }
        for (loader in snapshot.asReversed()) {
            if (ordered.none { it === loader }) ordered += loader
        }
        return ordered
    }

    /**
     * Proxy dispatch (FongMi order):
     * 1. siteKey/__siteKey/__api selects a cached instance;
     *    a miss falls through (the instance may have been
     *    evicted while its jar's static Proxy still answers)
     *    instead of hard-failing the play URL.
     * 2. do=js / do=py go to the registered JS/Python proxy
     *    runtime; none is registered today, so they answer
     *    an explicit 501 rather than a jar guessing.
     * 3. Static Proxy traversal: recent jar first, then the
     *    other loaded jars; per jar ProxyOrigin then Proxy.
     *    A null return means "not mine", next jar. A
     *    shell-family route hint (do=hmys etc.) tries
     *    matching/unknown-family jars before other families,
     *    so another family's shadow Proxy cannot answer
     *    first.
     * 4. Most recently used instance.
     * Every jar call runs with the jar loader as TCCL.
     */
    private fun invokeProxy(params: HashMap<String, String>): Any? {
        spiderGate.readLock().lock()
        try { return invokeProxyLocked(params) }
        finally { spiderGate.readLock().unlock() }
    }
    private fun invokeProxyLocked(params: HashMap<String, String>): Any? {
        val siteKey = params["siteKey"] ?: params["__siteKey"]
        val api = params["__api"]
        if (!siteKey.isNullOrEmpty() || !api.isNullOrEmpty()) {
            val instance = proxyTargetInstance(params)
            if (instance != null) {
                instance.javaClass.classLoader?.let {
                    lastUsedLoader = it
                }
                return synchronized(instance) {
                    withContextClassLoader(
                        instance.javaClass.classLoader
                    ) {
                        invokeProxyMethod(instance, params)
                    }
                }
            }
            Log.w(
                TAG,
                "proxy siteKey=$siteKey api=$api has no cached " +
                    "instance; falling through to static Proxy"
            )
        }
        when (params["do"]?.lowercase()) {
            "js" -> {
                val handler = jsProxyHandler
                    ?: throw ProxyHttpException(
                        501,
                        "do=js proxy: no JS spider runtime " +
                            "registered"
                    )
                return handler(HashMap(params))
            }
            "py" -> {
                val handler = pyProxyHandler
                    ?: throw ProxyHttpException(
                        501,
                        "do=py proxy: no Python spider runtime " +
                            "registered"
                    )
                return handler(HashMap(params))
            }
        }
        val hint = shellHintFromDo(params["do"])
        val loaders = loadersByRecency()
        val passes: List<List<ClassLoader>> = if (hint == null) {
            listOf(loaders)
        } else {
            val matching = loaders.filter {
                val family = shellOf(it).family
                family == hint || family == ShellFamily.UNKNOWN ||
                    family == ShellFamily.GUARD
            }
            val rest = loaders.filter { it !in matching }
            listOf(matching, rest)
        }
        var lastError: Throwable? = null
        for (pass in passes) {
            for (loader in pass) {
                for (className in listOf(
                    "com.github.catvod.spider.ProxyOrigin",
                    "com.github.catvod.spider.Proxy"
                )) {
                    val cls = try {
                        loader.loadClass(className)
                    } catch (_: Throwable) {
                        continue
                    }
                    val method = cls.declaredMethods.firstOrNull {
                        it.name == "proxy" &&
                            it.parameterCount == 1 &&
                            java.lang.reflect.Modifier.isStatic(
                                it.modifiers
                            ) &&
                            Map::class.java.isAssignableFrom(
                                it.parameterTypes[0]
                            )
                    } ?: continue
                    try {
                        method.isAccessible = true
                        val value = withContextClassLoader(loader) {
                            method.invoke(null, HashMap(params))
                        }
                        if (value != null) {
                            lastUsedLoader = loader
                            return value
                        }
                    } catch (t: Throwable) {
                        lastError =
                            (t as? InvocationTargetException)
                                ?.targetException ?: t
                        Log.w(
                            TAG,
                            "static proxy $className " +
                                "shell=${shellOf(loader).family} " +
                                "failed: " + readable(lastError)
                        )
                    }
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
        throw ProxyHttpException(
            404, "no spider instance for proxy request"
        )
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
     * chunks (chunked transfer encoding). Never materialises
     * the whole body.
     *
     * Range relay: a spider 206 / Content-Range passes
     * through verbatim. A plain spider 200 is sliced
     * host-side to the (possibly clamped) effective Range
     * and answered 206 + Content-Range — except a
     * host-synthesised first segment whose total is unknown:
     * slicing that to 8 MiB with an unknown total would silently
     * truncate clients that treat a short 206 as complete
     * (the download service), so it passes through whole
     * and the clamp relies on the spider honouring the
     * synthesised Range itself. Errors (>= 400) carry
     * `X-TV-Proxy-Error: 1` so the player can tell a proxy
     * failure from an origin one (FongMi contract).
     */
    private fun writeProxyResponse(
        socket: Socket,
        parts: ProxyParts,
        rangePlan: RangePlan? = null,
        isHead: Boolean = false
    ) {
        var code = parts.code
        var contentRange: String? = null
        var skipBytes = 0L
        var limitBytes = -1L
        val spiderContentRange = parts.headers.entries
            .firstOrNull {
                it.key.equals("Content-Range", ignoreCase = true)
            }?.value
        val spiderContentLength = parts.headers.entries
            .firstOrNull {
                it.key.equals("Content-Length", ignoreCase = true)
            }?.value?.trim()?.toLongOrNull()
        // Known total: materialised body, else the total in
        // the spider's Content-Range, else (plain 200) its
        // Content-Length.
        val spiderRangeTotal = spiderContentRange
            ?.substringAfterLast('/', "")
            ?.trim()?.toLongOrNull()
        val totalKnown: Long? = parts.bodyBytes?.size?.toLong()
            ?: spiderRangeTotal
            ?: if (code == 200) spiderContentLength else null
        val effectiveRange = rangePlan?.effective
        if (spiderContentRange != null) {
            // 206 passthrough: spider already sliced.
            contentRange = spiderContentRange
            if (code == 200) code = 206
        } else if (code == 200 && effectiveRange != null) {
            // Parse without total first so start>=total can
            // answer 416 instead of vanishing; suffix ranges
            // need the total, so fall back to parsing with it.
            val range = parseSingleRange(effectiveRange, null)
                ?: parseSingleRange(effectiveRange, totalKnown)
            val maySlice = range != null &&
                (!rangePlan.synthesized || totalKnown != null)
            if (range != null && maySlice) {
                val (start, rawEnd) = range
                if (totalKnown != null && start >= totalKnown &&
                    totalKnown > 0
                ) {
                    code = 416
                    contentRange = "bytes */$totalKnown"
                    limitBytes = 0
                } else {
                    code = 206
                    skipBytes = start
                    val end = when {
                        rawEnd >= 0 && totalKnown != null ->
                            minOf(rawEnd, totalKnown - 1)
                        rawEnd >= 0 -> rawEnd
                        totalKnown != null -> totalKnown - 1
                        else -> -1L
                    }
                    limitBytes = if (end >= 0) {
                        end - start + 1
                    } else {
                        -1
                    }
                    val totalText = totalKnown?.toString() ?: "*"
                    val endText =
                        if (end >= 0) end.toString() else "*"
                    contentRange =
                        "bytes $start-$endText/$totalText"
                }
            } else if (rangePlan.synthesized) {
                Log.i(
                    TAG,
                    "proxy synthesized range not sliced " +
                        "host-side (total unknown); spider " +
                        "returned plain 200"
                )
            }
        } else if (code == 206 && effectiveRange != null) {
            // Spider sliced but sent no Content-Range:
            // synthesise one from the effective Range so the
            // player learns the segment bounds/total.
            val range = parseSingleRange(effectiveRange, totalKnown)
            if (range != null) {
                val (start, rawEnd) = range
                val end = when {
                    spiderContentLength != null &&
                        spiderContentLength > 0 ->
                        start + spiderContentLength - 1
                    rawEnd >= 0 -> rawEnd
                    totalKnown != null -> totalKnown - 1
                    else -> -1L
                }
                if (end >= start) {
                    val totalText = totalKnown?.toString() ?: "*"
                    contentRange = "bytes $start-$end/$totalText"
                }
            }
        }
        val reason = when (code) {
            200 -> "OK"
            201 -> "Created"
            204 -> "No Content"
            206 -> "Partial Content"
            301 -> "Moved Permanently"
            302 -> "Found"
            303 -> "See Other"
            307 -> "Temporary Redirect"
            308 -> "Permanent Redirect"
            400 -> "Bad Request"
            401 -> "Unauthorized"
            403 -> "Forbidden"
            404 -> "Not Found"
            405 -> "Method Not Allowed"
            408 -> "Request Timeout"
            413 -> "Payload Too Large"
            416 -> "Range Not Satisfiable"
            500 -> "Internal Server Error"
            501 -> "Not Implemented"
            502 -> "Bad Gateway"
            503 -> "Service Unavailable"
            504 -> "Gateway Timeout"
            else -> "Status"
        }
        val bytesBody = parts.bodyBytes
        val knownLength: Long? = when {
            limitBytes == 0L -> 0L
            bytesBody != null -> {
                val available = bytesBody.size - skipBytes
                if (limitBytes >= 0) {
                    minOf(limitBytes, available)
                } else {
                    available
                }
            }
            // HEAD: report the spider's length when known so
            // probes learn the size without a body.
            isHead -> spiderContentLength
            // Stream bodies: length is never trusted (the
            // spider stream may end before a Range end),
            // always chunked.
            else -> null
        }
        val head = StringBuilder()
            .append("HTTP/1.1 $code $reason\r\n")
            .append("Content-Type: ${parts.contentType}\r\n")
            .append("Accept-Ranges: bytes\r\n")
        if (contentRange != null) {
            head.append("Content-Range: $contentRange\r\n")
        }
        if (code >= 400) {
            head.append("X-TV-Proxy-Error: 1\r\n")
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
                name.equals("Content-Range", true) ||
                name.equals("X-TV-Proxy-Error", true)
            ) {
                continue
            }
            // Header injection guard: spider-supplied
            // names/values must not smuggle extra headers.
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
            if (isHead || len <= 0) return
            if (chunked) {
                output.write(
                    (len.toString(16) + "\r\n")
                        .toByteArray(Charsets.UTF_8)
                )
                output.write(buf, off, len)
                output.write("\r\n".toByteArray(Charsets.UTF_8))
            } else {
                output.write(buf, off, len)
            }
        }
        try {
            if (isHead) {
                try {
                    parts.bodyStream?.close()
                } catch (_: Throwable) {
                }
            } else if (bytesBody != null) {
                val start =
                    skipBytes.toInt().coerceIn(0, bytesBody.size)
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
                                minOf(
                                    skipBuf.size.toLong(), toSkip
                                ).toInt()
                            )
                            if (n < 0) break
                            toSkip -= n
                        }
                    }
                    var remaining = limitBytes
                    val buf = ByteArray(64 * 1024)
                    while (remaining != 0L) {
                        val want = if (remaining > 0) {
                            minOf(buf.size.toLong(), remaining)
                                .toInt()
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
            if (chunked && !isHead) {
                output.write("0\r\n\r\n".toByteArray(Charsets.UTF_8))
            }
            output.flush()
        } catch (t: Throwable) {
            // Client went away mid-download / spider stream
            // broke: closing the socket is the whole failure
            // mode.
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
