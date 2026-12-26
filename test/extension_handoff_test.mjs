/**
 * Unit/Integration tests for extension/background.js durable browser handoff
 * and full browser-restart recovery (`chrome.storage.local` + `alarms`).
 */
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

const bgSource = fs.readFileSync(
  path.resolve("extension/background.js"),
  "utf8"
);

function createEnv({ nativeHandler, initialStorage = {}, downloads = {} }) {
  const storageData = JSON.parse(JSON.stringify(initialStorage));
  const listeners = {
    onCreated: [],
    onStartup: [],
    onInstalled: [],
    onAlarm: [],
    onMessage: [],
  };
  const calls = {
    paused: [],
    resumed: [],
    cancelled: [],
    erased: [],
    alarmsCreated: [],
    alarmsCleared: [],
  };

  const chromeMock = {
    runtime: {
      id: "kcjjckkgkokekimlblhlkkenahlifnpk",
      lastError: null,
      getManifest: () => ({ version: "1.6.2" }),
      sendNativeMessage: (host, envelope, cb) => {
        const resp = nativeHandler(host, envelope);
        queueMicrotask(() => cb(resp));
      },
      onInstalled: { addListener: (fn) => listeners.onInstalled.push(fn) },
      onStartup: { addListener: (fn) => listeners.onStartup.push(fn) },
      onMessage: { addListener: (fn) => listeners.onMessage.push(fn) },
    },
    storage: {
      local: {
        get: (defaults, cb) => {
          const out = { ...defaults };
          for (const k of Object.keys(defaults)) {
            if (k in storageData) out[k] = JSON.parse(JSON.stringify(storageData[k]));
          }
          if (cb) {
            cb(out);
            return;
          }
          return Promise.resolve(out);
        },
        set: (obj, cb) => {
          for (const [k, v] of Object.entries(obj)) {
            storageData[k] = JSON.parse(JSON.stringify(v));
          }
          if (cb) {
            cb();
            return;
          }
          return Promise.resolve();
        },
      },
      onChanged: { addListener: () => {} },
    },
    alarms: {
      create: (name, opts) => calls.alarmsCreated.push({ name, opts }),
      clear: (name) => calls.alarmsCleared.push(name),
      onAlarm: { addListener: (fn) => listeners.onAlarm.push(fn) },
    },
    downloads: {
      onCreated: { addListener: (fn) => listeners.onCreated.push(fn) },
      search: async ({ id }) => (downloads[id] ? [downloads[id]] : []),
      pause: async (id) => {
        calls.paused.push(id);
        if (downloads[id]) downloads[id].paused = true;
      },
      resume: async (id) => {
        calls.resumed.push(id);
        if (downloads[id]) downloads[id].paused = false;
      },
      cancel: async (id) => {
        calls.cancelled.push(id);
        if (downloads[id]) downloads[id].state = "interrupted";
      },
      erase: async ({ id }) => {
        calls.erased.push(id);
      },
    },
    cookies: { getAll: async () => [] },
    tabs: {
      onRemoved: { addListener: () => {} },
      onUpdated: { addListener: () => {} },
    },
    contextMenus: { removeAll: (cb) => cb && cb(), create: () => {}, onClicked: { addListener: () => {} } },
    action: { setBadgeText: () => {}, setBadgeBackgroundColor: () => {} },
  };

  const ctx = vm.createContext({
    chrome: chromeMock,
    navigator: { userAgent: "TestBrowser/1.0" },
    crypto: globalThis.crypto,
    setTimeout,
    clearTimeout,
    console,
    Date,
    Promise,
    Map,
    Set,
    RegExp,
    Array,
    Object,
    String,
    Number,
    Boolean,
    JSON,
    Math,
  });
  vm.runInContext(bgSource, ctx);
  return { listeners, calls, storageData, downloads };
}

async function runTests() {
  // 1. Legacy synthetic `capture_*` ID MUST be rejected and download resumed (never cancelled!)
  {
    const env = createEnv({
      downloads: { 10: { id: 10, state: "in_progress", paused: false, url: "https://example.com/a.zip", filename: "a.zip", fileSize: 1024 * 1024 } },
      nativeHandler: (_h, req) => {
        if (req.action === "enqueueDownload") {
          return { ok: true, protocolVersion: 3, status: "TASK_ACCEPTED", taskId: "capture_99999" };
        }
        return { ok: true, protocolVersion: 3, status: "APP_RUNNING" };
      },
    });
    await env.listeners.onCreated[0](env.downloads[10]);
    assert.deepEqual(env.calls.paused, [10]);
    assert.deepEqual(env.calls.cancelled, [], "Legacy synthetic capture_* ID must NEVER cancel download");
    assert.deepEqual(env.calls.resumed, [10], "Browser download must resume when synthetic ID is rejected");
    console.log("[PASS] Rejects legacy synthetic capture_* ID and resumes browser download");
  }

  // 2. PENDING_CAPTURE -> DISMISSED resumes browser download & clears storage
  {
    let polls = 0;
    const env = createEnv({
      downloads: { 11: { id: 11, state: "in_progress", paused: false, url: "https://example.com/b.zip", filename: "b.zip", fileSize: 2048 * 1024 } },
      nativeHandler: (_h, req) => {
        if (req.action === "enqueueDownload") {
          return { ok: true, protocolVersion: 3, status: "PENDING_CAPTURE", captureId: "cap_11" };
        }
        if (req.action === "getCaptureStatus") {
          polls++;
          return { ok: true, protocolVersion: 3, status: polls === 1 ? "PENDING_CAPTURE" : "DISMISSED", captureId: "cap_11" };
        }
        return { ok: true, protocolVersion: 3, status: "APP_RUNNING" };
      },
    });
    await env.listeners.onCreated[0](env.downloads[11]);
    assert.deepEqual(env.calls.cancelled, [], "Dismissed popup must never cancel browser download");
    assert.deepEqual(env.calls.resumed, [11], "Dismissed popup must resume browser download");
    assert.deepEqual(env.storageData.pakdmPendingCaptures, {}, "Pending record cleared cleanly");
    console.log("[PASS] PENDING_CAPTURE -> DISMISSED resumes download and cleans up storage");
  }

  // 3. PENDING_CAPTURE -> COMMITTED with numeric taskId cancels & erases browser download
  {
    const env = createEnv({
      downloads: { 12: { id: 12, state: "in_progress", paused: false, url: "https://example.com/c.zip", filename: "c.zip", fileSize: 3048 * 1024 } },
      nativeHandler: (_h, req) => {
        if (req.action === "enqueueDownload") {
          return { ok: true, protocolVersion: 3, status: "PENDING_CAPTURE", captureId: "cap_12" };
        }
        if (req.action === "getCaptureStatus") {
          return { ok: true, protocolVersion: 3, status: "COMMITTED", captureId: "cap_12", taskId: "105" };
        }
        return { ok: true, protocolVersion: 3, status: "APP_RUNNING" };
      },
    });
    await env.listeners.onCreated[0](env.downloads[12]);
    assert.deepEqual(env.calls.cancelled, [12]);
    assert.deepEqual(env.calls.erased, [12]);
    assert.deepEqual(env.calls.resumed, []);
    console.log("[PASS] PENDING_CAPTURE -> COMMITTED with numeric taskId cancels & erases cleanly");
  }

  // 4. Full Browser Restart Recovery: chrome.storage.local retains minimal metadata (no URL/cookies)
  //    and onStartup resumes paused browser download when desktop died/restarted!
  {
    const env = createEnv({
      downloads: { 13: { id: 13, state: "in_progress", paused: true } },
      initialStorage: {
        pakdmPendingCaptures: {
          cap_before_restart: { downloadId: 13, createdAt: Date.now() - 5000 },
        },
      },
      nativeHandler: (_h, req) => {
        if (req.action === "getCaptureStatus") {
          return { ok: true, protocolVersion: 3, status: "UNKNOWN_CAPTURE", captureId: "cap_before_restart" };
        }
        return { ok: false, protocolVersion: 3, status: "APP_NOT_RUNNING" };
      },
    });
    // Wait a microtask tick for top-level reconcilePendingCaptures() on restart/wake
    await new Promise((r) => setTimeout(r, 80));
    assert.deepEqual(env.calls.resumed, [13], "Browser restart must resume paused pending download");
    assert.deepEqual(env.storageData.pakdmPendingCaptures, {}, "Recovered pending capture removed");
    // Ensure persisted object structure never contains url/cookies
    const serialized = JSON.stringify(env.storageData);
    assert.ok(!serialized.includes("http") && !serialized.includes("cookie"));
    console.log("[PASS] Full browser restart recovery via chrome.storage.local + startup reconciler");
  }

  console.log("ALL EXTENSION HANDOFF & RESTART RECOVERY TESTS PASSED!");
}

runTests().catch((err) => {
  console.error(err);
  process.exit(1);
});
