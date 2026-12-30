import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:pak_download_manager/services/element_rules_service.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

export 'package:pak_download_manager/services/element_rules_service.dart'
    show BrowserShieldMode;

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

/// 5-Layer Ad/Tracker/Popup Shield, Hybrid Media Classifier, Element Picker JS,
/// and JS Sniffer for PakDM Built-in Browser.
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
    'rtmark.net',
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
    'monetag.com',
    'hilltopads.net',
    'clickadu.com',
    'admaven.com',
  };

  static const Set<String> defaultTrackerHosts = {
    'google-analytics.com',
    'googletagmanager.com',
    'scorecardresearch.com',
    'quantserve.com',
    'hotjar.com',
    'mixpanel.com',
    'segment.io',
    'segment.com',
    'amplitude.com',
    'sentry.io',
    'clarity.ms',
    'mc.yandex.ru',
    'pixel.facebook.com',
    'analytics.tiktok.com',
    'histats.com',
  };

  static final Set<String> allowedExceptions = <String>{};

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
      if (allowedExceptions.contains(host) ||
          ElementRulesService.shared.isHostDisabled(host)) {
        return BrowserShieldMode.off;
      }
    }
    return globalMode;
  }

  static bool isTorrentOrMagnet(String rawUrl) {
    final lower = rawUrl.trim().toLowerCase();
    if (lower.startsWith('magnet:')) return true;
    final uri = Uri.tryParse(lower);
    return uri != null && uri.path.endsWith('.torrent');
  }

  /// Fast-path network classification minimizing unnecessary Dart <-> Rust FFI calls:
  /// returns `0` = allow, `1` = ad, `2` = tracker.
  static int classifyBlockKind(
    String rawUrl, {
    String sourceUrl = '',
    String requestType = 'other',
  }) {
    if (rawUrl.isEmpty) return 0;
    final lower = rawUrl.toLowerCase();
    // Fast-path skip non-network schemes before parsing or FFI crossing.
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
      return 0;
    }
    final uri = Uri.tryParse(rawUrl);
    if (uri == null) return 0;
    final host = uri.host.toLowerCase();
    if (host.isEmpty ||
        allowedExceptions.contains(host) ||
        ElementRulesService.shared.isHostDisabled(host)) {
      return 0;
    }
    if (sourceUrl.isNotEmpty) {
      final srcHost = Uri.tryParse(sourceUrl)?.host.toLowerCase() ?? '';
      if (srcHost.isNotEmpty &&
          (allowedExceptions.contains(srcHost) ||
              ElementRulesService.shared.isHostDisabled(srcHost))) {
        return 0;
      }
    }
    if (PakEngineFfi.shared.isAvailable &&
        PakEngineFfi.shared.hasNetworkAdblockSupport) {
      final detail = PakEngineFfi.shared.adblockCheckDetail(
        rawUrl,
        sourceUrl: sourceUrl,
        requestType: requestType,
      );
      if (detail == 3) return 0; // Explicit engine exception (@@||...)
      if (detail != 0) return detail;
    }
    for (final tr in defaultTrackerHosts) {
      if (host == tr || host.endsWith('.$tr')) return 2;
    }
    for (final blocked in defaultBlockedHosts) {
      if (host == blocked || host.endsWith('.$blocked')) return 1;
    }
    return 0;
  }

  static bool shouldBlockUrl(
    String rawUrl, {
    String sourceUrl = '',
    String requestType = 'other',
  }) =>
      classifyBlockKind(
        rawUrl,
        sourceUrl: sourceUrl,
        requestType: requestType,
      ) !=
      0;

  static String cosmeticCss(String pageUrl) {
    final host = Uri.tryParse(pageUrl)?.host.toLowerCase() ?? '';
    if (host.isNotEmpty &&
        (allowedExceptions.contains(host) ||
            ElementRulesService.shared.isHostDisabled(host))) {
      return '';
    }
    final engineCss = PakEngineFfi.shared.adblockCosmeticCss(pageUrl);
    final customCss = ElementRulesService.shared.customCosmeticCssForUrl(pageUrl);
    if (engineCss.isEmpty) return customCss;
    if (customCss.isEmpty) return engineCss;
    return '$engineCss\n$customCss';
  }

  static String hiddenClassIdCss(
    String pageUrl, {
    required List<String> classes,
    required List<String> ids,
  }) {
    final host = Uri.tryParse(pageUrl)?.host.toLowerCase() ?? '';
    if (host.isNotEmpty &&
        (allowedExceptions.contains(host) ||
            ElementRulesService.shared.isHostDisabled(host))) {
      return '';
    }
    return PakEngineFfi.shared.adblockHiddenClassIdCss(
      pageUrl,
      classes: classes,
      ids: ids,
    );
  }

  static String scriptletJs(String pageUrl) {
    final host = Uri.tryParse(pageUrl)?.host.toLowerCase() ?? '';
    if (host.isNotEmpty &&
        (allowedExceptions.contains(host) ||
            ElementRulesService.shared.isHostDisabled(host))) {
      return '';
    }
    return PakEngineFfi.shared.adblockScriptletJs(pageUrl);
  }

  /// Multi-signal request type classifier:
  /// 1. Case-insensitive `Sec-Fetch-Dest` (when exposed by WebView)
  /// 2. `Accept` MIME header
  /// 3. Parsed URI path extension
  /// 4. Conservative `'other'` fallback (never blindly blocks unknown `'other'`).
  static String classifyRequestType(
    String rawUrl, {
    Map<String, String>? headers,
  }) {
    String? headerValue(String key) {
      if (headers == null || headers.isEmpty) return null;
      for (final entry in headers.entries) {
        if (entry.key.toLowerCase() == key) return entry.value.toLowerCase();
      }
      return null;
    }

    final dest = headerValue('sec-fetch-dest');
    if (dest != null && dest.isNotEmpty) {
      switch (dest) {
        case 'script':
          return 'script';
        case 'iframe':
        case 'frame':
          return 'subdocument';
        case 'style':
          return 'stylesheet';
        case 'image':
          return 'image';
        case 'video':
        case 'audio':
          return 'media';
        case 'document':
          return 'document';
        case 'empty':
          if (headerValue('x-requested-with') == 'xmlhttprequest') return 'xhr';
          break;
      }
    }

    final accept = headerValue('accept') ?? '';
    if (accept.contains('text/css')) return 'stylesheet';
    if (accept.contains('javascript')) return 'script';
    if (accept.startsWith('image/')) return 'image';
    if (accept.startsWith('video/') || accept.startsWith('audio/')) {
      return 'media';
    }
    if (accept.contains('text/html') || accept.contains('application/xhtml+xml')) {
      return 'document';
    }

    final path = (Uri.tryParse(rawUrl)?.path ?? rawUrl).toLowerCase();
    if (path.endsWith('.js') || path.endsWith('.mjs')) return 'script';
    if (path.endsWith('.css')) return 'stylesheet';
    if (path.endsWith('.png') ||
        path.endsWith('.jpg') ||
        path.endsWith('.jpeg') ||
        path.endsWith('.webp') ||
        path.endsWith('.gif') ||
        path.endsWith('.svg') ||
        path.endsWith('.ico')) {
      return 'image';
    }
    if (path.endsWith('.mp4') ||
        path.endsWith('.m3u8') ||
        path.endsWith('.mpd') ||
        path.endsWith('.ts') ||
        path.endsWith('.webm')) {
      return 'media';
    }
    return 'other';
  }

  /// Strict normalized OAuth/auth origin allowlist (rejects lookalike hosts).
  static bool isApprovedOAuthOrAuthUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.scheme != 'https' || uri.userInfo.isNotEmpty || uri.port != 443) return false;
    final host = uri.host.toLowerCase();
    if (host.isEmpty) return false;
    const exactHosts = {
      'accounts.google.com',
      'login.microsoftonline.com',
      'login.live.com',
      'appleid.apple.com',
      'auth.atlassian.com',
      'www.paypal.com',
      'checkout.stripe.com',
    };
    if (exactHosts.contains(host)) return true;
    if (host == 'github.com' &&
        RegExp(r'^/(login|sessions)(/|$)').hasMatch(uri.path)) {
      return true;
    }
    return false;
  }

  /// Context-based media guard: never blindly allows `.mp4`/`.ts`/`.m3u8` by
  /// extension alone; evaluates network rules with source context first.
  static bool shouldAllowMediaRequest(
    String rawUrl, {
    String sourceUrl = '',
    String requestType = 'media',
  }) {
    return classifyBlockKind(
          rawUrl,
          sourceUrl: sourceUrl,
          requestType: requestType,
        ) ==
        0;
  }

  /// Layer 2 + 3 + 4: Document-start shield injected via `initialUserScripts`
  /// (`AT_DOCUMENT_START`) before page scripts run.
  ///
  /// Safety invariants:
  /// - NEVER performs automatic synthetic click replay.
  /// - Strictly protects login forms, password fields, payment frames, video
  ///   controls, cookie consent notices, and real CAPTCHAs.
  static String buildDocumentStartShieldJs({
    String? pageUrl,
    String earlyCss = '',
    String scriptlets = '',
  }) {
    final host = pageUrl == null ? null : Uri.tryParse(pageUrl)?.host.toLowerCase();
    final matches = host == null
        ? 'true'
        : 'location.hostname.toLowerCase() === ${jsonEncode(host)}';
    final escapedCss = jsonEncode(earlyCss);
    final base = _documentStartShieldJs.replaceAll(
      '__PAKDM_EARLY_CSS__',
      '($matches) ? $escapedCss : ""',
    );
    // Registered scripts can run in a different frame or after a redirect.
    // Never give that document the previous host's custom CSS or scriptlet.
    final extra = scriptlets.trim().isEmpty ? '' :
        'if (($matches) && !window.__pakdmAdShieldV3) {\n$scriptlets\n}';
    return '(() => { if (window === top && !($matches)) return;\n$extra\n$base\n})();';
  }

  static String buildAntiPopunderJs({bool strict = true}) =>
      buildDocumentStartShieldJs();

  /// Cross-frame (`forMainFrameOnly: false`, `AT_DOCUMENT_START`) media stream
  /// sniffer so videos inside cross-origin `<iframe>` players (e.g. HLS `.m3u8`
  /// or `.mp4` loaded via `fetch`/`XHR`/`<video>`) are detected on both Windows
  /// WebView2 and Android WebView.
  static const String documentStartMediaSnifferJs = r'''
(() => {
  // Register before page handlers. A full-screen picker surface intercepts
  // clicks over embedded frames without dispatching a click into the frame.
  if (!window.__pakdmInputGuard) {
    window.__pakdmInputGuard = true;
    for (const name of ['pointerdown','pointerup','mousedown','mouseup','touchstart','touchend','click','auxclick','contextmenu','keydown']) {
      window.addEventListener(name, e => {
        if (!window.__pakdmPickerActive) return;
        const inToolbar = e.composedPath().some(n => n.id === 'pk-toolbar');
        e.stopImmediatePropagation();
        if (inToolbar) {
          if (name === 'click') {
            const button = e.composedPath().find(n => n.tagName === 'BUTTON');
            if (button) { e.preventDefault(); button.onclick?.(); }
          }
          return;
        }
        if (name === 'click') window.__pakdmPickAt?.(e);
        if (name === 'keydown' && e.key === 'Escape') window.__pakdmPickerCleanup?.();
        if (!name.startsWith('touch') && name !== 'pointerdown') e.preventDefault();
      }, {capture:true,passive:false});
    }
  }
  if (window.__pakdmMediaSnifferV1) return;
  window.__pakdmMediaSnifferV1 = true;
  const reported = new Set();
  const MEDIA_RE = /\.(m3u8|mpd|mp4|webm|m4v|mov)(\?|#|$)|videoplayback|\/hls\/|\/manifest(\.|\/|\?|$)/i;
  const IGNORE_RE = /\.(ts|m4s|aac|vtt|srt|jpg|jpeg|png|webp|gif|css|js)(\?|#|$)/i;

  const report = (raw, mimeType = '') => {
    try {
      if (!raw || typeof raw !== 'string') return;
      const s = raw.trim();
      if (!s || s.startsWith('blob:') || s.startsWith('data:')) return;
      const abs = new URL(s, location.href).toString();
      if (!abs.startsWith('http://') && !abs.startsWith('https://')) return;
      if (!mimeType) {
        if (IGNORE_RE.test(abs) && !MEDIA_RE.test(abs)) return;
        if (!MEDIA_RE.test(abs)) return;
      }
      if (reported.has(abs)) return;
      reported.add(abs);
      if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
        window.flutter_inappwebview.callHandler('pakdmMediaSniff', {
          url: abs,
          mimeType: mimeType || '',
          referer: location.href,
          title: document.title || '',
        });
      }
    } catch (_) {}
  };

  try {
    const origFetch = window.fetch;
    if (typeof origFetch === 'function') {
      window.fetch = function(input) {
        let reqUrl = '';
        try {
          reqUrl = typeof input === 'string' ? input : (input && input.url) || '';
          if (reqUrl) report(reqUrl);
        } catch (_) {}
        const p = origFetch.apply(this, arguments);
        try {
          if (p && typeof p.then === 'function') {
            p.then((res) => {
              try {
                if (!res || !res.ok || typeof res.clone !== 'function') return;
                const finalUrl = res.url || reqUrl;
                if (!finalUrl || reported.has(finalUrl) || IGNORE_RE.test(finalUrl)) return;
                const ct = (res.headers && res.headers.get('content-type') || '').toLowerCase();
                const cl = parseInt((res.headers && res.headers.get('content-length')) || '0', 10) || 0;
                if (cl > 262144) return;
                if (ct.includes('mpegurl')) {
                  report(finalUrl, 'application/vnd.apple.mpegurl');
                  return;
                }
                if (ct === '' || ct.includes('text/plain') || ct.includes('octet-stream')) {
                  res.clone().text().then((txt) => {
                    if (txt && txt.length <= 262144 && txt.trimStart().startsWith('#EXTM3U')) {
                      report(finalUrl, 'application/vnd.apple.mpegurl');
                    }
                  }).catch(() => {});
                }
              } catch (_) {}
            }).catch(() => {});
          }
        } catch (_) {}
        return p;
      };
    }
  } catch (_) {}

  try {
    const origOpen = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = function(method, url) {
      try {
        if (url) report(String(url));
        this.addEventListener('load', function() {
          try {
            if (this.responseType && this.responseType !== 'text') return;
            const txt = this.responseText;
            if (typeof txt === 'string' && txt.length > 0 && txt.length <= 262144 && txt.trimStart().startsWith('#EXTM3U')) {
              report(this.responseURL || String(url || ''), 'application/vnd.apple.mpegurl');
            }
          } catch (_) {}
        }, { once: true });
      } catch (_) {}
      return origOpen.apply(this, arguments);
    };
  } catch (_) {}

  try {
    const desc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
    if (desc && desc.set) {
      Object.defineProperty(HTMLMediaElement.prototype, 'src', {
        configurable: true,
        enumerable: desc.enumerable,
        get: desc.get,
        set: function(v) {
          try { report(String(v)); } catch (_) {}
          return desc.set.call(this, v);
        },
      });
    }
  } catch (_) {}

  const scanMediaTags = () => {
    try {
      document.querySelectorAll('video, source, audio').forEach((el) => {
        const s = el.currentSrc || el.src || el.getAttribute('src');
        if (s) report(s);
      });
    } catch (_) {}
  };

  document.addEventListener('play', (e) => {
    try {
      const t = e.target;
      if (t && (t.currentSrc || t.src)) report(t.currentSrc || t.src);
    } catch (_) {}
  }, true);
  document.addEventListener('loadedmetadata', (e) => {
    try {
      const t = e.target;
      if (t && (t.currentSrc || t.src)) report(t.currentSrc || t.src);
    } catch (_) {}
  }, true);
  document.addEventListener('DOMContentLoaded', scanMediaTags, { once: true });
})();
''';

  static const String _documentStartShieldJs = r'''
(() => {
  const EARLY_CSS = __PAKDM_EARLY_CSS__;
  const UNIVERSAL_INLINE_AD_CSS = [
    'a[href*="boreytt.com"]',
    'a[href*="gosuge789"]',
    'a[href*="superkilat.link"]',
    'a[href*="100prob.com"]',
  ].join(', ') + ' { display: none !important; }';

  function applyEarlyCss(cssText) {
    const merged = cssText ? (cssText + '\n' + UNIVERSAL_INLINE_AD_CSS) : UNIVERSAL_INLINE_AD_CSS;
    try {
      const mount = () => {
        const parent = document.head || document.documentElement;
        if (!parent) return;
        let st = document.getElementById('pakdm-early-cosmetic');
        if (!st) {
          st = document.createElement('style');
          st.id = 'pakdm-early-cosmetic';
          parent.appendChild(st);
        }
        st.textContent = merged;
      };
      if (document.head || document.documentElement) {
        mount();
      } else {
        document.addEventListener('DOMContentLoaded', mount, { once: true, signal:lifetime.signal });
      }
    } catch (_) {}
  }
  const lifetime = new AbortController();
  applyEarlyCss(EARLY_CSS);
  if (window.__pakdmAdShieldV3) return;
  window.__pakdmAdShieldV3 = true;
  // Bind only when the WebView owning this navigation is ready. Before that,
  // keep bounded counts, never URLs, DOM contents, or request headers.
  let generation = -1, sequence = 0, sendTimer, probeTimer;
  const counts = Object.create(null);
  const bridge = (name, data) => window.flutter_inappwebview?.callHandler?.(name, data);
  const frame = String(performance.timeOrigin) + '-' + Math.random().toString(36).slice(2,10);
  function flushEvents() {
    clearTimeout(sendTimer);
    sendTimer = null;
    if (generation < 0 || lifetime.signal.aborted || !window.flutter_inappwebview?.callHandler) return;
    for (const kind of Object.keys(counts)) {
      if (!counts[kind]) continue;
      try {
        const promise = bridge('pakdmShieldEvent', {kind, generation, frame, seq: ++sequence, delta:counts[kind]});
        counts[kind] = 0;
        promise?.catch?.(()=>{});
      } catch (_) {}
    }
  }
  function reportShield(kind) {
    if (lifetime.signal.aborted) return;
    counts[kind] = Math.min(500, (counts[kind] || 0) + 1);
    if (!sendTimer) sendTimer = setTimeout(flushEvents, 120);
  }
  const notifyPopupBlocked = () => reportShield('popup');
  const seenNames = new Set(), classes = new Set(), ids = new Set();
  let batches = 0;
  function collectNames(el) {
    if (!el || el.nodeType !== 1 || batches >= 16 || seenNames.size >= 1200 ||
        el.matches('input,textarea,option,select,form,[contenteditable]') ||
        el.closest('#pakdm-picker-host,form,header,nav,[role="navigation"]')) return;
    function add(bucket, name, limit) {
      if (bucket.size >= limit || !name || !/^[a-zA-Z_-][a-zA-Z0-9_-]{0,39}$/.test(name) ||
          /\d{6}|[a-f0-9]{12}|token|secret|session|passw|nonce/i.test(name)) return;
      const key = (bucket === ids ? '#' : '.') + name;
      if (seenNames.has(key)) return;
      seenNames.add(key);
      bucket.add(name);
    }
    add(ids, el.id, 80);
    for (let i = 0; i < Math.min(el.classList.length, 8); i++) add(classes, el.classList[i], 120);
    scheduleProbe();
  }
  function scheduleProbe() {
    if (generation < 0 || probeTimer || batches >= 16 || (!ids.size && !classes.size)) return;
    probeTimer = setTimeout(async () => {
      probeTimer = null;
      if (lifetime.signal.aborted || !window.flutter_inappwebview?.callHandler) return;
      const request = {generation, host: location.hostname, classes:[...classes], ids:[...ids]};
      ids.clear(); classes.clear(); batches++;
      try {
        const css = await bridge('pakdmCosmeticProbe', request);
        if (request.generation !== generation || lifetime.signal.aborted ||
            typeof css !== 'string' || !css || css.length > 32768) return;
        let style = document.getElementById('pakdm-generic-cosmetic');
        if (!style) {
          style = document.createElement('style'); style.id = 'pakdm-generic-cosmetic';
          (document.head || document.documentElement).append(style);
        }
        if (style.tagName === 'STYLE') {
          style.appendChild(document.createTextNode(css + '\n'));
          reportShield('generic');
        }
      } catch (_) {}
    }, 200);
  }
  function collectTree(root) {
    if (!root || root.nodeType !== 1 || batches >= 16) return;
    collectNames(root);
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT);
    for (let i = 0, el; i < 160 && (el = walker.nextNode()); i++) collectNames(el);
  }
  function bindShield(id) {
    if (!Number.isSafeInteger(id) || id < 0 || lifetime.signal.aborted || generation > id) return;
    generation = id;
    flushEvents(); scheduleProbe();
    for (let i=0; i<Math.min(frames.length,32); i++) {
      try { frames[i].postMessage({pakdmShieldGeneration:id}, '*'); } catch (_) {}
    }
  }
  window.__pakdmBindShield = bindShield;
  window.addEventListener('message', e => {
    if (window !== top && e.source === parent) bindShield(e.data?.pakdmShieldGeneration);
  }, {signal:lifetime.signal});
  window.addEventListener('flutterInAppWebViewPlatformReady', () => {
    flushEvents(); scheduleProbe();
  }, {signal:lifetime.signal});
  document.addEventListener('load', e => {
    if (generation >= 0 && e.target?.tagName === 'IFRAME') {
      e.target.contentWindow?.postMessage({pakdmShieldGeneration:generation}, '*');
    }
  }, {capture:true,signal:lifetime.signal});
  const hiddenByShield = new Map();
  const hideAd = el => {
    if (lifetime.signal.aborted || el.closest('header,nav,footer,form,[role="navigation"],[class*="login"],[class*="auth"],[class*="consent"],[class*="player"]') || el.querySelector('video,audio,input[type="password"]')) return;
    if (!hiddenByShield.has(el)) {
      reportShield('dom');
      hiddenByShield.set(el, [el.style.display, el.style.getPropertyPriority('display')]);
    }
    el.style.setProperty('display','none','important');
  };


  const pageHost = (location.hostname || '').toLowerCase();
  const origOpen = window.open;
  window.addEventListener('message',e=>{
    if (window !== top && e.source === parent && e.data?.pakdmShieldOff === true)
      window.__pakdmShieldCleanup?.();
  },{signal:lifetime.signal});
  window.open = function(url, target, features) {
    try {
      const s = String(url || '').trim();
      if (s.startsWith('magnet:')) {
        location.href = s;
        return null;
      }
      if (!s || s === 'about:blank') {
        notifyPopupBlocked();
        return null;
      }
      const u = new URL(s, location.href);
      const h = (u.hostname || '').toLowerCase();
      const isAuthPopup = u.protocol === 'https:' && !u.username && !u.password && !u.port &&
        (['accounts.google.com','login.microsoftonline.com','login.live.com','appleid.apple.com',
          'www.paypal.com','checkout.stripe.com','auth.atlassian.com'].includes(h) ||
          (h === 'github.com' && /^\/(login|sessions)(\/|$)/.test(u.pathname)));
      if (window.__pakdmPickerActive ||
          (window.__pakdmBlockUnrequestedOpen && !isAuthPopup && !navigator.userActivation?.isActive)) {
        notifyPopupBlocked(); return null;
      }
      if (!isAuthPopup && h && h !== pageHost && !h.endsWith('.' + pageHost)) {
        notifyPopupBlocked();
        return null;
      }
      return origOpen ? origOpen.apply(window, arguments) : null;
    } catch (_) {
      notifyPopupBlocked();
      return null;
    }
  };

  const isProtectedLegitDialog = (el) => {
    try {
      if (el.id === 'pakdm-picker-host') return true;
      if (el.closest('header,nav,footer,form,[role="navigation"],[class*="login"],[class*="auth"],[class*="consent"]')) return true;
      if (el.querySelector && el.querySelector(
        'input[type="password"], form[action*="login"], form[action*="signin"], ' +
        'video, audio, [role="dialog"] input, ' +
        'iframe[src*="challenges.cloudflare.com"], iframe[src*="hcaptcha.com"], ' +
        'iframe[src*="recaptcha"], iframe[src*="stripe.com"], iframe[src*="paypal.com"]'
      )) {
        return true;
      }
      const idCls = ((el.id || '') + ' ' + (typeof el.className === 'string' ? el.className : '')).toLowerCase();
      if (
        idCls.includes('cookie') ||
        idCls.includes('consent') ||
        idCls.includes('gdpr') ||
        idCls.includes('onetrust') ||
        idCls.includes('login') ||
        idCls.includes('signin') ||
        idCls.includes('checkout') ||
        idCls.includes('payment') ||
        idCls.includes('player') ||
        idCls.includes('controls')
      ) {
        return true;
      }
    } catch (_) {}
    return false;
  };

  // Incremental, rAF-budgeted, WeakSet-cached DOM overlay cleaner.
  // Never re-scans the entire document on dynamic mutations and pauses when
  // the tab is backgrounded (`document.hidden`).
  const guardedOpen = window.open;
  const checkedNodes = new WeakSet();
  const pendingQueue = [];
  const queued = new WeakSet();
  let missedChanges = false;
  const queueCandidate = (el, changed = false) => {
    if (!el || el.nodeType !== 1 || el.closest('#pakdm-picker-host')) return;
    if (changed) checkedNodes.delete(el);
    if (queued.has(el) || checkedNodes.has(el)) return;
    if (pendingQueue.length >= MAX_QUEUE_SIZE) { missedChanges = true; return; }
    queued.add(el);
    pendingQueue.push(el);
  };
  const MAX_NODES_PER_FRAME = 60;
  const MAX_QUEUE_SIZE = 400;
  let rafScheduled = false;

  const AD_IFRAME_HINTS = [
    'doubleclick.net',
    'googlesyndication',
    'adsterra',
    'popads',
    'popcash',
    'rtmark.net',
    'luugy.com',
    'exoclick',
    'hilltopads',
    'monetag',
    'propellerads',
    'adskeeper',
    'mgid.com',
    'clickadu',
    'galaksion',
    'juicyads',
    'trafficjunky',
    'effectivegatecpm',
    'highperformanceformat',
    'topcreativeformat',
  ];

  const isAdResourceUrl = raw => {
    if (!raw || lifetime.signal.aborted) return false;
    try {
      const host = new URL(raw, location.href).hostname.toLowerCase();
      return AD_IFRAME_HINTS.some(h => h.includes('.') ?
        (host === h || host.endsWith('.'+h)) : host.split('.').includes(h));
    } catch (_) { return false; }
  };

  // Safe document_start guard for dynamically created ad <script> / <iframe>
  let origCreateEl = null;
  let guardedCreateEl = null;
  try {
    origCreateEl = document.createElement;
    guardedCreateEl = function(tagName) {
      const el = origCreateEl.apply(this, arguments);
      try {
        const up = String(tagName || '').toUpperCase();
        if (up === 'SCRIPT' || up === 'IFRAME') {
          const origSetAttr = el.setAttribute;
          el.setAttribute = function(name, value) {
            if (String(name || '').toLowerCase() === 'src' && isAdResourceUrl(value)) {
              reportShield('prevented');
              return;
            }
            return origSetAttr.apply(this, arguments);
          };
          const proto = up === 'SCRIPT' ? HTMLScriptElement.prototype : HTMLIFrameElement.prototype;
          const desc = Object.getOwnPropertyDescriptor(proto, 'src');
          if (desc && desc.set) {
            Object.defineProperty(el, 'src', {
              configurable: true,
              get: () => desc.get.call(el),
              set: (v) => {
                if (isAdResourceUrl(v)) {
                  reportShield('prevented');
                  return;
                }
                desc.set.call(el, v);
              },
            });
          }
        }
      } catch (_) {}
      return el;
    };
    document.createElement = guardedCreateEl;
  } catch (_) {}

  const inspectCandidate = (el) => {
    if (!el || el.nodeType !== 1 || !el.isConnected) return;
    if (el.id === 'pakdm-picker-host') return;
    if (checkedNodes.has(el)) return;
    checkedNodes.add(el);

    const tag = el.tagName;
    if (el.style && el.style.display === 'none') return;
    if (tag === 'INS' && el.classList && el.classList.contains('adsbygoogle')) {
      if (!isProtectedLegitDialog(el)) {
        hideAd(el);
      }
      return;
    }

    const idCls = ((el.id || '') + ' ' + (typeof el.className === 'string' ? el.className : '')).toLowerCase();
    if (
      (el.id && el.id.toLowerCase().startsWith('div-gpt-ad')) ||
      idCls.includes('ad-banner') ||
      idCls.includes('adbanner') ||
      idCls.includes('iklan') ||
      idCls.includes('sponsor-banner') ||
      idCls.includes('promo-banner')
    ) {
      if (!isProtectedLegitDialog(el) && el.offsetHeight > 0 && el.offsetHeight <= 400) {
        hideAd(el);
        return;
      }
    }

    if (tag === 'SCRIPT') {
      const src = el.getAttribute('src');
      if (src && isAdResourceUrl(src)) {
        el.remove();
        reportShield('script_iframe');
        return;
      }
    }

    if (tag === 'IFRAME') {
      const src = (el.getAttribute('src') || '').toLowerCase();
      if (isAdResourceUrl(src)) {
        el.remove();
        reportShield('script_iframe');
        return;
      }

    }

    // Neutralize/hide click-hijack anchor overlays or ad-video wrappers inside/over players
    if (tag === 'A' && el.getAttribute('href')) {
      const href = (el.getAttribute('href') || '').toLowerCase();
      const hasVideoChild = !!el.querySelector('video');
      const isExternal = href.startsWith('http') && !href.includes(location.hostname);
      const isExternalBlank = el.target === '_blank' && isExternal;
      if (hasVideoChild) return;
      if (
        isExternal &&
        !el.closest('header, nav, footer, video, [class*="player"], [id*="player"]') &&
        !isProtectedLegitDialog(el)
      ) {
        const img = el.querySelector('img');
        const labelHint = (
          (el.getAttribute('aria-label') || '') + ' ' +
          (el.getAttribute('title') || '') + ' ' +
          (img?.getAttribute('alt') || '')
        ).toLowerCase();
        const isLegitNavAction =
          /\b(login|sign\s*in|sign\s*up|register|account|profile|menu|home)\b/.test(labelHint);
        if (img && !isLegitNavAction && (el.innerText || '').trim().length < 24) {
          const w = img.offsetWidth || img.naturalWidth || 0;
          const h = img.offsetHeight || img.naturalHeight || 0;
          const looksLikeBanner = isAdResourceUrl(href) || isAdResourceUrl(img.src) ||
            (isExternalBlank && w >= 160 && h >= 35 && h <= 260 &&
             /[?&](?:aff|promo|affiliate)=/i.test(href));
          if (looksLikeBanner) {
            hideAd(el);
            return;
          }
          if (!img.complete) {
            img.addEventListener('load', () => {
              checkedNodes.delete(el);
              queueCandidate(el, true);
            }, { once: true });
          }
        }
      }
    }

    const st = getComputedStyle(el);
    if (st.display === 'none') return;
    const pos = st.position;
    if (pos !== 'fixed' && pos !== 'absolute' && pos !== 'sticky') return;

    const z = parseInt(st.zIndex || '0', 10) || 0;
    const vw = window.innerWidth || 1;
    const vh = window.innerHeight || 1;

    // Signature 3: Fake in-page push/social-bar notification modal over player/page
    if (pos === 'fixed' || pos === 'absolute') {
      if (!isProtectedLegitDialog(el)) {
        const txtLower = (el.innerText || '').toLowerCase();
        if (
          txtLower.length > 0 &&
          txtLower.length < 450 &&
          (txtLower.includes('your premium account') ||
            txtLower.includes('account is activated') ||
            txtLower.includes('follow the instruction') ||
            (txtLower.includes('new message') &&
              (txtLower.includes('accept') || txtLower.includes('cancel'))) ||
            txtLower.includes('click allow') ||
            txtLower.includes('virus detected'))
        ) {
          el.remove(); reportShield('dom');
          return;
        }
      }
    }

    if (z >= 99999 && (pos === 'fixed' || pos === 'absolute')) {
      if (isProtectedLegitDialog(el)) return;
      const txt = (el.innerText || '').trim();
      const bg = (st.backgroundColor || '').replace(/\s+/g, '');
      const isTransparent =
        parseFloat(st.opacity || '1') <= 0.05 ||
        bg === 'transparent' ||
        bg === 'rgba(0,0,0,0)';
      // Signature 1: Invisible full-viewport click-hijack trap
      if (
        txt === '' &&
        isTransparent &&
        !el.querySelector('input,button,video,audio,form,canvas') &&
        el.offsetWidth >= vw * 0.55 &&
        el.offsetHeight >= vh * 0.45
      ) {
        el.remove(); reportShield('dom');
        return;
      }
      // Signature 2: Max-int fixed vignette wrapper with sandboxed srcdoc iframe
      if (pos === 'fixed' && z >= 2000000000) {
        const sdFrame = tag === 'IFRAME'
          ? (el.hasAttribute('srcdoc') ? el : null)
          : el.querySelector('iframe[srcdoc]');
        if (sdFrame) {
          el.remove(); reportShield('dom');
          return;
        }
      }
    }

    if (pos === 'fixed' || pos === 'sticky') {
      if (
        (idCls.includes('popunder') ||
          idCls.includes('ad-overlay') ||
          idCls.includes('interstitial-ad')) &&
        !isProtectedLegitDialog(el)
      ) {
        el.remove(); reportShield('dom');
        return;
      }
      if (
        el.offsetHeight > 0 &&
        el.offsetHeight <= 160 &&
        !isProtectedLegitDialog(el) &&
        !el.closest('header, nav, footer, [class*="player"], [id*="player"], [class*="cookie"], [class*="consent"]')
      ) {
        const promoAnchor = el.querySelector('a[href^="http"] > img');
        const adFrame = el.querySelector('iframe');
        const hasAdClass =
          idCls.includes('iklan') ||
          idCls.includes('ad-banner') ||
          idCls.includes('promo-banner') ||
          idCls.includes('sticky-ad');
        const hasPromoAnchor = promoAnchor && (() => {
          const a = promoAnchor.closest('a');
          const href = (a?.getAttribute('href') || '').toLowerCase();
          const imgSrc = (promoAnchor.getAttribute('src') || '').toLowerCase();
          return (
            !href.includes(location.hostname) &&
            (imgSrc.endsWith('.gif') ||
              (a?.rel || '').toLowerCase().includes('nofollow') ||
              isAdResourceUrl(href))
          );
        })();
        const hasAdFrame = adFrame && isAdResourceUrl(adFrame.getAttribute('src'));
        if (hasAdClass || hasPromoAnchor || hasAdFrame) {
          hideAd(el);
        }
      }
    }
  };

  const enqueueNode = (node) => {
    if (!node || node.nodeType !== 1 || pendingQueue.length >= MAX_QUEUE_SIZE) return;
    const tag = node.tagName;
    if (tag === 'DIV' || tag === 'A' || tag === 'IFRAME' || tag === 'INS' || tag === 'SCRIPT') {
      queueCandidate(node);
    }
    if (node.querySelectorAll && pendingQueue.length < MAX_QUEUE_SIZE) {
      const sub = node.querySelectorAll('div,a,iframe,ins.adsbygoogle,script[src]');
      const limit = Math.min(sub.length, 48);
      for (let i = 0; i < limit && pendingQueue.length < MAX_QUEUE_SIZE; i++) {
        queueCandidate(sub[i]);
      }
    }
  };

  const flushPending = () => {
    rafScheduled = false;
    if (lifetime.signal.aborted) return;
    if (document.hidden || !document.body) return;
    let processed = 0;
    try {
      while (pendingQueue.length > 0 && processed < MAX_NODES_PER_FRAME) {
        const el = pendingQueue.shift();
        queued.delete(el);
        inspectCandidate(el);
        processed++;
      }
    } catch (_) {}
    if (missedChanges && pendingQueue.length < MAX_QUEUE_SIZE / 2) {
      missedChanges = false;
      // Bounded hit testing catches overlays even after a mutation burst.
      for (const x of [0.25, 0.5, 0.75]) {
        for (const y of [0.25, 0.5, 0.75]) {
          queueCandidate(document.elementFromPoint(innerWidth*x, innerHeight*y), true);
        }
      }
    }
    if (pendingQueue.length > 0) {
      scheduleFlush();
    }
  };

  const scheduleFlush = () => {
    if (rafScheduled || document.hidden) return;
    rafScheduled = true;
    const runner = window.requestAnimationFrame || ((fn) => setTimeout(fn, 16));
    runner(flushPending);
  };

  // Capture-phase magnet / .torrent handoff (never replays synthetic clicks)
  document.addEventListener('click', function(e) {
    if (window.__pakdmPickerActive) return;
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
  }, {capture:true, signal:lifetime.signal});

  // Monitor Shadow DOM roots (including closed mode used by Social Bar ad scripts)
  let origAttachShadow = null;
  let guardedAttachShadow = null;
  const shadowTimers = [];
  try {
    origAttachShadow = Element.prototype.attachShadow;
    if (typeof origAttachShadow === 'function') {
      guardedAttachShadow = function(init) {
        const sr = origAttachShadow.apply(this, arguments);
        const hostEl = this;
        if (hostEl && hostEl.id !== 'pakdm-picker-host' && !lifetime.signal.aborted) {
          const checkShadow = () => {
            if (lifetime.signal.aborted) return true;
            try {
              const txt = (sr.textContent || '').toLowerCase();
              if (
                txt.length > 0 &&
                txt.length < 600 &&
                (txt.includes('your premium account') ||
                  txt.includes('account is activated') ||
                  txt.includes('follow the instruction') ||
                  (txt.includes('new message') &&
                    (txt.includes('accept') || txt.includes('cancel'))) ||
                  txt.includes('click allow') ||
                  txt.includes('virus detected'))
              ) {
                hostEl.remove(); reportShield('dom');
                return true;
              }
            } catch (_) {}
            return false;
          };
          try {
            const srObs = new MutationObserver(() => {
              if (checkShadow()) srObs.disconnect();
            });
            srObs.observe(sr, { childList: true, subtree: true, characterData: true });
            lifetime.signal.addEventListener('abort', () => srObs.disconnect(), { once: true });
            const tid = setTimeout(() => { checkShadow(); }, 250);
            shadowTimers.push(tid);
          } catch (_) {}
        }
        return sr;
      };
      Element.prototype.attachShadow = guardedAttachShadow;
    }
  } catch (_) {}

  let shieldObserver = null;
  window.__pakdmShieldCleanup = () => {
    lifetime.abort();
    for (let i=0; i<Math.min(frames.length,32); i++) {
      try { frames[i].postMessage({pakdmShieldOff:true}, '*'); } catch (_) {}
    }
    window.__pakdmPickerCleanup?.();
    clearTimeout(sendTimer);
    clearTimeout(probeTimer);
    delete window.__pakdmBindShield;
    delete window.__pakdmBlockUnrequestedOpen;
    shieldObserver?.disconnect();
    pendingQueue.length = 0;
    while (shadowTimers.length) clearTimeout(shadowTimers.pop());
    if (window.open === guardedOpen) window.open = origOpen;
    if (guardedCreateEl && document.createElement === guardedCreateEl) {
      document.createElement = origCreateEl;
    }
    if (guardedAttachShadow && Element.prototype.attachShadow === guardedAttachShadow) {
      Element.prototype.attachShadow = origAttachShadow;
    }
    document.getElementById('pakdm-early-cosmetic')?.remove();
    document.getElementById('pakdm-generic-cosmetic')?.remove();
    for (const [el, [value, priority]] of hiddenByShield) {
      if (el.isConnected && el.style.display === 'none') {
        el.style.setProperty('display', value, priority);
      }
    }
    hiddenByShield.clear();
    delete window.__pakdmAdShieldV3;
    delete window.__pakdmShieldCleanup;
  };
  const attachObserver = () => {
    if (document.body) {
      collectTree(document.body);
      const initial = document.querySelectorAll(
        'iframe, ins.adsbygoogle, [id^="div-gpt-ad"], [class*="ad-banner"], [class*="adbanner"], [id*="adbanner"], div[style*="z-index"], a[style*="z-index"]'
      );
      const initCap = Math.min(initial.length, 200);
      for (let i = 0; i < initCap; i++) {
        queueCandidate(initial[i]);
      }
      // Also check direct body children for CSS-classed fixed overlays
      const bodyKids = document.body.children || [];
      for (let i = 0; i < Math.min(bodyKids.length, 80); i++) {
        queueCandidate(bodyKids[i]);
      }
      scheduleFlush();
    }
    if (document.documentElement) {
      shieldObserver = new MutationObserver((mutations) => {
        if (document.hidden) missedChanges = true;
        for (let m = 0; m < mutations.length; m++) {
          if (mutations[m].removedNodes.length && hiddenByShield.size) {
            for (const el of hiddenByShield.keys()) {
              if (!el.isConnected) hiddenByShield.delete(el);
            }
          }
          if (mutations[m].type === 'attributes') {
            const el = mutations[m].target;
            if (el.style && el.style.display !== 'none') queueCandidate(el, true);
            collectNames(el);
            continue;
          }
          const added = mutations[m].addedNodes;
          if (!added || added.length === 0) continue;
          for (let j = 0; j < added.length; j++) {
            enqueueNode(added[j]);
            if (j < 8) collectTree(added[j]);
          }
        }
        if (pendingQueue.length > 0) scheduleFlush();
      });
      shieldObserver.observe(document.documentElement, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: ['style', 'class', 'hidden', 'src', 'id'],
      });
    }
    document.addEventListener('visibilitychange', () => {
      if (!document.hidden && (missedChanges || pendingQueue.length)) scheduleFlush();
    }, {signal:lifetime.signal});
  };
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', attachObserver, { once: true, signal:lifetime.signal });
  } else {
    attachObserver();
  }
})();
''';

  /// Interactive Shadow-DOM Custom Block Element Picker supporting mouse hover/click
  /// (Windows) and touch tap + confirm (Android), Parent/Child traversal, Preview,
  /// Temporary vs Permanent save, and optional Network Source blocking.
  static const String elementPickerJs = r'''
(() => {
  if (window.__pakdmPickerCleanup) {
    window.__pakdmPickerCleanup();
    return 'stopped';
  }
  window.__pakdmPickerActive = true;

  const host = document.createElement('div');
  host.id = 'pakdm-picker-host';
  host.style.cssText = 'position:fixed;inset:0;z-index:2147483647;pointer-events:auto;touch-action:manipulation;';
  const shadow = host.attachShadow({ mode: 'open' });

  const box = document.createElement('div');
  box.style.cssText = 'position:fixed;pointer-events:none;border:2px solid #ef4444;background:rgba(239,68,68,0.22);border-radius:4px;display:none;transition:all 60ms ease;';

  const bar = document.createElement('div');
  bar.id = 'pk-toolbar';
  bar.style.cssText = [
    'position:fixed;left:12px;right:12px;bottom:14px;pointer-events:auto;',
    'background:#111827;color:#f9fafb;border:1px solid #10b981;border-radius:12px;',
    'padding:10px 12px;font:13px system-ui,sans-serif;box-shadow:0 8px 28px rgba(0,0,0,0.45);',
    'max-width:640px;margin:0 auto;'
  ].join('');
  bar.innerHTML = `
    <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;margin-bottom:6px;">
      <strong style="color:#34d399;">PakDM Element Picker</strong>
      <span id="pk-hint" style="font-size:11px;color:#9ca3af;">Hover or tap any element to select</span>
    </div>
    <div id="pk-sel" style="font:12px monospace;background:#1f2937;padding:6px 8px;border-radius:6px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;margin-bottom:8px;">(none selected)</div>
    <label id="pk-net-wrap" style="display:none;align-items:center;gap:6px;font-size:12px;margin-bottom:8px;cursor:pointer;">
      <input id="pk-net" type="checkbox" />
      <span id="pk-net-lbl">Also block external network source</span>
    </label>
    <div style="display:flex;flex-wrap:wrap;gap:6px;">
      <button id="pk-up" type="button">Parent ↑</button>
      <button id="pk-down" type="button">Child ↓</button>
      <button id="pk-preview" type="button">Preview</button>
      <button id="pk-temp" type="button">Hide Session</button>
      <button id="pk-perm" type="button" style="background:#059669;color:#fff;border-color:#059669;font-weight:600;">Block Permanently</button>
      <button id="pk-cancel" type="button">Cancel</button>
    </div>
  `;
  const btnStyle = 'padding:5px 10px;border-radius:7px;border:1px solid #374151;background:#1f2937;color:#f3f4f6;cursor:pointer;font-size:12px;';
  bar.querySelectorAll('button').forEach(b => {
    if (b.id !== 'pk-perm') b.style.cssText = btnStyle;
    else b.style.cssText = btnStyle + 'background:#059669;border-color:#059669;font-weight:600;';
  });

  shadow.appendChild(box);
  shadow.appendChild(bar);
  document.documentElement.appendChild(host);

  let currentEl = null;
  let childStack = [];
  let locked = false;
  let previewHidden = [];

  const selEl = shadow.getElementById('pk-sel');
  const netWrap = shadow.getElementById('pk-net-wrap');
  const netCb = shadow.getElementById('pk-net');
  const netLbl = shadow.getElementById('pk-net-lbl');

  function escapeIdent(s) {
    return String(s).replace(/([^a-zA-Z0-9_-])/g, '\\$1');
  }

  function buildSelector(el) {
    if (!el || el === document.body || el === document.documentElement) return '';
    if (el.id && /^[a-zA-Z][a-zA-Z0-9_-]{1,40}$/.test(el.id)) {
      return '#' + escapeIdent(el.id);
    }
    const parts = [];
    let cur = el;
    for (let depth = 0; cur && cur !== document.body && depth < 4; depth++) {
      let part = cur.tagName.toLowerCase();
      if (cur.id && /^[a-zA-Z][a-zA-Z0-9_-]{1,40}$/.test(cur.id)) {
        parts.unshift('#' + escapeIdent(cur.id));
        break;
      }
      const cls = typeof cur.className === 'string'
        ? cur.className.trim().split(/\s+/).filter(c => c && c.length <= 32 && !/\d{4,}/.test(c)).slice(0, 2)
        : [];
      if (cls.length) {
        part += '.' + cls.map(escapeIdent).join('.');
      } else if (cur.parentElement) {
        const siblings = Array.from(cur.parentElement.children).filter(c => c.tagName === cur.tagName);
        if (siblings.length > 1) {
          part += ':nth-of-type(' + (siblings.indexOf(cur) + 1) + ')';
        }
      }
      parts.unshift(part);
      const joined = parts.join(' > ');
      try {
        if (document.querySelectorAll(joined).length <= 3) return joined;
      } catch (_) {}
      cur = cur.parentElement;
    }
    return parts.join(' > ');
  }

  function externalSrcOf(el) {
    if (!el) return '';
    const candidate = el.getAttribute?.('src') || el.querySelector?.('img[src],iframe[src]')?.getAttribute('src') || '';
    if (!candidate) return '';
    try {
      const u = new URL(candidate, location.href);
      if ((u.protocol === 'http:' || u.protocol === 'https:') && u.hostname !== location.hostname) {
        return u.href;
      }
    } catch (_) {}
    return '';
  }

  function clearPreview() {
    for (const [el, prev] of previewHidden) {
      el.style.display = prev;
    }
    previewHidden = [];
  }

  function highlight(el) {
    if (!el || el === host || host.contains(el) || el === document.body || el === document.documentElement) return;
    currentEl = el;
    const r = el.getBoundingClientRect();
    box.style.display = 'block';
    box.style.left = r.left + 'px';
    box.style.top = r.top + 'px';
    box.style.width = r.width + 'px';
    box.style.height = r.height + 'px';
    const sel = buildSelector(el);
    selEl.textContent = sel || el.tagName.toLowerCase();
    const extSrc = externalSrcOf(el);
    if (extSrc) {
      netWrap.style.display = 'flex';
      netLbl.textContent = 'Also block network source: ' + new URL(extSrc).hostname;
      netCb.dataset.src = extSrc;
    } else {
      netWrap.style.display = 'none';
      netCb.checked = false;
      netCb.dataset.src = '';
    }
  }

  const BROAD_SELECTORS = new Set([
    'body', 'html', 'main', 'header', 'nav', 'footer',
    '.container', '.wrapper', '.content', '#content', '#main'
  ]);

  function isBroadSelector(sel) {
    if (!sel) return true;
    const lower = sel.trim().toLowerCase();
    return BROAD_SELECTORS.has(lower);
  }

  function promoteAdContainer(el) {
    if (!el || el === document.body || el === document.documentElement) return el;
    let target = el;
    if (target.tagName === 'IMG' && target.parentElement?.tagName === 'A') {
      target = target.parentElement;
    }
    const parent = target.parentElement;
    if (
      target.tagName === 'A' &&
      parent &&
      (parent.tagName === 'DIV' || parent.tagName === 'ASIDE') &&
      parent.children.length === 1 &&
      (parent.innerText || '').trim().length < 40
    ) {
      const pSel = buildSelector(parent);
      if (pSel && !isBroadSelector(pSel)) {
        return parent;
      }
    }
    return target;
  }

  function targetAt(e) {
    return document.elementsFromPoint(e.clientX, e.clientY)
      .find(node => node !== host && !host.contains(node));
  }
  function onMove(e) {
    if (locked) return;
    const t = targetAt(e);
    if (t && t !== host && !host.contains(t)) {
      childStack = [];
      highlight(promoteAdContainer(t));
    }
  }

  function onClick(e) {
    if (e.composedPath().includes(bar)) return;
    e.preventDefault();
    e.stopPropagation();
    e.stopImmediatePropagation();
    const t = targetAt(e);
    if (t && t !== host && !host.contains(t)) {
      locked = true;
      childStack = [];
      highlight(promoteAdContainer(t));
    }
  }

  function blockEvent(e) {
    if (e.target === host || host.contains(e.target)) return;
    e.preventDefault();
    e.stopPropagation();
    e.stopImmediatePropagation();
  }

  window.__pakdmPickAt = onClick;
  function cleanup() {
    delete window.__pakdmPickAt;
    clearPreview();
    document.removeEventListener('mousemove', onMove, true);
    document.removeEventListener('click', onClick, true);
    document.removeEventListener('mousedown', blockEvent, true);
    document.removeEventListener('mouseup', blockEvent, true);
    document.removeEventListener('pointerdown', blockEvent, true);
    document.removeEventListener('pointerup', blockEvent, true);
    document.removeEventListener('touchstart', blockEvent, true);
    document.removeEventListener('touchend', blockEvent, true);
    host.remove();
    window.__pakdmPickerActive = false;
    delete window.__pakdmPickerCleanup;
  }
  window.__pakdmPickerCleanup = cleanup;

  shadow.getElementById('pk-up').onclick = () => {
    if (currentEl && currentEl.parentElement && currentEl.parentElement !== document.body) {
      clearPreview();
      childStack.push(currentEl);
      locked = true;
      highlight(currentEl.parentElement);
    }
  };
  shadow.getElementById('pk-down').onclick = () => {
    if (childStack.length > 0) {
      clearPreview();
      highlight(childStack.pop());
    }
  };
  shadow.getElementById('pk-preview').onclick = () => {
    if (previewHidden.length > 0) {
      clearPreview();
      return;
    }
    const sel = selEl.textContent;
    if (!sel || sel === '(none selected)' || isBroadSelector(sel) ||
        !currentEl || currentEl.matches('header,nav,footer,main,form,.container,.wrapper') ||
        currentEl.querySelector('video,form,input,button,nav') ||
        document.querySelectorAll(sel).length !== 1) return;
    try {
      document.querySelectorAll(sel).forEach(el => {
        if (el !== host && !host.contains(el)) {
          previewHidden.push([el, el.style.display]);
          el.style.setProperty('display', 'none', 'important');
        }
      });
    } catch (_) {}
  };
  const submit = async (temporary) => {
    const sel = selEl.textContent;
    if (!sel || sel === '(none selected)' || isBroadSelector(sel) ||
        !currentEl || currentEl.matches('header,nav,footer,main,form,.container,.wrapper') ||
        currentEl.querySelector('video,form,input,button,nav') ||
        document.querySelectorAll(sel).length !== 1) return;
    const netUrl = netCb.checked ? (netCb.dataset.src || '') : '';
    if (host.dataset.saving === 'yes') return;
    host.dataset.saving = 'yes';
    let saved = false;
    try {
      saved = (await window.flutter_inappwebview?.callHandler?.('pakdmElementPicked', {
        host: location.hostname, selector: sel, networkSourceUrl: netUrl, temporary
      })) === true;
    } catch (_) {}
    host.dataset.saving = 'no';
    if (!saved) {
      clearPreview();
      shadow.getElementById('pk-hint').textContent = 'Could not save this selection. Try another element.';
      return;
    }
    if (!host.isConnected) return;
    clearPreview();
    currentEl.style.setProperty('display', 'none', 'important');
    cleanup();
  };
  shadow.getElementById('pk-temp').onclick = () => submit(true);
  shadow.getElementById('pk-perm').onclick = () => submit(false);
  shadow.getElementById('pk-cancel').onclick = cleanup;

  document.addEventListener('mousemove', onMove, true);
  document.addEventListener('click', onClick, true);
  document.addEventListener('mousedown', blockEvent, true);
  document.addEventListener('mouseup', blockEvent, true);
  document.addEventListener('pointerdown', blockEvent, true);
  document.addEventListener('pointerup', blockEvent, true);
  document.addEventListener('touchstart', blockEvent, true);
  document.addEventListener('touchend', blockEvent, true);
  return 'started';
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
      if (el.querySelector && el.querySelector('input[type="password"], form[action*="login"], iframe[src*="recaptcha"], iframe[src*="hcaptcha"]')) return;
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

  /// Click-time active media snapshot JS for TikTok scrolling feeds and Instagram
  /// single-current-reel detection in PakDM Built-in Browser (non-Fiber priority,
  /// zero clipboard hijacking, never forwards bare tiktok.com homepage).
  static const String activeMediaSnapshotJs = r'''
(() => {
  const host = (location.hostname || '').toLowerCase();
  const vw = window.innerWidth || 1280;
  const vh = window.innerHeight || 720;

  function selectActiveVideo() {
    let best = null;
    let bestScore = -1;
    for (const v of document.querySelectorAll('video')) {
      const r = v.getBoundingClientRect();
      if (!r || r.width < 120 || r.height < 120) continue;
      const iw = Math.max(0, Math.min(r.right, vw) - Math.max(r.left, 0));
      const ih = Math.max(0, Math.min(r.bottom, vh) - Math.max(r.top, 0));
      const ratio = (iw * ih) / Math.max(r.width * r.height, 1);
      if (ratio < 0.35) continue;
      const playing = !v.paused && !v.ended && v.readyState >= 2;
      const centerBonus = Math.max(0, 1 - Math.abs((r.top + r.bottom) / 2 - vh / 2) / Math.max(vh, 1));
      const score = (playing ? 10 : 0) + ratio * 5 + centerBonus * 3;
      if (score > bestScore) {
        bestScore = score;
        best = { video: v, ratio };
      }
    }
    return best;
  }

  function findContainer(el, sels) {
    let cur = el;
    for (let i = 0; i < 14 && cur; i++) {
      if (cur.matches && sels.some(s => { try { return cur.matches(s); } catch (_) { return false; } })) return cur;
      cur = cur.parentElement;
    }
    return el?.parentElement || null;
  }

  if (host === 'tiktok.com' || host.endsWith('.tiktok.com')) {
    if (/\/(?:video|photo)\/\d{8,24}/i.test(location.pathname)) {
      return { ok: true, platform: 'tiktok', kind: 'media', url: location.href.split('?')[0] };
    }
    const active = selectActiveVideo();
    if (!active) return { ok: false, ambiguous: true, platform: 'tiktok', reason: 'No visible playing TikTok video on screen.' };
    const container = findContainer(active.video, ['article', '[data-e2e="recommend-list-item-container"]', '[data-e2e="browse-video"]']);
    const link = container?.querySelector?.('a[href*="/video/"], a[href*="/photo/"]');
    const href = link?.getAttribute?.('href') || link?.href || '';
    const lm = href.match(/(?:https?:\/\/(?:www\.|m\.)?tiktok\.com)?(\/@[^/?#]+\/(?:video|photo)\/\d{8,24}|\/(?:video|photo)\/\d{8,24})/i);
    if (lm) return { ok: true, platform: 'tiktok', kind: 'media', url: 'https://www.tiktok.com' + lm[1] };

    let vidId = null;
    let node = active.video;
    for (let i = 0; i < 8 && node && !vidId; i++) {
      const m = String(node.id || '').match(/xgwrapper-\d+-(\d{15,24})/i);
      if (m) vidId = m[1];
      node = node.parentElement;
    }
    if (!vidId) {
      const xg = container?.querySelector?.('[id^="xgwrapper-"]');
      const m = String(xg?.id || '').match(/xgwrapper-\d+-(\d{15,24})/i);
      if (m) vidId = m[1];
    }
    if (vidId) {
      const authorEl = container?.querySelector?.('[data-e2e="video-author-uniqueid"], a[href^="/@"]');
      let author = '_';
      if (authorEl) {
        const am = String(authorEl.getAttribute?.('href') || '').match(/\/@([a-zA-Z0-9._-]+)/);
        const txt = String(authorEl.textContent || '').trim().replace(/^@/, '');
        if (am && am[1]) author = am[1];
        else if (/^[a-zA-Z0-9._-]+$/.test(txt)) author = txt;
      }
      return { ok: true, platform: 'tiktok', kind: 'media', url: 'https://www.tiktok.com/@' + author + '/video/' + vidId };
    }
    const direct = String(active.video.currentSrc || active.video.src || '').trim();
    if (direct.startsWith('http://') || direct.startsWith('https://')) {
      return { ok: true, platform: 'tiktok', kind: 'download', url: direct };
    }
    return { ok: false, ambiguous: true, platform: 'tiktok', reason: 'Could not confirm the exact video URL on this scrolling feed. Tap Share -> Copy Link on the video.' };
  }

  if (host === 'instagram.com' || host.endsWith('.instagram.com')) {
    const um = location.pathname.match(/^\/(reels?|p)\/([A-Za-z0-9_-]{5,32})(?:\/|$)/i);
    if (um) {
      const seg = um[1].toLowerCase().startsWith('reel') ? 'reel' : 'p';
      return { ok: true, platform: 'instagram', kind: 'media', url: 'https://www.instagram.com/' + seg + '/' + um[2] + '/' };
    }
    const active = selectActiveVideo();
    if (!active || active.ratio < 0.5) {
      return { ok: false, ambiguous: true, platform: 'instagram', reason: 'Scroll directly onto a single visible Instagram Reel before downloading.' };
    }
    const container = findContainer(active.video, ['article', '[role="presentation"]']);
    const link = container?.querySelector?.('a[href*="/reel/"], a[href*="/reels/"], a[href*="/p/"]');
    const href = link?.getAttribute?.('href') || link?.href || '';
    const lm = href.match(/\/(reels?|p)\/([A-Za-z0-9_-]{5,32})(?:\/|\?|$)/i);
    if (lm) {
      const seg = lm[1].toLowerCase().startsWith('reel') ? 'reel' : 'p';
      return { ok: true, platform: 'instagram', kind: 'media', url: 'https://www.instagram.com/' + seg + '/' + lm[2] + '/' };
    }
    const direct = String(active.video.currentSrc || active.video.src || '').trim();
    if (direct.startsWith('http://') || direct.startsWith('https://')) {
      return { ok: true, platform: 'instagram', kind: 'download', url: direct };
    }
    return { ok: false, ambiguous: true, platform: 'instagram', reason: 'Could not uniquely identify the current reel. Open the reel or use Share -> Copy Link.' };
  }

  return { ok: false, ambiguous: false, platform: 'other', url: location.href };
})();
''';

  /// Lightweight TrustedTypes-safe JS sniffer injected into pages.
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

  /// Legacy helper kept for compatibility; new flows use `DownloadController.addOfflineBundle`
  /// backed by `OfflineBundleRunner`.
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
    final assetsDir =
        Directory('${bundleDir.path}${Platform.pathSeparator}assets');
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
        if (resolved == null ||
            (resolved.scheme != 'http' && resolved.scheme != 'https')) {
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
            final ext = resolved.pathSegments.isNotEmpty &&
                    resolved.pathSegments.last.contains('.')
                ? resolved.pathSegments.last
                    .split('.')
                    .last
                    .replaceAll(RegExp(r'[^a-zA-Z0-9]'), '')
                : 'bin';
            final localName = 'asset_$i.${ext.isEmpty ? 'bin' : ext}';
            final outFile =
                File('${assetsDir.path}${Platform.pathSeparator}$localName');
            await outFile.writeAsBytes(resp.bodyBytes, flush: true);
            rewrittenHtml = rewrittenHtml.replaceAll(raw, 'assets/$localName');
            savedCount++;
          }
        } catch (_) {}
      }

      final indexFile =
          File('${bundleDir.path}${Platform.pathSeparator}index.html');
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
