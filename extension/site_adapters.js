/**
 * PakDM Modular Site Adapters (Bundled Full Power & Firefox Editions).
 * Excluded automatically by `build_packages.py` for Chrome/Edge Web Store builds.
 *
 * Includes:
 *  - YouTube player control-bar / below-video bar / floating download button
 *  - Clean DOM TikTok video URL extractor (zero clipboard hijacking!)
 *  - Pixeldrain fast-download pill (resolved in PakDM Desktop via OTA)
 *  - 1st-click Magnet & .torrent capture
 */
(() => {
  if (window.__pakdmSiteAdaptersLoaded) return;
  window.__pakdmSiteAdaptersLoaded = true;

  const host = location.hostname.toLowerCase();
  const isYouTube = host === "youtube.com" || host.endsWith(".youtube.com");
  const isTikTok = host === "tiktok.com" || host.endsWith(".tiktok.com");
  const isPixeldrain = host === "pixeldrain.com" || host.endsWith(".pixeldrain.com");

  let ytButtonMode = "player"; // "player" | "bar" | "floating"
  let ytKeepVisible = true;
  let adapterPill = null;

  function hasRuntime() {
    return typeof chrome !== "undefined" && !!chrome.runtime && !!chrome.runtime.id;
  }

  function safeSend(msg) {
    if (!hasRuntime()) return;
    try {
      chrome.runtime.sendMessage(msg);
    } catch (_) {}
  }

  window.__pakdmSiteAdapterOwnsPage = () => {
    if (isPixeldrain && /\/(?:u|api\/file)\/[a-zA-Z0-9_-]+/i.test(location.pathname)) {
      return true;
    }
    if (isYouTube && (location.pathname.startsWith("/watch") || location.pathname.startsWith("/shorts/"))) {
      return true;
    }
    if (isTikTok) {
      return true;
    }
    return false;
  };

  // --- 1st-Click Magnet & .torrent Interception ---
  document.addEventListener(
    "click",
    (e) => {
      const a = e.target?.closest ? e.target.closest("a[href]") : null;
      if (!a) return;
      const href = (a.getAttribute("href") || a.href || "").trim();
      const lower = href.toLowerCase();
      if (
        lower.startsWith("magnet:") ||
        lower.endsWith(".torrent") ||
        lower.includes(".torrent?")
      ) {
        e.preventDefault();
        e.stopPropagation();
        safeSend({
          action: "downloadTorrent",
          url: href,
          tabUrl: location.href,
          source: "floating_button"
        });
      }
    },
    true
  );

  function ensureAdapterPill(label, onClick) {
    if (!adapterPill) {
      adapterPill = document.createElement("button");
      adapterPill.type = "button";
      adapterPill.className = "pakdm-video-pill";
      adapterPill.style.right = "18px";
      adapterPill.style.top = "78px";
      document.documentElement.appendChild(adapterPill);
    }
    adapterPill.textContent = label;
    adapterPill.style.display = "inline-flex";
    adapterPill.onclick = (e) => {
      e.preventDefault();
      e.stopPropagation();
      onClick();
    };
  }

  function hideAdapterPill() {
    if (adapterPill) adapterPill.style.display = "none";
  }

  // --- YouTube Adapter ---
  function removeYouTubeInjected() {
    document.getElementById("pakdm-yt-player-btn")?.remove();
    document.getElementById("pakdm-yt-bar-btn")?.remove();
  }

  function sendYouTubeDownload() {
    safeSend({
      action: "downloadMedia",
      url: location.href,
      tabUrl: location.href,
      source: "floating_button"
    });
  }

  function syncYouTubeUi() {
    if (!isYouTube) return;
    const onWatch = location.pathname.startsWith("/watch");
    const onShorts = location.pathname.startsWith("/shorts/");
    if (!onWatch && !onShorts) {
      removeYouTubeInjected();
      hideAdapterPill();
      return;
    }

    if (onShorts || ytButtonMode === "floating") {
      removeYouTubeInjected();
      ensureAdapterPill("⬇ Download with PakDM", sendYouTubeDownload);
      return;
    }

    hideAdapterPill();

    if (ytButtonMode === "player") {
      document.getElementById("pakdm-yt-bar-btn")?.remove();
      const controls = document.querySelector(".ytp-right-controls");
      if (controls && !document.getElementById("pakdm-yt-player-btn")) {
        const btn = document.createElement("button");
        btn.id = "pakdm-yt-player-btn";
        btn.type = "button";
        btn.className = "ytp-button pakdm-yt-player-btn";
        btn.title = "Download video or audio with PakDM";
        btn.textContent = "⬇ PakDM";
        btn.addEventListener("click", (e) => {
          e.preventDefault();
          e.stopPropagation();
          sendYouTubeDownload();
        });
        controls.insertBefore(btn, controls.firstChild);
      }
      const player = document.querySelector(".html5-video-player");
      if (player) {
        if (ytKeepVisible) {
          player.style.setProperty("--pakdm-keep-visible", "1");
        }
      }
      return;
    }

    if (ytButtonMode === "bar") {
      document.getElementById("pakdm-yt-player-btn")?.remove();
      const actionBar =
        document.querySelector("#actions #top-level-buttons-computed") ||
        document.querySelector("ytd-watch-metadata #actions-inner");
      if (actionBar && !document.getElementById("pakdm-yt-bar-btn")) {
        const btn = document.createElement("button");
        btn.id = "pakdm-yt-bar-btn";
        btn.type = "button";
        btn.className = "pakdm-yt-bar-btn";
        btn.textContent = "⬇ Download with PakDM";
        btn.addEventListener("click", (e) => {
          e.preventDefault();
          e.stopPropagation();
          sendYouTubeDownload();
        });
        actionBar.appendChild(btn);
      }
    }
  }

  // --- Clean DOM TikTok Adapter (NO clipboard hijacking!) ---
  function findCleanTikTokUrl() {
    if (/\/video\/\d+/i.test(location.pathname)) {
      return location.href.split("?")[0];
    }
    const videos = Array.from(document.querySelectorAll("video"));
    let active = null;
    for (const v of videos) {
      const r = v.getBoundingClientRect();
      if (r.width >= 180 && r.height >= 200 && r.top < window.innerHeight * 0.7 && r.bottom > window.innerHeight * 0.3) {
        active = v;
        break;
      }
    }
    let node = active;
    for (let i = 0; i < 12 && node; i++) {
      const link = node.querySelector?.('a[href*="/video/"]');
      if (link?.href) return link.href.split("?")[0];
      node = node.parentElement;
    }
    const canon = document.querySelector('link[rel="canonical"]')?.getAttribute("href");
    if (canon && /\/video\/\d+/i.test(canon)) return canon.split("?")[0];
    return location.href.split("?")[0];
  }

  function syncTikTokUi() {
    if (!isTikTok) return;
    const hasVideo = document.querySelector("video") !== null;
    if (!hasVideo) {
      hideAdapterPill();
      return;
    }
    ensureAdapterPill("⬇ Download TikTok (No Watermark)", () => {
      const targetUrl = findCleanTikTokUrl();
      safeSend({
        action: "downloadMedia",
        url: targetUrl,
        tabUrl: location.href,
        source: "floating_button"
      });
    });
  }

  // --- Pixeldrain Adapter (Desktop App resolves fast mirror via OTA) ---
  function syncPixeldrainUi() {
    if (!isPixeldrain) return;
    if (!/\/(?:u|api\/file)\/[a-zA-Z0-9_-]+/i.test(location.pathname)) {
      hideAdapterPill();
      return;
    }
    ensureAdapterPill("⬇ Fast Download with PakDM", () => {
      safeSend({
        action: "downloadDirect",
        url: location.href,
        tabUrl: location.href,
        source: "floating_button"
      });
    });
  }

  function syncAll() {
    syncYouTubeUi();
    syncTikTokUi();
    syncPixeldrainUi();
  }

  if (hasRuntime()) {
    try {
      chrome.storage.local.get({ ytButtonMode: "player", ytKeepVisible: true }, (res) => {
        ytButtonMode = res.ytButtonMode || "player";
        ytKeepVisible = Boolean(res.ytKeepVisible);
        syncAll();
      });
      chrome.storage.onChanged.addListener((changes) => {
        if (changes.ytButtonMode) {
          ytButtonMode = changes.ytButtonMode.newValue || "player";
          syncAll();
        }
        if (changes.ytKeepVisible) {
          ytKeepVisible = Boolean(changes.ytKeepVisible.newValue);
          syncAll();
        }
      });
    } catch (_) {}
  }

  if (isYouTube) {
    window.addEventListener("yt-navigate-finish", () => setTimeout(syncYouTubeUi, 350));
  }
  setInterval(syncAll, 1400);
  syncAll();
})();
