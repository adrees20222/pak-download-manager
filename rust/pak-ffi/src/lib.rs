//! Thin C-ABI FFI bridge exposing `pak-core` to Flutter (`dart:ffi`).
//! `pak-core` itself remains `#![deny(unsafe_code)]`.

#![allow(unsafe_code, clippy::not_unsafe_ptr_arg_deref)]

use pak_core::{
    adblock_engine, download_file, probe_candidate, safe_extract_zip,
    torrent::{
        download_torrent_with_options, inspect_torrent_with_options, TorrentInspectOptions,
        TorrentInspectStatus,
    },
    verify_existing_partial_against_candidate, verify_file_digests, ArchiveGuardLimits,
    DownloadConfig, DownloadIdentity, DownloadRecord, DownloadStatus, EngineDb,
    HeldCandidateStream, InterruptionReason, ProgressSnapshot, ReplacementDecision, Segment,
    SpeedLimiter, TorrentProgress,
};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, VecDeque};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use tokio::runtime::Runtime;
use tokio::sync::{mpsc, Notify};

#[derive(Deserialize)]
struct StartRequest {
    task_id: Option<u64>,
    task_uuid: Option<String>,
    generation: Option<u64>,
    checkpoint_revision: Option<u64>,
    locked_filename: Option<String>,
    recovery_state: Option<String>,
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
    held_stream_id: Option<u64>,
}

#[derive(Serialize)]
#[serde(tag = "type")]
enum FfiEvent {
    #[serde(rename = "progress")]
    Progress {
        id: u64,
        generation: u64,
        checkpoint_revision: u64,
        downloaded_bytes: u64,
        total_bytes: Option<u64>,
        speed_bps: u64,
        active_connections: usize,
        segments: Vec<Segment>,
        #[serde(skip_serializing_if = "Option::is_none")]
        identity: Option<Box<DownloadIdentity>>,
    },
    #[serde(rename = "completed")]
    Completed {
        id: u64,
        generation: u64,
        checkpoint_revision: u64,
        final_path: String,
    },
    #[serde(rename = "failed")]
    Failed {
        id: u64,
        generation: u64,
        checkpoint_revision: u64,
        error: String,
        reason: InterruptionReason,
    },
    #[serde(rename = "cancelled")]
    Cancelled {
        id: u64,
        generation: u64,
        checkpoint_revision: u64,
    },
}

type JobControl = (Arc<AtomicBool>, Arc<Notify>);

type InspectControl = (Arc<AtomicBool>, Arc<Mutex<TorrentInspectStatus>>);
type HeldStreamEntry = (
    std::time::Instant,
    Arc<tokio::sync::Mutex<Option<HeldCandidateStream>>>,
);

struct EngineHost {
    rt: Runtime,
    next_id: AtomicU64,
    jobs: Mutex<HashMap<u64, JobControl>>,
    inspects: Mutex<HashMap<u64, InspectControl>>,
    held_streams: Mutex<HashMap<u64, HeldStreamEntry>>,
    events: Mutex<VecDeque<FfiEvent>>,
    db: Mutex<Option<EngineDb>>,
    global_limiter: Arc<SpeedLimiter>,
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
        inspects: Mutex::new(HashMap::new()),
        held_streams: Mutex::new(HashMap::new()),
        events: Mutex::new(VecDeque::new()),
        db: Mutex::new(None),
        global_limiter: Arc::new(SpeedLimiter::new(0)),
    })
}

fn take_held_stream(
    held_id: Option<u64>,
) -> Option<Arc<tokio::sync::Mutex<Option<HeldCandidateStream>>>> {
    let hid = held_id.filter(|&v| v > 0)?;
    let mut guard = host().held_streams.lock().ok()?;
    let now = std::time::Instant::now();
    guard.retain(|_, (created, _)| now.duration_since(*created) < std::time::Duration::from_secs(30));
    guard.remove(&hid).map(|(_, s)| s)
}

/// Updates the process-wide aggregate bandwidth limit shared across all active
/// native HTTP/HTTPS transfers (`0` = unlimited). Takes effect immediately on
/// running jobs without restarting them.
#[no_mangle]
pub extern "C" fn pak_set_global_speed_limit(rate_bps: u64) {
    host().global_limiter.set_rate(rate_bps);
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
    let cancel_notify = Arc::new(Notify::new());
    if let Ok(mut jobs) = host().jobs.lock() {
        jobs.insert(id, (cancel.clone(), cancel_notify.clone()));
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
    let task_uuid = req
        .task_uuid
        .as_deref()
        .map(str::trim)
        .unwrap_or("")
        .to_string();
    let generation = req.generation.unwrap_or(1).max(1);
    let mut starting_rev = req.checkpoint_revision.unwrap_or(0);
    let save_dir_pb = PathBuf::from(&req.save_dir);

    let mut saved_segments = req.saved_segments;
    let mut expected_identity = req.expected_identity;
    let mut locked_filename = req
        .locked_filename
        .as_deref()
        .map(str::trim)
        .unwrap_or("")
        .to_string();

    // P1-B: Authoritative SQLite lookup by immutable `task_uuid` first, then
    // legacy `persistent_task_id` — NEVER requiring `rec.url == req.url` because
    // URLs in SQLite are allowlist-redacted and may be refreshed on expiry!
    if let Ok(guard) = host().db.lock() {
        if let Some(ref db) = *guard {
            let db_lookup = if !task_uuid.is_empty() {
                db.get_task_by_uuid(&task_uuid)
                    .ok()
                    .flatten()
                    .or_else(|| db.get_task(persistent_task_id).ok().flatten())
            } else {
                db.get_task(persistent_task_id).ok().flatten()
            };
            if let Some((rec, db_id)) = db_lookup {
                if rec.save_dir == save_dir_pb {
                    if rec.checkpoint_revision > starting_rev {
                        starting_rev = rec.checkpoint_revision;
                    }
                    if locked_filename.is_empty() && !rec.locked_filename.is_empty() {
                        locked_filename = rec.locked_filename.clone();
                    }
                    // Authoritative SQLite segments win when client omitted them or
                    // holds a strictly older checkpoint revision.
                    let client_stale = req.checkpoint_revision.unwrap_or(0) < rec.checkpoint_revision;
                    if (saved_segments.as_ref().is_none_or(|s| s.is_empty()) || client_stale)
                        && !rec.segments.is_empty()
                    {
                        saved_segments = Some(rec.segments);
                    }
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

    let rec_url = req.url.clone();
    let rec_save_dir = save_dir_pb.clone();
    let effective_filename = if !locked_filename.is_empty() {
        Some(locked_filename.clone())
    } else {
        req.filename.clone()
    };
    let rec_filename = effective_filename
        .clone()
        .unwrap_or_else(|| "download.bin".to_string());
    let rec_locked_filename = if locked_filename.is_empty() {
        rec_filename.clone()
    } else {
        locked_filename
    };
    let rec_sha = req.expected_sha256.clone();
    let rec_uuid = task_uuid.clone();
    let rec_recovery = req.recovery_state.clone();
    let cp_rev = Arc::new(AtomicU64::new(starting_rev));

    let cfg = DownloadConfig {
        url: req.url,
        save_dir: save_dir_pb,
        filename: effective_filename,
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
        global_limiter: Some(host().global_limiter.clone()),
        cancel_notify: Some(cancel_notify),
        task_id: req.task_id,
        held_stream: take_held_stream(req.held_stream_id),
    };

    let (tx, mut rx) = mpsc::unbounded_channel::<ProgressSnapshot>();
    host().rt.spawn(async move {
        let last_snap = Arc::new(Mutex::new(None::<ProgressSnapshot>));
        let last_snap_fwd = Arc::clone(&last_snap);
        let fwd_url = rec_url.clone();
        let fwd_dir = rec_save_dir.clone();
        let fwd_name = rec_filename.clone();
        let fwd_locked = rec_locked_filename.clone();
        let fwd_sha = rec_sha.clone();
        let fwd_uuid = rec_uuid.clone();
        let fwd_recovery = rec_recovery.clone();
        let fwd_cp_rev = Arc::clone(&cp_rev);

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

                let rev_now = if should_checkpoint {
                    wrote_initial = true;
                    last_cp_at = std::time::Instant::now();
                    last_cp_bytes = snap.downloaded_bytes;
                    let next_rev = fwd_cp_rev.fetch_add(1, Ordering::SeqCst) + 1;
                    if let Ok(guard) = host().db.lock() {
                        if let Some(ref db) = *guard {
                            let rec = DownloadRecord {
                                id: persistent_task_id,
                                task_uuid: fwd_uuid.clone(),
                                url: fwd_url.clone(),
                                filename: fwd_name.clone(),
                                locked_filename: fwd_locked.clone(),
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
                                checkpoint_revision: next_rev,
                                generation,
                                recovery_state: fwd_recovery.clone(),
                                segments: snap.segments.clone(),
                                ..Default::default()
                            };
                            let _ = db.upsert_task_durable(&rec, snap.identity.as_ref(), false);
                        }
                    }
                    next_rev
                } else {
                    fwd_cp_rev.load(Ordering::SeqCst)
                };

                if let Ok(mut guard) = last_snap_fwd.lock() {
                    *guard = Some(snap.clone());
                }

                push_event(FfiEvent::Progress {
                    id,
                    generation,
                    checkpoint_revision: rev_now,
                    downloaded_bytes: snap.downloaded_bytes,
                    total_bytes: snap.total_bytes,
                    speed_bps: snap.speed_bps,
                    active_connections: snap.active_connections,
                    segments: snap.segments,
                    identity: snap.identity.map(Box::new),
                });
            }
        });

        let result = download_file(cfg, cancel, Some(tx)).await;
        let _ = forwarder.await;

        if let Ok(mut jobs) = host().jobs.lock() {
            jobs.remove(&id);
        }

        let final_snap = last_snap.lock().ok().and_then(|g| g.clone());
        let persist_terminal = |status: DownloadStatus, err_msg: Option<String>, clear_segs: bool| -> u64 {
            let next_rev = cp_rev.fetch_add(1, Ordering::SeqCst) + 1;
            if let Ok(guard) = host().db.lock() {
                if let Some(ref db) = *guard {
                    if let Some(ref snap) = final_snap {
                        let rec = DownloadRecord {
                            id: persistent_task_id,
                            task_uuid: rec_uuid.clone(),
                            url: rec_url.clone(),
                            filename: rec_filename.clone(),
                            locked_filename: rec_locked_filename.clone(),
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
                            checkpoint_revision: next_rev,
                            generation,
                            recovery_state: rec_recovery.clone(),
                            segments: if clear_segs {
                                Vec::new()
                            } else {
                                snap.segments.clone()
                            },
                            ..Default::default()
                        };
                        let _ = db.upsert_task_durable(&rec, snap.identity.as_ref(), true);
                    }
                }
            }
            next_rev
        };

        match result {
            Ok(path) => {
                let rev = persist_terminal(DownloadStatus::Completed, None, true);
                push_event(FfiEvent::Completed {
                    id,
                    generation,
                    checkpoint_revision: rev,
                    final_path: path.to_string_lossy().into_owned(),
                });
            }
            Err(pak_core::PakError::Cancelled) => {
                let rev = persist_terminal(DownloadStatus::Paused, None, false);
                push_event(FfiEvent::Cancelled {
                    id,
                    generation,
                    checkpoint_revision: rev,
                });
            }
            Err(e) => {
                let reason = e.classify();
                // P1-C: Only clear SQLite segments when a completed file failed
                // integrity verification and was quarantined; preserve valid
                // partial checkpoints on ServerChangedFile / LocalPartial* / RangeNotSupported!
                let clear_segs = matches!(reason, InterruptionReason::ChecksumMismatch);
                let rev = persist_terminal(DownloadStatus::Failed, Some(e.to_string()), clear_segs);
                if let Ok(guard) = host().db.lock() {
                    if let Some(ref db) = *guard {
                        let _ = db.append_diagnostic(persistent_task_id, "failed", &e.to_string());
                    }
                }
                push_event(FfiEvent::Failed {
                    id,
                    generation,
                    checkpoint_revision: rev,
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
        if let Some((flag, notify)) = jobs.get(&id) {
            flag.store(true, Ordering::Relaxed);
            notify.notify_waiters();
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

#[derive(Deserialize)]
struct TorrentRequest {
    source: String,
    save_dir: String,
    only_files: Option<Vec<usize>>,
    seed_ratio_limit: Option<f64>,
    allow_public_trackers: Option<bool>,
    timeout_secs: Option<u64>,
    inspect_id: Option<u64>,
}

/// Inspects a BitTorrent / Magnet source and returns JSON file list (`name`, `info_hash`, `files`, `is_private`).
/// Caller must free with `pak_free_string`.
#[no_mangle]
pub extern "C" fn pak_inspect_torrent(json_ptr: *const c_char) -> *mut c_char {
    let json = if json_ptr.is_null() {
        "{\"ok\":false,\"error\":\"Null payload\"}".to_string()
    } else {
        let raw = unsafe { CStr::from_ptr(json_ptr) }.to_string_lossy();
        match serde_json::from_str::<TorrentRequest>(&raw) {
            Ok(req) => {
                let cancel = Arc::new(AtomicBool::new(false));
                let status = Arc::new(Mutex::new(TorrentInspectStatus::default()));
                let iid = req.inspect_id.unwrap_or(0);
                if iid > 0 {
                    if let Ok(mut guard) = host().inspects.lock() {
                        guard.insert(iid, (cancel.clone(), status.clone()));
                    }
                }
                let opts = TorrentInspectOptions {
                    allow_public_trackers: req.allow_public_trackers.unwrap_or(false),
                    timeout: std::time::Duration::from_secs(req.timeout_secs.unwrap_or(30).clamp(3, 120)),
                    cancel,
                    status: Some(status),
                };
                let res = host()
                    .rt
                    .block_on(inspect_torrent_with_options(
                        req.source,
                        PathBuf::from(req.save_dir),
                        opts,
                    ));
                if iid > 0 {
                    if let Ok(mut guard) = host().inspects.lock() {
                        guard.remove(&iid);
                    }
                }
                match res {
                    Ok(info) => serde_json::json!({ "ok": true, "info": info }).to_string(),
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

/// Cancels an active torrent metadata inspection by `inspect_id`.
#[no_mangle]
pub extern "C" fn pak_cancel_torrent_inspect(inspect_id: u64) -> bool {
    if inspect_id == 0 {
        return false;
    }
    if let Ok(guard) = host().inspects.lock() {
        if let Some((cancel, _)) = guard.get(&inspect_id) {
            cancel.store(true, Ordering::Relaxed);
            return true;
        }
    }
    false
}

/// Polls the live stage/elapsed status of an active torrent metadata inspection.
/// Caller must free with `pak_free_string`.
#[no_mangle]
pub extern "C" fn pak_inspect_torrent_status(inspect_id: u64) -> *mut c_char {
    let json = if let Ok(guard) = host().inspects.lock() {
        if let Some((_, status)) = guard.get(&inspect_id) {
            if let Ok(st) = status.lock() {
                serde_json::json!({ "ok": true, "status": *st }).to_string()
            } else {
                "{\"ok\":false}".to_string()
            }
        } else {
            "{\"ok\":false,\"status\":{\"stage\":\"idle\",\"done\":true}}".to_string()
        }
    } else {
        "{\"ok\":false}".to_string()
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
    let cancel_notify = Arc::new(Notify::new());
    if let Ok(mut jobs) = host().jobs.lock() {
        jobs.insert(id, (cancel.clone(), cancel_notify));
    }

    let (tx, mut rx) = mpsc::unbounded_channel::<TorrentProgress>();
    host().rt.spawn(async move {
        let forwarder = tokio::spawn(async move {
            while let Some(tp) = rx.recv().await {
                push_event(FfiEvent::Progress {
                    id,
                    generation: 1,
                    checkpoint_revision: 0,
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
            req.allow_public_trackers.unwrap_or(false),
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
                generation: 1,
                checkpoint_revision: 0,
                final_path: name,
            }),
            Err(pak_core::PakError::Cancelled) => push_event(FfiEvent::Cancelled {
                id,
                generation: 1,
                checkpoint_revision: 0,
            }),
            Err(e) => push_event(FfiEvent::Failed {
                id,
                generation: 1,
                checkpoint_revision: 0,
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
    pak_adblock_check_kind(url_ptr, source_url_ptr, req_type_ptr) != 0
}

/// Returns block classification: `0` = allow, `1` = ad, `2` = tracker.
#[no_mangle]
pub extern "C" fn pak_adblock_check_kind(
    url_ptr: *const c_char,
    source_url_ptr: *const c_char,
    req_type_ptr: *const c_char,
) -> i32 {
    if url_ptr.is_null() {
        return 0;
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
    adblock_engine::check_block_kind(url.as_ref(), source_url.as_ref(), req_type.as_ref()) as i32
}

#[no_mangle]
pub extern "C" fn pak_adblock_check_detail(
    url_ptr: *const c_char,
    source_url_ptr: *const c_char,
    req_type_ptr: *const c_char,
) -> i32 {
    if url_ptr.is_null() {
        return 0;
    }
    let url = unsafe { CStr::from_ptr(url_ptr) }.to_string_lossy();
    let source = if source_url_ptr.is_null() {
        std::borrow::Cow::Borrowed("")
    } else {
        unsafe { CStr::from_ptr(source_url_ptr) }.to_string_lossy()
    };
    let req_type = if req_type_ptr.is_null() {
        std::borrow::Cow::Borrowed("other")
    } else {
        unsafe { CStr::from_ptr(req_type_ptr) }.to_string_lossy()
    };
    adblock_engine::check_network_detail(url.as_ref(), source.as_ref(), req_type.as_ref())
}

/// Initializes versioned `.dat` adblock cache with `.bak` corruption recovery.
/// Caller must free with `pak_free_string`.
#[no_mangle]
pub extern "C" fn pak_adblock_init_cache(
    cache_dir_ptr: *const c_char,
    extra_rules_ptr: *const c_char,
) -> *mut c_char {
    let json = if cache_dir_ptr.is_null() {
        "{\"ok\":false,\"error\":\"Null cache dir\"}".to_string()
    } else {
        let dir = PathBuf::from(unsafe { CStr::from_ptr(cache_dir_ptr) }.to_string_lossy().as_ref());
        let extra = if extra_rules_ptr.is_null() {
            String::new()
        } else {
            unsafe { CStr::from_ptr(extra_rules_ptr) }.to_string_lossy().into_owned()
        };
        match adblock_engine::init_cache_dir_checked(&dir, &extra) {
            Ok(status) => serde_json::json!({ "ok": true, "status": status }).to_string(),
            Err(e) => serde_json::json!({ "ok": false, "error": e }).to_string(),
        }
    };
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"ok\":false}").unwrap())
        .into_raw()
}

/// Rebuilds and atomically persists custom user/network adblock rules with rollback on error.
/// Caller must free with `pak_free_string`.
#[no_mangle]
pub extern "C" fn pak_adblock_reload_rules(
    cache_dir_ptr: *const c_char,
    extra_rules_ptr: *const c_char,
) -> *mut c_char {
    let json = if cache_dir_ptr.is_null() {
        "{\"ok\":false,\"error\":\"Null cache dir\"}".to_string()
    } else {
        let dir = PathBuf::from(unsafe { CStr::from_ptr(cache_dir_ptr) }.to_string_lossy().as_ref());
        let extra = if extra_rules_ptr.is_null() {
            String::new()
        } else {
            unsafe { CStr::from_ptr(extra_rules_ptr) }.to_string_lossy().into_owned()
        };
        match adblock_engine::reload_and_persist(&dir, &extra) {
            Ok(status) => serde_json::json!({ "ok": true, "status": status }).to_string(),
            Err(e) => serde_json::json!({ "ok": false, "error": e }).to_string(),
        }
    };
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"ok\":false}").unwrap())
        .into_raw()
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

/// Returns generic cosmetic CSS hiding rules for observed DOM classes and IDs.
/// Caller must free with `pak_free_string`.
#[no_mangle]
pub extern "C" fn pak_adblock_hidden_class_id_css(
    url_ptr: *const c_char,
    classes_json_ptr: *const c_char,
    ids_json_ptr: *const c_char,
    exceptions_json_ptr: *const c_char,
) -> *mut c_char {
    let css = if url_ptr.is_null() {
        String::new()
    } else {
        let url = unsafe { CStr::from_ptr(url_ptr) }.to_string_lossy();
        let classes: Vec<String> = if classes_json_ptr.is_null() {
            Vec::new()
        } else {
            serde_json::from_str(
                unsafe { CStr::from_ptr(classes_json_ptr) }.to_string_lossy().as_ref(),
            )
            .unwrap_or_default()
        };
        let ids: Vec<String> = if ids_json_ptr.is_null() {
            Vec::new()
        } else {
            serde_json::from_str(
                unsafe { CStr::from_ptr(ids_json_ptr) }.to_string_lossy().as_ref(),
            )
            .unwrap_or_default()
        };
        let exceptions: Vec<String> = if exceptions_json_ptr.is_null() {
            Vec::new()
        } else {
            serde_json::from_str(
                unsafe { CStr::from_ptr(exceptions_json_ptr) }.to_string_lossy().as_ref(),
            )
            .unwrap_or_default()
        };
        adblock_engine::hidden_class_id_css(url.as_ref(), &classes, &ids, &exceptions)
    };
    CString::new(css)
        .unwrap_or_else(|_| CString::new("").unwrap())
        .into_raw()
}

/// Returns uBO-compatible scriptlets JS for the given page URL.
/// Caller must free with `pak_free_string`.
#[no_mangle]
pub extern "C" fn pak_adblock_scriptlet_js(url_ptr: *const c_char) -> *mut c_char {
    let js = if url_ptr.is_null() {
        String::new()
    } else {
        let url = unsafe { CStr::from_ptr(url_ptr) }.to_string_lossy();
        adblock_engine::cosmetic_scriptlet_js(url.as_ref())
    };
    CString::new(js)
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

#[derive(Deserialize)]
struct ProbeCandidateRequest {
    #[serde(default)]
    mode: String, // "probe" (default), "verify_existing", "drop_held"
    #[serde(default)]
    url: String,
    #[serde(default)]
    save_dir: String,
    filename: Option<String>,
    user_agent: Option<String>,
    referer: Option<String>,
    cookies: Option<String>,
    proxy_url: Option<String>,
    expected_identity: Option<DownloadIdentity>,
    #[serde(default)]
    saved_bytes: u64,
    saved_segments: Option<Vec<Segment>>,
    part_path: Option<String>,
    pinned_validator: Option<String>,
    single_use_start: Option<u64>,
    single_use_end: Option<u64>,
    held_stream_id: Option<u64>,
}

/// Strict RFC 9110 replacement candidate verifier, single-use stream holder,
/// and consented existing-partial byte-for-byte verifier (P2-B).
/// Caller must free returned JSON string with `pak_free_string`.
#[no_mangle]
pub extern "C" fn pak_probe_candidate(json_ptr: *const c_char) -> *mut c_char {
    let json = if json_ptr.is_null() {
        "{\"ok\":false,\"error\":\"Null payload\"}".to_string()
    } else {
        let raw = unsafe { CStr::from_ptr(json_ptr) }.to_string_lossy();
        match serde_json::from_str::<ProbeCandidateRequest>(&raw) {
            Ok(req) => match req.mode.as_str() {
                "drop_held" => {
                    let dropped = take_held_stream(req.held_stream_id).is_some();
                    serde_json::json!({ "ok": true, "dropped": dropped }).to_string()
                }
                "verify_existing" => {
                    let part_path = PathBuf::from(req.part_path.unwrap_or_default());
                    let segs = req.saved_segments.unwrap_or_default();
                    let pinned = req.pinned_validator.unwrap_or_default();
                    let defaults = DownloadConfig::default();
                    let cfg = DownloadConfig {
                        url: req.url,
                        save_dir: PathBuf::from(req.save_dir),
                        filename: req.filename,
                        user_agent: req
                            .user_agent
                            .filter(|s| !s.is_empty())
                            .unwrap_or(defaults.user_agent),
                        referer: req.referer.filter(|s| !s.is_empty()),
                        cookies: req.cookies.filter(|s| !s.is_empty()),
                        proxy_url: req.proxy_url.filter(|s| !s.is_empty()),
                        ..Default::default()
                    };
                    let cancel = Arc::new(AtomicBool::new(false));
                    match host().rt.block_on(verify_existing_partial_against_candidate(
                        &cfg, &part_path, &segs, &pinned, cancel,
                    )) {
                        Ok((matched, verified_bytes, detail)) => serde_json::json!({
                            "ok": true,
                            "verified_match": matched,
                            "verified_bytes": verified_bytes,
                            "detail": detail,
                        })
                        .to_string(),
                        Err(e) => serde_json::json!({ "ok": false, "error": e.to_string() }).to_string(),
                    }
                }
                _ => {
                    let defaults = DownloadConfig::default();
                    let cfg = DownloadConfig {
                        url: req.url,
                        save_dir: PathBuf::from(req.save_dir),
                        filename: req.filename,
                        user_agent: req
                            .user_agent
                            .filter(|s| !s.is_empty())
                            .unwrap_or(defaults.user_agent),
                        referer: req.referer.filter(|s| !s.is_empty()),
                        cookies: req.cookies.filter(|s| !s.is_empty()),
                        proxy_url: req.proxy_url.filter(|s| !s.is_empty()),
                        ..Default::default()
                    };
                    let single_range = match (req.single_use_start, req.single_use_end) {
                        (Some(s), Some(e)) if e > s => Some((s, e)),
                        _ => None,
                    };
                    let if_range = req
                        .expected_identity
                        .as_ref()
                        .and_then(|id| id.strong_etag());
                    match host().rt.block_on(probe_candidate(&cfg, single_range, if_range)) {
                        Ok((mut cand, held)) => {
                            let mut decision = if let Some(ref expected) = req.expected_identity {
                                expected.validate_replacement(&cand, req.saved_bytes)
                            } else {
                                ReplacementDecision::InsufficientProof {
                                    code: "missing_original_identity".into(),
                                    reason: "Original download identity is unavailable.".into(),
                                    can_verify_existing: cand.etag.as_deref().is_some_and(|e| !e.starts_with("W/")) && cand.resumable,
                                    pinned_validator: cand.etag.clone().filter(|e| !e.starts_with("W/")),
                                    candidate_host: String::new(),
                                    estimated_verify_bytes: req.saved_bytes,
                                }
                            };
                            if let (
                                ReplacementDecision::SafeAutoResume { held_stream_id, .. },
                                Some(stream),
                            ) = (&mut decision, held)
                            {
                                let hid = host().next_id.fetch_add(1, Ordering::Relaxed);
                                if let Ok(mut guard) = host().held_streams.lock() {
                                    let now = std::time::Instant::now();
                                    guard.retain(|_, (c, _)| {
                                        now.duration_since(*c) < std::time::Duration::from_secs(30)
                                    });
                                    guard.insert(
                                        hid,
                                        (now, Arc::new(tokio::sync::Mutex::new(Some(stream)))),
                                    );
                                    cand.held_stream_id = Some(hid);
                                    *held_stream_id = Some(hid);
                                }
                            }
                            serde_json::json!({
                                "ok": true,
                                "candidate": cand,
                                "decision": decision,
                            })
                            .to_string()
                        }
                        Err(pak_core::PakError::InsecureDowngrade) => serde_json::json!({
                            "ok": true,
                            "decision": {
                                "decision": "hard_reject",
                                "code": "insecure_downgrade",
                                "reason": "Blocked insecure HTTPS-to-HTTP redirect for credentialed or signed candidate URL."
                            }
                        })
                        .to_string(),
                        Err(e) => serde_json::json!({ "ok": false, "error": e.to_string() }).to_string(),
                    }
                }
            },
            Err(e) => serde_json::json!({ "ok": false, "error": e.to_string() }).to_string(),
        }
    };
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"ok\":false}").unwrap())
        .into_raw()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    fn poll_events_vec() -> Vec<serde_json::Value> {
        let ptr = pak_poll_events();
        assert!(!ptr.is_null());
        let raw = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
        pak_free_string(ptr);
        serde_json::from_str(&raw).unwrap_or_default()
    }

    #[test]
    fn ffi_start_progress_complete_cancel_error_and_handle_cleanup() {
        let payload: Vec<u8> = (0..(256 * 1024)).map(|i| (i % 229) as u8).collect();
        let data = Arc::new(payload.clone());

        let url = host().rt.block_on(async {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            let d = data.clone();
            tokio::spawn(async move {
                while let Ok((mut sock, _)) = listener.accept().await {
                    let bytes = d.clone();
                    tokio::spawn(async move {
                        let mut buf = vec![0u8; 4096];
                        let n = match sock.read(&mut buf).await {
                            Ok(n) if n > 0 => n,
                            _ => return,
                        };
                        let req = String::from_utf8_lossy(&buf[..n]);
                        if req.contains("GET /missing") {
                            let _ = sock
                                .write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                                .await;
                            return;
                        }
                        let total = bytes.len();
                        let mut range_hdr = None;
                        for line in req.lines() {
                            if line.to_ascii_lowercase().starts_with("range:") {
                                range_hdr = Some(line[6..].trim().to_string());
                            }
                        }
                        if let Some(r) = range_hdr.and_then(|s| s.strip_prefix("bytes=").map(str::to_string)) {
                            let parts: Vec<&str> = r.split('-').collect();
                            let s: usize = parts[0].parse().unwrap_or(0);
                            let e: usize = parts
                                .get(1)
                                .and_then(|v| v.parse().ok())
                                .unwrap_or(total - 1)
                                .min(total - 1);
                            let slice = &bytes[s..=e];
                            let hdr = format!(
                                "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {}-{}/{}\r\nAccept-Ranges: bytes\r\nETag: \"ffi-v1\"\r\nConnection: close\r\n\r\n",
                                slice.len(), s, e, total
                            );
                            let _ = sock.write_all(hdr.as_bytes()).await;
                            let _ = sock.write_all(slice).await;
                            return;
                        }
                        let hdr = format!(
                            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\nETag: \"ffi-v1\"\r\nConnection: close\r\n\r\n",
                            total
                        );
                        let _ = sock.write_all(hdr.as_bytes()).await;
                        let _ = sock.write_all(&bytes).await;
                    });
                }
            });
            format!("http://127.0.0.1:{}", addr.port())
        });

        let dir = std::env::temp_dir().join(format!("pak_ffi_int_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let _ = poll_events_vec();
        pak_set_global_speed_limit(0);

        // 1. Invalid inputs return 0 safely
        assert_eq!(pak_start_download(std::ptr::null()), 0);
        let bad_json = CString::new("{invalid").unwrap();
        assert_eq!(pak_start_download(bad_json.as_ptr()), 0);
        assert!(!pak_cancel_download(999_999));

        // 2. Valid download completes with exact bytes
        let req1 = CString::new(
            serde_json::json!({
                "task_id": 1001,
                "url": format!("{url}/ok.bin"),
                "save_dir": dir.to_string_lossy(),
                "filename": "ok.bin",
                "max_connections": 2
            })
            .to_string(),
        )
        .unwrap();
        let id1 = pak_start_download(req1.as_ptr());
        assert!(id1 > 0);

        let mut completed = false;
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline && !completed {
            for ev in poll_events_vec() {
                if ev["id"].as_u64() == Some(id1) && ev["type"] == "completed" {
                    completed = true;
                }
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        assert!(completed, "FFI download did not emit completed event");
        assert_eq!(std::fs::read(dir.join("ok.bin")).unwrap(), payload);

        // 3. 404 error emits structured failed event
        let req_err = CString::new(
            serde_json::json!({
                "task_id": 1002,
                "url": format!("{url}/missing"),
                "save_dir": dir.to_string_lossy(),
                "filename": "missing.bin"
            })
            .to_string(),
        )
        .unwrap();
        let id_err = pak_start_download(req_err.as_ptr());
        assert!(id_err > 0);

        let mut failed_reason = String::new();
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline && failed_reason.is_empty() {
            for ev in poll_events_vec() {
                if ev["id"].as_u64() == Some(id_err) && ev["type"] == "failed" {
                    failed_reason = ev["reason"]["kind"].as_str().unwrap_or("").to_string();
                }
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        assert_eq!(failed_reason, "not_found");

        // 4. Throttled cancel wakes promptly & cleans up handle
        pak_set_global_speed_limit(4096);
        let req_cancel = CString::new(
            serde_json::json!({
                "task_id": 1003,
                "url": format!("{url}/slow.bin"),
                "save_dir": dir.to_string_lossy(),
                "filename": "slow.bin",
                "max_connections": 1
            })
            .to_string(),
        )
        .unwrap();
        let id_cancel = pak_start_download(req_cancel.as_ptr());
        assert!(id_cancel > 0);
        std::thread::sleep(Duration::from_millis(80));
        assert!(pak_cancel_download(id_cancel));

        let mut cancelled = false;
        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline && !cancelled {
            for ev in poll_events_vec() {
                if ev["id"].as_u64() == Some(id_cancel) && ev["type"] == "cancelled" {
                    cancelled = true;
                }
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(cancelled, "FFI throttled download did not cancel promptly");
        assert!(!pak_cancel_download(id_cancel));

        pak_set_global_speed_limit(0);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
