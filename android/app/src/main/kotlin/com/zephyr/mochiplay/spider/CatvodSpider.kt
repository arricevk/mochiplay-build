package com.github.catvod.crawler

import android.content.Context
import android.util.Log
import com.github.catvod.utils.SpiderHttp
import java.util.HashMap

/**
 * Host-side compatibility stub for the TVBox/catvod spider contract.
 *
 * Spider classes inside a user-supplied jar extend this class. The
 * jar is loaded with a DexClassLoader whose parent is the app class
 * loader, and Android class loading is parent-first, so this copy of
 * `com.github.catvod.crawler.Spider` wins over any copy bundled in
 * the jar. That is intentional: it is the contract the host drives.
 *
 * Signatures follow the mainstream TVBox/FongMi Spider API. All
 * content methods return a JSON string; the defaults return "" so a
 * spider that does not override a method degrades to "empty" instead
 * of crashing. Fields the jar may touch directly are @JvmField so
 * they exist as real Java fields, matching the Java original.
 */
abstract class Spider {

    /** Site key from the user's config, set by the host. */
    @JvmField
    var siteKey: String = ""

    /** Raw `ext` from the user's config, set by the host in init. */
    @JvmField
    var ext: String = ""

    /** Application context handed to init, for spiders that read it. */
    @JvmField
    protected var context: Context? = null

    open fun getSiteKey(): String = siteKey

    open fun setSiteKey(siteKey: String) {
        this.siteKey = siteKey
    }

    open fun init(context: Context, ext: String) {
        this.context = context
        this.ext = ext
    }

    open fun init(context: Context) {
        this.context = context
    }

    open fun init(ext: String) {
        this.ext = ext
    }

    // Capitalised variants used by some older jars.
    open fun Init(context: Context, ext: String) = init(context, ext)

    open fun Init(context: Context) = init(context)

    open fun Init(ext: String) = init(ext)

    /** Home: `{"class":[...],"list":[...],"filters":{...}}` JSON. */
    open fun homeContent(filter: Boolean): String = ""

    /** Home recommendations: `{"list":[...]}` JSON. */
    open fun homeVideoContent(): String = ""

    /** Category page: `{"page":1,"pagecount":n,"list":[...]}` JSON. */
    open fun categoryContent(
        tid: String,
        pg: String,
        filter: Boolean,
        extend: HashMap<String, String>
    ): String = ""

    /** Detail: `{"list":[{...,"vod_play_from":...,"vod_play_url":...}]}`. */
    open fun detailContent(ids: List<String>): String = ""

    /** Search: `{"list":[...]}` JSON. */
    open fun searchContent(key: String, quick: Boolean): String = ""

    open fun searchContent(key: String, quick: Boolean, pg: String): String =
        searchContent(key, quick)

    /** Play: `{"parse":0|1,"url":"...","header":{...}}` JSON. */
    open fun playerContent(
        flag: String,
        id: String,
        vipFlags: List<String>
    ): String = ""

    open fun manualVideoCheck(): Boolean = false

    open fun isVideoFormat(url: String): Boolean = false

    /** Local-proxy hook some spiders expose; not driven by this host. */
    open fun proxy(params: Map<String, String>): Array<Any>? = null

    open fun proxyLocal(params: Map<String, String>): Array<Any>? = null

    open fun destroy() {}
}

/** Logging helper spiders call; routed to logcat under one tag. */
object SpiderDebug {

    private const val TAG = "SpiderJar"

    @JvmStatic
    fun log(message: String?) {
        Log.d(TAG, message ?: "null")
    }

    @JvmStatic
    fun log(throwable: Throwable?) {
        Log.d(TAG, "spider error", throwable)
    }

    @JvmStatic
    fun log(message: Any?) {
        Log.d(TAG, message?.toString() ?: "null")
    }
}

/** Result of a [SpiderReq] call: response headers + body text. */
class SpiderReqResult {

    @JvmField
    var headers: Map<String, List<String>>? = null

    @JvmField
    var content: String = ""

    constructor()

    constructor(headers: Map<String, List<String>>?, content: String) {
        this.headers = headers
        this.content = content
    }
}

/**
 * Legacy HTTP helper from the original catvod spider API. Real
 * implementation over HttpURLConnection (see SpiderHttp). Both Map
 * and HashMap overloads exist because jars were compiled against
 * both spellings and the JVM descriptor distinguishes them.
 */
object SpiderReq {

    @JvmStatic
    fun get(url: String, headers: Map<String, String>?): SpiderReqResult =
        SpiderHttp.request(url, "GET", headers, null, null)

    @JvmStatic
    fun get(url: String, headers: HashMap<String, String>?): SpiderReqResult =
        SpiderHttp.request(url, "GET", headers, null, null)

    @JvmStatic
    fun get(url: String): SpiderReqResult =
        SpiderHttp.request(url, "GET", null, null, null)

    @JvmStatic
    fun post(
        url: String,
        params: Map<String, String>?,
        headers: Map<String, String>?
    ): SpiderReqResult =
        SpiderHttp.request(url, "POST", headers, params, null)

    @JvmStatic
    fun post(
        url: String,
        params: HashMap<String, String>?,
        headers: HashMap<String, String>?
    ): SpiderReqResult =
        SpiderHttp.request(url, "POST", headers, params, null)

    @JvmStatic
    fun post(
        url: String,
        body: String?,
        headers: Map<String, String>?
    ): SpiderReqResult =
        SpiderHttp.request(url, "POST", headers, null, body)
}
