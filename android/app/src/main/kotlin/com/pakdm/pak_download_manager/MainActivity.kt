package com.pakdm.pak_download_manager

import android.Manifest
import android.annotation.SuppressLint
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaMuxer
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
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

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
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
                "extractMediaViaWebView" -> {
                    val targetUrl = call.arguments as? String
                    if (targetUrl.isNullOrBlank()) {
                        result.success(null)
                    } else {
                        extractWithHiddenWebView(targetUrl, result)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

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
                while (true) {
                    val size = ext.readSampleData(buf, 0)
                    if (size < 0) break
                    info.offset = 0
                    info.size = size
                    info.presentationTimeUs = ext.sampleTime
                    info.flags = ext.sampleFlags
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

    @SuppressLint("SetJavaScriptEnabled")
    private fun extractWithHiddenWebView(url: String, result: MethodChannel.Result) {
        val handler = Handler(Looper.getMainLooper())
        var finished = false
        var webView: WebView? = null

        fun finish(foundUrl: String?, title: String?) {
            if (finished) return
            finished = true
            handler.removeCallbacksAndMessages(null)
            try {
                webView?.stopLoading()
                webView?.destroy()
            } catch (_: Exception) {}
            webView = null
            if (foundUrl != null) {
                val cm = android.webkit.CookieManager.getInstance()
                val ck = cm.getCookie(foundUrl) ?: cm.getCookie(url) ?: ""
                result.success(
                    mapOf(
                        "url" to foundUrl,
                        "title" to (title ?: ""),
                        "cookies" to ck,
                        "referer" to url
                    )
                )
            } else {
                result.success(null)
            }
        }

        fun isStreamUrl(u: String): Boolean {
            val l = u.lowercase()
            if (l.contains("byteoversea") ||
                l.contains("ad_") ||
                l.contains("doubleclick") ||
                l.contains(".js") ||
                l.contains(".css")
            ) {
                return false
            }
            if (l.contains("videoplayback")) {
                // Reject YouTube tiny range/init preconnect probes (e.g., 31-byte range=0-30).
                if (l.contains("range=") || l.contains("mime=audio")) return false
                return l.contains("mime=video") || l.contains("clen=")
            }
            return l.contains(".mp4") || l.contains(".m3u8") || l.contains(".mpd")
        }

        val wv = WebView(this)
        webView = wv
        wv.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            mediaPlaybackRequiresUserGesture = false
            mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
            userAgentString =
                "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36"
        }

        wv.webViewClient = object : WebViewClient() {
            override fun shouldInterceptRequest(
                view: WebView?,
                request: WebResourceRequest?
            ): WebResourceResponse? {
                val reqUrl = request?.url?.toString() ?: return null
                if (!finished && isStreamUrl(reqUrl)) {
                    handler.post { finish(reqUrl, view?.title) }
                }
                return null
            }

            override fun onPageFinished(view: WebView?, pageUrl: String?) {
                if (finished) return
                val probeJs = """
                    (function() {
                      var v = document.querySelector('video');
                      if (v && v.currentSrc && v.currentSrc.indexOf('http') === 0) return v.currentSrc;
                      if (v && v.src && v.src.indexOf('http') === 0) return v.src;
                      var s = document.querySelector('video source');
                      if (s && s.src && s.src.indexOf('http') === 0) return s.src;
                      var m = document.querySelector('meta[property="og:video"]');
                      if (m && m.content && m.content.indexOf('http') === 0) return m.content;
                      var btn = document.querySelector('a[role="button"], button, .EmbeddedMediaImage');
                      if (btn && !window.__pakClicked) { window.__pakClicked = true; try { btn.click(); } catch(e) {} }
                      return '';
                    })();
                """.trimIndent()
                fun pollDom(attempt: Int) {
                    if (finished || attempt > 14) return
                    wv.evaluateJavascript(probeJs) { raw ->
                        val cleaned = raw?.trim('"')?.replace("\\/", "/") ?: ""
                        if (!finished && cleaned.startsWith("http")) {
                            finish(cleaned, wv.title)
                        } else if (!finished) {
                            handler.postDelayed({ pollDom(attempt + 1) }, 600L)
                        }
                    }
                }
                pollDom(0)
            }
        }

        handler.postDelayed({ finish(null, null) }, 11000L)
        var loadTarget = url
        if (url.contains("instagram.com/") && !url.contains("/embed")) {
            val clean = url.split("?").first().trimEnd('/')
            loadTarget = "$clean/embed/captioned/"
        }
        wv.loadUrl(loadTarget)
    }

    private fun extractSharedText(intent: Intent?) {
        if (intent?.action == Intent.ACTION_SEND && intent.type == "text/plain") {
            sharedText = intent.getStringExtra(Intent.EXTRA_TEXT)
        }
    }
}
