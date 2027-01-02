/**
 * PakDM Companion — Zero-Friction MV3 Download Bridge Service Worker (Protocol v3).
 *
 * - Primary transport: Authenticated Native Messaging (`com.pakdm.host` -> `pak-nmhost.exe`)
 * - Instant auto-capture of browser file downloads ON by default (durable accept-before-cancel)
 * - Passive webRequest media stream detector (.mp4, .m3u8, .mpd, .webm, .mp3, .m4a, .torrent)
 * - On-demand scoped session cookie lookup strictly at download handoff time (never logged)
 * - Zero ad-blocker bloat (ad-blocking lives in PakDM Built-in Browser)
 */

const HOST_NAME = "com.pakdm.host";
const STORE_COMPLIANCE_MODE = false;
const PROTOCOL_VERSION = 3;
const CLIENT_NAME = "pakdm-companion";
const CLIENT_VERSION = chrome.runtime.getManifest()?.version || "1.7.5";
const RPC_TIMEOUT_MS = 6500;
const MAX_COOKIE_LEN = 7500;

const DEFAULT_CAPTURE_EXTS = [
  "zip", "rar", "7z", "tar", "gz", "xz", "bz2",
  "exe", "msi", "apk", "dmg", "deb", "appimage", "iso", "torrent",
  "mp4", "mkv", "webm", "avi", "mov", "mp3", "flac", "aac", "m4a",
  "pdf", "docx", "xlsx", "pptx", "epub"
];

let captureExts = new Set(DEFAULT_CAPTURE_EXTS);
let excludePatterns = [
  "*gstatic.com/*/sounds/*",
  "*doubleclick.net/*",
  "*google-analytics.com/*"
];
let pausedSites = new Set();
let minSizeKb = 0;
let captureUnknownSize = true;
let captureTorrents = true;
let captureMagnets = true;
let desktopCapabilities = {};
let autoCaptureEnabled = true;

// Per-tab detected media streams: tabId -> Map<url, StreamItem>
const tabMedia = new Map();
const reqHeadersByReqId = new Map();
const frameUrlsByKey = new Map();

function generateRequestId() {
  if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
    return crypto.randomUUID();
  }
  return `req_${Date.now()}_${Math.random().toString(36).slice(2, 10)}`;
}

function wildcardToRegex(pat) {
  const esc = String(pat)
    .replace(/[.+^${}()|[\]\\]/g, "\\$&")
    .replace(/\*/g, ".*");
  return new RegExp("^" + esc + "$", "i");
}

function isExcludedUrl(url) {
  if (!url) return false;
  for (const pat of excludePatterns) {
    if (!pat) continue;
    try {
      if (wildcardToRegex(pat).test(url)) return true;
    } catch (_) {}
  }
  return false;
}

function isSupportedScheme(url) {
  if (!url || typeof url !== "string") return false;
  const lower = url.trim().toLowerCase();
  return (
    lower.startsWith("http://") ||
    lower.startsWith("https://") ||
    lower.startsWith("magnet:")
  );
}

/**
 * In the Chrome/Edge Web Store edition (`STORE_COMPLIANCE_MODE === true`),
 * YouTube / GoogleVideo URLs are strictly excluded from media sniffing,
 * context menus, and download handoff per Chrome Web Store program policies.
 */
function isStoreRestrictedUrl(rawUrl) {
  if (!STORE_COMPLIANCE_MODE || !rawUrl) return false;
  try {
    const host = new URL(String(rawUrl)).hostname.toLowerCase();
    return (
      host === "youtube.com" ||
      host.endsWith(".youtube.com") ||
      host === "youtu.be" ||
      host.endsWith(".youtu.be") ||
      host === "googlevideo.com" ||
      host.endsWith(".googlevideo.com")
    );
  } catch (_) {
    return false;
  }
}

function extractExtension(url, filename) {
  const candidate = (filename || url || "").split("?")[0].split("#")[0];
  const dot = candidate.lastIndexOf(".");
  if (dot < 0 || dot === candidate.length - 1) return "";
  return candidate.slice(dot + 1).toLowerCase();
}

async function getScopedCookieHeader(targetUrl) {
  if (!targetUrl || !targetUrl.startsWith("http") || !chrome.cookies) {
    return null;
  }
  try {
    const cookies = await chrome.cookies.getAll({ url: targetUrl });
    if (!cookies || cookies.length === 0) return null;
    const joined = cookies.map((c) => `${c.name}=${c.value}`).join("; ");
    if (!joined || joined.length > MAX_COOKIE_LEN) return null;
    return joined;
  } catch (_) {
    return null;
  }
}

function sendNativeRpc(action, payload = {}, timeoutMs = RPC_TIMEOUT_MS, requestId = generateRequestId()) {
  return new Promise((resolve) => {
    const envelope = {
      protocolVersion: PROTOCOL_VERSION,
      client: CLIENT_NAME,
      clientVersion: CLIENT_VERSION,
      requestId,
      action,
      payload
    };

    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      resolve({
        ok: false,
        protocolVersion: PROTOCOL_VERSION,
        status: "ERROR",
        errorCode: "APP_NOT_READY",
        message: "Timed out waiting for PakDM native host."
      });
    }, timeoutMs);

    try {
      chrome.runtime.sendNativeMessage(HOST_NAME, envelope, (resp) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);

        const lastErr = chrome.runtime.lastError;
        if (lastErr) {
          const msg = String(lastErr.message || "Native host unavailable");
          const lower = msg.toLowerCase();
          if (lower.includes("forbidden") || lower.includes("access")) {
            resolve({
              ok: false,
              protocolVersion: PROTOCOL_VERSION,
              status: "HOST_FORBIDDEN",
              errorCode: "HOST_FORBIDDEN",
              extensionId: chrome.runtime.id || "",
              message: "Extension ID is not authorized in PakDM native host manifest."
            });
            return;
          }
          resolve({
            ok: false,
            protocolVersion: PROTOCOL_VERSION,
            status: "APP_NOT_INSTALLED",
            errorCode: "APP_NOT_INSTALLED",
            message: msg
          });
          return;
        }

        if (!resp || typeof resp !== "object") {
          resolve({
            ok: false,
            protocolVersion: PROTOCOL_VERSION,
            status: "ERROR",
            errorCode: "INVALID_REQUEST",
            message: "Empty response from PakDM native host."
          });
          return;
        }
        resolve(resp);
      });
    } catch (err) {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({
        ok: false,
        protocolVersion: PROTOCOL_VERSION,
        status: "APP_NOT_INSTALLED",
        errorCode: "APP_NOT_INSTALLED",
        message: String(err?.message || err || "Native messaging failed.")
      });
    }
  });
}

async function syncDesktopConfig() {
  const resp = await sendNativeRpc("getConfig", {});
  if (resp?.ok && resp.config) {
    // COMPATIBILITY (Protocol v3): Distinguish an intentionally empty `captureExts: []`
    // (auto file-type capture OFF) from a missing field on legacy hosts (keep defaults).
    if (Array.isArray(resp.config.captureExts)) {
      captureExts = new Set(
        resp.config.captureExts
          .map((x) => String(x).trim().replace(/^\./, "").toLowerCase())
          .filter((x) => x.length > 0)
      );
    }
    if (Array.isArray(resp.config.excludePatterns)) {
      excludePatterns = resp.config.excludePatterns.map((x) => String(x));
    }
    if (Array.isArray(resp.config.pausedSites)) {
      pausedSites = new Set(
        resp.config.pausedSites.map((x) => String(x).trim().toLowerCase()).filter(Boolean)
      );
    }
    if (typeof resp.config.minKb === "number" && Number.isFinite(resp.config.minKb) && resp.config.minKb >= 0) {
      minSizeKb = resp.config.minKb;
    }
    if (typeof resp.config.captureUnknownSize === "boolean") {
      captureUnknownSize = resp.config.captureUnknownSize;
    }
    if (typeof resp.config.captureTorrents === "boolean") {
      captureTorrents = resp.config.captureTorrents;
    }
    if (typeof resp.config.captureMagnets === "boolean") {
      captureMagnets = resp.config.captureMagnets;
    }
    if (resp.config.capabilities && typeof resp.config.capabilities === "object") {
      desktopCapabilities = { ...resp.config.capabilities };
    } else {
      desktopCapabilities = {};
    }
  }
}

const MAX_VISIBLE_MEDIA = 6;
const rejectedMediaByTab = new Map(); // tabId -> Set<dedupKey>

function markRejectedMedia(tabId, url, frameId = 0) {
  if (typeof tabId !== "number" || tabId < 0 || !url) return;
  let set = rejectedMediaByTab.get(tabId);
  if (!set) {
    set = new Set();
    rejectedMediaByTab.set(tabId, set);
  }
  set.add(mediaDedupKey(url, frameId));
  if (set.size > 120) {
    set.delete(set.values().next().value);
  }
}

function isRejectedMedia(tabId, url, frameId = 0) {
  const set = rejectedMediaByTab.get(tabId);
  if (!set || set.size === 0) return false;
  return set.has(mediaDedupKey(url, frameId)) || set.has(mediaDedupKey(url, 0));
}

function socialFeed(raw) {
  try {
    const u = new URL(raw);
    const h = u.hostname.replace(/^(www|mobile|m|web)\./, '');
    return ['facebook.com','instagram.com','twitter.com','x.com','reddit.com','tiktok.com'].includes(h)
      && /^\/(home|home\.php|watch|feed|reels|for-you)?\/?$/.test(u.pathname)
      && !u.searchParams.has('v');
  } catch (_) { return false; }
}

function getFilteredTabMedia(tabId, { pageUrl = "", frameId } = {}) {
  if (socialFeed(pageUrl)) return [];
  const map = typeof tabId === "number" ? tabMedia.get(tabId) : null;
  if (!map || map.size === 0) return [];
  let list = Array.from(map.values()).reverse()
    .filter(x => !socialFeed(x.pageUrl) && !socialFeed(x.referer) &&
        (frameId === undefined || x.frameId === frameId));
  if (pageUrl) {
    const cleanPage = String(pageUrl).split("#")[0];
    const matching = list.filter(
      (it) => !it.pageUrl || String(it.pageUrl).split("#")[0] === cleanPage
    );
    list = matching;
  }
  // INVARIANT (#05): Return ONE unified capped list for badge, floating button,
  // dropdown menu, and toolbar popup so counts and items always match exactly.
  return list.slice(0, MAX_VISIBLE_MEDIA);
}

function updateTabBadge(tabId) {
  const actionApi = chrome.action || chrome.browserAction;
  if (!actionApi || tabId < 0) return;
  const count = getFilteredTabMedia(tabId).length;
  try {
    actionApi.setBadgeText({ tabId, text: count > 0 ? String(count) : "" });
    if (count > 0) {
      actionApi.setBadgeBackgroundColor({ tabId, color: "#0e7c5b" });
    }
  } catch (_) {}
}

function extractQualityLabel(url) {
  const s = String(url || "").toLowerCase();
  const mapHeight = (raw) => {
    const v = String(raw || "").toLowerCase().replace(/[^a-z0-9]/g, "");
    if (v === "2160" || v === "2160p" || v === "4k" || v === "uhd") return "2160p 4K";
    if (v === "1440" || v === "1440p" || v === "2k" || v === "qhd") return "1440p";
    if (v === "1080" || v === "1080p" || v === "fhd") return "1080p HD";
    if (v === "720" || v === "720p" || v === "hd") return "720p HD";
    if (v === "480" || v === "480p" || v === "sd") return "480p";
    if (v === "360" || v === "360p") return "360p";
    return "";
  };
  try {
    const u = new URL(String(url || ""));
    for (const k of ["quality", "res", "resolution", "height", "q"]) {
      const hit = mapHeight(u.searchParams.get(k));
      if (hit) return hit;
    }
  } catch (_) {}
  if (/(?:^|[/_.-])(2160p|4k)(?:[/_.-]|$|\?)/i.test(s)) return "2160p 4K";
  if (/(?:^|[/_.-])(1440p|2k)(?:[/_.-]|$|\?)/i.test(s)) return "1440p";
  if (/(?:^|[/_.-])1080p(?:[/_.-]|$|\?)/i.test(s)) return "1080p HD";
  if (/(?:^|[/_.-])720p(?:[/_.-]|$|\?)/i.test(s)) return "720p HD";
  if (/(?:^|[/_.-])480p(?:[/_.-]|$|\?)/i.test(s)) return "480p";
  if (/(?:^|[/_.-])360p(?:[/_.-]|$|\?)/i.test(s)) return "360p";
  return "";
}

function mediaDedupKey(url, frameId = 0) {
  try {
    const u = new URL(String(url || ""));
    // Keep frameId + origin + path + quality-bearing query params so
    // `index.m3u8?quality=720` and `index.m3u8?quality=1080` stay distinct
    // while ignoring volatile auth/cache-buster params.
    const qualParams = [];
    for (const k of ["quality", "res", "resolution", "itag", "fmt", "height"]) {
      const v = u.searchParams.get(k);
      if (v) qualParams.push(`${k}=${v.toLowerCase()}`);
    }
    const qSuffix = qualParams.length > 0 ? `?${qualParams.join("&")}` : "";
    return `${Number(frameId) || 0}|${u.origin}${u.pathname}${qSuffix}`.toLowerCase();
  } catch (_) {
    return `${Number(frameId) || 0}|${String(url || "").toLowerCase()}`;
  }
}

function normalizeMediaRecord({
  url,
  info,
  title = "",
  referer = "",
  pageUrl = "",
  ua = "",
  frameId = 0,
}) {
  const cleanTitle = String(title || "").trim();
  const isManifest = info.ext === "m3u8" || info.ext === "mpd";
  const normalizedSize =
    !isManifest && typeof info.size === "number" && info.size > 0
      ? info.size
      : null;
  return {
    url,
    ext: info.ext,
    kindLabel: info.kindLabel || "Media",
    qualityLabel: info.qualityLabel || extractQualityLabel(url),
    size: normalizedSize,
    title: cleanTitle,
    referer: String(referer || ""),
    pageUrl: String(pageUrl || ""),
    ua: String(ua || navigator.userAgent || ""),
    frameId: Number(frameId) || 0,
    ts: Date.now(),
  };
}

// --- Passive Media Stream Detector (webRequest) ---
// INVARIANT (#05): Distinguish HLS/DASH segment chunks (.ts/.m4s/byte-range)
// from genuine standalone .ts files, never report manifest size (e.g. 2 KB)
// as final video size, and always populate normalized `kindLabel` & `size`.
function classifyMediaResponse(url, headers) {
  const lower = String(url || "").toLowerCase();
  if (!lower || isExcludedUrl(url)) return null;
  if (
    lower.includes("doubleclick.net") ||
    lower.includes("googlesyndication.com") ||
    lower.includes("google-analytics.com") ||
    lower.includes("rtmark.net")
  ) {
    return null;
  }

  // Filter DASH/Facebook byte-range chunks & init/media fragment files
  if (/[?&](bytestart|byteend|range)=/i.test(lower)) return null;
  if (/\.(m4s|cmfv|cmfa)(\?|$)/i.test(lower)) return null;

  let ct = "";
  let cd = "";
  let contentRange = "";
  let len = 0;
  for (const h of headers || []) {
    const n = (h.name || "").toLowerCase();
    if (n === "content-type") ct = (h.value || "").toLowerCase();
    if (n === "content-disposition") cd = (h.value || "").toLowerCase();
    if (n === "content-range") contentRange = (h.value || "").toLowerCase();
    if (n === "content-length") len = parseInt(h.value || "0", 10) || 0;
  }

  // Filter partial MP4/video byte-range chunks (e.g. `bytes 0-899999/22000000`)
  if (contentRange) {
    const crMatch = /bytes\s+(\d+)-(\d+)\/(\d+|\*)/i.exec(contentRange);
    if (crMatch) {
      const start = parseInt(crMatch[1], 10);
      const end = parseInt(crMatch[2], 10);
      const total = crMatch[3] === "*" ? 0 : parseInt(crMatch[3], 10);
      if (start > 0 || (total > 0 && end + 1 < total)) {
        return null;
      }
    }
  }

  const isTorrent = ct.includes("bittorrent") || /\.torrent(\?|$)/i.test(lower);
  const isHls = ct.includes("mpegurl") || /\.m3u8(\?|$)/i.test(lower);
  const isDash = ct.includes("dash+xml") || /\.mpd(\?|$)/i.test(lower);
  const isTsUrl = /\.(ts|m2ts)(\?|$)/i.test(lower) || ct.includes("mp2t");

  if (isTsUrl && !isHls && !isDash && !isTorrent) {
    // Hide clear HLS segment naming patterns while preserving genuine standalone
    // `.ts` recordings (e.g. `short.ts`, `game-1.ts`, `broadcast_movie.ts`).
    const looksLikeHlsSegment =
      /(?:^|[/_-])(seg|segment|chunk|frag|part|hls)[_-]?\d+\.ts(\?|$)/i.test(lower) ||
      /\/\d{4,}\.ts(\?|$)/i.test(lower) ||
      /\/\d{6,}-\d+\.ts(\?|$)/i.test(lower) ||
      (lower.includes("/hls/") && /\.ts(\?|$)/i.test(lower)) ||
      (lower.includes("/live/") && /\d+\.ts(\?|$)/i.test(lower));
    if (looksLikeHlsSegment) {
      return null; // Hide individual HLS .ts segments from media menu
    }
    return {
      ext: "ts",
      kindLabel: "Video (TS)",
      qualityLabel: extractQualityLabel(url),
      size: len > 0 ? len : null,
    };
  }

  const isVideoMime = ct.startsWith("video/") || ct.startsWith("audio/");
  const isMediaExt =
    /\.(mp4|webm|m4a|mp3|mkv)(\?|$)/i.test(lower) ||
    lower.includes("videoplayback");
  const isAttachment = cd.includes("attachment") && len >= 1024 * 1024;

  if (!isTorrent && !isHls && !isDash && !isVideoMime && !isMediaExt && !isAttachment) {
    return null;
  }
  if (!isTorrent && !isHls && !isDash && !isAttachment && len > 0 && len < 65536) {
    return null; // ignore tiny ad/beacon probes
  }

  let ext = "mp4";
  if (isTorrent) ext = "torrent";
  else if (isHls) ext = "m3u8";
  else if (isDash) ext = "mpd";
  else if (isAttachment) ext = "file";
  else if (ct.includes("webm") || lower.includes(".webm")) ext = "webm";
  else if (ct.includes("audio/mp4") || lower.includes(".m4a")) ext = "m4a";
  else if (ct.includes("audio/mpeg") || lower.includes(".mp3")) ext = "mp3";
  else if (lower.includes(".mkv")) ext = "mkv";

  const kindLabel = isTorrent
    ? "Torrent"
    : isHls
      ? "HLS (.m3u8)"
      : isDash
        ? "DASH (.mpd)"
        : isAttachment
          ? "File"
          : ct.startsWith("audio/")
            ? `Audio (${ext.toUpperCase()})`
            : `Video (${ext.toUpperCase()})`;

  // Never report tiny playlist manifest size (e.g. 2 KB) as final video size.
  const size = isHls || isDash ? null : len > 0 ? len : null;

  return { ext, kindLabel, qualityLabel: extractQualityLabel(url), size };
}

if (chrome.webRequest) {
  chrome.webRequest.onBeforeSendHeaders.addListener(
    (details) => {
      if (details.tabId < 0) return;
      let referer = "";
      let origin = "";
      let ua = navigator.userAgent;
      for (const h of details.requestHeaders || []) {
        const n = (h.name || "").toLowerCase();
        if (n === "referer") referer = h.value || "";
        if (n === "origin") origin = h.value || "";
        if (n === "user-agent") ua = h.value || ua;
      }
      const frameUrl = details.documentUrl || details.initiator || "";
      if (frameUrl) {
        frameUrlsByKey.set(`${details.tabId}:${details.frameId || 0}`, frameUrl);
        if (frameUrlsByKey.size > 400) {
          frameUrlsByKey.delete(frameUrlsByKey.keys().next().value);
        }
      }
      reqHeadersByReqId.set(details.requestId, {
        referer: referer || frameUrl,
        origin,
        frameId: details.frameId || 0,
        frameUrl,
        ua,
      });
      if (reqHeadersByReqId.size > 400) {
        const oldest = reqHeadersByReqId.keys().next().value;
        reqHeadersByReqId.delete(oldest);
      }
    },
    { urls: ["http://*/*", "https://*/*"], types: ["xmlhttprequest", "media", "other"] },
    ["requestHeaders"]
  );

  chrome.webRequest.onHeadersReceived.addListener(
    (details) => {
      if (details.tabId < 0 || details.statusCode < 200 || details.statusCode >= 400) {
        return;
      }
      const info = classifyMediaResponse(details.url, details.responseHeaders);
      if (!info) {
        // RECONCILIATION (#12): Remember rejected partial-range or tiny probes so
        // URL-only `page_hook.js` reports cannot re-introduce them into the menu.
        const hasPartialRange = (details.responseHeaders || []).some((h) => {
          if ((h.name || "").toLowerCase() !== "content-range") return false;
          const m = /bytes\s+(\d+)-(\d+)\/(\d+|\*)/i.exec(h.value || "");
          if (!m) return false;
          const start = parseInt(m[1], 10);
          const end = parseInt(m[2], 10);
          const total = m[3] === "*" ? 0 : parseInt(m[3], 10);
          return start > 0 || (total > 0 && end + 1 < total);
        });
        if (hasPartialRange) {
          markRejectedMedia(details.tabId, details.url, details.frameId || 0);
        }
        return;
      }

      const reqMeta = reqHeadersByReqId.get(details.requestId) || {};
      reqHeadersByReqId.delete(details.requestId);

      // Suppress background preloaded Instagram Reels stream chunks so badge &
      // popup only surface the single currently visible reel via ActiveMediaDetector.
      const refLower = String(reqMeta.referer || "").toLowerCase();
      const urlLower = String(details.url || "").toLowerCase();
      if (
        isStoreRestrictedUrl(details.url) ||
        isStoreRestrictedUrl(reqMeta.referer) ||
        refLower.includes("instagram.com") ||
        urlLower.includes("cdninstagram.com") ||
        (refLower.includes("tiktok.com") && info.ext !== "torrent")
      ) {
        return;
      }

      let map = tabMedia.get(details.tabId);
      if (!map) {
        map = new Map();
        tabMedia.set(details.tabId, map);
      }
      const fId = reqMeta.frameId || details.frameId || 0;
      const key = mediaDedupKey(details.url, fId);
      const existing = map.get(key);
      map.set(
        key,
        normalizeMediaRecord({
          url: details.url,
          info,
          title: existing?.title || "",
          pageUrl: existing?.pageUrl || (reqMeta.referer && !reqMeta.referer.endsWith('/') ? reqMeta.referer : ''),
          referer: reqMeta.referer || "",
          ua: reqMeta.ua || navigator.userAgent,
          frameId: fId,
        })
      );
      if (map.size > 25) {
        const oldest = map.keys().next().value;
        map.delete(oldest);
      }
      updateTabBadge(details.tabId);
    },
    { urls: ["http://*/*", "https://*/*"], types: ["xmlhttprequest", "media", "other"] },
    ["responseHeaders"]
  );
}

chrome.tabs.onRemoved.addListener((tabId) => {
  tabMedia.delete(tabId);
  rejectedMediaByTab.delete(tabId);
});

chrome.tabs.onUpdated.addListener((tabId, changeInfo) => {
  if (changeInfo.url) {
    tabMedia.delete(tabId);
    rejectedMediaByTab.delete(tabId);
    updateTabBadge(tabId);
  }
});

const PENDING_CAPTURES_KEY = "pakdmPendingCaptures";
const PENDING_WATCHDOG_ALARM = "pakdm-pending-watchdog";
const RECONNECT_WATCHDOG_ALARM = "pakdm-reconnect-watchdog";
const PENDING_TTL_MS = 90000;
let lastConnectedAt = 0;

function redactUrlForLog(rawUrl) {
  try {
    const u = new URL(String(rawUrl || ""));
    return `${u.origin}${u.pathname}`;
  } catch (_) {
    return "[redacted-url]";
  }
}

async function performStartupHandshake() {
  const resp = await sendNativeRpc("status", {}, 3500);
  if (resp?.ok && resp.status === "APP_RUNNING") {
    lastConnectedAt = Date.now();
    await syncDesktopConfig();
    return { connected: true, protocolVersion: resp.protocolVersion || PROTOCOL_VERSION };
  }
  return { connected: false, status: resp?.status || "APP_NOT_RUNNING" };
}

/**
 * Only real numeric PakDM task IDs authorize cancelling a browser download.
 * Legacy synthetic `capture_*` IDs from older desktop builds are strictly rejected.
 */
function isValidCommittedTaskId(taskId) {
  return typeof taskId === "string" && /^\d+$/.test(taskId.trim());
}

async function loadPendingCaptures() {
  try {
    const res = await chrome.storage.local.get({ [PENDING_CAPTURES_KEY]: {} });
    const map = res?.[PENDING_CAPTURES_KEY];
    return map && typeof map === "object" ? map : {};
  } catch (_) {
    return {};
  }
}

/**
 * Persists ONLY minimal non-sensitive metadata (`downloadId`, `createdAt`) in
 * `chrome.storage.local` so pending captures survive both MV3 service worker
 * termination AND full browser restart — never persisting URLs or cookies.
 */
let pendingWrites = Promise.resolve();
function updatePending(change) {
  const result = pendingWrites.then(async () => {
    const data = await chrome.storage.local.get({ [PENDING_CAPTURES_KEY]: {} });
    const map = { ...(data[PENDING_CAPTURES_KEY] || {}) };
    change(map);
    await chrome.storage.local.set({ [PENDING_CAPTURES_KEY]: map });
  });
  pendingWrites = result.catch(() => {});
  return result;
}

async function savePendingCapture(captureId, downloadId, intent, previous) {
  await updatePending(map => {
    if (previous) delete map[previous];
    map[captureId] = { downloadId, createdAt: Date.now(), ...intent };
  });
  if (chrome.alarms) {
    try {
      chrome.alarms.create(PENDING_WATCHDOG_ALARM, { periodInMinutes: 0.5 });
    } catch (_) {}
  }
}

async function removePendingCapture(captureId) {
  await updatePending(map => { delete map[captureId]; });
}

async function safeGetDownloadItem(downloadId) {
  if (!chrome.downloads?.search) return undefined;
  try {
    const found = await chrome.downloads.search({ id: downloadId });
    return Array.isArray(found) ? (found[0] ?? null) : undefined;
  } catch (_) {
    return undefined;
  }
}

async function safePauseBrowserDownload(downloadId) {
  if (!chrome.downloads?.pause) return false;
  try {
    await chrome.downloads.pause(downloadId);
    return true;
  } catch (_) {
    return false;
  }
}

async function safeResumeBrowserDownload(downloadId) {
  if (!chrome.downloads?.resume) return;
  try {
    const cur = await safeGetDownloadItem(downloadId);
    if (cur && cur.state === "in_progress" && cur.paused) {
      await chrome.downloads.resume(downloadId);
    }
    return !!cur;
  } catch (_) { return false; }
}

async function safeCancelBrowserDownload(downloadId) {
  // SAFETY (#04): Preserve completed AND still-active browser downloads.
  // Only erase history and return true when cancellation actually succeeded
  // and final browser state is confirmed `interrupted` (or gone).
  try {
    const before = await safeGetDownloadItem(downloadId);
    if (!before || before.state !== "in_progress") {
      return false; // Already finished in browser — do not erase user's completed file.
    }
    let cancelThrew = false;
    try {
      await chrome.downloads.cancel(downloadId);
    } catch (_) {
      cancelThrew = true;
    }
    const after = await safeGetDownloadItem(downloadId);
    if (after && after.state === "complete") {
      return false; // Finished racing with cancel — preserve history & file.
    }
    if (cancelThrew || after?.state !== "interrupted" ||
        (after.error && after.error !== "USER_CANCELED")) {
      return false; // Browser refused cancel or download is still active — keep recovery record!
    }
    try { await chrome.downloads.erase({ id: downloadId }); } catch (_) {}
    return true;
  } catch (_) { return false; }
}

async function reconcilePendingCaptures() {
  const map = await loadPendingCaptures();
  const entries = Object.entries(map);
  if (entries.length === 0) return;
  const now = Date.now();

  for (const [captureId, meta] of entries) {
    const dlId = meta?.downloadId;
    const age = now - (Number(meta?.createdAt) || 0);
    if (typeof dlId !== "number") {
      await removePendingCapture(captureId);
      continue;
    }

    if (meta.state === 'OWNED' || meta.state === 'RESERVED') {
      await checkOwned(captureId, meta, age);
      continue;
    }
    const cur = await safeGetDownloadItem(dlId);
    if (cur === undefined) continue; // Failed search is not a missing download.
    if (!cur || cur.state === "complete" || cur.state === "interrupted") {
      await sendNativeRpc(
        "cancelCapture",
        { captureId, requestKey: meta.requestId, reason: "BROWSER_COMPLETED" },
        3000
      );
      await removePendingCapture(captureId);
      continue;
    }

    if (meta.state === 'HANDING_OFF' && age < RPC_TIMEOUT_MS + 1000) continue;
    const statusResp = await sendNativeRpc(age >= PENDING_TTL_MS ? "cancelCapture" : "getCaptureStatus",
      { captureId, requestKey: meta.requestId, reason: 'EXTENSION_TIMEOUT' }, 3000);
    if (statusResp?.status === 'COMMITTING') continue;
    if (!statusResp?.ok && statusResp?.status !== 'APP_NOT_RUNNING' && age < PENDING_TTL_MS) continue;
    if (
      statusResp?.ok === true &&
      statusResp.status === "COMMITTED" &&
      isValidCommittedTaskId(statusResp.taskId)
    ) {
      if (await safeCancelBrowserDownload(dlId)) await removePendingCapture(captureId);
      continue;
    }

    if (
      statusResp?.ok === true &&
      statusResp.status === "PENDING_CAPTURE" &&
      age < PENDING_TTL_MS
    ) {
      continue; // Still awaiting user decision in open Capture Popup.
    }

    // Dismissed, desktop crashed/closed, browser restarted, or TTL expired:
    // recover by resuming the paused browser download cleanly!
    if (await safeResumeBrowserDownload(dlId)) await removePendingCapture(captureId);
  }
}

async function awaitPendingCapture(captureId, downloadId, deadline) {
  while (Date.now() < deadline) {
    await new Promise((r) => setTimeout(r, 600));
    const map = await loadPendingCaptures();
    if (!(captureId in map)) return; // Already resolved by watchdog/reconciler.

    const cur = await safeGetDownloadItem(downloadId);
    if (cur === undefined) continue; // Failed search is not a missing download.
    if (!cur || cur.state === "complete" || cur.state === "interrupted") {
      await sendNativeRpc(
        "cancelCapture",
        { captureId, requestKey: map[captureId]?.requestId, reason: "BROWSER_COMPLETED" },
        3000
      );
      await removePendingCapture(captureId);
      return;
    }

    const st = await sendNativeRpc("getCaptureStatus", { captureId, requestKey:map[captureId].requestId }, 3000);
    if (!st?.ok && st?.status !== 'APP_NOT_RUNNING') continue;
    if (
      st?.ok === true &&
      st.status === "COMMITTED" &&
      isValidCommittedTaskId(st.taskId)
    ) {
      if (await safeCancelBrowserDownload(downloadId)) await removePendingCapture(captureId);
      return;
    }
    if (st?.ok === true && ['PENDING_CAPTURE','COMMITTING'].includes(st.status)) {
      continue;
    }

    // DISMISSED, ERROR, UNKNOWN_CAPTURE, or desktop died: resume browser download!
    if (await safeResumeBrowserDownload(downloadId)) await removePendingCapture(captureId);
    return;
  }

  // Reconcile against desktop before resolving a race with a late click.
  await reconcilePendingCaptures();
}

if (chrome.alarms?.onAlarm) {
  chrome.alarms.onAlarm.addListener((alarm) => {
    if (alarm?.name === PENDING_WATCHDOG_ALARM) {
      reconcilePendingCaptures().catch(() => {});
    } else if (alarm?.name === RECONNECT_WATCHDOG_ALARM) {
      performStartupHandshake().catch(() => {});
      reconcilePendingCaptures().catch(() => {});
    }
  });
}

// Reconcile pending captures on worker wake; schedule reconnect alarm without
// spawning native host unconditionally on unrelated passive service-worker wakes.
reconcilePendingCaptures().catch(() => {});
if (chrome.alarms?.create) {
  try {
    chrome.alarms.create(RECONNECT_WATCHDOG_ALARM, { periodInMinutes: 1.5 });
  } catch (_) {}
}

// --- Instant Browser Download Auto-Capture (ON by default) ---
chrome.storage.local.get({ autoCaptureEnabled: true }, (res) => {
  autoCaptureEnabled = Boolean(res.autoCaptureEnabled);
});

chrome.storage.onChanged.addListener((changes) => {
  if (changes.autoCaptureEnabled) {
    autoCaptureEnabled = Boolean(changes.autoCaptureEnabled.newValue);
  }
});

const activeCaptureIds = new Set();
const observedDownloads = new Map();
const bypassUntil = new Map();
const hasFilenameGate = Boolean(chrome.downloads?.onDeterminingFilename);
const deadlineForFilename = 4000;

// A filename hint alone cannot distinguish a direct GET from a form submission.
function canReserve(item, url) {
  const observed = observedDownloads.get(url);
  const parsed = new URL(url);
  return observed?.get && Date.now() - observed.at < 30000 &&
    (bypassUntil.get(url) || 0) < Date.now() && !item.incognito &&
    (!item.finalUrl || item.finalUrl === item.url) &&
    !parsed.search && !parsed.hash && !parsed.username && !parsed.password &&
    !/\/(?:once|token|private|signed|redeem|one[-_]?time)\//i.test(parsed.pathname) &&
    !item.byExtensionId && !item.paused && item.state === 'in_progress' &&
    (!item.danger || item.danger === 'safe') && !observed.attachmentOnly;
}

async function claimOwned(key, meta) {
  const result = await sendNativeRpc('claimCapture', {}, 3500, key);
  if (['TASK_ACCEPTED','COMMITTED','EXPIRED','DISMISSED'].includes(result?.status)) {
    await removePendingCapture(key);
  } else if (result?.status === 'PENDING_CAPTURE' && result.captureId) {
    await savePendingCapture(key, meta.downloadId, {...meta, popupId:result.captureId});
  }
}

async function checkOwned(key, meta, age) {
  if (activeCaptureIds.has(meta.downloadId)) return;
  if (age >= PENDING_TTL_MS) {
    await sendNativeRpc('cancelCapture', {captureId:meta.popupId || key, requestKey:key}, 1500);
    await removePendingCapture(key);
    return;
  }
  if (meta.state === 'RESERVED') {
    const file = await safeGetDownloadItem(meta.downloadId);
    if (file === undefined) return;
    // An interrupted transfer alone is not evidence of our own cancellation.
    if (file?.state !== 'interrupted' || file.error !== 'USER_CANCELED' ||
        !meta.cancelling) {
      await sendNativeRpc('cancelCapture', {captureId:key}, 1500);
      await removePendingCapture(key);
      return;
    }
    meta.state = 'OWNED';
    await savePendingCapture(key, meta.downloadId, meta);
  }
  const res = await sendNativeRpc('getCaptureStatus',
    {captureId:meta.popupId || key, requestKey:key}, 2000);
  if (!res?.ok) return;
  if (res.status === 'UNKNOWN_CAPTURE' || res.status === 'ERROR') {
    await claimOwned(key, meta);
  } else if (['COMMITTED','EXPIRED','DISMISSED'].includes(res.status)) {
    await removePendingCapture(key);
  }
}

async function reserveBrowserFile(item, url, ext, deadline) {
  if (!canReserve(item, url) || activeCaptureIds.has(item.id)) return;
  activeCaptureIds.add(item.id);
  const key = generateRequestId();
  const meta = {requestId:key, downloadId:item.id, createdAt:Date.now(), state:'RESERVED'};
  try {
    const ready = await sendNativeRpc('prepareCapture', {
      url, method:'GET', kind:ext === 'torrent' ? 'torrent' : 'download',
      fileSize:item.fileSize > 0 ? item.fileSize : null
    }, 1700, key);
    if (!ready?.ok || ready.status !== 'RESERVED' || ready.captureId !== key) return;
    const before = await safeGetDownloadItem(item.id);
    if (!before || !canReserve(before,url)) return;
    meta.cancelling = true;
    await savePendingCapture(key,item.id,meta);
    if (Date.now() > deadline - 1000) {
      await removePendingCapture(key);
      return;
    }
    try { await chrome.downloads.cancel(item.id); } catch (_) {
      await removePendingCapture(key);
      return;
    }
    const after = await safeGetDownloadItem(item.id);
    if (after === undefined) return; // watchdog will reconcile without guessing
    if (after?.state !== 'interrupted' || after.error !== 'USER_CANCELED') {
      await removePendingCapture(key);
      return;
    }
    meta.state = 'OWNED';
    await savePendingCapture(key, item.id, meta);
    // Only the confirmed owner can create a dialog. Do not hold suggest()
    // hostage while the user makes a decision. Preserve browser history.
    claimOwned(key,meta).catch(() => {});
  } finally {
    activeCaptureIds.delete(item.id);
  }
}
const cdFilenameCache = new Map();
const CD_CACHE_TTL_MS = 60 * 1000;

function isPausedSite(url) {
  if (!url || pausedSites.size === 0) return false;
  try {
    const host = new URL(url).hostname.toLowerCase();
    for (const s of pausedSites) {
      if (host === s || host.endsWith(`.${s}`)) return true;
    }
  } catch (_) {}
  return false;
}

function getFreshCachedCdName(url) {
  const rec = cdFilenameCache.get(url);
  if (!rec) return "";
  if (Date.now() - rec.at > CD_CACHE_TTL_MS) {
    cdFilenameCache.delete(url);
    return "";
  }
  return rec.name || "";
}

function parseCdHeader(value) {
  if (!value) return "";
  const star = /filename\*\s*=\s*(?:UTF-8'')?([^;\r\n]+)/i.exec(value);
  if (star) {
    try {
      return decodeURIComponent(star[1].trim().replace(/^["']|["']$/g, ""));
    } catch (_) {}
  }
  const plain = /filename\s*=\s*(?:"([^"]+)"|'([^']+)'|([^;\r\n]+))/i.exec(value);
  if (plain) {
    const raw = (plain[1] || plain[2] || plain[3] || "").trim();
    try {
      return decodeURIComponent(raw);
    } catch (_) {
      return raw;
    }
  }
  return "";
}

if (chrome.webRequest?.onHeadersReceived) {
  chrome.webRequest.onHeadersReceived.addListener(
    (details) => {
      if (!details?.url || !Array.isArray(details.responseHeaders)) return;
      const normal = details.method === 'GET' && details.statusCode === 200;
      observedDownloads.set(details.url, {
        at:Date.now(), get:normal,
        attachmentOnly: details.responseHeaders.some(h =>
          /^www-authenticate$/i.test(h.name || '') ||
          (/^cache-control$/i.test(h.name || '') && /no-store/i.test(h.value || '')))
      });
      if (observedDownloads.size > 256) observedDownloads.delete(observedDownloads.keys().next().value);
      for (const h of details.responseHeaders) {
        if ((h.name || "").toLowerCase() === "content-disposition") {
          const parsed = parseCdHeader(h.value || "");
          if (parsed) {
            cdFilenameCache.set(details.url, { name: parsed, at: Date.now() });
            if (cdFilenameCache.size > 200) {
              const oldest = cdFilenameCache.keys().next().value;
              cdFilenameCache.delete(oldest);
            }
          }
          break;
        }
      }
    },
    { urls: ["http://*/*", "https://*/*"] },
    ["responseHeaders"]
  );
}

// Chromium has one short filename gate. Caller must return true and
// release exactly once, even on RPC errors or service worker delays.
if (hasFilenameGate) {
  chrome.downloads.onDeterminingFilename.addListener((item, suggest) => {
    let done = false;
    const release = () => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      try { suggest(); } catch (_) {}
    };
    const timer = setTimeout(release, deadlineForFilename);
    handleCreated(item, Date.now() + deadlineForFilename).then(release,release);
    return true;
  });
}

function isExtensionCaptured(ext) {
  if (!ext || captureExts.size === 0) return false;
  const low = ext.toLowerCase();
  if (captureExts.has(low)) return true;
  for (const rule of captureExts) {
    if (rule.includes("*") || rule.includes("?")) {
      const re = new RegExp(
        "^" +
          rule
            .replace(/[.+^${}()|[\]\\]/g, "\\$&")
            .replace(/\*/g, ".*")
            .replace(/\?/g, ".") +
          "$",
        "i"
      );
      if (re.test(low)) return true;
    }
  }
  return false;
}

// Firefox MV2 has no filename gate. Never run both listeners on Chromium.
if (chrome.downloads?.onCreated && !hasFilenameGate) {
  chrome.downloads.onCreated.addListener(item => handleCreated(item, null));
}
async function handleCreated(item, deadline) {
    if (!autoCaptureEnabled) return;
    if (item.state === "complete") return; // Never duplicate an already-finished download.
    if (item.byExtensionId && item.byExtensionId !== chrome.runtime?.id) {
      return; // SAFETY (Safeguard B): Another download manager extension owns this transfer.
    }
    if (activeCaptureIds.has(item.id)) return;
    const origUrl = item?.url || "";
    const targetUrl = item?.finalUrl || origUrl;
    if (!targetUrl.startsWith("http://") && !targetUrl.startsWith("https://")) {
      return; // Never intercept blob:, data:, or file: downloads
    }
    // Check BOTH original URL (before CDN redirect) and final URL against exclusions/paused sites.
    if (
      isExcludedUrl(targetUrl) ||
      isPausedSite(targetUrl) ||
      (origUrl && (isExcludedUrl(origUrl) || isPausedSite(origUrl)))
    ) {
      return;
    }

    // INVARIANT (#04): Strict settings precedence — empty `captureExts` means
    // automatic file-type capture is OFF. Neither file size (>=5 MiB) nor a cached
    // Content-Disposition filename may override disabled types or empty config.
    if (captureExts.size === 0) return;

    const cachedCd = getFreshCachedCdName(targetUrl);
    const rawItemName = item.filename ? item.filename.split(/[/\\]/).pop() || "" : "";
    const cleanName = rawItemName || cachedCd;
    const ext = extractExtension(targetUrl, cleanName);
    if (ext === "torrent" && !captureTorrents) return;
    if (!isExtensionCaptured(ext)) {
      return;
    }
    const knownSize = typeof item.fileSize === "number" && item.fileSize > 0;
    if (knownSize && minSizeKb > 0 && item.fileSize < minSizeKb * 1024) {
      return;
    }
    if (!knownSize && !captureUnknownSize) {
      return;
    }

    if ((bypassUntil.get(targetUrl) || 0) > Date.now()) return;
    if (deadline) {
      if (!desktopCapabilities.filenameReservation) {
        await syncDesktopConfig();
        if (!desktopCapabilities.filenameReservation || Date.now() >= deadline ||
            !autoCaptureEnabled || !isExtensionCaptured(ext) || isExcludedUrl(targetUrl) ||
            isPausedSite(targetUrl) || (!knownSize && !captureUnknownSize) ||
            (knownSize && item.fileSize < minSizeKb * 1024) ||
            (ext === 'torrent' && !captureTorrents)) return;
      }
      return reserveBrowserFile(item,targetUrl,ext,deadline);
    }
    // Pause IMMEDIATELY before any async cookie/RPC await to minimize native Save As race.
    if (item.paused) return;
    activeCaptureIds.add(item.id);
    const requestId = generateRequestId();
    const intent = {requestId, createdAt: Date.now(), state: 'HANDING_OFF'};
    // Start pausing now. Offer ownership only after saving the recovery record.
    const pausing = safePauseBrowserDownload(item.id);
    try {
      try {
        await savePendingCapture(requestId, item.id, intent);
      } catch (_) {
        if (await pausing) await safeResumeBrowserDownload(item.id);
        return;
      }
      const pausedByUs = await pausing;
      if (!pausedByUs) {
        await removePendingCapture(requestId);
        return;
      }
      const cookies = await getScopedCookieHeader(targetUrl);
      const current = await safeGetDownloadItem(item.id);
      if (!current || current.state !== 'in_progress' || !current.paused) {
        if (current === undefined) {
          // No RPC was sent. Return the browser's transfer on failed search.
          try { await chrome.downloads.resume(item.id); } catch (_) { return; }
        }
        await removePendingCapture(requestId);
        return;
      }
      const resp = await sendNativeRpc("enqueueDownload", {
        url: targetUrl,
        kind: ext === "torrent" ? "torrent" : "download",
        filename: cleanName || null,
        fileSize: typeof item.fileSize === "number" && item.fileSize > 0 ? item.fileSize : null,
        referer: item.referrer || "",
        userAgent: navigator.userAgent || "",
        cookies,
        source: "auto_capture", expiresAt: intent.createdAt + PENDING_TTL_MS
      }, RPC_TIMEOUT_MS, requestId);

      // 1. Silent auto-capture mode: durably persisted with real numeric taskId.
      if (
        resp &&
        resp.ok === true &&
        ['TASK_ACCEPTED','DUPLICATE_REQUEST'].includes(resp.status) &&
        isValidCommittedTaskId(resp.taskId)
      ) {
        if (await safeCancelBrowserDownload(item.id)) await removePendingCapture(requestId);
        return;
      }

      // 2. Capture Popup mode: wait for explicit user decision & durable commit.
      if (
        resp &&
        resp.ok === true &&
        resp.status === "PENDING_CAPTURE" &&
        typeof resp.captureId === "string" &&
        resp.captureId.length > 0
      ) {
        await savePendingCapture(resp.captureId, item.id,
          {...intent, state:'PENDING_CAPTURE'}, requestId);
        await awaitPendingCapture(resp.captureId, item.id, intent.createdAt + PENDING_TTL_MS);
        return;
      }

      // 3. Any error, timeout, desktop closed, or legacy synthetic `capture_*` ID:
      // keep/resume the original browser download so zero downloads are ever lost!
      if (pausedByUs) {
        if (await safeResumeBrowserDownload(item.id)) await removePendingCapture(requestId);
      }
    } finally {
      activeCaptureIds.delete(item.id);
    }
}

// --- Context Menus ---
chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.removeAll(() => {
    chrome.contextMenus.create({
      id: "pak-download-link",
      title: "Download with PakDM",
      contexts: ["link", "video", "audio"]
    });
    chrome.contextMenus.create({
      id: "pak-send-page",
      title: "Download page media with PakDM",
      contexts: ["page"]
    });
  });
  performStartupHandshake().catch(() => {});
  reconcilePendingCaptures().catch(() => {});
});

chrome.runtime.onStartup.addListener(() => {
  performStartupHandshake().catch(() => {});
  reconcilePendingCaptures().catch(() => {});
});

chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  const url = info.linkUrl || info.srcUrl || info.pageUrl || "";
  if (!isSupportedScheme(url)) return;
  if (isStoreRestrictedUrl(url) || isStoreRestrictedUrl(tab?.url)) return;
  const isTorrent =
    url.toLowerCase().startsWith("magnet:") ||
    extractExtension(url, "") === "torrent";
  const isPage = info.menuItemId === "pak-send-page" && !info.linkUrl && !info.srcUrl;
  const cookies = url.startsWith("http") ? await getScopedCookieHeader(url) : null;
  await sendNativeRpc("enqueueDownload", {
    url,
    kind: isTorrent ? "torrent" : isPage ? "media" : "download",
    filename: null,
    referer: tab?.url || "",
    userAgent: navigator.userAgent || "",
    cookies,
    source: "context_menu"
  });
});

// --- Message Bus (Popup, Floating Player Button, Site Adapters) ---
chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (!msg || typeof msg !== "object") {
    sendResponse({ ok: false, errorCode: "INVALID_REQUEST" });
    return false;
  }

  if (msg.action === 'bypassNext' && sender.tab && typeof msg.url === 'string') {
    bypassUntil.set(msg.url, Date.now()+5000);
    if (bypassUntil.size > 32) bypassUntil.delete(bypassUntil.keys().next().value);
    sendResponse({ok:true});
    return false;
  }
  if (msg.action === "getStatus") {
    sendNativeRpc("status", {}).then((resp) => {
      if (resp?.ok && resp.status === "APP_RUNNING") {
        syncDesktopConfig().catch(() => {});
      }
      sendResponse({
        ...resp,
        autoCaptureEnabled,
        extensionId: chrome.runtime.id || ""
      });
    });
    return true;
  }

  if (msg.action === "startApp") {
    sendNativeRpc("startApp", {}, 8000).then((resp) => sendResponse(resp));
    return true;
  }

  if (msg.action === "openMain") {
    sendNativeRpc("openMain", {}).then((resp) => sendResponse(resp));
    return true;
  }

  if (msg.action === "setAutoCapture") {
    autoCaptureEnabled = Boolean(msg.enabled);
    chrome.storage.local.set({ autoCaptureEnabled }, () => {
      sendResponse({ ok: true, autoCaptureEnabled });
    });
    return true;
  }

  if (msg.action === "clearTabMedia") {
    const tid = typeof msg.tabId === "number" ? msg.tabId : sender.tab?.id;
    if (typeof tid === "number" && tid >= 0) {
      if (msg.frameOnly && sender.tab?.id === tid) {
        const frame = sender.frameId || 0;
        const map = tabMedia.get(tid);
        for (const [key,it] of map || []) if (it.frameId === frame) map.delete(key);
      } else {
        tabMedia.delete(tid);
        rejectedMediaByTab.delete(tid);
      }
      updateTabBadge(tid);
    }
    sendResponse({ ok: true });
    return false;
  }

  if (msg.action === "getSniffedMedia") {
    const tid = typeof msg.tabId === "number" ? msg.tabId : sender.tab?.id;
    const items = getFilteredTabMedia(tid, {
      pageUrl: msg.pageUrl || sender.tab?.url || "",
      frameId: sender.tab ? sender.frameId : undefined,
    });
    sendResponse({ ok: true, items });
    return false;
  }

  if (msg.action === "reportSniffedMedia") {
    const tid = sender.tab?.id;
    const u = String(msg.url || "").trim();
    const fId = sender.frameId || 0;
    if (
      typeof tid === "number" &&
      tid >= 0 &&
      u &&
      !isStoreRestrictedUrl(u) &&
      !isRejectedMedia(tid, u, fId)
    ) {
      const info = classifyMediaResponse(u, []);
      if (info) {
        const fKey = `${tid}:${fId}`;
        const referer =
          String(msg.referer || frameUrlsByKey.get(fKey) || sender.tab?.url || "");
        const title = String(msg.title || sender.tab?.title || "").trim();
        let map = tabMedia.get(tid);
        if (!map) {
          map = new Map();
          tabMedia.set(tid, map);
        }
        const key = mediaDedupKey(u, fId);
        const existing = map.get(key);
        map.set(
          key,
          normalizeMediaRecord({
            url: u,
            info: {
              ...info,
              size: info.size ?? existing?.size ?? null,
            },
            title: title || existing?.title || "",
            referer: referer || existing?.referer || "",
            pageUrl: String(msg.pageUrl || sender.tab?.url || ""),
            ua: navigator.userAgent || "",
            frameId: fId,
          })
        );
        if (map.size > 25) {
          map.delete(map.keys().next().value);
        }
        updateTabBadge(tid);
      }
    }
    sendResponse({ ok: true });
    return false;
  }

  if (
    msg.action === "downloadMedia" ||
    msg.action === "downloadDirect" ||
    msg.action === "downloadTorrent" ||
    msg.action === "downloadSniffed" ||
    msg.action === "sendPageUrl"
  ) {
    (async () => {
      const item = msg.item || null;
      const url = String(item?.url || msg.url || "").trim();
      if (!isSupportedScheme(url)) {
        sendResponse({
          ok: false,
          status: "ERROR",
          errorCode: "UNSUPPORTED_URL",
          message: "Only http://, https://, and magnet: URLs are supported."
        });
        return;
      }
      if (
        isStoreRestrictedUrl(url) ||
        isStoreRestrictedUrl(item?.referer) ||
        isStoreRestrictedUrl(msg.tabUrl) ||
        isStoreRestrictedUrl(sender.tab?.url)
      ) {
        sendResponse({
          ok: false,
          status: "STORE_RESTRICTED",
          errorCode: "STORE_RESTRICTED",
          message:
            "YouTube downloading is disabled in the Chrome Web Store edition per store policy."
        });
        return;
      }

      const lower = url.toLowerCase();
      const isTorrent =
        msg.action === "downloadTorrent" ||
        lower.startsWith("magnet:") ||
        item?.ext === "torrent" ||
        extractExtension(url, "") === "torrent";

      const kind = isTorrent
        ? "torrent"
        : msg.action === "downloadMedia"
          ? "media"
          : msg.action === "downloadDirect" || msg.action === "downloadSniffed"
            ? "download"
            : "";

      const referer = String(item?.referer || msg.tabUrl || sender.tab?.url || "");
      const ua = String(item?.ua || navigator.userAgent || "");
      const cookies = url.startsWith("http")
        ? await getScopedCookieHeader(url)
        : null;

      const pageTitle = String(
        item?.title || msg.pageTitle || sender.tab?.title || ""
      ).trim();

      const resp = await sendNativeRpc(
        "enqueueDownload",
        {
          url,
          kind,
          filename: msg.filename || null,
          pageTitle: pageTitle || null,
          fileSize: typeof item?.size === "number" && item.size > 0 ? item.size : null,
          referer,
          userAgent: ua,
          cookies,
          source: msg.source || (sender.tab ? "floating_button" : "toolbar")
        },
        8000
      );
      sendResponse(resp);
    })();
    return true;
  }

  sendResponse({ ok: false, errorCode: "INVALID_REQUEST" });
  return false;
});
