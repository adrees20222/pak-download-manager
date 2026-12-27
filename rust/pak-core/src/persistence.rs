use crate::error::PakError;
use crate::planner::Segment;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use tokio::io::AsyncWriteExt;

#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub enum DownloadStatus {
    Queued,
    Running,
    Paused,
    Completed,
    Failed,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default)]
pub struct DownloadRecord {
    pub id: u64,
    pub task_uuid: String,
    pub url: String,
    pub filename: String,
    pub locked_filename: String,
    pub save_dir: PathBuf,
    pub category: String,
    pub total_size: Option<u64>,
    pub downloaded: u64,
    pub resumable: bool,
    pub etag: String,
    pub last_modified: String,
    pub expected_sha256: Option<String>,
    pub status: DownloadStatus,
    pub error: Option<String>,
    pub checkpoint_revision: u64,
    pub generation: u64,
    pub recovery_state: Option<String>,
    pub segments: Vec<Segment>,
    pub created_at: i64,
}

impl Default for DownloadRecord {
    fn default() -> Self {
        Self {
            id: 0,
            task_uuid: String::new(),
            url: String::new(),
            filename: String::new(),
            locked_filename: String::new(),
            save_dir: PathBuf::new(),
            category: "General".to_string(),
            total_size: None,
            downloaded: 0,
            resumable: false,
            etag: String::new(),
            last_modified: String::new(),
            expected_sha256: None,
            status: DownloadStatus::Paused,
            error: None,
            checkpoint_revision: 0,
            generation: 1,
            recovery_state: None,
            segments: Vec::new(),
            created_at: 0,
        }
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct AppStateFile {
    pub version: u32,
    pub next_id: u64,
    pub downloads: Vec<DownloadRecord>,
}

/// Atomically writes `AppStateFile` to disk using a temporary file + `sync_all` + rename
/// so crashes or power loss never corrupt the download list.
pub async fn save_state_atomic(path: &Path, state: &AppStateFile) -> Result<(), PakError> {
    if let Some(parent) = path.parent() {
        tokio::fs::create_dir_all(parent).await?;
    }
    let tmp_path = path.with_extension("json.tmp");
    let data = serde_json::to_vec_pretty(state)?;

    let mut file = tokio::fs::File::create(&tmp_path).await?;
    file.write_all(&data).await?;
    file.sync_all().await?;
    drop(file);

    tokio::fs::rename(&tmp_path, path).await?;
    Ok(())
}

/// Loads `AppStateFile` from disk, returning a fresh default if the file does not exist yet.
pub async fn load_state(path: &Path) -> Result<AppStateFile, PakError> {
    match tokio::fs::read(path).await {
        Ok(bytes) => Ok(serde_json::from_slice(&bytes)?),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(AppStateFile {
            version: 1,
            next_id: 1,
            downloads: Vec::new(),
        }),
        Err(e) => Err(PakError::Io(e)),
    }
}
