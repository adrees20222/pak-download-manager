use serde::{Deserialize, Serialize};
use url::Url;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct DiagnosticEvent {
    pub ts_ms: i64,
    pub stage: String,
    pub detail: String,
}

/// Explicitly safe non-secret navigation query keys allowed in redacted URLs
/// ONLY when their values are short and non-opaque.
const SAFE_NAV_QUERY_KEYS: &[&str] = &[
    "v", "list", "index", "t", "page", "p", "lang", "hl", "tab", "sort", "category", "cat",
    "type", "id",
];

const SENSITIVE_QUERY_KEYS: &[&str] = &[
    "token",
    "sig",
    "signature",
    "key",
    "auth",
    "expires",
    "exp",
    "hdnea",
    "session",
    "sess",
    "sid",
    "se",
    "sp",
    "sv",
    "sr",
    "hmac",
    "hash",
    "policy",
    "x-amz-signature",
    "x-amz-credential",
    "x-amz-security-token",
    "x-goog-signature",
    "x-goog-credential",
];

fn looks_opaque_secret(v: &str) -> bool {
    let t = v.trim();
    if t.len() >= 24 {
        return true;
    }
    let has_alpha = t.bytes().any(|b| b.is_ascii_alphabetic());
    let has_digit = t.bytes().any(|b| b.is_ascii_digit());
    t.len() >= 18 && has_alpha && has_digit
}

/// Allowlist-first URL redactor for SQLite persistence, WAL, diagnostics, and logs.
/// - Strips embedded credentials (`user:pass@`).
/// - Masks high-entropy path segments (>= 36 chars).
/// - Keeps ONLY allowlisted non-secret navigation params with short non-opaque values;
///   all other query parameter values are replaced with `REDACTED` so arbitrary
///   site-specific token names can never persist in plaintext.
pub fn redact_url(raw: &str) -> String {
    let Ok(mut parsed) = Url::parse(raw.trim()) else {
        return "[redacted]".to_string();
    };
    let _ = parsed.set_username("");
    let _ = parsed.set_password(None);

    let segs: Vec<String> = parsed
        .path_segments()
        .map(|it| {
            it.map(|s| {
                if s.len() >= 36 && s.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'~' | b'.' | b'%')) {
                    "[redacted]".to_string()
                } else {
                    s.to_string()
                }
            })
            .collect()
        })
        .unwrap_or_default();
    if !segs.is_empty() {
        let new_path = format!("/{}", segs.join("/"));
        parsed.set_path(&new_path);
    }

    let pairs: Vec<(String, String)> = parsed
        .query_pairs()
        .map(|(k, v)| {
            let lower = k.to_ascii_lowercase();
            let explicitly_secret = SENSITIVE_QUERY_KEYS
                .iter()
                .any(|s| lower == *s || lower.contains(s));
            let safe_nav = SAFE_NAV_QUERY_KEYS.contains(&lower.as_str());
            if safe_nav && !explicitly_secret && !looks_opaque_secret(&v) {
                (k.into_owned(), v.into_owned())
            } else {
                (k.into_owned(), "REDACTED".to_string())
            }
        })
        .collect();

    if !pairs.is_empty() {
        let mut qp = parsed.query_pairs_mut();
        qp.clear();
        for (k, v) in pairs {
            qp.append_pair(&k, &v);
        }
    }
    parsed.to_string()
}

pub fn redact_header(name: &str, value: &str) -> String {
    let lower = name.to_ascii_lowercase();
    if matches!(
        lower.as_str(),
        "cookie" | "set-cookie" | "authorization" | "proxy-authorization" | "x-auth-token" | "x-api-key"
    ) {
        "[REDACTED]".to_string()
    } else {
        value.to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redacts_sensitive_query_and_headers() {
        let u = "https://user:pass@cdn.example.com/v.mp4?id=42&token=secret123&X-Amz-Signature=deadbeef&custom_site_param=canary_secret_999";
        let red = redact_url(u);
        assert!(red.contains("id=42"));
        assert!(!red.contains("user:pass"));
        assert!(!red.contains("secret123"));
        assert!(!red.contains("deadbeef"));
        assert!(!red.contains("canary_secret_999"));
        assert_eq!(redact_header("Cookie", "sid=abc"), "[REDACTED]");
        assert_eq!(redact_header("X-API-Key", "k123"), "[REDACTED]");
        assert_eq!(redact_header("Accept-Ranges", "bytes"), "bytes");
    }
}
