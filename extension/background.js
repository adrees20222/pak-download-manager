/**
 * PakDM Companion — Zero-Friction IDM-Grade MV3 Service Worker (Protocol v3).
 *
 * - Primary transport: Authenticated Native Messaging (`com.pakdm.host` -> `pak-nmhost.exe`)
 * - Instant auto-capture of browser file downloads ON by default (durable accept-before-cancel)
 * - Passive webRequest media stream detector (.mp4, .m3u8, .mpd, .webm, .mp3, .m4a, .torrent)
 * - On-demand scoped session cookie lookup strictly at download handoff time (never logged)
 * - Zero ad-blocker bloat (ad-blocking lives in PakDM Built-in Browser)
 */

const HOST_NAME = "com.pakdm.host";
const PROTOCOL_VERSION = 3;
const CLIENT_NAME = "pakdm-companion";
const CLIENT_VERSION = chrome.runtime.getManifest()?.version || "1.6.1";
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
let autoCaptureEnabled = true;

// Per-tab detected media streams: tabId -> Map<url, StreamItem>
const tabMedia = new Map();
const reqHeadersByReqId = new Map();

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

function sendNativeRpc(action, payload = {}, timeoutMs = RPC_TIMEOUT_MS) {
  return new Promise((resolve) => {
    const envelope = {
      protocolVersion: PROTOCOL_VERSION,
      client: CLIENT_NAME,
      clientVersion: CLIENT_VERSION,
      requestId: generateRequestId(),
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
    if (Array.isArray(resp.config.captureExts) && resp.config.captureExts.length > 0) {
      captureExts = new Set(
        resp.config.captureExts.map((x) => String(x).toLowerCase())
      );
    }
    if (Array.isArray(resp.config.excludePatterns)) {
      excludePatterns = resp.config.excludePatterns.map((x) => String(x));
    }
  }
}

function updateTabBadge(tabId) {
  if (!chrome.action || tabId < 0) return;
  const count = tabMedia.get(tabId)?.size || 0;
  try {
    chrome.action.setBadgeText({ tabId, text: count > 0 ? String(count) : "" });
    if (count > 0) {
      chrome.action.setBadgeBackgroundColor({ tabId, color: "#0e7c5b" });
    }
  } catch (_) {}
}

// --- Passive Media Stream Detector (webRequest) ---
function classifyMediaResponse(url, headers) {
  const lower = url.toLowerCase();
  if (isExcludedUrl(url)) return null;
  if (
    lower.includes("doubleclick.net") ||
    lower.includes("googlesyndication.com") ||
    lower.includes("google-analytics.com") ||
    lower.includes("rtmark.net")
  ) {
    return null;
  }

  let ct = "";
  let cd = "";
  let len = 0;
  for (const h of headers || []) {
    const n = (h.name || "").toLowerCase();
    if (n === "content-type") ct = (h.value || "").toLowerCase();
    if (n === "content-disposition") cd = (h.value || "").toLowerCase();
    if (n === "content-length") len = parseInt(h.value || "0", 10) || 0;
  }

  const isTorrent = ct.includes("bittorrent") || /\.torrent(\?|$)/i.test(lower);
  const isHls = ct.includes("mpegurl") || /\.m3u8(\?|$)/i.test(lower);
  const isDash = ct.includes("dash+xml") || /\.mpd(\?|$)/i.test(lower);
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

  return { ext, kindLabel, size: len };
}

if (chrome.webRequest) {
  chrome.webRequest.onBeforeSendHeaders.addListener(
    (details) => {
      if (details.tabId < 0) return;
      let referer = "";
      let ua = navigator.userAgent;
      for (const h of details.requestHeaders || []) {
        const n = (h.name || "").toLowerCase();
        if (n === "referer") referer = h.value || "";
        if (n === "user-agent") ua = h.value || ua;
      }
      reqHeadersByReqId.set(details.requestId, { referer, ua });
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
      if (!info) return;

      const reqMeta = reqHeadersByReqId.get(details.requestId) || {};
      reqHeadersByReqId.delete(details.requestId);

      let map = tabMedia.get(details.tabId);
      if (!map) {
        map = new Map();
        tabMedia.set(details.tabId, map);
      }
      map.set(details.url, {
        url: details.url,
        ext: info.ext,
        kindLabel: info.kindLabel,
        size: info.size,
        referer: reqMeta.referer || "",
        ua: reqMeta.ua || navigator.userAgent
      });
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
});

chrome.tabs.onUpdated.addListener((tabId, changeInfo) => {
  if (changeInfo.url) {
    tabMedia.delete(tabId);
    updateTabBadge(tabId);
  }
});

// --- Instant Browser Download Auto-Capture (ON by default) ---
chrome.storage.local.get({ autoCaptureEnabled: true }, (res) => {
  autoCaptureEnabled = Boolean(res.autoCaptureEnabled);
});

chrome.storage.onChanged.addListener((changes) => {
  if (changes.autoCaptureEnabled) {
    autoCaptureEnabled = Boolean(changes.autoCaptureEnabled.newValue);
  }
});

if (chrome.downloads?.onCreated) {
  chrome.downloads.onCreated.addListener(async (item) => {
    if (!autoCaptureEnabled) return;
    const targetUrl = item?.finalUrl || item?.url || "";
    if (!targetUrl.startsWith("http://") && !targetUrl.startsWith("https://")) {
      return; // Never intercept blob:, data:, or file: downloads
    }
    if (isExcludedUrl(targetUrl)) return;

    const ext = extractExtension(targetUrl, item.filename);
    const largeFile = typeof item.fileSize === "number" && item.fileSize >= 5 * 1024 * 1024;
    if (!captureExts.has(ext) && !largeFile) {
      return;
    }

    const cleanName = item.filename
      ? item.filename.split(/[/\\]/).pop() || ""
      : "";
    const cookies = await getScopedCookieHeader(targetUrl);

    const resp = await sendNativeRpc("enqueueDownload", {
      url: targetUrl,
      kind: ext === "torrent" ? "torrent" : "download",
      filename: cleanName || null,
      fileSize: typeof item.fileSize === "number" && item.fileSize > 0 ? item.fileSize : null,
      referer: item.referrer || "",
      userAgent: navigator.userAgent || "",
      cookies,
      source: "auto_capture"
    });

    // Strict durable-accept-before-cancel contract:
    if (resp && resp.ok === true && resp.status === "TASK_ACCEPTED" && resp.taskId) {
      try {
        await chrome.downloads.cancel(item.id);
        await chrome.downloads.erase({ id: item.id });
      } catch (_) {}
    }
  });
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
  syncDesktopConfig().catch(() => {});
});

chrome.runtime.onStartup.addListener(() => {
  syncDesktopConfig().catch(() => {});
});

chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  const url = info.linkUrl || info.srcUrl || info.pageUrl || "";
  if (!isSupportedScheme(url)) return;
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

  if (msg.action === "getSniffedMedia") {
    const tid = typeof msg.tabId === "number" ? msg.tabId : sender.tab?.id;
    const map = typeof tid === "number" ? tabMedia.get(tid) : null;
    const items = map ? Array.from(map.values()).reverse() : [];
    sendResponse({ ok: true, items });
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

      const resp = await sendNativeRpc(
        "enqueueDownload",
        {
          url,
          kind,
          filename: msg.filename || null,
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
