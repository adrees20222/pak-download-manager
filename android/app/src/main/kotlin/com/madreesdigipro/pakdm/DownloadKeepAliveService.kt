package com.madreesdigipro.pakdm

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager

/**
 * Foreground keep-alive service for active Android downloads.
 *
 * Lifecycle guarantees:
 * - WakeLock & WifiLock are acquired once when activeCount transitions 0 -> 1,
 *   renewed via a single 45-minute timer only while activeCount > 0, and released
 *   immediately on activeCount == 0 or service destroy (no per-tick lock churn).
 * - Notification "Pause All" dispatches [onPauseAllRequested] to Flutter so active
 *   transfers checkpoint and pause cleanly (preserving .pak.part) before stopping.
 * - Note (Android 15+): `dataSync` foreground services are subject to the OS
 *   6-hour/24h runtime quota; multi-hour transfers will migrate to Android 14+
 *   User-Initiated Data Transfer (UIDT) jobs in a future stage.
 */
class DownloadKeepAliveService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var locksAcquired: Boolean = false
    private var currentActiveCount: Int = 0
    private val mainHandler = Handler(Looper.getMainLooper())

    private val lockRenewRunnable = object : Runnable {
        override fun run() {
            if (isRunning && currentActiveCount > 0) {
                try {
                    wakeLock?.let { wl ->
                        if (wl.isHeld) wl.release()
                        wl.acquire(WAKE_LOCK_TIMEOUT_MS)
                    }
                } catch (_: Exception) {}
                mainHandler.postDelayed(this, LOCK_RENEW_INTERVAL_MS)
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureChannels(this)
        startForeground(
            NOTIFICATION_ID,
            buildProgressNotification(this, 1, null, -1, null)
        )
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action
        if (action == actionPauseAll(this) || action == ACTION_PAUSE_ALL) {
            onPauseAllRequested?.invoke()
            currentActiveCount = 0
            releaseLocks()
            stopSelf()
            return START_NOT_STICKY
        }
        if (action == actionStop(this) || action == ACTION_STOP) {
            currentActiveCount = 0
            releaseLocks()
            stopSelf()
            return START_NOT_STICKY
        }

        val activeCount = intent?.getIntExtra("activeCount", 1) ?: 1
        currentActiveCount = activeCount
        if (activeCount <= 0) {
            releaseLocks()
            stopSelf()
            return START_NOT_STICKY
        }

        isRunning = true
        ensureChannels(this)
        val title = intent?.getStringExtra("title")
        val progress = intent?.getIntExtra("progress", -1) ?: -1
        val detail = intent?.getStringExtra("detail")

        startForeground(
            NOTIFICATION_ID,
            buildProgressNotification(this, activeCount, title, progress, detail)
        )

        if (!locksAcquired) {
            acquireLocks()
        }
        return START_STICKY
    }

    private fun acquireLocks() {
        if (locksAcquired) return
        locksAcquired = true
        val pm = getSystemService(POWER_SERVICE) as PowerManager
        wakeLock = pm.newWakeLock(
            PowerManager.PARTIAL_WAKE_LOCK,
            "${packageName}::BackgroundDownloadLock"
        ).apply {
            setReferenceCounted(false)
            acquire(WAKE_LOCK_TIMEOUT_MS)
        }
        val wm = applicationContext.getSystemService(WIFI_SERVICE) as? WifiManager
        @Suppress("DEPRECATION")
        val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            WifiManager.WIFI_MODE_FULL_LOW_LATENCY
        } else {
            WifiManager.WIFI_MODE_FULL_HIGH_PERF
        }
        wifiLock = wm?.createWifiLock(mode, "${packageName}::WifiLock")?.apply {
            setReferenceCounted(false)
            acquire()
        }
        mainHandler.removeCallbacks(lockRenewRunnable)
        mainHandler.postDelayed(lockRenewRunnable, LOCK_RENEW_INTERVAL_MS)
    }

    private fun releaseLocks() {
        mainHandler.removeCallbacks(lockRenewRunnable)
        locksAcquired = false
        try {
            wakeLock?.let { if (it.isHeld) it.release() }
        } catch (_: Exception) {}
        try {
            wifiLock?.let { if (it.isHeld) it.release() }
        } catch (_: Exception) {}
        wakeLock = null
        wifiLock = null
    }

    override fun onDestroy() {
        isRunning = false
        currentActiveCount = 0
        releaseLocks()
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL_ID = "pakdm_bg_downloads"
        private const val EVENTS_CHANNEL_ID = "pakdm_download_events"
        private const val NOTIFICATION_ID = 41788
        private const val WAKE_LOCK_TIMEOUT_MS = 55 * 60 * 1000L
        private const val LOCK_RENEW_INTERVAL_MS = 45 * 60 * 1000L
        const val ACTION_STOP = "com.madreesdigipro.pakdm.ACTION_STOP_SERVICE"
        const val ACTION_PAUSE_ALL = "com.madreesdigipro.pakdm.ACTION_PAUSE_ALL"

        fun actionStop(ctx: Context): String = "${ctx.packageName}.ACTION_STOP_SERVICE"
        fun actionPauseAll(ctx: Context): String = "${ctx.packageName}.ACTION_PAUSE_ALL"

        @Volatile
        var isRunning: Boolean = false

        @Volatile
        var onPauseAllRequested: (() -> Unit)? = null

        fun buildProgressNotification(
            ctx: Context,
            activeCount: Int,
            title: String?,
            progress: Int,
            detail: String?
        ): Notification {
            ensureChannels(ctx)
            val openIntent = Intent(ctx, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val pi = PendingIntent.getActivity(
                ctx,
                0,
                openIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(ctx, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(ctx)
            }
            val notifTitle = if (!title.isNullOrBlank()) title else "Pak Download Manager"
            val notifBody = if (!detail.isNullOrBlank()) {
                detail
            } else {
                "Downloading $activeCount file${if (activeCount == 1) "" else "s"} in background..."
            }
            builder
                .setContentTitle(notifTitle)
                .setContentText(notifBody)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentIntent(pi)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
            val pauseIntent = Intent(ctx, DownloadKeepAliveService::class.java).apply {
                action = actionPauseAll(ctx)
            }
            val pausePi = PendingIntent.getService(
                ctx,
                1,
                pauseIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            @Suppress("DEPRECATION")
            builder.addAction(0, "Pause All", pausePi)
            @Suppress("DEPRECATION")
            builder.addAction(0, "Open", pi)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
            }
            if (progress in 0..100) {
                builder.setProgress(100, progress, false)
            } else {
                builder.setProgress(100, 0, true)
            }
            return builder.build()
        }

        fun updateProgress(
            ctx: Context,
            activeCount: Int,
            title: String,
            progress: Int,
            detail: String
        ) {
            if (activeCount <= 0) {
                if (isRunning) {
                    ctx.stopService(Intent(ctx, DownloadKeepAliveService::class.java))
                }
                return
            }
            if (!isRunning) {
                val svc = Intent(ctx, DownloadKeepAliveService::class.java).apply {
                    putExtra("activeCount", activeCount)
                    putExtra("title", title)
                    putExtra("progress", progress)
                    putExtra("detail", detail)
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    ctx.startForegroundService(svc)
                } else {
                    ctx.startService(svc)
                }
            } else {
                val nm = ctx.getSystemService(NOTIFICATION_SERVICE) as NotificationManager
                nm.notify(
                    NOTIFICATION_ID,
                    buildProgressNotification(ctx, activeCount, title, progress, detail)
                )
            }
        }

        fun ensureChannels(ctx: Context) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val nm = ctx.getSystemService(NOTIFICATION_SERVICE) as NotificationManager
                if (nm.getNotificationChannel(CHANNEL_ID) == null) {
                    val ch = NotificationChannel(
                        CHANNEL_ID,
                        "Background Downloads",
                        NotificationManager.IMPORTANCE_LOW
                    )
                    nm.createNotificationChannel(ch)
                }
                if (nm.getNotificationChannel(EVENTS_CHANNEL_ID) == null) {
                    val ev = NotificationChannel(
                        EVENTS_CHANNEL_ID,
                        "Download Complete & Errors",
                        NotificationManager.IMPORTANCE_DEFAULT
                    )
                    nm.createNotificationChannel(ev)
                }
            }
        }

        fun showResultNotification(
            ctx: Context,
            notifId: Int,
            title: String,
            body: String,
            isError: Boolean
        ) {
            ensureChannels(ctx)
            val openIntent = Intent(ctx, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val pi = PendingIntent.getActivity(
                ctx,
                notifId,
                openIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(ctx, EVENTS_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(ctx)
            }
            val notif = builder
                .setContentTitle(if (isError) "Download Failed: $title" else "Download Complete: $title")
                .setContentText(body)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentIntent(pi)
                .setAutoCancel(true)
                .build()
            val nm = ctx.getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            nm.notify(42000 + (notifId and 0x0FFF), notif)
        }
    }
}
