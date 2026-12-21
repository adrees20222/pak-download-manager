use crate::engine::ProbeInfo;
use crate::error::PakError;
use serde::{Deserialize, Serialize};

/// Authoritative identity of a remote resource for safe resume & link refresh.
#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct DownloadIdentity {
    pub canonical_url: String,
    pub final_url: String,
    pub total_size: Option<u64>,
    pub etag: Option<String>,
    pub is_weak_etag: bool,
    pub last_modified: Option<String>,
    pub accept_ranges: bool,
}

impl DownloadIdentity {
    pub fn from_probe(canonical_url: &str, probe: &ProbeInfo) -> Self {
        let etag = if probe.etag.trim().is_empty() {
            None
        } else {
            Some(probe.etag.trim().to_string())
        };
        let is_weak_etag = etag.as_deref().is_some_and(|e| e.starts_with("W/"));
        let last_modified = if probe.last_modified.trim().is_empty() {
            None
        } else {
            Some(probe.last_modified.trim().to_string())
        };

        Self {
            canonical_url: canonical_url.to_string(),
            final_url: probe.final_url.to_string(),
            total_size: probe.total_size,
            etag,
            is_weak_etag,
            last_modified,
            accept_ranges: probe.resumable,
        }
    }

    /// Returns a validator safe for HTTP `If-Range` (strong ETag or Last-Modified).
    pub fn strong_validator(&self) -> Option<&str> {
        if !self.is_weak_etag {
            if let Some(ref e) = self.etag {
                return Some(e.as_str());
            }
        }
        self.last_modified.as_deref()
    }

    /// Validates that a newly probed/refreshed URL refers to the exact same file version.
    pub fn validate_resume(&self, new_probe: &ProbeInfo) -> Result<(), PakError> {
        if let (Some(old_sz), Some(new_sz)) = (self.total_size, new_probe.total_size) {
            if old_sz != new_sz {
                return Err(PakError::FileChanged);
            }
        }

        if !self.is_weak_etag {
            if let Some(ref old_etag) = self.etag {
                let new_etag = new_probe.etag.trim();
                if !new_etag.is_empty() && !new_etag.starts_with("W/") && new_etag != old_etag {
                    return Err(PakError::FileChanged);
                }
            }
        }

        if let Some(ref old_lm) = self.last_modified {
            let new_lm = new_probe.last_modified.trim();
            if !new_lm.is_empty() && new_lm != old_lm {
                return Err(PakError::FileChanged);
            }
        }

        Ok(())
    }
}
