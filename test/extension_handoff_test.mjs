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

function createEnv({ filenameGate = false, nativeHandler, initialStorage = {}, downloads = {} }) {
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
      ...(filenameGate ? {onDeterminingFilename: { addListener: fn => listeners.filename = fn }} : {}),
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
        if (downloads[id]) Object.assign(downloads[id], {state:"interrupted",error:"USER_CANCELED"});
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
    URL,
  });
  vm.runInContext(bgSource, ctx);
  return { listeners, calls, storageData, downloads, ctx };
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

  {
    const seen = [];
    const env = createEnv({
      downloads: {14:{id:14,state:'in_progress',paused:true}},
      initialStorage:{pakdmPendingCaptures:{
        pending14:{downloadId:14,state:'HANDING_OFF',requestId:'same14',createdAt:Date.now()-91000}
      }},
      nativeHandler:(_h,req)=>{
        seen.push(req);
        return {ok:true,protocolVersion:3,status:'EXPIRED'};
      }
    });
    await new Promise(resolve=>setTimeout(resolve,80));
    assert.ok(seen.some(r=>r.action==='cancelCapture' && r.payload.requestKey==='same14'));
    assert.deepEqual(env.calls.resumed,[14]);
    console.log('[PASS] expired pre-RPC handoff reconciles after restart');
  }
  {
    const downloads = Object.fromEntries(Array.from({length:20},(_,i)=>[i+20,
      {id:i+20,state:'in_progress',url:'https://example.com/test.zip',filename:'test.zip'}]));
    const keys = new Set();
    const env=createEnv({downloads,nativeHandler:(_h,req)=>{
      if(req.action==='enqueueDownload'){
        keys.add(req.requestId);
        return {ok:true,protocolVersion:3,status:'TASK_ACCEPTED',taskId:'128'};
      }
      return {ok:true,protocolVersion:3,status:'APP_RUNNING'};
    }});
    await Promise.all(Object.values(downloads).map(d=>env.listeners.onCreated[0](d)));
    assert.equal(keys.size,20);
    assert.equal(env.calls.cancelled.length,20);
    assert.deepEqual(env.storageData.pakdmPendingCaptures,{});
    console.log('[PASS] 20 simultaneous handoffs');
  }

  // 7. Missing/invalidated browser download (cur == null) cleans up storage & sends cancelCapture (no leak)
  {
    const seen = [];
    const env = createEnv({
      downloads: {}, // downloadId 99 no longer exists in browser history
      initialStorage: {
        pakdmPendingCaptures: {
          cap_missing_99: { downloadId: 99, requestId: "req99", createdAt: Date.now() - 4000, state: "PENDING_CAPTURE" },
        },
      },
      nativeHandler: (_h, req) => {
        seen.push(req);
        return { ok: true, protocolVersion: 3, status: "EXPIRED" };
      },
    });
    await new Promise((r) => setTimeout(r, 80));
    assert.ok(seen.some((r) => r.action === "cancelCapture" && r.payload.requestKey === "req99"));
    assert.deepEqual(env.storageData.pakdmPendingCaptures, {}, "Orphaned capture must be pruned");
    console.log("[PASS] Missing browser download cleans up storage without leaking");
  }

  // 8. User-paused download on onCreated is never intercepted or resumed
  {
    let nativeCalled = false;
    const env = createEnv({
      downloads: { 55: { id: 55, state: "in_progress", paused: true, url: "https://example.com/p.zip", filename: "p.zip" } },
      nativeHandler: () => {
        nativeCalled = true;
        return { ok: true, protocolVersion: 3, status: "TASK_ACCEPTED", taskId: "55" };
      },
    });
    await env.listeners.onCreated[0](env.downloads[55]);
    assert.equal(nativeCalled, false);
    assert.deepEqual(env.calls.resumed, []);
    assert.deepEqual(env.calls.cancelled, []);
    console.log("[PASS] User-paused download stays untouched");
  }

  // 9. Cancel-vs-commit race at >90s: if Desktop already COMMITTED, cancelCapture returns COMMITTED -> cancel browser download (no duplicate)
  {
    const env = createEnv({
      downloads: { 77: { id: 77, state: "in_progress", paused: true } },
      initialStorage: {
        pakdmPendingCaptures: {
          cap_race_77: { downloadId: 77, requestId: "req77", createdAt: Date.now() - 92000, state: "PENDING_CAPTURE" },
        },
      },
      nativeHandler: (_h, req) => {
        if (req.action === "cancelCapture") {
          return { ok: true, protocolVersion: 3, status: "COMMITTED", captureId: "cap_race_77", taskId: "707" };
        }
        return { ok: true, protocolVersion: 3, status: "APP_RUNNING" };
      },
    });
    await new Promise((r) => setTimeout(r, 80));
    assert.deepEqual(env.calls.cancelled, [77], "Committed task wins race -> browser download cancelled");
    assert.deepEqual(env.calls.resumed, [], "Must NOT resume browser download if Desktop committed");
    assert.deepEqual(env.storageData.pakdmPendingCaptures, {});
    console.log("[PASS] Cancel-vs-commit race at >90s prevents duplicate download");
  }

  // 10. 89s pending capture stays waiting (not resumed prematurely)
  {
    const env = createEnv({
      downloads: { 88: { id: 88, state: "in_progress", paused: true } },
      initialStorage: {
        pakdmPendingCaptures: {
          cap_89s: { downloadId: 88, requestId: "req88", createdAt: Date.now() - 88000, state: "PENDING_CAPTURE" },
        },
      },
      nativeHandler: (_h, req) => {
        if (req.action === "getCaptureStatus") {
          return { ok: true, protocolVersion: 3, status: "PENDING_CAPTURE", captureId: "cap_89s" };
        }
        return { ok: true, protocolVersion: 3, status: "APP_RUNNING" };
      },
    });
    await new Promise((r) => setTimeout(r, 80));
    assert.deepEqual(env.calls.resumed, [], "Must stay pending before 90s expiry");
    assert.ok("cap_89s" in env.storageData.pakdmPendingCaptures);
    console.log("[PASS] Pre-90s pending capture stays intact until deadline");
  }

  // 11. SAFETY (#04): Download completing DURING cancel must NOT erase browser history
  {
    const env = createEnv({
      downloads: { 91: { id: 91, state: "in_progress", paused: true } },
    });
    const origCancel = env.ctx.chrome.downloads.cancel;
    env.ctx.chrome.downloads.cancel = async (id) => {
      await origCancel(id);
      env.downloads[id].state = "complete"; // Real browser leaves completed download as "complete"
    };
    const cancelled = await env.ctx.safeCancelBrowserDownload(91);
    assert.equal(cancelled, false, "Must report false when download completed during cancel");
    assert.deepEqual(env.calls.erased, [], "Must NEVER erase completed browser download history");
    console.log("[PASS] Completed-during-cancel race preserves browser download history");
  }

  // 12. INVARIANT (#04): Disabled file type (>= 6 MiB) must NOT be captured
  {
    let nativeCalled = false;
    const env = createEnv({
      downloads: {
        92: {
          id: 92,
          url: "https://example.org/payload.bin",
          filename: "payload.bin",
          fileSize: 6 * 1024 * 1024,
          state: "in_progress",
          paused: false,
        },
      },
      nativeHandler: () => {
        nativeCalled = true;
        return { ok: true, protocolVersion: 3, status: "TASK_ACCEPTED", taskId: "92" };
      },
    });
    await env.listeners.onCreated[0](env.downloads[92]);
    assert.equal(nativeCalled, false, "Disabled .bin must not be captured even at 6 MiB");
    assert.deepEqual(env.calls.paused, []);
    console.log("[PASS] Disabled file type (6 MiB) is not captured");
  }

  // 13. Safeguard B: Download created by another extension (IDM/Mister) must NOT be hijacked
  {
    let nativeCalled = false;
    const env = createEnv({
      downloads: {
        93: {
          id: 93,
          url: "https://example.org/archive.zip",
          filename: "archive.zip",
          fileSize: 10 * 1024 * 1024,
          state: "in_progress",
          paused: false,
          byExtensionId: "other_download_manager_ext_id",
        },
      },
      nativeHandler: () => {
        nativeCalled = true;
        return { ok: true, protocolVersion: 3, status: "TASK_ACCEPTED", taskId: "93" };
      },
    });
    await env.listeners.onCreated[0](env.downloads[93]);
    assert.equal(nativeCalled, false, "Must not hijack downloads owned by another manager");
    assert.deepEqual(env.calls.paused, []);
    console.log("[PASS] Coexistence: another download manager's transfer is not hijacked");
  }

  // 14. SAFETY (#04): Browser cancel() rejection must return false & NEVER erase history
  {
    const env = createEnv({
      downloads: { 94: { id: 94, state: "in_progress", paused: true } },
    });
    env.ctx.chrome.downloads.cancel = async () => {
      throw new Error("browser refused cancel");
    };
    const cancelled = await env.ctx.safeCancelBrowserDownload(94);
    assert.equal(cancelled, false, "Must return false when cancel() throws");
    assert.equal(env.downloads[94].state, "in_progress");
    assert.deepEqual(env.calls.erased, [], "Must NEVER erase history when cancel failed");
    console.log("[PASS] Browser cancel() rejection returns false & preserves history");
  }

  // 15. Wildcard extension rule (`r0*`) matches `file.r01`
  {
    let nativeCalled = false;
    const env = createEnv({
      downloads: {
        95: {
          id: 95,
          url: "https://example.org/part.r01",
          filename: "part.r01",
          fileSize: 5 * 1024 * 1024,
          state: "in_progress",
          paused: false,
        },
      },
      nativeHandler: (_h, req) => {
        if (req.action === "getConfig") {
          return { ok: true, protocolVersion: 3, status: "OK", config: { captureExts: ["r0*"], excludePatterns: [] } };
        }
        nativeCalled = true;
        return { ok: true, protocolVersion: 3, status: "TASK_ACCEPTED", taskId: "95" };
      },
    });
    await env.ctx.syncDesktopConfig();
    await env.listeners.onCreated[0](env.downloads[95]);
    assert.equal(nativeCalled, true, "Wildcard r0* rule must capture .r01");
    console.log("[PASS] Wildcard r0* rule captures .r01");
  }

  // 16. Excluded original URL redirecting to allowed CDN finalUrl must NOT be captured
  {
    let nativeCalled = false;
    const env = createEnv({
      downloads: {
        96: {
          id: 96,
          url: "https://blocked.example.org/download.zip",
          finalUrl: "https://cdn.allowed.net/download.zip",
          filename: "download.zip",
          fileSize: 7 * 1024 * 1024,
          state: "in_progress",
          paused: false,
        },
      },
      nativeHandler: (_h, req) => {
        if (req.action === "getConfig") {
          return {
            ok: true,
            protocolVersion: 3,
            status: "OK",
            config: { captureExts: ["zip"], excludePatterns: ["*blocked.example.org/*"] },
          };
        }
        nativeCalled = true;
        return { ok: true, protocolVersion: 3, status: "TASK_ACCEPTED", taskId: "96" };
      },
    });
    await env.ctx.syncDesktopConfig();
    await env.listeners.onCreated[0](env.downloads[96]);
    assert.equal(nativeCalled, false, "Excluded original URL must stay excluded after CDN redirect");
    assert.deepEqual(env.calls.paused, []);
    console.log("[PASS] Excluded original URL remains excluded after CDN redirect");
  }

  for (const mode of ["failed", "gone", "foreign-interruption"]) {
    const env = createEnv({downloads: {97:{id:97,state:'in_progress',paused:true}},nativeHandler:()=>({})});
    let reads = 0;
    env.ctx.chrome.downloads.search = async () => {
      if (reads++ === 0) return [env.downloads[97]];
      if (mode === 'failed') throw Error('lookup failed');
      return mode === 'gone' ? [] : [{state:'interrupted',error:'SERVER_FAILED'}];
    };
    assert.equal(await env.ctx.safeCancelBrowserDownload(97), false);
    assert.deepEqual(env.calls.erased, []);
    console.log('[PASS] Keep history after cancel: ' + mode);
  }
  {
    const item = {id:98,url:"https://example.org/a.zip",filename:"a.zip",state:"in_progress",fileSize:5000000};
    const env=createEnv({downloads:{98:item}, nativeHandler:()=>{throw Error("unexpected RPC");}});
    env.ctx.chrome.storage.local.set=async()=>{throw Error("disk full");};
    await env.listeners.onCreated[0](item);
    assert.deepEqual(env.calls.resumed,[98]);
    assert.equal(item.paused,false);
    console.log('[PASS] Failed recovery write returns ownership before handoff');
  }

  for (const mode of ['zip', 'pdf', 'legacy', 'signed', 'cancelRefused', 'unknown', 'bypass']) {
    const url = 'https://example.org/user.' + (mode === 'pdf' ? 'pdf' : 'zip') +
      (mode === 'signed' ? '?token=private' : '');
    const item = {url, id: 999, state:'in_progress', paused:false, fileSize:8192000};
    const calls = [];
    const env = createEnv({filenameGate:true, downloads:{999:item}, nativeHandler:(_h,req)=>{
      calls.push(req.action);
      const ok = {ok:true,protocolVersion:3};
      if (req.action === 'getConfig') return {...ok, config:{captureExts:['pdf','zip'],
          capabilities:{filenameReservation: mode !== 'legacy'}}};
      if (req.action === 'prepareCapture') return {...ok,status:'RESERVED',captureId:req.requestId};
      return {...ok,status:'TASK_ACCEPTED',taskId:'1'};
    }});
    assert.equal(env.listeners.onCreated.length,0);
    if (mode === 'cancelRefused') env.ctx.chrome.downloads.cancel = async()=>{ throw Error(); };
    if (mode !== 'unknown') vm.runInContext('observedDownloads.set('+JSON.stringify(url)+',{at:Date.now(),get:true})',env.ctx);
    if (mode === 'bypass') vm.runInContext('bypassUntil.set('+JSON.stringify(url)+',Date.now()+4000)',env.ctx);
    let suggestions = 0;
    await new Promise(resolve => {
      assert.equal(env.listeners.filename(item,()=>{ suggestions++;resolve(); }),true);
    });
    assert.equal(suggestions,1);
    const owns = ['zip','pdf'].includes(mode);
    assert.equal(calls.filter(action=> action==='claimCapture').length,owns ? 1 : 0, mode);
    assert.equal(item.state,owns ? 'interrupted' : 'in_progress',mode);
    assert.equal(env.calls.erased.length,0);
  }
  console.log("[PASS] Chromium filename gate, seven ownership scenarios");
  console.log("ALL EXTENSION HANDOFF & RESTART RECOVERY TESTS PASSED!");
}

runTests().catch((err) => {
  console.error(err);
  process.exit(1);
});
