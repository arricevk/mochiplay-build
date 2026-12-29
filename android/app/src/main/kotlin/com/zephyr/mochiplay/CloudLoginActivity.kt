package com.zephyr.mochiplay

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Message
import android.util.Log
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.webkit.CookieManager
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebStorage
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast

/**
 * Official cloud-drive login page in a plain WebView (no plugin).
 *
 * The user completes phone/SMS login (including any slider/human
 * check) on the drive's own official page. We then hand the resulting
 * cookies — and, for Aliyun/123, a token read from the page's
 * localStorage via a Dart-supplied read-only script — back to Dart,
 * which verifies them before saving locally.
 *
 * Only allow-listed official hosts may load; app-scheme jumps
 * (weixin://, alipay://, intent:// …) are blocked so the login stays
 * in this page. Cookies/storage are cleared first so a stale session
 * can't be mistaken for a fresh login.
 *
 * v0.20 phone-usability fixes (user feedback: page couldn't be
 * moved/zoomed, SMS code entry was hard to tap, keyboard covered
 * inputs):
 * - Pinch zoom on (built-in controls, on-screen +/- hidden),
 *   wide viewport + overview mode so desktop pages fit then zoom.
 * - Touch events are never intercepted by the parent layout, so
 *   horizontal/vertical scrolling and slider drags reach the page.
 * - adjustResize keyboard handling + injected JS that scrolls the
 *   focused input into view (also on visualViewport resize).
 * - Injected viewport-meta fix for pages that declare a fixed
 *   desktop width (or none), and 16px inputs to stop focus zoom.
 * - Mobile UA for drives whose login page adapts to phones
 *   (Aliyun/Baidu passport/123/Tianyi); desktop UA where the driver
 *   relies on the PC web session (Quark/115/139/Xunlei).
 * - Loading progress + main-frame error row with retry; popup
 *   windows (third-party/captcha) open in the same WebView.
 */
class CloudLoginActivity : Activity() {
    private lateinit var webView: LoginWebView
    private lateinit var progressBar: ProgressBar
    private lateinit var errorRow: LinearLayout
    private lateinit var errorText: TextView
    private var cookieUrls: List<String> = emptyList()
    private var markers: List<String> = emptyList()
    private var jsExtract: String = ""
    private var finished = false

    /** WebView destroyed (onDestroy / renderer death): async
     * callbacks (poll, cookie clear, JS evaluate) must check this
     * before touching the WebView. */
    @Volatile
    private var destroyed = false
    private var loginClickAttempts = 0
    private val handler = Handler(Looper.getMainLooper())

    /** Auto-return stability gate (v0.28.8): the harvested
     * cookie/js signature must repeat unchanged on a later poll
     * before we finish. Login pages commonly set the marker cookie
     * / token first and the paired segment (__puus, STOKEN, the
     * 139 authorization companion cookies, refresh_token) a beat
     * later; returning on first sight harvested a half credential
     * that then failed verification or spider auth. Manual 完成
     * bypasses the gate. The signature is only compared, never
     * logged. */
    private var lastAutoSignature: String? = null
    private var lastAutoSeenAtMs = 0L

    private val poll = object : Runnable {
        override fun run() {
            if (finished || destroyed) return
            checkLoggedIn(auto = true)
            handler.postDelayed(this, 1500)
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Keyboard shrinks the WebView instead of covering inputs;
        // also declared in the manifest, set here as a belt-and-braces.
        window.setSoftInputMode(
            WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE or
                WindowManager.LayoutParams.SOFT_INPUT_STATE_HIDDEN
        )

        val url = intent.getStringExtra(EXTRA_URL) ?: ""
        val title = intent.getStringExtra(EXTRA_TITLE) ?: "登录"
        cookieUrls = intent.getStringArrayListExtra(EXTRA_COOKIE_URLS) ?: emptyList()
        markers = intent.getStringArrayListExtra(EXTRA_MARKERS) ?: emptyList()
        jsExtract = intent.getStringExtra(EXTRA_JS_EXTRACT) ?: ""

        if (!isAllowed(url)) {
            Toast.makeText(this, "登录地址不在官方域名白名单内", Toast.LENGTH_LONG).show()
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
        val titleView = TextView(this).apply {
            text = title
            textSize = 16f
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        val done = Button(this).apply {
            text = "完成"
            setOnClickListener { checkLoggedIn(auto = false) }
        }
        bar.addView(cancel)
        bar.addView(titleView)
        bar.addView(done)
        val hint = TextView(this).apply {
            text = "已直达官网登录页：在官方页面用手机号 + 短信验证码登录，成功后自动返回；" +
                "页面可双指缩放、上下左右滑动，点输入框键盘弹出时页面会自动滚动。" +
                "若已看到文件列表却没自动返回，点右上角「完成」。"
            textSize = 12f
            setPadding(24, 0, 24, 12)
        }
        progressBar = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
            max = 100
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        }
        errorText = TextView(this).apply {
            textSize = 13f
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        val retry = Button(this).apply {
            text = "重试"
            setOnClickListener {
                errorRow.visibility = View.GONE
                if (!destroyed && ::webView.isInitialized) webView.reload()
            }
        }
        errorRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(24, 4, 16, 8)
            visibility = View.GONE
            addView(errorText)
            addView(retry)
        }

        webView = LoginWebView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f
            )
            isFocusable = true
            isFocusableInTouchMode = true
            isVerticalScrollBarEnabled = true
            isHorizontalScrollBarEnabled = true
            overScrollMode = View.OVER_SCROLL_ALWAYS
            settings.apply {
                javaScriptEnabled = true
                domStorageEnabled = true
                databaseEnabled = true
                // Pinch zoom without the on-screen +/- buttons.
                setSupportZoom(true)
                builtInZoomControls = true
                displayZoomControls = false
                // Fit wide desktop pages to the screen first; the
                // user can then pinch in on the login form.
                useWideViewPort = true
                loadWithOverviewMode = true
                textZoom = 100
                layoutAlgorithm = WebSettings.LayoutAlgorithm.NORMAL
                loadsImagesAutomatically = true
                javaScriptCanOpenWindowsAutomatically = true
                // Popups are routed into this same WebView below.
                setSupportMultipleWindows(true)
                userAgentString = userAgentFor(url)
            }
            webChromeClient = object : WebChromeClient() {
                override fun onProgressChanged(view: WebView?, newProgress: Int) {
                    progressBar.progress = newProgress
                    progressBar.visibility = if (newProgress in 1..99) View.VISIBLE else View.GONE
                }

                override fun onCreateWindow(
                    view: WebView?,
                    isDialog: Boolean,
                    isUserGesture: Boolean,
                    resultMsg: Message?
                ): Boolean {
                    // Third-party / captcha popups load in-place
                    // instead of being dropped (which left the login
                    // stuck). The allow-list still applies via
                    // shouldOverrideUrlLoading on the main WebView.
                    val transport = resultMsg?.obj as? WebView.WebViewTransport
                        ?: return false
                    transport.webView = webView
                    resultMsg.sendToTarget()
                    return true
                }
            }
            webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(
                    view: WebView?,
                    request: WebResourceRequest?
                ): Boolean {
                    val target = request?.url?.toString() ?: return true
                    if (target == "about:blank") return false
                    // Block non-http(s) app jumps; allow only official hosts.
                    return !isAllowed(target)
                }

                override fun onPageStarted(view: WebView?, pageUrl: String?, favicon: android.graphics.Bitmap?) {
                    errorRow.visibility = View.GONE
                    progressBar.visibility = View.VISIBLE
                }

                override fun onPageFinished(view: WebView?, pageUrl: String?) {
                    progressBar.visibility = View.GONE
                    injectPageFixes()
                    maybeOpenLoginEntry(pageUrl ?: "")
                    checkLoggedIn(auto = true)
                }

                override fun onReceivedError(
                    view: WebView?,
                    request: WebResourceRequest?,
                    error: WebResourceError?
                ) {
                    if (request?.isForMainFrame != true) return
                    progressBar.visibility = View.GONE
                    errorText.text = "官方登录页加载失败（${error?.description ?: "网络错误"}），" +
                        "请检查网络后点「重试」。"
                    errorRow.visibility = View.VISIBLE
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
                        "cloud login renderer gone didCrash=" +
                            (detail?.didCrash() ?: false)
                    )
                    NativeErrorLog.append(
                        cacheDir,
                        "CloudLoginRendererGone",
                        "网盘登录渲染进程退出 didCrash=" +
                            (detail?.didCrash() ?: false)
                    )
                    handler.removeCallbacks(poll)
                    if (!finished) {
                        finished = true
                        Toast.makeText(
                            this@CloudLoginActivity,
                            "登录页渲染进程异常退出，已取消登录（可重试）",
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
        root.addView(progressBar)
        root.addView(errorRow)
        root.addView(webView)
        setContentView(root)
        webView.requestFocus()

        val cookies = CookieManager.getInstance()
        cookies.setAcceptCookie(true)
        cookies.setAcceptThirdPartyCookies(webView, true)
        WebStorage.getInstance().deleteAllData()
        cookies.removeAllCookies {
            cookies.flush()
            if (!finished && !destroyed) {
                webView.loadUrl(url)
                handler.removeCallbacks(poll)
                handler.postDelayed(poll, 2500)
            }
        }
    }

    /**
     * Mobile UA where the official login page is phone-adapted;
     * desktop UA where the Dart driver relies on the PC web
     * session/cookies or localStorage shape (Quark/115/139/Xunlei).
     */
    private fun userAgentFor(url: String): String {
        val host = try {
            Uri.parse(url).host?.lowercase() ?: ""
        } catch (e: Exception) {
            ""
        }
        val mobile = MOBILE_UA_SUFFIXES.any { host == it || host.endsWith(".$it") }
        return if (mobile) MOBILE_UA else DESKTOP_UA
    }

    /**
     * Viewport + input-focus fixes, injected after each page load.
     * Idempotent via a window flag; only touches layout, never
     * credentials or page logic.
     */
    private fun injectPageFixes() {
        if (!::webView.isInitialized || finished || destroyed) return
        webView.evaluateJavascript(PAGE_FIX_JS, null)
    }

    /**
     * SPA drives (Quark/115/139/Xunlei) serve the login form/modal
     * from the official root; if no input is visible yet, tap the
     * page's own 「登录」 entry once or twice so the user lands on
     * the form instead of hunting for the button on a desktop page.
     */
    private fun maybeOpenLoginEntry(pageUrl: String) {
        if (finished || destroyed || loginClickAttempts >= 2) return
        val host = try {
            Uri.parse(pageUrl).host?.lowercase() ?: ""
        } catch (e: Exception) {
            ""
        }
        if (AUTO_LOGIN_CLICK_SUFFIXES.none { host == it || host.endsWith(".$it") }) return
        loginClickAttempts++
        handler.postDelayed({
            if (!finished && !destroyed && ::webView.isInitialized) {
                webView.evaluateJavascript(LOGIN_CLICK_JS, null)
            }
        }, 1200)
    }

    private fun isAllowed(url: String): Boolean {
        val uri = try {
            Uri.parse(url)
        } catch (e: Exception) {
            return false
        }
        if (uri.scheme != "https" && uri.scheme != "http") return false
        val host = uri.host?.lowercase() ?: return false
        return ALLOWED_SUFFIXES.any { host == it || host.endsWith(".$it") }
    }

    /** Merged "a=1; b=2" cookie string across [cookieUrls]. */
    private fun harvestCookies(): String {
        val manager = CookieManager.getInstance()
        val pairs = LinkedHashMap<String, String>()
        for (u in cookieUrls) {
            val raw = manager.getCookie(u) ?: continue
            for (part in raw.split(";")) {
                val trimmed = part.trim()
                val eq = trimmed.indexOf('=')
                if (eq > 0) pairs[trimmed.substring(0, eq)] = trimmed.substring(eq + 1)
            }
        }
        return pairs.entries.joinToString("; ") { "${it.key}=${it.value}" }
    }

    private fun hasMarkers(cookie: String): Boolean =
        markers.isNotEmpty() && markers.all { name ->
            cookie.split(";").any { it.trim().startsWith("$name=") && it.trim().length > name.length + 1 }
        }

    /** True when [signature] was already seen >=1s ago unchanged,
     * i.e. the page has stopped writing login cookies/tokens. */
    private fun autoSignatureStable(signature: String): Boolean {
        val now = android.os.SystemClock.elapsedRealtime()
        val stable = signature == lastAutoSignature &&
            now - lastAutoSeenAtMs >= 1000
        if (signature != lastAutoSignature) {
            lastAutoSignature = signature
            lastAutoSeenAtMs = now
        }
        return stable
    }

    /**
     * auto=true: finish only when a login marker/token is present.
     * auto=false (user tapped 完成): always return what we have and let
     * Dart verify/explain.
     */
    private fun checkLoggedIn(auto: Boolean) {
        if (finished || destroyed || !::webView.isInitialized) return
        val cookie = harvestCookies()
        if (jsExtract.isEmpty()) {
            if (!auto) {
                finishOk(cookie, "")
            } else if (hasMarkers(cookie) && autoSignatureStable(cookie)) {
                finishOk(harvestCookies(), "")
            }
            return
        }
        webView.evaluateJavascript(jsExtract) { value ->
            if (finished || destroyed) return@evaluateJavascript
            // evaluateJavascript returns a JSON-encoded string.
            val jsValue = value
                ?.removeSurrounding("\"")
                ?.replace("\\\"", "\"")
                ?.replace("\\\\", "\\")
                ?: ""
            val cleanJs = if (jsValue == "null") "" else jsValue
            if (!auto) {
                finishOk(harvestCookies(), cleanJs)
            } else if (cleanJs.isNotEmpty() || hasMarkers(cookie)) {
                val freshCookie = harvestCookies()
                if (autoSignatureStable(freshCookie + "\n" + cleanJs)) {
                    finishOk(freshCookie, cleanJs)
                }
            }
        }
    }

    private fun finishOk(cookie: String, jsValue: String) {
        if (finished) return
        finished = true
        handler.removeCallbacks(poll)
        CookieManager.getInstance().flush()
        setResult(
            RESULT_OK,
            Intent().putExtra(EXTRA_RESULT_COOKIE, cookie)
                .putExtra(EXTRA_RESULT_JS, jsValue)
        )
        finish()
    }

    private fun finishCanceled() {
        if (finished) return
        finished = true
        handler.removeCallbacks(poll)
        // Persist whatever session cookies exist; cancelling must
        // not silently drop a just-completed login's cookies from
        // the WebView store (the next login attempt clears first,
        // so this cannot resurrect a stale session as a fresh one).
        CookieManager.getInstance().flush()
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
        // Flush cookies to disk before backgrounding: session
        // cookies (139 authorization included) otherwise live only
        // in memory and die with the process if the user switches
        // away mid-login (e.g. to read the SMS code).
        try {
            CookieManager.getInstance().flush()
        } catch (_: Throwable) {
        }
        // Stop the 1.5s login poll + page timers while backgrounded.
        handler.removeCallbacks(poll)
        if (!destroyed && ::webView.isInitialized) {
            try {
                webView.onPause()
            } catch (_: Throwable) {
            }
        }
    }

    override fun onResume() {
        super.onResume()
        if (destroyed || !::webView.isInitialized) return
        try {
            webView.onResume()
        } catch (_: Throwable) {
        }
        if (!finished) {
            handler.removeCallbacks(poll)
            handler.postDelayed(poll, 1500)
        }
    }

    /** Detach from the view tree first, then destroy (destroying a
     * still-attached WebView is a known native-crash shape). */
    private fun destroyWebView() {
        if (destroyed) return
        destroyed = true
        handler.removeCallbacksAndMessages(null)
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
        handler.removeCallbacks(poll)
        destroyWebView()
        super.onDestroy()
    }

    /**
     * WebView that keeps every touch for itself: the parent layout
     * must not intercept scrolls, pinch zoom, or slider/captcha
     * drags (the "page can't be moved" complaint).
     */
    private class LoginWebView(context: Context) : WebView(context) {
        @SuppressLint("ClickableViewAccessibility")
        override fun onTouchEvent(event: MotionEvent): Boolean {
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN, MotionEvent.ACTION_MOVE ->
                    parent?.requestDisallowInterceptTouchEvent(true)
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL ->
                    parent?.requestDisallowInterceptTouchEvent(false)
            }
            if (event.actionMasked == MotionEvent.ACTION_DOWN && !hasFocus()) {
                requestFocus()
            }
            return super.onTouchEvent(event)
        }
    }

    companion object {
        private const val TAG = "CloudLoginActivity"
        const val EXTRA_URL = "url"
        const val EXTRA_TITLE = "title"
        const val EXTRA_COOKIE_URLS = "cookieUrls"
        const val EXTRA_MARKERS = "markers"
        const val EXTRA_JS_EXTRACT = "jsExtract"
        const val EXTRA_RESULT_COOKIE = "cookie"
        const val EXTRA_RESULT_JS = "jsValue"

        // Official drive hosts only (login pages may hop between
        // subdomains, e.g. passport.* / pan.* / drive-pc.*).
        private val ALLOWED_SUFFIXES = listOf(
            "aliyundrive.com", "alipan.com",
            "quark.cn", "115.com", "189.cn",
            "baidu.com", "123pan.com", "123pan.cn",
            "139.com", "10086.cn", "xunlei.com",
            "uc.cn", "bilibili.com", "guangyapan.com"
        )

        // Phone-adapted official login pages get a mobile UA.
        private val MOBILE_UA_SUFFIXES = listOf(
            "aliyundrive.com", "alipan.com",
            "baidu.com", "123pan.com", "123pan.cn", "189.cn"
        )

        // SPA roots where the login entry may need one tap.
        private val AUTO_LOGIN_CLICK_SUFFIXES = listOf(
            "quark.cn", "115.com", "139.com", "xunlei.com",
            "uc.cn", "guangyapan.com"
        )

        private const val DESKTOP_UA =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
                "(KHTML, like Gecko) Chrome/124.0 Safari/537.36"

        private const val MOBILE_UA =
            "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 " +
                "(KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36"

        // - Fix missing/fixed-desktop-width viewport meta so the page
        //   lays out at device width (zoom stays available).
        // - 16px inputs stop Android auto-zoom on focus, which made
        //   SMS-code fields jump/shrink.
        // - Scroll the focused input to the centre when the keyboard
        //   opens or the visual viewport shrinks.
        private const val PAGE_FIX_JS = """
(function(){
  try{
    var m=document.querySelector('meta[name="viewport"]');
    var c=m?(m.getAttribute('content')||''):'';
    var fixed=/width\s*=\s*(\d+)/.exec(c);
    if(!m||(fixed&&parseInt(fixed[1],10)>600)||c.indexOf('width=device-width')<0){
      if(!m){m=document.createElement('meta');m.name='viewport';
        (document.head||document.documentElement).appendChild(m);}
      m.setAttribute('content','width=device-width, initial-scale=1, maximum-scale=5, user-scalable=yes');
    }
    if(window.__mochiLoginFix)return;
    window.__mochiLoginFix=true;
    var s=document.createElement('style');
    s.textContent='html{-webkit-text-size-adjust:100%;}'+
      'input,textarea,select{font-size:16px !important;}';
    (document.head||document.documentElement).appendChild(s);
    function reveal(el){
      if(!el||!el.scrollIntoView)return;
      setTimeout(function(){
        try{el.scrollIntoView({block:'center',behavior:'smooth'});}catch(e){
          try{el.scrollIntoView();}catch(e2){}
        }
      },300);
    }
    document.addEventListener('focusin',function(e){
      var t=e.target;
      if(t&&(t.tagName==='INPUT'||t.tagName==='TEXTAREA'||t.isContentEditable))reveal(t);
    },true);
    if(window.visualViewport){
      window.visualViewport.addEventListener('resize',function(){
        var a=document.activeElement;
        if(a&&(a.tagName==='INPUT'||a.tagName==='TEXTAREA'))reveal(a);
      });
    }
  }catch(e){}
})();
"""

        // Tap the page's own login entry only when no login input is
        // visible yet (SPA root landing), preferring entries in the
        // upper part of the viewport over footer links.
        private const val LOGIN_CLICK_JS = """
(function(){
  try{
    function visible(el){
      if(!el)return false;
      var r=el.getBoundingClientRect();
      var st=window.getComputedStyle(el);
      return r.width>0&&r.height>0&&st.display!=='none'&&st.visibility!=='hidden';
    }
    var inputs=document.querySelectorAll('input');
    for(var i=0;i<inputs.length;i++){
      var t=(inputs[i].type||'').toLowerCase();
      if((t==='tel'||t==='text'||t==='password'||t==='number'||t==='')&&visible(inputs[i]))return;
    }
    var els=document.querySelectorAll('a,button,div,span');
    var best=null,bestScore=1e9;
    for(var j=0;j<els.length;j++){
      var el=els[j];
      var txt=(el.textContent||'').trim();
      if(txt!=='登录'&&txt!=='立即登录'&&txt!=='手机号登录'&&txt!=='短信登录')continue;
      if(!visible(el))continue;
      var r=el.getBoundingClientRect();
      if(r.top>window.innerHeight*0.6)continue;
      var score=r.top+(el.children.length*50);
      if(score<bestScore){bestScore=score;best=el;}
    }
    if(best)best.click();
  }catch(e){}
})();
"""
    }
}
