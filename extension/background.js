const HOST_NAME = "com.pakdm.host";

const DEFAULT_CAPTURE_EXTS = [
  "zip", "rar", "7z", "tar", "gz", "xz", "bz2",
  "exe", "msi", "apk", "dmg", "deb", "appimage", "iso",
  "mp4", "mkv", "webm", "avi", "mov", "mp3", "flac", "aac", "m4a",
  "pdf", "docx", "xlsx", "pptx", "epub"
];
let CAPTURE_EXTS = new Set(DEFAULT_CAPTURE_EXTS);
let EXCLUDE_PATTERNS = [
  "*gstatic.com/*/sounds/*",
  "*doubleclick.net/*",
  "*google-analytics.com/*"
];

function wildcardToRegex(pat) {
  const esc = pat.replace(/[.+^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*");
  return new RegExp("^" + esc + "$", "i");
}

function isExcludedUrl(url) {
  if (!url) return false;
  for (const pat of EXCLUDE_PATTERNS) {
    if (!pat) continue;
    try {
      if (wildcardToRegex(pat).test(url)) return true;
    } catch (_) {}
  }
  return false;
}

function syncAppConfig() {
  fetch("http://127.0.0.1:41788/config")
    .then((r) => (r.ok ? r.json() : null))
    .then((cfg) => {
      if (!cfg) return;
      if (Array.isArray(cfg.captureExts) && cfg.captureExts.length > 0) {
        CAPTURE_EXTS = new Set(cfg.captureExts.map((x) => String(x).toLowerCase()));
      }
      if (Array.isArray(cfg.excludePatterns)) {
        EXCLUDE_PATTERNS = cfg.excludePatterns.map((x) => String(x));
      }
    })
    .catch(() => {});
}
syncAppConfig();
setInterval(syncAppConfig, 60000);

let captureEnabled = true;
chrome.storage.local.get({ captureEnabled: true }, (res) => {
  captureEnabled = res.captureEnabled;
});

chrome.storage.onChanged.addListener((changes) => {
  if (changes.captureEnabled) {
    captureEnabled = changes.captureEnabled.newValue;
  }
});

// --- IDM/Nexonic-style Live Stream Sniffer (webRequest) ---
const tabMedia = new Map(); // tabId -> Map<url, { url, kind, ext, size, referer, ua }>
const reqHeadersByReqId = new Map(); // requestId -> { referer, ua }

function classifyMediaResponse(url, headers) {
  const lower = url.toLowerCase();
  let ct = "";
  let len = 0;
  for (const h of headers || []) {
    const n = (h.name || "").toLowerCase();
    if (n === "content-type") ct = (h.value || "").toLowerCase();
    if (n === "content-length") len = parseInt(h.value || "0", 10) || 0;
  }

  const isHls =
    ct.includes("mpegurl") ||
    /\.m3u8(\?|$)/i.test(lower);
  const isDash =
    ct.includes("dash+xml") ||
    /\.mpd(\?|$)/i.test(lower);
  const isVideoMime =
    ct.startsWith("video/") ||
    ct.startsWith("audio/");
  const isMediaExt =
    /\.(mp4|webm|m4a|mp3|ts|m4s)(\?|$)/i.test(lower) ||
    lower.includes("videoplayback");

  if (!isHls && !isDash && !isVideoMime && !isMediaExt) return null;
  if (!isHls && !isDash && len > 0 && len < 65536) return null; // skip tiny ad/beacon probes

  let ext = "mp4";
  if (isHls) ext = "m3u8";
  else if (isDash) ext = "mpd";
  else if (ct.includes("webm") || lower.includes(".webm")) ext = "webm";
  else if (ct.includes("audio/mp4") || lower.includes(".m4a")) ext = "m4a";
  else if (ct.includes("audio/mpeg") || lower.includes(".mp3")) ext = "mp3";

  const kindLabel = isHls
    ? "HLS Stream (.m3u8)"
    : isDash
      ? "DASH Stream (.mpd)"
      : ct.startsWith("audio/")
        ? `Audio (${ext.toUpperCase()})`
        : `Video (${ext.toUpperCase()})`;

  return { ext, kindLabel, size: len };
}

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
      const firstKey = reqHeadersByReqId.keys().next().value;
      reqHeadersByReqId.delete(firstKey);
    }
  },
  { urls: ["<all_urls>"], types: ["xmlhttprequest", "media", "other"] },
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
  },
  { urls: ["<all_urls>"], types: ["xmlhttprequest", "media", "other"] },
  ["responseHeaders"]
);

chrome.tabs.onRemoved.addListener((tabId) => {
  tabMedia.delete(tabId);
});

chrome.tabs.onUpdated.addListener((tabId, changeInfo) => {
  if (changeInfo.url) {
    tabMedia.delete(tabId);
  }
});

async function getCookieHeader(targetUrl) {
  if (!targetUrl || !targetUrl.startsWith("http")) return "";
  try {
    const cookies = await chrome.cookies.getAll({ url: targetUrl });
    if (!cookies || cookies.length === 0) return "";
    return cookies.map((c) => `${c.name}=${c.value}`).join("; ");
  } catch (_) {
    return "";
  }
}

chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.create({
    id: "pak-download-link",
    title: "Download with Pak Download Manager",
    contexts: ["link", "video", "audio"]
  });
  chrome.contextMenus.create({
    id: "pak-download-page-video",
    title: "Download page media with Pak",
    contexts: ["page"]
  });
});

chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  const url = info.linkUrl || info.srcUrl || info.pageUrl;
  if (!url) return;
  if (info.menuItemId === "pak-download-page-video" && tab?.id) {
    try {
      const results = await chrome.scripting.executeScript({
        target: { tabId: tab.id },
        func: () => {
          const magnet = document.querySelector('a[href^="magnet:"]');
          if (magnet && magnet.href) return { kind: "torrent", url: magnet.href };
          const v = document.querySelector("video[src]");
          if (v && v.src && v.src.startsWith("http")) {
            return { kind: "download", url: v.src };
          }
          return null;
        }
      });
      const hit = results?.[0]?.result;
      if (hit && hit.url) {
        sendToPak({
          kind: hit.kind,
          url: hit.url,
          referer: tab?.url || "",
          ua: navigator.userAgent
        });
        return;
      }
    } catch (_) {}
    sendToPak({
      kind: "media",
      url,
      referer: tab?.url || "",
      ua: navigator.userAgent
    });
    return;
  }

  sendToPak({
    kind: "download",
    url,
    referer: tab?.url || "",
    ua: navigator.userAgent
  });
});

chrome.downloads.onCreated.addListener((item) => {
  if (!captureEnabled) return;
  const targetUrl = item.finalUrl || item.url;
  if (!targetUrl || !targetUrl.startsWith("http")) return;
  if (isExcludedUrl(targetUrl)) return;

  const cleanPath = targetUrl.split("?")[0].split("#")[0];
  const ext = cleanPath.includes(".")
    ? cleanPath.split(".").pop().toLowerCase()
    : "";
  const isLarge = item.fileSize && item.fileSize >= 1024 * 1024;
  if (!CAPTURE_EXTS.has(ext) && !isLarge) return;

  sendToPak(
    {
      kind: "download",
      url: targetUrl,
      filename: item.filename || null,
      referer: item.referrer || "",
      ua: navigator.userAgent
    },
    (ok) => {
      if (ok) {
        chrome.downloads.cancel(item.id);
        chrome.downloads.erase({ id: item.id });
      }
    }
  );
});

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (msg?.action === "suppressClipboard") {
    sendToPak({ kind: "suppress_clipboard", url: msg.url || "" });
    sendResponse({ ok: true });
    return true;
  }
  if (msg?.action === "getSniffedMedia" && typeof msg.tabId === "number") {
    const map = tabMedia.get(msg.tabId);
    const items = map ? Array.from(map.values()).reverse() : [];
    sendResponse({ items });
    return true;
  }
  if (msg?.action === "downloadSniffed" && msg.item) {
    const it = msg.item;
    const refUrl = it.referer || msg.tabUrl || "";
    const isYtStream =
      (it.url || "").includes("googlevideo.com") &&
      (refUrl.includes("youtube.com/watch") ||
        refUrl.includes("youtube.com/shorts/") ||
        refUrl.includes("youtu.be/"));
    if (isYtStream) {
      sendToPak(
        {
          kind: "media",
          url: refUrl,
          referer: refUrl,
          ua: it.ua || navigator.userAgent
        },
        (ok) => sendResponse({ ok })
      );
      return true;
    }
    sendToPak(
      {
        kind: "download",
        url: it.url,
        referer: refUrl,
        ua: it.ua || navigator.userAgent
      },
      (ok) => sendResponse({ ok })
    );
    return true;
  }
  if (
    (msg?.action === "downloadMedia" ||
      msg?.action === "downloadDirect" ||
      msg?.action === "downloadTorrent") &&
    msg.url
  ) {
    const kind =
      msg.action === "downloadMedia"
        ? "media"
        : msg.action === "downloadTorrent"
          ? "torrent"
          : "download";
    sendToPak(
      {
        kind,
        url: msg.url,
        referer: sender.tab?.url || msg.url,
        ua: navigator.userAgent
      },
      (ok) => sendResponse({ ok })
    );
    return true;
  }
});

async function sendToPak(payload, cb) {
  if (payload.kind !== "suppress_clipboard" && !payload.cookies) {
    let ck = await getCookieHeader(payload.url);
    if (!ck && payload.referer) {
      ck = await getCookieHeader(payload.referer);
    }
    if (ck) payload.cookies = ck;
  }

  fetch("http://127.0.0.1:41788/capture", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload)
  })
    .then((res) => {
      if (res.ok) {
        if (cb) cb(true);
        return;
      }
      throw new Error("HTTP " + res.status);
    })
    .catch(() => {
      chrome.runtime.sendNativeMessage(HOST_NAME, payload, (resp) => {
        if (chrome.runtime.lastError || !resp?.ok) {
          if (cb) cb(false);
          return;
        }
        if (cb) cb(true);
      });
    });
}
