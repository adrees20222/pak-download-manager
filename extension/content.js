(() => {
  const SKIP_HOSTS = ["gstatic.com", "tenor.co", "giphy.com"];
  if (SKIP_HOSTS.some((h) => location.hostname.endsWith(h))) return;

  let pill = null;
  let activeVideo = null;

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
    return new Promise((resolve) => {
      const domUrl = findDomTikTokVideoUrl(activeVideo);
      if (domUrl) return resolve(domUrl);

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

  function ensurePill() {
    if (pill) return pill;
    pill = document.createElement("button");
    pill.type = "button";
    pill.className = "pakdm-video-pill";
    pill.textContent = isPixeldrain()
      ? "⬇ Bypass & Download with Pak"
      : "⬇ Download with Pak";
    pill.addEventListener("click", async (e) => {
      e.preventDefault();
      e.stopPropagation();

      if (isPixeldrain()) {
        chrome.runtime.sendMessage({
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
        chrome.runtime.sendMessage({
          action: "downloadMedia",
          url: exactUrl,
        });
        return;
      }

      chrome.runtime.sendMessage({
        action: "downloadMedia",
        url: location.href,
      });
    });
    document.documentElement.appendChild(pill);
    return pill;
  }

  function updatePosition() {
    if (isPixeldrain() && /\/u\/[a-zA-Z0-9_-]+/i.test(location.pathname)) {
      const el = ensurePill();
      el.style.display = "flex";
      el.style.top = "16px";
      el.style.left = `${Math.max(16, window.innerWidth - 240)}px`;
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
    const r = activeVideo.getBoundingClientRect();
    const el = ensurePill();
    el.style.display = "flex";
    el.style.top = `${Math.max(8, window.scrollY + r.top + 8)}px`;
    el.style.left = `${Math.max(8, window.scrollX + r.right - 168)}px`;
  }

  setInterval(updatePosition, 600);
  window.addEventListener("scroll", updatePosition, { passive: true });
  window.addEventListener("resize", updatePosition, { passive: true });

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
        chrome.runtime.sendMessage({ action: "downloadTorrent", url: href });
      }
    },
    true
  );
})();
