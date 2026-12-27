package com.zephyr.mochiplay

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.webkit.ConsoleMessage
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebViewClient
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.nio.charset.Charset
import java.nio.charset.CodingErrorAction
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import okhttp3.Cookie
import okhttp3.CookieJar
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject

/**
 * Native engine for user-supplied drpy JS rules (v0.15).
 *
 * The rule comes from the user's own subscription config and is only
 * executed after the user enabled Spider JS support and approved
 * that exact rule source (approval lives in Dart/settings; this
 * engine just executes what it is handed, like SpiderJarEngine).
 *
 * Each session is a hidden, network-blocked WebView used purely as
 * a JS engine: Dart injects the drpy runtime prelude plus the rule,
 * then drives home/category/search/detail/play actions. Rules call
 * `req`/`request` synchronously; the @JavascriptInterface bridge
 * runs on the WebView's JS thread, so it can block on OkHttp and
 * return the body directly — that is what makes drpy's synchronous
 * programming model work without QuickJS/Rhino or a new dependency.
 * Results come back through `MochiBridge.__result(id, json)`.
 *
 * Channel `mochiplay/drpy_js` protocol (see drpy_engine.dart):
 * - evaluate {session, script, resultId, timeoutMs} -> {result}
 * - dispose {session} -> {ok}
 * - clearAll {} -> {ok}
 * Evaluates are serialised per session; different sessions run in
 * parallel. A call that exceeds its timeout (20s from Dart) fails
 * and its session WebView is destroyed, so a hung rule cannot wedge
 * later calls — the next call starts a fresh session and Dart
 * re-initialises the rule.
 */
object DrpyJsEngine {

    private const val TAG = "DrpyJs"
    private const val CHANNEL = "mochiplay/drpy_js"
    // 3 resident WebViews max (v0.24, was 6): each hidden
    // WebView carries a renderer + JS heap; 6 of them on a
    // low-end phone was a standing memory tax during playback.
    private const val MAX_SESSIONS = 3

    /** localStorage shim total cap: ~4 MiB of UTF-16 chars,
     * eldest entries evicted first (v0.24; was unbounded apart
     * from a 2000-entry cliff-clear). */
    private const val MAX_STORE_CHARS = 2 * 1024 * 1024
    private const val MAX_BODY_BYTES = 8 * 1024 * 1024
    private const val MAX_SCRIPT_CHARS = 4 * 1024 * 1024
    private const val MAX_QUEUED_PER_SESSION = 16
    private const val MAX_RESULT_CHARS = 8 * 1024 * 1024

    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var appContext: Context? = null

    private val sessions = ConcurrentHashMap<String, Session>()

    /** In-memory localStorage backing store, keyed by ns|key.
     * Access-ordered so the size cap evicts eldest first;
     * guarded by [storeLock] (bridge calls come from JS threads
     * of several sessions). Survives clearAll on purpose: rules
     * keep login tokens there across session restarts. */
    private val store = LinkedHashMap<String, String>(64, 0.75f, true)
    private val storeLock = Any()
    private var storeChars = 0

    private val baseHttp = OkHttpClient.Builder()
        .connectTimeout(10, TimeUnit.SECONDS)
        .readTimeout(20, TimeUnit.SECONDS)
        .writeTimeout(10, TimeUnit.SECONDS)
        .build()

    fun register(messenger: BinaryMessenger, context: Context) {
        appContext = context.applicationContext
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
            when (call.method) {
                "evaluate" -> evaluate(args, result)
                "dispose" -> {
                    (args["session"] as? String)?.let {
                        destroySession(
                            it,
                            "drpy 会话已释放（__mochiDrpy 未初始化）"
                        )
                    }
                    result.success(mapOf("ok" to true))
                }
                "clearAll" -> {
                    // Releases every resident WebView (e.g. before
                    // playback); the store shim intentionally
                    // survives (see store doc).
                    sessions.keys.toList().forEach {
                        destroySession(
                            it,
                            "drpy 会话已释放（__mochiDrpy 未初始化）"
                        )
                    }
                    result.success(mapOf("ok" to true))
                }
                else -> result.notImplemented()
            }
        }
    }

    // ------------------------------------------------------------ session

    private class Pending(
        val resultId: String,
        val script: String,
        val timeoutMs: Long,
        val result: MethodChannel.Result
    ) {
        val replied = AtomicBoolean(false)
        var timeoutRunnable: Runnable? = null

        fun success(value: Any?) {
            if (replied.compareAndSet(false, true)) result.success(value)
        }

        fun error(message: String) {
            if (replied.compareAndSet(false, true)) {
                result.error("drpy_error", message, null)
            }
        }
    }

    private class Session(val id: String, val webView: WebView) {
        val queue = ArrayDeque<Pending>()
        var current: Pending? = null
        var pageReady = false
        var destroyed = false
        var lastUsedMs = System.currentTimeMillis()
        val cookieJar = MemoryCookieJar()
        val http: OkHttpClient = baseHttp.newBuilder()
            .cookieJar(cookieJar)
            .build()
    }

    private class MemoryCookieJar : CookieJar {
        private val cookies = ConcurrentHashMap<String, MutableList<Cookie>>()

        override fun saveFromResponse(url: HttpUrl, cookies: List<Cookie>) {
            val list = this.cookies.getOrPut(url.host) { mutableListOf() }
            synchronized(list) {
                for (cookie in cookies) {
                    list.removeAll { it.name == cookie.name && it.path == cookie.path }
                    if (cookie.expiresAt > System.currentTimeMillis()) list.add(cookie)
                }
            }
        }

        override fun loadForRequest(url: HttpUrl): List<Cookie> {
            val now = System.currentTimeMillis()
            return cookies.values.flatten()
                .filter { it.expiresAt > now && it.matches(url) }
        }

        fun headerFor(url: HttpUrl): String =
            loadForRequest(url).joinToString("; ") { "${it.name}=${it.value}" }
    }

    private fun evaluate(args: Map<*, *>, result: MethodChannel.Result) {
        val sessionId = args["session"] as? String
        val script = args["script"] as? String
        val resultId = args["resultId"] as? String
        if (sessionId.isNullOrEmpty() || script.isNullOrEmpty() || resultId.isNullOrEmpty()) {
            result.error("drpy_error", "drpy JS 调用参数不完整", null)
            return
        }
        if (script.length > MAX_SCRIPT_CHARS) {
            result.error("drpy_error", "drpy JS 规则过大，已拒绝执行（站点异常）", null)
            return
        }
        val timeoutMs = ((args["timeoutMs"] as? Number)?.toLong() ?: 20_000L)
            .coerceIn(1_000L, 60_000L)
        // MethodChannel handlers already run on the platform (main)
        // thread, which is where WebView must be touched.
        val session = try {
            sessionFor(sessionId)
        } catch (t: Throwable) {
            Log.w(TAG, "drpy session create failed: ${t.message}")
            null
        }
        if (session == null) {
            result.error("drpy_error", "drpy JS 引擎不可用（无上下文）", null)
            return
        }
        if (session.queue.size >= MAX_QUEUED_PER_SESSION) {
            result.error("drpy_error", "drpy JS 排队过多，请稍后再试", null)
            return
        }
        session.lastUsedMs = System.currentTimeMillis()
        session.queue.addLast(Pending(resultId, script, timeoutMs, result))
        pump(session)
    }

    private fun sessionFor(sessionId: String): Session? {
        sessions[sessionId]?.let { if (!it.destroyed) return it }
        val context = appContext ?: return null
        if (sessions.size >= MAX_SESSIONS) evictOldest()
        val webView = WebView(context)
        val session = Session(sessionId, webView)
        webView.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = false // runtime provides a localStorage shim
            allowFileAccess = false
            allowContentAccess = false
            blockNetworkLoads = true // JS-only: no page/script loading
            loadsImagesAutomatically = false
            mediaPlaybackRequiresUserGesture = true
        }
        webView.addJavascriptInterface(
            Bridge(session) { id, json -> complete(session, id, json) },
            "MochiBridge"
        )
        webView.webViewClient = object : WebViewClient() {
            /**
             * Renderer death (bad rule OOM / native crash inside
             * the WebView) must NOT kill the app: returning true
             * tells Android we handled it. The default (false)
             * terminates the whole process — a JS rule could
             * flash-crash MochiPlay (v0.22). Fail the session's
             * calls readably and drop the session.
             */
            override fun onRenderProcessGone(
                view: WebView,
                detail: RenderProcessGoneDetail
            ): Boolean {
                Log.w(TAG, "drpy renderer gone for $sessionId")
                val current = session.current
                session.current = null
                current?.timeoutRunnable?.let {
                    mainHandler.removeCallbacks(it)
                }
                current?.error("drpy JS 引擎进程异常退出，站点规则可能有问题（可换个站点）")
                destroySession(
                    sessionId,
                    "drpy JS 引擎进程异常退出（可换个站点）"
                )
                return true
            }

            override fun shouldOverrideUrlLoading(
                view: WebView,
                request: WebResourceRequest
            ): Boolean = true // never navigate away from about:blank

            override fun onPageFinished(view: WebView, url: String) {
                session.pageReady = true
                pump(session)
            }
        }
        webView.webChromeClient = object : WebChromeClient() {
            override fun onConsoleMessage(message: ConsoleMessage): Boolean {
                Log.d(TAG, "[$sessionId] ${message.message()}")
                return true
            }
        }
        sessions[sessionId] = session
        webView.loadUrl("about:blank")
        return session
    }

    private fun evictOldest() {
        val victim = sessions.values
            .sortedBy { it.lastUsedMs }
            .firstOrNull { it.current == null }
            ?: sessions.values.minByOrNull { it.lastUsedMs }
            ?: return
        destroySession(victim.id, "drpy 会话已重置（__mochiDrpy 未初始化）")
    }

    /** Run the next queued evaluate when the session is idle. Main thread. */
    private fun pump(session: Session) {
        if (session.destroyed || !session.pageReady || session.current != null) return
        val pending = session.queue.removeFirstOrNull() ?: return
        session.current = pending
        session.lastUsedMs = System.currentTimeMillis()
        val timeout = Runnable {
            if (session.current === pending) {
                pending.error(
                    "drpy JS 执行超时（${pending.timeoutMs / 1000}s），已重置引擎会话"
                )
                destroySession(
                    session.id,
                    "drpy 会话已重置（__mochiDrpy 未初始化）"
                )
            }
        }
        pending.timeoutRunnable = timeout
        mainHandler.postDelayed(timeout, pending.timeoutMs)
        session.webView.evaluateJavascript(pending.script, null)
    }

    private fun complete(session: Session, resultId: String, envelopeJson: String) {
        mainHandler.post {
            val pending = session.current
            if (pending == null || pending.resultId != resultId) return@post
            session.current = null
            pending.timeoutRunnable?.let { mainHandler.removeCallbacks(it) }
            pending.success(mapOf("result" to envelopeJson))
            pump(session)
        }
    }

    /**
     * Destroy a session's WebView and fail the current + queued
     * calls with [queueError] (v0.24: the current call used to be
     * dropped without a reply, hanging its Dart future until the
     * Dart-side timeout). Pending.error CASes, so callers that
     * already replied (timeout / renderer-gone) don't double-reply.
     */
    private fun destroySession(sessionId: String, queueError: String?) {
        val session = sessions.remove(sessionId) ?: return
        mainHandler.post {
            if (session.destroyed) return@post
            session.destroyed = true
            val message = queueError
                ?: "drpy 会话已释放（__mochiDrpy 未初始化）"
            session.current?.timeoutRunnable?.let { mainHandler.removeCallbacks(it) }
            session.current?.error(message)
            session.current = null
            while (true) {
                val queued = session.queue.removeFirstOrNull() ?: break
                queued.timeoutRunnable?.let { mainHandler.removeCallbacks(it) }
                queued.error(message)
            }
            try {
                session.webView.stopLoading()
                session.webView.removeJavascriptInterface("MochiBridge")
                session.webView.destroy()
            } catch (e: Exception) {
                Log.w(TAG, "destroy session $sessionId failed: ${e.message}")
            }
        }
    }

    // ------------------------------------------------------------- bridge

    /**
     * Synchronous bridge exposed to rule JS as `MochiBridge`. Every
     * method runs on the WebView JS thread, so blocking here (HTTP,
     * sleep) blocks the rule, not the UI.
     */
    private class Bridge(
        private val session: Session,
        private val onResult: (String, String) -> Unit
    ) {

        @JavascriptInterface
        fun __result(id: String, envelopeJson: String) {
            if (envelopeJson.length > MAX_RESULT_CHARS) {
                onResult(
                    id,
                    "{\"ok\":false,\"error\":\"drpy JS 返回数据过大（站点异常）\"}"
                )
                return
            }
            onResult(id, envelopeJson)
        }

        @JavascriptInterface
        fun log(message: String) {
            Log.d(TAG, "[${session.id}] ${message.take(2000)}")
        }

        @JavascriptInterface
        fun sleep(ms: Int) {
            try {
                Thread.sleep(ms.coerceIn(0, 10_000).toLong())
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }

        @JavascriptInterface
        fun storeGet(key: String): String? =
            synchronized(storeLock) { store[key] }

        @JavascriptInterface
        fun storeSet(key: String, value: String) {
            if (key.length > 512 || value.length > 256 * 1024) return
            synchronized(storeLock) {
                store.remove(key)?.let { storeChars -= key.length + it.length }
                store[key] = value
                storeChars += key.length + value.length
                // Total-size cap: evict eldest (access order)
                // until back under the limit; the just-written
                // entry is newest, so it survives.
                while (storeChars > MAX_STORE_CHARS && store.size > 1) {
                    val eldest = store.entries.firstOrNull() ?: break
                    store.remove(eldest.key)
                    storeChars -= eldest.key.length + eldest.value.length
                }
            }
        }

        @JavascriptInterface
        fun storeRemove(key: String) {
            synchronized(storeLock) {
                store.remove(key)?.let { storeChars -= key.length + it.length }
            }
        }

        @JavascriptInterface
        fun digest(algorithm: String, message: String): String {
            return try {
                val bytes = MessageDigest.getInstance(algorithm)
                    .digest(message.toByteArray(Charsets.UTF_8))
                bytes.joinToString("") { "%02x".format(it) }
            } catch (_: Exception) {
                ""
            }
        }

        @JavascriptInterface
        fun hmac(algorithm: String, key: String, message: String): String {
            return try {
                val mac = Mac.getInstance(algorithm)
                mac.init(
                    SecretKeySpec(key.toByteArray(Charsets.UTF_8), algorithm)
                )
                val bytes = mac.doFinal(message.toByteArray(Charsets.UTF_8))
                bytes.joinToString("") { "%02x".format(it) }
            } catch (_: Exception) {
                ""
            }
        }

        @JavascriptInterface
        fun cookies(url: String): String {
            val httpUrl = url.toHttpUrlOrNull() ?: return ""
            return session.cookieJar.headerFor(httpUrl)
        }

        /**
         * Synchronous HTTP for req()/request(). Payload JSON:
         * {url, method, headers, body, timeout, encoding, redirect}.
         * Returns JSON {status, headers, content} or {error}.
         * HTTP error statuses still return their body (rules often
         * parse it); only transport failures are errors.
         */
        @JavascriptInterface
        fun req(payloadJson: String): String {
            return try {
                val payload = JSONObject(payloadJson)
                val url = payload.optString("url")
                val httpUrl = url.toHttpUrlOrNull()
                    ?: return errorJson("请求地址无效: $url")
                if (httpUrl.scheme != "http" && httpUrl.scheme != "https") {
                    return errorJson("只支持 http/https 请求: $url")
                }
                val method = payload.optString("method", "GET").uppercase()
                val headers = payload.optJSONObject("headers") ?: JSONObject()
                val builder = Request.Builder().url(httpUrl)
                var contentType: String? = null
                val names = headers.keys()
                while (names.hasNext()) {
                    val name = names.next()
                    val lower = name.lowercase()
                    if (lower == "host" || lower == "content-length" ||
                        lower == "connection" || lower == "accept-encoding"
                    ) continue
                    if (lower == "content-type") contentType = headers.optString(name)
                    builder.header(name, headers.optString(name))
                }
                val bodyText = if (payload.isNull("body")) null
                    else payload.optString("body")
                val requestBody = when {
                    method == "GET" || method == "HEAD" -> null
                    bodyText != null -> bodyText.toByteArray(Charsets.UTF_8)
                        .toRequestBody(
                            (contentType ?: "application/x-www-form-urlencoded")
                                .toMediaTypeOrNull()
                        )
                    else -> ByteArray(0).toRequestBody(null)
                }
                builder.method(method, requestBody)

                var client = session.http
                if (!payload.optBoolean("redirect", true)) {
                    client = client.newBuilder()
                        .followRedirects(false)
                        .followSslRedirects(false)
                        .build()
                }
                val call = client.newCall(builder.build())
                val timeoutMs = payload.optLong("timeout", 15_000L)
                    .coerceIn(1_000L, 30_000L)
                call.timeout().timeout(timeoutMs, TimeUnit.MILLISECONDS)

                call.execute().use { response ->
                    val bytes = response.body?.byteStream()?.use { input ->
                        val buffer = ByteArray(MAX_BODY_BYTES + 1)
                        var total = 0
                        while (total <= MAX_BODY_BYTES) {
                            val read = input.read(
                                buffer, total, buffer.size - total
                            )
                            if (read < 0) break
                            total += read
                        }
                        buffer.copyOf(minOf(total, MAX_BODY_BYTES))
                    } ?: ByteArray(0)
                    val charset = resolveCharset(
                        payload.optString("encoding"),
                        response.header("Content-Type")
                    )
                    val content = decodeBody(bytes, charset)
                    val headerMap = JSONObject()
                    for (name in response.headers.names()) {
                        headerMap.put(
                            name.lowercase(),
                            response.headers.values(name).joinToString(", ")
                        )
                    }
                    JSONObject()
                        .put("status", response.code)
                        .put("headers", headerMap)
                        .put("content", content)
                        .toString()
                }
            } catch (e: Exception) {
                errorJson("请求失败: ${e.message ?: e.javaClass.simpleName}")
            }
        }

        private fun errorJson(message: String): String =
            JSONObject().put("error", message).toString()

        private fun resolveCharset(encoding: String, contentType: String?): Charset? {
            if (encoding.isNotBlank()) {
                try {
                    return Charset.forName(encoding)
                } catch (_: Exception) {
                    // fall through to content-type / sniffing
                }
            }
            val fromType = contentType
                ?.substringAfter("charset=", "")
                ?.substringBefore(";")
                ?.trim()
                ?.trim('"')
            if (!fromType.isNullOrEmpty()) {
                try {
                    return Charset.forName(fromType)
                } catch (_: Exception) {
                    // fall through
                }
            }
            return null
        }

        private fun decodeBody(bytes: ByteArray, charset: Charset?): String {
            if (charset != null) return String(bytes, charset)
            // No declared charset: strict UTF-8 first, GBK fallback
            // (many drpy target sites are GBK without a header).
            return try {
                Charsets.UTF_8.newDecoder()
                    .onMalformedInput(CodingErrorAction.REPORT)
                    .onUnmappableCharacter(CodingErrorAction.REPORT)
                    .decode(ByteBuffer.wrap(bytes))
                    .toString()
            } catch (_: Exception) {
                try {
                    String(bytes, Charset.forName("GBK"))
                } catch (_: Exception) {
                    String(bytes, Charsets.UTF_8)
                }
            }
        }
    }
}
