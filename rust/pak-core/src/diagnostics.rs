use serde::{Deserialize, Serialize};
use url::Url;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct DiagnosticEvent {
    pub ts_ms: i64,
    pub stage: String,
    pub detail: String,
}

const SENSITIVE_QUERY_KEYS: &[&str] = &[
    "token",
    "sig",
    "signature",
    "key",
    "auth",
    "expires",
    "hdnea",
    "session",
    "x-amz-signature",
    "x-amz-credential",
    "x-amz-security-token",
    "x-goog-signature",
    "x-goog-credential",
];

/// Strips sensitive query parameter values from URLs before logging/exporting.
pub fn redact_url(raw: &str) -> String {
    let Ok(mut parsed) = Url::parse(raw) else {
        return raw.to_string();
    };
    let pairs: Vec<(String, String)> = parsed
        .query_pairs()
        .map(|(k, v)| {
            let lower = k.to_ascii_lowercase();
            if SENSITIVE_QUERY_KEYS.iter().any(|s| lower.contains(s)) {
                (k.into_owned(), "REDACTED".to_string())
            } else {
                (k.into_owned(), v.into_owned())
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
    if matches!(lower.as_str(), "cookie" | "set-cookie" | "authorization" | "proxy-authorization") {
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
        let u = "https://cdn.example.com/v.mp4?id=42&token=secret123&X-Amz-Signature=deadbeef";
        let red = redact_url(u);
        assert!(red.contains("id=42"));
        assert!(!red.contains("secret123"));
        assert!(!red.contains("deadbeef"));
        assert_eq!(redact_header("Cookie", "sid=abc"), "[REDACTED]");
        assert_eq!(redact_header("Accept-Ranges", "bytes"), "bytes");
    }
}
