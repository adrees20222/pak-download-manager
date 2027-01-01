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

  console.log("ALL EXTENSION MEDIA CONTRACT TESTS PASSED!");
}

run().catch((err) => {
  console.error(err);
  process.exit(1);
});
