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
  let activeSrc = '';
  window.addEventListener('click', event => {
    if (!event.altKey || !event.isTrusted) return;
    const link = event.target?.closest?.('a[href]');
    if (link && /^https?:/.test(link.href)) safeSend({action:'bypassNext',url:link.href});
  }, true);
  let savedPos = null;
  let isDragging = false;
  let wasDragged = false;
  let sniffedCount = 0;
  let lastObservedHref = location.href;
  let pillHintUntil = 0;
  let pillHintText = "";

  const TRACKING_PARAMS = new Set([
    "__cft__[0]",
    "__tn__",
    "ref",
    "notif_id",
    "notif_t",
    "mibextid",
    "rdid",
    "utm_source",
    "utm_medium",
    "utm_campaign",
    "fbclid",
  ]);

  function isBareSocialFeedUrl(rawUrl) {
    try {
      const u = new URL(String(rawUrl || ""), location.href);
      const host = u.hostname.toLowerCase().replace(/^(www|m|mobile|web)\./, "");
      const segs = u.pathname
        .split("/")
        .map((s) => s.trim().toLowerCase())
        .filter(Boolean);
      const qp = u.searchParams;
      if (host === "facebook.com" || host === "fb.com") {
        if (qp.has("v") || qp.has("story_fbid") || qp.has("fbid")) return false;
        return (
          segs.length === 0 ||
          (segs.length === 1 &&
            ["home.php", "watch", "reels", "reel", "video", "videos", "feed"].includes(
              segs[0]
            ))
        );
      }
      if (host === "instagram.com") {
        return (
          segs.length === 0 ||
          (segs.length === 1 && ["explore", "reels", "reel", "direct"].includes(segs[0]))
        );
      }
      if (host === "x.com" || host === "twitter.com") {
        return (
          segs.length === 0 ||
          (segs.length === 1 && ["home", "explore", "notifications", "messages"].includes(segs[0]))
        );
      }
      if (host === "tiktok.com") {
        return (
          segs.length === 0 ||
          (segs.length === 1 && ["foryou", "following", "explore", "friends", "live"].includes(segs[0]))
        );
      }
      if (host === "reddit.com") {
        return (
          segs.length === 0 ||
          (segs.length === 1 && ["hot", "new", "top", "popular", "all"].includes(segs[0])) ||
          (segs.length === 2 && segs[0] === "r")
        );
      }
      if (host === "youtube.com") {
        if (qp.has("v") || qp.has("list")) return false;
        return (
          segs.length === 0 ||
          (segs.length === 1 && ["shorts", "feed", "subscriptions", "results", "explore"].includes(segs[0])) ||
          (segs.length === 2 && segs[0] === "feed")
        );
      }
    } catch (_) {}
    return false;
  }

  function cleanPermalink(rawHref) {
    try {
      const u = new URL(String(rawHref || ""), location.href);
      if (u.protocol !== "http:" && u.protocol !== "https:") return "";
      const site = h => h.toLowerCase().replace(/^(www|m|mobile|web)\./, "");
      if (site(u.hostname) !== site(location.hostname) || u.username || u.password) return "";
      for (const k of Array.from(u.searchParams.keys())) {
        if (TRACKING_PARAMS.has(k.toLowerCase()) || k.startsWith("__cft__")) {
          u.searchParams.delete(k);
        }
      }
      u.hash = "";
      return u.toString();
    } catch (_) {
      return "";
    }
  }

  // FEED PERMALINK (#10): Walk up from the active <video> to its enclosing post
  // card and return a single unambiguous post/video permalink so feed clicks
  // never send `facebook.com/` or a stale cached stream from another post.
  function resolveEnclosingPostPermalink(videoEl) {
    if (!videoEl || typeof videoEl.closest !== "function") return null;
    const container =
      videoEl.closest('[role="article"], article, [data-pagelet*="FeedUnit"], shreddit-post') ||
      videoEl.parentElement;
    if (!container || typeof container.querySelectorAll !== "function") return null;

    const host = location.hostname.toLowerCase().replace(/^(www|m|mobile|web)\./, "");
    const patterns =
      host === "facebook.com" || host === "fb.com"
        ? [/\/reel\/\d+/i, /\/videos\/\d+/i, /\/watch\/?\?.*v=\d+/i, /story_fbid=/i, /\/posts\//i]
        : host === "x.com" || host === "twitter.com"
          ? [/\/status\/\d+/i]
          : host === "reddit.com"
            ? [/\/comments\/[a-z0-9]+/i]
            : host === "instagram.com"
              ? [/\/reel\/[a-zA-Z0-9_-]+/i, /\/p\/[a-zA-Z0-9_-]+/i]
              : [];
    if (patterns.length === 0) return null;

    const found = new Set();
    container.querySelectorAll("a[href]").forEach((a) => {
      const cleaned = cleanPermalink(a.getAttribute("href") || a.href || "");
      if (!cleaned) return;
      if (patterns.some((re) => re.test(cleaned))) {
        found.add(cleaned);
      }
    });
    if (found.size === 1) {
      return Array.from(found)[0];
    }
    return null;
  }

  function showPillHint(text) {
    pillHintText = text;
    pillHintUntil = Date.now() + 2800;
    updatePill();
    setTimeout(updatePill, 2900);
  }

  window.__pakdmPlayerHelpers = {
    isBareSocialFeedUrl,
    cleanPermalink,
    resolveEnclosingPostPermalink,
  };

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
      pageUrl: location.href,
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

  function openStreamMenu(items, { showAll = false } = {}) {
    closeMenu();
    if (!pill) return;
    menu = document.createElement("div");
    menu.className = "pakdm-stream-menu";

    const title = document.createElement("div");
    title.className = "pakdm-stream-title";
    title.textContent = `PakDM Detected Media (${items.length})`;
    menu.appendChild(title);

    const visibleItems = showAll ? items.slice(0, 10) : items.slice(0, 4);
    visibleItems.forEach((it) => {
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

    if (!showAll && items.length > 4) {
      const moreBtn = document.createElement("button");
      moreBtn.type = "button";
      moreBtn.className = "pakdm-stream-item";
      moreBtn.textContent = `More options (${items.length - 4} more)`;
      moreBtn.addEventListener("click", (e) => {
        e.stopPropagation();
        openStreamMenu(items, { showAll: true });
      });
      menu.appendChild(moreBtn);
    }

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

      activeVideo = findPrimaryVideo();
      if (!activeVideo) return;
      if (isBareSocialFeedUrl(location.href)) {
        const postUrl = resolveEnclosingPostPermalink(activeVideo);
        if (postUrl) {
          safeSend({
            action: "downloadMedia",
            url: postUrl,
            pageTitle: document.title || "",
            tabUrl: postUrl,
            source: "floating_button"
          });
        } else {
          showPillHint("Open post/Reel directly");
        }
        return;
      }

      const vSrc = activeVideo?.currentSrc || activeVideo?.src || "";
      if (vSrc && vSrc.startsWith("http") &&
          !/(\.m4s|\.ts)(\?|$)|[?&](bytestart|byteend|range)=/i.test(vSrc)) {
        safeSend({
          action: "downloadDirect",
          url: vSrc,
          pageTitle: document.title || "",
          tabUrl: location.href,
          source: "floating_button"
        });
        return;
      }

      const clicked = activeVideo, href = location.href;
      safeSend({ action: "getSniffedMedia", pageUrl: location.href }, (res) => {
        if (clicked !== activeVideo || href !== location.href ||
            (clicked.currentSrc || clicked.src || '') !== vSrc) return;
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
        safeSend({
          action: "downloadMedia",
          url: location.href,
          pageTitle: document.title || "",
          tabUrl: location.href,
          source: "floating_button"
        });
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

    const current = findPrimaryVideo();
    const src = current?.currentSrc || current?.src || '';
    if (activeVideo && (current !== activeVideo || (activeSrc && src !== activeSrc))) {
      closeMenu();
      sniffedCount = 0;
      safeSend({action:'clearTabMedia', frameOnly:true});
    }
    activeSrc = src;
    activeVideo = current;
    if (!activeVideo) {
      if (pill) pill.style.display = "none";
      closeMenu();
      return;
    }

    const p = ensurePill();
    p.style.display = "inline-flex";
    if (pillHintText && Date.now() < pillHintUntil) {
      p.textContent = pillHintText;
    } else {
      const feedMode = isBareSocialFeedUrl(location.href);
      p.textContent =
        !feedMode && sniffedCount > 0
          ? `⬇ Download with PakDM (${sniffedCount})`
          : "⬇ Download with PakDM";
    }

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
    if (location.href !== lastObservedHref) {
      lastObservedHref = location.href;
      sniffedCount = 0;
      closeMenu();
      safeSend({ action: "clearTabMedia" });
    }
    if (isHandledBySiteAdapter()) {
      updatePill();
      return;
    }
    if (isBareSocialFeedUrl(location.href)) {
      sniffedCount = 0;
      updatePill();
      return;
    }
    safeSend({ action: "getSniffedMedia", pageUrl: location.href }, (res) => {
      sniffedCount = res?.items?.length || 0;
      updatePill();
    });
  }, 1500);

  updatePill();
})();
