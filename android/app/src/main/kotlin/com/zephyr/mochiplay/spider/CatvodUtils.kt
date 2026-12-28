package com.github.catvod.utils

import android.util.Base64
import android.util.Log
import com.github.catvod.crawler.SpiderReqResult
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.security.MessageDigest
import java.util.HashMap
import java.util.zip.GZIPInputStream

/**
 * Shared HTTP plumbing for the catvod compatibility stubs.
 *
 * The real catvod host exposes OkHttp-backed helpers; this app does
 * not bundle OkHttp, so the stubs are implemented over
 * HttpURLConnection with the same string-in/string-out shapes spider
 * code was compiled against. Redirects (including http<->https) are
 * followed manually, gzip bodies are decoded, and failures return
 * "" / an empty result instead of throwing, matching the forgiving
 * behaviour spider code expects from these helpers.
 */
object SpiderHttp {

    private const val TAG = "SpiderJar"
    private const val TIMEOUT_MS = 15_000
    private const val MAX_BODY_BYTES = 64L * 1024 * 1024
    const val USER_AGENT =
        "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 " +
            "(KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36"

    /** GET/POST returning the body text, "" on any failure. */
    fun string(
        url: String,
        method: String,
        headers: Map<String, String>?,
        form: Map<String, String>?,
        body: String?
    ): String = try {
        request(url, method, headers, form, body).content
    } catch (t: Throwable) {
        Log.d(TAG, "SpiderHttp $method $url failed: ${t.message}")
        ""
    }

    fun bytes(url: String, headers: Map<String, String>?): ByteArray = try {
        execute(url, "GET", headers, null, null).second
    } catch (t: Throwable) {
        Log.d(TAG, "SpiderHttp bytes $url failed: ${t.message}")
        ByteArray(0)
    }

    fun request(
        url: String,
        method: String,
        headers: Map<String, String>?,
        form: Map<String, String>?,
        body: String?
    ): SpiderReqResult {
        val (responseHeaders, data, charset) =
            execute(url, method, headers, form, body)
        return SpiderReqResult(responseHeaders, String(data, charset(charset)))
    }

    private fun charset(name: String?): java.nio.charset.Charset = try {
        if (name.isNullOrBlank()) Charsets.UTF_8
        else java.nio.charset.Charset.forName(name)
    } catch (_: Throwable) {
        Charsets.UTF_8
    }

    /** Returns (headers, body bytes, charset name from Content-Type). */
    private fun execute(
        url: String,
        method: String,
        headers: Map<String, String>?,
        form: Map<String, String>?,
        body: String?
    ): Triple<Map<String, List<String>>, ByteArray, String?> {
        var current = url.trim()
        var verb = method
        var payload: ByteArray? = when {
            form != null -> form.entries.joinToString("&") { (k, v) ->
                "${URLEncoder.encode(k, "UTF-8")}=${URLEncoder.encode(v, "UTF-8")}"
            }.toByteArray(Charsets.UTF_8)
            body != null -> body.toByteArray(Charsets.UTF_8)
            else -> null
        }
        repeat(6) { hop ->
            val conn = URL(current).openConnection() as HttpURLConnection
            try {
                conn.instanceFollowRedirects = false
                conn.connectTimeout = TIMEOUT_MS
                conn.readTimeout = TIMEOUT_MS
                conn.requestMethod = verb
                conn.setRequestProperty("User-Agent", USER_AGENT)
                conn.setRequestProperty("Accept-Encoding", "gzip")
                headers?.forEach { (k, v) ->
                    if (k.isNotBlank()) conn.setRequestProperty(k, v)
                }
                if (payload != null) {
                    if (form != null &&
                        headers?.keys?.none { it.equals("Content-Type", true) } != false
                    ) {
                        conn.setRequestProperty(
                            "Content-Type",
                            "application/x-www-form-urlencoded; charset=UTF-8"
                        )
                    }
                    conn.doOutput = true
                    conn.outputStream.use { it.write(payload) }
                }
                val code = conn.responseCode
                if (code in 301..308 && code != 304) {
                    val location = conn.getHeaderField("Location")
                    if (!location.isNullOrBlank() && hop < 5) {
                        current = URL(URL(current), location).toString()
                        if (code == 303 || ((code == 301 || code == 302) && verb == "POST")) {
                            verb = "GET"
                            payload = null
                        }
                        return@repeat
                    }
                }
                val stream = try {
                    conn.inputStream
                } catch (_: Throwable) {
                    conn.errorStream
                }
                val raw = stream?.use { input ->
                    val source =
                        if (conn.contentEncoding?.contains("gzip", true) == true) {
                            GZIPInputStream(input)
                        } else {
                            input
                        }
                    // Cap materialised bodies (v0.28.5): spiders
                    // downloading a Go service binary through
                    // bytes() pulled the whole file into heap and
                    // OOM-crashed the app. 64MB is far above any
                    // legitimate spider reply; beyond it, fail
                    // soft with an empty body + log.
                    val out = ByteArrayOutputStream()
                    val buf = ByteArray(64 * 1024)
                    var total = 0L
                    while (true) {
                        val n = source.read(buf)
                        if (n < 0) break
                        total += n
                        if (total > MAX_BODY_BYTES) {
                            Log.w(
                                TAG,
                                "SpiderHttp body over ${MAX_BODY_BYTES / 1024 / 1024}MB cap, dropping: $current"
                            )
                            return@use ByteArray(0)
                        }
                        out.write(buf, 0, n)
                    }
                    out.toByteArray()
                } ?: ByteArray(0)
                val charset = conn.contentType
                    ?.substringAfter("charset=", "")
                    ?.substringBefore(";")
                    ?.trim()
                    ?.trim('"')
                    ?.takeIf { it.isNotEmpty() }
                val responseHeaders = conn.headerFields
                    .filterKeys { it != null }
                    .mapKeys { it.key!! }
                return Triple(responseHeaders, raw, charset)
            } finally {
                conn.disconnect()
            }
        }
        return Triple(emptyMap(), ByteArray(0), null)
    }
}

/**
 * String-shaped HTTP helper spiders were compiled against
 * (`com.github.catvod.utils.OkHttp` spelling). Map and HashMap
 * overloads both exist: the JVM descriptor distinguishes them and
 * jars in the wild use both. Methods returning an OkHttpClient are
 * deliberately absent — this app does not bundle OkHttp, so a spider
 * calling one fails with a readable NoSuchMethodError naming it.
 */
object OkHttp {

    private val sharedClient: okhttp3.OkHttpClient by lazy {
        okhttp3.OkHttpClient.Builder()
            .connectTimeout(15, java.util.concurrent.TimeUnit.SECONDS)
            .readTimeout(20, java.util.concurrent.TimeUnit.SECONDS)
            .build()
    }

    /** Real OkHttpClient (app bundles okhttp3 since v0.14). */
    @JvmStatic
    fun client(): okhttp3.OkHttpClient = sharedClient

    @JvmStatic
    fun string(url: String): String =
        SpiderHttp.string(url, "GET", null, null, null)

    @JvmStatic
    fun string(url: String, headers: Map<String, String>?): String =
        SpiderHttp.string(url, "GET", headers, null, null)

    @JvmStatic
    fun string(url: String, headers: HashMap<String, String>?): String =
        SpiderHttp.string(url, "GET", headers, null, null)

    @JvmStatic
    fun get(url: String): String = string(url)

    @JvmStatic
    fun get(url: String, headers: Map<String, String>?): String =
        string(url, headers)

    @JvmStatic
    fun get(url: String, headers: HashMap<String, String>?): String =
        string(url, headers)

    @JvmStatic
    fun post(url: String, body: String?): String =
        SpiderHttp.string(url, "POST", null, null, body)

    @JvmStatic
    fun post(url: String, params: Map<String, String>?): String =
        SpiderHttp.string(url, "POST", null, params, null)

    @JvmStatic
    fun post(url: String, params: HashMap<String, String>?): String =
        SpiderHttp.string(url, "POST", null, params, null)

    @JvmStatic
    fun post(
        url: String,
        body: String?,
        headers: Map<String, String>?
    ): String = SpiderHttp.string(url, "POST", headers, null, body)

    @JvmStatic
    fun post(
        url: String,
        params: Map<String, String>?,
        headers: Map<String, String>?
    ): String = SpiderHttp.string(url, "POST", headers, params, null)

    @JvmStatic
    fun post(
        url: String,
        params: HashMap<String, String>?,
        headers: HashMap<String, String>?
    ): String = SpiderHttp.string(url, "POST", headers, params, null)

    @JvmStatic
    fun bytes(url: String): ByteArray = SpiderHttp.bytes(url, null)

    @JvmStatic
    fun bytes(url: String, headers: Map<String, String>?): ByteArray =
        SpiderHttp.bytes(url, headers)
}

/** Older spelling of the same helper (`OkHttpUtil`). */
object OkHttpUtil {

    @JvmStatic
    fun string(url: String): String = OkHttp.string(url)

    @JvmStatic
    fun string(url: String, headers: Map<String, String>?): String =
        OkHttp.string(url, headers)

    @JvmStatic
    fun string(url: String, headers: HashMap<String, String>?): String =
        OkHttp.string(url, headers)

    @JvmStatic
    fun get(url: String): String = OkHttp.string(url)

    @JvmStatic
    fun get(url: String, headers: Map<String, String>?): String =
        OkHttp.string(url, headers)

    @JvmStatic
    fun post(url: String, body: String?): String = OkHttp.post(url, body)

    @JvmStatic
    fun post(url: String, params: Map<String, String>?): String =
        OkHttp.post(url, params)

    @JvmStatic
    fun post(
        url: String,
        params: Map<String, String>?,
        headers: Map<String, String>?
    ): String = OkHttp.post(url, params, headers)

    @JvmStatic
    fun post(
        url: String,
        body: String?,
        headers: Map<String, String>?
    ): String = OkHttp.post(url, body, headers)
}

/** Small crypto/encoding helpers from the original catvod utils. */
object Misc {

    @JvmStatic
    fun md5(text: String?): String = digestHex("MD5", text ?: "")

    @JvmStatic
    fun sha1(text: String?): String = digestHex("SHA-1", text ?: "")

    @JvmStatic
    fun sha256(text: String?): String = digestHex("SHA-256", text ?: "")

    @JvmStatic
    fun base64Encode(text: String?): String =
        Base64.encodeToString((text ?: "").toByteArray(Charsets.UTF_8), Base64.NO_WRAP)

    @JvmStatic
    fun base64Encode(data: ByteArray?): String =
        Base64.encodeToString(data ?: ByteArray(0), Base64.NO_WRAP)

    @JvmStatic
    fun base64Decode(text: String?): String = try {
        String(Base64.decode(text ?: "", Base64.DEFAULT), Charsets.UTF_8)
    } catch (_: Throwable) {
        ""
    }

    internal fun digestHex(algorithm: String, text: String): String =
        MessageDigest.getInstance(algorithm)
            .digest(text.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
}

/**
 * Generic helpers under the `Utils` name some jars reference.
 * Kept to small pure functions; anything stateful or host-specific
 * is intentionally not stubbed.
 */
object Utils {

    @JvmStatic
    fun md5(text: String?): String = Misc.md5(text)

    @JvmStatic
    fun sha1(text: String?): String = Misc.sha1(text)

    @JvmStatic
    fun sha256(text: String?): String = Misc.sha256(text)

    @JvmStatic
    fun base64Encode(text: String?): String = Misc.base64Encode(text)

    @JvmStatic
    fun base64Encode(data: ByteArray?): String = Misc.base64Encode(data)

    @JvmStatic
    fun base64Decode(text: String?): String = Misc.base64Decode(text)

    @JvmStatic
    fun isEmpty(text: String?): Boolean = text.isNullOrEmpty()

    @JvmStatic
    fun isNotEmpty(text: String?): Boolean = !text.isNullOrEmpty()

    @JvmStatic
    fun urlEncode(text: String?): String =
        URLEncoder.encode(text ?: "", "UTF-8")

    @JvmStatic
    fun urlDecode(text: String?): String = try {
        java.net.URLDecoder.decode(text ?: "", "UTF-8")
    } catch (_: Throwable) {
        text ?: ""
    }
}
