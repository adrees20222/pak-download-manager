import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

const bgSource = fs.readFileSync(
  path.resolve("extension/background.js"),
  "utf8"
);

function createReconnectEnv({ desktopUpRef }) {
  const storageData = {};
  const listeners = { onAlarm: [], onStartup: [], onCreated: [], onMessage: [] };
  const calls = { statusChecks: 0, configSyncs: 0, resumed: [], paused: [] };
  const downloads = {};

  const chromeMock = {
    runtime: {
      id: "devdebugstoreextaaaaaaaaaaaaaaaa",
      lastError: null,
      getManifest: () => ({ version: "1.6.2" }),
      sendNativeMessage: (host, env, cb) => {
        if (env.action === "status") {
          calls.statusChecks++;
          queueMicrotask(() =>
            cb(
              desktopUpRef.up
                ? { ok: true, protocolVersion: 3, status: "APP_RUNNING", appVersion: "1.6.3-debug" }
                : { ok: false, protocolVersion: 3, status: "APP_NOT_RUNNING" }
            )
          );
          return;
        }
        if (env.action === "getConfig") {
          calls.configSyncs++;
          queueMicrotask(() =>
            cb({
              ok: true,
              config: { captureExts: ["zip", "mp4", "iso"], excludePatterns: [] }
            })
          );
          return;
        }
        if (env.action === "enqueueDownload") {
          queueMicrotask(() =>
            cb(
              desktopUpRef.up
                ? { ok: true, status: "TASK_ACCEPTED", taskId: "555" }
                : { ok: false, status: "APP_NOT_RUNNING", errorCode: "APP_NOT_RUNNING" }
            )
          );
          return;
        }
        queueMicrotask(() => cb({ ok: false, status: "APP_NOT_RUNNING" }));
      },
      onInstalled: { addListener: () => {} },
      onStartup: { addListener: (fn) => listeners.onStartup.push(fn) },
      onMessage: { addListener: (fn) => listeners.onMessage.push(fn) }
    },
    storage: {
      local: {
        get: (defaults, cb) => {
          const out = { ...defaults };
          for (const k of Object.keys(defaults)) {
            if (k in storageData) out[k] = JSON.parse(JSON.stringify(storageData[k]));
          }
          if (cb) { cb(out); return; }
          return Promise.resolve(out);
        },
        set: (obj, cb) => {
          Object.assign(storageData, JSON.parse(JSON.stringify(obj)));
          if (cb) { cb(); return; }
          return Promise.resolve();
        }
      },
      onChanged: { addListener: () => {} }
    },
    alarms: {
      create: () => {},
      clear: () => {},
      onAlarm: { addListener: (fn) => listeners.onAlarm.push(fn) }
    },
    downloads: {
      onCreated: { addListener: (fn) => listeners.onCreated.push(fn) },
      search: async ({ id }) => (downloads[id] ? [downloads[id]] : []),
      pause: async (id) => { calls.paused.push(id); if (downloads[id]) downloads[id].paused = true; },
      resume: async (id) => { calls.resumed.push(id); if (downloads[id]) downloads[id].paused = false; },
      cancel: async () => {},
      erase: async () => {}
    },
    tabs: {
      onRemoved: { addListener: () => {} },
      onUpdated: { addListener: () => {} }
    },
    contextMenus: {
      removeAll: (cb) => cb?.(),
      create: () => {},
      onClicked: { addListener: () => {} }
    },
    action: { setBadgeText: () => {}, setBadgeBackgroundColor: () => {} },
    cookies: { getAll: async () => [] }
  };

  const sandbox = {
    chrome: chromeMock,
    navigator: { userAgent: "Chrome/132.0" },
    crypto: globalThis.crypto,
    URL,
    setTimeout,
    clearTimeout,
    Date,
    console
  };
  vm.runInNewContext(bgSource, sandbox);
  return { sandbox, listeners, calls, downloads };
}

// 1. 20 desktop restart / sleep-wake reconnect cycles
{
  const desktopUpRef = { up: false };
  const { listeners, calls } = createReconnectEnv({ desktopUpRef });
  await new Promise((r) => setTimeout(r, 30));

  for (let cycle = 0; cycle < 20; cycle++) {
    desktopUpRef.up = cycle % 2 === 1;
    for (const fn of listeners.onAlarm) fn({ name: "pakdm-reconnect-watchdog" });
    await new Promise((r) => setTimeout(r, 10));
  }
  assert.ok(calls.statusChecks >= 20, `Expected >=20 status checks, got ${calls.statusChecks}`);
  assert.ok(calls.configSyncs >= 10, `Expected >=10 config syncs on reconnect, got ${calls.configSyncs}`);
  console.log(`[PASS] 20 restart/sleep-wake reconnect cycles (${calls.statusChecks} checks, ${calls.configSyncs} syncs)`);
}

// 2. Mid-capture disconnect resumes browser download cleanly (zero lost download)
{
  const desktopUpRef = { up: false };
  const { listeners, calls, downloads } = createReconnectEnv({ desktopUpRef });
  downloads[77] = {
    id: 77,
    url: "https://example.com/archive.zip?token=super_secret_token",
    filename: "archive.zip",
    fileSize: 20 * 1024 * 1024,
    state: "in_progress",
    paused: false
  };
  await listeners.onCreated[0](downloads[77]);
  assert.deepEqual(calls.paused, [77]);
  assert.deepEqual(calls.resumed, [77]);
  assert.equal(downloads[77].paused, false);
  console.log("[PASS] Mid-capture desktop disconnect safely resumed browser download");
}

// 3. Verify built Store-Equivalent Debug package isolation & zero ad-blocking
{
  const storeDbgDir = path.resolve("build/pakdm-extension-store-debug");
  const fullDbgDir = path.resolve("build/pakdm-extension-debug");
  assert.ok(fs.existsSync(storeDbgDir), "build/pakdm-extension-store-debug must exist");
  assert.ok(fs.existsSync(fullDbgDir), "build/pakdm-extension-debug must exist");

  const storeManifest = JSON.parse(fs.readFileSync(path.join(storeDbgDir, "manifest.json"), "utf8"));
  assert.equal(storeManifest.manifest_version, 3);
  assert.equal("key" in storeManifest, false);
  assert.equal(storeManifest.permissions.includes("declarativeNetRequest"), false);
  assert.equal(fs.existsSync(path.join(storeDbgDir, "site_adapters.js")), false);
  assert.ok(fs.existsSync(path.join(storeDbgDir, "active_media_detector.js")));

  const storeBg = fs.readFileSync(path.join(storeDbgDir, "background.js"), "utf8");
  assert.ok(storeBg.includes('const HOST_NAME = "com.pakdm.host.debug";'));
  assert.ok(storeBg.includes("const STORE_COMPLIANCE_MODE = true;"));
  assert.equal(storeBg.includes('const HOST_NAME = "com.pakdm.host";'), false);
  assert.equal(fs.existsSync(path.join(storeDbgDir, "guide.html")), false);

  // Verify STORE_COMPLIANCE_MODE actively refuses YouTube URLs while allowing normal URLs
  const storeCtx = {
    chrome: {
      runtime: {
        id: "store_test_id",
        getManifest: () => ({ version: "1.6.3" }),
        onInstalled: { addListener() {} },
        onStartup: { addListener() {} },
        onMessage: { addListener(fn) { storeCtx._onMsg = fn; } },
        sendNativeMessage(_h, _e, cb) { cb({ ok: true, status: "TASK_ACCEPTED", taskId: "55" }); }
      },
      storage: { local: { get(_d, cb) { cb && cb({}); return Promise.resolve({}); }, set() { return Promise.resolve(); } }, onChanged: { addListener() {} } },
      tabs: { onRemoved: { addListener() {} }, onUpdated: { addListener() {} } },
      contextMenus: { removeAll(cb) { cb && cb(); }, create() {}, onClicked: { addListener() {} } },
      alarms: { create() {}, onAlarm: { addListener() {} } },
      downloads: { onCreated: { addListener() {} } }
    },
    navigator: { userAgent: "Chrome/132.0" },
    crypto: globalThis.crypto,
    URL,
    setTimeout,
    clearTimeout,
    Date,
    console
  };
  vm.runInNewContext(storeBg, storeCtx);
  const ytResp = await new Promise((resolve) =>
    storeCtx._onMsg({ action: "downloadMedia", url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ" }, {}, resolve)
  );
  assert.equal(ytResp.ok, false);
  assert.equal(ytResp.errorCode, "STORE_RESTRICTED");
  const okResp = await new Promise((resolve) =>
    storeCtx._onMsg({ action: "downloadDirect", url: "https://example.org/file.zip" }, {}, resolve)
  );
  assert.equal(okResp.ok, true);
  console.log("[PASS] Store-equivalent debug package verified (zero ad-block, YouTube restricted, isolated com.pakdm.host.debug)");
}

// 4. Privacy Policy document exists and discloses Native Messaging + zero ad-block
{
  const pp = fs.readFileSync(path.resolve("docs/EXTENSION_PRIVACY_POLICY.md"), "utf8");
  assert.ok(pp.includes("com.pakdm.host"));
  assert.ok(pp.toLowerCase().includes("zero ad-blocking"));
  console.log("[PASS] Extension Privacy Policy verified");
}

console.log("ALL PHASE 5 EXTENSION RECONNECT & STORE-DEBUG TESTS PASSED!");
