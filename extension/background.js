/**
 * PakDM Companion — Thin-Bridge MV3 Service Worker (Protocol v3).
 *
 * Responsibilities:
 *  - Communicate with locally installed PakDM Desktop exclusively via
 *    Native Messaging (`com.pakdm.host` -> `pak-nmhost.exe`).
 *  - Right-click context menu handoff ("Download with PakDM").
 *  - Explicit user toolbar handoff ("Send Current Page Link").
 *  - Optional, opt-in browser download capture (`downloads` optional permission,
 *    OFF by default) with strict durable-accept-before-cancel contract:
 *    a browser download is ONLY cancelled if PakDM returns
 *    `{ ok: true, status: "TASK_ACCEPTED", taskId }`.
 *
 * No ad-blocking, no content scripts, no DOM injection, no silent cookie reads.
 */

const HOST_NAME = "com.pakdm.host";
const PROTOCOL_VERSION = 3;
const CLIENT_NAME = "pakdm-companion";
const CLIENT_VERSION = chrome.runtime.getManifest()?.version || "1.6.0";
const RPC_TIMEOUT_MS = 4500;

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
let autoCaptureEnabled = false;
let downloadsListenerAttached = false;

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

/**
 * Sends a Protocol v3 request over Native Messaging (`com.pakdm.host`).
 * Never throws; always resolves to a structured Protocol v3 response object.
 */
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
              message: "Extension ID is not paired in PakDM native host manifest yet."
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

async function handleDownloadCreated(item) {
  if (!autoCaptureEnabled || !chrome.downloads) return;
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

  const resp = await sendNativeRpc("enqueueDownload", {
    url: targetUrl,
    filename: cleanName || null,
    referer: item.referrer || "",
    userAgent: navigator.userAgent || "",
    cookies: null,
    source: "auto_capture"
  });

  // Strict durable-accept-before-cancel contract:
  // ONLY cancel browser download if PakDM durably accepted and returned a taskId.
  if (resp && resp.ok === true && resp.status === "TASK_ACCEPTED" && resp.taskId) {
    try {
      await chrome.downloads.cancel(item.id);
      await chrome.downloads.erase({ id: item.id });
    } catch (_) {}
  }
}

async function refreshAutoCaptureBinding() {
  const stored = await chrome.storage.local.get({ autoCaptureEnabled: false });
  const wanted = Boolean(stored.autoCaptureEnabled);

  let hasPerm = false;
  try {
    hasPerm = await chrome.permissions.contains({ permissions: ["downloads"] });
  } catch (_) {
    hasPerm = false;
  }

  autoCaptureEnabled = wanted && hasPerm;

  if (autoCaptureEnabled && chrome.downloads?.onCreated && !downloadsListenerAttached) {
    chrome.downloads.onCreated.addListener(handleDownloadCreated);
    downloadsListenerAttached = true;
  } else if (!autoCaptureEnabled && chrome.downloads?.onCreated && downloadsListenerAttached) {
    chrome.downloads.onCreated.removeListener(handleDownloadCreated);
    downloadsListenerAttached = false;
  }
}

chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.removeAll(() => {
    chrome.contextMenus.create({
      id: "pak-download-link",
      title: "Download with PakDM",
      contexts: ["link", "video", "audio"]
    });
    chrome.contextMenus.create({
      id: "pak-send-page",
      title: "Send page link to PakDM",
      contexts: ["page"]
    });
  });
  refreshAutoCaptureBinding();
});

chrome.runtime.onStartup.addListener(() => {
  refreshAutoCaptureBinding();
});

chrome.storage.onChanged.addListener((changes) => {
  if (changes.autoCaptureEnabled) {
    refreshAutoCaptureBinding();
  }
});

if (chrome.permissions?.onAdded) {
  chrome.permissions.onAdded.addListener(() => refreshAutoCaptureBinding());
}
if (chrome.permissions?.onRemoved) {
  chrome.permissions.onRemoved.addListener(() => refreshAutoCaptureBinding());
}

chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  const url = info.linkUrl || info.srcUrl || info.pageUrl || "";
  if (!isSupportedScheme(url)) return;
  await sendNativeRpc("enqueueDownload", {
    url,
    filename: null,
    referer: tab?.url || "",
    userAgent: navigator.userAgent || "",
    cookies: null,
    source: "context_menu"
  });
});

chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
  if (!msg || typeof msg !== "object") {
    sendResponse({ ok: false, errorCode: "INVALID_REQUEST" });
    return false;
  }

  if (msg.action === "getStatus") {
    (async () => {
      await refreshAutoCaptureBinding();
      const resp = await sendNativeRpc("status", {});
      if (resp?.ok && resp.status === "APP_RUNNING") {
        syncDesktopConfig().catch(() => {});
      }
      sendResponse({
        ...resp,
        autoCaptureEnabled,
        extensionId: chrome.runtime.id || ""
      });
    })();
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

  if (msg.action === "sendPageUrl") {
    const url = String(msg.url || "").trim();
    if (!isSupportedScheme(url)) {
      sendResponse({
        ok: false,
        status: "ERROR",
        errorCode: "UNSUPPORTED_URL",
        message: "Only http://, https://, and magnet: URLs are supported."
      });
      return false;
    }
    sendNativeRpc("enqueueDownload", {
      url,
      filename: null,
      referer: url,
      userAgent: navigator.userAgent || "",
      cookies: null,
      source: "toolbar"
    }).then((resp) => sendResponse(resp));
    return true;
  }

  if (msg.action === "setAutoCapture") {
    const enabled = Boolean(msg.enabled);
    (async () => {
      await chrome.storage.local.set({ autoCaptureEnabled: enabled });
      await refreshAutoCaptureBinding();
      sendResponse({ ok: true, autoCaptureEnabled });
    })();
    return true;
  }

  sendResponse({ ok: false, errorCode: "INVALID_REQUEST" });
  return false;
});

refreshAutoCaptureBinding();
