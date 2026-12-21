use crate::error::PakError;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::io::Read;
use std::path::Path;

#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TrustState {
    DownloadCompleted,
    IntegrityChecked,
    ChecksumMatched,
    ChecksumMismatch,
    AntivirusScanCompleted,
    ThreatDetected,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct VerificationReport {
    pub sha256: String,
    pub blake3: String,
    pub size_bytes: u64,
    pub trust_state: TrustState,
}

/// Computes SHA-256 and BLAKE3 in a single streaming pass and compares against an optional expected digest.
pub fn verify_file_digests(
    path: &Path,
    expected_digest: Option<&str>,
) -> Result<VerificationReport, PakError> {
    let mut file = std::fs::File::open(path)?;
    let mut sha = Sha256::new();
    let mut b3 = blake3::Hasher::new();
    let mut buf = [0u8; 65536];
    let mut total = 0u64;

    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        sha.update(&buf[..n]);
        b3.update(&buf[..n]);
        total += n as u64;
    }

    let sha_hex = hex::encode(sha.finalize());
    let b3_hex = b3.finalize().to_hex().to_string();

    let trust_state = match expected_digest.map(str::trim).filter(|s| !s.is_empty()) {
        Some(exp) => {
            let exp_lower = exp.to_ascii_lowercase();
            if exp_lower == sha_hex || exp_lower == b3_hex {
                TrustState::ChecksumMatched
            } else {
                TrustState::ChecksumMismatch
            }
        }
        None => TrustState::IntegrityChecked,
    };

    Ok(VerificationReport {
        sha256: sha_hex,
        blake3: b3_hex,
        size_bytes: total,
        trust_state,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn blake3_and_sha256_match_and_mismatch() {
        let tmp = std::env::temp_dir().join("pakdm_verify_test.bin");
        {
            let mut f = std::fs::File::create(&tmp).unwrap();
            f.write_all(b"pakdm-integrity-payload").unwrap();
        }
        let r1 = verify_file_digests(&tmp, None).unwrap();
        assert_eq!(r1.trust_state, TrustState::IntegrityChecked);

        let r2 = verify_file_digests(&tmp, Some(&r1.blake3)).unwrap();
        assert_eq!(r2.trust_state, TrustState::ChecksumMatched);

        let r3 = verify_file_digests(&tmp, Some("0000deadbeef")).unwrap();
        assert_eq!(r3.trust_state, TrustState::ChecksumMismatch);

        let _ = std::fs::remove_file(&tmp);
    }
}
