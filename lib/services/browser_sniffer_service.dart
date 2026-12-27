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
    if (PakEngineFfi.shared.isAvailable) {
      final kind = PakEngineFfi.shared.adblockCheckKind(
        rawUrl,
        sourceUrl: sourceUrl,
        requestType: requestType,
      );
      if (kind != 0) return kind;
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

  /// Layer 2 + 3 + 4: Document-start shield injected via `initialUserScripts`
  /// (`AT_DOCUMENT_START`) before page scripts run.
  ///
  /// Safety invariants:
  /// - NEVER performs automatic synthetic click replay.
  /// - Strictly protects login forms, password fields, payment frames, video
  ///   controls, cookie consent notices, and real CAPTCHAs.
  static String buildDocumentStartShieldJs({String earlyCss = ''}) {
    final escapedCss = jsonEncode(earlyCss);
    return _documentStartShieldJs.replaceAll('__PAKDM_EARLY_CSS__', escapedCss);
  }

  static String buildAntiPopunderJs({bool strict = true}) =>
      buildDocumentStartShieldJs();

  static const String _documentStartShieldJs = r'''
(() => {
  const EARLY_CSS = __PAKDM_EARLY_CSS__;
  function applyEarlyCss(cssText) {
    if (!cssText) return;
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
        st.textContent = cssText;
      };
      if (document.head || document.documentElement) {
        mount();
      } else {
        document.addEventListener('DOMContentLoaded', mount, { once: true });
      }
    } catch (_) {}
  }
  applyEarlyCss(EARLY_CSS);

  if (window.__pakdmAdShieldV3) return;
  window.__pakdmAdShieldV3 = true;
  const lifetime = new AbortController();
  const hiddenByShield = new Map();
  const hideAd = el => {
    if (!hiddenByShield.has(el)) {
      hiddenByShield.set(el, [el.style.display, el.style.getPropertyPriority('display')]);
    }
    el.style.setProperty('display','none','important');
  };

  const notifyPopupBlocked = () => {
    try {
      if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
        window.flutter_inappwebview.callHandler('pakdmShieldEvent', { kind: 'popup' });
      }
    } catch (_) {}
  };

  const pageHost = (location.hostname || '').toLowerCase();
  const origOpen = window.open;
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
      const isAuthPopup =
        h.includes('accounts.google.') ||
        h.includes('login.microsoftonline.') ||
        h.includes('appleid.apple.') ||
        h.includes('paypal.com') ||
        h.includes('stripe.com') ||
        s.includes('/oauth') ||
        s.includes('dialog/oauth') ||
        (h === 'github.com' && s.includes('/login'));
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
  ];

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
      idCls.includes('adbanner')
    ) {
      if (!isProtectedLegitDialog(el) && el.offsetHeight > 0 && el.offsetHeight <= 400) {
        hideAd(el);
        return;
      }
    }

    if (tag === 'IFRAME') {
      const src = (el.getAttribute('src') || '').toLowerCase();
      for (let i = 0; i < AD_IFRAME_HINTS.length; i++) {
        if (src.includes(AD_IFRAME_HINTS[i])) {
          el.remove();
          return;
        }
      }
    }

    // Neutralize/hide click-hijack anchor overlays or ad-video wrappers inside/over players
    if (tag === 'A' && el.getAttribute('href')) {
      const href = (el.getAttribute('href') || '').toLowerCase();
      const hasVideoChild = !!el.querySelector('video');
      const isExternalBlank = el.target === '_blank' && href.startsWith('http') && !href.includes(location.hostname);
      if (hasVideoChild && isExternalBlank) {
        hideAd(el);
        return;
      }
    }

    const st = getComputedStyle(el);
    if (st.display === 'none') return;
    const pos = st.position;
    if (pos !== 'fixed' && pos !== 'absolute' && pos !== 'sticky') return;

    const z = parseInt(st.zIndex || '0', 10) || 0;
    const vw = window.innerWidth || 1;
    const vh = window.innerHeight || 1;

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
        el.remove();
        return;
      }
      // Signature 2: Max-int fixed vignette wrapper with sandboxed srcdoc iframe
      if (pos === 'fixed' && z >= 2000000000) {
        const sdFrame = tag === 'IFRAME'
          ? (el.hasAttribute('srcdoc') ? el : null)
          : el.querySelector('iframe[srcdoc]');
        if (sdFrame) {
          el.remove();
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
        el.remove();
      }
    }
  };

  const enqueueNode = (node) => {
    if (!node || node.nodeType !== 1 || pendingQueue.length >= MAX_QUEUE_SIZE) return;
    const tag = node.tagName;
    if (tag === 'DIV' || tag === 'A' || tag === 'IFRAME' || tag === 'INS') {
      queueCandidate(node);
    }
    if (node.querySelectorAll && pendingQueue.length < MAX_QUEUE_SIZE) {
      const sub = node.querySelectorAll('div,a,iframe,ins.adsbygoogle');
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

  let shieldObserver = null;
  window.__pakdmShieldCleanup = () => {
    lifetime.abort();
    shieldObserver?.disconnect();
    pendingQueue.length = 0;
    if (window.open === guardedOpen) window.open = origOpen;
    document.getElementById('pakdm-early-cosmetic')?.remove();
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
            continue;
          }
          const added = mutations[m].addedNodes;
          if (!added || added.length === 0) continue;
          for (let j = 0; j < added.length; j++) {
            enqueueNode(added[j]);
          }
        }
        if (pendingQueue.length > 0) scheduleFlush();
      });
      shieldObserver.observe(document.documentElement, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: ['style', 'class', 'hidden'],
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
  host.style.cssText = 'position:fixed;inset:0;z-index:2147483647;pointer-events:none;';
  const shadow = host.attachShadow({ mode: 'open' });

  const box = document.createElement('div');
  box.style.cssText = 'position:fixed;pointer-events:none;border:2px solid #ef4444;background:rgba(239,68,68,0.22);border-radius:4px;display:none;transition:all 60ms ease;';

  const bar = document.createElement('div');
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

  function onMove(e) {
    if (locked) return;
    const t = document.elementFromPoint(e.clientX, e.clientY);
    if (t && t !== host && !host.contains(t)) {
      childStack = [];
      highlight(t);
    }
  }

  function onClick(e) {
    if (e.target === host || host.contains(e.target)) return;
    e.preventDefault();
    e.stopPropagation();
    e.stopImmediatePropagation();
    const t = document.elementFromPoint(e.clientX, e.clientY);
    if (t && t !== host && !host.contains(t)) {
      locked = true;
      childStack = [];
      highlight(t);
    }
  }

  function cleanup() {
    clearPreview();
    document.removeEventListener('mousemove', onMove, true);
    document.removeEventListener('click', onClick, true);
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
    if (!sel || sel === '(none selected)') return;
    try {
      document.querySelectorAll(sel).forEach(el => {
        if (el !== host && !host.contains(el)) {
          previewHidden.push([el, el.style.display]);
          el.style.setProperty('display', 'none', 'important');
        }
      });
    } catch (_) {}
  };
  const submit = (temporary) => {
    const sel = selEl.textContent;
    if (!sel || sel === '(none selected)') return;
    const netUrl = netCb.checked ? (netCb.dataset.src || '') : '';
    try {
      document.querySelectorAll(sel).forEach(el => {
        if (el !== host && !host.contains(el)) {
          el.style.setProperty('display', 'none', 'important');
        }
      });
    } catch (_) {}
    if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
      window.flutter_inappwebview.callHandler('pakdmElementPicked', {
        host: location.hostname,
        selector: sel,
        networkSourceUrl: netUrl,
        temporary: temporary,
      });
    }
    cleanup();
  };
  shadow.getElementById('pk-temp').onclick = () => submit(true);
  shadow.getElementById('pk-perm').onclick = () => submit(false);
  shadow.getElementById('pk-cancel').onclick = cleanup;

  document.addEventListener('mousemove', onMove, true);
  document.addEventListener('click', onClick, true);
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
