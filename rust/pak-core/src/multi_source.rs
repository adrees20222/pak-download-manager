use crate::engine::{build_http_client_with_proxy, probe_url, DownloadConfig};
use crate::error::PakError;
use crate::identity::DownloadIdentity;

/// Experimental: validates multiple HTTP mirror URLs share the exact same `DownloadIdentity`.
pub async fn validate_verified_mirrors(
    mirror_urls: &[String],
    proxy_url: Option<&str>,
) -> Result<(DownloadIdentity, Vec<String>), PakError> {
    if mirror_urls.is_empty() {
        return Err(PakError::InvalidUrl("No mirror URLs provided".into()));
    }
    let client = build_http_client_with_proxy(20, proxy_url)?;
    let mut base_identity: Option<DownloadIdentity> = None;
    let mut verified = Vec::new();

    for raw in mirror_urls {
        let mut cfg = DownloadConfig::default();
        cfg.url = raw.clone();
        cfg.proxy_url = proxy_url.map(str::to_string);
        if let Ok(probe) = probe_url(&client, &cfg).await {
            if !probe.resumable {
                continue;
            }
            match &base_identity {
                None => {
                    base_identity = Some(DownloadIdentity::from_probe(raw, &probe));
                    verified.push(raw.clone());
                }
                Some(id) => {
                    if id.validate_resume(&probe).is_ok() {
                        verified.push(raw.clone());
                    }
                }
            }
        }
    }

    let id = base_identity.ok_or_else(|| PakError::InvalidUrl("No valid resumable mirror".into()))?;
    Ok((id, verified))
}
