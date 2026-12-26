/**
 * PakDM Shared Active Media Detector (TikTok Feed + Instagram Reels + Generic HTML5).
 *
 * Resilient non-Fiber priority order:
 *  1. Currently playing visible <video> (IntersectionObserver + visible% + center proximity)
 *  2. Active post container (<article> / feed item wrapper)
 *  3. Associated canonical permalink (/video/<id>, /reel/<code>, xgwrapper DOM id)
 *  4. Validated active media URL (http/https currentSrc, never blob:/data:)
 *  5. Ambiguous result -> manual Share/Copy Link fallback (NEVER auto-forwards bare homepage)
 *
 * Scroll and SPA navigation immediately invalidate stale detections; fresh snapshot
 * is always taken at the exact download-click moment.
 */
((globalScope) => {
  if (globalScope.__pakdmActiveMedia) return;

  function normalizeHost(hostname) {
    return String(hostname || "").toLowerCase();
  }

  function computeVisibility(rect, vw, vh) {
    if (!rect || rect.width < 120 || rect.height < 120) {
      return { ratio: 0, centerDist: Infinity };
    }
    const interW = Math.max(0, Math.min(rect.right, vw) - Math.max(rect.left, 0));
    const interH = Math.max(0, Math.min(rect.bottom, vh) - Math.max(rect.top, 0));
    const area = rect.width * rect.height;
    const ratio = area > 0 ? (interW * interH) / area : 0;
    const midY = (rect.top + rect.bottom) / 2;
    const centerDist = Math.abs(midY - vh / 2);
    return { ratio, centerDist };
  }

  /**
   * Ranks visible <video> elements by: playing state -> visible ratio -> viewport center proximity.
   */
  function selectActiveVideo(doc, win) {
    const vw = win.innerWidth || 1280;
    const vh = win.innerHeight || 720;
    const videos = Array.from(doc.querySelectorAll("video"));
    let best = null;
    let bestScore = -1;

    for (const v of videos) {
      const rect = v.getBoundingClientRect ? v.getBoundingClientRect() : null;
      const { ratio, centerDist } = computeVisibility(rect, vw, vh);
      if (ratio < 0.35) continue;

      const playing = !v.paused && !v.ended && (v.readyState === undefined || v.readyState >= 2);
      const centerBonus = Math.max(0, 1 - centerDist / Math.max(vh, 1));
      const score = (playing ? 10 : 0) + ratio * 5 + centerBonus * 3;
      if (score > bestScore) {
        bestScore = score;
        best = { video: v, ratio, playing, centerDist };
      }
    }
    return best;
  }

  function findPostContainer(videoEl, selectors) {
    let cur = videoEl;
    for (let i = 0; i < 14 && cur; i++) {
      if (cur.matches && selectors.some((s) => {
        try { return cur.matches(s); } catch (_) { return false; }
      })) {
        return cur;
      }
      cur = cur.parentElement;
    }
    // Fallback to nearest non-body ancestor 6 levels up
    cur = videoEl;
    for (let i = 0; i < 6 && cur && cur.parentElement && cur.parentElement.tagName !== "BODY"; i++) {
      cur = cur.parentElement;
    }
    return cur;
  }

  function extractValidatedMediaSrc(videoEl) {
    if (!videoEl) return null;
    const src = String(videoEl.currentSrc || videoEl.src || "").trim();
    if (src.startsWith("http://") || src.startsWith("https://")) {
      return src;
    }
    return null;
  }

  function resolveTikTokSnapshot(doc, win) {
    const loc = win.location || { href: "", pathname: "", hostname: "" };
    const cleanHref = String(loc.href || "").split("?")[0].split("#")[0];

    // Direct video / photo URL in address bar
    if (/\/(?:video|photo)\/\d{8,24}/i.test(loc.pathname || "")) {
      return {
        ok: true,
        platform: "tiktok",
        kind: "media",
        url: cleanHref,
        confidence: "url"
      };
    }

    const active = selectActiveVideo(doc, win);
    if (!active) {
      return {
        ok: false,
        ambiguous: true,
        platform: "tiktok",
        reason: "No visible playing TikTok video detected on screen."
      };
    }

    const container = findPostContainer(active.video, [
      "article",
      '[data-e2e="recommend-list-item-container"]',
      '[data-e2e="browse-video"]',
      '[data-e2e="feed-video"]'
    ]);

    // 1. Canonical permalink anchor inside active post container
    if (container && container.querySelector) {
      const link = container.querySelector('a[href*="/video/"], a[href*="/photo/"]');
      const href = link?.href || link?.getAttribute?.("href") || "";
      const match = href.match(/(?:https?:\/\/(?:www\.|m\.)?tiktok\.com)?(\/@[^/?#]+\/(?:video|photo)\/\d{8,24}|\/(?:video|photo)\/\d{8,24})/i);
      if (match) {
        return {
          ok: true,
          platform: "tiktok",
          kind: "media",
          url: `https://www.tiktok.com${match[1]}`,
          confidence: "container_link"
        };
      }
    }

    // 2. xgplayer wrapper DOM ID (`xgwrapper-0-<19_DIGIT_VIDEO_ID>`) inside active video subtree/ancestors
    let vidId = null;
    let node = active.video;
    for (let i = 0; i < 8 && node && !vidId; i++) {
      const idAttr = String(node.id || "");
      const m = idAttr.match(/xgwrapper-\d+-(\d{15,24})/i) || idAttr.match(/(?:video|item)[_-]?(\d{15,24})/i);
      if (m) vidId = m[1];
      if (!vidId && node.getAttribute) {
        const did = node.getAttribute("data-item-id") || node.getAttribute("data-video-id") || "";
        if (/^\d{15,24}$/.test(did)) vidId = did;
      }
      node = node.parentElement;
    }
    if (!vidId && container && container.querySelector) {
      const xg = container.querySelector('[id^="xgwrapper-"]');
      const m = String(xg?.id || "").match(/xgwrapper-\d+-(\d{15,24})/i);
      if (m) vidId = m[1];
    }

    if (vidId) {
      let author = "_";
      if (container && container.querySelector) {
        const authorEl =
          container.querySelector('[data-e2e="video-author-uniqueid"]') ||
          container.querySelector('a[href^="/@"]');
        if (authorEl) {
          const href = authorEl.getAttribute?.("href") || "";
          const am = href.match(/\/@([a-zA-Z0-9._-]+)/);
          const txt = String(authorEl.textContent || "").trim().replace(/^@/, "");
          if (am && am[1]) author = am[1];
          else if (/^[a-zA-Z0-9._-]+$/.test(txt)) author = txt;
        }
      }
      return {
        ok: true,
        platform: "tiktok",
        kind: "media",
        url: `https://www.tiktok.com/@${author}/video/${vidId}`,
        confidence: "dom_id"
      };
    }

    // 3. Canonical <link rel="canonical"> ONLY when it contains a real video ID
    const canon = doc.querySelector?.('link[rel="canonical"]')?.getAttribute?.("href") || "";
    if (/\/(?:video|photo)\/\d{8,24}/i.test(canon)) {
      return {
        ok: true,
        platform: "tiktok",
        kind: "media",
        url: canon.split("?")[0],
        confidence: "canonical"
      };
    }

    // 4. Validated active playing HTTP(S) media stream URL (never blob:)
    const directSrc = extractValidatedMediaSrc(active.video);
    if (directSrc) {
      return {
        ok: true,
        platform: "tiktok",
        kind: "download",
        url: directSrc,
        confidence: "active_stream"
      };
    }

    // 5. Never forward bare tiktok.com homepage; instruct user to use Share -> Copy Link
    return {
      ok: false,
      ambiguous: true,
      platform: "tiktok",
      reason: "Could not confirm the exact video URL on this scrolling feed. Tap Share -> Copy Link on the video to download accurately."
    };
  }

  function resolveInstagramSnapshot(doc, win) {
    const loc = win.location || { href: "", pathname: "", hostname: "" };
    const path = String(loc.pathname || "");

    // 1. Direct Reel / Post shortcode in URL (/reels/<CODE>/, /reel/<CODE>/, /p/<CODE>/)
    const urlMatch = path.match(/^\/(reels?|p)\/([A-Za-z0-9_-]{5,32})(?:\/|$)/i);
    if (urlMatch) {
      const seg = urlMatch[1].toLowerCase().startsWith("reel") ? "reel" : "p";
      return {
        ok: true,
        platform: "instagram",
        kind: "media",
        url: `https://www.instagram.com/${seg}/${urlMatch[2]}/`,
        shortcode: urlMatch[2],
        confidence: "url"
      };
    }

    // 2. Feed / Explore / Profile: lock strictly to the single centered visible playing <video>
    const active = selectActiveVideo(doc, win);
    if (!active || active.ratio < 0.5) {
      return {
        ok: false,
        ambiguous: true,
        platform: "instagram",
        reason: "Scroll directly onto a single visible Instagram Reel before downloading."
      };
    }

    const container = findPostContainer(active.video, ["article", '[role="presentation"]']);
    if (container && container.querySelector) {
      const links = Array.from(container.querySelectorAll('a[href*="/reel/"], a[href*="/reels/"], a[href*="/p/"]'));
      for (const a of links) {
        const href = a.getAttribute?.("href") || a.href || "";
        const m = href.match(/\/(reels?|p)\/([A-Za-z0-9_-]{5,32})(?:\/|\?|$)/i);
        if (m) {
          const seg = m[1].toLowerCase().startsWith("reel") ? "reel" : "p";
          return {
            ok: true,
            platform: "instagram",
            kind: "media",
            url: `https://www.instagram.com/${seg}/${m[2]}/`,
            shortcode: m[2],
            confidence: "container_link"
          };
        }
      }
    }

    const directSrc = extractValidatedMediaSrc(active.video);
    if (directSrc) {
      return {
        ok: true,
        platform: "instagram",
        kind: "download",
        url: directSrc,
        confidence: "active_stream"
      };
    }

    return {
      ok: false,
      ambiguous: true,
      platform: "instagram",
      reason: "Could not uniquely identify the current reel. Open the reel directly or copy its link from Share."
    };
  }

  function resolveSnapshot(doc = globalScope.document, win = globalScope) {
    const host = normalizeHost(win?.location?.hostname);
    if (host === "tiktok.com" || host.endsWith(".tiktok.com")) {
      return resolveTikTokSnapshot(doc, win);
    }
    if (host === "instagram.com" || host.endsWith(".instagram.com")) {
      return resolveInstagramSnapshot(doc, win);
    }
    const active = selectActiveVideo(doc, win);
    if (active) {
      const directSrc = extractValidatedMediaSrc(active.video);
      if (directSrc) {
        return {
          ok: true,
          platform: "generic",
          kind: "download",
          url: directSrc,
          confidence: "active_stream"
        };
      }
    }
    return {
      ok: false,
      ambiguous: true,
      platform: "generic",
      reason: "No active playing video detected."
    };
  }

  // Track scroll/SPA generation so adapters invalidate stale cached badges immediately.
  let generation = 0;
  function bumpGeneration() {
    generation++;
    if (typeof globalScope.dispatchEvent === "function" && typeof globalScope.CustomEvent === "function") {
      try {
        globalScope.dispatchEvent(new globalScope.CustomEvent("pakdm-media-invalidated", { detail: { generation } }));
      } catch (_) {}
    }
  }

  if (globalScope.addEventListener) {
    let scrollTimer = null;
    globalScope.addEventListener("scroll", () => {
      if (scrollTimer) clearTimeout(scrollTimer);
      scrollTimer = setTimeout(bumpGeneration, 160);
    }, { passive: true, capture: true });
    globalScope.addEventListener("popstate", bumpGeneration);
  }

  if (globalScope.history && typeof globalScope.history.pushState === "function") {
    const origPush = globalScope.history.pushState;
    globalScope.history.pushState = function(...args) {
      const r = origPush.apply(this, args);
      bumpGeneration();
      return r;
    };
    const origReplace = globalScope.history.replaceState;
    if (typeof origReplace === "function") {
      globalScope.history.replaceState = function(...args) {
        const r = origReplace.apply(this, args);
        bumpGeneration();
        return r;
      };
    }
  }

  globalScope.__pakdmActiveMedia = {
    resolveSnapshot,
    resolveTikTokSnapshot,
    resolveInstagramSnapshot,
    selectActiveVideo,
    getGeneration: () => generation
  };
})(typeof window !== "undefined" ? window : globalThis);
