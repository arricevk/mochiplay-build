package com.github.catvod.net

import com.github.catvod.utils.SpiderHttp
import java.util.HashMap

/**
 * Newer spelling of the catvod HTTP helper
 * (`com.github.catvod.net.OkHttp`, used by FongMi-style spiders).
 * Same string-shaped surface as the utils spelling, implemented
 * over HttpURLConnection; see SpiderHttp. client() returns the
 * real bundled OkHttpClient.
 */
object OkHttp {

    /** Real OkHttpClient (app bundles okhttp3 since v0.14). */
    @JvmStatic
    fun client(): okhttp3.OkHttpClient =
        com.github.catvod.utils.OkHttp.client()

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
