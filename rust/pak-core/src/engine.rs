use crate::error::PakError;
use crate::limiter::SpeedLimiter;
use crate::planner::{Segment, SegmentPlanner, DEFAULT_MIN_SPLIT_BYTES};
use crate::security::{
    filename_from_content_disposition, sanitize_filename, validate_download_url, verify_sha256,
};
use futures_util::StreamExt;
use reqwest::header::{
    HeaderMap, HeaderValue, ACCEPT_RANGES, CONTENT_DISPOSITION, CONTENT_LENGTH, CONTENT_RANGE,
    COOKIE, ETAG, IF_RANGE, LAST_MODIFIED, RANGE, REFERER, USER_AGENT,
};
use reqwest::Client;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncSeekExt, AsyncWriteExt};
use tokio::sync::{mpsc, Mutex};
use url::Url;

#[derive(Clone, Debug)]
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
}

#[derive(Clone, Debug)]
pub struct ProgressSnapshot {
    pub downloaded_bytes: u64,
    pub total_bytes: Option<u64>,
    pub speed_bps: u64,
    pub active_connections: usize,
    pub segments: Vec<Segment>,
}

/// Builds an HTTP/1.1 client so each concurrent worker opens a distinct TCP connection.
pub fn build_http_client(timeout_secs: u64) -> Result<Client, PakError> {
    Ok(Client::builder()
        .http1_only()
        .no_gzip()
        .no_brotli()
        .no_deflate()
        .connect_timeout(Duration::from_secs(timeout_secs.max(10)))
        .read_timeout(Duration::from_secs(timeout_secs.max(45)))
        .redirect(reqwest::redirect::Policy::limited(10))
        .build()?)
}

fn common_headers(cfg: &DownloadConfig) -> HeaderMap {
    let mut headers = HeaderMap::new();
    if let Ok(ua) = HeaderValue::from_str(&cfg.user_agent) {
        headers.insert(USER_AGENT, ua);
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

fn parse_total_from_content_range(val: &str) -> Option<u64> {
    let (_, total) = val.rsplit_once('/')?;
    if total.trim() == "*" {
        return None;
    }
    total.trim().parse::<u64>().ok()
}

/// Probes a URL using a 1-byte range request to detect file size, resumability, and filename.
pub async fn probe_url(client: &Client, cfg: &DownloadConfig) -> Result<ProbeInfo, PakError> {
    let url = validate_download_url(&cfg.url)?;
    let mut headers = common_headers(cfg);
    headers.insert(RANGE, HeaderValue::from_static("bytes=0-0"));

    let resp = client.get(url.clone()).headers(headers).send().await?;
    let status = resp.status();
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

    Ok(ProbeInfo {
        final_url,
        filename,
        total_size,
        resumable,
        etag,
        last_modified,
    })
}

struct WorkerCtx {
    client: Client,
    cfg: DownloadConfig,
    url: Url,
    part_path: PathBuf,
    validator: String,
    resumable: bool,
    planner: Mutex<SegmentPlanner>,
    limiter: SpeedLimiter,
    cancel: Arc<AtomicBool>,
    start_instant: Instant,
}

impl WorkerCtx {
    fn now_ms(&self) -> u64 {
        self.start_instant.elapsed().as_millis() as u64
    }
}

/// Runs a complete multi-segment download to `save_dir/filename`, returning the final path.
pub async fn download_file(
    cfg: DownloadConfig,
    cancel: Arc<AtomicBool>,
    progress_tx: Option<mpsc::UnboundedSender<ProgressSnapshot>>,
) -> Result<PathBuf, PakError> {
    let client = build_http_client(30)?;
    let probe = probe_url(&client, &cfg).await?;

    tokio::fs::create_dir_all(&cfg.save_dir).await?;
    let final_path = cfg.save_dir.join(&probe.filename);
    let part_path = cfg.save_dir.join(format!("{}.pak.part", probe.filename));

    {
        let file = tokio::fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(false)
            .open(&part_path)
            .await?;
        if let Some(size) = probe.total_size {
            file.set_len(size).await?;
        }
    }

    let validator = if !probe.etag.is_empty() {
        probe.etag.clone()
    } else {
        probe.last_modified.clone()
    };

    let target_conns = if probe.resumable && probe.total_size.is_some() {
        cfg.max_connections.clamp(1, 32)
    } else {
        1
    };

    let ctx = Arc::new(WorkerCtx {
        client,
        cfg,
        url: probe.final_url,
        part_path: part_path.clone(),
        validator,
        resumable: probe.resumable,
        planner: Mutex::new(SegmentPlanner::new(probe.total_size)),
        limiter: SpeedLimiter::new(0),
        cancel: cancel.clone(),
        start_instant: Instant::now(),
    });
    ctx.limiter.set_rate(ctx.cfg.speed_limit_bps);

    let mut handles = Vec::new();
    for worker_idx in 0..target_conns {
        let c = ctx.clone();
        handles.push(tokio::spawn(async move {
            // Stagger worker startup slightly to avoid bursting TLS handshakes.
            if worker_idx > 0 {
                tokio::time::sleep(Duration::from_millis((worker_idx as u64) * 60)).await;
            }
            run_worker(c).await
        }));
    }

    // Progress reporter loop while workers run.
    let reporter_ctx = ctx.clone();
    let total_size = probe.total_size;
    let reporter = tokio::spawn(async move {
        let mut last_bytes = 0u64;
        let mut last_tick = Instant::now();
        loop {
            tokio::time::sleep(Duration::from_millis(250)).await;
            if reporter_ctx.cancel.load(Ordering::Relaxed) {
                break;
            }
            let (done, active, segs, all_done) = {
                let p = reporter_ctx.planner.lock().await;
                let active = p.segments.iter().filter(|s| s.busy).count();
                (p.total_downloaded(), active, p.segments.clone(), p.all_done())
            };
            let elapsed = last_tick.elapsed().as_secs_f64().max(0.001);
            let speed = ((done.saturating_sub(last_bytes)) as f64 / elapsed) as u64;
            last_bytes = done;
            last_tick = Instant::now();

            if let Some(ref tx) = progress_tx {
                let _ = tx.send(ProgressSnapshot {
                    downloaded_bytes: done,
                    total_bytes: total_size,
                    speed_bps: speed,
                    active_connections: active,
                    segments: segs,
                });
            }
            if all_done || active == 0 {
                break;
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
            }
            Err(_) => {}
        }
    }
    reporter.abort();

    if cancel.load(Ordering::Relaxed) {
        return Err(PakError::Cancelled);
    }
    if let Some(err) = first_err {
        return Err(err);
    }

    if let Some(ref expected) = ctx.cfg.expected_sha256 {
        verify_sha256(&part_path, expected).await?;
    }

    tokio::fs::rename(&part_path, &final_path).await?;
    Ok(final_path)
}

async fn run_worker(ctx: Arc<WorkerCtx>) -> Result<(), PakError> {
    loop {
        if ctx.cancel.load(Ordering::Relaxed) {
            return Ok(());
        }

        let seg_idx = {
            let mut p = ctx.planner.lock().await;
            if p.all_done() {
                return Ok(());
            }
            p.claim_or_split(ctx.now_ms(), DEFAULT_MIN_SPLIT_BYTES)
        };

        let Some(idx) = seg_idx else {
            return Ok(());
        };

        let (start_pos, end_pos) = {
            let p = ctx.planner.lock().await;
            (p.segments[idx].pos, p.segments[idx].end)
        };

        if start_pos >= end_pos {
            let mut p = ctx.planner.lock().await;
            p.segments[idx].busy = false;
            continue;
        }

        let res = fetch_segment(&ctx, idx, start_pos, end_pos).await;
        {
            let mut p = ctx.planner.lock().await;
            p.segments[idx].busy = false;
        }
        res?;
    }
}

async fn fetch_segment(
    ctx: &Arc<WorkerCtx>,
    idx: usize,
    start_pos: u64,
    end_pos: u64,
) -> Result<(), PakError> {
    let mut cursor = start_pos;
    let mut attempt = 0u8;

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

        match fetch_segment_once(ctx, idx, cursor, current_end).await {
            Ok(()) => return Ok(()),
            Err(PakError::Cancelled) | Err(PakError::FileChanged) => {
                return Err(PakError::Cancelled);
            }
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
                attempt += 1;
                if attempt >= 3 || !ctx.resumable {
                    return Err(e);
                }
                tokio::time::sleep(Duration::from_millis(350 * u64::from(attempt))).await;
            }
        }
    }
}

async fn fetch_segment_once(
    ctx: &Arc<WorkerCtx>,
    idx: usize,
    start_pos: u64,
    end_pos: u64,
) -> Result<(), PakError> {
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

    let resp = ctx.client.get(ctx.url.clone()).headers(headers).send().await?;
    let status = resp.status();
    if ctx.resumable && start_pos > 0 && status.as_u16() == 200 {
        return Err(PakError::FileChanged);
    }
    if !status.is_success() {
        return Err(PakError::Http {
            status: status.as_u16(),
            message: status.canonical_reason().unwrap_or("HTTP Error").to_string(),
        });
    }

    let expected_len = resp.content_length();
    let mut file = tokio::fs::OpenOptions::new()
        .write(true)
        .open(&ctx.part_path)
        .await?;
    file.seek(std::io::SeekFrom::Start(start_pos)).await?;

    let mut stream = resp.bytes_stream();
    let mut cursor = start_pos;

    while let Some(chunk_res) = stream.next().await {
        if ctx.cancel.load(Ordering::Relaxed) {
            return Err(PakError::Cancelled);
        }

        let current_end = {
            let p = ctx.planner.lock().await;
            p.segments[idx].end
        };

        let chunk = match chunk_res {
            Ok(c) => c,
            Err(e) => {
                if current_end != u64::MAX && cursor >= current_end {
                    break;
                }
                if let Some(len) = expected_len {
                    if cursor.saturating_sub(start_pos) >= len {
                        break;
                    }
                }
                if current_end == u64::MAX
                    && cursor > start_pos
                    && (e.is_body() || e.is_decode())
                {
                    break;
                }
                file.flush().await?;
                return Err(e.into());
            }
        };

        let allowed = if current_end == u64::MAX {
            chunk.len()
        } else {
            let rem = current_end.saturating_sub(cursor) as usize;
            chunk.len().min(rem)
        };

        if allowed > 0 {
            ctx.limiter.throttle(allowed as u64).await;
            file.write_all(&chunk[..allowed]).await?;
            cursor += allowed as u64;

            let mut p = ctx.planner.lock().await;
            p.segments[idx].pos = cursor;
            p.segments[idx].last_progress_ms = ctx.now_ms();
        }

        if current_end != u64::MAX && cursor >= current_end {
            break;
        }
    }

    file.flush().await?;
    Ok(())
}
