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
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class MainActivity : FlutterActivity() {
    private val channelName = "com.pakdm/share"
    private val pickTorrentRequestCode = 1002
    private var sharedText: String? = null
    private var methodChannel: MethodChannel? = null
    private var pendingTorrentPickResult: MethodChannel.Result? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        extractSharedText(intent)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1001)
            }
        }
    }

    private var shareListenerReady = false

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        extractSharedText(intent)
        if (shareListenerReady) sharedText?.let { text ->
            methodChannel?.invokeMethod("onSharedText", text)
            sharedText = null
        }
    }

    override fun onDestroy() {
        DownloadKeepAliveService.onPauseAllRequested = null
        pendingTorrentPickResult?.success(null)
        pendingTorrentPickResult = null
        super.onDestroy()
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == pickTorrentRequestCode) {
            val cb = pendingTorrentPickResult
            pendingTorrentPickResult = null
            if (cb == null) return
            val uri = if (resultCode == RESULT_OK) data?.data else null
            if (uri == null) {
                cb.success(null)
                return
            }
            Thread {
                val outPath = runCatching {
                    val outFile = java.io.File(cacheDir, "picked_${System.currentTimeMillis()}.torrent")
                    contentResolver.openInputStream(uri)?.use { input ->
                        outFile.outputStream().use { output ->
                            input.copyTo(output)
                        }
                    }
                    outFile.absolutePath
                }.getOrNull()
                runOnUiThread { cb.success(outPath) }
            }.start()
        }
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
                    shareListenerReady = true
                    result.success(sharedText)
                    sharedText = null
                }
                "shareCompletedFile", "viewCompletedFile" -> {
                    try {
                        val value = requireNotNull(call.arguments as? String)
                        val uri = if (value.startsWith("content://")) {
                            Uri.parse(value).also {
                                require(it.authority == MediaStore.AUTHORITY)
                                requireNotNull(contentResolver.openFileDescriptor(it, "r")).close()
                            }
                        } else {
                            val file = java.io.File(value).canonicalFile
                            require(file.isFile && file.canRead())
                            androidx.core.content.FileProvider.getUriForFile(
                                this, "$packageName.completedfiles", file)
                        }
                        val mime = contentResolver.getType(uri) ?: "application/octet-stream"
                        val share = call.method == "shareCompletedFile"
                        val outgoing = if (share) {
                            Intent(Intent.ACTION_SEND).apply {
                                type = mime
                                putExtra(Intent.EXTRA_STREAM, uri)
                                clipData = android.content.ClipData.newUri(contentResolver, "Download", uri)
                            }
                        } else {
                            Intent(Intent.ACTION_VIEW).setDataAndType(uri, mime)
                        }
                        outgoing.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        startActivity(if (share) Intent.createChooser(outgoing, "Share download") else outgoing)
                        result.success(true)
                    } catch (_: Exception) {
                        result.error("FILE_UNAVAILABLE", "Unable to open this file", null)
                    }
                }
                "getDeviceAbi" -> {
                    result.success(Build.SUPPORTED_ABIS.firstOrNull() ?: "arm64-v8a")
                }
                "protectSecret" -> {
                    val plain = call.arguments as? String
                    if (plain == null) {
                        result.success(null)
                    } else {
                        result.success(protectWithKeystore(plain))
                    }
                }
                "unprotectSecret" -> {
                    val sealed = call.arguments as? String
                    if (sealed == null) {
                        result.success(null)
                    } else {
                        result.success(unprotectWithKeystore(sealed))
                    }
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
                "moveToBack", "moveTaskToBack" -> {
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
                    DownloadKeepAliveService.requestStart(this, count)
                    result.success(true)
                }
                "stopBackgroundService" -> {
                    DownloadKeepAliveService.requestStop(this)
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
                    val playSound = args?.get("playSound") as? Boolean ?: false
                    DownloadKeepAliveService.showResultNotification(this, id, title, body, isError, playSound)
                    result.success(true)
                }
                "getDeviceNetworkAndBattery" -> {
                    var isWifi = false
                    try {
                        val cm = getSystemService(android.content.Context.CONNECTIVITY_SERVICE) as android.net.ConnectivityManager
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            val net = cm.activeNetwork
                            val caps = if (net != null) cm.getNetworkCapabilities(net) else null
                            isWifi = caps?.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) == true
                        } else {
                            @Suppress("DEPRECATION")
                            isWifi = cm.activeNetworkInfo?.type == android.net.ConnectivityManager.TYPE_WIFI
                        }
                    } catch (_: SecurityException) {
                        isWifi = false
                    }
                    val bm = getSystemService(android.content.Context.BATTERY_SERVICE) as android.os.BatteryManager
                    val batteryPercent = bm.getIntProperty(android.os.BatteryManager.BATTERY_PROPERTY_CAPACITY)
                    val isCharging = bm.isCharging
                    result.success(
                        mapOf(
                            "isWifi" to isWifi,
                            "batteryPercent" to batteryPercent,
                            "isCharging" to isCharging
                        )
                    )
                }
                "pickTorrentFile" -> {
                    if (pendingTorrentPickResult != null) {
                        result.error("BUSY", "File picker already open", null)
                    } else {
                        pendingTorrentPickResult = result
                        val pickIntent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                            putExtra(
                                Intent.EXTRA_MIME_TYPES,
                                arrayOf("application/x-bittorrent", "application/octet-stream"),
                            )
                        }
                        @Suppress("DEPRECATION")
                        startActivityForResult(pickIntent, pickTorrentRequestCode)
                    }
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
                        ?: key?.takeIf { it.startsWith("content://") }?.let { runCatching { Uri.parse(it) }.getOrNull() }
                    if (uri == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                        result.success(false)
                    } else {
                        val done = runCatching {
                            if (call.argument<Boolean>("publish") == true) {
                                val values = ContentValues()
                                values.put(MediaStore.Downloads.IS_PENDING, 0)
                                contentResolver.update(uri, values, null, null) == 1
                            } else {
                                // A delayed cancellation must never delete a published file.
                                contentResolver.delete(uri, "is_pending = ?", arrayOf("1")) == 1
                            }
                        }.getOrDefault(false)
                        if (done && key != null) pendingOutputs.remove(key)
                        result.success(done)
                    }
                }
                "openTargetFd" -> {
                    val args = call.arguments as? Map<*, *>
                    val displayName = args?.get("filename") as? String ?: "download.bin"
                    val mimeType = args?.get("mimeType") as? String ?: "application/octet-stream"
                    val existingUriStr = args?.get("existingUri") as? String
                    val defaultPrefix = when {
                        packageName.endsWith(".debug") -> "PakDM_Debug"
                        packageName.endsWith(".profile") -> "PakDM_Profile"
                        else -> "PakDM"
                    }
                    // INVARIANT (#03): Allow flat prefixed category folders
                    // (e.g. `PakDM Video`, `PakDM_Debug Documents`) directly under
                    // Android Downloads while sanitizing against path traversal.
                    val requestedSubDir = (args?.get("subDir") as? String)?.trim()
                    val subDir = if (
                        !requestedSubDir.isNullOrBlank() &&
                        !requestedSubDir.contains("..") &&
                        !requestedSubDir.contains("/") &&
                        !requestedSubDir.contains("\\") &&
                        requestedSubDir.startsWith(defaultPrefix)
                    ) {
                        requestedSubDir
                    } else {
                        defaultPrefix
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        try {
                            if (!existingUriStr.isNullOrBlank() && existingUriStr.startsWith("content://")) {
                                val existingUri = runCatching { Uri.parse(existingUriStr) }.getOrNull()
                                val existingPfd = existingUri?.let {
                                    runCatching { contentResolver.openFileDescriptor(it, "rw") }.getOrNull()
                                }
                                if (existingUri != null && existingPfd != null) {
                                    pendingOutputs[existingUri.toString()] = existingUri
                                    val rawFd = existingPfd.detachFd()
                                    result.success(mapOf("fd" to rawFd, "uri" to existingUri.toString()))
                                    return@setMethodCallHandler
                                }
                                // Never attach a non-zero checkpoint to a new empty file.
                                result.success(null)
                                return@setMethodCallHandler
                            }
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
        // INVARIANT (#07): Consume ACTION_SEND EXTRA_TEXT exactly once so
        // Activity recreation or launcher reopen never replays a stale share popup.
        if (intent?.action == Intent.ACTION_SEND && intent.type == "text/plain") {
            val incoming = intent.getStringExtra(Intent.EXTRA_TEXT)
            if (!incoming.isNullOrBlank()) {
                sharedText = incoming
            }
            intent.removeExtra(Intent.EXTRA_TEXT)
            intent.action = Intent.ACTION_MAIN
        }
    }

    private fun getOrCreateKeystoreKey(): SecretKey? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return null
        val alias = "pakdm_url_vault_${packageName}"
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey(alias, null) as? SecretKey)?.let { return it }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        val spec = KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        gen.init(spec)
        return gen.generateKey()
    }

    private fun protectWithKeystore(plaintext: String): String? {
        return try {
            val key = getOrCreateKeystoreKey() ?: return null
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key)
            val iv = cipher.iv
            val ct = cipher.doFinal(plaintext.toByteArray(Charsets.UTF_8))
            val combined = ByteArray(1 + iv.size + ct.size)
            combined[0] = iv.size.toByte()
            System.arraycopy(iv, 0, combined, 1, iv.size)
            System.arraycopy(ct, 0, combined, 1 + iv.size, ct.size)
            "aks:" + Base64.encodeToString(combined, Base64.NO_WRAP)
        } catch (_: Exception) {
            null
        }
    }

    private fun unprotectWithKeystore(sealed: String): String? {
        if (!sealed.startsWith("aks:")) return null
        return try {
            val key = getOrCreateKeystoreKey() ?: return null
            val raw = Base64.decode(sealed.substring(4), Base64.NO_WRAP)
            if (raw.size < 14) return null
            val ivLen = raw[0].toInt() and 0xFF
            if (ivLen <= 0 || raw.size <= 1 + ivLen) return null
            val iv = raw.copyOfRange(1, 1 + ivLen)
            val ct = raw.copyOfRange(1 + ivLen, raw.size)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, iv))
            String(cipher.doFinal(ct), Charsets.UTF_8)
        } catch (_: Exception) {
            null
        }
    }
}
