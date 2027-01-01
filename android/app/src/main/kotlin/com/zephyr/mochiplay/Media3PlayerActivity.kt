package com.zephyr.mochiplay

import android.app.Activity
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.Gravity
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.TextView
import android.widget.Toast
import androidx.annotation.OptIn
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.ui.PlayerView
import org.json.JSONObject

/**
 * Media3 (ExoPlayer) second playback engine.
 *
 * Opt-in only: Dart launches this via the `mochiplay/media3`
 * MethodChannel when settings.playerEngine == 'media3'; mpv
 * (media_kit PlayerPage) remains the default and owns episode
 * selection, resume/progress, subtitles and cross-source
 * fallback. This activity plays exactly one direct/HLS URL
 * handed over in the intent:
 *   EXTRA_URL     String  stream URL (required)
 *   EXTRA_TITLE   String  display title (optional)
 *   EXTRA_HEADERS String  JSON object of HTTP headers (optional)
 */
@OptIn(UnstableApi::class)
class Media3PlayerActivity : Activity() {

    private var player: ExoPlayer? = null
    private var playerView: PlayerView? = null
    private var wasPlayingBeforePause = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        hideSystemBars()

        val url = intent?.getStringExtra(EXTRA_URL)?.trim().orEmpty()
        val title = intent?.getStringExtra(EXTRA_TITLE)?.trim().orEmpty()
        if (url.isEmpty()) {
            Toast.makeText(this, "Media3：没有可播放地址", Toast.LENGTH_LONG).show()
            finish()
            return
        }

        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT
            )
        }
        val view = PlayerView(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT
            )
            useController = true
            setShowBuffering(PlayerView.SHOW_BUFFERING_WHEN_PLAYING)
            keepScreenOn = true
        }
        playerView = view
        root.addView(view)
        if (title.isNotEmpty()) {
            root.addView(TextView(this).apply {
                text = title
                setTextColor(Color.WHITE)
                textSize = 15f
                setShadowLayer(4f, 0f, 1f, Color.BLACK)
                setPadding(48, 28, 48, 0)
                maxLines = 1
                ellipsize = android.text.TextUtils.TruncateAt.END
                layoutParams = FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    Gravity.TOP
                )
            })
        }
        setContentView(root)

        val headers = parseHeaders(intent?.getStringExtra(EXTRA_HEADERS))
        // User-Agent goes through setUserAgent; leaving it in the
        // default request properties too would send it twice.
        val userAgent = headers.entries
            .firstOrNull { it.key.equals("User-Agent", ignoreCase = true) }
            ?.value
        val requestProperties = headers.filterKeys {
            !it.equals("User-Agent", ignoreCase = true)
        }
        val dataSourceFactory = DefaultHttpDataSource.Factory()
            .setAllowCrossProtocolRedirects(true)
            .setConnectTimeoutMs(15_000)
            .setReadTimeoutMs(20_000)
            .apply {
                if (!userAgent.isNullOrBlank()) setUserAgent(userAgent)
                if (requestProperties.isNotEmpty()) {
                    setDefaultRequestProperties(requestProperties)
                }
            }

        val mediaItem = MediaItem.Builder()
            .setUri(Uri.parse(url))
            .apply {
                if (isHls(url)) setMimeType(MimeTypes.APPLICATION_M3U8)
            }
            .build()
        val mediaSource: MediaSource = if (isHls(url)) {
            HlsMediaSource.Factory(dataSourceFactory)
                .createMediaSource(mediaItem)
        } else {
            ProgressiveMediaSource.Factory(dataSourceFactory)
                .createMediaSource(mediaItem)
        }

        val exoPlayer = ExoPlayer.Builder(this).build()
        player = exoPlayer
        exoPlayer.addListener(object : Player.Listener {
            override fun onPlayerError(error: PlaybackException) {
                val detail = error.message ?: error.errorCodeName
                Toast.makeText(
                    this@Media3PlayerActivity,
                    "Media3 播放失败：$detail（可返回切回 mpv 内核）",
                    Toast.LENGTH_LONG
                ).show()
            }
        })
        view.player = exoPlayer
        exoPlayer.setMediaSource(mediaSource)
        exoPlayer.prepare()
        exoPlayer.playWhenReady = true
    }

    override fun onPause() {
        super.onPause()
        player?.let {
            wasPlayingBeforePause = it.playWhenReady
            it.playWhenReady = false
        }
    }

    override fun onResume() {
        super.onResume()
        hideSystemBars()
        if (wasPlayingBeforePause) {
            player?.playWhenReady = true
            wasPlayingBeforePause = false
        }
    }

    override fun onDestroy() {
        playerView?.player = null
        player?.release()
        player = null
        playerView = null
        super.onDestroy()
    }

    private fun hideSystemBars() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.setDecorFitsSystemWindows(false)
            window.insetsController?.apply {
                hide(WindowInsets.Type.systemBars())
                systemBarsBehavior =
                    WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = (
                android.view.View.SYSTEM_UI_FLAG_FULLSCREEN
                    or android.view.View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                    or android.view.View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                    or android.view.View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                    or android.view.View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                    or android.view.View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                )
        }
    }

    private fun parseHeaders(json: String?): Map<String, String> {
        if (json.isNullOrBlank()) return emptyMap()
        return try {
            val obj = JSONObject(json)
            buildMap {
                val keys = obj.keys()
                while (keys.hasNext()) {
                    val key = keys.next()
                    val value = obj.optString(key)
                    if (key.isNotBlank() && value.isNotEmpty()) {
                        put(key, value)
                    }
                }
            }
        } catch (_: Exception) {
            emptyMap()
        }
    }

    private fun isHls(url: String): Boolean {
        val path = try {
            Uri.parse(url).path?.lowercase().orEmpty()
        } catch (_: Exception) {
            url.lowercase().substringBefore('?')
        }
        return path.endsWith(".m3u8") || path.contains(".m3u8/")
    }

    companion object {
        const val EXTRA_URL = "url"
        const val EXTRA_TITLE = "title"
        const val EXTRA_HEADERS = "headers"
    }
}
