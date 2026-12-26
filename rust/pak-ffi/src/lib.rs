//! Thin C-ABI FFI bridge exposing `pak-core` to Flutter (`dart:ffi`).
//! `pak-core` itself remains `#![deny(unsafe_code)]`.

#![allow(unsafe_code)]

use pak_core::{
    adblock_engine, download_file, extract_remote_zip_entry, list_remote_zip, safe_extract_zip,
    torrent::{download_torrent_with_options, inspect_torrent},
    verify_file_digests, ArchiveGuardLimits, DownloadConfig, DownloadIdentity, DownloadRecord,
    DownloadStatus, EngineDb, InterruptionReason, ProgressSnapshot, RemoteZipEntry, Segment,
    TorrentProgress,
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
    task_id: Option<u64>,
    url: String,
    save_dir: String,
    filename: Option<String>,
    max_connections: Option<usize>,
    speed_limit_bps: Option<u64>,
    user_agent: Option<String>,
    referer: Option<String>,
    cookies: Option<String>,
    expected_sha256: Option<String>,
    proxy_url: Option<String>,
    output_fd: Option<i32>,
    saved_segments: Option<Vec<Segment>>,
    expected_identity: Option<DownloadIdentity>,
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
        #[serde(skip_serializing_if = "Option::is_none")]
        identity: Option<DownloadIdentity>,
    },
    #[serde(rename = "completed")]
    Completed { id: u64, final_path: String },
    #[serde(rename = "failed")]
    Failed {
        id: u64,
        error: String,
        reason: InterruptionReason,
    },
    #[serde(rename = "cancelled")]
    Cancelled { id: u64 },
}

struct EngineHost {
    rt: Runtime,
    next_id: AtomicU64,
    jobs: Mutex<HashMap<u64, Arc<AtomicBool>>>,
    events: Mutex<VecDeque<FfiEvent>>,
    db: Mutex<Option<EngineDb>>,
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
        db: Mutex::new(None),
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

    #[cfg(unix)]
    let target_file = req.output_fd.filter(|&fd| fd >= 0).map(|fd| {
        use std::os::fd::FromRawFd;
        // Ownership transferred from Android ParcelFileDescriptor.detachFd().
        Arc::new(unsafe { std::fs::File::from_raw_fd(fd) })
    });
    #[cfg(not(unix))]
    let target_file = {
        let _ = req.output_fd;
        None
    };

    let defaults = DownloadConfig::default();
    let persistent_task_id = req.task_id.filter(|&tid| tid > 0).unwrap_or(id);
    let save_dir_pb = PathBuf::from(&req.save_dir);

    let mut saved_segments = req.saved_segments;
    let mut expected_identity = req.expected_identity;
    if saved_segments.as_ref().is_none_or(|s| s.is_empty()) {
        if let Ok(guard) = host().db.lock() {
            if let Some(ref db) = *guard {
                if let Ok(Some((rec, db_id))) = db.get_task(persistent_task_id) {
                    if rec.url == req.url
                        && rec.save_dir == save_dir_pb
                        && !rec.segments.is_empty()
                    {
                        saved_segments = Some(rec.segments);
                        if expected_identity.is_none()
                            && (db_id.etag.is_some()
                                || db_id.last_modified.is_some()
                                || db_id.total_size.is_some())
                        {
                            expected_identity = Some(db_id);
                        }
                    }
                }
            }
        }
    }

    let rec_url = req.url.clone();
    let rec_save_dir = save_dir_pb.clone();
    let rec_filename = req
        .filename
        .clone()
        .unwrap_or_else(|| "download.bin".to_string());
    let rec_sha = req.expected_sha256.clone();

    let cfg = DownloadConfig {
        url: req.url,
        save_dir: save_dir_pb,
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
        proxy_url: req.proxy_url.filter(|s| !s.is_empty()),
        expected_identity,
        saved_segments,
        target_file,
    };

    let (tx, mut rx) = mpsc::unbounded_channel::<ProgressSnapshot>();
    host().rt.spawn(async move {
        let last_snap = Arc::new(Mutex::new(None::<ProgressSnapshot>));
        let last_snap_fwd = Arc::clone(&last_snap);
        let fwd_url = rec_url.clone();
        let fwd_dir = rec_save_dir.clone();
        let fwd_name = rec_filename.clone();
        let fwd_sha = rec_sha.clone();

        let forwarder = tokio::spawn(async move {
            const CHECKPOINT_INTERVAL: std::time::Duration = std::time::Duration::from_secs(5);
            const CHECKPOINT_BYTES: u64 = 4 * 1024 * 1024;
            let mut last_cp_at = std::time::Instant::now()
                .checked_sub(CHECKPOINT_INTERVAL)
                .unwrap_or_else(std::time::Instant::now);
            let mut last_cp_bytes: u64 = 0;
            let mut wrote_initial = false;

            while let Some(snap) = rx.recv().await {
                let should_checkpoint = (!wrote_initial && snap.identity.is_some())
                    || last_cp_at.elapsed() >= CHECKPOINT_INTERVAL
                    || snap.downloaded_bytes.saturating_sub(last_cp_bytes) >= CHECKPOINT_BYTES;

                if should_checkpoint {
                    wrote_initial = true;
                    last_cp_at = std::time::Instant::now();
                    last_cp_bytes = snap.downloaded_bytes;
                    if let Ok(guard) = host().db.lock() {
                        if let Some(ref db) = *guard {
                            let rec = DownloadRecord {
                                id: persistent_task_id,
                                url: fwd_url.clone(),
                                filename: fwd_name.clone(),
                                save_dir: fwd_dir.clone(),
                                total_size: snap.total_bytes,
                                downloaded: snap.downloaded_bytes,
                                resumable: snap
                                    .identity
                                    .as_ref()
                                    .map(|i| i.accept_ranges)
                                    .unwrap_or(false),
                                etag: snap
                                    .identity
                                    .as_ref()
                                    .and_then(|i| i.etag.clone())
                                    .unwrap_or_default(),
                                last_modified: snap
                                    .identity
                                    .as_ref()
                                    .and_then(|i| i.last_modified.clone())
                                    .unwrap_or_default(),
                                expected_sha256: fwd_sha.clone(),
                                status: DownloadStatus::Running,
                                error: None,
                                segments: snap.segments.clone(),
                                ..Default::default()
                            };
                            let _ = db.upsert_task(&rec, snap.identity.as_ref());
                        }
                    }
                }

                if let Ok(mut guard) = last_snap_fwd.lock() {
                    *guard = Some(snap.clone());
                }

                push_event(FfiEvent::Progress {
                    id,
                    downloaded_bytes: snap.downloaded_bytes,
                    total_bytes: snap.total_bytes,
                    speed_bps: snap.speed_bps,
                    active_connections: snap.active_connections,
                    segments: snap.segments,
                    identity: snap.identity,
                });
            }
        });

        let result = download_file(cfg, cancel, Some(tx)).await;
        let _ = forwarder.await;

        if let Ok(mut jobs) = host().jobs.lock() {
            jobs.remove(&id);
        }

        let final_snap = last_snap.lock().ok().and_then(|g| g.clone());
        let persist_terminal = |status: DownloadStatus, err_msg: Option<String>, clear_segs: bool| {
            if let Ok(guard) = host().db.lock() {
                if let Some(ref db) = *guard {
                    if let Some(ref snap) = final_snap {
                        let rec = DownloadRecord {
                            id: persistent_task_id,
                            url: rec_url.clone(),
                            filename: rec_filename.clone(),
                            save_dir: rec_save_dir.clone(),
                            total_size: snap.total_bytes,
                            downloaded: if status == DownloadStatus::Completed {
                                snap.total_bytes.unwrap_or(snap.downloaded_bytes)
                            } else {
                                snap.downloaded_bytes
                            },
                            resumable: snap
                                .identity
                                .as_ref()
                                .map(|i| i.accept_ranges)
                                .unwrap_or(false),
                            etag: snap
                                .identity
                                .as_ref()
                                .and_then(|i| i.etag.clone())
                                .unwrap_or_default(),
                            last_modified: snap
                                .identity
                                .as_ref()
                                .and_then(|i| i.last_modified.clone())
                                .unwrap_or_default(),
                            expected_sha256: rec_sha.clone(),
                            status,
                            error: err_msg,
                            segments: if clear_segs {
                                Vec::new()
                            } else {
                                snap.segments.clone()
                            },
                            ..Default::default()
                        };
                        let _ = db.upsert_task(&rec, snap.identity.as_ref());
                    }
                }
            }
        };

        match result {
            Ok(path) => {
                persist_terminal(DownloadStatus::Completed, None, true);
                push_event(FfiEvent::Completed {
                    id,
                    final_path: path.to_string_lossy().into_owned(),
                });
            }
            Err(pak_core::PakError::Cancelled) => {
                persist_terminal(DownloadStatus::Paused, None, false);
                push_event(FfiEvent::Cancelled { id });
            }
            Err(e) => {
                let reason = e.classify();
                let clear_segs = matches!(
                    reason,
                    InterruptionReason::ServerChangedFile | InterruptionReason::ChecksumMismatch
                );
                persist_terminal(DownloadStatus::Failed, Some(e.to_string()), clear_segs);
                if let Ok(guard) = host().db.lock() {
                    if let Some(ref db) = *guard {
                        let _ = db.append_diagnostic(persistent_task_id, "failed", &e.to_string());
                    }
                }
                push_event(FfiEvent::Failed {
                    id,
                    error: e.to_string(),
                    reason,
                });
            }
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
    only_files: Option<Vec<usize>>,
    seed_ratio_limit: Option<f64>,
}

/// Inspects a BitTorrent / Magnet source and returns JSON file list (`name`, `info_hash`, `files`).
/// Caller must free with `pak_free_string`.
#[no_mangle]
pub extern "C" fn pak_inspect_torrent(json_ptr: *const c_char) -> *mut c_char {
    let json = if json_ptr.is_null() {
        "{\"ok\":false,\"error\":\"Null payload\"}".to_string()
    } else {
        let raw = unsafe { CStr::from_ptr(json_ptr) }.to_string_lossy();
        match serde_json::from_str::<TorrentRequest>(&raw) {
            Ok(req) => match host()
                .rt
                .block_on(inspect_torrent(req.source, PathBuf::from(req.save_dir)))
            {
                Ok(info) => serde_json::json!({ "ok": true, "info": info }).to_string(),
                Err(e) => serde_json::json!({ "ok": false, "error": e.to_string() }).to_string(),
            },
            Err(e) => serde_json::json!({ "ok": false, "error": e.to_string() }).to_string(),
        }
    };
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"ok\":false}").unwrap())
        .into_raw()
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
                    identity: None,
                });
            }
        });

        let res = download_torrent_with_options(
            req.source,
            PathBuf::from(req.save_dir),
            req.only_files,
            req.seed_ratio_limit.unwrap_or(0.0),
            cancel,
            Some(tx),
        )
        .await;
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
                reason: e.classify(),
            }),
        }
    });

    id
}

/// Initializes the authoritative SQLite WAL database and runs one-time legacy JSON migration.
#[no_mangle]
pub extern "C" fn pak_init_db(db_path_ptr: *const c_char, legacy_json_ptr: *const c_char) -> bool {
    if db_path_ptr.is_null() {
        return false;
    }
    let db_path = PathBuf::from(unsafe { CStr::from_ptr(db_path_ptr) }.to_string_lossy().as_ref());
    let Ok(db) = EngineDb::open(&db_path) else {
        return false;
    };
    if !legacy_json_ptr.is_null() {
        let legacy = PathBuf::from(
            unsafe { CStr::from_ptr(legacy_json_ptr) }
                .to_string_lossy()
                .as_ref(),
        );
        let _ = db.migrate_from_legacy_json(&legacy);
    }
    if let Ok(mut guard) = host().db.lock() {
        *guard = Some(db);
        true
    } else {
        false
    }
}

/// Deletes a task record and its saved segments from SQLite.
#[no_mangle]
pub extern "C" fn pak_delete_task(task_id: u64) -> bool {
    if let Ok(guard) = host().db.lock() {
        if let Some(ref db) = *guard {
            return db.delete_task(task_id).is_ok();
        }
    }
    false
}

/// Lists tasks from SQLite as JSON `{ok, tasks?, error?}`.
#[no_mangle]
pub extern "C" fn pak_list_tasks(query_ptr: *const c_char, limit: u32, offset: u32) -> *mut c_char {
    let query = if query_ptr.is_null() {
        None
    } else {
        let s = unsafe { CStr::from_ptr(query_ptr) }.to_string_lossy().into_owned();
        if s.trim().is_empty() { None } else { Some(s) }
    };
    let json = match host().db.lock() {
        Ok(guard) => match guard.as_ref() {
            Some(db) => match db.list_tasks(query.as_deref(), limit as usize, offset as usize) {
                Ok(tasks) => serde_json::json!({ "ok": true, "tasks": tasks }).to_string(),
                Err(e) => serde_json::json!({ "ok": false, "error": e.to_string() }).to_string(),
            },
            None => "{\"ok\":false,\"error\":\"DB not initialized\"}".to_string(),
        },
        Err(_) => "{\"ok\":false,\"error\":\"DB lock poisoned\"}".to_string(),
    };
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"ok\":false}").unwrap())
        .into_raw()
}

/// Returns redacted diagnostics for a task ID as JSON `{ok, events?, error?}`.
#[no_mangle]
pub extern "C" fn pak_get_diagnostics(task_id: u64) -> *mut c_char {
    let json = match host().db.lock() {
        Ok(guard) => match guard.as_ref() {
            Some(db) => match db.get_diagnostics(task_id) {
                Ok(events) => serde_json::json!({ "ok": true, "events": events }).to_string(),
                Err(e) => serde_json::json!({ "ok": false, "error": e.to_string() }).to_string(),
            },
            None => "{\"ok\":false,\"error\":\"DB not initialized\"}".to_string(),
        },
        Err(_) => "{\"ok\":false,\"error\":\"DB lock poisoned\"}".to_string(),
    };
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"ok\":false}").unwrap())
        .into_raw()
}

/// Computes SHA-256 + BLAKE3 and returns honest `TrustState` JSON.
#[no_mangle]
pub extern "C" fn pak_verify_file(
    path_ptr: *const c_char,
    expected_ptr: *const c_char,
) -> *mut c_char {
    let json = if path_ptr.is_null() {
        "{\"ok\":false,\"error\":\"Null path\"}".to_string()
    } else {
        let path = PathBuf::from(unsafe { CStr::from_ptr(path_ptr) }.to_string_lossy().as_ref());
        let expected = if expected_ptr.is_null() {
            None
        } else {
            let s = unsafe { CStr::from_ptr(expected_ptr) }.to_string_lossy().into_owned();
            if s.trim().is_empty() { None } else { Some(s) }
        };
        match verify_file_digests(&path, expected.as_deref()) {
            Ok(report) => serde_json::json!({ "ok": true, "report": report }).to_string(),
            Err(e) => serde_json::json!({ "ok": false, "error": e.to_string() }).to_string(),
        }
    };
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"ok\":false}").unwrap())
        .into_raw()
}

/// Safely extracts a ZIP archive with Zip-bomb, symlink, and path-traversal guards.
#[no_mangle]
pub extern "C" fn pak_safe_extract_zip(
    zip_path_ptr: *const c_char,
    dest_dir_ptr: *const c_char,
) -> *mut c_char {
    let json = if zip_path_ptr.is_null() || dest_dir_ptr.is_null() {
        "{\"ok\":false,\"error\":\"Null path\"}".to_string()
    } else {
        let zp = PathBuf::from(unsafe { CStr::from_ptr(zip_path_ptr) }.to_string_lossy().as_ref());
        let dd = PathBuf::from(unsafe { CStr::from_ptr(dest_dir_ptr) }.to_string_lossy().as_ref());
        match safe_extract_zip(&zp, &dd, &ArchiveGuardLimits::default()) {
            Ok(files) => serde_json::json!({ "ok": true, "count": files.len() }).to_string(),
            Err(e) => serde_json::json!({ "ok": false, "error": e.to_string() }).to_string(),
        }
    };
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"ok\":false}").unwrap())
        .into_raw()
}

/// Evaluates whether a network request should be blocked by the native `adblock-rust` engine.
#[no_mangle]
pub extern "C" fn pak_adblock_should_block(
    url_ptr: *const c_char,
    source_url_ptr: *const c_char,
    req_type_ptr: *const c_char,
) -> bool {
    if url_ptr.is_null() {
        return false;
    }
    let url = unsafe { CStr::from_ptr(url_ptr) }.to_string_lossy();
    let source_url = if source_url_ptr.is_null() {
        std::borrow::Cow::Borrowed("")
    } else {
        unsafe { CStr::from_ptr(source_url_ptr) }.to_string_lossy()
    };
    let req_type = if req_type_ptr.is_null() {
        std::borrow::Cow::Borrowed("other")
    } else {
        unsafe { CStr::from_ptr(req_type_ptr) }.to_string_lossy()
    };
    adblock_engine::should_block(url.as_ref(), source_url.as_ref(), req_type.as_ref())
}

/// Returns cosmetic CSS hiding rules (`display: none !important`) for the given page URL.
/// Caller must free with `pak_free_string`.
#[no_mangle]
pub extern "C" fn pak_adblock_cosmetic_css(url_ptr: *const c_char) -> *mut c_char {
    let css = if url_ptr.is_null() {
        String::new()
    } else {
        let url = unsafe { CStr::from_ptr(url_ptr) }.to_string_lossy();
        adblock_engine::cosmetic_css(url.as_ref())
    };
    CString::new(css)
        .unwrap_or_else(|_| CString::new("").unwrap())
        .into_raw()
}

/// Verifies an Ed25519 signature (`sig_hex`) over UTF-8 `msg` using `pubkey_hex`.
#[no_mangle]
pub extern "C" fn pak_verify_ed25519(
    pubkey_ptr: *const c_char,
    msg_ptr: *const c_char,
    sig_ptr: *const c_char,
) -> bool {
    if pubkey_ptr.is_null() || msg_ptr.is_null() || sig_ptr.is_null() {
        return false;
    }
    let pk = unsafe { CStr::from_ptr(pubkey_ptr) }.to_string_lossy();
    let msg = unsafe { CStr::from_ptr(msg_ptr) }.to_bytes();
    let sig = unsafe { CStr::from_ptr(sig_ptr) }.to_string_lossy();
    pak_core::rules::verify_ed25519_raw(&pk, msg, &sig)
}
