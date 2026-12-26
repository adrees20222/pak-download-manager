use crate::error::PakError;
use ed25519_dalek::{Signature, Verifier, VerifyingKey};
use serde::{Deserialize, Serialize};

/// Purely declarative site rule (no executable JS/DEX).
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct DeclarativeSiteRule {
    pub domain: String,
    pub url_patterns: Vec<String>,
    pub mime_types: Vec<String>,
    pub preferred_conns: Option<usize>,
    pub requires_referer: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SignedRulesBundle {
    pub version: u64,
    pub expires_at_unix: i64,
    pub rules: Vec<DeclarativeSiteRule>,
}

/// Verifies a raw Ed25519 signature over arbitrary message bytes (e.g. signed OTA manifests).
pub fn verify_ed25519_raw(public_key_hex: &str, message: &[u8], signature_hex: &str) -> bool {
    let Ok(pk_bytes) = hex::decode(public_key_hex.trim()) else {
        return false;
    };
    let Ok(pk_arr): Result<[u8; 32], _> = pk_bytes.try_into() else {
        return false;
    };
    let Ok(verifying_key) = VerifyingKey::from_bytes(&pk_arr) else {
        return false;
    };
    let Ok(sig_bytes) = hex::decode(signature_hex.trim()) else {
        return false;
    };
    let Ok(sig_arr): Result<[u8; 64], _> = sig_bytes.try_into() else {
        return false;
    };
    let signature = Signature::from_bytes(&sig_arr);
    verifying_key.verify(message, &signature).is_ok()
}

/// Verifies an Ed25519-signed declarative rules bundle with anti-rollback & expiry checks.
pub fn verify_signed_rules(
    public_key_hex: &str,
    bundle_json: &str,
    signature_hex: &str,
    min_version: u64,
    now_unix: i64,
) -> Result<SignedRulesBundle, PakError> {
    let pk_bytes = hex::decode(public_key_hex.trim())
        .map_err(|_| PakError::InvalidUrl("Invalid Ed25519 public key hex".into()))?;
    let pk_arr: [u8; 32] = pk_bytes
        .try_into()
        .map_err(|_| PakError::InvalidUrl("Ed25519 public key must be 32 bytes".into()))?;
    let verifying_key = VerifyingKey::from_bytes(&pk_arr)
        .map_err(|_| PakError::InvalidUrl("Malformed Ed25519 public key".into()))?;

    let sig_bytes = hex::decode(signature_hex.trim())
        .map_err(|_| PakError::InvalidUrl("Invalid Ed25519 signature hex".into()))?;
    let sig_arr: [u8; 64] = sig_bytes
        .try_into()
        .map_err(|_| PakError::InvalidUrl("Ed25519 signature must be 64 bytes".into()))?;
    let signature = Signature::from_bytes(&sig_arr);

    verifying_key
        .verify(bundle_json.as_bytes(), &signature)
        .map_err(|_| PakError::InvalidUrl("Ed25519 rule signature verification failed".into()))?;

    let bundle: SignedRulesBundle = serde_json::from_str(bundle_json)?;
    if bundle.version < min_version {
        return Err(PakError::InvalidUrl("Rule bundle version rollback rejected".into()));
    }
    if bundle.expires_at_unix > 0 && now_unix > bundle.expires_at_unix {
        return Err(PakError::InvalidUrl("Rule bundle expired".into()));
    }
    Ok(bundle)
}

#[cfg(test)]
mod tests {
    use super::*;
    use ed25519_dalek::{Signer, SigningKey};

    #[test]
    fn verifies_valid_bundle_and_rejects_tampering() {
        let signing = SigningKey::from_bytes(&[7u8; 32]);
        let pub_hex = hex::encode(signing.verifying_key().to_bytes());
        let bundle = SignedRulesBundle {
            version: 5,
            expires_at_unix: 2_000_000_000,
            rules: vec![DeclarativeSiteRule {
                domain: "example.com".into(),
                url_patterns: vec!["*.mp4".into()],
                mime_types: vec!["video/mp4".into()],
                preferred_conns: Some(4),
                requires_referer: true,
            }],
        };
        let json = serde_json::to_string(&bundle).unwrap();
        let sig_hex = hex::encode(signing.sign(json.as_bytes()).to_bytes());

        let verified = verify_signed_rules(&pub_hex, &json, &sig_hex, 4, 1_700_000_000).unwrap();
        assert_eq!(verified.version, 5);

        // Tampered JSON must fail
        let tampered = json.replace("example.com", "evil.com");
        assert!(verify_signed_rules(&pub_hex, &tampered, &sig_hex, 4, 1_700_000_000).is_err());

        // Rollback version must fail
        assert!(verify_signed_rules(&pub_hex, &json, &sig_hex, 6, 1_700_000_000).is_err());
    }
}
