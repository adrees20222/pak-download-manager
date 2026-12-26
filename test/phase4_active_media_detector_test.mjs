import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

const detectorSrc = fs.readFileSync(
  path.resolve("extension/active_media_detector.js"),
  "utf8"
);

function makeElement({
  tag = "DIV",
  id = "",
  attrs = {},
  textContent = "",
  rect = { left: 0, top: 0, right: 400, bottom: 600, width: 400, height: 600 },
  paused = false,
  ended = false,
  readyState = 4,
  currentSrc = "",
  children = [],
  parentElement = null,
  matchesList = []
} = {}) {
  const el = {
    tagName: tag.toUpperCase(),
    id,
    attrs,
    href: attrs.href || "",
    textContent,
    paused,
    ended,
    readyState,
    currentSrc,
    src: currentSrc,
    children,
    parentElement,
    getBoundingClientRect: () => rect,
    getAttribute: (k) => attrs[k] ?? null,
    matches: (sel) =>
      matchesList.includes(sel) ||
      sel.toLowerCase() === tag.toLowerCase(),
    querySelectorAll(sel) {
      const parts = sel.split(",").map((s) => s.trim());
      const out = [];
      const walk = (n) => {
        for (const c of n.children || []) {
          if (parts.some((p) => matchSimple(c, p))) out.push(c);
          walk(c);
        }
      };
      walk(this);
      return out;
    },
    querySelector(sel) {
      return this.querySelectorAll(sel)[0] || null;
    }
  };
  for (const c of children) c.parentElement = el;
  return el;
}

function matchSimple(el, sel) {
  if (sel === "video") return el.tagName === "VIDEO";
  if (sel === "article") return el.tagName === "ARTICLE";
  if (sel === 'a[href*="/video/"]')
    return el.tagName === "A" && String(el.attrs.href || "").includes("/video/");
  if (sel === 'a[href*="/photo/"]')
    return el.tagName === "A" && String(el.attrs.href || "").includes("/photo/");
  if (sel === 'a[href*="/reel/"]')
    return el.tagName === "A" && String(el.attrs.href || "").includes("/reel/");
  if (sel === 'a[href*="/reels/"]')
    return el.tagName === "A" && String(el.attrs.href || "").includes("/reels/");
  if (sel === 'a[href*="/p/"]')
    return el.tagName === "A" && String(el.attrs.href || "").includes("/p/");
  if (sel === '[id^="xgwrapper-"]') return String(el.id || "").startsWith("xgwrapper-");
  if (sel === '[data-e2e="video-author-uniqueid"]')
    return el.attrs["data-e2e"] === "video-author-uniqueid";
  if (sel === 'a[href^="/@"]')
    return el.tagName === "A" && String(el.attrs.href || "").startsWith("/@");
  if (sel === 'link[rel="canonical"]')
    return el.tagName === "LINK" && el.attrs.rel === "canonical";
  return false;
}

function createEnv(location, bodyChildren = []) {
  const body = makeElement({ tag: "BODY", children: bodyChildren });
  const doc = {
    querySelectorAll: (s) => body.querySelectorAll(s),
    querySelector: (s) => body.querySelector(s)
  };
  const win = {
    location,
    innerWidth: 1280,
    innerHeight: 800,
    document: doc,
    history: { pushState() {}, replaceState() {} },
    addEventListener() {}
  };
  vm.runInNewContext(detectorSrc, win);
  return { win, doc, api: win.__pakdmActiveMedia };
}

// 1. 30 TikTok scrolling feed transitions while address bar stays bare `https://www.tiktok.com/`
for (let i = 0; i < 30; i++) {
  const prevId = `7480000000000000${String(100 + i).padStart(3, "0")}`;
  const curId = `7480000000000000${String(200 + i).padStart(3, "0")}`;
  const nextId = `7480000000000000${String(300 + i).padStart(3, "0")}`;

  const prevCard = makeElement({
    tag: "ARTICLE",
    children: [
      makeElement({
        tag: "DIV",
        id: `xgwrapper-0-${prevId}`,
        children: [
          makeElement({
            tag: "VIDEO",
            paused: true,
            rect: { left: 300, top: -750, right: 700, bottom: -50, width: 400, height: 700 }
          })
        ]
      })
    ]
  });

  const curVideo = makeElement({
    tag: "VIDEO",
    paused: false,
    rect: { left: 300, top: 50, right: 700, bottom: 750, width: 400, height: 700 }
  });
  const curChildren = [
    makeElement({
      tag: "SPAN",
      attrs: { "data-e2e": "video-author-uniqueid" },
      textContent: `creator_${i}`
    }),
    i % 2 === 0
      ? makeElement({ tag: "DIV", id: `xgwrapper-0-${curId}`, children: [curVideo] })
      : makeElement({
          tag: "DIV",
          children: [
            curVideo,
            makeElement({ tag: "A", attrs: { href: `/@creator_${i}/video/${curId}` } })
          ]
        })
  ];
  const curCard = makeElement({ tag: "ARTICLE", children: curChildren });

  const nextCard = makeElement({
    tag: "ARTICLE",
    children: [
      makeElement({
        tag: "DIV",
        id: `xgwrapper-0-${nextId}`,
        children: [
          makeElement({
            tag: "VIDEO",
            paused: true,
            rect: { left: 300, top: 820, right: 700, bottom: 1520, width: 400, height: 700 }
          })
        ]
      })
    ]
  });

  const { api } = createEnv(
    { href: "https://www.tiktok.com/", pathname: "/", hostname: "www.tiktok.com" },
    [prevCard, curCard, nextCard]
  );
  const snap = api.resolveSnapshot();
  assert.equal(snap.ok, true);
  assert.equal(snap.url, `https://www.tiktok.com/@creator_${i}/video/${curId}`);
}
console.log("[PASS] 30 TikTok scroll transitions resolved exact active video while URL stayed tiktok.com/");

// 2. Ambiguous TikTok feed card (no link, no xgwrapper ID, blob src) NEVER forwards bare homepage
{
  const ambiguousCard = makeElement({
    tag: "ARTICLE",
    children: [
      makeElement({
        tag: "VIDEO",
        paused: false,
        currentSrc: "blob:https://www.tiktok.com/abc-123",
        rect: { left: 300, top: 50, right: 700, bottom: 750, width: 400, height: 700 }
      })
    ]
  });
  const { api } = createEnv(
    { href: "https://www.tiktok.com/", pathname: "/", hostname: "www.tiktok.com" },
    [ambiguousCard]
  );
  const snap = api.resolveSnapshot();
  assert.equal(snap.ok, false);
  assert.equal(snap.ambiguous, true);
  assert.notEqual(snap.url, "https://www.tiktok.com/");
}
console.log("[PASS] Ambiguous TikTok feed card refuses bare homepage and returns safe manual fallback");

// 3. 25 Instagram Reels scroll transitions: ignores offscreen/preloaded reels and locks to single active reel
for (let i = 0; i < 25; i++) {
  const code = `C9REEL${String(i).padStart(4, "0")}`;
  const prevReel = makeElement({
    tag: "ARTICLE",
    children: [
      makeElement({ tag: "A", attrs: { href: `/reel/PREV_${i}/` } }),
      makeElement({
        tag: "VIDEO",
        paused: true,
        rect: { left: 300, top: -760, right: 700, bottom: -60, width: 400, height: 700 }
      })
    ]
  });
  const activeReel = makeElement({
    tag: "ARTICLE",
    children: [
      makeElement({ tag: "A", attrs: { href: `/reel/${code}/` } }),
      makeElement({
        tag: "VIDEO",
        paused: false,
        rect: { left: 300, top: 40, right: 700, bottom: 740, width: 400, height: 700 }
      })
    ]
  });
  const preloadedNext = makeElement({
    tag: "ARTICLE",
    children: [
      makeElement({ tag: "A", attrs: { href: `/reel/NEXT_${i}/` } }),
      makeElement({
        tag: "VIDEO",
        paused: true,
        rect: { left: 300, top: 820, right: 700, bottom: 1520, width: 400, height: 700 }
      })
    ]
  });

  const isUrlMode = i % 2 === 0;
  const { api } = createEnv(
    isUrlMode
      ? { href: `https://www.instagram.com/reels/${code}/`, pathname: `/reels/${code}/`, hostname: "www.instagram.com" }
      : { href: "https://www.instagram.com/", pathname: "/", hostname: "www.instagram.com" },
    [prevReel, activeReel, preloadedNext]
  );
  const snap = api.resolveSnapshot();
  assert.equal(snap.ok, true);
  assert.equal(snap.url, `https://www.instagram.com/reel/${code}/`);
  assert.equal(snap.shortcode, code);
}
console.log("[PASS] 25 Instagram Reels scroll transitions locked strictly to single active reel");

console.log("ALL PHASE 4 ACTIVE MEDIA DETECTOR TESTS (56 CASES) PASSED!");
