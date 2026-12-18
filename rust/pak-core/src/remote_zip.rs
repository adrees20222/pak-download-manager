use crate::engine::{build_http_client, probe_url, DownloadConfig};
use crate::error::PakError;
use crate::security::sanitize_filename;
use flate2::read::DeflateDecoder;
use reqwest::header::{HeaderValue, RANGE};
use serde::{Deserialize, Serialize};
use std::io::Read;
use std::path::{Path, PathBuf};

const EOCD_SIG: [u8; 4] = [0x50, 0x4b, 0x05, 0x06];
const CD_SIG: [u8; 4] = [0x50, 0x4b, 0x01, 0x02];
const LOCAL_SIG: [u8; 4] = [0x50, 0x4b, 0x03, 0x04];
const MAX_TAIL_BYTES: u64 = 128 * 1024;
const MAX_ENTRIES: usize = 4096;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RemoteZipEntry {
    pub name: String,
    pub compression_method: u16,
    pub compressed_size: u64,
    pub uncompressed_size: u64,
    pub local_header_offset: u64,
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
pub fn parse_central_directory(tail: &[u8], tail_offset: u64) -> Result<Vec<RemoteZipEntry>, PakError> {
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

    let tail_start = total.saturating_sub(MAX_TAIL_BYTES);
    let range_hdr = format!("bytes={tail_start}-{}", total - 1);
    let resp = client
        .get(probe.final_url)
        .header(RANGE, HeaderValue::from_str(&range_hdr).map_err(|e| PakError::InvalidUrl(e.to_string()))?)
        .send()
        .await?;

    if !resp.status().is_success() {
        return Err(PakError::Http {
            status: resp.status().as_u16(),
            message: "Failed to fetch ZIP directory".to_string(),
        });
    }

    let bytes = resp.bytes().await?;
    parse_central_directory(&bytes, tail_start)
}

/// Downloads and extracts a single entry from a remote ZIP using one Range request.
pub async fn extract_remote_zip_entry(
    raw_url: &str,
    entry: &RemoteZipEntry,
    save_dir: &Path,
) -> Result<PathBuf, PakError> {
    let client = build_http_client(60)?;
    let cfg = DownloadConfig {
        url: raw_url.to_string(),
        ..Default::default()
    };
    let probe = probe_url(&client, &cfg).await?;

    // Local header (30 bytes) + generous name/extra allowance + compressed payload
    let fetch_start = entry.local_header_offset;
    let fetch_end = fetch_start + 30 + 1024 + entry.compressed_size;
    let range_hdr = format!("bytes={fetch_start}-{fetch_end}");

    let resp = client
        .get(probe.final_url)
        .header(RANGE, HeaderValue::from_str(&range_hdr).map_err(|e| PakError::InvalidUrl(e.to_string()))?)
        .send()
        .await?;

    if !resp.status().is_success() {
        return Err(PakError::Http {
            status: resp.status().as_u16(),
            message: "Failed to fetch ZIP entry".to_string(),
        });
    }

    let data = resp.bytes().await?;
    if data.len() < 30 || data.get(0..4) != Some(&LOCAL_SIG) {
        return Err(PakError::InvalidUrl("Invalid local ZIP header".to_string()));
    }

    let name_len = read_u16_le(&data, 26).unwrap_or(0) as usize;
    let extra_len = read_u16_le(&data, 28).unwrap_or(0) as usize;
    let data_start = 30 + name_len + extra_len;
    let data_end = data_start + entry.compressed_size as usize;
    let compressed = data
        .get(data_start..data_end)
        .ok_or_else(|| PakError::InvalidUrl("Truncated ZIP entry".to_string()))?;

    let output_bytes = match entry.compression_method {
        0 => compressed.to_vec(),
        8 => {
            let mut dec = DeflateDecoder::new(compressed);
            let mut out = Vec::with_capacity(entry.uncompressed_size as usize);
            dec.read_to_end(&mut out)?;
            out
        }
        other => {
            return Err(PakError::InvalidUrl(format!(
                "Unsupported ZIP compression method: {other}"
            )))
        }
    };

    tokio::fs::create_dir_all(save_dir).await?;
    let safe_name = sanitize_filename(&entry.name);
    let out_path = save_dir.join(safe_name);
    tokio::fs::write(&out_path, &output_bytes).await?;
    Ok(out_path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_non_zip_tail() {
        let err = parse_central_directory(b"not a zip file", 0).unwrap_err();
        assert!(err.to_string().contains("EOCD"));
    }
}
