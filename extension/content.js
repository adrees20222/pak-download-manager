(() => {
  const SKIP_HOSTS = ["gstatic.com", "tenor.co", "giphy.com"];
  if (SKIP_HOSTS.some((h) => location.hostname.endsWith(h))) return;

  const POS_KEY = `pakdmPillPos_${location.hostname}`;
  let pill = null;
  let activeVideo = null;
  let savedPos = null; // { x, y } fixed viewport coordinates
  let isDragging = false;
  let wasDragged = false;

  function hasRuntime() {
    return typeof chrome !== "undefined" && !!chrome.runtime && !!chrome.runtime.id;
  }

  function safeSendMessage(msg) {
    if (!hasRuntime()) {
      if (pill) pill.textContent = "↻ Refresh tab to reconnect Pak";
      return false;
    }
    try {
      chrome.runtime.sendMessage(msg);
      return true;
    } catch (_) {
      if (pill) pill.textContent = "↻ Refresh tab to reconnect Pak";
      return false;
    }
  }

  try {
    if (hasRuntime()) {
      chrome.storage?.local?.get([POS_KEY], (res) => {
        if (res && res[POS_KEY] && typeof res[POS_KEY].x === "number") {
          savedPos = res[POS_KEY];
          applySavedPosition();
        }
      });
    }
  } catch (_) {}

  function isTikTok() {
    return location.hostname.includes("tiktok.com");
  }

  function isPixeldrain() {
    return location.hostname.includes("pixeldrain.com");
  }

  function extractPixeldrainBypassUrl() {
    const m = location.pathname.match(/\/(?:u|api\/file)\/([a-zA-Z0-9_-]+)/i);
    if (m && m[1]) {
      return `https://cdn.pixeldrain.eu.cc/${m[1]}?download`;
    }
    return location.href;
  }

  function findDomTikTokVideoUrl(videoEl) {
    if (location.pathname.includes("/video/")) {
      return location.href.split("?")[0];
    }
    let node = videoEl;
    for (let i = 0; i < 10 && node; i++) {
      const link = node.querySelector?.('a[href*="/video/"]');
      if (link && link.href) {
        return link.href.split("?")[0];
      }
      node = node.parentElement;
    }
    return null;
  }

  function getExactTikTokLinkViaShare() {
    return new Promise(async (resolve) => {
      const domUrl = findDomTikTokVideoUrl(activeVideo);
      if (domUrl) return resolve(domUrl);

      safeSendMessage({ action: "suppressClipboard", url: location.href });
      let prevClip = null;
      try {
        prevClip = await navigator.clipboard.readText();
      } catch (_) {}

      try {
        const shareButtons = document.querySelectorAll(
          'button[aria-label="Share"], [data-e2e="share-icon"]'
        );
        let shareBtn = null;
        for (const btn of shareButtons) {
          const rect = btn.getBoundingClientRect();
          if (rect.top >= 0 && rect.bottom <= window.innerHeight) {
            shareBtn = btn;
            break;
          }
        }
        if (!shareBtn && shareButtons.length > 0) shareBtn = shareButtons[0];
        if (!shareBtn) return resolve(location.href);

        const cloakStyle = document.createElement("style");
        cloakStyle.textContent = `
          div[role="dialog"], div[class*="Modal"], div[class*="Overlay"], div[class*="Popover"],
          div[data-e2e="toast"], div[class*="Toast"] {
            opacity: 0 !important;
            transition: none !important;
          }
        `;
        document.head.appendChild(cloakStyle);
        shareBtn.click();

        setTimeout(() => {
          const copyBtn =
            document.querySelector('[data-e2e="share-copy"]') ||
            Array.from(document.querySelectorAll("p, span, div")).find(
              (el) => el.textContent && el.textContent.trim() === "Copy"
            );
          if (!copyBtn) {
            document.body.click();
            cloakStyle.remove();
            return resolve(location.href);
          }
          copyBtn.click();
          document.body.click();
          setTimeout(() => cloakStyle.remove(), 120);
          setTimeout(async () => {
            try {
              const txt = await navigator.clipboard.readText();
              if (prevClip !== null) {
                navigator.clipboard.writeText(prevClip).catch(() => {});
              }
              if (txt && txt.includes("tiktok.com")) {
                return resolve(txt.split("?")[0]);
              }
            } catch (_) {}
            resolve(location.href);
          }, 300);
        }, 380);
      } catch (_) {
        resolve(location.href);
      }
    });
  }

  function clampPosition(x, y) {
    const w = pill ? pill.offsetWidth || 180 : 180;
    const h = pill ? pill.offsetHeight || 34 : 34;
    return {
      x: Math.max(8, Math.min(window.innerWidth - w - 8, x)),
      y: Math.max(8, Math.min(window.innerHeight - h - 8, y)),
    };
  }

  function applySavedPosition() {
    if (!pill || !savedPos) return;
    const clamped = clampPosition(savedPos.x, savedPos.y);
    pill.style.left = `${clamped.x}px`;
    pill.style.top = `${clamped.y}px`;
  }

  function ensurePill() {
    if (pill) return pill;
    pill = document.createElement("button");
    pill.type = "button";
    pill.className = "pakdm-video-pill";
    pill.title = "Click to download • Drag anywhere to fix position";
    pill.textContent = isPixeldrain()
      ? "⋮⋮ ⬇ Bypass & Download with Pak"
      : "⋮⋮ ⬇ Download with Pak";

    let startX = 0;
    let startY = 0;
    let origLeft = 0;
    let origTop = 0;

    pill.addEventListener("pointerdown", (e) => {
      if (e.button !== 0) return;
      isDragging = true;
      wasDragged = false;
      startX = e.clientX;
      startY = e.clientY;
      const rect = pill.getBoundingClientRect();
      origLeft = rect.left;
      origTop = rect.top;
      pill.setPointerCapture?.(e.pointerId);
    });

    pill.addEventListener("pointermove", (e) => {
      if (!isDragging) return;
      const dx = e.clientX - startX;
      const dy = e.clientY - startY;
      if (Math.abs(dx) > 4 || Math.abs(dy) > 4) {
        wasDragged = true;
      }
      if (wasDragged) {
        const clamped = clampPosition(origLeft + dx, origTop + dy);
        pill.style.left = `${clamped.x}px`;
        pill.style.top = `${clamped.y}px`;
        savedPos = clamped;
      }
    });

    pill.addEventListener("pointerup", (e) => {
      if (!isDragging) return;
      isDragging = false;
      pill.releasePointerCapture?.(e.pointerId);
      if (wasDragged && savedPos) {
        try {
          if (hasRuntime()) {
            chrome.storage?.local?.set({ [POS_KEY]: savedPos });
          }
        } catch (_) {}
      }
    });

    pill.addEventListener("click", async (e) => {
      e.preventDefault();
      e.stopPropagation();
      if (wasDragged) {
        wasDragged = false;
        return;
      }

      if (isPixeldrain()) {
        safeSendMessage({
          action: "downloadDirect",
          url: extractPixeldrainBypassUrl(),
        });
        return;
      }

      if (isTikTok()) {
        const prev = pill.textContent;
        pill.textContent = "⏳ Detecting link...";
        const exactUrl = await getExactTikTokLinkViaShare();
        pill.textContent = prev;
        safeSendMessage({
          action: "downloadMedia",
          url: exactUrl,
        });
        return;
      }

      safeSendMessage({
        action: "downloadMedia",
        url: location.href,
      });
    });

    document.documentElement.appendChild(pill);
    return pill;
  }

  function updatePosition() {
    if (isDragging) return;

    if (isPixeldrain() && /\/u\/[a-zA-Z0-9_-]+/i.test(location.pathname)) {
      const el = ensurePill();
      el.style.display = "flex";
      if (savedPos) {
        applySavedPosition();
      } else {
        const c = clampPosition(window.innerWidth - 250, 16);
        el.style.top = `${c.y}px`;
        el.style.left = `${c.x}px`;
      }
      return;
    }

    const videos = Array.from(document.querySelectorAll("video")).filter((v) => {
      const r = v.getBoundingClientRect();
      return r.width >= 200 && r.height >= 110;
    });

    if (videos.length === 0) {
      if (pill) pill.style.display = "none";
      activeVideo = null;
      return;
    }

    videos.sort((a, b) => {
      const ra = a.getBoundingClientRect();
      const rb = b.getBoundingClientRect();
      return rb.width * rb.height - ra.width * ra.height;
    });

    activeVideo = videos[0];
    const el = ensurePill();
    el.style.display = "flex";

    if (savedPos) {
      applySavedPosition();
    } else {
      const r = activeVideo.getBoundingClientRect();
      const c = clampPosition(r.right - 190, r.top + 10);
      el.style.top = `${c.y}px`;
      el.style.left = `${c.x}px`;
    }
  }

  setInterval(updatePosition, 600);
  window.addEventListener("resize", () => {
    if (savedPos) applySavedPosition();
  }, { passive: true });

  // Intercept magnet: and .torrent link clicks
  document.addEventListener(
    "click",
    (e) => {
      const a = e.target?.closest?.("a[href]");
      if (!a) return;
      const href = a.href || "";
      if (href.startsWith("magnet:") || /\.torrent(\?|$)/i.test(href)) {
        e.preventDefault();
        e.stopPropagation();
        safeSendMessage({ action: "downloadTorrent", url: href });
      }
    },
    true
  );
})();
