//! Thin C-ABI FFI bridge exposing `pak-core` to Flutter (`dart:ffi`).
//! `pak-core` itself remains `#![deny(unsafe_code)]`.

#![allow(unsafe_code)]

use pak_core::{
    download_file, download_torrent, extract_remote_zip_entry, list_remote_zip, DownloadConfig,
    ProgressSnapshot, RemoteZipEntry, Segment, TorrentProgress,
};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, VecDeque};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use tokio::runtime::Runtime;
use tokio::sync::mpsc;

#[derive(Deserialize)]
struct StartRequest {
    url: String,
    save_dir: String,
    filename: Option<String>,
    max_connections: Option<usize>,
    speed_limit_bps: Option<u64>,
    user_agent: Option<String>,
    referer: Option<String>,
    cookies: Option<String>,
    expected_sha256: Option<String>,
}

#[derive(Serialize)]
#[serde(tag = "type")]
enum FfiEvent {
    #[serde(rename = "progress")]
    Progress {
        id: u64,
        downloaded_bytes: u64,
        total_bytes: Option<u64>,
        speed_bps: u64,
        active_connections: usize,
        segments: Vec<Segment>,
    },
    #[serde(rename = "completed")]
    Completed { id: u64, final_path: String },
    #[serde(rename = "failed")]
    Failed { id: u64, error: String },
    #[serde(rename = "cancelled")]
    Cancelled { id: u64 },
}

struct EngineHost {
    rt: Runtime,
    next_id: AtomicU64,
    jobs: Mutex<HashMap<u64, Arc<AtomicBool>>>,
    events: Mutex<VecDeque<FfiEvent>>,
}

static HOST: OnceLock<EngineHost> = OnceLock::new();

fn host() -> &'static EngineHost {
    HOST.get_or_init(|| EngineHost {
        rt: tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .expect("Failed to create Tokio runtime"),
        next_id: AtomicU64::new(1),
        jobs: Mutex::new(HashMap::new()),
        events: Mutex::new(VecDeque::new()),
    })
}

fn push_event(ev: FfiEvent) {
    if let Ok(mut q) = host().events.lock() {
        q.push_back(ev);
    }
}

/// Starts a new download from a JSON-encoded `StartRequest`.
/// Returns the assigned download `id` (> 0), or `0` on invalid input.
#[no_mangle]
pub extern "C" fn pak_start_download(json_ptr: *const c_char) -> u64 {
    if json_ptr.is_null() {
        return 0;
    }
    let raw = unsafe { CStr::from_ptr(json_ptr) }.to_string_lossy();
    let Ok(req) = serde_json::from_str::<StartRequest>(&raw) else {
        return 0;
    };

    let id = host().next_id.fetch_add(1, Ordering::Relaxed);
    let cancel = Arc::new(AtomicBool::new(false));
    if let Ok(mut jobs) = host().jobs.lock() {
        jobs.insert(id, cancel.clone());
    }

    let defaults = DownloadConfig::default();
    let cfg = DownloadConfig {
        url: req.url,
        save_dir: PathBuf::from(req.save_dir),
        filename: req.filename,
        max_connections: req.max_connections.unwrap_or(8),
        speed_limit_bps: req.speed_limit_bps.unwrap_or(0),
        user_agent: req
            .user_agent
            .filter(|s| !s.is_empty())
            .unwrap_or(defaults.user_agent),
        referer: req.referer.filter(|s| !s.is_empty()),
        cookies: req.cookies.filter(|s| !s.is_empty()),
        expected_sha256: req.expected_sha256,
    };

    let (tx, mut rx) = mpsc::unbounded_channel::<ProgressSnapshot>();
    host().rt.spawn(async move {
        let forwarder = tokio::spawn(async move {
            while let Some(snap) = rx.recv().await {
                push_event(FfiEvent::Progress {
                    id,
                    downloaded_bytes: snap.downloaded_bytes,
                    total_bytes: snap.total_bytes,
                    speed_bps: snap.speed_bps,
                    active_connections: snap.active_connections,
                    segments: snap.segments,
                });
            }
        });

        let result = download_file(cfg, cancel, Some(tx)).await;
        let _ = forwarder.await;

        if let Ok(mut jobs) = host().jobs.lock() {
            jobs.remove(&id);
        }

        match result {
            Ok(path) => push_event(FfiEvent::Completed {
                id,
                final_path: path.to_string_lossy().into_owned(),
            }),
            Err(pak_core::PakError::Cancelled) => push_event(FfiEvent::Cancelled { id }),
            Err(e) => push_event(FfiEvent::Failed {
                id,
                error: e.to_string(),
            }),
        }
    });

    id
}

/// Requests cancellation of an active download by `id`.
#[no_mangle]
pub extern "C" fn pak_cancel_download(id: u64) -> bool {
    if let Ok(jobs) = host().jobs.lock() {
        if let Some(flag) = jobs.get(&id) {
            flag.store(true, Ordering::Relaxed);
            return true;
        }
    }
    false
}

/// Drains all pending engine events as a JSON array string.
/// Caller must free the returned pointer with `pak_free_string`.
#[no_mangle]
pub extern "C" fn pak_poll_events() -> *mut c_char {
    let drained: Vec<FfiEvent> = match host().events.lock() {
        Ok(mut q) => q.drain(..).collect(),
        Err(_) => Vec::new(),
    };
    let json = serde_json::to_string(&drained).unwrap_or_else(|_| "[]".to_string());
    CString::new(json)
        .unwrap_or_else(|_| CString::new("[]").unwrap())
        .into_raw()
}

/// Frees a string previously returned by `pak_poll_events`.
#[no_mangle]
pub extern "C" fn pak_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }
}

/// Lists entries inside a remote ZIP URL as JSON `{ok, entries?, error?}`.
/// Caller must free the returned pointer with `pak_free_string`.
#[no_mangle]
pub extern "C" fn pak_list_remote_zip(url_ptr: *const c_char) -> *mut c_char {
    let json = if url_ptr.is_null() {
        "{\"ok\":false,\"error\":\"Null URL\"}".to_string()
    } else {
        let url = unsafe { CStr::from_ptr(url_ptr) }.to_string_lossy().into_owned();
        match host().rt.block_on(list_remote_zip(&url)) {
            Ok(entries) => serde_json::json!({ "ok": true, "entries": entries }).to_string(),
            Err(e) => serde_json::json!({ "ok": false, "error": e.to_string() }).to_string(),
        }
    };
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"ok\":false}").unwrap())
        .into_raw()
}

#[derive(Deserialize)]
struct ExtractRequest {
    url: String,
    entry: RemoteZipEntry,
    save_dir: String,
}

/// Extracts a single entry from a remote ZIP URL. Returns JSON `{ok, path?, error?}`.
#[no_mangle]
pub extern "C" fn pak_extract_remote_zip_entry(json_ptr: *const c_char) -> *mut c_char {
    let json = if json_ptr.is_null() {
        "{\"ok\":false,\"error\":\"Null payload\"}".to_string()
    } else {
        let raw = unsafe { CStr::from_ptr(json_ptr) }.to_string_lossy();
        match serde_json::from_str::<ExtractRequest>(&raw) {
            Ok(req) => {
                match host().rt.block_on(extract_remote_zip_entry(
                    &req.url,
                    &req.entry,
                    &PathBuf::from(req.save_dir),
                )) {
                    Ok(p) => serde_json::json!({
                        "ok": true,
                        "path": p.to_string_lossy().into_owned()
                    })
                    .to_string(),
                    Err(e) => serde_json::json!({ "ok": false, "error": e.to_string() }).to_string(),
                }
            }
            Err(e) => serde_json::json!({ "ok": false, "error": e.to_string() }).to_string(),
        }
    };
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"ok\":false}").unwrap())
        .into_raw()
}

#[derive(Deserialize)]
struct TorrentRequest {
    source: String,
    save_dir: String,
}

/// Starts a BitTorrent / Magnet download. Returns assigned job `id` (> 0).
#[no_mangle]
pub extern "C" fn pak_start_torrent(json_ptr: *const c_char) -> u64 {
    if json_ptr.is_null() {
        return 0;
    }
    let raw = unsafe { CStr::from_ptr(json_ptr) }.to_string_lossy();
    let Ok(req) = serde_json::from_str::<TorrentRequest>(&raw) else {
        return 0;
    };

    let id = host().next_id.fetch_add(1, Ordering::Relaxed);
    let cancel = Arc::new(AtomicBool::new(false));
    if let Ok(mut jobs) = host().jobs.lock() {
        jobs.insert(id, cancel.clone());
    }

    let (tx, mut rx) = mpsc::unbounded_channel::<TorrentProgress>();
    host().rt.spawn(async move {
        let forwarder = tokio::spawn(async move {
            while let Some(tp) = rx.recv().await {
                push_event(FfiEvent::Progress {
                    id,
                    downloaded_bytes: tp.downloaded_bytes,
                    total_bytes: if tp.total_bytes > 0 { Some(tp.total_bytes) } else { None },
                    speed_bps: tp.speed_bps,
                    active_connections: tp.peers,
                    segments: Vec::new(),
                });
            }
        });

        let res = download_torrent(req.source, PathBuf::from(req.save_dir), cancel, Some(tx)).await;
        let _ = forwarder.await;

        if let Ok(mut jobs) = host().jobs.lock() {
            jobs.remove(&id);
        }

        match res {
            Ok(name) => push_event(FfiEvent::Completed {
                id,
                final_path: name,
            }),
            Err(pak_core::PakError::Cancelled) => push_event(FfiEvent::Cancelled { id }),
            Err(e) => push_event(FfiEvent::Failed {
                id,
                error: e.to_string(),
            }),
        }
    });

    id
}
