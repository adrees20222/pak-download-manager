/**
 * PakDM Universal HTML5 Video Floating Button.
 * Anchors a compact, draggable "⬇ Download with PakDM" pill to the top-right
 * corner of any visible playing HTML5 <video> element (>= 200x120px) and lists
 * sniffed media streams when available.
 */
(() => {
  if (window.__pakdmPlayerBtnLoaded) return;
  window.__pakdmPlayerBtnLoaded = true;

  const SKIP_HOSTS = ["gstatic.com", "tenor.co", "giphy.com"];
  if (SKIP_HOSTS.some((h) => location.hostname.endsWith(h))) return;

  const POS_KEY = `pakdmPillPos_${location.hostname}`;
  let pill = null;
  let menu = null;
  let activeVideo = null;
  let savedPos = null;
  let isDragging = false;
  let wasDragged = false;
  let sniffedCount = 0;

  function hasRuntime() {
    return typeof chrome !== "undefined" && !!chrome.runtime && !!chrome.runtime.id;
  }

  function safeSend(msg, cb) {
    if (!hasRuntime()) return;
    try {
      chrome.runtime.sendMessage(msg, cb);
    } catch (_) {}
  }

  // Firefox MV2 fallback: inject page_hook.js into main world when manifest
  // content_scripts does not support `world: "MAIN"`.
  if (hasRuntime()) {
    try {
      const mf = chrome.runtime.getManifest?.();
      if (mf && mf.manifest_version === 2) {
        const s = document.createElement("script");
        s.src = chrome.runtime.getURL("page_hook.js");
        s.onload = () => s.remove();
        (document.head || document.documentElement)?.appendChild(s);
      }
    } catch (_) {}
  }

  // Forward MAIN-world detected media URLs to background.js
  window.addEventListener("message", (e) => {
    if (e.source !== window || !e.data || !e.data.__pakdmMainHook) return;
    const u = String(e.data.url || "").trim();
    if (!u) return;
    safeSend({
      action: "reportSniffedMedia",
      url: u,
      referer: String(e.data.referer || location.href),
      title: String(e.data.title || document.title || "")
    });
  });

  function isHandledBySiteAdapter() {
    return Boolean(window.__pakdmSiteAdapterOwnsPage?.());
  }

  function clamp(x, y) {
    const w = pill ? pill.offsetWidth || 180 : 180;
    const h = pill ? pill.offsetHeight || 34 : 34;
    return {
      x: Math.max(8, Math.min(window.innerWidth - w - 8, x)),
      y: Math.max(8, Math.min(window.innerHeight - h - 8, y))
    };
  }

  function closeMenu() {
    if (menu) {
      menu.remove();
      menu = null;
    }
  }

  function formatSize(bytes) {
    if (!bytes || bytes <= 0) return "";
    if (bytes >= 1048576) return ` • ${(bytes / 1048576).toFixed(1)} MB`;
    if (bytes >= 1024) return ` • ${(bytes / 1024).toFixed(0)} KB`;
    return "";
  }

  function openStreamMenu(items) {
    closeMenu();
    if (!pill) return;
    menu = document.createElement("div");
    menu.className = "pakdm-stream-menu";

    const title = document.createElement("div");
    title.className = "pakdm-stream-title";
    title.textContent = `PakDM Detected Media (${items.length})`;
    menu.appendChild(title);

    items.slice(0, 10).forEach((it) => {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "pakdm-stream-item";
      const lbl = document.createElement("span");
      lbl.className = "pakdm-stream-label";
      const kind = it.kindLabel || "Media";
      const qual = it.qualityLabel ? `${it.qualityLabel} • ` : "";
      const fallbackName = (it.url || "").split("/").pop().split("?")[0] || kind;
      const displayName = it.title ? it.title.slice(0, 48) : fallbackName;
      lbl.textContent = `[${qual}${kind}${formatSize(it.size)}] ${displayName}`;
      lbl.title = it.url;
      btn.appendChild(lbl);
      btn.addEventListener("click", (e) => {
        e.stopPropagation();
        safeSend({
          action: "downloadSniffed",
          item: it,
          pageTitle: it.title || document.title || "",
          tabUrl: location.href,
          source: "floating_button"
        });
        closeMenu();
      });
      menu.appendChild(btn);
    });

    const pageBtn = document.createElement("button");
    pageBtn.type = "button";
    pageBtn.className = "pakdm-stream-item";
    pageBtn.textContent = "Inspect Full Page in PakDM";
    pageBtn.addEventListener("click", (e) => {
      e.stopPropagation();
      safeSend({
        action: "downloadMedia",
        url: location.href,
        pageTitle: document.title || "",
        tabUrl: location.href,
        source: "floating_button"
      });
      closeMenu();
    });
    menu.appendChild(pageBtn);

    const rect = pill.getBoundingClientRect();
    const left = Math.max(8, Math.min(window.innerWidth - 280, rect.left));
    const top = Math.min(window.innerHeight - 200, rect.bottom + 6);
    menu.style.left = `${left}px`;
    menu.style.top = `${top}px`;
    document.documentElement.appendChild(menu);
  }

  function ensurePill() {
    if (pill) return pill;
    pill = document.createElement("button");
    pill.type = "button";
    pill.className = "pakdm-video-pill";
    pill.title = "Download with PakDM • Drag to reposition";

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
      const r = pill.getBoundingClientRect();
      origLeft = r.left;
      origTop = r.top;
      pill.setPointerCapture?.(e.pointerId);
    });

    pill.addEventListener("pointermove", (e) => {
      if (!isDragging) return;
      const dx = e.clientX - startX;
      const dy = e.clientY - startY;
      if (Math.abs(dx) > 4 || Math.abs(dy) > 4) wasDragged = true;
      if (wasDragged) {
        savedPos = clamp(origLeft + dx, origTop + dy);
        pill.style.left = `${savedPos.x}px`;
        pill.style.top = `${savedPos.y}px`;
      }
    });

    pill.addEventListener("pointerup", (e) => {
      if (!isDragging) return;
      isDragging = false;
      pill.releasePointerCapture?.(e.pointerId);
      if (wasDragged && savedPos && hasRuntime()) {
        try {
          chrome.storage.local.set({ [POS_KEY]: savedPos });
        } catch (_) {}
      }
    });

    pill.addEventListener("click", (e) => {
      e.preventDefault();
      e.stopPropagation();
      if (wasDragged) {
        wasDragged = false;
        return;
      }
      if (menu) {
        closeMenu();
        return;
      }

      safeSend({ action: "getSniffedMedia" }, (res) => {
        const items = res?.items || [];
        if (items.length > 1) {
          openStreamMenu(items);
          return;
        }
        if (items.length === 1) {
          safeSend({
            action: "downloadSniffed",
            item: items[0],
            pageTitle: items[0].title || document.title || "",
            tabUrl: location.href,
            source: "floating_button"
          });
          return;
        }
        const vSrc = activeVideo?.currentSrc || activeVideo?.src || "";
        if (vSrc && vSrc.startsWith("http")) {
          safeSend({
            action: "downloadDirect",
            url: vSrc,
            pageTitle: document.title || "",
            tabUrl: location.href,
            source: "floating_button"
          });
        } else {
          safeSend({
            action: "downloadMedia",
            url: location.href,
            pageTitle: document.title || "",
            tabUrl: location.href,
            source: "floating_button"
          });
        }
      });
    });

    document.documentElement.appendChild(pill);
    return pill;
  }

  function findPrimaryVideo() {
    let best = null;
    let bestArea = 0;
    document.querySelectorAll("video").forEach((v) => {
      const r = v.getBoundingClientRect();
      if (r.width < 200 || r.height < 120) return;
      if (r.bottom < 0 || r.top > window.innerHeight) return;
      const area = r.width * r.height;
      const playingBonus = !v.paused && !v.ended ? 1.5 : 1.0;
      if (area * playingBonus > bestArea) {
        bestArea = area * playingBonus;
        best = v;
      }
    });
    return best;
  }

  function updatePill() {
    if (isHandledBySiteAdapter()) {
      if (pill) pill.style.display = "none";
      closeMenu();
      return;
    }

    activeVideo = findPrimaryVideo();
    if (!activeVideo) {
      if (pill) pill.style.display = "none";
      closeMenu();
      return;
    }

    const p = ensurePill();
    p.style.display = "inline-flex";
    p.textContent =
      sniffedCount > 0
        ? `⬇ Download with PakDM (${sniffedCount})`
        : "⬇ Download with PakDM";

    if (savedPos) {
      const c = clamp(savedPos.x, savedPos.y);
      p.style.left = `${c.x}px`;
      p.style.top = `${c.y}px`;
    } else {
      const r = activeVideo.getBoundingClientRect();
      const c = clamp(r.right - (p.offsetWidth || 180) - 10, Math.max(10, r.top + 10));
      p.style.left = `${c.x}px`;
      p.style.top = `${c.y}px`;
    }
  }

  document.addEventListener("click", (e) => {
    if (menu && !menu.contains(e.target) && e.target !== pill) {
      closeMenu();
    }
  });

  if (hasRuntime()) {
    try {
      chrome.storage.local.get([POS_KEY], (res) => {
        if (res && res[POS_KEY] && typeof res[POS_KEY].x === "number") {
          savedPos = res[POS_KEY];
        }
        updatePill();
      });
    } catch (_) {}
  }

  window.addEventListener("scroll", updatePill, { passive: true });
  window.addEventListener("resize", updatePill, { passive: true });

  setInterval(() => {
    if (isHandledBySiteAdapter()) {
      updatePill();
      return;
    }
    safeSend({ action: "getSniffedMedia" }, (res) => {
      sniffedCount = res?.items?.length || 0;
      updatePill();
    });
  }, 1500);

  updatePill();
})();
