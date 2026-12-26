use crate::error::PakError;
use crate::identity::DownloadIdentity;
use crate::limiter::SpeedLimiter;
use crate::planner::{Segment, SegmentPlanner, DEFAULT_MIN_SPLIT_BYTES};
use crate::security::{
    filename_from_content_disposition, sanitize_filename, validate_download_url, verify_sha256,
};
use futures_util::StreamExt;
use reqwest::header::{
    HeaderMap, HeaderValue, ACCEPT_RANGES, CONTENT_DISPOSITION, CONTENT_LENGTH, CONTENT_RANGE,
    COOKIE, ETAG, IF_RANGE, LAST_MODIFIED, RANGE, REFERER, RETRY_AFTER, USER_AGENT,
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
    pub proxy_url: Option<String>,
    pub expected_identity: Option<DownloadIdentity>,
    pub saved_segments: Option<Vec<Segment>>,
    /// Pre-opened target file (e.g. Android `ParcelFileDescriptor.detachFd()`).
    pub target_file: Option<Arc<std::fs::File>>,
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
        .redirect(reqwest::redirect::Policy::limited(10));

    if let Some(p) = proxy_url.map(str::trim).filter(|s| !s.is_empty()) {
        if let Ok(proxy) = reqwest::Proxy::all(p) {
            builder = builder.proxy(proxy);
        }
    }

    Ok(builder.build()?)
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
    if status.as_u16() == 429 {
        let retry_after_secs = resp
            .headers()
            .get(RETRY_AFTER)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.trim().parse::<u64>().ok())
            .unwrap_or(5);
        return Err(PakError::RateLimited { retry_after_secs });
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

/// Runs a complete multi-segment download to `save_dir/filename` (or `cfg.target_file`), returning the final path.
pub async fn download_file(
    cfg: DownloadConfig,
    cancel: Arc<AtomicBool>,
    progress_tx: Option<mpsc::UnboundedSender<ProgressSnapshot>>,
) -> Result<PathBuf, PakError> {
    let client = build_http_client_with_proxy(30, cfg.proxy_url.as_deref())?;
    let mut probe_attempt = 0u8;
    let probe = loop {
        if cancel.load(Ordering::Relaxed) {
            return Err(PakError::Cancelled);
        }
        match probe_url(&client, &cfg).await {
            Ok(p) => break p,
            Err(e) if e.is_retryable() && probe_attempt < 3 => {
                probe_attempt += 1;
                tokio::time::sleep(e.retry_delay(probe_attempt)).await;
            }
            Err(e) => return Err(e),
        }
    };

    if let Some(ref expected_id) = cfg.expected_identity {
        expected_id.validate_resume(&probe)?;
    }
    let identity = DownloadIdentity::from_probe(&cfg.url, &probe);

    let using_external_fd = cfg.target_file.is_some();
    let final_path = cfg.save_dir.join(&probe.filename);
    let part_path = cfg.save_dir.join(format!("{}.pak.part", probe.filename));

    let reconciled_saved = match cfg.saved_segments.clone() {
        Some(segs) if !segs.is_empty() && probe.resumable => {
            if using_external_fd {
                Some(segs)
            } else {
                let max_pos = segs.iter().map(|s| s.pos).max().unwrap_or(0);
                let disk_ok = tokio::fs::metadata(&part_path)
                    .await
                    .map(|m| m.len() >= max_pos)
                    .unwrap_or(false);
                if disk_ok && max_pos > 0 {
                    Some(segs)
                } else {
                    None
                }
            }
        }
        _ => None,
    };

    if let Some(ref ext_file) = cfg.target_file {
        if let Some(size) = probe.total_size {
            let _ = ext_file.set_len(size);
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
            file.set_len(size).await?;
        }
    }

    let validator = identity.strong_validator().unwrap_or("").to_string();

    let target_conns = if probe.resumable && probe.total_size.is_some() {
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

    let ctx = Arc::new(WorkerCtx {
        client,
        cfg,
        url: probe.final_url,
        part_path: part_path.clone(),
        validator,
        resumable: probe.resumable,
        planner: Mutex::new(planner),
        limiter: SpeedLimiter::new(0),
        cancel: cancel.clone(),
        start_instant: Instant::now(),
    });
    ctx.limiter.set_rate(ctx.cfg.speed_limit_bps);

    // Adaptive startup: begin with up to 4 workers and ramp up remaining workers only if large & resumable.
    let initial_conns = target_conns.min(4);
    let mut handles = Vec::new();
    for worker_idx in 0..initial_conns {
        let c = ctx.clone();
        handles.push(tokio::spawn(async move {
            if worker_idx > 0 {
                tokio::time::sleep(Duration::from_millis((worker_idx as u64) * 60)).await;
            }
            run_worker(c).await
        }));
    }
    if target_conns > initial_conns && probe.total_size.unwrap_or(0) >= 2 * 1024 * 1024 {
        for worker_idx in initial_conns..target_conns {
            let c = ctx.clone();
            handles.push(tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(600 + ((worker_idx - initial_conns) as u64) * 80)).await;
                if c.cancel.load(Ordering::Relaxed) {
                    return Ok(());
                }
                run_worker(c).await
            }));
        }
    }

    // Progress reporter loop while workers run.
    let reporter_ctx = ctx.clone();
    let total_size = probe.total_size;
    let reporter_tx = progress_tx.clone();
    let reporter_identity = identity.clone();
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

    // Emit final flushed checkpoint snapshot after all workers have flushed disk buffers.
    if let Some(ref tx) = progress_tx {
        let (done, segs) = {
            let p = ctx.planner.lock().await;
            (p.total_downloaded(), p.segments.clone())
        };
        let _ = tx.send(ProgressSnapshot {
            downloaded_bytes: done,
            total_bytes: total_size,
            speed_bps: 0,
            active_connections: 0,
            segments: segs,
            identity: Some(identity.clone()),
        });
    }

    if cancel.load(Ordering::Relaxed) {
        return Err(PakError::Cancelled);
    }
    if let Some(err) = first_err {
        return Err(err);
    }

    if !using_external_fd {
        if let Some(ref expected) = ctx.cfg.expected_sha256 {
            verify_sha256(&part_path, expected).await?;
        }
        tokio::fs::rename(&part_path, &final_path).await?;
    }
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
    _end_pos: u64,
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
                attempt += 1;
                if attempt >= 4 || !e.is_retryable() || (!ctx.resumable && cursor > 0) {
                    return Err(e);
                }
                tokio::time::sleep(e.retry_delay(attempt)).await;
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
    if status.as_u16() == 429 {
        let retry_after_secs = resp
            .headers()
            .get(RETRY_AFTER)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.trim().parse::<u64>().ok())
            .unwrap_or(5);
        return Err(PakError::RateLimited { retry_after_secs });
    }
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

    while let Some(chunk_res) = stream.next().await {
        if ctx.cancel.load(Ordering::Relaxed) {
            if let Some(ref mut f) = part_file {
                let _ = f.flush().await;
            }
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
                if let Some(ref mut f) = part_file {
                    f.flush().await?;
                }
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
            if let Some(ref ext_file) = ctx.cfg.target_file {
                write_at_external(ext_file, &chunk[..allowed], cursor)?;
            } else if let Some(ref mut f) = part_file {
                f.write_all(&chunk[..allowed]).await?;
            }
            cursor += allowed as u64;

            let mut p = ctx.planner.lock().await;
            p.segments[idx].pos = cursor;
            p.segments[idx].last_progress_ms = ctx.now_ms();
        }

        if current_end != u64::MAX && cursor >= current_end {
            break;
        }
    }

    if let Some(ref mut f) = part_file {
        f.flush().await?;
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

        // 3. Missing .pak.part with stale saved_segments -> reconciles cleanly from byte 0 & matches SHA-256
        let cfg_missing = DownloadConfig {
            url: url.clone(),
            save_dir: dir.clone(),
            filename: Some("test3.bin".to_string()),
            max_connections: 2,
            expected_sha256: Some(expected_sha),
            saved_segments: Some(saved_segs),
            ..Default::default()
        };
        let out3 = download_file(cfg_missing, Arc::new(AtomicBool::new(false)), None).await.unwrap();
        assert_eq!(std::fs::read(&out3).unwrap(), payload);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
