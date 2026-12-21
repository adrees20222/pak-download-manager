import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

class SniffedMedia {
  final String url;
  final String title;
  final String kind; // 'mp4', 'hls', 'dash', 'audio', 'file'
  final String? referer;
  final DateTime detectedAt;

  SniffedMedia({
    required this.url,
    required this.title,
    required this.kind,
    this.referer,
    DateTime? detectedAt,
  }) : detectedAt = detectedAt ?? DateTime.now();
}

/// Ad/Popup host filter, Hybrid Media Classifier, JS Sniffer, and Offline Study Bundle saver.
class BrowserSnifferService {
  static const Set<String> defaultBlockedHosts = {
    'doubleclick.net',
    'googlesyndication.com',
    'googleadservices.com',
    'adservice.google.com',
    'adnxs.com',
    'popads.net',
    'popcash.net',
    'propellerads.com',
    'exoclick.com',
    'juicyads.com',
    'taboola.com',
    'outbrain.com',
    'mgid.com',
    'adsterra.com',
    'onclickads.net',
  };

  static final Set<String> allowedExceptions = <String>{};

  static bool shouldBlockUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null) return false;
    final host = uri.host.toLowerCase();
    if (host.isEmpty || allowedExceptions.contains(host)) return false;
    for (final blocked in defaultBlockedHosts) {
      if (host == blocked || host.endsWith('.$blocked')) {
        return true;
      }
    }
    return false;
  }

  /// Classifies a network URL / MIME into a downloadable media type, or null if page asset.
  static SniffedMedia? classifyUrl(
    String rawUrl, {
    String? mimeType,
    String? pageTitle,
    String? referer,
  }) {
    final lower = rawUrl.toLowerCase();
    if (lower.startsWith('blob:') || lower.startsWith('data:')) return null;
    if (shouldBlockUrl(rawUrl)) return null;

    final mime = (mimeType ?? '').toLowerCase();
    String? kind;
    if (lower.contains('.m3u8') ||
        lower.contains('hls_playlist') ||
        lower.contains('manifest/hls') ||
        mime.contains('mpegurl')) {
      kind = 'hls';
    } else if (lower.contains('.mpd') || mime.contains('dash+xml')) {
      kind = 'dash';
    } else if (RegExp(r'\.(mp4|mkv|webm|mov|avi)(\?|$|#)').hasMatch(lower) ||
        mime.startsWith('video/')) {
      kind = 'mp4';
    } else if (RegExp(r'\.(mp3|m4a|aac|flac|opus|ogg|wav)(\?|$|#)').hasMatch(lower) ||
        mime.startsWith('audio/')) {
      kind = 'audio';
    } else if (RegExp(r'\.(zip|7z|rar|tar|gz|iso|apk|exe|msi|pdf)(\?|$|#)')
        .hasMatch(lower)) {
      kind = 'file';
    }
    if (kind == null) return null;

    final uri = Uri.tryParse(rawUrl);
    final tail = (uri?.pathSegments.isNotEmpty ?? false)
        ? uri!.pathSegments.last
        : 'media';
    final cleanTitle = (pageTitle != null && pageTitle.trim().isNotEmpty)
        ? pageTitle.trim()
        : tail;

    return SniffedMedia(
      url: rawUrl,
      title: cleanTitle,
      kind: kind,
      referer: referer,
    );
  }

  /// Lightweight TrustedTypes-safe JS sniffer injected into pages (SnapTube loader.js style).
  static const String snifferJs = r'''
(function() {
  if (window.__pakdmSnifferInstalled) return;
  window.__pakdmSnifferInstalled = true;

  function report(url, kind) {
    if (!url || typeof url !== 'string') return;
    if (url.startsWith('blob:') || url.startsWith('data:')) return;
    try {
      if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
        window.flutter_inappwebview.callHandler('pakdmMedia', {
          url: url,
          kind: kind || 'mp4',
          title: document.title || '',
          referer: location.href
        });
      }
    } catch (_) {}
  }

  function scanDom() {
    document.querySelectorAll('video, audio, source').forEach(function(el) {
      var src = el.currentSrc || el.src;
      if (src) report(src, el.tagName === 'AUDIO' ? 'audio' : 'mp4');
    });
  }

  var origFetch = window.fetch;
  if (origFetch) {
    window.fetch = function() {
      try {
        var reqUrl = typeof arguments[0] === 'string' ? arguments[0] : (arguments[0] && arguments[0].url);
        if (reqUrl && /\.(m3u8|mpd|mp4|webm|m4a|mp3)(\?|$)/i.test(reqUrl)) {
          report(reqUrl, 'sniff');
        }
      } catch (_) {}
      return origFetch.apply(this, arguments);
    };
  }

  var origOpen = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function(method, url) {
    try {
      if (typeof url === 'string' && /\.(m3u8|mpd|mp4|webm|m4a|mp3)(\?|$)/i.test(url)) {
        report(url, 'sniff');
      }
    } catch (_) {}
    return origOpen.apply(this, arguments);
  };

  setTimeout(scanDom, 800);
  setInterval(scanDom, 3000);
})();
''';

  /// Out-of-the-Box #3: Saves current page HTML + linked non-DRM images/media into an offline bundle folder.
  static Future<Map<String, dynamic>> saveOfflineStudyBundle({
    required String pageUrl,
    required String pageTitle,
    required String htmlContent,
    required List<String> assetUrls,
    required String saveRootDir,
    int maxAssets = 40,
    String? cookies,
  }) async {
    final safeTitle = pageTitle
        .replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_')
        .trim();
    final folderName = safeTitle.isEmpty
        ? 'Offline_Bundle_${DateTime.now().millisecondsSinceEpoch}'
        : '${safeTitle}_Offline';
    final bundleDir = Directory(
      '$saveRootDir${Platform.pathSeparator}$folderName',
    );
    final assetsDir = Directory('${bundleDir.path}${Platform.pathSeparator}assets');
    await assetsDir.create(recursive: true);

    var rewrittenHtml = htmlContent;
    int savedCount = 0;
    final client = http.Client();
    try {
      final unique = assetUrls.toSet().take(maxAssets).toList();
      for (var i = 0; i < unique.length; i++) {
        final raw = unique[i];
        if (raw.startsWith('blob:') || raw.startsWith('data:')) continue;
        final resolved = Uri.tryParse(pageUrl)?.resolve(raw);
        if (resolved == null || (resolved.scheme != 'http' && resolved.scheme != 'https')) {
          continue;
        }
        try {
          final resp = await client.get(
            resolved,
            headers: {
              'Referer': pageUrl,
              if (cookies != null && cookies.isNotEmpty) 'Cookie': cookies,
            },
          ).timeout(const Duration(seconds: 10));
          if (resp.statusCode == 200 && resp.bodyBytes.isNotEmpty) {
            final ext = resolved.pathSegments.isNotEmpty && resolved.pathSegments.last.contains('.')
                ? resolved.pathSegments.last.split('.').last.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '')
                : 'bin';
            final localName = 'asset_$i.${ext.isEmpty ? 'bin' : ext}';
            final outFile = File('${assetsDir.path}${Platform.pathSeparator}$localName');
            await outFile.writeAsBytes(resp.bodyBytes, flush: true);
            rewrittenHtml = rewrittenHtml.replaceAll(raw, 'assets/$localName');
            savedCount++;
          }
        } catch (_) {}
      }

      final indexFile = File('${bundleDir.path}${Platform.pathSeparator}index.html');
      await indexFile.writeAsString(rewrittenHtml, encoding: utf8, flush: true);
      return {
        'ok': true,
        'dir': bundleDir.path,
        'indexPath': indexFile.path,
        'assetsSaved': savedCount,
      };
    } finally {
      client.close();
    }
  }
}
