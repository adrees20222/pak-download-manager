import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

const bgSource = fs.readFileSync(path.resolve("extension/background.js"), "utf8");

function createMediaEnv() {
  let onMessage = null;
  const nativeSent = [];
  const badgeTexts = {};
  const ctx = vm.createContext({
    chrome: {
      runtime: {
        id: "pakdm_media_contract_test",
        getManifest: () => ({ version: "1.7.4" }),
        onInstalled: { addListener() {} },
        onStartup: { addListener() {} },
        onMessage: { addListener(fn) { onMessage = fn; } },
        sendNativeMessage(_h, env, cb) {
          nativeSent.push(env);
          cb({ ok: true, protocolVersion: 3, status: "PENDING_CAPTURE", captureId: "cap_1" });
        },
      },
      storage: {
        local: {
          get(_d, cb) { cb && cb({}); return Promise.resolve({}); },
          set() { return Promise.resolve(); },
        },
        onChanged: { addListener() {} },
      },
      tabs: { onRemoved: { addListener() {} }, onUpdated: { addListener() {} } },
      contextMenus: { removeAll(cb) { cb && cb(); }, create() {}, onClicked: { addListener() {} } },
      alarms: { create() {}, onAlarm: { addListener() {} } },
      downloads: { onCreated: { addListener() {} } },
      action: {
        setBadgeText({ tabId, text }) { badgeTexts[tabId] = text; },
        setBadgeBackgroundColor() {},
      },
      cookies: { getAll: async () => [] },
    },
    navigator: { userAgent: "TestBrowser/1.0" },
    crypto: globalThis.crypto,
    URL,
    setTimeout,
    clearTimeout,
    Date,
    console,
  });
  vm.runInContext(bgSource, ctx);
  return { ctx, onMessage, nativeSent, badgeTexts };
}

async function run() {
  const { ctx, onMessage, nativeSent, badgeTexts } = createMediaEnv();

  // 1. 97 KB HLS .ts chunk -> MUST be hidden (never labeled Video (MP4))
  const tsChunk = ctx.classifyMediaResponse(
    "https://cdn.example.org/hls/204612177-0.ts",
    [
      { name: "Content-Type", value: "video/mp2t" },
      { name: "Content-Length", value: "99328" },
    ]
  );
  assert.equal(tsChunk, null, "97 KB HLS .ts chunk must be filtered out");
  console.log("[PASS] 97 KB HLS .ts segment is filtered out");

  // 2. Genuine standalone .ts file (50 MB) -> MUST be kept and labeled Video (TS)
  const standaloneTs = ctx.classifyMediaResponse(
    "https://cdn.example.org/recordings/broadcast_movie.ts",
    [
      { name: "Content-Type", value: "video/mp2t" },
      { name: "Content-Length", value: String(50 * 1024 * 1024) },
    ]
  );
  assert.ok(standaloneTs, "Standalone 50 MB .ts file must be kept");
  assert.equal(standaloneTs.ext, "ts");
  assert.equal(standaloneTs.kindLabel, "Video (TS)");
  console.log("[PASS] Genuine standalone .ts file kept with accurate Video (TS) label");

  // 3. 2 KB HLS manifest -> size MUST be null (never 2048)
  const hlsManifest = ctx.classifyMediaResponse(
    "https://cdn.example.org/hls/720p/index.m3u8",
    [
      { name: "Content-Type", value: "application/vnd.apple.mpegurl" },
      { name: "Content-Length", value: "2048" },
    ]
  );
  assert.ok(hlsManifest);
  assert.equal(hlsManifest.ext, "m3u8");
  assert.equal(hlsManifest.kindLabel, "HLS (.m3u8)");
  assert.equal(hlsManifest.qualityLabel, "720p HD");
  assert.equal(hlsManifest.size, null, "Manifest size (2 KB) must not be reported as video size");
  console.log("[PASS] 2 KB HLS manifest hides fake manifest size & detects 720p HD");

  // 4. Facebook/DASH byte-range chunk -> MUST be filtered out
  const fbChunk = ctx.classifyMediaResponse(
    "https://video.xx.fbcdn.net/v/t42.1790-2/AQM-chunk.mp4?bytestart=0&byteend=304128",
    [
      { name: "Content-Type", value: "video/mp4" },
      { name: "Content-Length", value: "304128" },
    ]
  );
  assert.equal(fbChunk, null, "Byte-range DASH chunks must be filtered out");
  console.log("[PASS] Facebook/DASH byte-range chunk filtered out");

  // 5. reportSniffedMedia normalizes kindLabel, size, title & distinct qualities + badge count matches
  onMessage(
    {
      action: "reportSniffedMedia",
      url: "https://cdn.example.org/hls/720p/index.m3u8?sig=a",
      title: "Sample Documentary",
    },
    { tab: { id: 7, url: "https://watch.example.org/doc", title: "Sample Documentary" }, frameId: 0 },
    () => {}
  );
  onMessage(
    {
      action: "reportSniffedMedia",
      url: "https://cdn.example.org/hls/1080p/index.m3u8?sig=b",
      title: "Sample Documentary",
    },
    { tab: { id: 7, url: "https://watch.example.org/doc", title: "Sample Documentary" }, frameId: 0 },
    () => {}
  );
  // Duplicate path with different cache-buster should deduplicate cleanly
  onMessage(
    {
      action: "reportSniffedMedia",
      url: "https://cdn.example.org/hls/1080p/index.m3u8?sig=c",
      title: "Sample Documentary",
    },
    { tab: { id: 7, url: "https://watch.example.org/doc", title: "Sample Documentary" }, frameId: 0 },
    () => {}
  );

  let mediaResp = null;
  onMessage({ action: "getSniffedMedia", tabId: 7 }, { tab: { id: 7 } }, (r) => {
    mediaResp = r;
  });
  assert.equal(mediaResp.items.length, 2, "Distinct 720p & 1080p kept; duplicate path deduplicated");
  assert.equal(badgeTexts[7], "2", "Badge count must match filtered menu count");
  for (const it of mediaResp.items) {
    assert.equal(it.kindLabel, "HLS (.m3u8)");
    assert.equal(it.size, null);
    assert.equal(it.title, "Sample Documentary");
    assert.ok(it.qualityLabel === "720p HD" || it.qualityLabel === "1080p HD");
  }
  console.log("[PASS] reportSniffedMedia normalizes kindLabel, size, quality, title & badge count");

  // 6. downloadSniffed forwards pageTitle to native RPC
  await new Promise((resolve) => {
    onMessage(
      {
        action: "downloadSniffed",
        item: mediaResp.items[0],
        tabUrl: "https://watch.example.org/doc",
      },
      { tab: { id: 7, url: "https://watch.example.org/doc", title: "Sample Documentary" } },
      resolve
    );
  });
  const lastRpc = nativeSent[nativeSent.length - 1];
  assert.equal(lastRpc.action, "enqueueDownload");
  assert.equal(lastRpc.payload.pageTitle, "Sample Documentary");
  console.log("[PASS] downloadSniffed forwards sanitized pageTitle to desktop RPC");

  // 7. 26 MP4 reports cap cleanly to MAX_VISIBLE_MEDIA (6), matching badge count
  for (let i = 1; i <= 26; i++) {
    onMessage(
      { action: "reportSniffedMedia", url: `https://media.example.org/clip${i}.mp4`, title: `Clip ${i}` },
      { tab: { id: 8, url: "https://watch.example.org/feed" }, frameId: 0 },
      () => {}
    );
  }
  let capResp = null;
  onMessage({ action: "getSniffedMedia", tabId: 8 }, { tab: { id: 8 } }, (r) => { capResp = r; });
  assert.equal(capResp.items.length, 6, "Menu list must cap cleanly to 6 items");
  assert.equal(badgeTexts[8], "6", "Badge count must match capped menu count");
  console.log("[PASS] 26 MP4 reports cap cleanly to 6 items matching badge");

  // 8. Same path with ?quality=720 (frame 1) & ?quality=1080 (frame 2) stay distinct
  onMessage(
    { action: "reportSniffedMedia", url: "https://media.example.org/video/index.m3u8?quality=720", title: "720" },
    { tab: { id: 9, url: "https://watch.example.org/demo" }, frameId: 1 },
    () => {}
  );
  onMessage(
    { action: "reportSniffedMedia", url: "https://media.example.org/video/index.m3u8?quality=1080", title: "1080" },
    { tab: { id: 9, url: "https://watch.example.org/demo" }, frameId: 2 },
    () => {}
  );
  let qResp = null;
  onMessage({ action: "getSniffedMedia", tabId: 9 }, { tab: { id: 9 } }, (r) => { qResp = r; });
  assert.equal(qResp.items.length, 2, "Distinct quality query variants across frames must be preserved");
  const qLabels = Array.from(qResp.items.map((x) => x.qualityLabel)).sort();
  assert.equal(qLabels.join(","), "1080p HD,720p HD", "Query quality params must produce distinct quality labels");
  console.log("[PASS] Same-path quality query variants across frames preserved with accurate quality labels");

  // 9. Standalone short.ts (1 MB) & game-1.ts (50 MB) kept; live/00452.ts & partial Content-Range hidden
  assert.equal(
    ctx.classifyMediaResponse("https://media.example.org/short.ts", [
      { name: "Content-Type", value: "video/mp2t" },
      { name: "Content-Length", value: String(1048576) },
    ])?.kindLabel,
    "Video (TS)"
  );
  assert.equal(
    ctx.classifyMediaResponse("https://media.example.org/game-1.ts", [
      { name: "Content-Type", value: "video/mp2t" },
      { name: "Content-Length", value: String(52428800) },
    ])?.kindLabel,
    "Video (TS)"
  );
  assert.equal(
    ctx.classifyMediaResponse("https://media.example.org/live/00452.ts", [
      { name: "Content-Type", value: "video/mp2t" },
      { name: "Content-Length", value: String(4028000) },
    ]),
    null
  );
  assert.equal(
    ctx.classifyMediaResponse("https://media.example.org/stream/sample.mp4", [
      { name: "Content-Type", value: "video/mp4" },
      { name: "Content-Length", value: "900000" },
      { name: "Content-Range", value: "bytes 0-899999/22000000" },
    ]),
    null
  );
  console.log("[PASS] Standalone .ts kept; live numeric .ts & partial Content-Range MP4 hidden");

  // 10. Rejected partial MP4 cannot be re-injected by URL-only page_hook reportSniffedMedia
  ctx.markRejectedMedia(10, "https://media.example.org/stream/chunked.mp4", 0);
  onMessage(
    { action: "reportSniffedMedia", url: "https://media.example.org/stream/chunked.mp4", title: "Chunked" },
    { tab: { id: 10, url: "https://watch.example.org/demo" }, frameId: 0 },
    () => {}
  );
  let rejResp = null;
  onMessage({ action: "getSniffedMedia", tabId: 10 }, { tab: { id: 10 } }, (r) => { rejResp = r; });
  assert.equal(rejResp.items.length, 0, "Rejected partial MP4 must stay excluded from media menu");
  console.log("[PASS] Rejected partial MP4 stays excluded when page_hook re-reports URL");

  // 11. Previous-Reel stale cache isolation via pageUrl filter and clearTabMedia
  onMessage(
    {
      action: "reportSniffedMedia",
      url: "https://media.example.org/reel-a.mp4",
      pageUrl: "https://www.facebook.com/reel/111111",
      title: "Reel A",
    },
    { tab: { id: 11, url: "https://www.facebook.com/reel/111111" }, frameId: 0 },
    () => {}
  );
  let reelBResp = null;
  onMessage(
    { action: "getSniffedMedia", tabId: 11, pageUrl: "https://www.facebook.com/reel/222222" },
    { tab: { id: 11, url: "https://www.facebook.com/reel/222222" } },
    (r) => { reelBResp = r; }
  );
  assert.equal(reelBResp.items.length, 0, "Reel A stream must not leak into Reel B");
  onMessage({ action: "clearTabMedia", tabId: 11 }, { tab: { id: 11 } }, () => {});
  let clearedResp = null;
  onMessage({ action: "getSniffedMedia", tabId: 11 }, { tab: { id: 11 } }, (r) => { clearedResp = r; });
  assert.equal(clearedResp.items.length, 0, "clearTabMedia must empty stale tab cache");
  console.log("[PASS] SPA pageUrl filtering and clearTabMedia isolate previous-Reel streams");

  // 12. player_button.js enclosing post permalink resolver (Facebook, X, Reddit)
  const playerSrc = fs.readFileSync(path.resolve("extension/player_button.js"), "utf8");
  function loadPlayerHelpers(href) {
    const u = new URL(href);
    const pCtx = {
      console,
      URL,
      Set,
      Array,
      Date,
      Math,
      RegExp,
      String,
      Number,
      Boolean,
      setTimeout: () => 0,
      setInterval: () => 0,
      location: { href: u.toString(), hostname: u.hostname, pathname: u.pathname },
      document: {
        title: "Feed",
        querySelectorAll: () => [],
        addEventListener: () => {},
        createElement: () => ({ addEventListener: () => {}, style: {}, appendChild: () => {}, getBoundingClientRect: () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 }) }),
        documentElement: { appendChild: () => {} },
      },
      window: {
        innerWidth: 1280,
        innerHeight: 800,
        addEventListener: () => {},
      },
      chrome: {
        runtime: { id: "pakdm-test", getManifest: () => ({ manifest_version: 3 }), sendMessage: () => {} },
        storage: { local: { get: () => {}, set: () => {} } },
      },
    };
    pCtx.window.window = pCtx.window;
    vm.runInNewContext(playerSrc, pCtx);
    return pCtx.window.__pakdmPlayerHelpers;
  }

  const fbH = loadPlayerHelpers("https://www.facebook.com/");
  assert.equal(fbH.isBareSocialFeedUrl("https://www.facebook.com/"), true);
  assert.equal(fbH.isBareSocialFeedUrl("https://www.facebook.com/reel/987654321"), false);
  const fakeFbVideo = {
    closest: () => ({
      querySelectorAll: () => [
        { getAttribute: () => "https://www.facebook.com/reel/987654321?__cft__[0]=abc&__tn__=xyz" },
      ],
    }),
  };
  assert.equal(
    fbH.resolveEnclosingPostPermalink(fakeFbVideo),
    "https://www.facebook.com/reel/987654321",
    "Facebook feed card must resolve clean Reel permalink"
  );
  const ambiguousFbVideo = {
    closest: () => ({
      querySelectorAll: () => [
        { getAttribute: () => "https://www.facebook.com/reel/111111" },
        { getAttribute: () => "https://www.facebook.com/reel/222222" },
      ],
    }),
  };
  assert.equal(
    fbH.resolveEnclosingPostPermalink(ambiguousFbVideo),
    null,
    "Ambiguous card with two conflicting post links must return null"
  );

  const xH = loadPlayerHelpers("https://x.com/home");
  assert.equal(xH.isBareSocialFeedUrl("https://x.com/home"), true);
  const fakeXVideo = {
    closest: () => ({
      querySelectorAll: () => [
        { getAttribute: () => "/creator/status/1900123456789?ref=twsrc" },
      ],
    }),
  };
  assert.equal(
    xH.resolveEnclosingPostPermalink(fakeXVideo),
    "https://x.com/creator/status/1900123456789"
  );

  const redditH = loadPlayerHelpers("https://www.reddit.com/r/flutter/");
  assert.equal(redditH.isBareSocialFeedUrl("https://www.reddit.com/r/flutter/"), true);
  const fakeRedditVideo = {
    closest: () => ({
      querySelectorAll: () => [
        { getAttribute: () => "/r/flutter/comments/abc123/demo_post/?utm_source=share" },
      ],
    }),
  };
  assert.equal(
    redditH.resolveEnclosingPostPermalink(fakeRedditVideo),
    "https://www.reddit.com/r/flutter/comments/abc123/demo_post/"
  );
  console.log("[PASS] Enclosing feed post permalink resolver verified for Facebook, X and Reddit");

  console.log("ALL EXTENSION MEDIA CONTRACT TESTS PASSED!");
}

run().catch((err) => {
  console.error(err);
  process.exit(1);
});
