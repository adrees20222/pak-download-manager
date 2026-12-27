use crate::engine::ProbeInfo;
use crate::error::PakError;
use crate::security::normalized_origin_key;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use url::Url;

const SECRET_QUERY_KEYS: &[&str] = &[
    "x-amz-signature",
    "x-amz-credential",
    "x-amz-security-token",
    "x-amz-algorithm",
    "x-amz-date",
    "x-amz-expires",
    "x-amz-signedheaders",
    "x-goog-signature",
    "x-goog-credential",
    "x-goog-algorithm",
    "x-goog-date",
    "x-goog-expires",
    "x-goog-signedheaders",
    "signature",
    "sig",
    "token",
    "auth",
    "key",
    "access_token",
    "api_key",
    "apikey",
    "session",
    "sess",
    "sid",
    "se",
    "sp",
    "sv",
    "sr",
    "st",
    "hmac",
    "hash",
    "expires",
    "exp",
    "md5",
    "policy",
    "key-pair-id",
    "response-content-disposition",
    "response-content-type",
    "response-cache-control",
];

fn is_signing_or_ephemeral_param(key: &str, val: &str) -> bool {
    let kl = key.trim().to_ascii_lowercase();
    if SECRET_QUERY_KEYS
        .iter()
        .any(|s| kl == *s || kl.ends_with(&format!("_{s}")) || kl.ends_with(&format!("-{s}")))
    {
        return true;
    }
    let v = val.trim();
    if v.len() >= 28 {
        return true;
    }
    if v.len() >= 20
        && v.bytes().any(|b| b.is_ascii_alphabetic())
        && v.bytes().any(|b| b.is_ascii_digit())
        && v.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~' | b'%'))
    {
        return true;
    }
    false
}

/// Extracts normalized `(origin, path, non_secret_representation_params)` from a URL.
pub fn extract_resource_locator(raw: &str) -> (String, String, BTreeMap<String, String>) {
    let Ok(parsed) = Url::parse(raw.trim()) else {
        return (String::new(), String::new(), BTreeMap::new());
    };
    let origin = normalized_origin_key(&parsed)
        .map(|(s, h, p)| format!("{s}://{h}:{p}"))
        .unwrap_or_default();
    let path = parsed.path().to_string();
    let mut rep_params = BTreeMap::new();
    for (k, v) in parsed.query_pairs() {
        if !is_signing_or_ephemeral_param(&k, &v) {
            rep_params.insert(k.into_owned(), v.into_owned());
        }
    }
    (origin, path, rep_params)
}

/// Authoritative RFC 9110 resource identity snapshot preserved across retries
/// and URL refreshes.
#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct DownloadIdentity {
    pub canonical_url: String,
    pub final_url: String,
    pub original_origin: String,
    pub final_origin: String,
    pub canonical_object_id: String,
    pub normalized_path: String,
    pub representation_params: BTreeMap<String, String>,
    pub content_encoding: Option<String>,
    pub total_size: Option<u64>,
    pub etag: Option<String>,
    pub is_weak_etag: bool,
    pub last_modified: Option<String>,
    pub last_modified_strong: bool,
    pub accept_ranges: bool,
    pub locked_filename: String,
    pub trusted_digest: Option<String>,
    pub trusted_digest_source: Option<String>,
}

/// Probe result of a candidate replacement URL used by `validate_replacement`.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct CandidateProbeResult {
    pub status_code: u16,
    pub original_url: String,
    pub final_url: String,
    pub final_origin: String,
    pub normalized_path: String,
    pub representation_params: BTreeMap<String, String>,
    pub total_size: Option<u64>,
    pub resumable: bool,
    pub etag: Option<String>,
    pub is_weak_etag: bool,
    pub last_modified: Option<String>,
    pub content_type: String,
    pub content_encoding: Option<String>,
    pub content_range_valid: bool,
    pub content_range_total: Option<u64>,
    pub error_body_hint: Option<String>,
    pub is_single_use: bool,
    pub held_stream_id: Option<u64>,
}

/// Strict RFC 9110 decision returned when validating a candidate URL against
/// an existing partial download's `DownloadIdentity`.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "decision", rename_all = "snake_case")]
pub enum ReplacementDecision {
    /// Same provable object & representation + matching strong ETag + exact
    /// total size + valid `206` -> safe to resume missing gaps automatically.
    SafeAutoResume {
        reason: String,
        validator: String,
        is_single_use: bool,
        held_stream_id: Option<u64>,
    },
    /// Cannot prove byte-for-byte identity automatically (e.g. different host/path
    /// even with matching ETag, weak/missing ETag, or date-only validator).
    /// Saved partial remains untouched; UI presents explicit recovery options.
    InsufficientProof {
        reason: String,
        code: String,
        can_verify_existing: bool,
        pinned_validator: Option<String>,
        candidate_host: String,
        estimated_verify_bytes: u64,
    },
    /// Conflicting identity, bad HTTP status/HTML login page, size/encoding
    /// change, or missing range support -> hard reject without touching partial.
    HardReject {
        reason: String,
        code: String,
    },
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
        let (orig_origin, _, _) = extract_resource_locator(canonical_url);
        let (fin_origin, norm_path, rep_params) =
            extract_resource_locator(probe.final_url.as_str());
        let canon_obj = if !fin_origin.is_empty() {
            format!("{fin_origin}{norm_path}")
        } else {
            norm_path.clone()
        };
        let enc = probe.content_encoding.trim();
        let content_encoding = if enc.is_empty() || enc.eq_ignore_ascii_case("identity") {
            None
        } else {
            Some(enc.to_ascii_lowercase())
        };

        Self {
            canonical_url: canonical_url.to_string(),
            final_url: probe.final_url.to_string(),
            original_origin: orig_origin,
            final_origin: fin_origin,
            canonical_object_id: canon_obj,
            normalized_path: norm_path,
            representation_params: rep_params,
            content_encoding,
            total_size: probe.total_size,
            etag,
            is_weak_etag,
            last_modified,
            last_modified_strong: false,
            accept_ranges: probe.resumable,
            locked_filename: probe.filename.clone(),
            trusted_digest: None,
            trusted_digest_source: None,
        }
    }

    /// Populates normalized locator fields lazily when deserialized from older
    /// JSON/SQLite rows that only saved `canonical_url` / `final_url`.
    pub fn normalized_locator(&self) -> (String, String, BTreeMap<String, String>) {
        if !self.final_origin.is_empty() || !self.normalized_path.is_empty() {
            return (
                self.final_origin.clone(),
                self.normalized_path.clone(),
                self.representation_params.clone(),
            );
        }
        let src = if !self.final_url.is_empty() {
            &self.final_url
        } else {
            &self.canonical_url
        };
        extract_resource_locator(src)
    }

    /// Returns a validator safe for HTTP `If-Range` (strong ETag or Last-Modified).
    pub fn strong_validator(&self) -> Option<&str> {
        if !self.is_weak_etag {
            if let Some(ref e) = self.etag {
                if !e.trim().is_empty() {
                    return Some(e.as_str());
                }
            }
        }
        self.last_modified.as_deref()
    }

    /// Returns strictly a strong (non-weak) ETag if present.
    pub fn strong_etag(&self) -> Option<&str> {
        if self.is_weak_etag {
            return None;
        }
        self.etag
            .as_deref()
            .map(str::trim)
            .filter(|e| !e.is_empty() && !e.starts_with("W/"))
    }

    /// Validates that a same-URL resume probe still matches the previously
    /// committed version.
    pub fn validate_resume(&self, new_probe: &ProbeInfo) -> Result<(), PakError> {
        if let (Some(old_sz), Some(new_sz)) = (self.total_size, new_probe.total_size) {
            if old_sz != new_sz {
                return Err(PakError::FileChanged);
            }
        }

        if let Some(old_etag) = self.strong_etag() {
            let new_etag = new_probe.etag.trim();
            if !new_etag.is_empty() && !new_etag.starts_with("W/") && new_etag != old_etag {
                return Err(PakError::FileChanged);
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

    /// Strict RFC 9110 §8.8.1 & §13.1.5 validation for Refresh Download Address
    /// and mirror/origin-changing replacement URLs.
    ///
    /// - NEVER auto-merges solely on ETag across different hosts, paths, or
    ///   representation parameters (ETags are resource-scoped per RFC 9110!).
    /// - NEVER auto-merges on weak/missing ETag, Last-Modified alone, or
    ///   matching filename/size alone.
    /// - Hard-rejects HTML login/error pages, `200 OK` for nonzero ranges,
    ///   size/encoding changes, conflicting ETags, and malformed `206` bounds.
    pub fn validate_replacement(
        &self,
        cand: &CandidateProbeResult,
        saved_bytes: u64,
    ) -> ReplacementDecision {
        let cand_host = Url::parse(&cand.final_url)
            .or_else(|_| Url::parse(&cand.original_url))
            .ok()
            .and_then(|u| u.host_str().map(str::to_string))
            .unwrap_or_default();

        // 1. Auth / Expiry / Error HTTP statuses
        match cand.status_code {
            401 => {
                return ReplacementDecision::HardReject {
                    code: "auth_required".into(),
                    reason: "Authentication required (HTTP 401). Sign in on the download page and try again.".into(),
                };
            }
            403 => {
                let hint = cand
                    .error_body_hint
                    .as_deref()
                    .unwrap_or("")
                    .to_ascii_lowercase();
                let is_expired = hint.contains("expired")
                    || hint.contains("signature")
                    || cand.original_url.to_ascii_lowercase().contains("x-amz-expires")
                    || cand.original_url.to_ascii_lowercase().contains("expires=");
                return ReplacementDecision::HardReject {
                    code: if is_expired { "forbidden_or_expired" } else { "access_denied" }.into(),
                    reason: if is_expired {
                        "This download link is already expired or invalid (HTTP 403). Generate a fresh link.".into()
                    } else {
                        "Access denied by server (HTTP 403). Check permissions or sign in before trying another link.".into()
                    },
                };
            }
            410 => {
                return ReplacementDecision::HardReject {
                    code: "forbidden_or_expired".into(),
                    reason: "This temporary download link has expired (HTTP 410 Gone). Generate a fresh link.".into(),
                };
            }
            416 => {
                return ReplacementDecision::HardReject {
                    code: "range_not_satisfiable".into(),
                    reason: match cand.content_range_total {
                        Some(tot) => format!(
                            "Server returned HTTP 416 Range Not Satisfiable (reported size: {tot} bytes). Verify existing download or choose another link."
                        ),
                        None => "Server returned HTTP 416 Range Not Satisfiable.".into(),
                    },
                };
            }
            200 if saved_bytes > 0 => {
                let ct_low = cand.content_type.to_ascii_lowercase();
                let orig_is_html = self.locked_filename.to_ascii_lowercase().ends_with(".html")
                    || self.locked_filename.to_ascii_lowercase().ends_with(".htm");
                if !orig_is_html
                    && (ct_low.starts_with("text/html")
                        || ct_low.starts_with("application/xhtml+xml"))
                {
                    return ReplacementDecision::HardReject {
                        code: "html_or_error_page".into(),
                        reason: "Candidate returned an HTML webpage (likely a login, captcha, or error page) instead of the file.".into(),
                    };
                }
                return ReplacementDecision::HardReject {
                    code: "range_not_supported".into(),
                    reason: "Server returned 200 OK instead of 206 Partial Content — cannot safely resume saved bytes without starting fresh.".into(),
                };
            }
            s if s != 206 && s != 200 => {
                return ReplacementDecision::HardReject {
                    code: format!("http_{s}"),
                    reason: format!("Candidate link returned HTTP {s}."),
                };
            }
            _ => {}
        }

        // 2. Reject HTML login/error pages when original download wasn't HTML
        let ct_low = cand.content_type.to_ascii_lowercase();
        let orig_is_html = self.locked_filename.to_ascii_lowercase().ends_with(".html")
            || self.locked_filename.to_ascii_lowercase().ends_with(".htm");
        if !orig_is_html
            && (ct_low.starts_with("text/html") || ct_low.starts_with("application/xhtml+xml"))
        {
            return ReplacementDecision::HardReject {
                code: "html_or_error_page".into(),
                reason: "Candidate returned an HTML webpage (likely a login, captcha, or error page) instead of the file.".into(),
            };
        }

        // 3. Require valid 206 range support when resuming saved bytes
        if saved_bytes > 0 && (!cand.resumable || !cand.content_range_valid) {
            return ReplacementDecision::HardReject {
                code: "invalid_content_range".into(),
                reason: "Candidate server did not return a valid 206 Content-Range response for resuming saved bytes.".into(),
            };
        }

        // 4. Hard-reject total size discrepancy
        if let (Some(old_sz), Some(new_sz)) = (self.total_size, cand.total_size) {
            if old_sz != new_sz {
                return ReplacementDecision::HardReject {
                    code: "size_mismatch".into(),
                    reason: format!(
                        "Candidate file size ({new_sz} bytes) does not match original download ({old_sz} bytes)."
                    ),
                };
            }
        } else if self.total_size.is_none() || cand.total_size.is_none() {
            return ReplacementDecision::InsufficientProof {
                code: "unknown_size".into(),
                reason: "File total size is unknown on either the original or new link, so safe resume cannot be proven.".into(),
                can_verify_existing: false,
                pinned_validator: None,
                candidate_host: cand_host,
                estimated_verify_bytes: saved_bytes,
            };
        }

        // 5. Hard-reject Content-Encoding mismatch
        let norm_enc = |e: &Option<String>| -> Option<String> {
            e.as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("identity"))
                .map(str::to_ascii_lowercase)
        };
        if norm_enc(&self.content_encoding) != norm_enc(&cand.content_encoding) {
            return ReplacementDecision::HardReject {
                code: "encoding_changed".into(),
                reason: "Candidate Content-Encoding differs from original download representation.".into(),
            };
        }

        // 6. RFC 9110 §8.8.1 Resource-Scoped Validator Check
        let (orig_fin_origin, orig_path, orig_rep_params) = self.normalized_locator();
        let same_provable_object = !orig_fin_origin.is_empty()
            && !cand.final_origin.is_empty()
            && orig_fin_origin == cand.final_origin
            && orig_path == cand.normalized_path
            && orig_rep_params == cand.representation_params;

        let cand_strong_etag = if cand.is_weak_etag {
            None
        } else {
            cand.etag
                .as_deref()
                .map(str::trim)
                .filter(|e| !e.is_empty() && !e.starts_with("W/"))
        };

        if same_provable_object {
            if let (Some(old_e), Some(new_e)) = (self.strong_etag(), cand_strong_etag) {
                if old_e != new_e {
                    return ReplacementDecision::HardReject {
                        code: "etag_conflict".into(),
                        reason: "The file on the server was updated (strong ETag changed). Original partial preserved.".into(),
                    };
                }
                return ReplacementDecision::SafeAutoResume {
                    reason: "Verified same storage object, exact size, and matching strong ETag (RFC 9110).".into(),
                    validator: new_e.to_string(),
                    is_single_use: cand.is_single_use,
                    held_stream_id: cand.held_stream_id,
                };
            }
            if let (Some(ref old_lm), Some(ref new_lm)) = (&self.last_modified, &cand.last_modified)
            {
                if !old_lm.is_empty() && !new_lm.is_empty() && old_lm != new_lm {
                    return ReplacementDecision::HardReject {
                        code: "last_modified_conflict".into(),
                        reason: "The file on the server was modified (Last-Modified timestamp changed).".into(),
                    };
                }
            }
            return ReplacementDecision::InsufficientProof {
                code: "weak_or_missing_validator".into(),
                reason: "Same location and size, but the server did not provide a matching strong ETag to prove byte-level identity automatically.".into(),
                can_verify_existing: cand_strong_etag.is_some() && cand.resumable,
                pinned_validator: cand_strong_etag.map(str::to_string),
                candidate_host: cand_host,
                estimated_verify_bytes: saved_bytes,
            };
        }

        // Different host, different object path, or changed representation parameter:
        // NEVER auto-merge on ETag alone (REF-02 / RFC 9110 §8.8.1)!
        ReplacementDecision::InsufficientProof {
            code: "different_resource_or_host".into(),
            reason: "Candidate points to a different host, object path, or variant. Per RFC 9110, matching ETag and size across different resources do not prove identical file contents.".into(),
            can_verify_existing: cand_strong_etag.is_some() && cand.resumable,
            pinned_validator: cand_strong_etag.map(str::to_string),
            candidate_host: cand_host,
            estimated_verify_bytes: saved_bytes,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn base_identity() -> DownloadIdentity {
        let mut id = DownloadIdentity {
            canonical_url: "https://r2.cdn.invalid/bucket/game.iso?X-Amz-Signature=OLD111&X-Amz-Expires=21600".into(),
            final_url: "https://r2.cdn.invalid/bucket/game.iso?X-Amz-Signature=OLD111&X-Amz-Expires=21600".into(),
            original_origin: "https://r2.cdn.invalid:443".into(),
            final_origin: "https://r2.cdn.invalid:443".into(),
            canonical_object_id: "https://r2.cdn.invalid:443/bucket/game.iso".into(),
            normalized_path: "/bucket/game.iso".into(),
            representation_params: BTreeMap::new(),
            content_encoding: None,
            total_size: Some(8 * 1024 * 1024 * 1024),
            etag: Some("\"sha256-object-v1\"".into()),
            is_weak_etag: false,
            last_modified: Some("Wed, 21 Oct 2026 07:28:00 GMT".into()),
            last_modified_strong: false,
            accept_ranges: true,
            locked_filename: "game.iso".into(),
            trusted_digest: None,
            trusted_digest_source: None,
        };
        id.representation_params.insert("variant".into(), "x64".into());
        id
    }

    fn base_cand() -> CandidateProbeResult {
        let mut rep = BTreeMap::new();
        rep.insert("variant".into(), "x64".into());
        CandidateProbeResult {
            status_code: 206,
            original_url: "https://r2.cdn.invalid/bucket/game.iso?variant=x64&X-Amz-Signature=NEW222&X-Amz-Expires=21600".into(),
            final_url: "https://r2.cdn.invalid/bucket/game.iso?variant=x64&X-Amz-Signature=NEW222&X-Amz-Expires=21600".into(),
            final_origin: "https://r2.cdn.invalid:443".into(),
            normalized_path: "/bucket/game.iso".into(),
            representation_params: rep,
            total_size: Some(8 * 1024 * 1024 * 1024),
            resumable: true,
            etag: Some("\"sha256-object-v1\"".into()),
            is_weak_etag: false,
            last_modified: Some("Wed, 21 Oct 2026 07:28:00 GMT".into()),
            content_type: "application/octet-stream".into(),
            content_encoding: None,
            content_range_valid: true,
            content_range_total: Some(8 * 1024 * 1024 * 1024),
            error_body_hint: None,
            is_single_use: false,
            held_stream_id: None,
        }
    }

    #[test]
    fn ref01_same_object_strong_etag_and_size_auto_resumes() {
        let id = base_identity();
        let cand = base_cand();
        let dec = id.validate_replacement(&cand, 5 * 1024 * 1024 * 1024);
        assert!(matches!(dec, ReplacementDecision::SafeAutoResume { .. }));
    }

    #[test]
    fn ref02_different_host_or_path_with_identical_etag_and_size_refuses_auto_merge() {
        let id = base_identity();

        // Different host with IDENTICAL strong ETag & exact size!
        let mut diff_host = base_cand();
        diff_host.final_origin = "https://mirror2.other.invalid:443".into();
        diff_host.final_url = "https://mirror2.other.invalid/bucket/game.iso".into();
        let dec_host = id.validate_replacement(&diff_host, 5 * 1024 * 1024 * 1024);
        assert!(matches!(
            dec_host,
            ReplacementDecision::InsufficientProof {
                can_verify_existing: true,
                ..
            }
        ));

        // Different object path on SAME host with IDENTICAL ETag & size!
        let mut diff_path = base_cand();
        diff_path.normalized_path = "/bucket/other-game.iso".into();
        let dec_path = id.validate_replacement(&diff_path, 5 * 1024 * 1024 * 1024);
        assert!(matches!(dec_path, ReplacementDecision::InsufficientProof { .. }));

        // Different representation query parameter (`variant=arm64`) with IDENTICAL ETag!
        let mut diff_param = base_cand();
        diff_param.representation_params.insert("variant".into(), "arm64".into());
        let dec_param = id.validate_replacement(&diff_param, 5 * 1024 * 1024 * 1024);
        assert!(matches!(dec_param, ReplacementDecision::InsufficientProof { .. }));
    }

    #[test]
    fn rejects_weak_etag_html_page_200_ok_size_change_and_etag_conflict() {
        let id = base_identity();

        // Weak ETag -> InsufficientProof (never auto-merge!)
        let mut weak = base_cand();
        weak.etag = Some("W/\"sha256-object-v1\"".into());
        weak.is_weak_etag = true;
        assert!(matches!(
            id.validate_replacement(&weak, 1024),
            ReplacementDecision::InsufficientProof {
                can_verify_existing: false,
                ..
            }
        ));

        // HTML login page -> HardReject
        let mut html = base_cand();
        html.content_type = "text/html; charset=utf-8".into();
        assert!(matches!(
            id.validate_replacement(&html, 1024),
            ReplacementDecision::HardReject { ref code, .. } if code == "html_or_error_page"
        ));

        // 200 OK on nonzero saved bytes -> HardReject
        let mut ok200 = base_cand();
        ok200.status_code = 200;
        assert!(matches!(
            id.validate_replacement(&ok200, 1024),
            ReplacementDecision::HardReject { ref code, .. } if code == "range_not_supported"
        ));

        // Conflicting strong ETag on same resource -> HardReject
        let mut conflict = base_cand();
        conflict.etag = Some("\"sha256-object-v2\"".into());
        assert!(matches!(
            id.validate_replacement(&conflict, 1024),
            ReplacementDecision::HardReject { ref code, .. } if code == "etag_conflict"
        ));

        // Size mismatch -> HardReject
        let mut diff_sz = base_cand();
        diff_sz.total_size = Some(999);
        assert!(matches!(
            id.validate_replacement(&diff_sz, 1024),
            ReplacementDecision::HardReject { ref code, .. } if code == "size_mismatch"
        ));
    }
}
