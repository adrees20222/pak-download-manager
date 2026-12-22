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
import android.os.IBinder
import android.os.PowerManager

class DownloadKeepAliveService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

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
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }
        isRunning = true
        ensureChannels(this)
        val activeCount = intent?.getIntExtra("activeCount", 1) ?: 1
        val title = intent?.getStringExtra("title")
        val progress = intent?.getIntExtra("progress", -1) ?: -1
        val detail = intent?.getStringExtra("detail")

        startForeground(
            NOTIFICATION_ID,
            buildProgressNotification(this, activeCount, title, progress, detail)
        )

        if (wakeLock == null) {
            val pm = getSystemService(POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "PakDownloadManager::BackgroundDownloadLock"
            ).apply {
                acquire(60 * 60 * 1000L) // max 1h safety timeout
            }
        }
        if (wifiLock == null) {
            val wm = applicationContext.getSystemService(WIFI_SERVICE) as? WifiManager
            @Suppress("DEPRECATION")
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            wifiLock = wm?.createWifiLock(mode, "PakDownloadManager::WifiLock")?.apply {
                setReferenceCounted(false)
                acquire()
            }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        isRunning = false
        try {
            wakeLock?.let { if (it.isHeld) it.release() }
        } catch (_: Exception) {}
        try {
            wifiLock?.let { if (it.isHeld) it.release() }
        } catch (_: Exception) {}
        wakeLock = null
        wifiLock = null
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL_ID = "pakdm_bg_downloads"
        private const val EVENTS_CHANNEL_ID = "pakdm_download_events"
        private const val NOTIFICATION_ID = 41788
        const val ACTION_STOP = "com.madreesdigipro.pakdm.ACTION_STOP_SERVICE"

        @Volatile
        var isRunning: Boolean = false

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
            val stopIntent = Intent(ctx, DownloadKeepAliveService::class.java).apply {
                action = ACTION_STOP
            }
            val stopPi = PendingIntent.getService(
                ctx,
                1,
                stopIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            @Suppress("DEPRECATION")
            builder.addAction(0, "Pause / Stop", stopPi)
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
