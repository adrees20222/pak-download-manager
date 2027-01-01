/**
 * PakDM Main-World Media Stream & Shadow DOM Hook (`world: "MAIN"`).
 * Runs at `document_start` across all frames (including cross-origin iframes)
 * to capture media URLs loaded via fetch, XHR, HTMLMediaElement.src, and
 * closed/open Shadow DOM video elements.
 */
(() => {
  if (window.__pakdmPageHookLoaded) return;
  window.__pakdmPageHookLoaded = true;

  const reported = new Set();
  const MEDIA_RE =
    /\.(m3u8|mpd|mp4|webm|m4v|mov)(\?|#|$)|videoplayback|\/hls\/|\/manifest(\.|\/|\?|$)/i;
  const IGNORE_RE =
    /\.(ts|m4s|cmfv|cmfa|aac|vtt|srt|jpg|jpeg|png|webp|gif|css|js)(\?|#|$)/i;
  const BYTE_RANGE_RE = /[?&](bytestart|byteend|range)=/i;

  function report(raw) {
    try {
      if (!raw || typeof raw !== "string") return;
      const s = raw.trim();
      if (!s || s.startsWith("blob:") || s.startsWith("data:")) return;
      const abs = new URL(s, location.href).toString();
      if (!abs.startsWith("http://") && !abs.startsWith("https://")) return;
      if (BYTE_RANGE_RE.test(abs)) return;
      if (IGNORE_RE.test(abs) && !MEDIA_RE.test(abs)) return;
      if (!MEDIA_RE.test(abs)) return;
      if (reported.has(abs)) return;
      reported.add(abs);
      if (reported.size > 200) {
        const oldest = reported.values().next().value;
        reported.delete(oldest);
      }
      window.postMessage(
        {
          __pakdmMainHook: true,
          url: abs,
          referer: location.href,
          title: document.title || "",
        },
        "*"
      );
    } catch (_) {}
  }

  // 1. Hook window.fetch
  try {
    const origFetch = window.fetch;
    if (typeof origFetch === "function") {
      window.fetch = function (input) {
        try {
          const u = typeof input === "string" ? input : input && input.url;
          if (u) report(u);
        } catch (_) {}
        return origFetch.apply(this, arguments);
      };
    }
  } catch (_) {}

  // 2. Hook XMLHttpRequest.prototype.open
  try {
    const origOpen = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = function (_method, url) {
      try {
        if (url) report(String(url));
      } catch (_) {}
      return origOpen.apply(this, arguments);
    };
  } catch (_) {}

  // 3. Hook HTMLMediaElement.prototype.src
  try {
    const desc = Object.getOwnPropertyDescriptor(
      HTMLMediaElement.prototype,
      "src"
    );
    if (desc && desc.set) {
      Object.defineProperty(HTMLMediaElement.prototype, "src", {
        configurable: true,
        enumerable: desc.enumerable,
        get: desc.get,
        set: function (v) {
          try {
            report(String(v));
          } catch (_) {}
          return desc.set.call(this, v);
        },
      });
    }
  } catch (_) {}

  // 4. Hook Element.prototype.attachShadow to detect videos inside closed Shadow DOM
  try {
    const origAttachShadow = Element.prototype.attachShadow;
    if (typeof origAttachShadow === "function") {
      Element.prototype.attachShadow = function (init) {
        const sr = origAttachShadow.apply(this, arguments);
        try {
          const scanShadow = () => {
            try {
              sr.querySelectorAll("video, source, audio").forEach((el) => {
                const s = el.currentSrc || el.src || el.getAttribute("src");
                if (s) report(s);
              });
            } catch (_) {}
          };
          sr.addEventListener(
            "play",
            (e) => {
              const t = e.target;
              if (t && (t.currentSrc || t.src)) report(t.currentSrc || t.src);
            },
            true
          );
          sr.addEventListener(
            "loadedmetadata",
            (e) => {
              const t = e.target;
              if (t && (t.currentSrc || t.src)) report(t.currentSrc || t.src);
            },
            true
          );
          setTimeout(scanShadow, 400);
        } catch (_) {}
        return sr;
      };
    }
  } catch (_) {}

  // 5. Document-level media listeners
  document.addEventListener(
    "play",
    (e) => {
      const t = e.target;
      if (t && (t.currentSrc || t.src)) report(t.currentSrc || t.src);
    },
    true
  );
  document.addEventListener(
    "loadedmetadata",
    (e) => {
      const t = e.target;
      if (t && (t.currentSrc || t.src)) report(t.currentSrc || t.src);
    },
    true
  );
})();
