use crate::error::PakError;
use sha2::{Digest, Sha256};
use std::path::Path;
use tokio::io::AsyncReadExt;
use url::Url;

const WINDOWS_RESERVED: &[&str] = &[
    "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8",
    "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
];

/// Validates that a URL is well-formed and uses an allowed download scheme (`http` or `https`).
pub fn validate_download_url(raw: &str) -> Result<Url, PakError> {
    let trimmed = raw.trim();
    let parsed = Url::parse(trimmed).map_err(|e| PakError::InvalidUrl(e.to_string()))?;
    match parsed.scheme() {
        "http" | "https" => Ok(parsed),
        other => Err(PakError::UnsupportedScheme(other.to_string())),
    }
}

/// Sanitizes an untrusted filename (from URL, `Content-Disposition`, or archive entry)
/// to prevent path traversal, null-byte injection, and Windows reserved device names.
pub fn sanitize_filename(raw: &str) -> String {
    // Take only the final path component across both `/` and `\`.
    let base = raw
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("")
        .trim();

    let mut cleaned: String = base
        .chars()
        .map(|c| match c {
            '<' | '>' | ':' | '"' | '/' | '\\' | '|' | '?' | '*' | '\0'..='\x1f' => '_',
            _ => c,
        })
        .collect();

    cleaned = cleaned.trim_matches(|c| c == '.' || c == ' ').to_string();

    if cleaned.is_empty() {
        return "download.bin".to_string();
    }

    let stem = cleaned.split('.').next().unwrap_or(&cleaned).to_ascii_uppercase();
    if WINDOWS_RESERVED.contains(&stem.as_str()) {
        cleaned = format!("_{cleaned}");
    }

    // Cap filename length to keep paths well within OS limits.
    if cleaned.len() > 200 {
        cleaned.truncate(200);
    }

    cleaned
}

/// Extracts a sanitized filename from a `Content-Disposition` header if present.
pub fn filename_from_content_disposition(header_val: &str) -> Option<String> {
    for part in header_val.split(';') {
        let part = part.trim();
        if let Some(rest) = part.strip_prefix("filename*=").or_else(|| part.strip_prefix("FILENAME*=")) {
            // RFC 5987: charset'lang'percent-encoded-value
            if let Some((_, encoded)) = rest.rsplit_once('\'') {
                let decoded = url::form_urlencoded::parse(encoded.as_bytes())
                    .map(|(k, v)| if v.is_empty() { k.into_owned() } else { format!("{k}={v}") })
                    .collect::<String>();
                if !decoded.is_empty() {
                    return Some(sanitize_filename(&decoded));
                }
            }
        } else if let Some(rest) = part.strip_prefix("filename=").or_else(|| part.strip_prefix("FILENAME=")) {
            let unquoted = rest.trim().trim_matches('"').trim_matches('\'');
            if !unquoted.is_empty() {
                return Some(sanitize_filename(unquoted));
            }
        }
    }
    None
}

/// Computes the streaming SHA-256 hex digest of a file on disk.
pub async fn compute_sha256(path: &Path) -> Result<String, PakError> {
    let mut file = tokio::fs::File::open(path).await?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex::encode(hasher.finalize()))
}

/// Verifies a downloaded file against an expected SHA-256 hex digest (case-insensitive).
pub async fn verify_sha256(path: &Path, expected_hex: &str) -> Result<(), PakError> {
    let actual = compute_sha256(path).await?;
    let expected = expected_hex.trim().to_ascii_lowercase();
    if actual != expected {
        return Err(PakError::ChecksumMismatch { expected, actual });
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitizes_traversal_and_reserved_names() {
        assert_eq!(sanitize_filename("../../etc/passwd"), "passwd");
        assert_eq!(sanitize_filename(r"C:\Windows\System32\CON.txt"), "_CON.txt");
        assert_eq!(sanitize_filename("..."), "download.bin");
        assert_eq!(sanitize_filename("my:video*?.mp4"), "my_video__.mp4");
    }

    #[test]
    fn validates_schemes() {
        assert!(validate_download_url("https://example.com/file.zip").is_ok());
        assert!(validate_download_url("http://example.com/file.zip").is_ok());
        assert!(validate_download_url("file:///C:/secret.txt").is_err());
        assert!(validate_download_url("javascript:alert(1)").is_err());
    }
}
