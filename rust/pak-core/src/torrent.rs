use crate::error::PakError;
use librqbit::{AddTorrent, AddTorrentOptions, AddTorrentResponse, Session, SessionOptions};
use serde::Serialize;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

#[derive(Clone, Debug, Serialize)]
pub struct TorrentProgress {
    pub name: String,
    pub downloaded_bytes: u64,
    pub total_bytes: u64,
    pub speed_bps: u64,
    pub peers: usize,
    pub finished: bool,
}

/// Downloads a `magnet:` URI or `.torrent` file path into `save_dir` via `librqbit`.
pub async fn download_torrent(
    source: String,
    save_dir: PathBuf,
    cancel: Arc<AtomicBool>,
    progress_tx: Option<mpsc::UnboundedSender<TorrentProgress>>,
) -> Result<String, PakError> {
    tokio::fs::create_dir_all(&save_dir).await?;

    let opts = SessionOptions::default();
    let session = Session::new_with_opts(save_dir, opts)
        .await
        .map_err(|e| PakError::InvalidUrl(e.to_string()))?;

    let add = if source.trim().starts_with("magnet:") || source.trim().starts_with("http") {
        AddTorrent::from_url(source.trim())
    } else {
        let bytes = tokio::fs::read(source.trim()).await?;
        AddTorrent::from_bytes(bytes)
    };

    let resp = session
        .add_torrent(
            add,
            Some(AddTorrentOptions {
                overwrite: true,
                ..Default::default()
            }),
        )
        .await
        .map_err(|e| PakError::InvalidUrl(e.to_string()))?;

    let handle = match resp {
        AddTorrentResponse::Added(_, h) | AddTorrentResponse::AlreadyManaged(_, h) => h,
        AddTorrentResponse::ListOnly(_) => {
            return Err(PakError::InvalidUrl("Torrent list-only response".to_string()))
        }
    };

    let name = handle
        .name()
        .unwrap_or_else(|| "Torrent Download".to_string());

    loop {
        if cancel.load(Ordering::Relaxed) {
            let _ = session.stop().await;
            return Err(PakError::Cancelled);
        }

        let stats = handle.stats();
        let total = stats.total_bytes;
        let done = stats.progress_bytes;
        let speed = stats
            .live
            .as_ref()
            .map(|l| (l.download_speed.mbps * 1024.0 * 1024.0 / 8.0) as u64)
            .unwrap_or(0);
        let peers = stats
            .live
            .as_ref()
            .map(|l| l.snapshot.peer_stats.live)
            .unwrap_or(0);

        if let Some(ref tx) = progress_tx {
            let _ = tx.send(TorrentProgress {
                name: name.clone(),
                downloaded_bytes: done,
                total_bytes: total,
                speed_bps: speed,
                peers: peers as usize,
                finished: stats.finished,
            });
        }

        if stats.finished {
            break;
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
    }

    Ok(name)
}
