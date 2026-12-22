use crate::error::PakError;
use librqbit::{
    AddTorrent, AddTorrentOptions, AddTorrentResponse, DhtSessionConfig, Session, SessionOptions,
    SessionPersistenceConfig,
};
use serde::Serialize;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{mpsc, OnceCell};

static SHARED_SESSION: OnceCell<Arc<Session>> = OnceCell::const_new();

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
}

async fn get_or_init_session(base_dir: &PathBuf) -> Result<Arc<Session>, PakError> {
    tokio::fs::create_dir_all(base_dir).await?;
    let state_dir = base_dir.join(".pakdm_rqbit_state");
    tokio::fs::create_dir_all(&state_dir).await?;

    let session_res = SHARED_SESSION
        .get_or_try_init(|| async {
            let opts = SessionOptions {
                dht: Some(DhtSessionConfig {
                    persistence: None,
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

fn build_add_torrent(source: &str) -> Result<AddTorrent<'static>, PakError> {
    let trimmed = source.trim();
    if trimmed.starts_with("magnet:") || trimmed.starts_with("http") {
        Ok(AddTorrent::from_url(trimmed.to_string()))
    } else {
        let bytes = std::fs::read(trimmed)?;
        Ok(AddTorrent::from_bytes(bytes))
    }
}

/// Fetches torrent metadata and file list without starting download (`list_only: true`).
pub async fn inspect_torrent(
    source: String,
    base_dir: PathBuf,
) -> Result<TorrentInspectInfo, PakError> {
    let session = get_or_init_session(&base_dir).await?;
    let add = build_add_torrent(&source)?;
    let resp = session
        .add_torrent(
            add,
            Some(AddTorrentOptions {
                list_only: true,
                overwrite: true,
                ..Default::default()
            }),
        )
        .await
        .map_err(|e| PakError::InvalidUrl(e.to_string()))?;

    match resp {
        AddTorrentResponse::ListOnly(lo) => {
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
            Ok(TorrentInspectInfo {
                name,
                info_hash: lo.info_hash.as_string(),
                total_bytes,
                files,
            })
        }
        AddTorrentResponse::Added(_, h) | AddTorrentResponse::AlreadyManaged(_, h) => {
            let name = h.name().unwrap_or_else(|| "Torrent Download".to_string());
            let total_bytes = h.stats().total_bytes;
            Ok(TorrentInspectInfo {
                name,
                info_hash: h.info_hash().as_string(),
                total_bytes,
                files: Vec::new(),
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
    download_torrent_with_options(source, save_dir, None, 0.0, cancel, progress_tx).await
}

/// Downloads with optional selective file indices and seeding ratio limit (`0.0` = stop cleanly on finish).
pub async fn download_torrent_with_options(
    source: String,
    save_dir: PathBuf,
    only_files: Option<Vec<usize>>,
    seed_ratio_limit: f64,
    cancel: Arc<AtomicBool>,
    progress_tx: Option<mpsc::UnboundedSender<TorrentProgress>>,
) -> Result<String, PakError> {
    let session = get_or_init_session(&save_dir).await?;
    let add = build_add_torrent(&source)?;

    let resp = session
        .add_torrent(
            add,
            Some(AddTorrentOptions {
                overwrite: true,
                only_files,
                output_folder: Some(save_dir.to_string_lossy().into_owned()),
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
