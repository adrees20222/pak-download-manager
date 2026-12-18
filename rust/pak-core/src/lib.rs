//! Core download engine for Pak Download Manager.
//! Strictly safe Rust (`unsafe_code` denied at workspace level).

pub mod dns;
pub mod engine;
pub mod error;
pub mod limiter;
pub mod persistence;
pub mod planner;
pub mod remote_zip;
pub mod security;
pub mod torrent;

pub use engine::{download_file, probe_url, DownloadConfig, ProbeInfo, ProgressSnapshot};
pub use error::PakError;
pub use persistence::{load_state, save_state_atomic, AppStateFile, DownloadRecord, DownloadStatus};
pub use planner::{Segment, SegmentPlanner};
pub use remote_zip::{extract_remote_zip_entry, list_remote_zip, RemoteZipEntry};
pub use torrent::{download_torrent, TorrentProgress};
