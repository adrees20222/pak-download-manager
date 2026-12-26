package com.madreesdigipro.pakdm

import android.Manifest
import android.annotation.SuppressLint
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaMuxer
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.MediaStore
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer

class MainActivity : FlutterActivity() {
    private val channelName = "com.pakdm/share"
    private var sharedText: String? = null
    private var methodChannel: MethodChannel? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        extractSharedText(intent)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1001)
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        extractSharedText(intent)
        sharedText?.let { text ->
            methodChannel?.invokeMethod("onSharedText", text)
            sharedText = null
        }
    }

    override fun onDestroy() {
        DownloadKeepAliveService.onPauseAllRequested = null
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
        DownloadKeepAliveService.onPauseAllRequested = {
            runOnUiThread {
                methodChannel?.invokeMethod("pauseAllDownloads", null)
            }
        }
        methodChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "getInitialSharedText" -> {
                    result.success(sharedText)
                    sharedText = null
                }
                "getDeviceAbi" -> {
                    result.success(Build.SUPPORTED_ABIS.firstOrNull() ?: "arm64-v8a")
                }
                "scanMediaFile" -> {
                    val path = call.arguments as? String
                    if (!path.isNullOrBlank()) {
                        MediaScannerConnection.scanFile(this, arrayOf(path), null, null)
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                }
                "openUrl" -> {
                    val url = call.arguments as? String
                    if (!url.isNullOrBlank()) {
                        startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                }
                "moveTaskToBack" -> {
                    val moved = moveTaskToBack(true)
                    if (!moved) {
                        val home = Intent(Intent.ACTION_MAIN).apply {
                            addCategory(Intent.CATEGORY_HOME)
                            flags = Intent.FLAG_ACTIVITY_NEW_TASK
                        }
                        startActivity(home)
                    }
                    result.success(moved)
                }
                "isWifiConnected" -> {
                    val cm = getSystemService(CONNECTIVITY_SERVICE) as? ConnectivityManager
                    val net = cm?.activeNetwork
                    val caps = if (net != null) cm.getNetworkCapabilities(net) else null
                    val wifi = caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true ||
                        caps?.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) == true
                    result.success(wifi)
                }
                "startBackgroundService" -> {
                    val count = (call.arguments as? Number)?.toInt() ?: 1
                    val svc = Intent(this, DownloadKeepAliveService::class.java).apply {
                        putExtra("activeCount", count)
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        startForegroundService(svc)
                    } else {
                        startService(svc)
                    }
                    result.success(true)
                }
                "stopBackgroundService" -> {
                    stopService(Intent(this, DownloadKeepAliveService::class.java))
                    result.success(true)
                }
                "updateBackgroundProgress" -> {
                    val args = call.arguments as? Map<*, *>
                    val count = (args?.get("activeCount") as? Number)?.toInt() ?: 1
                    val title = args?.get("title") as? String ?: ""
                    val progress = (args?.get("progress") as? Number)?.toInt() ?: -1
                    val detail = args?.get("detail") as? String ?: ""
                    DownloadKeepAliveService.updateProgress(this, count, title, progress, detail)
                    result.success(true)
                }
                "showDownloadResult" -> {
                    val args = call.arguments as? Map<*, *>
                    val id = (args?.get("id") as? Number)?.toInt() ?: 1
                    val title = args?.get("title") as? String ?: "Download"
                    val body = args?.get("body") as? String ?: ""
                    val isError = args?.get("isError") as? Boolean ?: false
                    DownloadKeepAliveService.showResultNotification(this, id, title, body, isError)
                    result.success(true)
                }
                "muxAudioVideo" -> {
                    val args = call.arguments as? Map<*, *>
                    val videoPath = args?.get("videoPath") as? String
                    val audioPath = args?.get("audioPath") as? String
                    val outPath = args?.get("outPath") as? String
                    if (videoPath.isNullOrBlank() || audioPath.isNullOrBlank() || outPath.isNullOrBlank()) {
                        result.success(false)
                    } else {
                        Thread {
                            val ok = muxMp4AndAudio(videoPath, audioPath, outPath)
                            runOnUiThread { result.success(ok) }
                        }.start()
                    }
                }
                "muxAudioOnly" -> {
                    val args = call.arguments as? Map<*, *>
                    val audioPath = args?.get("audioPath") as? String
                    val outPath = args?.get("outPath") as? String
                    if (audioPath.isNullOrBlank() || outPath.isNullOrBlank()) {
                        result.success(false)
                    } else {
                        Thread {
                            val ok = muxAudioTrack(audioPath, outPath)
                            runOnUiThread { result.success(ok) }
                        }.start()
                    }
                }
                "finishTargetFd" -> {
                    val key = call.argument<String>("uri")
                    val uri = pendingOutputs[key]
                    if (uri == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                        result.success(false)
                    } else {
                        val done = runCatching {
                            if (call.argument<Boolean>("publish") == true) {
                                val values = ContentValues()
                                values.put(MediaStore.Downloads.IS_PENDING, 0)
                                contentResolver.update(uri, values, null, null) == 1
                            } else contentResolver.delete(uri, null, null) == 1
                        }.getOrDefault(false)
                        if (done) pendingOutputs.remove(key)
                        result.success(done)
                    }
                }
                "openTargetFd" -> {
                    val args = call.arguments as? Map<*, *>
                    val displayName = args?.get("filename") as? String ?: "download.bin"
                    val mimeType = args?.get("mimeType") as? String ?: "application/octet-stream"
                    val subDir = if (packageName.endsWith(".debug")) "PakDM_Debug" else "PakDM"
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        try {
                            val values = ContentValues().apply {
                                put(MediaStore.Downloads.IS_PENDING, 1)
                                put(MediaStore.Downloads.DISPLAY_NAME, displayName)
                                put(MediaStore.Downloads.MIME_TYPE, mimeType)
                                put(
                                    MediaStore.Downloads.RELATIVE_PATH,
                                    "${Environment.DIRECTORY_DOWNLOADS}/$subDir"
                                )
                            }
                            val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                            val pfd = uri?.let { runCatching { contentResolver.openFileDescriptor(it, "rw") }.getOrNull() }
                            if (uri != null && pfd != null) {
                                pendingOutputs[uri.toString()] = uri
                                // Transfers sole ownership of raw FD to Rust `OwnedFd`.
                                val rawFd = pfd.detachFd()
                                result.success(mapOf("fd" to rawFd, "uri" to uri.toString()))
                            } else {
                                if (uri != null) contentResolver.delete(uri, null, null)
                                result.success(null)
                            }
                        } catch (_: Exception) {
                            result.success(null)
                        }
                    } else {
                        result.success(null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private val pendingOutputs = mutableMapOf<String, Uri>()

    private fun muxMp4AndAudio(videoPath: String, audioPath: String, outPath: String): Boolean {
        val vExt = MediaExtractor()
        val aExt = MediaExtractor()
        var muxer: MediaMuxer? = null
        return try {
            vExt.setDataSource(videoPath)
            aExt.setDataSource(audioPath)
            muxer = MediaMuxer(outPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)

            var vTrack = -1
            for (i in 0 until vExt.trackCount) {
                val fmt = vExt.getTrackFormat(i)
                if ((fmt.getString(android.media.MediaFormat.KEY_MIME) ?: "").startsWith("video/")) {
                    vExt.selectTrack(i)
                    vTrack = muxer.addTrack(fmt)
                    break
                }
            }

            var aTrack = -1
            for (i in 0 until aExt.trackCount) {
                val fmt = aExt.getTrackFormat(i)
                if ((fmt.getString(android.media.MediaFormat.KEY_MIME) ?: "").startsWith("audio/")) {
                    aExt.selectTrack(i)
                    aTrack = muxer.addTrack(fmt)
                    break
                }
            }

            if (vTrack < 0 || aTrack < 0) return false
            muxer.start()

            val buf = ByteBuffer.allocate(1024 * 1024)
            val info = MediaCodec.BufferInfo()

            fun copyTrack(ext: MediaExtractor, outTrack: Int) {
                var lastPts = -1L
                while (true) {
                    val size = ext.readSampleData(buf, 0)
                    if (size < 0) break
                    var pts = ext.sampleTime
                    if (pts < 0L) pts = if (lastPts < 0L) 0L else lastPts + 1L
                    if (pts <= lastPts) pts = lastPts + 1L
                    lastPts = pts
                    info.offset = 0
                    info.size = size
                    info.presentationTimeUs = pts
                    info.flags = if ((ext.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0) {
                        MediaCodec.BUFFER_FLAG_KEY_FRAME
                    } else {
                        0
                    }
                    muxer.writeSampleData(outTrack, buf, info)
                    ext.advance()
                }
            }

            copyTrack(vExt, vTrack)
            copyTrack(aExt, aTrack)
            muxer.stop()
            true
        } catch (_: Exception) {
            false
        } finally {
            try { muxer?.release() } catch (_: Exception) {}
            try { vExt.release() } catch (_: Exception) {}
            try { aExt.release() } catch (_: Exception) {}
        }
    }

    private fun muxAudioTrack(audioPath: String, outPath: String): Boolean {
        val aExt = MediaExtractor()
        var muxer: MediaMuxer? = null
        return try {
            aExt.setDataSource(audioPath)
            muxer = MediaMuxer(outPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            var aTrack = -1
            for (i in 0 until aExt.trackCount) {
                val fmt = aExt.getTrackFormat(i)
                if ((fmt.getString(android.media.MediaFormat.KEY_MIME) ?: "").startsWith("audio/")) {
                    aExt.selectTrack(i)
                    aTrack = muxer.addTrack(fmt)
                    break
                }
            }
            if (aTrack < 0) return false
            muxer.start()
            val buf = ByteBuffer.allocate(512 * 1024)
            val info = MediaCodec.BufferInfo()
            var lastPts = -1L
            while (true) {
                val size = aExt.readSampleData(buf, 0)
                if (size < 0) break
                var pts = aExt.sampleTime
                if (pts < 0L) pts = if (lastPts < 0L) 0L else lastPts + 1L
                if (pts <= lastPts) pts = lastPts + 1L
                lastPts = pts
                info.offset = 0
                info.size = size
                info.presentationTimeUs = pts
                info.flags = if ((aExt.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0) {
                    MediaCodec.BUFFER_FLAG_KEY_FRAME
                } else {
                    0
                }
                muxer.writeSampleData(aTrack, buf, info)
                aExt.advance()
            }
            muxer.stop()
            true
        } catch (_: Exception) {
            false
        } finally {
            try { muxer?.release() } catch (_: Exception) {}
            try { aExt.release() } catch (_: Exception) {}
        }
    }

    private fun extractSharedText(intent: Intent?) {
        if (intent?.action == Intent.ACTION_SEND && intent.type == "text/plain") {
            sharedText = intent.getStringExtra(Intent.EXTRA_TEXT)
        }
    }
}
