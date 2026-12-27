use crate::error::PakError;
use crate::identity::{extract_resource_locator, CandidateProbeResult, DownloadIdentity};
use crate::limiter::SpeedLimiter;
use crate::planner::{Segment, SegmentPlanner, DEFAULT_MIN_SPLIT_BYTES};
use crate::security::{
    filename_from_content_disposition, normalized_origin_key, sanitize_filename,
    url_carries_signed_or_secret_params, validate_download_url, verify_sha256,
};
use futures_util::StreamExt;
use reqwest::header::{
    HeaderMap, HeaderValue, ACCEPT_ENCODING, ACCEPT_RANGES, CONTENT_DISPOSITION, CONTENT_LENGTH,
    CONTENT_RANGE, COOKIE, ETAG, IF_RANGE, LAST_MODIFIED, RANGE, REFERER, RETRY_AFTER, USER_AGENT,
};
use reqwest::Client;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncSeekExt, AsyncWriteExt};
use tokio::sync::{mpsc, Mutex, Notify};
use url::Url;

/// Live open HTTP response held after single-use candidate verification so
/// `download_file` reuses that exact stream for the first missing gap without
/// issuing a redundant probe or burning the single-use token (REF-03).
pub struct HeldCandidateStream {
    pub probe: ProbeInfo,
    pub range_start: u64,
    pub range_end: u64,
    pub response: reqwest::Response,
}

#[derive(Clone)]
pub struct DownloadConfig {
    pub url: String,
    pub save_dir: PathBuf,
    pub filename: Option<String>,
    pub max_connections: usize,
    pub speed_limit_bps: u64,
    pub user_agent: String,
    pub referer: Option<String>,
    pub cookies: Option<String>,
    pub expected_sha256: Option<String>,
    pub proxy_url: Option<String>,
    pub expected_identity: Option<DownloadIdentity>,
    pub saved_segments: Option<Vec<Segment>>,
    /// Pre-opened target file (e.g. Android `ParcelFileDescriptor.detachFd()`).
    pub target_file: Option<Arc<std::fs::File>>,
    /// Optional process-wide shared bandwidth limiter across active transfers.
    pub global_limiter: Option<Arc<SpeedLimiter>>,
    /// Optional external cancellation wake signal for immediate worker wakeup.
    pub cancel_notify: Option<Arc<Notify>>,
    /// Optional stable task identifier used to scope `.pak.<task_id>.part` staging files.
    pub task_id: Option<u64>,
    /// Optional live single-use candidate stream handed straight into worker 0.
    pub held_stream: Option<Arc<Mutex<Option<HeldCandidateStream>>>>,
}

impl std::fmt::Debug for DownloadConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DownloadConfig")
            .field("url", &self.url)
            .field("save_dir", &self.save_dir)
            .field("filename", &self.filename)
            .field("max_connections", &self.max_connections)
            .field("speed_limit_bps", &self.speed_limit_bps)
            .finish_non_exhaustive()
    }
}

impl Default for DownloadConfig {
    fn default() -> Self {
        Self {
            url: String::new(),
            save_dir: PathBuf::from("."),
            filename: None,
            max_connections: 8,
            speed_limit_bps: 0,
            user_agent: "PakDownloadManager/0.1".to_string(),
            referer: None,
            cookies: None,
            expected_sha256: None,
            proxy_url: None,
            expected_identity: None,
            saved_segments: None,
            target_file: None,
            global_limiter: None,
            cancel_notify: None,
            task_id: None,
            held_stream: None,
        }
    }
}

#[derive(Clone, Debug)]
pub struct ProbeInfo {
    pub final_url: Url,
    pub filename: String,
    pub total_size: Option<u64>,
    pub resumable: bool,
    pub etag: String,
    pub last_modified: String,
    pub crossed_origin: bool,
    pub content_type: String,
    pub content_encoding: String,
}

#[derive(Clone, Debug)]
pub struct ProgressSnapshot {
    pub downloaded_bytes: u64,
    pub total_bytes: Option<u64>,
    pub speed_bps: u64,
    pub active_connections: usize,
    pub segments: Vec<Segment>,
    pub identity: Option<DownloadIdentity>,
}

/// Builds an HTTP/1.1 client so each concurrent worker opens a distinct TCP connection.
pub fn build_http_client(timeout_secs: u64) -> Result<Client, PakError> {
    build_http_client_with_proxy(timeout_secs, None)
}

pub fn build_http_client_with_proxy(
    timeout_secs: u64,
    proxy_url: Option<&str>,
) -> Result<Client, PakError> {
    let mut builder = Client::builder()
        .http1_only()
        .no_gzip()
        .no_brotli()
        .no_deflate()
        .connect_timeout(Duration::from_secs(timeout_secs.max(10)))
        .read_timeout(Duration::from_secs(timeout_secs.max(45)))
        .referer(false)
        .redirect(reqwest::redirect::Policy::none());

    if let Some(p) = proxy_url.map(str::trim).filter(|s| !s.is_empty()) {
        if let Ok(proxy) = reqwest::Proxy::all(p) {
            builder = builder.proxy(proxy);
        }
    }

    Ok(builder.build()?)
}

fn common_headers(cfg: &DownloadConfig) -> HeaderMap {
    let mut headers = HeaderMap::new();
    headers.insert(ACCEPT_ENCODING, HeaderValue::from_static("identity"));
    if let Ok(ua) = HeaderValue::from_str(&cfg.user_agent) {
        headers.insert(USER_AGENT, ua);
    }
    // Also cover restored jobs that predate header sanitation in the UI
    // (both bare `pixeldrain.eu.cc` and any `*.pixeldrain.eu.cc` subdomain).
    if Url::parse(&cfg.url)
        .ok()
        .and_then(|url| {
            url.host_str().map(|h| {
                let host = h.trim_end_matches('.').to_ascii_lowercase();
                host == "pixeldrain.eu.cc" || host.ends_with(".pixeldrain.eu.cc")
            })
        })
        .unwrap_or(false)
    {
        return headers;
    }
    if let Some(ref r) = cfg.referer {
        if !r.is_empty() {
            if let Ok(hv) = HeaderValue::from_str(r) {
                headers.insert(REFERER, hv);
            }
        }
    }
    if let Some(ref c) = cfg.cookies {
        if !c.is_empty() {
            if let Ok(hv) = HeaderValue::from_str(c) {
                headers.insert(COOKIE, hv);
            }
        }
    }
    headers
}

fn parse_content_range_bounds(val: &str) -> Option<(u64, u64, Option<u64>)> {
    let rest = val.trim().strip_prefix("bytes ")?;
    let (range_part, total_part) = rest.split_once('/')?;
    let (start_s, end_s) = range_part.split_once('-')?;
    let start = start_s.trim().parse::<u64>().ok()?;
    let end = end_s.trim().parse::<u64>().ok()?;
    let total = if total_part.trim() == "*" {
        None
    } else {
        Some(total_part.trim().parse::<u64>().ok()?)
    };
    Some((start, end, total))
}

fn parse_total_from_content_range(val: &str) -> Option<u64> {
    let (_, total) = val.rsplit_once('/')?;
    if total.trim() == "*" {
        return None;
    }
    total.trim().parse::<u64>().ok()
}

fn strip_sensitive_headers(headers: &mut HeaderMap) {
    headers.remove(COOKIE);
    headers.remove(REFERER);
    headers.remove(reqwest::header::AUTHORIZATION);
    headers.remove(reqwest::header::PROXY_AUTHORIZATION);
    headers.remove("x-auth-token");
    headers.remove("x-api-key");
}

fn has_sensitive_headers(headers: &HeaderMap) -> bool {
    headers.contains_key(COOKIE)
        || headers.contains_key(reqwest::header::AUTHORIZATION)
        || headers.contains_key(reqwest::header::PROXY_AUTHORIZATION)
        || headers.contains_key("x-auth-token")
        || headers.contains_key("x-api-key")
}

/// Retain range validators across redirects, but never replay page credentials
/// to a different normalized origin (including workers starting on a resolved
/// CDN URL or A -> B -> A bounces), detect redirect loops, and reject
/// HTTPS -> HTTP downgrades for credentialed or signed requests before sending.
async fn send_download_get(
    client: &Client,
    source: &str,
    mut url: Url,
    mut headers: HeaderMap,
) -> Result<(reqwest::Response, bool), PakError> {
    let src_url = validate_download_url(source)?;
    let origin = normalized_origin_key(&src_url)
        .ok_or_else(|| PakError::InvalidUrl("Unresolvable source origin".into()))?;
    let mut sensitive_tainted =
        has_sensitive_headers(&headers) || url_carries_signed_or_secret_params(&src_url);

    // Enforce downgrade block even when a worker starts directly on a resolved URL.
    if src_url.scheme() == "https"
        && url.scheme() == "http"
        && (sensitive_tainted || url_carries_signed_or_secret_params(&url))
    {
        return Err(PakError::InsecureDowngrade);
    }

    let mut visited = std::collections::HashSet::with_capacity(12);
    visited.insert(url.as_str().to_string());
    let mut stripped_once = false;

    for hop in 0..=10 {
        let cur_origin = normalized_origin_key(&url);
        if stripped_once || cur_origin.as_ref() != Some(&origin) {
            strip_sensitive_headers(&mut headers);
            stripped_once = true;
        }
        let response = client.get(url.clone()).headers(headers.clone()).send().await?;
        if !matches!(response.status().as_u16(), 301 | 302 | 303 | 307 | 308) {
            return Ok((response, stripped_once));
        }
        let Some(location) = response.headers().get(reqwest::header::LOCATION) else {
            return Ok((response, stripped_once));
        };
        if hop == 10 {
            break;
        }
        let next_raw = location
            .to_str()
            .ok()
            .and_then(|s| url.join(s).ok())
            .ok_or_else(|| PakError::InvalidUrl("Invalid download redirect".into()))?;
        let next = validate_download_url(next_raw.as_str())?;
        if url_carries_signed_or_secret_params(&next) {
            sensitive_tainted = true;
        }
        if url.scheme() == "https" && next.scheme() == "http" && sensitive_tainted {
            return Err(PakError::InsecureDowngrade);
        }
        if normalized_origin_key(&next) != cur_origin || normalized_origin_key(&next).as_ref() != Some(&origin) {
            strip_sensitive_headers(&mut headers);
            stripped_once = true;
        }
        if !visited.insert(next.as_str().to_string()) {
            return Err(PakError::InvalidUrl("Redirect loop detected".into()));
        }
        url = next;
    }
    Err(PakError::InvalidUrl("Too many download redirects".into()))
}

/// Probes a URL using a 1-byte range request to detect file size, resumability, and filename.
pub async fn probe_url(client: &Client, cfg: &DownloadConfig) -> Result<ProbeInfo, PakError> {
    let url = validate_download_url(&cfg.url)?;
    let mut headers = common_headers(cfg);
    headers.insert(RANGE, HeaderValue::from_static("bytes=0-0"));

    let (resp, crossed_origin) = send_download_get(client, &cfg.url, url.clone(), headers).await?;
    let status = resp.status();
    if status.as_u16() == 429 || (status.as_u16() == 503 && resp.headers().contains_key(RETRY_AFTER)) {
        let retry_after_secs = resp
            .headers()
            .get(RETRY_AFTER)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.trim().parse::<u64>().ok())
            .unwrap_or(5)
            .clamp(1, 120);
        return Err(PakError::RateLimited { retry_after_secs });
    }
    if status.as_u16() == 416 {
        let srv_tot = resp
            .headers()
            .get(CONTENT_RANGE)
            .and_then(|v| v.to_str().ok())
            .and_then(parse_total_from_content_range);
        let msg = match srv_tot {
            Some(t) => format!("Range Not Satisfiable total={t}"),
            None => "Range Not Satisfiable".to_string(),
        };
        return Err(PakError::Http { status: 416, message: msg });
    }
    if status.as_u16() == 403 {
        let snippet = read_capped_text_snippet(resp, 2048).await;
        return Err(PakError::Http {
            status: 403,
            message: if snippet.is_empty() {
                "Forbidden".to_string()
            } else {
                snippet
            },
        });
    }
    if !status.is_success() {
        return Err(PakError::Http {
            status: status.as_u16(),
            message: status.canonical_reason().unwrap_or("HTTP Error").to_string(),
        });
    }

    let final_url = resp.url().clone();
    let resp_headers = resp.headers();

    let etag = resp_headers
        .get(ETAG)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_string();

    let last_modified = resp_headers
        .get(LAST_MODIFIED)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_string();

    let cd_name = resp_headers
        .get(CONTENT_DISPOSITION)
        .and_then(|v| v.to_str().ok())
        .and_then(filename_from_content_disposition);

    let url_name = final_url
        .path_segments()
        .and_then(|mut s| s.next_back())
        .filter(|s| !s.is_empty())
        .map(sanitize_filename)
        .unwrap_or_else(|| "download.bin".to_string());

    let filename = cfg
        .filename
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .map(sanitize_filename)
        .or(cd_name)
        .unwrap_or(url_name);

    let (resumable, total_size) = if status.as_u16() == 206 {
        let total = resp_headers
            .get(CONTENT_RANGE)
            .and_then(|v| v.to_str().ok())
            .and_then(parse_total_from_content_range);
        (true, total)
    } else {
        let accepts = resp_headers
            .get(ACCEPT_RANGES)
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.eq_ignore_ascii_case("bytes"));
        let total = resp_headers
            .get(CONTENT_LENGTH)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.parse::<u64>().ok());
        (accepts && total.is_some(), total)
    };

    let content_type = resp_headers
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_string();
    let content_encoding = resp_headers
        .get(reqwest::header::CONTENT_ENCODING)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_string();

    Ok(ProbeInfo {
        final_url,
        filename,
        total_size,
        resumable,
        etag,
        last_modified,
        crossed_origin,
        content_type,
        content_encoding,
    })
}

async fn read_capped_text_snippet(resp: reqwest::Response, max_bytes: usize) -> String {
    let mut stream = resp.bytes_stream();
    let mut buf = Vec::with_capacity(max_bytes.min(2048));
    while let Some(Ok(chunk)) = stream.next().await {
        let take = (max_bytes.saturating_sub(buf.len())).min(chunk.len());
        buf.extend_from_slice(&chunk[..take]);
        if buf.len() >= max_bytes {
            break;
        }
    }
    String::from_utf8_lossy(&buf)
        .replace(['\r', '\n'], " ")
        .trim()
        .to_string()
}

/// Probes a candidate replacement URL for Refresh Download Address (P2-B).
///
/// - When `single_use_range` is `Some((start, end))` (`start < end`), requests
///   that exact first missing byte gap conditionally with `Accept-Encoding: identity`
///   and holds the live `reqwest::Response` stream WITHOUT writing to disk so
///   single-use signed links are never burned on a throwaway 1-byte probe (REF-03)!
/// - Otherwise issues a bounded `Range: bytes=0-0` probe and drops the body.
pub async fn probe_candidate(
    cfg: &DownloadConfig,
    single_use_range: Option<(u64, u64)>,
    if_range_validator: Option<&str>,
) -> Result<(CandidateProbeResult, Option<HeldCandidateStream>), PakError> {
    let client = build_http_client_with_proxy(20, cfg.proxy_url.as_deref())?;
    let url = validate_download_url(&cfg.url)?;
    let mut headers = common_headers(cfg);

    let (req_start, req_end, is_single_use) = match single_use_range {
        Some((s, e)) if e > s => (s, e - 1, true),
        _ => (0u64, 0u64, false),
    };
    let range_hdr = format!("bytes={req_start}-{req_end}");
    if let Ok(hv) = HeaderValue::from_str(&range_hdr) {
        headers.insert(RANGE, hv);
    }
    if is_single_use {
        if let Some(val) = if_range_validator.map(str::trim).filter(|v| !v.is_empty()) {
            if let Ok(hv) = HeaderValue::from_str(val) {
                headers.insert(IF_RANGE, hv);
            }
        }
    }

    let (resp, crossed_origin) = send_download_get(&client, &cfg.url, url, headers).await?;
    let status_code = resp.status().as_u16();
    let final_url = resp.url().clone();
    let hdrs = resp.headers().clone();

    let (final_origin, normalized_path, representation_params) =
        extract_resource_locator(final_url.as_str());
    let etag = hdrs
        .get(ETAG)
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let is_weak_etag = etag.as_deref().is_some_and(|e| e.starts_with("W/"));
    let last_modified = hdrs
        .get(LAST_MODIFIED)
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let content_type = hdrs
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_string();
    let content_encoding = hdrs
        .get(reqwest::header::CONTENT_ENCODING)
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    let mut total_size: Option<u64> = None;
    let mut resumable = false;
    let mut content_range_valid = false;
    let mut content_range_total: Option<u64> = None;

    if status_code == 206 {
        if let Some(cr) = hdrs.get(CONTENT_RANGE).and_then(|v| v.to_str().ok()) {
            if let Some((cr_start, cr_end, cr_tot)) = parse_content_range_bounds(cr) {
                content_range_total = cr_tot;
                total_size = cr_tot;
                let bounds_ok = cr_start == req_start
                    && cr_end >= cr_start
                    && cr_end <= req_end
                    && cr_tot.is_none_or(|t| cr_end < t);
                content_range_valid = bounds_ok;
                resumable = bounds_ok;
            }
        }
    } else if status_code == 200 {
        total_size = hdrs
            .get(CONTENT_LENGTH)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.parse::<u64>().ok());
        let accepts = hdrs
            .get(ACCEPT_RANGES)
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.eq_ignore_ascii_case("bytes"));
        resumable = accepts && total_size.is_some() && req_start == 0;
    } else if status_code == 416 {
        content_range_total = hdrs
            .get(CONTENT_RANGE)
            .and_then(|v| v.to_str().ok())
            .and_then(parse_total_from_content_range);
    }

    let error_body_hint = if status_code == 403 || status_code == 410 || status_code == 401 {
        Some(read_capped_text_snippet(resp, 2048).await)
    } else if is_single_use && status_code == 206 && content_range_valid {
        let filename = cfg
            .filename
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .map(sanitize_filename)
            .unwrap_or_else(|| "download.bin".to_string());
        let probe_info = ProbeInfo {
            final_url: final_url.clone(),
            filename,
            total_size,
            resumable,
            etag: etag.clone().unwrap_or_default(),
            last_modified: last_modified.clone().unwrap_or_default(),
            crossed_origin,
            content_type: content_type.clone(),
            content_encoding: content_encoding.clone().unwrap_or_default(),
        };
        let held = HeldCandidateStream {
            probe: probe_info,
            range_start: req_start,
            range_end: req_end + 1,
            response: resp,
        };
        let result = CandidateProbeResult {
            status_code,
            original_url: cfg.url.clone(),
            final_url: final_url.to_string(),
            final_origin,
            normalized_path,
            representation_params,
            total_size,
            resumable,
            etag,
            is_weak_etag,
            last_modified,
            content_type,
            content_encoding,
            content_range_valid,
            content_range_total,
            error_body_hint: None,
            is_single_use: true,
            held_stream_id: None,
        };
        return Ok((result, Some(held)));
    } else {
        drop(resp);
        None
    };

    Ok((
        CandidateProbeResult {
            status_code,
            original_url: cfg.url.clone(),
            final_url: final_url.to_string(),
            final_origin,
            normalized_path,
            representation_params,
            total_size,
            resumable,
            etag,
            is_weak_etag,
            last_modified,
            content_type,
            content_encoding,
            content_range_valid,
            content_range_total,
            error_body_hint,
            is_single_use,
            held_stream_id: None,
        },
        None,
    ))
}

/// Optional consented "Verify Existing Download" (P2-B §9.3):
/// Streams every committed byte interval `[seg.start, seg.pos)` from a pinned
/// candidate URL (`If-Range: <pinned_validator>`) and compares byte-for-byte
/// against the local `.part` file in 64 KiB chunks. Never modifies `.part` and
/// supports immediate cancellation on every chunk.
pub async fn verify_existing_partial_against_candidate(
    cfg: &DownloadConfig,
    part_path: &std::path::Path,
    saved_segments: &[Segment],
    pinned_validator: &str,
    cancel: Arc<AtomicBool>,
) -> Result<(bool, u64, String), PakError> {
    if pinned_validator.trim().is_empty() || pinned_validator.trim().starts_with("W/") {
        return Ok((
            false,
            0,
            "Candidate does not provide a strong ETag validator for pinned verification.".into(),
        ));
    }
    let client = build_http_client_with_proxy(30, cfg.proxy_url.as_deref())?;
    let url = validate_download_url(&cfg.url)?;
    let mut local_file = tokio::fs::File::open(part_path).await?;
    let mut verified_bytes: u64 = 0;

    let mut intervals: Vec<(u64, u64)> = saved_segments
        .iter()
        .filter(|s| s.pos > s.start)
        .map(|s| (s.start, s.pos))
        .collect();
    intervals.sort_by_key(|(s, _)| *s);

    use tokio::io::AsyncReadExt;
    let mut local_buf = vec![0u8; 64 * 1024];

    for (start, end_excl) in intervals {
        if cancel.load(Ordering::Acquire) {
            return Err(PakError::Cancelled);
        }
        let mut headers = common_headers(cfg);
        let range_val = format!("bytes={start}-{}", end_excl - 1);
        if let Ok(hv) = HeaderValue::from_str(&range_val) {
            headers.insert(RANGE, hv);
        }
        if let Ok(hv) = HeaderValue::from_str(pinned_validator.trim()) {
            headers.insert(IF_RANGE, hv);
        }

        let (resp, _) = send_download_get(&client, &cfg.url, url.clone(), headers).await?;
        if resp.status().as_u16() != 206 {
            return Ok((
                false,
                verified_bytes,
                format!(
                    "Candidate changed or stopped honoring pinned range during verification (HTTP {}).",
                    resp.status().as_u16()
                ),
            ));
        }
        if let Some(resp_etag) = resp.headers().get(ETAG).and_then(|v| v.to_str().ok()) {
            if resp_etag.trim() != pinned_validator.trim() {
                return Ok((
                    false,
                    verified_bytes,
                    "Candidate version (ETag) changed during verification.".into(),
                ));
            }
        }
        local_file.seek(std::io::SeekFrom::Start(start)).await?;
        let mut stream = resp.bytes_stream();
        let mut expected_remaining = end_excl - start;
        while let Some(chunk_res) = stream.next().await {
            if cancel.load(Ordering::Acquire) {
                return Err(PakError::Cancelled);
            }
            let chunk = chunk_res?;
            if chunk.is_empty() {
                continue;
            }
            if (chunk.len() as u64) > expected_remaining {
                return Ok((
                    false,
                    verified_bytes,
                    "Candidate returned more bytes than requested range.".into(),
                ));
            }
            let mut offset = 0usize;
            while offset < chunk.len() {
                let want = (chunk.len() - offset).min(local_buf.len());
                local_file.read_exact(&mut local_buf[..want]).await?;
                if local_buf[..want] != chunk[offset..offset + want] {
                    return Ok((
                        false,
                        verified_bytes,
                        format!(
                            "Byte mismatch detected at offset {} — candidate file differs from saved partial.",
                            start + (end_excl - start - expected_remaining) + offset as u64
                        ),
                    ));
                }
                offset += want;
            }
            expected_remaining -= chunk.len() as u64;
            verified_bytes += chunk.len() as u64;
        }
        if expected_remaining != 0 {
            return Ok((
                false,
                verified_bytes,
                "Candidate ended stream early during verification.".into(),
            ));
        }
    }

    Ok((
        true,
        verified_bytes,
        format!("Verified all {verified_bytes} saved bytes match the candidate byte-for-byte."),
    ))
}

struct WorkerCtx {
    client: Client,
    cfg: DownloadConfig,
    url: Url,
    part_path: PathBuf,
    validator: String,
    resumable: bool,
    expected_total_size: Option<u64>,
    expected_encoding: String,
    planner: Mutex<SegmentPlanner>,
    limiter: SpeedLimiter,
    cancel: Arc<AtomicBool>,
    done_notify: Arc<Notify>,
    start_instant: Instant,
}

impl WorkerCtx {
    fn now_ms(&self) -> u64 {
        self.start_instant.elapsed().as_millis() as u64
    }
}

async fn cancelled(flag: &AtomicBool, signal: Option<&Notify>) {
    loop {
        let wake = async {
            if let Some(n) = signal { n.notified().await } else { std::future::pending::<()>().await }
        };
        if flag.load(Ordering::Acquire) { return; }
        tokio::select! {
            _ = wake => {},
            _ = tokio::time::sleep(Duration::from_millis(40)) => {},
        }
    }
}

async fn verify_output(file: Arc<std::fs::File>, size: u64,
    expected: Option<String>, cancel: Arc<AtomicBool>) -> Result<(), PakError> {
    tokio::task::spawn_blocking(move || {
        use sha2::{Digest, Sha256};
        file.sync_data()?;
        if file.metadata()?.len() != size {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "Output length mismatch").into());
        }
        if let Some(hex) = expected {
            let mut hash = Sha256::new();
            let mut offset = 0;
            let mut buf = [0u8; 65536];
            while offset < size {
                if cancel.load(Ordering::Acquire) { return Err(PakError::Cancelled); }
                #[cfg(unix)]
                let n = std::os::unix::fs::FileExt::read_at(&*file, &mut buf, offset)?;
                #[cfg(windows)]
                let n = std::os::windows::fs::FileExt::seek_read(&*file, &mut buf, offset)?;
                if n == 0 { return Err(std::io::Error::from(std::io::ErrorKind::UnexpectedEof).into()); }
                hash.update(&buf[..n]);
                offset += n as u64;
            }
            let actual = format!("{:x}", hash.finalize());
            let expected = hex.trim().to_ascii_lowercase();
            if actual != expected { return Err(PakError::ChecksumMismatch { expected, actual }); }
        }
        if cancel.load(Ordering::Acquire) { return Err(PakError::Cancelled); }
        Ok(())
    }).await.map_err(std::io::Error::other)?
}

async fn replace_file_with_retry(
    staged: &std::path::Path,
    dest: &std::path::Path,
) -> Result<(), PakError> {
    for attempt in 0..3u8 {
        match tokio::fs::rename(staged, dest).await {
            Ok(()) => return Ok(()),
            Err(_) if attempt < 2 => {
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            Err(e) => return Err(e.into()),
        }
    }
    unreachable!()
}

/// Validates saved resume segments before touching any on-disk `.part` file.
/// Enforces sorted, non-overlapping half-open intervals `[start, end)` with
/// `start <= pos <= end` and `end <= total_size` (when known).
/// Returns `(committed_bytes, max_written_pos)`.
pub fn validate_saved_segments(
    segs: &[Segment],
    total_size: Option<u64>,
) -> Result<(u64, u64), PakError> {
    if segs.is_empty() {
        return Ok((0, 0));
    }
    let mut sorted: Vec<&Segment> = segs.iter().collect();
    sorted.sort_by_key(|s| (s.start, s.end));
    let mut prev_end = 0u64;
    let mut committed = 0u64;
    let mut max_pos = 0u64;
    for (idx, s) in sorted.iter().enumerate() {
        if s.pos < s.start || s.pos > s.end {
            return Err(PakError::LocalPartialChanged(format!(
                "Segment {} has out-of-bounds cursor ({} not in {}..={})",
                s.id, s.pos, s.start, s.end
            )));
        }
        if idx > 0 && s.start < prev_end {
            return Err(PakError::LocalPartialChanged(format!(
                "Segment {} overlaps prior interval ({} < {})",
                s.id, s.start, prev_end
            )));
        }
        if let Some(ts) = total_size {
            if s.end > ts {
                return Err(PakError::LocalPartialChanged(format!(
                    "Segment {} end ({}) exceeds remote size ({})",
                    s.id, s.end, ts
                )));
            }
        }
        committed = committed.saturating_add(s.pos.saturating_sub(s.start));
        if s.pos > max_pos {
            max_pos = s.pos;
        }
        prev_end = s.end;
    }
    Ok((committed, max_pos))
}

/// Runs a complete multi-segment download to `save_dir/filename` (or `cfg.target_file`), returning the final path.
pub async fn download_file(
    mut cfg: DownloadConfig,
    cancel: Arc<AtomicBool>,
    progress_tx: Option<mpsc::UnboundedSender<ProgressSnapshot>>,
) -> Result<PathBuf, PakError> {
    let client = build_http_client_with_proxy(30, cfg.proxy_url.as_deref())?;
    let mut used_held_stream = false;
    let probe = if let Some(ref held_lock) = cfg.held_stream {
        let maybe_probe = held_lock
            .lock()
            .await
            .as_ref()
            .map(|h| h.probe.clone());
        if let Some(p) = maybe_probe {
            used_held_stream = true;
            p
        } else {
            let mut probe_attempt = 0u8;
            loop {
                if cancel.load(Ordering::Relaxed) {
                    return Err(PakError::Cancelled);
                }
                let result = tokio::select! {
                    _ = cancelled(&cancel, cfg.cancel_notify.as_deref()) => return Err(PakError::Cancelled),
                    result = probe_url(&client, &cfg) => result,
                };
                match result {
                    Ok(p) => break p,
                    Err(e) if e.is_retryable() && probe_attempt < 3 => {
                        probe_attempt += 1;
                        tokio::select! {
                            _ = cancelled(&cancel, cfg.cancel_notify.as_deref()) => return Err(PakError::Cancelled),
                            _ = tokio::time::sleep(e.retry_delay(probe_attempt)) => {}
                        }
                    }
                    Err(e) => return Err(e),
                }
            }
        }
    } else {
        let mut probe_attempt = 0u8;
        loop {
            if cancel.load(Ordering::Relaxed) {
                return Err(PakError::Cancelled);
            }
            let result = tokio::select! {
                _ = cancelled(&cancel, cfg.cancel_notify.as_deref()) => return Err(PakError::Cancelled),
                result = probe_url(&client, &cfg) => result,
            };
            match result {
                Ok(p) => break p,
                Err(e) if e.is_retryable() && probe_attempt < 3 => {
                    probe_attempt += 1;
                    tokio::select! {
                        _ = cancelled(&cancel, cfg.cancel_notify.as_deref()) => return Err(PakError::Cancelled),
                        _ = tokio::time::sleep(e.retry_delay(probe_attempt)) => {}
                    }
                }
                Err(e) => return Err(e),
            }
        }
    };

    if let Some(ref expected_id) = cfg.expected_identity {
        expected_id.validate_resume(&probe)?;
    }
    // Permanently drop source credentials if the probe crossed any origin boundary
    // (including A -> B -> A bounces) so segment workers can never restore them.
    if probe.crossed_origin {
        cfg.cookies = None;
        cfg.referer = None;
    }
    let identity = DownloadIdentity::from_probe(&cfg.url, &probe);

    let using_external_fd = cfg.target_file.is_some();
    // Lock destination filename to caller-specified locked filename when present.
    let locked_name = cfg
        .filename
        .as_deref()
        .map(sanitize_filename)
        .filter(|n| !n.is_empty())
        .unwrap_or_else(|| probe.filename.clone());
    let final_path = cfg.save_dir.join(&locked_name);
    let legacy_part_path = cfg.save_dir.join(format!("{locked_name}.pak.part"));
    let scoped_part_path = match cfg.task_id {
        Some(tid) if tid > 0 => cfg.save_dir.join(format!("{locked_name}.pak.{tid}.part")),
        _ => legacy_part_path.clone(),
    };
    // Preserve seamless resume for pre-upgrade `.pak.part` files when saved_segments exist.
    let part_path = if !using_external_fd
        && scoped_part_path != legacy_part_path
        && cfg.saved_segments.as_ref().is_some_and(|s| !s.is_empty())
        && !tokio::fs::try_exists(&scoped_part_path).await.unwrap_or(false)
        && tokio::fs::try_exists(&legacy_part_path).await.unwrap_or(false)
    {
        legacy_part_path
    } else {
        scoped_part_path
    };

    // P1-C: Strict resume reconciliation — NEVER silently truncate an existing
    // `.part` file or ignore lost saved progress!
    let reconciled_saved = if let Some(segs) = cfg.saved_segments.clone().filter(|s| !s.is_empty()) {
        let (committed_bytes, max_pos) = validate_saved_segments(&segs, probe.total_size)?;
        if committed_bytes > 0 {
            if !probe.resumable {
                return Err(PakError::RangeNotSupported);
            }
            if let Some(ref ext_file) = cfg.target_file {
                let ext_len = ext_file.metadata().map(|m| m.len()).unwrap_or(0);
                if ext_len < max_pos {
                    return Err(PakError::LocalPartialMissing(format!(
                        "Scoped target document has {ext_len} bytes, expected at least {max_pos}"
                    )));
                }
                if let Some(ts) = probe.total_size {
                    if ext_len > ts {
                        return Err(PakError::LocalPartialChanged(format!(
                            "Scoped target document ({ext_len} bytes) exceeds remote size ({ts})"
                        )));
                    }
                }
                Some(segs)
            } else {
                let meta = match tokio::fs::metadata(&part_path).await {
                    Ok(m) => m,
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                        return Err(PakError::LocalPartialMissing(
                            part_path.to_string_lossy().into_owned(),
                        ));
                    }
                    Err(e) => return Err(PakError::Io(e)),
                };
                if meta.len() < max_pos {
                    return Err(PakError::LocalPartialChanged(format!(
                        "Partial file length ({}) is smaller than checkpoint ({max_pos})",
                        meta.len()
                    )));
                }
                if let Some(ts) = probe.total_size {
                    if meta.len() > ts {
                        return Err(PakError::LocalPartialChanged(format!(
                            "Partial file length ({}) exceeds remote size ({ts})",
                            meta.len()
                        )));
                    }
                }
                Some(segs)
            }
        } else {
            None
        }
    } else {
        None
    };

    if let Some(ref ext_file) = cfg.target_file {
        if let Some(size) = probe.total_size {
            let cur_len = ext_file.metadata().map(|m| m.len()).unwrap_or(0);
            if reconciled_saved.is_none() || cur_len < size {
                ext_file.set_len(size)?;
            }
        }
    } else {
        tokio::fs::create_dir_all(&cfg.save_dir).await?;
        let file = tokio::fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(reconciled_saved.is_none())
            .open(&part_path)
            .await?;
        if let Some(size) = probe.total_size {
            let cur_len = file.metadata().await.map(|m| m.len()).unwrap_or(0);
            if reconciled_saved.is_none() || cur_len < size {
                file.set_len(size).await?;
            }
        }
        file.sync_data().await?;
    }

    // Handle exact 0-byte files cleanly without issuing any extra GET request.
    if probe.total_size == Some(0) {
        if let Some(ref tx) = progress_tx {
            let _ = tx.send(ProgressSnapshot {
                downloaded_bytes: 0,
                total_bytes: Some(0),
                speed_bps: 0,
                active_connections: 0,
                segments: vec![Segment {
                    id: 0,
                    start: 0,
                    pos: 0,
                    end: 0,
                    busy: false,
                    last_progress_ms: 0,
                }],
                identity: Some(identity),
            });
        }
        if let Some(file) = &cfg.target_file {
            verify_output(file.clone(), 0, cfg.expected_sha256.clone(), cancel.clone()).await?;
        } else {
            if let Some(ref expected) = cfg.expected_sha256 {
                verify_sha256(&part_path, expected).await?;
            }
            if cancel.load(Ordering::Acquire) {
                return Err(PakError::Cancelled);
            }
            replace_file_with_retry(&part_path, &final_path).await?;
        }
        return Ok(final_path);
    }

    let validator = identity.strong_validator().unwrap_or("").to_string();

    // Single-use held streams must NEVER spawn speculative parallel connections!
    let target_conns = if used_held_stream {
        1
    } else if probe.resumable && probe.total_size.is_some() {
        cfg.max_connections.clamp(1, 32)
    } else {
        1
    };

    let planner = match reconciled_saved {
        Some(segs) => SegmentPlanner::from_saved(segs),
        None => SegmentPlanner::new(probe.total_size),
    };

    if let Some(ref tx) = progress_tx {
        let _ = tx.send(ProgressSnapshot {
            downloaded_bytes: planner.total_downloaded(),
            total_bytes: probe.total_size,
            speed_bps: 0,
            active_connections: 0,
            segments: planner.segments.clone(),
            identity: Some(identity.clone()),
        });
    }

    let done_notify = cfg
        .cancel_notify
        .clone()
        .unwrap_or_else(|| Arc::new(Notify::new()));

    let ctx = Arc::new(WorkerCtx {
        client,
        cfg,
        url: probe.final_url,
        part_path: part_path.clone(),
        validator,
        resumable: probe.resumable,
        expected_total_size: probe.total_size,
        expected_encoding: probe.content_encoding.trim().to_ascii_lowercase(),
        planner: Mutex::new(planner),
        limiter: SpeedLimiter::new(0),
        cancel: cancel.clone(),
        done_notify: done_notify.clone(),
        start_instant: Instant::now(),
    });
    ctx.limiter.set_rate(ctx.cfg.speed_limit_bps);

    // Adaptive startup: begin with up to 4 workers and ramp up remaining workers
    // only if large & resumable, waking immediately via `done_notify` on finish/cancel.
    let initial_conns = target_conns.min(4);
    let mut handles = Vec::new();
    for worker_idx in 0..initial_conns {
        let c = ctx.clone();
        handles.push(tokio::spawn(async move {
            if worker_idx > 0 {
                let delay = Duration::from_millis((worker_idx as u64) * 60);
                tokio::select! {
                    _ = tokio::time::sleep(delay) => {}
                    _ = c.done_notify.notified() => {
                        return Ok(());
                    }
                }
            }
            if c.cancel.load(Ordering::Relaxed) {
                return Ok(());
            }
            run_worker(c).await
        }));
    }
    if target_conns > initial_conns && probe.total_size.unwrap_or(0) >= 2 * 1024 * 1024 {
        for worker_idx in initial_conns..target_conns {
            let c = ctx.clone();
            handles.push(tokio::spawn(async move {
                let delay =
                    Duration::from_millis(600 + ((worker_idx - initial_conns) as u64) * 80);
                tokio::select! {
                    _ = tokio::time::sleep(delay) => {}
                    _ = c.done_notify.notified() => {
                        return Ok(());
                    }
                }
                if c.cancel.load(Ordering::Relaxed) {
                    return Ok(());
                }
                run_worker(c).await
            }));
        }
    }

    // Progress reporter loop + external cancel watcher so delayed/throttled
    // workers wake promptly even if cancel_notify wasn't signalled directly.
    let reporter_ctx = ctx.clone();
    let total_size = probe.total_size;
    let reporter_tx = progress_tx.clone();
    let reporter_identity = identity.clone();
    let reporter = tokio::spawn(async move {
        let mut last_bytes = 0u64;
        let mut last_tick = Instant::now();
        loop {
            tokio::select! {
                _ = tokio::time::sleep(Duration::from_millis(120)) => {}
                _ = reporter_ctx.done_notify.notified() => {
                    break;
                }
            }
            if reporter_ctx.cancel.load(Ordering::Relaxed) {
                reporter_ctx.done_notify.notify_waiters();
                break;
            }
            let (done, active, segs, all_done) = {
                let p = reporter_ctx.planner.lock().await;
                let active = p.segments.iter().filter(|s| s.busy).count();
                (p.total_downloaded(), active, p.segments.clone(), p.all_done())
            };
            if all_done {
                reporter_ctx.done_notify.notify_waiters();
            }
            let elapsed = last_tick.elapsed().as_secs_f64();
            if elapsed >= 0.24 || all_done {
                let speed = ((done.saturating_sub(last_bytes)) as f64 / elapsed.max(0.001)) as u64;
                last_bytes = done;
                last_tick = Instant::now();

                if let Some(ref tx) = reporter_tx {
                    let _ = tx.send(ProgressSnapshot {
                        downloaded_bytes: done,
                        total_bytes: total_size,
                        speed_bps: speed,
                        active_connections: active,
                        segments: segs,
                        identity: Some(reporter_identity.clone()),
                    });
                }
                if all_done {
                    break;
                }
            }
        }
    });

    let mut first_err: Option<PakError> = None;
    for h in handles {
        match h.await {
            Ok(Ok(())) => {}
            Ok(Err(e)) => {
                if first_err.is_none() {
                    first_err = Some(e);
                }
                ctx.done_notify.notify_waiters();
            }
            Err(join_err) => {
                if first_err.is_none() {
                    first_err = Some(PakError::Io(std::io::Error::other(format!(
                        "Download worker terminated abnormally: {join_err}"
                    ))));
                }
                ctx.done_notify.notify_waiters();
            }
        }
    }
    ctx.done_notify.notify_waiters();
    reporter.abort();

    // P1-C Ordered Drain & Flush: ensure all written bytes are flushed to disk
    // (`sync_data`) BEFORE emitting the final checkpoint snapshot or returning
    // `Cancelled`/`Err` so SQLite checkpoint commit never outruns disk data.
    let (final_done, final_all_done, final_segs) = {
        let p = ctx.planner.lock().await;
        (p.total_downloaded(), p.all_done(), p.segments.clone())
    };
    if final_done > 0 {
        if let Some(ref ext_file) = ctx.cfg.target_file {
            let ext_clone = Arc::clone(ext_file);
            let _ = tokio::task::spawn_blocking(move || ext_clone.sync_data()).await;
        } else if let Ok(f) = tokio::fs::OpenOptions::new()
            .write(true)
            .open(&part_path)
            .await
        {
            let _ = f.sync_data().await;
        }
    }
    let final_total = total_size.or(if final_all_done { Some(final_done) } else { None });
    if let Some(ref tx) = progress_tx {
        let _ = tx.send(ProgressSnapshot {
            downloaded_bytes: final_done,
            total_bytes: final_total,
            speed_bps: 0,
            active_connections: 0,
            segments: final_segs,
            identity: Some(identity.clone()),
        });
    }

    if cancel.load(Ordering::Relaxed) {
        return Err(PakError::Cancelled);
    }
    if let Some(err) = first_err {
        return Err(err);
    }

    // Strict completion invariant: NEVER publish an incomplete file!
    if !final_all_done {
        return Err(PakError::Io(std::io::Error::new(
            std::io::ErrorKind::UnexpectedEof,
            "Download ended before all byte ranges were completed.",
        )));
    }
    if let Some(expected_total) = total_size {
        if final_done != expected_total {
            return Err(PakError::Io(std::io::Error::new(
                std::io::ErrorKind::UnexpectedEof,
                format!("Incomplete transfer: received {final_done} of {expected_total} bytes."),
            )));
        }
    }

    if let Some(ref ext_file) = ctx.cfg.target_file {
        verify_output(ext_file.clone(), final_done, ctx.cfg.expected_sha256.clone(), cancel.clone()).await?;
    } else {
        if let Some(ref expected) = ctx.cfg.expected_sha256 {
            if let Err(err) = verify_sha256(&part_path, expected).await {
                if matches!(err, PakError::ChecksumMismatch { .. }) {
                    let fname = final_path
                        .file_name()
                        .and_then(|n| n.to_str())
                        .unwrap_or("download.bin");
                    quarantine_corrupt_file(&part_path, &ctx.cfg.save_dir, fname).await;
                }
                return Err(err);
            }
        }
        if cancel.load(Ordering::Acquire) { return Err(PakError::Cancelled); }
        replace_file_with_retry(&part_path, &final_path).await?;
    }
    Ok(final_path)
}

async fn quarantine_corrupt_file(
    part_path: &std::path::Path,
    save_dir: &std::path::Path,
    final_name: &str,
) {
    let q_dir = save_dir.join(".pakdm_quarantine");
    if tokio::fs::create_dir_all(&q_dir).await.is_ok() {
        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let dest = q_dir.join(format!("{final_name}.{ts}.corrupt"));
        if tokio::fs::rename(part_path, &dest).await.is_ok() {
            return;
        }
    }
    let fallback = part_path.with_extension("corrupt");
    let _ = tokio::fs::rename(part_path, &fallback).await;
}

async fn run_worker(ctx: Arc<WorkerCtx>) -> Result<(), PakError> {
    loop {
        if ctx.cancel.load(Ordering::Relaxed) {
            return Ok(());
        }

        let seg_idx = {
            let mut p = ctx.planner.lock().await;
            if p.all_done() {
                drop(p);
                ctx.done_notify.notify_waiters();
                return Ok(());
            }
            p.claim_or_split(ctx.now_ms(), DEFAULT_MIN_SPLIT_BYTES)
        };

        let Some(idx) = seg_idx else {
            let all_done = ctx.planner.lock().await.all_done();
            if all_done {
                ctx.done_notify.notify_waiters();
            }
            return Ok(());
        };

        let (start_pos, end_pos) = {
            let p = ctx.planner.lock().await;
            (p.segments[idx].pos, p.segments[idx].end)
        };

        if start_pos >= end_pos {
            let mut p = ctx.planner.lock().await;
            p.segments[idx].busy = false;
            if p.all_done() {
                drop(p);
                ctx.done_notify.notify_waiters();
            }
            continue;
        }

        let res = fetch_segment(&ctx, idx, start_pos, end_pos).await;
        let all_done = {
            let mut p = ctx.planner.lock().await;
            p.segments[idx].busy = false;
            p.all_done()
        };
        if all_done {
            ctx.done_notify.notify_waiters();
        }
        res?;
    }
}

async fn fetch_segment(
    ctx: &Arc<WorkerCtx>,
    idx: usize,
    start_pos: u64,
    _end_pos: u64,
) -> Result<(), PakError> {
    let mut cursor = start_pos;
    let mut attempt = 0u8;
    let mut no_progress_attempts = 0u8;
    let mut non_resumable_restarts = 0u8;

    loop {
        if ctx.cancel.load(Ordering::Relaxed) {
            return Err(PakError::Cancelled);
        }

        let current_end = {
            let p = ctx.planner.lock().await;
            p.segments[idx].end
        };
        if current_end != u64::MAX && cursor >= current_end {
            return Ok(());
        }

        let before = cursor;
        match fetch_segment_once(ctx, idx, cursor, current_end).await {
            Ok(()) => {
                // Verify segment actually completed (either reached `end` or
                // unknown-size closed cleanly and recorded `end = pos`).
                let (latest_pos, latest_end) = {
                    let p = ctx.planner.lock().await;
                    (p.segments[idx].pos, p.segments[idx].end)
                };
                if latest_end != u64::MAX && latest_pos >= latest_end {
                    return Ok(());
                }
                // Short range / premature clean close: loop again if progress was made.
                if latest_pos > before {
                    cursor = latest_pos;
                    no_progress_attempts = 0;
                    continue;
                }
                no_progress_attempts += 1;
                if no_progress_attempts >= 3 {
                    return Err(PakError::Io(std::io::Error::new(
                        std::io::ErrorKind::UnexpectedEof,
                        "Server closed range early without making progress.",
                    )));
                }
            }
            Err(PakError::Cancelled) => return Err(PakError::Cancelled),
            Err(PakError::FileChanged) => return Err(PakError::FileChanged),
            Err(e) => {
                cursor = {
                    let p = ctx.planner.lock().await;
                    p.segments[idx].pos
                };
                let latest_end = {
                    let p = ctx.planner.lock().await;
                    p.segments[idx].end
                };
                if latest_end != u64::MAX && cursor >= latest_end {
                    return Ok(());
                }
                if cursor > before {
                    no_progress_attempts = 0;
                } else {
                    no_progress_attempts += 1;
                }

                // Non-resumable transfer retry: cleanly truncate partial file & restart from 0.
                if !ctx.resumable {
                    if !e.is_retryable() || non_resumable_restarts >= 2 {
                        return Err(e);
                    }
                    non_resumable_restarts += 1;
                    if let Some(file) = &ctx.cfg.target_file {
                        file.set_len(0)?;
                    } else {
                        let f = tokio::fs::OpenOptions::new()
                            .create(true)
                            .write(true)
                            .truncate(true)
                            .open(&ctx.part_path)
                            .await?;
                        f.sync_data().await?;
                    }
                    {
                        let mut p = ctx.planner.lock().await;
                        p.segments[idx].pos = 0;
                    }
                    cursor = 0;
                    tokio::select! {
                        _ = tokio::time::sleep(e.retry_delay(non_resumable_restarts)) => {}
                        _ = ctx.done_notify.notified() => {
                            if ctx.cancel.load(Ordering::Relaxed) {
                                return Err(PakError::Cancelled);
                            }
                        }
                    }
                    continue;
                }

                attempt += 1;
                if attempt >= 4 || no_progress_attempts >= 3 || !e.is_retryable() {
                    return Err(e);
                }
                tokio::select! {
                    _ = tokio::time::sleep(e.retry_delay(attempt)) => {}
                    _ = ctx.done_notify.notified() => {
                        if ctx.cancel.load(Ordering::Relaxed) {
                            return Err(PakError::Cancelled);
                        }
                    }
                }
            }
        }
    }
}

fn write_at_external(file: &std::fs::File, data: &[u8], offset: u64) -> Result<(), std::io::Error> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::FileExt;
        file.write_all_at(data, offset)
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::FileExt;
        let mut written = 0;
        while written < data.len() {
            let n = file.seek_write(&data[written..], offset + written as u64)?;
            if n == 0 {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::WriteZero,
                    "failed to write to target file",
                ));
            }
            written += n;
        }
        Ok(())
    }
}

async fn fetch_segment_once(
    ctx: &Arc<WorkerCtx>,
    idx: usize,
    start_pos: u64,
    end_pos: u64,
) -> Result<(), PakError> {
    // Reuse a live held single-use response stream when its exact byte range
    // matches this segment gap — zero redundant HTTP requests (REF-03)!
    let held_resp = if let Some(ref held_lock) = ctx.cfg.held_stream {
        let mut guard = held_lock.lock().await;
        if guard
            .as_ref()
            .is_some_and(|h| h.range_start == start_pos && h.range_end == end_pos)
        {
            guard.take().map(|h| h.response)
        } else {
            None
        }
    } else {
        None
    };

    let resp = if let Some(r) = held_resp {
        r
    } else {
        let mut headers = common_headers(&ctx.cfg);
        if ctx.resumable && end_pos != u64::MAX {
            let range_val = format!("bytes={start_pos}-{}", end_pos - 1);
            if let Ok(hv) = HeaderValue::from_str(&range_val) {
                headers.insert(RANGE, hv);
            }
            if !ctx.validator.is_empty() {
                if let Ok(hv) = HeaderValue::from_str(&ctx.validator) {
                    headers.insert(IF_RANGE, hv);
                }
            }
        }

        let (r, _) = tokio::select! {
            _ = cancelled(&ctx.cancel, Some(&ctx.done_notify)) => return Err(PakError::Cancelled),
            resp = send_download_get(&ctx.client, &ctx.cfg.url, ctx.url.clone(), headers) => resp?,
        };
        r
    };
    let status = resp.status();
    if status.as_u16() == 429 || (status.as_u16() == 503 && resp.headers().contains_key(RETRY_AFTER)) {
        let retry_after_secs = resp
            .headers()
            .get(RETRY_AFTER)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.trim().parse::<u64>().ok())
            .unwrap_or(5)
            .clamp(1, 120);
        return Err(PakError::RateLimited { retry_after_secs });
    }
    if status.as_u16() == 416 {
        let srv_tot = resp
            .headers()
            .get(CONTENT_RANGE)
            .and_then(|v| v.to_str().ok())
            .and_then(parse_total_from_content_range);
        let msg = match srv_tot {
            Some(t) => format!("Range Not Satisfiable total={t}"),
            None => "Range Not Satisfiable".to_string(),
        };
        return Err(PakError::Http { status: 416, message: msg });
    }
    if status.as_u16() == 403 {
        let snippet = read_capped_text_snippet(resp, 2048).await;
        return Err(PakError::Http {
            status: 403,
            message: if snippet.is_empty() {
                "Forbidden".to_string()
            } else {
                snippet
            },
        });
    }
    if ctx.resumable && start_pos > 0 && status.as_u16() == 200 {
        return Err(PakError::FileChanged);
    }
    if ctx.resumable && end_pos != u64::MAX && status.as_u16() == 206 {
        if let Some(cr) = resp.headers().get(CONTENT_RANGE).and_then(|v| v.to_str().ok()) {
            if let Some((cr_start, cr_end, cr_tot)) = parse_content_range_bounds(cr) {
                if cr_start != start_pos || cr_end < cr_start {
                    return Err(PakError::FileChanged);
                }
                if let (Some(exp_tot), Some(got_tot)) = (ctx.expected_total_size, cr_tot) {
                    if exp_tot != got_tot {
                        return Err(PakError::FileChanged);
                    }
                }
            }
        }
        let resp_enc = resp
            .headers()
            .get(reqwest::header::CONTENT_ENCODING)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        let resp_enc_norm = if resp_enc == "identity" { "" } else { resp_enc.as_str() };
        let exp_enc_norm = if ctx.expected_encoding == "identity" {
            ""
        } else {
            ctx.expected_encoding.as_str()
        };
        if resp_enc_norm != exp_enc_norm {
            return Err(PakError::FileChanged);
        }
    }
    if !status.is_success() {
        return Err(PakError::Http {
            status: status.as_u16(),
            message: status.canonical_reason().unwrap_or("HTTP Error").to_string(),
        });
    }

    let expected_len = resp.content_length();
    let mut part_file = if ctx.cfg.target_file.is_none() {
        let mut f = tokio::fs::OpenOptions::new()
            .write(true)
            .open(&ctx.part_path)
            .await?;
        f.seek(std::io::SeekFrom::Start(start_pos)).await?;
        Some(f)
    } else {
        None
    };

    let mut stream = resp.bytes_stream();
    let mut cursor = start_pos;
    let mut reached_clean_eof = true;

    while let Some(chunk_res) = tokio::select! {
        _ = cancelled(&ctx.cancel, Some(&ctx.done_notify)) => return Err(PakError::Cancelled),
        next = stream.next() => next,
    } {
        if ctx.cancel.load(Ordering::Relaxed) {
            if let Some(ref mut f) = part_file {
                let _ = f.flush().await;
            }
            return Err(PakError::Cancelled);
        }

        let chunk = match chunk_res {
            Ok(c) => c,
            Err(e) => {
                let latest_end = {
                    let p = ctx.planner.lock().await;
                    p.segments[idx].end
                };
                if latest_end != u64::MAX && cursor >= latest_end {
                    reached_clean_eof = false;
                    break;
                }
                if let Some(len) = expected_len {
                    if latest_end != u64::MAX && cursor.saturating_sub(start_pos) >= len {
                        reached_clean_eof = false;
                        break;
                    }
                }
                // Never treat a transport/body/decode error on an unknown-size stream as EOF!
                if let Some(ref mut f) = part_file {
                    f.flush().await?;
                }
                return Err(e.into());
            }
        };

        // Re-read segment end AFTER awaiting network chunk so dynamic splits
        // by sibling workers are respected immediately without overshooting.
        let pre_end = {
            let p = ctx.planner.lock().await;
            p.segments[idx].end
        };
        if pre_end != u64::MAX && cursor >= pre_end {
            reached_clean_eof = false;
            break;
        }
        let pre_allowed = if pre_end == u64::MAX {
            chunk.len()
        } else {
            chunk.len().min(pre_end.saturating_sub(cursor) as usize)
        };

        if pre_allowed > 0 {
            if let Some(ref global) = ctx.cfg.global_limiter {
                if !global
                    .throttle_cancellable(pre_allowed as u64, &ctx.cancel, &ctx.done_notify)
                    .await
                {
                    if let Some(ref mut f) = part_file {
                        let _ = f.flush().await;
                    }
                    return Err(PakError::Cancelled);
                }
            }
            if !ctx
                .limiter
                .throttle_cancellable(pre_allowed as u64, &ctx.cancel, &ctx.done_notify)
                .await
            {
                if let Some(ref mut f) = part_file {
                    let _ = f.flush().await;
                }
                return Err(PakError::Cancelled);
            }

            // A split during write_all could give these same bytes to a second
            // worker. Commit one bounded write and its cursor as a single unit.
            let mut p = ctx.planner.lock().await;
            let post_end = p.segments[idx].end;
            let allowed = if post_end == u64::MAX {
                pre_allowed
            } else {
                pre_allowed.min(post_end.saturating_sub(cursor) as usize)
            };
            if allowed > 0 {
                if let Some(ref ext_file) = ctx.cfg.target_file {
                    write_at_external(ext_file, &chunk[..allowed], cursor)?;
                } else if let Some(ref mut f) = part_file {
                    f.write_all(&chunk[..allowed]).await?;
                }
                cursor += allowed as u64;
                p.segments[idx].pos = cursor;
                p.segments[idx].last_progress_ms = ctx.now_ms();
            }
            if post_end != u64::MAX && cursor >= post_end {
                reached_clean_eof = false;
                break;
            }
        }
    }

    if let Some(ref mut f) = part_file {
        f.flush().await?;
    }

    // Record exact final length for unknown-size streams ONLY on verified clean EOF.
    if reached_clean_eof {
        let mut p = ctx.planner.lock().await;
        if p.segments[idx].end == u64::MAX {
            p.segments[idx].end = cursor;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use sha2::{Digest, Sha256};
    use std::sync::atomic::AtomicUsize;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[test]
    fn restored_mirror_omits_credentials() {
        for url in [
            "https://cdn.pixeldrain.eu.cc/sample",
            "https://pixeldrain.eu.cc/sample",
            "https://CDN.PIXELDRAIN.EU.CC./sample",
        ] {
            let cfg = DownloadConfig {
                url: url.into(),
                referer: Some("https://example.org/?session=fixture".into()),
                cookies: Some("session=fixture".into()),
                ..Default::default()
            };
            let headers = common_headers(&cfg);
            assert!(
                !headers.contains_key(REFERER) && !headers.contains_key(COOKIE),
                "Expected mirror {url} to omit Referer and Cookie"
            );
        }
    }

    #[tokio::test]
    async fn external_file_verifies_content_and_length() {
        let path = std::env::temp_dir().join(format!("pak-fd-{}",std::process::id()));
        let file = Arc::new(std::fs::OpenOptions::new().create_new(true).read(true).write(true).open(&path).unwrap());
        let cancel = Arc::new(AtomicBool::new(false));
        let bytes = vec![7; 70001];
        write_at_external(&file, &bytes, 0).unwrap();
        verify_output(file.clone(), 70001, Some(format!("{:x}", Sha256::digest(&bytes))), cancel.clone()).await.unwrap();
        assert!(matches!(verify_output(file.clone(), 70001, Some("00".repeat(32)), cancel.clone()).await, Err(PakError::ChecksumMismatch { .. })));
        assert!(verify_output(file.clone(), 1, None, cancel).await.is_err());
        drop(file);
        std::fs::remove_file(path).unwrap();
    }

    #[tokio::test]
    async fn stalled_probe_cancel() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/file",listener.local_addr().unwrap());
        let flag = Arc::new(AtomicBool::new(false));
        let task = tokio::spawn(download_file(DownloadConfig {url,..Default::default()},flag.clone(),None));
        let _sock = tokio::time::timeout(Duration::from_secs(4),listener.accept()).await.unwrap().unwrap();
        flag.store(true,Ordering::Release);
        assert!(matches!(tokio::time::timeout(Duration::from_millis(300),task).await.unwrap().unwrap(),Err(PakError::Cancelled)));
    }

    /// Spawns a local 127.0.0.1 HTTP/1.1 test server with configurable ETag and Range support.
    async fn spawn_mock_server(
        payload: Arc<Vec<u8>>,
        etag: Arc<std::sync::Mutex<String>>,
        range_hits: Arc<AtomicUsize>,
    ) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                let data = Arc::clone(&payload);
                let etag_ref = Arc::clone(&etag);
                let hits = Arc::clone(&range_hits);
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 4096];
                    let n = match sock.read(&mut buf).await {
                        Ok(n) if n > 0 => n,
                        _ => return,
                    };
                    let req = String::from_utf8_lossy(&buf[..n]);
                    let mut range_hdr: Option<String> = None;
                    let mut if_range: Option<String> = None;
                    for line in req.lines() {
                        let lower = line.to_ascii_lowercase();
                        if lower.starts_with("range:") {
                            range_hdr = Some(line[6..].trim().to_string());
                        } else if lower.starts_with("if-range:") {
                            if_range = Some(line[9..].trim().to_string());
                        }
                    }
                    let cur_etag = etag_ref.lock().unwrap().clone();
                    let total = data.len();
                    let valid_range = if let Some(ref ir) = if_range {
                        ir == &cur_etag
                    } else {
                        true
                    };
                    if valid_range {
                        if let Some(r) = range_hdr.and_then(|s| s.strip_prefix("bytes=").map(str::to_string)) {
                            let parts: Vec<&str> = r.split('-').collect();
                            let start: usize = parts.first().and_then(|s| s.parse().ok()).unwrap_or(0);
                            let end: usize = parts
                                .get(1)
                                .and_then(|s| s.parse().ok())
                                .unwrap_or(total - 1)
                                .min(total - 1);
                            if start > 0 {
                                hits.fetch_add(1, Ordering::Relaxed);
                            }
                            let slice = &data[start..=end];
                            let hdr = format!(
                                "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {}-{}/{}\r\nAccept-Ranges: bytes\r\nETag: {}\r\nConnection: close\r\n\r\n",
                                slice.len(),
                                start,
                                end,
                                total,
                                cur_etag
                            );
                            let _ = sock.write_all(hdr.as_bytes()).await;
                            let _ = sock.write_all(slice).await;
                            let _ = sock.shutdown().await;
                            return;
                        }
                    }
                    let hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\nETag: {}\r\nConnection: close\r\n\r\n",
                        total, cur_etag
                    );
                    let _ = sock.write_all(hdr.as_bytes()).await;
                    let _ = sock.write_all(&data).await;
                    let _ = sock.shutdown().await;
                });
            }
        });
        format!("http://127.0.0.1:{}/test.bin", addr.port())
    }

    #[tokio::test]
    async fn resume_from_saved_segments_and_reconcile_missing_part() {
        // 2 MiB deterministic payload
        let payload: Vec<u8> = (0..(2 * 1024 * 1024)).map(|i| (i % 251) as u8).collect();
        let expected_sha = format!("{:x}", Sha256::digest(&payload));
        let etag = Arc::new(std::sync::Mutex::new("\"etag-v1\"".to_string()));
        let range_hits = Arc::new(AtomicUsize::new(0));
        let url = spawn_mock_server(Arc::new(payload.clone()), Arc::clone(&etag), Arc::clone(&range_hits)).await;

        let dir = std::env::temp_dir().join(format!("pak_resume_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        // Pre-populate first 1 MiB into .pak.part as if paused at 50%
        let part_path = dir.join("test.bin.pak.part");
        let mut f = std::fs::File::create(&part_path).unwrap();
        use std::io::Write;
        f.write_all(&payload[..(1024 * 1024)]).unwrap();
        f.set_len(payload.len() as u64).unwrap();
        drop(f);

        let saved_segs = vec![Segment {
            id: 0,
            start: 0,
            pos: 1024 * 1024,
            end: payload.len() as u64,
            busy: false,
            last_progress_ms: 0,
        }];
        let expected_id = DownloadIdentity {
            canonical_url: url.clone(),
            final_url: url.clone(),
            total_size: Some(payload.len() as u64),
            etag: Some("\"etag-v1\"".to_string()),
            is_weak_etag: false,
            last_modified: None,
            accept_ranges: true,
            ..Default::default()
        };

        // 1. Resume from 1 MiB checkpoint with matching ETag -> must succeed & match SHA-256
        let cfg = DownloadConfig {
            url: url.clone(),
            save_dir: dir.clone(),
            filename: Some("test.bin".to_string()),
            max_connections: 2,
            expected_sha256: Some(expected_sha.clone()),
            expected_identity: Some(expected_id.clone()),
            saved_segments: Some(saved_segs.clone()),
            ..Default::default()
        };
        let out = download_file(cfg, Arc::new(AtomicBool::new(false)), None).await.unwrap();
        assert_eq!(std::fs::read(&out).unwrap(), payload);
        assert!(range_hits.load(Ordering::Relaxed) >= 1, "Resume must request bytes > 0");

        // 2. ETag changed on server -> must fail with FileChanged (refuse unsafe merge)
        *etag.lock().unwrap() = "\"etag-v2\"".to_string();
        let cfg_changed = DownloadConfig {
            url: url.clone(),
            save_dir: dir.clone(),
            filename: Some("test2.bin".to_string()),
            max_connections: 2,
            expected_identity: Some(expected_id),
            saved_segments: Some(saved_segs.clone()),
            ..Default::default()
        };
        let err = download_file(cfg_changed, Arc::new(AtomicBool::new(false)), None)
            .await
            .unwrap_err();
        assert!(matches!(err, PakError::FileChanged));

        // 3. Missing .pak.part with committed saved_segments -> MUST return typed
        //    LocalPartialMissing rather than silently resetting from byte 0 (P1-C).
        let cfg_missing = DownloadConfig {
            url: url.clone(),
            save_dir: dir.clone(),
            filename: Some("test3.bin".to_string()),
            max_connections: 2,
            expected_sha256: Some(expected_sha.clone()),
            saved_segments: Some(saved_segs.clone()),
            ..Default::default()
        };
        let err_missing = download_file(cfg_missing, Arc::new(AtomicBool::new(false)), None)
            .await
            .unwrap_err();
        assert!(matches!(err_missing, PakError::LocalPartialMissing(_)));

        // 4. Externally truncated .pak.part -> MUST return LocalPartialChanged AND
        //    preserve the existing file bytes without silent truncation!
        let trunc_part = dir.join("test4.bin.pak.part");
        let sentinel_bytes = b"PRESERVE-EXISTING-PARTIAL-BYTES-DO-NOT-TRUNCATE";
        std::fs::write(&trunc_part, sentinel_bytes).unwrap();
        let cfg_trunc = DownloadConfig {
            url: url.clone(),
            save_dir: dir.clone(),
            filename: Some("test4.bin".to_string()),
            max_connections: 2,
            saved_segments: Some(saved_segs.clone()),
            ..Default::default()
        };
        let err_trunc = download_file(cfg_trunc, Arc::new(AtomicBool::new(false)), None)
            .await
            .unwrap_err();
        assert!(matches!(err_trunc, PakError::LocalPartialChanged(_)));
        assert_eq!(
            std::fs::read(&trunc_part).unwrap(),
            sentinel_bytes,
            "Existing partial bytes MUST NOT be silently truncated"
        );

        // 5. Explicit fresh start (saved_segments: None) succeeds cleanly & matches SHA-256
        let cfg_fresh = DownloadConfig {
            url: url.clone(),
            save_dir: dir.clone(),
            filename: Some("test3.bin".to_string()),
            max_connections: 2,
            expected_sha256: Some(expected_sha),
            saved_segments: None,
            ..Default::default()
        };
        let out3 = download_file(cfg_fresh, Arc::new(AtomicBool::new(false)), None).await.unwrap();
        assert_eq!(std::fs::read(&out3).unwrap(), payload);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn p1c_no_silent_truncation_on_lost_range_or_invalid_segments() {
        let payload: Vec<u8> = (0..(128 * 1024)).map(|i| (i % 199) as u8).collect();
        let data = Arc::new(payload.clone());

        // Server that responds 200 OK (NO Accept-Ranges / NO 206)
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                let d = Arc::clone(&data);
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 4096];
                    if sock.read(&mut buf).await.unwrap_or(0) == 0 {
                        return;
                    }
                    let hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        d.len()
                    );
                    let _ = sock.write_all(hdr.as_bytes()).await;
                    let _ = sock.write_all(&d[..d.len().min(64)]).await;
                });
            }
        });
        let url = format!("http://127.0.0.1:{}/norange.bin", addr.port());
        let dir = std::env::temp_dir().join(format!("pak_p1c_notrunc_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let part = dir.join("norange.bin.pak.part");
        let sentinel = vec![0xABu8; 64 * 1024];
        std::fs::write(&part, &sentinel).unwrap();

        let err = download_file(
            DownloadConfig {
                url: url.clone(),
                save_dir: dir.clone(),
                filename: Some("norange.bin".to_string()),
                saved_segments: Some(vec![Segment {
                    id: 0,
                    start: 0,
                    pos: 32 * 1024,
                    end: payload.len() as u64,
                    busy: false,
                    last_progress_ms: 0,
                }]),
                ..Default::default()
            },
            Arc::new(AtomicBool::new(false)),
            None,
        )
        .await
        .unwrap_err();
        assert!(matches!(err, PakError::RangeNotSupported));
        assert_eq!(
            std::fs::read(&part).unwrap(),
            sentinel,
            "RangeNotSupported must NEVER truncate existing partial file"
        );

        // Overlapping segments must return LocalPartialChanged without truncating
        let overlap_err = validate_saved_segments(
            &[
                Segment { id: 0, start: 0, pos: 100, end: 200, busy: false, last_progress_ms: 0 },
                Segment { id: 1, start: 150, pos: 180, end: 300, busy: false, last_progress_ms: 0 },
            ],
            Some(400),
        )
        .unwrap_err();
        assert!(matches!(overlap_err, PakError::LocalPartialChanged(_)));

        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Spawns a local chunked unknown-size HTTP/1.1 server (clean EOF or mid-stream abort).
    async fn spawn_unknown_size_server(
        payload: Arc<Vec<u8>>,
        drop_midstream: bool,
        get_hits: Arc<AtomicUsize>,
    ) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                let data = Arc::clone(&payload);
                let hits = Arc::clone(&get_hits);
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 4096];
                    let n = match sock.read(&mut buf).await {
                        Ok(n) if n > 0 => n,
                        _ => return,
                    };
                    let req = String::from_utf8_lossy(&buf[..n]);
                    let is_probe = req.to_ascii_lowercase().contains("range: bytes=0-0");
                    if !is_probe {
                        hits.fetch_add(1, Ordering::Relaxed);
                    }
                    let hdr = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
                    let _ = sock.write_all(hdr.as_bytes()).await;
                    if is_probe {
                        // Probe ignores body and returns unknown size; send first chunk then close cleanly.
                        let chunk = &data[..data.len().min(64)];
                        let _ = sock
                            .write_all(format!("{:x}\r\n", chunk.len()).as_bytes())
                            .await;
                        let _ = sock.write_all(chunk).await;
                        let _ = sock.write_all(b"\r\n0\r\n\r\n").await;
                        let _ = sock.shutdown().await;
                        return;
                    }
                    if drop_midstream {
                        let half = &data[..(data.len() / 2)];
                        let _ = sock
                            .write_all(format!("{:x}\r\n", half.len()).as_bytes())
                            .await;
                        let _ = sock.write_all(half).await;
                        let _ = sock.write_all(b"\r\n").await;
                        // Abrupt close WITHOUT terminating 0\r\n\r\n chunk!
                        let _ = sock.shutdown().await;
                        return;
                    }
                    for part in data.chunks(16 * 1024) {
                        let _ = sock
                            .write_all(format!("{:x}\r\n", part.len()).as_bytes())
                            .await;
                        let _ = sock.write_all(part).await;
                        let _ = sock.write_all(b"\r\n").await;
                    }
                    let _ = sock.write_all(b"0\r\n\r\n").await;
                    let _ = sock.shutdown().await;
                });
            }
        });
        format!("http://127.0.0.1:{}/stream.bin", addr.port())
    }

    #[tokio::test]
    async fn unknown_size_clean_eof_vs_midstream_drop() {
        let payload: Vec<u8> = (0..(128 * 1024)).map(|i| (i % 241) as u8).collect();
        let expected_sha = format!("{:x}", Sha256::digest(&payload));

        let dir = std::env::temp_dir().join(format!("pak_unk_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        // 1. Clean EOF succeeds with exact bytes and NO repeated GET requests after EOF.
        let clean_hits = Arc::new(AtomicUsize::new(0));
        let clean_url =
            spawn_unknown_size_server(Arc::new(payload.clone()), false, Arc::clone(&clean_hits))
                .await;
        let out = download_file(
            DownloadConfig {
                url: clean_url,
                save_dir: dir.clone(),
                filename: Some("clean.bin".to_string()),
                expected_sha256: Some(expected_sha),
                ..Default::default()
            },
            Arc::new(AtomicBool::new(false)),
            None,
        )
        .await
        .unwrap();
        assert_eq!(std::fs::read(&out).unwrap(), payload);
        assert_eq!(
            clean_hits.load(Ordering::Relaxed),
            1,
            "Must not issue repeated GETs after clean EOF"
        );

        // 2. Mid-stream TCP drop MUST fail and MUST NOT publish final file!
        let drop_hits = Arc::new(AtomicUsize::new(0));
        let drop_url =
            spawn_unknown_size_server(Arc::new(payload), true, Arc::clone(&drop_hits)).await;
        let res = download_file(
            DownloadConfig {
                url: drop_url,
                save_dir: dir.clone(),
                filename: Some("dropped.bin".to_string()),
                ..Default::default()
            },
            Arc::new(AtomicBool::new(false)),
            None,
        )
        .await;
        assert!(res.is_err(), "Mid-stream unknown-size drop must fail");
        assert!(
            !dir.join("dropped.bin").exists(),
            "Incomplete transfer must never publish final file"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn fast_3mb_with_32_conns_wakes_delayed_workers_immediately() {
        let payload: Vec<u8> = (0..(3 * 1024 * 1024)).map(|i| (i % 239) as u8).collect();
        let etag = Arc::new(std::sync::Mutex::new("\"etag-fast\"".to_string()));
        let hits = Arc::new(AtomicUsize::new(0));
        let url = spawn_mock_server(Arc::new(payload.clone()), etag, hits).await;

        let dir = std::env::temp_dir().join(format!("pak_wake_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let started = Instant::now();
        let out = download_file(
            DownloadConfig {
                url,
                save_dir: dir.clone(),
                filename: Some("fast3mb.bin".to_string()),
                max_connections: 32,
                ..Default::default()
            },
            Arc::new(AtomicBool::new(false)),
            None,
        )
        .await
        .unwrap();
        let elapsed = started.elapsed();
        assert_eq!(std::fs::read(&out).unwrap(), payload);
        // Previously workers 4..31 slept up to 2.76s even after completion!
        assert!(
            elapsed < Duration::from_millis(1500),
            "Delayed workers stalled completion: took {elapsed:?}"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn shared_global_limiter_caps_concurrent_transfers_and_cancels_promptly() {
        let payload: Vec<u8> = (0..(256 * 1024)).map(|i| (i % 233) as u8).collect();
        let etag = Arc::new(std::sync::Mutex::new("\"etag-cap\"".to_string()));
        let hits = Arc::new(AtomicUsize::new(0));
        let url = spawn_mock_server(Arc::new(payload.clone()), etag, hits).await;

        let dir = std::env::temp_dir().join(format!("pak_cap_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        // 2 concurrent 256 KiB transfers sharing ONE 256 KiB/s global limiter => >= 1.5s total!
        let global = Arc::new(SpeedLimiter::new(256 * 1024));
        let t0 = Instant::now();
        let (r1, r2) = tokio::join!(
            download_file(
                DownloadConfig {
                    url: url.clone(),
                    save_dir: dir.clone(),
                    filename: Some("c1.bin".to_string()),
                    max_connections: 1,
                    global_limiter: Some(global.clone()),
                    ..Default::default()
                },
                Arc::new(AtomicBool::new(false)),
                None,
            ),
            download_file(
                DownloadConfig {
                    url: url.clone(),
                    save_dir: dir.clone(),
                    filename: Some("c2.bin".to_string()),
                    max_connections: 1,
                    global_limiter: Some(global.clone()),
                    ..Default::default()
                },
                Arc::new(AtomicBool::new(false)),
                None,
            )
        );
        let elapsed = t0.elapsed();
        assert!(r1.is_ok() && r2.is_ok());
        assert!(
            elapsed >= Duration::from_millis(1200),
            "Aggregate shared cap did not throttle concurrent jobs: {elapsed:?}"
        );

        // Now test prompt cancellation while severely throttled (8 KiB/s)!
        let slow_global = Arc::new(SpeedLimiter::new(8 * 1024));
        let cancel = Arc::new(AtomicBool::new(false));
        let notify = Arc::new(Notify::new());
        let cancel_bg = cancel.clone();
        let notify_bg = notify.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(150)).await;
            cancel_bg.store(true, Ordering::Relaxed);
            notify_bg.notify_waiters();
        });

        let cancel_t0 = Instant::now();
        let cancelled = download_file(
            DownloadConfig {
                url,
                save_dir: dir.clone(),
                filename: Some("cancelled.bin".to_string()),
                max_connections: 1,
                global_limiter: Some(slow_global),
                cancel_notify: Some(notify),
                ..Default::default()
            },
            cancel,
            None,
        )
        .await;
        let cancel_elapsed = cancel_t0.elapsed();
        assert!(matches!(cancelled, Err(PakError::Cancelled)));
        // 150ms delay before cancel + <= 300ms shutdown budget = 450ms total ceiling.
        assert!(
            cancel_elapsed < Duration::from_millis(450),
            "Cancel while throttled exceeded 300ms budget: {cancel_elapsed:?}"
        );
        assert!(!dir.join("cancelled.bin").exists());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn stalled_body_stream_cancel_under_300ms() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let body_started = Arc::new(Notify::new());
        let body_started_srv = body_started.clone();

        tokio::spawn(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                let notify_srv = body_started_srv.clone();
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 4096];
                    let n = match sock.read(&mut buf).await {
                        Ok(n) if n > 0 => n,
                        _ => return,
                    };
                    let req = String::from_utf8_lossy(&buf[..n]);
                    if req.to_ascii_lowercase().contains("range: bytes=0-0") {
                        let hdr = "HTTP/1.1 206 Partial Content\r\nContent-Length: 1\r\nContent-Range: bytes 0-0/1048576\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\nX";
                        let _ = sock.write_all(hdr.as_bytes()).await;
                        let _ = sock.shutdown().await;
                        return;
                    }
                    // Send headers + first 1 KiB chunk, then stall forever!
                    let hdr = "HTTP/1.1 206 Partial Content\r\nContent-Length: 1048576\r\nContent-Range: bytes 0-1048575/1048576\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n";
                    let _ = sock.write_all(hdr.as_bytes()).await;
                    let _ = sock.write_all(&[0xABu8; 1024]).await;
                    notify_srv.notify_waiters();
                    tokio::time::sleep(Duration::from_secs(60)).await;
                });
            }
        });

        let dir = std::env::temp_dir().join(format!("pak_body_stall_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let cancel = Arc::new(AtomicBool::new(false));
        let cancel_notify = Arc::new(Notify::new());
        let task = tokio::spawn(download_file(
            DownloadConfig {
                url: format!("http://127.0.0.1:{}/stall.bin", addr.port()),
                save_dir: dir.clone(),
                filename: Some("stall.bin".to_string()),
                max_connections: 1,
                cancel_notify: Some(cancel_notify.clone()),
                task_id: Some(777),
                ..Default::default()
            },
            cancel.clone(),
            None,
        ));

        tokio::time::timeout(Duration::from_secs(4), body_started.notified())
            .await
            .unwrap();
        let t0 = Instant::now();
        cancel.store(true, Ordering::Release);
        cancel_notify.notify_waiters();

        let res = tokio::time::timeout(Duration::from_millis(300), task)
            .await
            .expect("stalled body cancel exceeded 300ms")
            .unwrap();
        assert!(matches!(res, Err(PakError::Cancelled)));
        assert!(t0.elapsed() <= Duration::from_millis(300));
        assert!(!dir.join("stall.bin").exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn download_file_external_fd_end_to_end_and_zero_byte() {
        let payload: Vec<u8> = (0..(256 * 1024)).map(|i| (i % 199) as u8).collect();
        let expected_sha = format!("{:x}", Sha256::digest(&payload));
        let etag = Arc::new(std::sync::Mutex::new("\"etag-fd\"".to_string()));
        let hits = Arc::new(AtomicUsize::new(0));
        let url = spawn_mock_server(Arc::new(payload.clone()), etag, hits).await;

        let dir = std::env::temp_dir().join(format!("pak_fd_e2e_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        // 1. Multi-segment write into external FD with matching SHA-256 succeeds
        let ok_path = dir.join("fd_ok.bin");
        let ok_file = Arc::new(
            std::fs::OpenOptions::new()
                .create_new(true)
                .read(true)
                .write(true)
                .open(&ok_path)
                .unwrap(),
        );
        download_file(
            DownloadConfig {
                url: url.clone(),
                save_dir: dir.clone(),
                filename: Some("fd_ok.bin".to_string()),
                max_connections: 4,
                expected_sha256: Some(expected_sha),
                target_file: Some(ok_file),
                ..Default::default()
            },
            Arc::new(AtomicBool::new(false)),
            None,
        )
        .await
        .unwrap();
        assert_eq!(std::fs::read(&ok_path).unwrap(), payload);

        // 2. Wrong expected_sha256 on external FD MUST return ChecksumMismatch
        let bad_path = dir.join("fd_bad.bin");
        let bad_file = Arc::new(
            std::fs::OpenOptions::new()
                .create_new(true)
                .read(true)
                .write(true)
                .open(&bad_path)
                .unwrap(),
        );
        let err = download_file(
            DownloadConfig {
                url,
                save_dir: dir.clone(),
                filename: Some("fd_bad.bin".to_string()),
                max_connections: 2,
                expected_sha256: Some("00".repeat(32)),
                target_file: Some(bad_file),
                ..Default::default()
            },
            Arc::new(AtomicBool::new(false)),
            None,
        )
        .await
        .unwrap_err();
        assert!(matches!(err, PakError::ChecksumMismatch { .. }));

        // 3. 0-byte download via external FD enforces SHA-256 (empty hash passes, wrong fails)
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let z_addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 2048];
                    let _ = sock.read(&mut buf).await;
                    let hdr = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                    let _ = sock.write_all(hdr.as_bytes()).await;
                    let _ = sock.shutdown().await;
                });
            }
        });
        let zero_url = format!("http://127.0.0.1:{}/empty.bin", z_addr.port());
        let empty_sha = format!("{:x}", Sha256::digest([]));

        let z_ok = dir.join("zero_ok.bin");
        let z_file = Arc::new(
            std::fs::OpenOptions::new()
                .create_new(true)
                .read(true)
                .write(true)
                .open(&z_ok)
                .unwrap(),
        );
        download_file(
            DownloadConfig {
                url: zero_url.clone(),
                save_dir: dir.clone(),
                filename: Some("zero_ok.bin".to_string()),
                expected_sha256: Some(empty_sha),
                target_file: Some(z_file),
                ..Default::default()
            },
            Arc::new(AtomicBool::new(false)),
            None,
        )
        .await
        .unwrap();
        assert_eq!(std::fs::metadata(&z_ok).unwrap().len(), 0);

        let z_bad = dir.join("zero_bad.bin");
        let z_bad_file = Arc::new(
            std::fs::OpenOptions::new()
                .create_new(true)
                .read(true)
                .write(true)
                .open(&z_bad)
                .unwrap(),
        );
        let z_err = download_file(
            DownloadConfig {
                url: zero_url,
                save_dir: dir.clone(),
                filename: Some("zero_bad.bin".to_string()),
                expected_sha256: Some("ff".repeat(32)),
                target_file: Some(z_bad_file),
                ..Default::default()
            },
            Arc::new(AtomicBool::new(false)),
            None,
        )
        .await
        .unwrap_err();
        assert!(matches!(z_err, PakError::ChecksumMismatch { .. }));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn checksum_mismatch_quarantines_part_and_never_publishes_final() {
        let payload = b"corrupted payload bytes for quarantine check".to_vec();
        let etag = Arc::new(std::sync::Mutex::new("\"q-etag\"".to_string()));
        let hits = Arc::new(AtomicUsize::new(0));
        let url = spawn_mock_server(Arc::new(payload), etag, hits).await;

        let dir = std::env::temp_dir().join(format!("pak_quarantine_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let err = download_file(
            DownloadConfig {
                url,
                save_dir: dir.clone(),
                filename: Some("verified.bin".to_string()),
                expected_sha256: Some("00".repeat(32)),
                ..Default::default()
            },
            Arc::new(AtomicBool::new(false)),
            None,
        )
        .await
        .unwrap_err();
        assert!(matches!(err, PakError::ChecksumMismatch { .. }));
        assert!(!dir.join("verified.bin").exists());
        assert!(!dir.join("verified.bin.pak.part").exists());
        let q_entries: Vec<_> = std::fs::read_dir(dir.join(".pakdm_quarantine"))
            .unwrap()
            .filter_map(|e| e.ok())
            .collect();
        assert_eq!(q_entries.len(), 1);
        assert!(q_entries[0]
            .file_name()
            .to_string_lossy()
            .contains("verified.bin"));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn send_download_get_blocks_credentialed_https_downgrade_and_loops() {
        let client = build_http_client(10).unwrap();
        let mut hdrs = HeaderMap::new();
        hdrs.insert(COOKIE, HeaderValue::from_static("session=dummy"));

        // Credentialed HTTPS source -> HTTP target must fail BEFORE contacting target
        let err = send_download_get(
            &client,
            "https://origin-a.example/download?X-Amz-Signature=dummy",
            Url::parse("http://origin-b.example/file.bin").unwrap(),
            hdrs,
        )
        .await
        .unwrap_err();
        assert!(matches!(err, PakError::InsecureDowngrade));

        // Redirect loop must terminate cleanly with InvalidUrl
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            for _ in 0..4 {
                if let Ok((mut sock, _)) = listener.accept().await {
                    let mut buf = [0u8; 1024];
                    let _ = sock.read(&mut buf).await;
                    let req = String::from_utf8_lossy(&buf);
                    let next = if req.contains("GET /a ") { "/b" } else { "/a" };
                    let resp = format!(
                        "HTTP/1.1 302 Found\r\nLocation: {next}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                }
            }
        });
        let loop_url = format!("http://{addr}/a");
        let loop_err = send_download_get(
            &client,
            &loop_url,
            Url::parse(&loop_url).unwrap(),
            HeaderMap::new(),
        )
        .await
        .unwrap_err();
        assert!(matches!(loop_err, PakError::InvalidUrl(_)));
    }

    #[tokio::test]
    async fn ref01_ref03_single_use_and_multigap_refresh_plus_verify_existing() {
        use crate::identity::ReplacementDecision;

        let total_size = 512 * 1024usize;
        let payload: Vec<u8> = (0..total_size).map(|i| ((i * 31 + 7) % 251) as u8).collect();
        let expected_sha = format!("{:x}", Sha256::digest(&payload));

        // 1. Server serving expired OLD token (403), fresh multi-gap NEW token (206),
        //    and single-use ONE_SHOT token (403 on 2nd request!).
        let data = Arc::new(payload.clone());
        let new_bytes_served = Arc::new(AtomicUsize::new(0));
        let single_use_hits = Arc::new(AtomicUsize::new(0));
        let mutated_payload = {
            let mut m = payload.clone();
            m[12345] ^= 0xFF; // 1-byte mutation at identical size!
            Arc::new(m)
        };

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let d_srv = Arc::clone(&data);
        let m_srv = Arc::clone(&mutated_payload);
        let nb_srv = Arc::clone(&new_bytes_served);
        let su_srv = Arc::clone(&single_use_hits);
        tokio::spawn(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                let d = Arc::clone(&d_srv);
                let m = Arc::clone(&m_srv);
                let nb = Arc::clone(&nb_srv);
                let su = Arc::clone(&su_srv);
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 4096];
                    let n = match sock.read(&mut buf).await {
                        Ok(n) if n > 0 => n,
                        _ => return,
                    };
                    let req = String::from_utf8_lossy(&buf[..n]);
                    let first_line = req.lines().next().unwrap_or("");
                    if first_line.contains("X-Amz-Signature=EXPIRED") {
                        let body = "Request has expired";
                        let hdr = format!(
                            "HTTP/1.1 403 Forbidden\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                            body.len(),
                            body
                        );
                        let _ = sock.write_all(hdr.as_bytes()).await;
                        return;
                    }
                    let is_single_use = first_line.contains("X-Amz-Signature=ONESHOT");
                    if is_single_use {
                        let hit = su.fetch_add(1, Ordering::SeqCst);
                        if hit >= 1 {
                            let body = "One-time token already consumed";
                            let hdr = format!(
                                "HTTP/1.1 403 Forbidden\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                                body.len(),
                                body
                            );
                            let _ = sock.write_all(hdr.as_bytes()).await;
                            return;
                        }
                    }
                    let is_mutated = first_line.contains("/mutated/");
                    let body_src = if is_mutated { &m } else { &d };
                    let total = body_src.len();
                    let mut range_hdr = None;
                    for line in req.lines() {
                        if line.to_ascii_lowercase().starts_with("range:") {
                            range_hdr = Some(line[6..].trim().to_string());
                        }
                    }
                    if let Some(r) =
                        range_hdr.and_then(|s| s.strip_prefix("bytes=").map(str::to_string))
                    {
                        let parts: Vec<&str> = r.split('-').collect();
                        let s: usize = parts[0].parse().unwrap_or(0);
                        let e: usize = parts
                            .get(1)
                            .and_then(|v| v.parse().ok())
                            .unwrap_or(total - 1)
                            .min(total - 1);
                        let slice = &body_src[s..=e];
                        if first_line.contains("X-Amz-Signature=FRESH") {
                            nb.fetch_add(slice.len(), Ordering::Relaxed);
                        }
                        let hdr = format!(
                            "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {}-{}/{}\r\nAccept-Ranges: bytes\r\nETag: \"obj-etag-v1\"\r\nConnection: close\r\n\r\n",
                            slice.len(),
                            s,
                            e,
                            total
                        );
                        let _ = sock.write_all(hdr.as_bytes()).await;
                        let _ = sock.write_all(slice).await;
                    }
                });
            }
        });

        let dir = std::env::temp_dir().join(format!("pak_p2b_ref_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        // Build non-contiguous 4-segment partial (5/8 committed, 3/8 missing across 4 gaps)
        let part_path = dir.join("big.bin.pak.part");
        let mut raw_partial = vec![0u8; total_size];
        let seg_len = total_size / 4; // 128 KiB each
        let committed_per_seg = (seg_len * 5) / 8; // 80 KiB committed, 48 KiB gap each
        let mut segs = Vec::new();
        for i in 0..4usize {
            let start = i * seg_len;
            let pos = start + committed_per_seg;
            let end = (i + 1) * seg_len;
            raw_partial[start..pos].copy_from_slice(&payload[start..pos]);
            segs.push(Segment {
                id: i,
                start: start as u64,
                pos: pos as u64,
                end: end as u64,
                busy: false,
                last_progress_ms: 0,
            });
        }
        std::fs::write(&part_path, &raw_partial).unwrap();
        let saved_bytes = (committed_per_seg * 4) as u64;
        let missing_bytes = total_size - (committed_per_seg * 4);

        let orig_url = format!("http://{addr}/bucket/big.bin?X-Amz-Signature=EXPIRED&X-Amz-Expires=21600");
        let (orig_origin, orig_path, _) = extract_resource_locator(&orig_url);
        let orig_identity = DownloadIdentity {
            canonical_url: orig_url.clone(),
            final_url: orig_url,
            original_origin: orig_origin.clone(),
            final_origin: orig_origin,
            canonical_object_id: format!("http://{addr}{orig_path}"),
            normalized_path: orig_path,
            total_size: Some(total_size as u64),
            etag: Some("\"obj-etag-v1\"".into()),
            is_weak_etag: false,
            accept_ranges: true,
            locked_filename: "big.bin".into(),
            ..Default::default()
        };

        // Test Consented Verify Existing:
        // (a) Same-size 1-byte mutated mirror on different path MUST be REJECTED!
        let mut_cfg = DownloadConfig {
            url: format!("http://{addr}/mutated/big.bin"),
            ..Default::default()
        };
        let (mut_cand, _) = probe_candidate(&mut_cfg, None, None).await.unwrap();
        assert!(matches!(
            orig_identity.validate_replacement(&mut_cand, saved_bytes),
            ReplacementDecision::InsufficientProof {
                can_verify_existing: true,
                ..
            }
        ));
        let (ok_mut, _, _) = verify_existing_partial_against_candidate(
            &mut_cfg,
            &part_path,
            &segs,
            "\"obj-etag-v1\"",
            Arc::new(AtomicBool::new(false)),
        )
        .await
        .unwrap();
        assert!(!ok_mut, "1-byte mutated same-size mirror MUST fail verify_existing!");

        // (b) Identical content mirror on different path PASSES verify_existing!
        let good_mirror_cfg = DownloadConfig {
            url: format!("http://{addr}/mirror2/big.bin"),
            ..Default::default()
        };
        let (ok_good, vbytes, _) = verify_existing_partial_against_candidate(
            &good_mirror_cfg,
            &part_path,
            &segs,
            "\"obj-etag-v1\"",
            Arc::new(AtomicBool::new(false)),
        )
        .await
        .unwrap();
        assert!(ok_good);
        assert_eq!(vbytes, saved_bytes);

        // REF-01: Fresh signed URL on same storage object auto-resumes & fetches ONLY missing gaps!
        let fresh_url = format!("http://{addr}/bucket/big.bin?X-Amz-Signature=FRESH&X-Amz-Expires=21600");
        let fresh_cfg = DownloadConfig {
            url: fresh_url.clone(),
            save_dir: dir.clone(),
            filename: Some("big.bin".into()),
            max_connections: 4,
            expected_sha256: Some(expected_sha.clone()),
            expected_identity: Some(orig_identity.clone()),
            saved_segments: Some(segs.clone()),
            ..Default::default()
        };
        let (fresh_cand, _) = probe_candidate(&fresh_cfg, None, None).await.unwrap();
        assert!(matches!(
            orig_identity.validate_replacement(&fresh_cand, saved_bytes),
            ReplacementDecision::SafeAutoResume { .. }
        ));
        let out_path = download_file(fresh_cfg, Arc::new(AtomicBool::new(false)), None)
            .await
            .unwrap();
        assert_eq!(std::fs::read(&out_path).unwrap(), payload);
        // Served bytes = 1 (candidate probe) + 1 (engine probe) + missing_bytes (NEVER re-downloading saved 5/8!)
        let served = new_bytes_served.load(Ordering::Relaxed);
        assert!(
            served <= missing_bytes + 16,
            "REF-01 must only transfer missing gaps ({missing_bytes}), got {served}"
        );

        // REF-03: Single-use token with single trailing gap reused directly -> EXACTLY 1 GET!
        let su_part = dir.join("oneshot.bin.pak.part");
        let mut su_raw = vec![0u8; total_size];
        let cut = (total_size * 5) / 8;
        su_raw[..cut].copy_from_slice(&payload[..cut]);
        std::fs::write(&su_part, &su_raw).unwrap();
        let su_segs = vec![Segment {
            id: 0,
            start: 0,
            pos: cut as u64,
            end: total_size as u64,
            busy: false,
            last_progress_ms: 0,
        }];
        let su_url = format!("http://{addr}/bucket/big.bin?X-Amz-Signature=ONESHOT&X-Amz-Expires=21600");
        let su_probe_cfg = DownloadConfig {
            url: su_url.clone(),
            save_dir: dir.clone(),
            filename: Some("oneshot.bin".into()),
            ..Default::default()
        };
        let (su_cand, held) = probe_candidate(
            &su_probe_cfg,
            Some((cut as u64, total_size as u64)),
            Some("\"obj-etag-v1\""),
        )
        .await
        .unwrap();
        assert!(held.is_some(), "Single-use probe must hold live response stream");
        assert!(matches!(
            orig_identity.validate_replacement(&su_cand, cut as u64),
            ReplacementDecision::SafeAutoResume { is_single_use: true, .. }
        ));
        let su_dl_cfg = DownloadConfig {
            url: su_url,
            save_dir: dir.clone(),
            filename: Some("oneshot.bin".into()),
            max_connections: 8,
            expected_sha256: Some(expected_sha),
            expected_identity: Some(orig_identity),
            saved_segments: Some(su_segs),
            held_stream: Some(Arc::new(Mutex::new(held))),
            ..Default::default()
        };
        let su_out = download_file(su_dl_cfg, Arc::new(AtomicBool::new(false)), None)
            .await
            .unwrap();
        assert_eq!(std::fs::read(&su_out).unwrap(), payload);
        assert_eq!(
            single_use_hits.load(Ordering::SeqCst),
            1,
            "REF-03 single-use URL must be requested EXACTLY ONCE!"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }
}
