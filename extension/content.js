(() => {
  const SKIP_HOSTS = ["gstatic.com", "tenor.co", "giphy.com"];
  if (SKIP_HOSTS.some((h) => location.hostname.endsWith(h))) return;

  let pill = null;
  let activeVideo = null;

  function ensurePill() {
    if (pill) return pill;
    pill = document.createElement("button");
    pill.type = "button";
    pill.className = "pakdm-video-pill";
    pill.textContent = "⬇ Download with Pak";
    pill.addEventListener("click", (e) => {
      e.preventDefault();
      e.stopPropagation();
      chrome.runtime.sendMessage({
        action: "downloadMedia",
        url: location.href
      });
    });
    document.documentElement.appendChild(pill);
    return pill;
  }

  function updatePosition() {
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
