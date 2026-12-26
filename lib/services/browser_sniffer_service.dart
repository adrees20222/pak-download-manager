import 'dart:convert';

import 'package:pak_download_manager/services/pak_engine_ffi.dart';
import 'dart:io';

import 'package:http/http.dart' as http;

enum BrowserShieldMode {
  standard('Standard'),
  strict('Strict'),
  off('Off');

  final String label;
  const BrowserShieldMode(this.label);
}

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
    'my.rtmark.net',
    'llvpn.com',
    'luugy.com',
    'ads.mixrootmod.com',
    'gm.irruptbutment.com',
    'abscloud.org',
    'static.nresystems.com',
    'directyp.org',
    'vinnyvower.cfd',
    'potencetoph.cfd',
    'ixoraarsheen.rest',
  };

  static final Set<String> allowedExceptions = <String>{};
  static final Map<String, BrowserShieldMode> siteShieldOverrides =
      <String, BrowserShieldMode>{};

  static const Set<String> _dangerousExtensions = {
    'exe',
    'msi',
    'bat',
    'cmd',
    'scr',
    'vbs',
    'vbe',
    'ps1',
    'hta',
    'com',
    'pif',
    'apk',
  };

  /// Returns true if a filename or download URL points to a runnable executable
  /// that should trigger a user safety warning before downloading from web pages.
  static bool isDangerousExecutable(String filenameOrUrl) {
    final trimmed = filenameOrUrl.trim().toLowerCase();
    if (trimmed.isEmpty) return false;
    final clean = trimmed.split('?').first.split('#').first;
    final dot = clean.lastIndexOf('.');
    if (dot < 0 || dot == clean.length - 1) return false;
    final ext = clean.substring(dot + 1);
    return _dangerousExtensions.contains(ext);
  }

  static BrowserShieldMode effectiveShieldMode(
    String pageUrl,
    BrowserShieldMode globalMode,
  ) {
    final host = Uri.tryParse(pageUrl)?.host.toLowerCase() ?? '';
    if (host.isNotEmpty) {
      if (allowedExceptions.contains(host)) return BrowserShieldMode.off;
      final override = siteShieldOverrides[host];
      if (override != null) return override;
    }
    return globalMode;
  }

  static bool isTorrentOrMagnet(String rawUrl) {
    final lower = rawUrl.trim().toLowerCase();
    if (lower.startsWith('magnet:')) return true;
    final uri = Uri.tryParse(lower);
    return uri != null && uri.path.endsWith('.torrent');
  }

  static bool shouldBlockUrl(
    String rawUrl, {
    String sourceUrl = '',
    String requestType = 'other',
  }) {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null) return false;
    final host = uri.host.toLowerCase();
    if (host.isEmpty || allowedExceptions.contains(host)) return false;
    if (sourceUrl.isNotEmpty) {
      final srcHost = Uri.tryParse(sourceUrl)?.host.toLowerCase() ?? '';
      if (srcHost.isNotEmpty && allowedExceptions.contains(srcHost)) {
        return false;
      }
    }
    if (PakEngineFfi.shared.isAvailable &&
        PakEngineFfi.shared.adblockShouldBlock(
          rawUrl,
          sourceUrl: sourceUrl,
          requestType: requestType,
        )) {
      return true;
    }
    for (final blocked in defaultBlockedHosts) {
      if (host == blocked || host.endsWith('.$blocked')) {
        return true;
      }
    }
    return false;
  }

  static String cosmeticCss(String pageUrl) {
    final host = Uri.tryParse(pageUrl)?.host.toLowerCase() ?? '';
    if (host.isNotEmpty && allowedExceptions.contains(host)) return '';
    return PakEngineFfi.shared.adblockCosmeticCss(pageUrl);
  }

  /// Anti-popunder & targeted multi-signature ad-overlay remover injected when
  /// Shield is ON. Preserves legitimate cookie consents, login forms & real CAPTCHAs.
  static String buildAntiPopunderJs({bool strict = false}) =>
      antiPopunderJs.replaceAll('__PAKDM_STRICT_MODE__', strict ? 'true' : 'false');

  static const String antiPopunderJs = r'''
(() => {
  const STRICT = __PAKDM_STRICT_MODE__;
  if (window.__pakdmAdShield && window.__pakdmAdShieldStrict === STRICT) return;
  window.__pakdmAdShield = true;
  window.__pakdmAdShieldStrict = STRICT;
  const pageHost = location.hostname;
  const origOpen = window.open;
  window.open = function(url, target, features) {
    try {
      const s = String(url || '');
      if (s.startsWith('magnet:')) {
        location.href = s;
        return null;
      }
      if (!s) return null;
      const u = new URL(s, location.href);
      const h = (u.hostname || '').toLowerCase();
      const isAuthPopup =
        h.includes('accounts.google.') ||
        h.includes('login.microsoftonline.') ||
        h.includes('appleid.apple.') ||
        s.includes('/oauth') ||
        s.includes('dialog/oauth') ||
        (h === 'github.com' && s.includes('/login'));
      if (!isAuthPopup && h && h !== pageHost && !h.endsWith('.' + pageHost)) {
        return null;
      }
      return origOpen ? origOpen.apply(window, arguments) : null;
    } catch (_) {
      return null;
    }
  };
  const isProtectedLegitDialog = (el) => {
    try {
      if (el.querySelector('input[type="password"], form[action*="login"], iframe[src*="challenges.cloudflare.com"], iframe[src*="hcaptcha.com"], iframe[src*="recaptcha"]')) {
        return true;
      }
      const idCls = ((el.id || '') + ' ' + (typeof el.className === 'string' ? el.className : '')).toLowerCase();
      if (idCls.includes('cookie') || idCls.includes('consent') || idCls.includes('gdpr') || idCls.includes('onetrust')) {
        return true;
      }
    } catch (_) {}
    return false;
  };
  const cleanOverlays = () => {
    document.querySelectorAll('div,a,iframe').forEach(el => {
      const st = getComputedStyle(el);
      const z = parseInt(st.zIndex || '0', 10);
      if (z >= 999999 && (st.position === 'fixed' || st.position === 'absolute')) {
        if (isProtectedLegitDialog(el)) return;
        const txt = (el.innerText || '').trim();
        // Signature 1: Invisible full-screen click-hijack trap
        if (txt === '' && !el.querySelector('input,button,video,form') &&
            el.offsetWidth >= window.innerWidth * 0.6 && el.offsetHeight >= window.innerHeight * 0.5) {
          el.remove();
          return;
        }
        // Signature 2: Multi-signal fake verification / ad vignette wrapper
        // (max-int z-index fixed wrapper hosting a sandboxed srcdoc iframe with allow-popups)
        if (st.position === 'fixed' && z >= 2000000000) {
          const sdFrame = el.tagName === 'IFRAME'
            ? (el.hasAttribute('srcdoc') ? el : null)
            : el.querySelector('iframe[srcdoc]');
          if (sdFrame) {
            const sb = (sdFrame.getAttribute('sandbox') || '').toLowerCase();
            if (sb.includes('allow-popups') || STRICT) {
              el.remove();
              return;
            }
          }
        }
      }
      if (el.tagName === 'IFRAME') {
        const src = (el.getAttribute('src') || '').toLowerCase();
        if (src.includes('ads') || src.includes('pop') || src.includes('banner') ||
            src.includes('doubleclick') || src.includes('googlesyndication') ||
            src.includes('rtmark.net') || src.includes('luugy.com')) {
          el.remove();
        }
      }
      if (STRICT && (st.position === 'fixed' || st.position === 'sticky')) {
        const idCls = ((el.id || '') + ' ' + (typeof el.className === 'string' ? el.className : '')).toLowerCase();
        if ((idCls.includes('popunder') || idCls.includes('ad-overlay') || idCls.includes('interstitial-ad')) && !isProtectedLegitDialog(el)) {
          el.remove();
        }
      }
    });
    document.querySelectorAll('ins.adsbygoogle, [id^="div-gpt-ad"], [class*="ad-banner"], [class*="adbanner"], [id*="adbanner"], a[href*="bet"], a[href*="casino"]').forEach(el => {
      if (el.offsetHeight > 0 && el.offsetHeight <= 350) {
        el.style.setProperty('display', 'none', 'important');
      }
    });
  };
  document.addEventListener('click', function(e) {
    const a = e.target && e.target.closest ? e.target.closest('a[href]') : null;
    if (!a) return;
    const href = (a.getAttribute('href') || '').trim();
    const lower = href.toLowerCase();
    if (lower.startsWith('magnet:') || lower.endsWith('.torrent') || lower.includes('.torrent?')) {
      e.preventDefault();
      e.stopPropagation();
      e.stopImmediatePropagation();
      if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
        window.flutter_inappwebview.callHandler('pakdmMagnet', href);
      } else {
        location.href = href;
      }
    }
  }, true);
  cleanOverlays();
  if (document.documentElement) {
    new MutationObserver(cleanOverlays).observe(document.documentElement, { childList: true, subtree: true });
  }
  setInterval(cleanOverlays, 1200);
})();
''';

  /// User-controlled 1-click Overlay Zapper: removes the topmost blocking fixed
  /// overlay covering the viewport and unlocks page scroll without blind auto-hiding.
  static const String overlayZapperJs = r'''
(() => {
  let removed = 0;
  const vw = window.innerWidth || 1;
  const vh = window.innerHeight || 1;
  const candidates = [];
  document.querySelectorAll('div, section, aside, iframe, dialog').forEach(el => {
    try {
      const st = getComputedStyle(el);
      if (st.display === 'none' || st.visibility === 'hidden') return;
      if (st.position !== 'fixed' && st.position !== 'sticky') return;
      const rect = el.getBoundingClientRect();
      const areaRatio = (rect.width * rect.height) / (vw * vh);
      const z = parseInt(st.zIndex || '0', 10) || 0;
      if (areaRatio >= 0.35 && (z >= 100 || rect.width >= vw * 0.85)) {
        candidates.push({ el, z, areaRatio });
      }
    } catch (_) {}
  });
  candidates.sort((a, b) => (b.z - a.z) || (b.areaRatio - a.areaRatio));
  for (const item of candidates.slice(0, 3)) {
    item.el.style.setProperty('display', 'none', 'important');
    item.el.style.setProperty('pointer-events', 'none', 'important');
    removed++;
  }
  if (document.documentElement) document.documentElement.style.overflow = 'auto';
  if (document.body) document.body.style.overflow = 'auto';
  return removed;
})();
''';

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
