use crate::error::PakError;
use librqbit::dht::DhtPersistenceConfig;
use librqbit::{
    torrent_from_bytes, AddTorrent, AddTorrentOptions, AddTorrentResponse, DhtSessionConfig,
    Magnet, Session, SessionOptions, SessionPersistenceConfig,
};
use serde::Serialize;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};
use tokio::sync::{broadcast, mpsc, OnceCell};

static SHARED_SESSION: OnceCell<Arc<Session>> = OnceCell::const_new();
static PRIVATE_SESSION: OnceCell<Arc<Session>> = OnceCell::const_new();

/// Curated fast public UDP/HTTP trackers (from ngosang/trackerslist best list).
/// STRICTLY opt-in: never appended automatically, never appended to BEP-27 private
/// torrents or torrents with unknown privacy status unless explicitly enabled by user.
pub const OPTIONAL_PUBLIC_TRACKERS: &[&str] = &[
    "udp://tracker.opentrackr.org:1337/announce",
    "udp://open.stealth.si:80/announce",
    "udp://tracker.torrent.eu.org:451/announce",
    "udp://exodus.desync.com:6969/announce",
    "udp://tracker.openbittorrent.com:6969/announce",
    "udp://open.demonii.com:1337/announce",
    "udp://tracker.moeking.me:6969/announce",
    "udp://explodie.org:6969/announce",
    "udp://tracker1.bt.moack.co.kr:80/announce",
    "udp://tracker.tiny-vps.com:6969/announce",
    "https://tracker.tamersunion.org:443/announce",
    "http://tracker.opentrackr.org:1337/announce",
];

#[derive(Clone, Debug, Serialize)]
pub struct TorrentProgress {
    pub name: String,
    pub downloaded_bytes: u64,
    pub total_bytes: u64,
    pub uploaded_bytes: u64,
    pub speed_bps: u64,
    pub peers: usize,
    pub finished: bool,
}

#[derive(Clone, Debug, Serialize)]
pub struct TorrentFileEntry {
    pub index: usize,
    pub name: String,
    pub length: u64,
}

#[derive(Clone, Debug, Serialize)]
pub struct TorrentInspectInfo {
    pub name: String,
    pub info_hash: String,
    pub total_bytes: u64,
    pub files: Vec<TorrentFileEntry>,
    pub is_private: bool,
    pub source_kind: String,
    pub from_cache: bool,
}

#[derive(Clone, Debug, Serialize)]
pub struct TorrentInspectStatus {
    pub stage: String,
    pub message: String,
    pub elapsed_ms: u64,
    pub peers: usize,
    pub done: bool,
}

impl Default for TorrentInspectStatus {
    fn default() -> Self {
        Self {
            stage: "validating".to_string(),
            message: "Validating torrent source...".to_string(),
            elapsed_ms: 0,
            peers: 0,
            done: false,
        }
    }
}

#[derive(Clone, Debug)]
pub struct TorrentInspectOptions {
    /// Strictly opt-in; NEVER applied to private torrents or when false.
    pub allow_public_trackers: bool,
    pub timeout: Duration,
    pub cancel: Arc<AtomicBool>,
    pub status: Option<Arc<Mutex<TorrentInspectStatus>>>,
}

impl Default for TorrentInspectOptions {
    fn default() -> Self {
        Self {
            allow_public_trackers: false,
            timeout: Duration::from_secs(30),
            cancel: Arc::new(AtomicBool::new(false)),
            status: None,
        }
    }
}

fn infohash_cache() -> &'static Mutex<HashMap<String, TorrentInspectInfo>> {
    static CACHE: OnceLock<Mutex<HashMap<String, TorrentInspectInfo>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

type InFlightTx = broadcast::Sender<Result<TorrentInspectInfo, String>>;

fn inflight_inspects() -> &'static Mutex<HashMap<String, InFlightTx>> {
    static INFLIGHT: OnceLock<Mutex<HashMap<String, InFlightTx>>> = OnceLock::new();
    INFLIGHT.get_or_init(|| Mutex::new(HashMap::new()))
}

fn set_status(
    slot: &Option<Arc<Mutex<TorrentInspectStatus>>>,
    started: Instant,
    stage: &str,
    message: &str,
    peers: usize,
    done: bool,
) {
    if let Some(s) = slot {
        if let Ok(mut guard) = s.lock() {
            guard.stage = stage.to_string();
            guard.message = message.to_string();
            guard.elapsed_ms = started.elapsed().as_millis() as u64;
            guard.peers = peers;
            guard.done = done;
        }
    }
}

/// Checks BEP-27 `private=1` inside raw bencoded `info` dictionary bytes.
pub fn detect_bep27_private(raw_info_bytes: &[u8]) -> bool {
    const NEEDLE: &[u8] = b"7:privatei1e";
    raw_info_bytes
        .windows(NEEDLE.len())
        .any(|w| w == NEEDLE)
}

/// Extracts normalized lowercase hex infohash from a `magnet:` URI when present.
pub fn extract_magnet_infohash(source: &str) -> Option<String> {
    let trimmed = source.trim();
    if !trimmed.to_ascii_lowercase().starts_with("magnet:") {
        return None;
    }
    if let Ok(m) = Magnet::parse(trimmed) {
        if let Some(ih) = m.as_id20() {
            return Some(ih.as_string().to_ascii_lowercase());
        }
    }
    None
}

/// Computes optional tracker augmentation strictly respecting BEP-27 privacy rules.
pub fn compute_tracker_augmentation(
    is_private: Option<bool>,
    allow_public_trackers: bool,
) -> Option<Vec<String>> {
    if !allow_public_trackers {
        return None;
    }
    // BEP 27: Never append public trackers to private torrents OR unknown-privacy sources.
    if is_private != Some(false) {
        return None;
    }
    Some(
        OPTIONAL_PUBLIC_TRACKERS
            .iter()
            .map(|s| (*s).to_string())
            .collect(),
    )
}

/// Centralized tracker augmentation resolver for magnet inspection so the
/// execution path obeys the exact same BEP-27 privacy invariant as downloads:
/// unknown-privacy magnets (metadata not yet resolved) and private torrents
/// NEVER have public trackers appended automatically.
pub fn resolve_magnet_inspect_trackers(
    source: &str,
    allow_public_trackers: bool,
) -> Option<Vec<String>> {
    let known_private = extract_magnet_infohash(source).and_then(|ih| {
        infohash_cache()
            .lock()
            .ok()
            .and_then(|c| c.get(&ih).map(|i| i.is_private))
    });
    compute_tracker_augmentation(known_private, allow_public_trackers)
}

/// Parses `.torrent` metainfo bytes locally in milliseconds (zero network I/O).
pub fn parse_torrent_bytes_local(
    bytes: &[u8],
    source_kind: &str,
) -> Result<TorrentInspectInfo, PakError> {
    let meta = torrent_from_bytes(bytes)
        .map_err(|e| PakError::InvalidUrl(format!("Invalid .torrent metadata: {e}")))?;
    let is_private = detect_bep27_private(meta.info.raw_bytes.as_ref());
    let validated = meta
        .info
        .data
        .validate()
        .map_err(|e| PakError::InvalidUrl(format!("Invalid .torrent info dict: {e}")))?;

    let mut files = Vec::new();
    let mut total_bytes = 0u64;
    for (idx, fd) in validated.iter_file_details().enumerate() {
        total_bytes = total_bytes.saturating_add(fd.len);
        files.push(TorrentFileEntry {
            index: idx,
            name: fd.filename.to_string(),
            length: fd.len,
        });
    }
    let name = validated
        .name()
        .map(|s| s.to_string())
        .unwrap_or_else(|| "Torrent Download".to_string());

    Ok(TorrentInspectInfo {
        name,
        info_hash: meta.info_hash.as_string(),
        total_bytes,
        files,
        is_private,
        source_kind: source_kind.to_string(),
        from_cache: false,
    })
}

async fn get_or_init_session(base_dir: &PathBuf) -> Result<Arc<Session>, PakError> {
    tokio::fs::create_dir_all(base_dir).await?;
    let state_dir = base_dir.join(".pakdm_rqbit_state");
    tokio::fs::create_dir_all(&state_dir).await?;
    let dht_file = state_dir.join("dht_cache.json");

    let session_res = SHARED_SESSION
        .get_or_try_init(|| async {
            let opts = SessionOptions {
                dht: Some(DhtSessionConfig {
                    persistence: Some(DhtPersistenceConfig {
                        dump_interval: Some(Duration::from_secs(30)),
                        config_filename: Some(dht_file),
                    }),
                    ..Default::default()
                }),
                fastresume: true,
                persistence: Some(SessionPersistenceConfig::Json {
                    folder: Some(state_dir),
                }),
                ..Default::default()
            };
            Session::new_with_opts(base_dir.clone(), opts)
                .await
                .map_err(|e| PakError::InvalidUrl(e.to_string()))
        })
        .await?;

    Ok(Arc::clone(session_res))
}

/// Dedicated BEP-27 private session with DHT disabled so private torrents never
/// leak peers/infohashes via DHT.
async fn get_or_init_private_session(base_dir: &PathBuf) -> Result<Arc<Session>, PakError> {
    tokio::fs::create_dir_all(base_dir).await?;
    let state_dir = base_dir.join(".pakdm_rqbit_private_state");
    tokio::fs::create_dir_all(&state_dir).await?;

    let session_res = PRIVATE_SESSION
        .get_or_try_init(|| async {
            let opts = SessionOptions {
                dht: None,
                fastresume: true,
                persistence: Some(SessionPersistenceConfig::Json {
                    folder: Some(state_dir),
                }),
                ..Default::default()
            };
            Session::new_with_opts(base_dir.clone(), opts)
                .await
                .map_err(|e| PakError::InvalidUrl(e.to_string()))
        })
        .await?;

    Ok(Arc::clone(session_res))
}

fn build_add_torrent(source: &str) -> Result<(AddTorrent<'static>, Option<bool>), PakError> {
    let trimmed = source.trim();
    if trimmed.to_ascii_lowercase().starts_with("magnet:")
        || trimmed.to_ascii_lowercase().starts_with("http://")
        || trimmed.to_ascii_lowercase().starts_with("https://")
    {
        Ok((AddTorrent::from_url(trimmed.to_string()), None))
    } else {
        let bytes = std::fs::read(trimmed)?;
        let is_private = torrent_from_bytes(&bytes)
            .ok()
            .map(|m| detect_bep27_private(m.info.raw_bytes.as_ref()));
        Ok((AddTorrent::from_bytes(bytes), is_private))
    }
}

async fn wait_for_cancel(cancel: Arc<AtomicBool>) {
    loop {
        if cancel.load(Ordering::Relaxed) {
            return;
        }
        tokio::time::sleep(Duration::from_millis(80)).await;
    }
}

/// Inspects a `.torrent` file (instant local parse), remote `.torrent` URL, or `magnet:` URI.
/// Supports cached infohash reuse, duplicate-request coalescing, live staged status,
/// true cancellation, bounded timeout, and BEP-27 private torrent protection.
pub async fn inspect_torrent(
    source: String,
    base_dir: PathBuf,
) -> Result<TorrentInspectInfo, PakError> {
    inspect_torrent_with_options(source, base_dir, TorrentInspectOptions::default()).await
}

pub async fn inspect_torrent_with_options(
    source: String,
    base_dir: PathBuf,
    opts: TorrentInspectOptions,
) -> Result<TorrentInspectInfo, PakError> {
    let started = Instant::now();
    let trimmed = source.trim().to_string();
    if trimmed.is_empty() {
        return Err(PakError::InvalidUrl("Empty torrent source".to_string()));
    }
    if opts.cancel.load(Ordering::Relaxed) {
        set_status(&opts.status, started, "cancelled", "Inspection cancelled.", 0, true);
        return Err(PakError::Cancelled);
    }

    let lower = trimmed.to_ascii_lowercase();

    // 1. Local `.torrent` file — instant synchronous parse (zero network/DHT wait)
    if !lower.starts_with("magnet:")
        && !lower.starts_with("http://")
        && !lower.starts_with("https://")
    {
        set_status(
            &opts.status,
            started,
            "parsing_local",
            "Reading local .torrent metadata...",
            0,
            false,
        );
        let bytes = tokio::fs::read(&trimmed).await?;
        let info = parse_torrent_bytes_local(&bytes, "local_torrent")?;
        if let Ok(mut cache) = infohash_cache().lock() {
            if cache.len() > 64 {
                cache.clear();
            }
            cache.insert(info.info_hash.to_ascii_lowercase(), info.clone());
        }
        set_status(&opts.status, started, "done", "Torrent metadata loaded.", 0, true);
        return Ok(info);
    }

    // 2. Remote `.torrent` URL — fetch bytes and parse locally
    if lower.starts_with("http://") || lower.starts_with("https://") {
        set_status(
            &opts.status,
            started,
            "fetching_torrent_file",
            "Downloading .torrent file...",
            0,
            false,
        );
        let client = reqwest::Client::builder()
            .timeout(opts.timeout.min(Duration::from_secs(20)))
            .build()
            .map_err(PakError::Network)?;
        let req_fut = async {
            let resp = client.get(&trimmed).send().await?.error_for_status()?;
            let bytes = resp.bytes().await?;
            Ok::<bytes::Bytes, PakError>(bytes)
        };
        let bytes = tokio::select! {
            r = req_fut => r?,
            _ = wait_for_cancel(opts.cancel.clone()) => {
                set_status(&opts.status, started, "cancelled", "Inspection cancelled.", 0, true);
                return Err(PakError::Cancelled);
            }
        };
        let info = parse_torrent_bytes_local(bytes.as_ref(), "remote_torrent")?;
        if let Ok(mut cache) = infohash_cache().lock() {
            if cache.len() > 64 {
                cache.clear();
            }
            cache.insert(info.info_hash.to_ascii_lowercase(), info.clone());
        }
        set_status(&opts.status, started, "done", "Remote .torrent parsed.", 0, true);
        return Ok(info);
    }

    // 3. Magnet URI — validate, check cache, coalesce simultaneous requests
    set_status(
        &opts.status,
        started,
        "validating",
        "Validating magnet link...",
        0,
        false,
    );
    let parsed_magnet = Magnet::parse(&trimmed)
        .map_err(|e| PakError::InvalidUrl(format!("Invalid magnet URI: {e}")))?;
    let info_hash_key = parsed_magnet
        .as_id20()
        .map(|h| h.as_string().to_ascii_lowercase())
        .unwrap_or_else(|| lower.clone());

    if let Ok(cache) = infohash_cache().lock() {
        if let Some(hit) = cache.get(&info_hash_key) {
            let mut cached = hit.clone();
            cached.from_cache = true;
            set_status(
                &opts.status,
                started,
                "cached",
                "Loaded from metadata cache.",
                0,
                true,
            );
            return Ok(cached);
        }
    }

    // Coalesce duplicate simultaneous inspect requests for the same infohash.
    let mut subscriber: Option<broadcast::Receiver<Result<TorrentInspectInfo, String>>> = None;
    let mut leader_tx: Option<InFlightTx> = None;
    if let Ok(mut map) = inflight_inspects().lock() {
        if let Some(existing) = map.get(&info_hash_key) {
            subscriber = Some(existing.subscribe());
        } else {
            let (tx, _) = broadcast::channel(4);
            map.insert(info_hash_key.clone(), tx.clone());
            leader_tx = Some(tx);
        }
    }

    if let Some(mut rx) = subscriber {
        set_status(
            &opts.status,
            started,
            "fetching_metadata",
            "Joining active metadata lookup...",
            0,
            false,
        );
        let res = tokio::select! {
            msg = rx.recv() => match msg {
                Ok(Ok(info)) => Ok(info),
                Ok(Err(e)) => Err(PakError::InvalidUrl(e)),
                Err(_) => Err(PakError::InvalidUrl("Shared inspect aborted".to_string())),
            },
            _ = wait_for_cancel(opts.cancel.clone()) => Err(PakError::Cancelled),
            _ = tokio::time::sleep(opts.timeout) => {
                Err(PakError::InvalidUrl("Timed out waiting for peers to share torrent metadata.".to_string()))
            }
        };
        let done_stage = if res.is_ok() { "done" } else { "error" };
        set_status(&opts.status, started, done_stage, "Completed.", 0, true);
        return res;
    }

    let result = inspect_magnet_leader(&trimmed, &base_dir, &opts, started).await;

    if let Ok(mut map) = inflight_inspects().lock() {
        map.remove(&info_hash_key);
    }
    if let Some(tx) = leader_tx {
        let broadcast_val = result.as_ref().cloned().map_err(|e| e.to_string());
        let _ = tx.send(broadcast_val);
    }

    if let Ok(ref info) = result {
        if let Ok(mut cache) = infohash_cache().lock() {
            if cache.len() > 64 {
                cache.clear();
            }
            cache.insert(info.info_hash.to_ascii_lowercase(), info.clone());
        }
    }

    result
}

async fn inspect_magnet_leader(
    trimmed: &str,
    base_dir: &PathBuf,
    opts: &TorrentInspectOptions,
    started: Instant,
) -> Result<TorrentInspectInfo, PakError> {
    set_status(
        &opts.status,
        started,
        "dht_init",
        "Initializing persistent DHT & trackers...",
        0,
        false,
    );
    let session = tokio::select! {
        s = get_or_init_session(base_dir) => s?,
        _ = wait_for_cancel(opts.cancel.clone()) => {
            set_status(&opts.status, started, "cancelled", "Inspection cancelled.", 0, true);
            return Err(PakError::Cancelled);
        }
    };

    set_status(
        &opts.status,
        started,
        "searching_peers",
        "Discovering peers & retrieving metadata...",
        0,
        false,
    );

    // Centralized BEP-27 tracker resolution: unknown privacy magnets and private
    // torrents NEVER append third-party public trackers before metadata resolves.
    let extra_trackers = resolve_magnet_inspect_trackers(trimmed, opts.allow_public_trackers);

    let add = AddTorrent::from_url(trimmed.to_string());
    let add_fut = session.add_torrent(
        add,
        Some(AddTorrentOptions {
            list_only: true,
            overwrite: true,
            trackers: extra_trackers,
            ..Default::default()
        }),
    );

    let resp = tokio::select! {
        r = add_fut => r.map_err(|e| PakError::InvalidUrl(e.to_string()))?,
        _ = wait_for_cancel(opts.cancel.clone()) => {
            set_status(&opts.status, started, "cancelled", "Inspection cancelled.", 0, true);
            return Err(PakError::Cancelled);
        }
        _ = tokio::time::sleep(opts.timeout) => {
            set_status(
                &opts.status,
                started,
                "timeout",
                "No peers responded with metadata within timeout.",
                0,
                true,
            );
            return Err(PakError::InvalidUrl(format!(
                "Timed out after {}s waiting for peers/metadata. Try Retry or Start Full Torrent.",
                opts.timeout.as_secs()
            )));
        }
    };

    match resp {
        AddTorrentResponse::ListOnly(lo) => {
            let is_private = detect_bep27_private(lo.torrent_bytes.as_ref());
            let peers_seen = lo.seen_peers.len();
            let mut files = Vec::new();
            let mut total_bytes = 0u64;
            for (idx, fd) in lo.info.iter_file_details().enumerate() {
                total_bytes = total_bytes.saturating_add(fd.len);
                files.push(TorrentFileEntry {
                    index: idx,
                    name: fd.filename.to_string(),
                    length: fd.len,
                });
            }
            let name = lo
                .info
                .name()
                .map(|s| s.to_string())
                .unwrap_or_else(|| "Torrent Download".to_string());
            set_status(
                &opts.status,
                started,
                "done",
                "Torrent metadata retrieved.",
                peers_seen,
                true,
            );
            Ok(TorrentInspectInfo {
                name,
                info_hash: lo.info_hash.as_string(),
                total_bytes,
                files,
                is_private,
                source_kind: "magnet".to_string(),
                from_cache: false,
            })
        }
        AddTorrentResponse::Added(_, h) | AddTorrentResponse::AlreadyManaged(_, h) => {
            let name = h.name().unwrap_or_else(|| "Torrent Download".to_string());
            let total_bytes = h.stats().total_bytes;
            set_status(&opts.status, started, "done", "Torrent ready.", 0, true);
            Ok(TorrentInspectInfo {
                name,
                info_hash: h.info_hash().as_string(),
                total_bytes,
                files: Vec::new(),
                is_private: false,
                source_kind: "magnet".to_string(),
                from_cache: false,
            })
        }
    }
}

/// Downloads a `magnet:` URI or `.torrent` file path into `save_dir` via the shared `librqbit` session.
pub async fn download_torrent(
    source: String,
    save_dir: PathBuf,
    cancel: Arc<AtomicBool>,
    progress_tx: Option<mpsc::UnboundedSender<TorrentProgress>>,
) -> Result<String, PakError> {
    download_torrent_with_options(source, save_dir, None, 0.0, false, cancel, progress_tx).await
}

/// Downloads with optional selective file indices, seeding ratio limit (`0.0` = stop cleanly on finish),
/// and strict BEP-27 private torrent isolation.
pub async fn download_torrent_with_options(
    source: String,
    save_dir: PathBuf,
    only_files: Option<Vec<usize>>,
    seed_ratio_limit: f64,
    allow_public_trackers: bool,
    cancel: Arc<AtomicBool>,
    progress_tx: Option<mpsc::UnboundedSender<TorrentProgress>>,
) -> Result<String, PakError> {
    let (add, known_private) = build_add_torrent(&source)?;
    // Also consult cached metadata if magnet was previously inspected and found private.
    let effective_private = known_private.or_else(|| {
        let ih = extract_magnet_infohash(&source)?;
        infohash_cache()
            .lock()
            .ok()
            .and_then(|c| c.get(&ih).map(|i| i.is_private))
    });

    // BEP 27: Private torrents MUST use the DHT-disabled private session and NEVER
    // receive public trackers.
    let session = if effective_private == Some(true) {
        get_or_init_private_session(&save_dir).await?
    } else {
        get_or_init_session(&save_dir).await?
    };

    let trackers = compute_tracker_augmentation(effective_private, allow_public_trackers);

    let resp = session
        .add_torrent(
            add,
            Some(AddTorrentOptions {
                overwrite: true,
                only_files,
                output_folder: Some(save_dir.to_string_lossy().into_owned()),
                trackers,
                ..Default::default()
            }),
        )
        .await
        .map_err(|e| PakError::InvalidUrl(e.to_string()))?;

    let handle = match resp {
        AddTorrentResponse::Added(_, h) | AddTorrentResponse::AlreadyManaged(_, h) => {
            let _ = session.unpause(&h).await;
            h
        }
        AddTorrentResponse::ListOnly(_) => {
            return Err(PakError::InvalidUrl("Torrent list-only response".to_string()))
        }
    };

    let name = handle
        .name()
        .unwrap_or_else(|| "Torrent Download".to_string());

    loop {
        if cancel.load(Ordering::Relaxed) {
            let _ = session.pause(&handle).await;
            return Err(PakError::Cancelled);
        }

        let stats = handle.stats();
        let total = stats.total_bytes;
        let done = stats.progress_bytes;
        let uploaded = stats.uploaded_bytes;
        let speed = stats
            .live
            .as_ref()
            .map(|l| (l.download_speed.mbps * 1024.0 * 1024.0 / 8.0) as u64)
            .unwrap_or(0);
        let peers = stats
            .live
            .as_ref()
            .map(|l| l.snapshot.peer_stats.live as usize)
            .unwrap_or(0);

        let ratio_reached = total == 0
            || seed_ratio_limit <= 0.0
            || (uploaded as f64 / total as f64) >= seed_ratio_limit;

        if let Some(tx) = &progress_tx {
            let _ = tx.send(TorrentProgress {
                name: name.clone(),
                downloaded_bytes: done,
                total_bytes: total,
                uploaded_bytes: uploaded,
                speed_bps: speed,
                peers,
                finished: stats.finished && ratio_reached,
            });
        }

        if stats.finished && ratio_reached {
            let _ = session.pause(&handle).await;
            return Ok(name);
        }

        if let Some(err) = stats.error {
            return Err(PakError::InvalidUrl(err));
        }

        tokio::time::sleep(Duration::from_millis(500)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn synthetic_torrent_bytes(private_flag: bool) -> Vec<u8> {
        let mut info = Vec::new();
        info.extend_from_slice(b"d6:lengthi1024e4:name10:sample.bin12:piece lengthi16384e6:pieces20:");
        info.extend_from_slice(&[0xABu8; 20]);
        if private_flag {
            info.extend_from_slice(b"7:privatei1e");
        }
        info.push(b'e');

        let mut root = Vec::new();
        root.extend_from_slice(b"d8:announce29:http://tracker.local/announce4:info");
        root.extend_from_slice(&info);
        root.push(b'e');
        root
    }

    #[test]
    fn local_torrent_parses_immediately_and_detects_bep27_private() {
        let pub_bytes = synthetic_torrent_bytes(false);
        let pub_info = parse_torrent_bytes_local(&pub_bytes, "local_torrent").unwrap();
        assert_eq!(pub_info.name, "sample.bin");
        assert_eq!(pub_info.total_bytes, 1024);
        assert_eq!(pub_info.files.len(), 1);
        assert!(!pub_info.is_private);

        let priv_bytes = synthetic_torrent_bytes(true);
        let priv_info = parse_torrent_bytes_local(&priv_bytes, "local_torrent").unwrap();
        assert!(priv_info.is_private);
        assert_eq!(priv_info.total_bytes, 1024);
    }

    #[test]
    fn bep27_tracker_augmentation_respects_privacy_and_opt_in() {
        // Default OFF -> never appends trackers
        assert!(compute_tracker_augmentation(Some(false), false).is_none());
        // Private torrent -> NEVER appends trackers even if opt-in enabled
        assert!(compute_tracker_augmentation(Some(true), true).is_none());
        // Unknown privacy status -> NEVER appends trackers automatically
        assert!(compute_tracker_augmentation(None, true).is_none());
        // Confirmed public + explicit opt-in -> returns public trackers
        let aug = compute_tracker_augmentation(Some(false), true);
        assert!(aug.is_some());
        assert!(!aug.unwrap().is_empty());

        // Magnet inspection path consistency: unresolved magnet (unknown privacy)
        // MUST NOT receive public trackers even when allow_public_trackers=true.
        let unknown_magnet =
            "magnet:?xt=urn:btih:deadbeefdeadbeefdeadbeefdeadbeefdeadbeef";
        assert!(resolve_magnet_inspect_trackers(unknown_magnet, true).is_none());

        // Cached private magnet MUST NOT receive public trackers.
        let priv_ih = "1111111111111111111111111111111111111111";
        let pub_ih = "2222222222222222222222222222222222222222";
        {
            let mut cache = infohash_cache().lock().unwrap();
            cache.insert(
                priv_ih.to_string(),
                TorrentInspectInfo {
                    name: "priv".to_string(),
                    info_hash: priv_ih.to_string(),
                    total_bytes: 1,
                    files: vec![],
                    is_private: true,
                    source_kind: "magnet".to_string(),
                    from_cache: false,
                },
            );
            cache.insert(
                pub_ih.to_string(),
                TorrentInspectInfo {
                    name: "pub".to_string(),
                    info_hash: pub_ih.to_string(),
                    total_bytes: 1,
                    files: vec![],
                    is_private: false,
                    source_kind: "magnet".to_string(),
                    from_cache: false,
                },
            );
        }
        assert!(resolve_magnet_inspect_trackers(
            &format!("magnet:?xt=urn:btih:{priv_ih}"),
            true
        )
        .is_none());
        assert!(resolve_magnet_inspect_trackers(
            &format!("magnet:?xt=urn:btih:{pub_ih}"),
            true
        )
        .is_some());
        assert!(resolve_magnet_inspect_trackers(
            &format!("magnet:?xt=urn:btih:{pub_ih}"),
            false
        )
        .is_none());
    }

    #[tokio::test]
    async fn inspect_torrent_local_file_and_cancel_flag() {
        let dir = std::env::temp_dir().join(format!("pak_torrent_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let tf = dir.join("test.torrent");
        std::fs::write(&tf, synthetic_torrent_bytes(true)).unwrap();

        let started = Instant::now();
        let info = inspect_torrent(tf.to_string_lossy().into_owned(), dir.clone())
            .await
            .unwrap();
        assert!(started.elapsed() < Duration::from_secs(2));
        assert!(info.is_private);
        assert_eq!(info.name, "sample.bin");

        // Pre-cancelled inspect aborts immediately with PakError::Cancelled.
        let cancel = Arc::new(AtomicBool::new(true));
        let status = Arc::new(Mutex::new(TorrentInspectStatus::default()));
        let err = inspect_torrent_with_options(
            "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567".to_string(),
            dir.clone(),
            TorrentInspectOptions {
                allow_public_trackers: false,
                timeout: Duration::from_secs(5),
                cancel,
                status: Some(status.clone()),
            },
        )
        .await
        .unwrap_err();
        assert!(matches!(err, PakError::Cancelled));
        assert_eq!(status.lock().unwrap().stage, "cancelled");

        let _ = std::fs::remove_dir_all(&dir);
    }
}
