package com.zephyr.mochiplay

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.IBinder
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * Foreground service that keeps the process alive while Dart-side
 * downloads run, and shows the progress notification with
 * pause/resume/cancel actions. The download logic itself lives in
 * Dart (download_service.dart); this service only provides
 * keep-alive + notification + platform helpers (download dir,
 * Wi-Fi check, notification permission) over `mochiplay/downloads`.
 *
 * If the process is killed anyway, Dart restores unfinished tasks
 * as paused from SharedPreferences on next launch.
 */
class DownloadService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Foreground-service start can throw on some OEM/Android
        // versions (type/permission/background restrictions); that
        // must degrade to "no keep-alive", never crash the app
        // mid-download (v0.22).
        try {
            return onStartCommandInner(intent)
        } catch (_: Throwable) {
            // Roll the running flag back + tell Dart (v0.24):
            // Dart set its _foregroundRunning=true before the
            // start result and never rolled back, so later
            // updates kept targeting a dead service.
            foregroundRunning = false
            notifyForegroundState(false)
            try {
                stopSelf()
            } catch (_: Throwable) {
            }
            return START_NOT_STICKY
        }
    }

    private fun onStartCommandInner(intent: Intent?): Int {
        when (intent?.action) {
            ACTION_PAUSE_ALL -> forwardAction("pauseAll")
            ACTION_RESUME_ALL -> forwardAction("resumeAll")
            ACTION_CANCEL_ALL -> forwardAction("cancelAll")
            ACTION_STOP -> {
                foregroundRunning = false
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }
            else -> {
                val title = intent?.getStringExtra(EXTRA_TITLE) ?: "正在下载"
                val text = intent?.getStringExtra(EXTRA_TEXT) ?: ""
                val percent = intent?.getIntExtra(EXTRA_PERCENT, -1) ?: -1
                ensureChannel(this)
                val notification = buildNotification(this, title, text, percent)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    // targetSdk 34+: type must be declared in the
                    // manifest (dataSync) and passed here.
                    startForeground(
                        NOTIFICATION_ID,
                        notification,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
                    )
                } else {
                    startForeground(NOTIFICATION_ID, notification)
                }
                foregroundRunning = true
            }
        }
        return START_NOT_STICKY
    }

    /**
     * dataSync FGS time limit (targetSdk 36: ~6h/day cap): the
     * system calls onTimeout and expects stopSelf() promptly —
     * ignoring it gets the process killed with an FGS timeout
     * crash (v0.24). Pause Dart downloads first so tasks persist
     * as paused/resumable, then stop.
     */
    override fun onTimeout(startId: Int, fgsType: Int) {
        handleTimeout()
    }

    @Deprecated("Deprecated in Java")
    override fun onTimeout(startId: Int) {
        handleTimeout()
    }

    private fun handleTimeout() {
        foregroundRunning = false
        NativeErrorLog.append(
            cacheDir,
            "DownloadFgsTimeout",
            "下载前台服务达到系统 dataSync 时限，已暂停下载并停止服务"
        )
        try {
            dartChannel?.invokeMethod("onNotificationAction", "pauseAll")
        } catch (_: Throwable) {
        }
        notifyForegroundState(false)
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (_: Throwable) {
        }
        stopSelf()
    }

    override fun onDestroy() {
        foregroundRunning = false
        super.onDestroy()
    }

    private fun forwardAction(action: String) {
        // Dart owns the task state; the notification buttons just
        // ask it to pause/resume/cancel. If Dart is gone the
        // service is pointless, so stop.
        val channel = dartChannel
        if (channel == null) {
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
            return
        }
        channel.invokeMethod("onNotificationAction", action)
        if (action == "pauseAll" || action == "cancelAll") {
            // Dart will also call stopForeground, but do not leave a
            // stale "downloading" notification if it is slow.
            val manager = getSystemService(NotificationManager::class.java)
            manager?.notify(
                NOTIFICATION_ID,
                buildNotification(
                    this,
                    if (action == "pauseAll") "下载已暂停" else "下载已取消",
                    "",
                    -1,
                    paused = action == "pauseAll"
                )
            )
        }
    }

    companion object {
        private const val CHANNEL = "mochiplay/downloads"
        private const val NOTIFICATION_CHANNEL_ID = "mochiplay_downloads"
        private const val NOTIFICATION_ID = 4715
        private const val ACTION_PAUSE_ALL = "com.zephyr.mochiplay.DOWNLOAD_PAUSE_ALL"
        private const val ACTION_RESUME_ALL = "com.zephyr.mochiplay.DOWNLOAD_RESUME_ALL"
        private const val ACTION_CANCEL_ALL = "com.zephyr.mochiplay.DOWNLOAD_CANCEL_ALL"
        private const val ACTION_STOP = "com.zephyr.mochiplay.DOWNLOAD_STOP"
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_TEXT = "text"
        private const val EXTRA_PERCENT = "percent"
        private const val REQUEST_NOTIFICATIONS = 4716

        @Volatile
        private var dartChannel: MethodChannel? = null

        /** True only after startForeground actually succeeded;
         * rolled back on stop/timeout/failure (v0.24). */
        @Volatile
        private var foregroundRunning = false

        /** Weak wiring for Dart: it may listen for
         * onForegroundStateChanged {running} to roll back its
         * own _foregroundRunning flag; older Dart ignores it. */
        private fun notifyForegroundState(running: Boolean) {
            try {
                dartChannel?.invokeMethod(
                    "onForegroundStateChanged",
                    mapOf("running" to running)
                )
            } catch (_: Throwable) {
            }
        }

        /** Register the `mochiplay/downloads` channel (MainActivity). */
        fun register(messenger: BinaryMessenger, context: Context) {
            val channel = MethodChannel(messenger, CHANNEL)
            dartChannel = channel
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "getDownloadDir" -> result.success(downloadDir(context).absolutePath)
                    "isForegroundRunning" -> result.success(foregroundRunning)
                    "isWifi" -> result.success(isWifi(context))
                    "requestNotificationPermission" -> {
                        requestNotificationPermission(context)
                        result.success(null)
                    }
                    "startForeground", "updateForeground" -> {
                        val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                        val intent = Intent(context, DownloadService::class.java).apply {
                            putExtra(EXTRA_TITLE, args["title"] as? String ?: "正在下载")
                            putExtra(EXTRA_TEXT, args["text"] as? String ?: "")
                            putExtra(
                                EXTRA_PERCENT,
                                (args["percent"] as? Number)?.toInt() ?: -1
                            )
                        }
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                context.startForegroundService(intent)
                            } else {
                                context.startService(intent)
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            // e.g. ForegroundServiceStartNotAllowed on
                            // Android 12+ from background: downloads
                            // still run while the app is alive.
                            foregroundRunning = false
                            result.success(false)
                        }
                    }
                    "stopForeground" -> {
                        foregroundRunning = false
                        try {
                            context.startService(
                                Intent(context, DownloadService::class.java)
                                    .setAction(ACTION_STOP)
                            )
                        } catch (_: Exception) {
                            // Service may not be running; nothing to stop.
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        /** App-specific external dir (no storage permission needed,
         * survives cache clears, removed on uninstall). */
        private fun downloadDir(context: Context): File {
            val base = context.getExternalFilesDir(null) ?: context.filesDir
            return File(base, "downloads").apply { mkdirs() }
        }

        private fun isWifi(context: Context): Boolean {
            val cm = context.getSystemService(ConnectivityManager::class.java)
                ?: return true
            val network = cm.activeNetwork ?: return false
            val caps = cm.getNetworkCapabilities(network) ?: return false
            return caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
        }

        private fun requestNotificationPermission(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
            val activity = context as? Activity ?: return
            if (activity.checkSelfPermission(
                    Manifest.permission.POST_NOTIFICATIONS
                ) == PackageManager.PERMISSION_GRANTED
            ) {
                return
            }
            activity.requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                REQUEST_NOTIFICATIONS
            )
        }

        private fun ensureChannel(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val manager = context.getSystemService(NotificationManager::class.java)
                ?: return
            if (manager.getNotificationChannel(NOTIFICATION_CHANNEL_ID) != null) return
            manager.createNotificationChannel(
                NotificationChannel(
                    NOTIFICATION_CHANNEL_ID,
                    "离线下载",
                    NotificationManager.IMPORTANCE_LOW
                ).apply { description = "下载进度与控制" }
            )
        }

        private fun actionIntent(context: Context, action: String, code: Int): PendingIntent {
            val intent = Intent(context, DownloadService::class.java).setAction(action)
            return PendingIntent.getService(
                context,
                code,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
        }

        private fun buildNotification(
            context: Context,
            title: String,
            text: String,
            percent: Int,
            paused: Boolean = false
        ): Notification {
            val openIntent = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP
            }
            val contentIntent = PendingIntent.getActivity(
                context,
                0,
                openIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            @Suppress("DEPRECATION")
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, NOTIFICATION_CHANNEL_ID)
            } else {
                Notification.Builder(context)
            }
            builder
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setContentTitle(title)
                .setContentText(text)
                .setContentIntent(contentIntent)
                .setOngoing(!paused)
                .setOnlyAlertOnce(true)
            if (!paused) {
                if (percent in 0..100) {
                    builder.setProgress(100, percent, false)
                } else {
                    builder.setProgress(0, 0, true)
                }
                builder.addAction(
                    Notification.Action.Builder(
                        android.R.drawable.ic_media_pause,
                        "暂停全部",
                        actionIntent(context, ACTION_PAUSE_ALL, 1)
                    ).build()
                )
            } else {
                builder.addAction(
                    Notification.Action.Builder(
                        android.R.drawable.ic_media_play,
                        "继续全部",
                        actionIntent(context, ACTION_RESUME_ALL, 2)
                    ).build()
                )
            }
            builder.addAction(
                Notification.Action.Builder(
                    android.R.drawable.ic_menu_close_clear_cancel,
                    "取消全部",
                    actionIntent(context, ACTION_CANCEL_ALL, 3)
                ).build()
            )
            return builder.build()
        }
    }
}
