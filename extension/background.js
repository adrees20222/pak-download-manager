const HOST_NAME = "com.pakdm.host";

const CAPTURE_EXTS = new Set([
  "zip", "rar", "7z", "tar", "gz", "xz", "bz2",
  "exe", "msi", "apk", "dmg", "deb", "appimage", "iso",
  "mp4", "mkv", "webm", "avi", "mov", "mp3", "flac", "aac", "m4a",
  "pdf", "docx", "xlsx", "pptx", "epub"
]);

let captureEnabled = true;
chrome.storage.local.get({ captureEnabled: true }, (res) => {
  captureEnabled = res.captureEnabled;
});

chrome.storage.onChanged.addListener((changes) => {
  if (changes.captureEnabled) {
    captureEnabled = changes.captureEnabled.newValue;
  }
});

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

chrome.downloads.onDeterminingFilename.addListener((item, suggest) => {
  if (!captureEnabled || !item.url || !item.url.startsWith("http")) {
    suggest();
    return;
  }

  const filename = item.filename || "";
  const dot = filename.lastIndexOf(".");
  const ext = dot >= 0 ? filename.slice(dot + 1).toLowerCase() : "";

  if (!CAPTURE_EXTS.has(ext)) {
    suggest();
    return;
  }

  chrome.cookies.getAll({ url: item.url }, (cookies) => {
    const cookieHeader = (cookies || []).map((c) => `${c.name}=${c.value}`).join("; ");
    sendToPak(
      {
        kind: "download",
        url: item.finalUrl || item.url,
        filename,
        referer: item.referrer || "",
        cookies: cookieHeader,
        ua: navigator.userAgent
      },
      (accepted) => {
        if (accepted) {
          chrome.downloads.cancel(item.id, () => {
            chrome.downloads.erase({ id: item.id });
          });
        } else {
          suggest();
        }
      }
    );
  });

  return true;
});

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (msg?.action === "suppressClipboard") {
    sendToPak({ kind: "suppress_clipboard", url: msg.url || "" });
    sendResponse({ ok: true });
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

function sendToPak(payload, cb) {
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
