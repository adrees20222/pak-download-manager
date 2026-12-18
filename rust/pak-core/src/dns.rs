use crate::error::PakError;
use crate::security::validate_download_url;
use reqwest::Client;
use serde::Deserialize;
use std::net::IpAddr;

#[derive(Deserialize)]
struct DohAnswer {
    #[serde(rename = "type")]
    rr_type: u16,
    data: String,
}

#[derive(Deserialize)]
struct DohResponse {
    #[serde(rename = "Answer", default)]
    answer: Vec<DohAnswer>,
}

/// Resolves a hostname using DNS-over-HTTPS (Cloudflare `1.1.1.1` JSON API)
/// to bypass ISP DNS throttling or snooping.
pub async fn resolve_doh(client: &Client, host: &str) -> Result<Vec<IpAddr>, PakError> {
    let endpoint = format!(
        "https://1.1.1.1/dns-query?name={}&type=A",
        url::form_urlencoded::byte_serialize(host.as_bytes()).collect::<String>()
    );
    let resp = client
        .get(&endpoint)
        .header("Accept", "application/dns-json")
        .send()
        .await?;

    if !resp.status().is_success() {
        return Err(PakError::Http {
            status: resp.status().as_u16(),
            message: "DoH query failed".to_string(),
        });
    }

    let body = resp.bytes().await?;
    let parsed: DohResponse = serde_json::from_slice(&body)?;
    let mut ips = Vec::new();
    for ans in parsed.answer {
        if ans.rr_type == 1 || ans.rr_type == 28 {
            if let Ok(ip) = ans.data.parse::<IpAddr>() {
                ips.push(ip);
            }
        }
    }
    Ok(ips)
}

/// Validates and returns the host from a download URL for DoH resolution.
pub fn extract_host(raw_url: &str) -> Result<String, PakError> {
    let u = validate_download_url(raw_url)?;
    u.host_str()
        .map(str::to_string)
        .ok_or_else(|| PakError::InvalidUrl("Missing host".to_string()))
}
