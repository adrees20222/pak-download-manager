use crate::engine::{build_http_client, probe_url, DownloadConfig};
use crate::error::PakError;
use crate::security::sanitize_filename;
use flate2::write::DeflateDecoder;
use flate2::Crc;
use futures_util::StreamExt;
use reqwest::header::{HeaderValue, RANGE};
use serde::{Deserialize, Serialize};
use std::fs::OpenOptions;
use std::io::Write;
use std::path::{Path, PathBuf};

const EOCD_SIG: [u8; 4] = [0x50, 0x4b, 0x05, 0x06];
const CD_SIG: [u8; 4] = [0x50, 0x4b, 0x01, 0x02];
const LOCAL_SIG: [u8; 4] = [0x50, 0x4b, 0x03, 0x04];
const MAX_TAIL_BYTES: u64 = 128 * 1024;
const MAX_ENTRIES: usize = 4096;
/// Default safety budget for a single extracted remote ZIP entry (512 MiB).
pub const DEFAULT_MAX_REMOTE_ENTRY_BYTES: u64 = 512 * 1024 * 1024;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RemoteZipEntry {
    pub name: String,
    pub compression_method: u16,
    pub compressed_size: u64,
    pub uncompressed_size: u64,
    pub local_header_offset: u64,
    #[serde(default)]
    pub crc32: u32,
}

fn read_u16_le(b: &[u8], at: usize) -> Option<u16> {
    let s = b.get(at..at + 2)?;
    Some(u16::from_le_bytes([s[0], s[1]]))
}

fn read_u32_le(b: &[u8], at: usize) -> Option<u32> {
    let s = b.get(at..at + 4)?;
    Some(u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
}

/// Pure parser for a ZIP Central Directory tail buffer.
pub fn parse_central_directory(
    tail: &[u8],
    tail_offset: u64,
) -> Result<Vec<RemoteZipEntry>, PakError> {
    let eocd_pos = tail
        .windows(4)
        .rposition(|w| w == EOCD_SIG)
        .ok_or_else(|| PakError::InvalidUrl("Not a valid ZIP (missing EOCD)".to_string()))?;

    let cd_size = read_u32_le(tail, eocd_pos + 12).unwrap_or(0) as u64;
    let cd_offset = read_u32_le(tail, eocd_pos + 16).unwrap_or(0) as u64;

    if cd_offset < tail_offset {
        return Err(PakError::InvalidUrl(
            "ZIP Central Directory exceeds 128 KB tail preview limit".to_string(),
        ));
    }

    let rel_start = (cd_offset - tail_offset) as usize;
    let rel_end = rel_start.saturating_add(cd_size as usize).min(tail.len());
    let cd = tail.get(rel_start..rel_end).unwrap_or(&[]);

    let mut entries = Vec::new();
    let mut pos = 0usize;
    while pos + 46 <= cd.len() && entries.len() < MAX_ENTRIES {
        if cd.get(pos..pos + 4) != Some(&CD_SIG) {
            break;
        }
        let method = read_u16_le(cd, pos + 10).unwrap_or(0);
        let crc32 = read_u32_le(cd, pos + 16).unwrap_or(0);
        let comp_size = read_u32_le(cd, pos + 20).unwrap_or(0) as u64;
        let uncomp_size = read_u32_le(cd, pos + 24).unwrap_or(0) as u64;
        let name_len = read_u16_le(cd, pos + 28).unwrap_or(0) as usize;
        let extra_len = read_u16_le(cd, pos + 30).unwrap_or(0) as usize;
        let comment_len = read_u16_le(cd, pos + 32).unwrap_or(0) as usize;
        let local_off = read_u32_le(cd, pos + 42).unwrap_or(0) as u64;

        let name_start = pos + 46;
        let name_end = name_start + name_len;
        if name_end > cd.len() {
            break;
        }
        let raw_name = String::from_utf8_lossy(&cd[name_start..name_end]).to_string();
        if !raw_name.ends_with('/') && !raw_name.contains("..") {
            entries.push(RemoteZipEntry {
                name: raw_name,
                compression_method: method,
                compressed_size: comp_size,
                uncompressed_size: uncomp_size,
                local_header_offset: local_off,
                crc32,
            });
        }

        pos = name_end + extra_len + comment_len;
    }

    Ok(entries)
}

/// Lists files inside a remote ZIP without downloading the full archive.
pub async fn list_remote_zip(raw_url: &str) -> Result<Vec<RemoteZipEntry>, PakError> {
    let client = build_http_client(30)?;
    let cfg = DownloadConfig {
        url: raw_url.to_string(),
        ..Default::default()
    };
    let probe = probe_url(&client, &cfg).await?;
    if !probe.resumable {
        return Err(PakError::InvalidUrl(
            "Server does not support HTTP Range requests for Remote ZIP Preview".to_string(),
        ));
    }
    let total = probe
        .total_size
        .ok_or_else(|| PakError::InvalidUrl("Unknown archive size".to_string()))?;
    if total < 22 {
        return Err(PakError::InvalidUrl("Archive too small to be a valid ZIP".to_string()));
    }

    let tail_start = total.saturating_sub(MAX_TAIL_BYTES);
    let range_hdr = format!("bytes={tail_start}-{}", total - 1);
    let resp = client
        .get(probe.final_url)
        .header(
            RANGE,
            HeaderValue::from_str(&range_hdr).map_err(|e| PakError::InvalidUrl(e.to_string()))?,
        )
        .send()
        .await?;

    if resp.status().as_u16() != 206 {
        return Err(PakError::Http {
            status: resp.status().as_u16(),
            message: "Server did not return HTTP 206 Partial Content for ZIP directory".to_string(),
        });
    }

    let bytes = resp.bytes().await?;
    parse_central_directory(&bytes, tail_start)
}

struct CrcLimitedWriter<W: Write> {
    inner: W,
    crc: Crc,
    written: u64,
    max_bytes: u64,
}

impl<W: Write> CrcLimitedWriter<W> {
    fn new(inner: W, max_bytes: u64) -> Self {
        Self {
            inner,
            crc: Crc::new(),
            written: 0,
            max_bytes,
        }
    }
}

impl<W: Write> Write for CrcLimitedWriter<W> {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        let next = self.written.saturating_add(buf.len() as u64);
        if next > self.max_bytes {
            return Err(std::io::Error::other(format!(
                "Extracted entry exceeds safety size budget ({} bytes)",
                self.max_bytes
            )));
        }
        self.inner.write_all(buf)?;
        self.crc.update(buf);
        self.written = next;
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.inner.flush()
    }
}

fn allocate_unique_dest(save_dir: &Path, safe_name: &str) -> Result<PathBuf, PakError> {
    let candidate = save_dir.join(safe_name);
    if !candidate.exists() {
        return Ok(candidate);
    }
    let stem = Path::new(safe_name)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or(safe_name);
    let ext = Path::new(safe_name)
        .extension()
        .and_then(|s| s.to_str())
        .map(|e| format!(".{e}"))
        .unwrap_or_default();
    for n in 1..=999 {
        let p = save_dir.join(format!("{stem} ({n}){ext}"));
        if !p.exists() {
            return Ok(p);
        }
    }
    Err(PakError::Io(std::io::Error::new(
        std::io::ErrorKind::AlreadyExists,
        "Could not allocate unique destination filename",
    )))
}

/// Downloads and streams a single entry from a remote ZIP using bounded buffers,
/// exact local header length parsing, strict HTTP 206 checks, size & CRC-32
/// verification, and atomic unique-path publishing.
pub async fn extract_remote_zip_entry(
    raw_url: &str,
    entry: &RemoteZipEntry,
    save_dir: &Path,
) -> Result<PathBuf, PakError> {
    extract_remote_zip_entry_with_limit(
        raw_url,
        entry,
        save_dir,
        DEFAULT_MAX_REMOTE_ENTRY_BYTES,
    )
    .await
}

pub async fn extract_remote_zip_entry_with_limit(
    raw_url: &str,
    entry: &RemoteZipEntry,
    save_dir: &Path,
    max_entry_bytes: u64,
) -> Result<PathBuf, PakError> {
    if entry.uncompressed_size > max_entry_bytes {
        return Err(PakError::Io(std::io::Error::other(format!(
            "ZIP entry size ({}) exceeds configured extraction budget ({max_entry_bytes})",
            entry.uncompressed_size
        ))));
    }
    if entry.compression_method != 0 && entry.compression_method != 8 {
        return Err(PakError::InvalidUrl(format!(
            "Unsupported ZIP compression method: {}",
            entry.compression_method
        )));
    }

    let client = build_http_client(60)?;
    let cfg = DownloadConfig {
        url: raw_url.to_string(),
        ..Default::default()
    };
    let probe = probe_url(&client, &cfg).await?;
    if !probe.resumable {
        return Err(PakError::InvalidUrl(
            "Server does not support HTTP Range requests".to_string(),
        ));
    }

    // 1. Fetch exact 30-byte Local File Header to read true name_len & extra_len.
    let hdr_start = entry.local_header_offset;
    let hdr_end = hdr_start
        .checked_add(29)
        .ok_or_else(|| PakError::InvalidUrl("ZIP local header offset overflow".to_string()))?;
    let hdr_range = format!("bytes={hdr_start}-{hdr_end}");
    let hdr_resp = client
        .get(probe.final_url.clone())
        .header(
            RANGE,
            HeaderValue::from_str(&hdr_range).map_err(|e| PakError::InvalidUrl(e.to_string()))?,
        )
        .send()
        .await?;

    if hdr_resp.status().as_u16() != 206 {
        return Err(PakError::Http {
            status: hdr_resp.status().as_u16(),
            message: "Server ignored Range request for ZIP local header (expected 206)".to_string(),
        });
    }

    let hdr_bytes = hdr_resp.bytes().await?;
    if hdr_bytes.len() < 30 || hdr_bytes.get(0..4) != Some(&LOCAL_SIG) {
        return Err(PakError::InvalidUrl("Invalid local ZIP header".to_string()));
    }
    let name_len = read_u16_le(&hdr_bytes, 26).unwrap_or(0) as u64;
    let extra_len = read_u16_le(&hdr_bytes, 28).unwrap_or(0) as u64;
    let payload_start = hdr_start
        .checked_add(30)
        .and_then(|v| v.checked_add(name_len))
        .and_then(|v| v.checked_add(extra_len))
        .ok_or_else(|| PakError::InvalidUrl("ZIP payload offset overflow".to_string()))?;

    tokio::fs::create_dir_all(save_dir).await?;
    let safe_name = sanitize_filename(&entry.name);
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp_path = save_dir.join(format!(".{safe_name}.{stamp}.pakzip.tmp"));

    let extract_res: Result<(u64, u32), PakError> = async {
        let out_file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&tmp_path)?;
        let buf_writer = std::io::BufWriter::with_capacity(64 * 1024, out_file);
        let max_budget = max_entry_bytes.min(entry.uncompressed_size.max(1));

        if entry.compressed_size == 0 && entry.uncompressed_size == 0 {
            let inner = buf_writer.into_inner().map_err(|e| e.into_error())?;
            inner.sync_data()?;
            return Ok((0, 0));
        }

        let payload_end = payload_start
            .checked_add(entry.compressed_size.saturating_sub(1))
            .ok_or_else(|| PakError::InvalidUrl("ZIP payload end overflow".to_string()))?;
        let data_range = format!("bytes={payload_start}-{payload_end}");
        let data_resp = client
            .get(probe.final_url)
            .header(
                RANGE,
                HeaderValue::from_str(&data_range)
                    .map_err(|e| PakError::InvalidUrl(e.to_string()))?,
            )
            .send()
            .await?;

        if data_resp.status().as_u16() != 206 {
            return Err(PakError::Http {
                status: data_resp.status().as_u16(),
                message: "Server ignored Range request for ZIP payload (expected 206)".to_string(),
            });
        }

        let mut stream = data_resp.bytes_stream();
        let mut comp_seen: u64 = 0;

        if entry.compression_method == 0 {
            let mut writer = CrcLimitedWriter::new(buf_writer, max_budget);
            while let Some(chunk_res) = stream.next().await {
                let chunk = chunk_res?;
                let rem = entry.compressed_size.saturating_sub(comp_seen) as usize;
                let take = chunk.len().min(rem);
                if take > 0 {
                    writer.write_all(&chunk[..take])?;
                    comp_seen += take as u64;
                }
                if comp_seen >= entry.compressed_size {
                    break;
                }
            }
            writer.flush()?;
            let written = writer.written;
            let crc_val = writer.crc.sum();
            let inner = writer.inner.into_inner().map_err(|e| e.into_error())?;
            inner.sync_data()?;
            if comp_seen != entry.compressed_size {
                return Err(PakError::Io(std::io::Error::new(
                    std::io::ErrorKind::UnexpectedEof,
                    "Truncated remote ZIP entry stream",
                )));
            }
            Ok((written, crc_val))
        } else {
            let limited = CrcLimitedWriter::new(buf_writer, max_budget);
            let mut dec = DeflateDecoder::new(limited);
            while let Some(chunk_res) = stream.next().await {
                let chunk = chunk_res?;
                let rem = entry.compressed_size.saturating_sub(comp_seen) as usize;
                let take = chunk.len().min(rem);
                if take > 0 {
                    dec.write_all(&chunk[..take])?;
                    comp_seen += take as u64;
                }
                if comp_seen >= entry.compressed_size {
                    break;
                }
            }
            let mut limited = dec.finish()?;
            limited.flush()?;
            let written = limited.written;
            let crc_val = limited.crc.sum();
            let inner = limited.inner.into_inner().map_err(|e| e.into_error())?;
            inner.sync_data()?;
            if comp_seen != entry.compressed_size {
                return Err(PakError::Io(std::io::Error::new(
                    std::io::ErrorKind::UnexpectedEof,
                    "Truncated compressed ZIP entry stream",
                )));
            }
            Ok((written, crc_val))
        }
    }
    .await;

    let (written, actual_crc) = match extract_res {
        Ok(v) => v,
        Err(e) => {
            let _ = tokio::fs::remove_file(&tmp_path).await;
            return Err(e);
        }
    };

    if written != entry.uncompressed_size {
        let _ = tokio::fs::remove_file(&tmp_path).await;
        return Err(PakError::ChecksumMismatch {
            expected: format!("{} bytes", entry.uncompressed_size),
            actual: format!("{written} bytes"),
        });
    }
    if entry.crc32 != 0 && actual_crc != entry.crc32 {
        let _ = tokio::fs::remove_file(&tmp_path).await;
        return Err(PakError::ChecksumMismatch {
            expected: format!("{:08x}", entry.crc32),
            actual: format!("{actual_crc:08x}"),
        });
    }

    let final_path = allocate_unique_dest(save_dir, &safe_name)?;
    if let Err(e) = tokio::fs::rename(&tmp_path, &final_path).await {
        let _ = tokio::fs::remove_file(&tmp_path).await;
        return Err(e.into());
    }
    Ok(final_path)
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::write::DeflateEncoder;
    use flate2::Compression;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    /// Builds a valid minimal ZIP in memory with an arbitrarily large local extra field.
    fn build_test_zip(name: &str, payload: &[u8], deflate: bool, extra_len: usize) -> Vec<u8> {
        let mut crc = Crc::new();
        crc.update(payload);
        let crc_val = crc.sum();

        let (method, comp): (u16, Vec<u8>) = if deflate {
            let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
            enc.write_all(payload).unwrap();
            (8, enc.finish().unwrap())
        } else {
            (0, payload.to_vec())
        };

        let extra = vec![0xAAu8; extra_len];
        let mut out = Vec::new();
        // Local File Header
        out.extend_from_slice(&LOCAL_SIG);
        out.extend_from_slice(&20u16.to_le_bytes()); // ver
        out.extend_from_slice(&0u16.to_le_bytes()); // flags
        out.extend_from_slice(&method.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes()); // mod time/date
        out.extend_from_slice(&crc_val.to_le_bytes());
        out.extend_from_slice(&(comp.len() as u32).to_le_bytes());
        out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        out.extend_from_slice(&(name.len() as u16).to_le_bytes());
        out.extend_from_slice(&(extra.len() as u16).to_le_bytes());
        out.extend_from_slice(name.as_bytes());
        out.extend_from_slice(&extra);
        out.extend_from_slice(&comp);

        let cd_offset = out.len() as u32;
        // Central Directory Header
        out.extend_from_slice(&CD_SIG);
        out.extend_from_slice(&20u16.to_le_bytes());
        out.extend_from_slice(&20u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&method.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&crc_val.to_le_bytes());
        out.extend_from_slice(&(comp.len() as u32).to_le_bytes());
        out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        out.extend_from_slice(&(name.len() as u16).to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes()); // cd extra
        out.extend_from_slice(&0u16.to_le_bytes()); // comment
        out.extend_from_slice(&0u16.to_le_bytes()); // disk
        out.extend_from_slice(&0u16.to_le_bytes()); // int attr
        out.extend_from_slice(&0u32.to_le_bytes()); // ext attr
        out.extend_from_slice(&0u32.to_le_bytes()); // local offset
        out.extend_from_slice(name.as_bytes());
        let cd_size = (out.len() as u32) - cd_offset;

        // EOCD
        out.extend_from_slice(&EOCD_SIG);
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&cd_size.to_le_bytes());
        out.extend_from_slice(&cd_offset.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out
    }

    async fn spawn_zip_server(zip_bytes: Vec<u8>, ignore_range: bool) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let data = std::sync::Arc::new(zip_bytes);
        tokio::spawn(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                let d = data.clone();
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 4096];
                    let n = match sock.read(&mut buf).await {
                        Ok(n) if n > 0 => n,
                        _ => return,
                    };
                    let req = String::from_utf8_lossy(&buf[..n]);
                    let mut range_hdr = None;
                    for line in req.lines() {
                        if line.to_ascii_lowercase().starts_with("range:") {
                            range_hdr = Some(line[6..].trim().to_string());
                        }
                    }
                    let total = d.len();
                    if !ignore_range {
                        if let Some(r) = range_hdr.and_then(|s| s.strip_prefix("bytes=").map(str::to_string)) {
                            let parts: Vec<&str> = r.split('-').collect();
                            let s: usize = parts[0].parse().unwrap_or(0);
                            let e: usize = parts
                                .get(1)
                                .and_then(|v| v.parse().ok())
                                .unwrap_or(total - 1)
                                .min(total - 1);
                            let slice = &d[s..=e];
                            let hdr = format!(
                                "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {}-{}/{}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n",
                                slice.len(),
                                s,
                                e,
                                total
                            );
                            let _ = sock.write_all(hdr.as_bytes()).await;
                            let _ = sock.write_all(slice).await;
                            return;
                        }
                    }
                    let hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n",
                        total
                    );
                    let _ = sock.write_all(hdr.as_bytes()).await;
                    let _ = sock.write_all(&d).await;
                });
            }
        });
        format!("http://127.0.0.1:{}/archive.zip", addr.port())
    }

    #[test]
    fn rejects_non_zip_tail() {
        let err = parse_central_directory(b"not a zip file", 0).unwrap_err();
        assert!(err.to_string().contains("EOCD"));
    }

    #[tokio::test]
    async fn streams_deflated_entry_with_large_extra_field_and_verifies_crc() {
        let payload: Vec<u8> = (0..(192 * 1024)).map(|i| (i % 199) as u8).collect();
        // 3 KiB local extra field — would have failed the old hardcoded +1024 assumption!
        let zip_bytes = build_test_zip("docs/report.bin", &payload, true, 3072);
        let url = spawn_zip_server(zip_bytes, false).await;

        let entries = list_remote_zip(&url).await.unwrap();
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].uncompressed_size, payload.len() as u64);
        assert_ne!(entries[0].crc32, 0);

        let dir = std::env::temp_dir().join(format!("pak_rzip_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);

        // Valid extraction -> unique destination + byte-exact match
        let out = extract_remote_zip_entry(&url, &entries[0], &dir).await.unwrap();
        assert_eq!(std::fs::read(&out).unwrap(), payload);

        // Second extraction does NOT overwrite first -> creates unique sibling
        let out2 = extract_remote_zip_entry(&url, &entries[0], &dir).await.unwrap();
        assert_ne!(out, out2);

        // Tampered CRC -> rejected & no new file published
        let mut bad_crc = entries[0].clone();
        bad_crc.crc32 ^= 0xFFFF_FFFF;
        let err = extract_remote_zip_entry(&url, &bad_crc, &dir).await.unwrap_err();
        assert!(matches!(err, PakError::ChecksumMismatch { .. }));

        // Budget exceeded -> rejected cleanly
        let budget_err =
            extract_remote_zip_entry_with_limit(&url, &entries[0], &dir, 1024).await.unwrap_err();
        assert!(budget_err.to_string().contains("budget"));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn rejects_server_ignoring_range_requests() {
        let zip_bytes = build_test_zip("hello.txt", b"hello world", false, 0);
        let url = spawn_zip_server(zip_bytes, true).await;
        let err = list_remote_zip(&url).await.unwrap_err();
        assert!(err.to_string().contains("206"));
    }
}
