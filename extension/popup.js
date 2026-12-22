const toggle = document.getElementById("toggle");
const adblockToggle = document.getElementById("adblockToggle");
const siteWhitelistBtn = document.getElementById("siteWhitelistBtn");
const grab = document.getElementById("grab");
const scanBtn = document.getElementById("scan");
const linksEl = document.getElementById("links");
const statusEl = document.getElementById("status");

fetch("http://127.0.0.1:41788/capture", { method: "OPTIONS" })
  .then(() => {
    statusEl.textContent = "Connected";
    statusEl.classList.remove("off");
  })
  .catch(() => {
    statusEl.textContent = "App Closed";
    statusEl.classList.add("off");
  });

chrome.storage.local.get(
  { captureEnabled: true, ytButtonMode: "player", ytKeepVisible: true },
  (res) => {
    toggle.checked = res.captureEnabled;
    const radio = document.querySelector(
      `input[name="ytMode"][value="${res.ytButtonMode}"]`
    );
    if (radio) radio.checked = true;
    const keepEl = document.getElementById("ytKeepVisible");
    if (keepEl) keepEl.checked = res.ytKeepVisible;
  }
);

document.querySelectorAll('input[name="ytMode"]').forEach((el) => {
  el.addEventListener("change", () => {
    if (el.checked) {
      chrome.storage.local.set({ ytButtonMode: el.value });
    }
  });
});

const ytKeepEl = document.getElementById("ytKeepVisible");
if (ytKeepEl) {
  ytKeepEl.addEventListener("change", () => {
    chrome.storage.local.set({ ytKeepVisible: ytKeepEl.checked });
  });
}

toggle.addEventListener("change", () => {
  chrome.storage.local.set({ captureEnabled: toggle.checked });
});

grab.addEventListener("click", () => {
  chrome.tabs.query({ active: true, currentWindow: true }, (tabs) => {
    const tab = tabs[0];
    if (!tab?.url) return;
    chrome.runtime.sendMessage({ action: "downloadMedia", url: tab.url }, () => {
      window.close();
    });
  });
});

function formatBytes(bytes) {
  if (!bytes || bytes <= 0) return "";
  if (bytes >= 1048576) return ` • ${(bytes / 1048576).toFixed(1)} MB`;
  if (bytes >= 1024) return ` • ${(bytes / 1024).toFixed(0)} KB`;
  return ` • ${bytes} B`;
}

function renderSniffedStreams(tab) {
  if (!tab?.id) return;
  chrome.runtime.sendMessage({ action: "getSniffedMedia", tabId: tab.id }, (res) => {
    const items = res?.items || [];
    if (items.length === 0) return;
    linksEl.innerHTML = "";
    const hdr = document.createElement("div");
    hdr.className = "box-title";
    hdr.textContent = `Live Sniffed Streams (${items.length})`;
    linksEl.appendChild(hdr);
    items.slice(0, 15).forEach((it) => {
      const row = document.createElement("div");
      row.className = "link-row";
      const name = document.createElement("span");
      name.className = "link-name";
      const rawName = (it.url || "").split("/").pop().split("?")[0] || it.url;
      const tag = (it.ext || it.mime || "stream").toUpperCase();
      name.textContent = `[${tag}${formatBytes(it.size)}] ${rawName}`;
      name.title = it.url;
      const btn = document.createElement("button");
      btn.className = "dl-btn";
      btn.textContent = "Get";
      btn.onclick = () => {
        chrome.runtime.sendMessage(
          { action: "downloadSniffed", item: it, tabUrl: tab.url || "" },
          () => {
            btn.textContent = "Sent";
            btn.disabled = true;
          }
        );
      };
      row.appendChild(name);
      row.appendChild(btn);
      linksEl.appendChild(row);
    });
  });
}

chrome.tabs.query({ active: true, currentWindow: true }, (tabs) => {
  const tab = tabs[0];
  if (!tab) return;
  renderSniffedStreams(tab);
  let host = "";
  try {
    host = new URL(tab.url || "").hostname.toLowerCase();
  } catch (_) {}
  chrome.runtime.sendMessage({ action: "getAdblockState", host }, (res) => {
    if (!res) return;
    if (adblockToggle) adblockToggle.checked = Boolean(res.adblockEnabled);
    if (siteWhitelistBtn && host) {
      siteWhitelistBtn.style.display = "block";
      siteWhitelistBtn.textContent = res.siteWhitelisted
        ? `Enable Ad-Block on ${host}`
        : `Allow Ads on ${host}`;
      siteWhitelistBtn.onclick = () => {
        chrome.runtime.sendMessage(
          { action: "toggleAdblockSite", host },
          (r) => {
            if (r) {
              siteWhitelistBtn.textContent = r.siteWhitelisted
                ? `Enable Ad-Block on ${host}`
                : `Allow Ads on ${host}`;
              chrome.tabs.reload(tab.id);
            }
          }
        );
      };
    }
  });
});

if (adblockToggle) {
  adblockToggle.addEventListener("change", () => {
    chrome.runtime.sendMessage({
      action: "toggleAdblockGlobal",
      enabled: adblockToggle.checked
    });
  });
}

scanBtn.addEventListener("click", () => {
  linksEl.textContent = "Scanning page...";
  chrome.tabs.query({ active: true, currentWindow: true }, (tabs) => {
    const tab = tabs[0];
    if (!tab?.id) return;
    chrome.scripting.executeScript(
      {
        target: { tabId: tab.id },
        func: () => {
          const exts = /\.(mp4|mkv|webm|mp3|m4a|flac|m3u8|mpd|torrent|zip|rar|7z|pdf|apk|exe|msi|iso)(\?|$)/i;
          const found = new Set();
          document.querySelectorAll("a[href], video source[src], video[src], audio[src]").forEach((el) => {
            const u = el.href || el.src;
            if (u && (u.startsWith("magnet:") || (u.startsWith("http") && exts.test(u)))) {
              found.add(u);
            }
          });
          return Array.from(found).slice(0, 30);
        }
      },
      (results) => {
        const urls = results?.[0]?.result || [];
        linksEl.innerHTML = "";
        if (urls.length === 0) {
          linksEl.textContent = "No direct file links found. Use Download Page Video above.";
          return;
        }
        urls.forEach((u) => {
          const row = document.createElement("div");
          row.className = "link-row";
          const name = document.createElement("span");
          name.className = "link-name";
          name.textContent = u.split("/").pop().split("?")[0] || u;
          name.title = u;
          const btn = document.createElement("button");
          btn.className = "dl-btn";
          btn.textContent = "Get";
          btn.onclick = () => {
            chrome.runtime.sendMessage({ action: "downloadDirect", url: u, tabUrl: tab.url || "" }, () => {
              btn.textContent = "Sent";
              btn.disabled = true;
            });
          };
          row.appendChild(name);
          row.appendChild(btn);
          linksEl.appendChild(row);
        });
      }
    );
  });
});
