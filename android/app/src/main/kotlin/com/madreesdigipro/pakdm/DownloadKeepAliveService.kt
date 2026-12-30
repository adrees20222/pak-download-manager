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

    private fun stopForegroundCleanly(startId: Int? = null) {
        synchronized(lifecycleLock) {
            isRunning = false
            startPending = false
            stopPending = false
        }
        currentActiveCount = 0
        releaseLocks()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (_: Exception) {}
        if (startId != null) {
            stopSelf(startId)
        } else {
            stopSelf()
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureChannels(this)
        val activeCount = intent?.getIntExtra("activeCount", 1) ?: 1
        val title = intent?.getStringExtra("title")
        val progress = intent?.getIntExtra("progress", -1) ?: -1
        val detail = intent?.getStringExtra("detail")

        // Always satisfy the Android 12-17 startForegroundService() contract first
        // before deciding whether to stop cleanly on a fast-failing transfer.
        startForeground(
            NOTIFICATION_ID,
            buildProgressNotification(
                this,
                if (activeCount > 0) activeCount else 1,
                title,
                progress,
                detail
            )
        )

        val action = intent?.action
        if (action == actionPauseAll(this) || action == ACTION_PAUSE_ALL) {
            onPauseAllRequested?.invoke()
            stopForegroundCleanly(startId)
            return START_NOT_STICKY
        }
        if (action == actionStop(this) || action == ACTION_STOP) {
            stopForegroundCleanly(startId)
            return START_NOT_STICKY
        }

        val shouldAbort: Boolean
        synchronized(lifecycleLock) {
            if (stopPending || activeCount <= 0) {
                shouldAbort = true
            } else {
                isRunning = true
                startPending = false
                shouldAbort = false
            }
        }
        if (shouldAbort) {
            stopForegroundCleanly(startId)
            return START_NOT_STICKY
        }

        currentActiveCount = activeCount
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

    override fun onTimeout(startId: Int, fgsType: Int) {
        // Android 15+ (API 35) enforces a 6-hour dataSync FGS quota.
        // Signal Flutter to pause active tasks cleanly and stop foreground FIRST
        // so notification errors can never block stopSelf().
        onPauseAllRequested?.invoke()
        stopForegroundCleanly(startId)
        try {
            ensureChannels(this)
            val openIntent = Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val pi = PendingIntent.getActivity(
                this,
                42999,
                openIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, EVENTS_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this)
            }
            val notif = builder
                .setContentTitle("Downloads paused (Android background limit)")
                .setContentText("6-hour background transfer limit reached. Open PakDM to resume safely.")
                .setSmallIcon(R.drawable.ic_notification)
                .setContentIntent(pi)
                .setAutoCancel(true)
                .build()
            val nm = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            nm.notify(42999, notif)
        } catch (_: Exception) {}
    }

    override fun onDestroy() {
        synchronized(lifecycleLock) {
            isRunning = false
            startPending = false
            stopPending = false
        }
        currentActiveCount = 0
        releaseLocks()
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL_ID = "pakdm_bg_downloads"
        private const val EVENTS_CHANNEL_ID = "pakdm_download_events"
        private const val EVENTS_SILENT_CHANNEL_ID = "pakdm_download_events_silent"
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
        private var startPending: Boolean = false

        @Volatile
        private var stopPending: Boolean = false

        private val lifecycleLock = Any()

        @Volatile
        var onPauseAllRequested: (() -> Unit)? = null

        fun requestStart(
            ctx: Context,
            activeCount: Int,
            title: String? = null,
            progress: Int = -1,
            detail: String? = null
        ) {
            if (activeCount <= 0) {
                requestStop(ctx)
                return
            }
            val shouldStart: Boolean
            synchronized(lifecycleLock) {
                stopPending = false
                if (isRunning) {
                    shouldStart = false
                } else {
                    startPending = true
                    shouldStart = true
                }
            }
            if (shouldStart) {
                val svc = Intent(ctx, DownloadKeepAliveService::class.java).apply {
                    putExtra("activeCount", activeCount)
                    if (title != null) putExtra("title", title)
                    if (progress >= 0) putExtra("progress", progress)
                    if (detail != null) putExtra("detail", detail)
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

        fun requestStop(ctx: Context) {
            val shouldStopNow: Boolean
            synchronized(lifecycleLock) {
                if (isRunning) {
                    stopPending = false
                    startPending = false
                    shouldStopNow = true
                } else if (startPending) {
                    // Defer stopping until onStartCommand() runs startForeground()
                    // so Android 12-17 never throws ForegroundServiceDidNotStartInTimeException.
                    stopPending = true
                    shouldStopNow = false
                } else {
                    stopPending = false
                    shouldStopNow = false
                }
            }
            if (shouldStopNow) {
                ctx.stopService(Intent(ctx, DownloadKeepAliveService::class.java))
            }
        }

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
                .setSmallIcon(R.drawable.ic_notification)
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
                requestStop(ctx)
                return
            }
            requestStart(ctx, activeCount, title, progress, detail)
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
                if (nm.getNotificationChannel(EVENTS_SILENT_CHANNEL_ID) == null) {
                    val evSilent = NotificationChannel(
                        EVENTS_SILENT_CHANNEL_ID,
                        "Download Complete & Errors (Silent)",
                        NotificationManager.IMPORTANCE_LOW
                    ).apply {
                        setSound(null, null)
                    }
                    nm.createNotificationChannel(evSilent)
                }
            }
        }

        fun showResultNotification(
            ctx: Context,
            notifId: Int,
            title: String,
            body: String,
            isError: Boolean,
            playSound: Boolean = false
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
            val targetChannel = if (playSound) EVENTS_CHANNEL_ID else EVENTS_SILENT_CHANNEL_ID
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(ctx, targetChannel)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(ctx)
            }
            val notif = builder
                .setContentTitle(if (isError) "Download Failed: $title" else "Download Complete: $title")
                .setContentText(body)
                .setSmallIcon(R.drawable.ic_notification)
                .setContentIntent(pi)
                .setAutoCancel(true)
                .build()
            val nm = ctx.getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            nm.notify(42000 + (notifId and 0x0FFF), notif)
        }
    }
}
