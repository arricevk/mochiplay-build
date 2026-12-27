package com.zephyr.mochiplay

import android.app.Activity
import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.os.Bundle
import android.util.Log
import android.view.ViewGroup
import android.view.Gravity
import android.webkit.CookieManager
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import org.json.JSONArray
import org.json.JSONObject

/**
 * WebView media sniffer for a public page the user supplied.
 *
 * The page loads and runs exactly as in a browser; we only *observe*
 * resource requests (shouldInterceptRequest returns null — nothing is
 * blocked or rewritten) and record URLs that look like media streams,
 * plus the public DOM's <video>/<source>/og:video addresses after each
 * page load. No script reads credentials, storage or tokens, and
 * nothing bypasses login/paywall/DRM: if the page needs the user to
 * tap play, they tap play.
 *
 * On 完成 we return the deduped hits (best first: m3u8 before mp4,
 * TS segments suppressed when a playlist was seen) with the Referer
 * each request carried and the cookies scoped to that media URL, so
 * Dart can replay the stream with the same headers.
 */
class SniffActivity : Activity() {
    private lateinit var webView: WebView
    private lateinit var countView: TextView
    private var finished = false

    /** WebView destroyed (onDestroy / renderer death): every async
     * callback must check this before touching the WebView —
     * calling into a destroyed WebView throws / native-crashes. */
    @Volatile
    private var destroyed = false

    // url -> referer the request carried (insertion order = seen order).
    private val hits = LinkedHashMap<String, String>()
    private val domHits = HashSet<String>()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val url = intent.getStringExtra(EXTRA_URL) ?: ""
        val userAgent = intent.getStringExtra(EXTRA_USER_AGENT) ?: ""
        val uri = try {
            Uri.parse(url)
        } catch (e: Exception) {
            null
        }
        if (uri == null || (uri.scheme != "http" && uri.scheme != "https")) {
            Toast.makeText(this, "只支持打开 http/https 网页", Toast.LENGTH_LONG).show()
            setResult(RESULT_CANCELED)
            finish()
            return
        }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.WHITE)
        }
        val bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(8, 8, 8, 8)
        }
        val cancel = Button(this).apply {
            text = "取消"
            setOnClickListener { finishCanceled() }
        }
        countView = TextView(this).apply {
            text = "已抓到 0 个视频流"
            textSize = 15f
            gravity = Gravity.CENTER
            layoutParams =
                LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        val done = Button(this).apply {
            text = "完成"
            setOnClickListener { finishOk() }
        }
        bar.addView(cancel)
        bar.addView(countView)
        bar.addView(done)
        val hint = TextView(this).apply {
            text = "像平时一样浏览这个页面，点播放让视频开始加载；" +
                "糯米会在后台记录页面请求的视频流地址，抓到后点右上角「完成」。"
            textSize = 12f
            setPadding(24, 0, 24, 12)
        }

        webView = WebView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f
            )
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            if (userAgent.isNotEmpty()) settings.userAgentString = userAgent
            settings.loadWithOverviewMode = true
            settings.useWideViewPort = true
            settings.builtInZoomControls = true
            settings.displayZoomControls = false
            // Let the page's own player start the way it would in a
            // browser tab the user opened; sniffing needs the request.
            settings.mediaPlaybackRequiresUserGesture = false
            // Many public players serve streams from plain-http CDNs;
            // the app already allows cleartext for playback.
            settings.mixedContentMode =
                android.webkit.WebSettings.MIXED_CONTENT_ALWAYS_ALLOW
            webChromeClient = WebChromeClient()
            webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(
                    view: WebView?,
                    request: WebResourceRequest?
                ): Boolean {
                    val scheme = request?.url?.scheme?.lowercase()
                    // Stay in the page: block app-scheme jumps
                    // (intent://, weixin:// …), allow http(s) browsing.
                    return scheme != "http" && scheme != "https"
                }

                override fun shouldInterceptRequest(
                    view: WebView?,
                    request: WebResourceRequest?
                ): WebResourceResponse? {
                    val reqUrl = request?.url?.toString()
                    if (reqUrl != null) {
                        val referer = request.requestHeaders
                            ?.entries
                            ?.firstOrNull { it.key.equals("Referer", ignoreCase = true) }
                            ?.value ?: ""
                        record(reqUrl, referer, fromDom = false)
                    }
                    return null // observe only, never block/rewrite
                }

                override fun onPageFinished(view: WebView?, pageUrl: String?) {
                    super.onPageFinished(view, pageUrl)
                    harvestDomMedia(pageUrl ?: "")
                }

                /**
                 * Renderer death must NOT kill the whole app: the
                 * default (return false) terminates the process.
                 * Log it, tell the user, cancel back to Dart and
                 * tear the dead WebView down (v0.24).
                 */
                override fun onRenderProcessGone(
                    view: WebView?,
                    detail: RenderProcessGoneDetail?
                ): Boolean {
                    Log.w(
                        TAG,
                        "sniff renderer gone didCrash=" +
                            (detail?.didCrash() ?: false)
                    )
                    NativeErrorLog.append(
                        cacheDir,
                        "SniffRendererGone",
                        "网页嗅探渲染进程退出 didCrash=" +
                            (detail?.didCrash() ?: false)
                    )
                    if (!finished) {
                        finished = true
                        Toast.makeText(
                            this@SniffActivity,
                            "网页渲染进程异常退出，嗅探已取消（可换个页面重试）",
                            Toast.LENGTH_LONG
                        ).show()
                        setResult(RESULT_CANCELED)
                    }
                    destroyWebView()
                    finish()
                    return true
                }
            }
        }
        root.addView(bar)
        root.addView(hint)
        root.addView(webView)
        setContentView(root)

        val cookies = CookieManager.getInstance()
        cookies.setAcceptCookie(true)
        cookies.setAcceptThirdPartyCookies(webView, true)
        webView.loadUrl(url)
    }

    /** Record a candidate media URL if it passes the filters. */
    private fun record(rawUrl: String, referer: String, fromDom: Boolean) {
        val url = rawUrl.trim()
        if (!isMediaUrl(url)) return
        synchronized(hits) {
            if (hits.containsKey(url)) {
                if (fromDom) domHits.add(url)
                return
            }
            if (hits.size >= MAX_HITS) return
            // TS segments flood in once HLS playback starts; keep a
            // few only until a playlist shows up (Dart also tidies).
            if (isTs(url)) {
                val hasPlaylist = hits.keys.any { isPlaylist(it) }
                val tsCount = hits.keys.count { isTs(it) }
                if (hasPlaylist || tsCount >= MAX_TS) return
            }
            hits[url] = referer
            if (fromDom) domHits.add(url)
        }
        runOnUiThread {
            if (!finished && !destroyed && ::countView.isInitialized) {
                val n = synchronized(hits) { hits.size }
                countView.text = "已抓到 $n 个视频流"
            }
        }
    }

    /**
     * Read-only harvest of media addresses the page itself exposes in
     * its public DOM: video/source src + currentSrc, og:video meta and
     * direct media links. No storage/credential access.
     */
    private fun harvestDomMedia(pageUrl: String) {
        if (finished || destroyed || !::webView.isInitialized) return
        val script = """
            (function() {
              var out = [];
              try {
                document.querySelectorAll('video, source').forEach(function(el) {
                  if (el.currentSrc) out.push(el.currentSrc);
                  if (el.src) out.push(el.src);
                });
                var og = document.querySelector(
                  'meta[property="og:video"], meta[property="og:video:url"],' +
                  'meta[property="og:video:secure_url"]');
                if (og && og.content) out.push(og.content);
                document.querySelectorAll('a[href]').forEach(function(a) {
                  if (/\.(m3u8|m3u|mpd|mp4|webm|mkv|flv|mov)(\?|#|${'$'})/i.test(a.href)) {
                    out.push(a.href);
                  }
                });
              } catch (e) {}
              return JSON.stringify(out);
            })()
        """.trimIndent()
        webView.evaluateJavascript(script) { value ->
            if (finished || destroyed || value == null || value == "null") return@evaluateJavascript
            try {
                // evaluateJavascript returns a JSON-encoded string.
                val inner = JSONArray("[$value]").optString(0, "")
                val arr = JSONArray(inner)
                for (i in 0 until arr.length()) {
                    val found = arr.optString(i, "")
                    if (found.isNotEmpty()) record(found, pageUrl, fromDom = true)
                }
            } catch (e: Exception) {
                // DOM harvest is best-effort; intercepted requests are
                // the primary source.
            }
        }
    }

    private fun finishOk() {
        if (finished) return
        finished = true
        val cookies = CookieManager.getInstance()
        cookies.flush()
        val sorted = synchronized(hits) { hits.entries.toList() }
            .sortedBy { rankOf(it.key) }
        val arr = JSONArray()
        for ((url, referer) in sorted) {
            arr.put(
                JSONObject()
                    .put("url", url)
                    .put("referer", referer)
                    // Cookies scoped to this media URL only.
                    .put("cookie", cookies.getCookie(url) ?: "")
                    .put("dom", domHits.contains(url))
            )
        }
        setResult(
            RESULT_OK,
            Intent()
                .putExtra(EXTRA_RESULT_HITS_JSON, arr.toString())
                .putExtra(
                    EXTRA_RESULT_PAGE_URL,
                    if (!destroyed && ::webView.isInitialized) webView.url ?: "" else ""
                )
                .putExtra(
                    EXTRA_RESULT_TITLE,
                    if (!destroyed && ::webView.isInitialized) webView.title ?: "" else ""
                )
                .putExtra(
                    EXTRA_RESULT_USER_AGENT,
                    if (!destroyed && ::webView.isInitialized) {
                        webView.settings.userAgentString ?: ""
                    } else {
                        ""
                    }
                )
        )
        finish()
    }

    private fun finishCanceled() {
        if (finished) return
        finished = true
        setResult(RESULT_CANCELED)
        finish()
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        if (!destroyed && ::webView.isInitialized && webView.canGoBack()) {
            webView.goBack()
        } else {
            finishCanceled()
        }
    }

    override fun onPause() {
        super.onPause()
        if (!destroyed && ::webView.isInitialized) {
            try {
                webView.onPause()
            } catch (_: Throwable) {
            }
        }
    }

    override fun onResume() {
        super.onResume()
        if (!destroyed && ::webView.isInitialized) {
            try {
                webView.onResume()
            } catch (_: Throwable) {
            }
        }
    }

    /** Detach from the view tree first, then destroy (destroying a
     * still-attached WebView is a known native-crash shape). */
    private fun destroyWebView() {
        if (destroyed) return
        destroyed = true
        if (!::webView.isInitialized) return
        try {
            (webView.parent as? ViewGroup)?.removeView(webView)
        } catch (_: Throwable) {
        }
        try {
            webView.stopLoading()
            webView.destroy()
        } catch (_: Throwable) {
        }
    }

    override fun onDestroy() {
        destroyWebView()
        super.onDestroy()
    }

    companion object {
        private const val TAG = "SniffActivity"
        const val EXTRA_URL = "url"
        const val EXTRA_USER_AGENT = "userAgent"
        const val EXTRA_RESULT_HITS_JSON = "hitsJson"
        const val EXTRA_RESULT_PAGE_URL = "pageUrl"
        const val EXTRA_RESULT_TITLE = "title"
        const val EXTRA_RESULT_USER_AGENT = "userAgent"

        private const val MAX_HITS = 200
        private const val MAX_TS = 5

        private val MEDIA_EXTS = listOf(
            "m3u8", "m3u", "mpd", "mp4", "webm", "mkv", "flv", "mov", "ts"
        )

        // Same ad/tracker blacklist as WebScraper.adHostSuffixes in
        // lib/parsers/web_scraper.dart — keep the two in sync.
        private val AD_HOST_SUFFIXES = listOf(
            "doubleclick.net", "googlesyndication.com",
            "googleadservices.com", "google-analytics.com",
            "googletagmanager.com", "adservice.google.com",
            "amazon-adsystem.com", "ads.yahoo.com", "adnxs.com",
            "criteo.com", "criteo.net", "taboola.com", "outbrain.com",
            "scorecardresearch.com", "quantserve.com", "moatads.com",
            "adsrvr.org", "rubiconproject.com", "pubmatic.com",
            "openx.net", "smartadserver.com", "adform.net",
            "bidswitch.net", "casalemedia.com", "contextweb.com",
            "lijit.com", "sharethrough.com", "teads.tv",
            "spotxchange.com", "springserve.com",
            "imasdk.googleapis.com", "facebook.net",
            "connect.facebook.net", "analytics.twitter.com",
            "bat.bing.com", "clarity.ms", "hotjar.com",
            "fullstory.com", "mixpanel.com", "segment.io",
            "segment.com", "amplitude.com", "cnzz.com", "umeng.com",
            "51.la", "hm.baidu.com", "pos.baidu.com", "cpro.baidu.com",
            "tanx.com", "alimama.com", "pangle.io", "byteoversea.com",
            "kwai.net", "ads.linkedin.com", "px.ads.linkedin.com"
        )

        private val AD_LABEL = Regex(
            "(^|[.-])(ads?|adserver|adservice|advert|banner|tracker|" +
                "tracking|analytics|telemetry|beacon|pixel|stats?)([.-]|$)",
            RegexOption.IGNORE_CASE
        )

        private fun extensionOf(url: String): String {
            val path = try {
                Uri.parse(url).path?.lowercase() ?: ""
            } catch (e: Exception) {
                return ""
            }
            val dot = path.lastIndexOf('.')
            return if (dot >= 0) path.substring(dot + 1) else ""
        }

        private fun isPlaylist(url: String): Boolean {
            val ext = extensionOf(url)
            return ext == "m3u8" || ext == "m3u"
        }

        private fun isTs(url: String): Boolean = extensionOf(url) == "ts"

        private fun rankOf(url: String): Int =
            when (extensionOf(url)) {
                "m3u8" -> 0
                "m3u" -> 1
                "mpd" -> 2
                "mp4" -> 3
                "webm" -> 4
                "mkv" -> 5
                "flv" -> 6
                "mov" -> 7
                "ts" -> 9
                else -> 8
            }

        private fun isAdHost(host: String): Boolean {
            val h = host.lowercase()
            if (AD_HOST_SUFFIXES.any { h == it || h.endsWith(".$it") }) return true
            return AD_LABEL.containsMatchIn(h)
        }

        private fun isMediaUrl(url: String): Boolean {
            val uri = try {
                Uri.parse(url)
            } catch (e: Exception) {
                return false
            }
            if (uri.scheme != "http" && uri.scheme != "https") return false
            val host = uri.host ?: return false
            if (isAdHost(host)) return false
            // Extension must be the path suffix: images/scripts/fonts
            // and extension-less beacons are not media streams.
            return extensionOf(url) in MEDIA_EXTS
        }
    }
}
