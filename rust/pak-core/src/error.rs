use serde::{Deserialize, Serialize};
use std::time::Duration;
use thiserror::Error;

/// Structured interruption reasons aligned with Phase 0 contracts.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum InterruptionReason {
    NetworkLost,
    Timeout,
    RateLimited { retry_after_secs: u64 },
    ServerTransient { status: u16 },
    AuthRequired,
    ForbiddenOrExpired { status: u16, detail: String },
    RangeNotSatisfiable { server_total: Option<u64> },
    NotFound,
    ServerChangedFile,
    LocalPartialMissing,
    LocalPartialChanged,
    RangeNotSupported,
    DiskFull,
    StoragePermissionDenied,
    ChecksumMismatch,
    InsecureDowngrade,
    Cancelled,
    Unknown,
}

/// Errors returned by the `pak-core` download engine.
#[derive(Debug, Error)]
pub enum PakError {
    #[error("Invalid URL: {0}")]
    InvalidUrl(String),

    #[error("Unsupported URL scheme: {0}")]
    UnsupportedScheme(String),

    #[error("Network error: {0}")]
    Network(#[from] reqwest::Error),

    #[error("HTTP error {status}: {message}")]
    Http { status: u16, message: String },

    #[error("Rate limited by server (retry after {retry_after_secs}s)")]
    RateLimited { retry_after_secs: u64 },

    #[error("Remote file changed on server (ETag/Last-Modified mismatch)")]
    FileChanged,

    #[error("Saved partial file is missing: {0}")]
    LocalPartialMissing(String),

    #[error("Saved partial file was modified or truncated externally: {0}")]
    LocalPartialChanged(String),

    #[error("Server does not support HTTP byte ranges for resuming saved data")]
    RangeNotSupported,

    #[error("File system error: {0}")]
    Io(#[from] std::io::Error),

    #[error("Serialization error: {0}")]
    Json(#[from] serde_json::Error),

    #[error("Database error: {0}")]
    Sqlite(#[from] rusqlite::Error),

    #[error("Checksum mismatch: expected {expected}, got {actual}")]
    ChecksumMismatch { expected: String, actual: String },

    #[error("Blocked insecure HTTPS-to-HTTP redirect for credentialed or signed request")]
    InsecureDowngrade,

    #[error("Download cancelled")]
    Cancelled,
}

impl PakError {
    pub fn classify(&self) -> InterruptionReason {
        match self {
            PakError::Cancelled => InterruptionReason::Cancelled,
            PakError::FileChanged => InterruptionReason::ServerChangedFile,
            PakError::LocalPartialMissing(_) => InterruptionReason::LocalPartialMissing,
            PakError::LocalPartialChanged(_) => InterruptionReason::LocalPartialChanged,
            PakError::RangeNotSupported => InterruptionReason::RangeNotSupported,
            PakError::ChecksumMismatch { .. } => InterruptionReason::ChecksumMismatch,
            PakError::InsecureDowngrade => InterruptionReason::InsecureDowngrade,
            PakError::RateLimited { retry_after_secs } => InterruptionReason::RateLimited {
                retry_after_secs: *retry_after_secs,
            },
            PakError::Http { status, message } => match *status {
                401 => InterruptionReason::AuthRequired,
                403 | 410 => InterruptionReason::ForbiddenOrExpired {
                    status: *status,
                    detail: message.clone(),
                },
                416 => {
                    let parsed_total = message
                        .rsplit_once("total=")
                        .and_then(|(_, s)| s.trim().parse::<u64>().ok());
                    InterruptionReason::RangeNotSatisfiable {
                        server_total: parsed_total,
                    }
                }
                404 => InterruptionReason::NotFound,
                429 => InterruptionReason::RateLimited {
                    retry_after_secs: 5,
                },
                500 | 502 | 503 | 504 => InterruptionReason::ServerTransient { status: *status },
                _ => InterruptionReason::Unknown,
            },
            PakError::Network(e) => {
                if e.is_timeout() {
                    InterruptionReason::Timeout
                } else {
                    InterruptionReason::NetworkLost
                }
            }
            PakError::Io(e) => {
                let msg = e.to_string().to_ascii_lowercase();
                if e.kind() == std::io::ErrorKind::PermissionDenied {
                    InterruptionReason::StoragePermissionDenied
                } else if msg.contains("no space") || msg.contains("disk full") || e.raw_os_error() == Some(112) || e.raw_os_error() == Some(28) {
                    InterruptionReason::DiskFull
                } else {
                    InterruptionReason::Unknown
                }
            }
            _ => InterruptionReason::Unknown,
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(
            self.classify(),
            InterruptionReason::NetworkLost
                | InterruptionReason::Timeout
                | InterruptionReason::RateLimited { .. }
                | InterruptionReason::ServerTransient { .. }
        )
    }

    pub fn retry_delay(&self, attempt: u8) -> Duration {
        if let InterruptionReason::RateLimited { retry_after_secs } = self.classify() {
            return Duration::from_secs(retry_after_secs.clamp(1, 60));
        }
        let exp = 1u64 << attempt.min(5); // 2, 4, 8, 16, 32s cap
        let base_ms = (500 * exp).min(15_000);
        // Deterministic pseudo-jitter based on attempt to avoid thundering herd.
        let jitter_ms = (u64::from(attempt) * 137) % 350;
        Duration::from_millis(base_ms + jitter_ms)
    }
}
