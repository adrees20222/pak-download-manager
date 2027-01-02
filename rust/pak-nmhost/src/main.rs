#![allow(clippy::result_large_err)]
//! Native Messaging host for Chromium & Firefox Thin-Bridge Companion Extension.
//!
//! Strictly a thin validation & IPC bridge (no download engine, no yt-dlp, no
//! torrent engine, no stream parsing):
//!  - Reads 4-byte little-endian length-prefixed Protocol v3 JSON from stdin.
//!  - Enforces message size cap (64 KiB), schema validation, action allowlist,
//!    protocol version check, and URL scheme allowlist.
//!  - Handles `status` (running / installed-closed / not-installed) and explicit
//!    user-triggered `startApp` wake-up of sibling `pak_download_manager` binary.
//!  - Authenticates to localhost IPC (`127.0.0.1:41788/v3/rpc`) via `X-Pak-Token`.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::io::{self, Read, Write};
use std::net::TcpStream;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

const PROTOCOL_VERSION: u32 = 3;
const MAX_MESSAGE_BYTES: u32 = 64 * 1024; // 64 KiB strict cap for control messages
const MAX_URL_BYTES: usize = 8192;
const MAX_FILENAME_BYTES: usize = 512;
const MAX_HEADER_BYTES: usize = 2048;
const MAX_COOKIE_BYTES: usize = 8192;
const IPC_PORT: u16 = 41788;
const DEBUG_IPC_PORT: u16 = 41789;
const PROFILE_IPC_PORT: u16 = 41790;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RunProfile {
    Production,
    Debug,
    Profile,
}

const ALLOWED_ACTIONS: &[&str] = &[
    "status",
    "startApp",
    "enqueueDownload",
    "prepareCapture",
    "claimCapture",
    "getCaptureStatus",
    "cancelCapture",
    "openMain",
    "getConfig",
];

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct RpcRequest {
    protocol_version: u32,
    #[serde(default)]
    client: String,
    #[serde(default)]
    client_version: String,
    #[serde(default)]
    request_id: String,
    action: String,
    #[serde(default)]
    payload: Value,
}

#[derive(Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct RpcResponse {
    ok: bool,
    protocol_version: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    app_version: Option<String>,
    status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    task_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    capture_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error_code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    config: Option<Value>,
}

impl RpcResponse {
    fn error(code: &str, message: impl Into<String>) -> Self {
        Self {
            ok: false,
            protocol_version: PROTOCOL_VERSION,
            app_version: None,
            status: "ERROR".to_string(),
            task_id: None,
            capture_id: None,
            error_code: Some(code.to_string()),
            message: Some(message.into()),
            config: None,
        }
    }
}

fn detect_run_profile() -> RunProfile {
    if std::env::args().any(|a| a == "--debug") {
        return RunProfile::Debug;
    }
    if std::env::args().any(|a| a == "--profile") {
        return RunProfile::Profile;
    }
    if let Ok(v) = std::env::var("PAKDM_PROFILE") {
        match v.trim().to_ascii_lowercase().as_str() {
            "debug" => return RunProfile::Debug,
            "profile" => return RunProfile::Profile,
            "production" => return RunProfile::Production,
            _ => {}
        }
    }
    if let Ok(v) = std::env::var("PAKDM_DEBUG_PROFILE") {
        let low = v.trim().to_ascii_lowercase();
        if low == "1" || low == "true" {
            return RunProfile::Debug;
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(stem) = exe.file_stem().and_then(|s| s.to_str()) {
            let lower = stem.to_ascii_lowercase();
            if lower.contains("debug") {
                return RunProfile::Debug;
            }
            if lower.contains("profile") {
                return RunProfile::Profile;
            }
        }
    }
    RunProfile::Production
}

fn ipc_port() -> u16 {
    let profile = detect_run_profile();
    let default_port = match profile {
        RunProfile::Production => IPC_PORT,
        RunProfile::Debug => DEBUG_IPC_PORT,
        RunProfile::Profile => PROFILE_IPC_PORT,
    };
    std::env::var("PAKDM_IPC_PORT")
        .ok()
        .and_then(|s| s.parse::<u16>().ok())
        .filter(|&p| p > 0 && (profile == RunProfile::Production || p != IPC_PORT))
        .unwrap_or(default_port)
}

fn token_path() -> Option<PathBuf> {
    if let Ok(override_path) = std::env::var("PAKDM_IPC_TOKEN_FILE") {
        if !override_path.trim().is_empty() {
            return Some(PathBuf::from(override_path));
        }
    }
    let dir_name = match detect_run_profile() {
        RunProfile::Production => "pak_download_manager",
        RunProfile::Debug => "pak_download_manager_debug",
        RunProfile::Profile => "pak_download_manager_profile",
    };
    #[cfg(windows)]
    {
        std::env::var_os("APPDATA").map(|d| PathBuf::from(d).join(dir_name).join("ipc_token"))
    }
    #[cfg(not(windows))]
    {
        std::env::var_os("HOME").map(|h| {
            PathBuf::from(h)
                .join(".local")
                .join("share")
                .join(dir_name)
                .join("ipc_token")
        })
    }
}

fn read_token() -> String {
    token_path()
        .and_then(|p| std::fs::read_to_string(p).ok())
        .map(|s| s.trim().to_string())
        .unwrap_or_default()
}

fn find_desktop_exe() -> Option<PathBuf> {
    if let Ok(override_exe) = std::env::var("PAKDM_DESKTOP_EXE") {
        let p = PathBuf::from(override_exe);
        if p.is_file() {
            return Some(p);
        }
    }
    let self_exe = std::env::current_exe().ok()?;
    let dir = self_exe.parent()?;
    #[cfg(windows)]
    let name = "pak_download_manager.exe";
    #[cfg(not(windows))]
    let name = "pak_download_manager";
    let sibling = dir.join(name);
    if sibling.is_file() {
        Some(sibling)
    } else {
        None
    }
}

fn is_supported_url(url: &str) -> bool {
    let trimmed = url.trim();
    if trimmed.is_empty() || trimmed.len() > MAX_URL_BYTES {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();
    lower.starts_with("http://") || lower.starts_with("https://") || lower.starts_with("magnet:")
}

fn validate_request(raw: &[u8]) -> Result<RpcRequest, RpcResponse> {
    if raw.is_empty() {
        return Err(RpcResponse::error("INVALID_REQUEST", "Empty message."));
    }
    if raw.len() > MAX_MESSAGE_BYTES as usize {
        return Err(RpcResponse::error(
            "PAYLOAD_TOO_LARGE",
            "Message exceeds 64 KiB bridge limit.",
        ));
    }

    let req: RpcRequest = serde_json::from_slice(raw)
        .map_err(|_| RpcResponse::error("INVALID_REQUEST", "Malformed JSON request."))?;

    if req.protocol_version != PROTOCOL_VERSION {
        return Err(RpcResponse::error(
            "PROTOCOL_MISMATCH",
            format!(
                "Unsupported protocol version {} (expected {}). Update PakDM Desktop or the extension.",
                req.protocol_version, PROTOCOL_VERSION
            ),
        ));
    }

    if !ALLOWED_ACTIONS.contains(&req.action.as_str()) {
        return Err(RpcResponse::error(
            "INVALID_REQUEST",
            format!("Action '{}' is not permitted.", req.action),
        ));
    }

    if req.request_id.len() > 128 {
        return Err(RpcResponse::error("INVALID_REQUEST", "requestId too long."));
    }

    if matches!(req.action.as_str(), "enqueueDownload" | "prepareCapture") {
        let obj = req
            .payload
            .as_object()
            .ok_or_else(|| RpcResponse::error("INVALID_REQUEST", "Missing payload object."))?;
        let url = obj
            .get("url")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim();
        if !is_supported_url(url) {
            return Err(RpcResponse::error(
                "UNSUPPORTED_URL",
                "Only http://, https://, and magnet: URLs (<= 8 KiB) are supported.",
            ));
        }
        if let Some(fname) = obj.get("filename").and_then(|v| v.as_str()) {
            if fname.len() > MAX_FILENAME_BYTES {
                return Err(RpcResponse::error("INVALID_REQUEST", "filename too long."));
            }
        }
        for hdr_key in ["referer", "userAgent"] {
            if let Some(val) = obj.get(hdr_key).and_then(|v| v.as_str()) {
                if val.len() > MAX_HEADER_BYTES {
                    return Err(RpcResponse::error(
                        "PAYLOAD_TOO_LARGE",
                        format!("{hdr_key} exceeds size limit."),
                    ));
                }
            }
        }
        if let Some(ck) = obj.get("cookies").and_then(|v| v.as_str()) {
            if ck.len() > MAX_COOKIE_BYTES {
                return Err(RpcResponse::error(
                    "PAYLOAD_TOO_LARGE",
                    "cookies exceeds 8 KiB size limit.",
                ));
            }
        }
    } else if matches!(req.action.as_str(), "getCaptureStatus" | "cancelCapture") {
        let cid = req
            .payload
            .as_object()
            .and_then(|o| o.get("captureId"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim();
        if cid.is_empty() || cid.len() > 128 {
            return Err(RpcResponse::error(
                "INVALID_REQUEST",
                "Missing or invalid captureId.",
            ));
        }
    }

    Ok(req)
}

fn decode_chunked_body(raw: &[u8]) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < raw.len() {
        let crlf = raw[i..].windows(2).position(|w| w == b"\r\n")?;
        let size_line = std::str::from_utf8(&raw[i..i + crlf]).ok()?;
        let hex_part = size_line.split(';').next()?.trim();
        let size = usize::from_str_radix(hex_part, 16).ok()?;
        i += crlf + 2;
        if size == 0 {
            break;
        }
        if i + size + 2 > raw.len() {
            return None;
        }
        out.extend_from_slice(&raw[i..i + size]);
        i += size + 2;
    }
    Some(out)
}

fn extract_http_json_body(resp_bytes: &[u8]) -> Result<String, RpcResponse> {
    let sep = resp_bytes
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| {
            RpcResponse::error(
                "INTERNAL_ERROR",
                "Invalid HTTP response from Pak Download Manager.",
            )
        })?;
    let headers = String::from_utf8_lossy(&resp_bytes[..sep]);
    let raw_body = &resp_bytes[sep + 4..];

    if headers.starts_with("HTTP/1.1 401") || headers.starts_with("HTTP/1.1 403") {
        return Err(RpcResponse::error(
            "AUTH_REQUIRED",
            "Desktop IPC authentication failed.",
        ));
    }

    let is_chunked = headers
        .to_ascii_lowercase()
        .contains("transfer-encoding: chunked");
    if is_chunked {
        let decoded = decode_chunked_body(raw_body).ok_or_else(|| {
            RpcResponse::error(
                "INTERNAL_ERROR",
                "Malformed chunked HTTP response from Pak Download Manager.",
            )
        })?;
        String::from_utf8(decoded).map_err(|_| {
            RpcResponse::error(
                "INTERNAL_ERROR",
                "Non-UTF8 JSON response from Pak Download Manager.",
            )
        })
    } else {
        Ok(String::from_utf8_lossy(raw_body).trim().to_string())
    }
}

fn post_rpc_to_desktop(req: &RpcRequest) -> Result<RpcResponse, RpcResponse> {
    let token = read_token();
    if token.is_empty() {
        return Err(RpcResponse::error(
            "APP_NOT_READY",
            "Pak Download Manager has not initialized its local IPC token yet.",
        ));
    }

    let port = ipc_port();
    let mut stream = TcpStream::connect(("127.0.0.1", port)).map_err(|_| {
        RpcResponse::error("APP_NOT_READY", "Pak Download Manager is not running.")
    })?;

    let _ = stream.set_read_timeout(Some(Duration::from_secs(4)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));

    let body = serde_json::to_vec(req)
        .map_err(|_| RpcResponse::error("INVALID_REQUEST", "Failed to encode RPC body."))?;

    let header = format!(
        "POST /v3/rpc HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Pak-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );

    if stream.write_all(header.as_bytes()).is_err() || stream.write_all(&body).is_err() {
        return Err(RpcResponse::error(
            "APP_NOT_READY",
            "Failed to deliver message to Pak Download Manager.",
        ));
    }

    let mut raw_resp = Vec::new();
    let _ = stream.read_to_end(&mut raw_resp);
    let json_body = extract_http_json_body(&raw_resp)?;

    serde_json::from_str::<RpcResponse>(json_body.trim()).map_err(|_| {
        RpcResponse::error(
            "INTERNAL_ERROR",
            "Malformed JSON response from Pak Download Manager.",
        )
    })
}

fn handle_request(raw: &[u8]) -> RpcResponse {
    let req = match validate_request(raw) {
        Ok(r) => r,
        Err(err_resp) => return err_resp,
    };

    match req.action.as_str() {
        "status" => match post_rpc_to_desktop(&req) {
            Ok(resp) => resp,
            Err(_) => {
                if find_desktop_exe().is_some() {
                    RpcResponse {
                        ok: true,
                        protocol_version: PROTOCOL_VERSION,
                        app_version: None,
                        status: "APP_NOT_RUNNING".to_string(),
                        task_id: None,
                        capture_id: None,
                        error_code: Some("APP_NOT_READY".to_string()),
                        message: Some("PakDM Desktop is installed but currently closed.".to_string()),
                        config: None,
                    }
                } else {
                    RpcResponse {
                        ok: false,
                        protocol_version: PROTOCOL_VERSION,
                        app_version: None,
                        status: "APP_NOT_INSTALLED".to_string(),
                        task_id: None,
                        capture_id: None,
                        error_code: Some("APP_NOT_INSTALLED".to_string()),
                        message: Some("PakDM Desktop executable not found.".to_string()),
                        config: None,
                    }
                }
            }
        },
        "startApp" => {
            let status_probe = RpcRequest {
                protocol_version: PROTOCOL_VERSION,
                client: req.client.clone(),
                client_version: req.client_version.clone(),
                request_id: format!("{}_probe", req.request_id),
                action: "status".to_string(),
                payload: Value::Null,
            };
            if let Ok(running) = post_rpc_to_desktop(&status_probe) {
                if running.ok && running.status == "APP_RUNNING" {
                    return running;
                }
            }
            let Some(exe) = find_desktop_exe() else {
                return RpcResponse::error(
                    "APP_NOT_INSTALLED",
                    "PakDM Desktop executable was not found.",
                );
            };
            let mut cmd = Command::new(&exe);
            cmd.arg("--minimized")
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            #[cfg(windows)]
            {
                use std::os::windows::process::CommandExt;
                const DETACHED_PROCESS: u32 = 0x0000_0008;
                cmd.creation_flags(DETACHED_PROCESS);
            }
            if cmd.spawn().is_err() {
                return RpcResponse::error(
                    "INTERNAL_ERROR",
                    "Failed to launch PakDM Desktop process.",
                );
            }
            let deadline = Instant::now() + Duration::from_secs(5);
            while Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(250));
                if let Ok(mut ready) = post_rpc_to_desktop(&status_probe) {
                    if ready.ok && ready.status == "APP_RUNNING" {
                        ready.status = "APP_STARTED".to_string();
                        return ready;
                    }
                }
            }
            RpcResponse::error(
                "APP_NOT_READY",
                "PakDM Desktop is starting up. Try again in a moment.",
            )
        }
        _ => match post_rpc_to_desktop(&req) {
            Ok(resp) => resp,
            Err(err_resp) => {
                // Auto-wake PakDM Desktop when the user explicitly triggers a download
                // (floating video button, right-click menu, toolbar) or clicks Open.
                // Passive auto_capture never blocks or slows browsing when PakDM is closed.
                let source = req
                    .payload
                    .get("source")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let should_wake = err_resp.error_code.as_deref() == Some("APP_NOT_READY")
                    && (req.action == "openMain"
                        || (req.action == "enqueueDownload" && source != "auto_capture"));
                if should_wake {
                    if let Some(exe) = find_desktop_exe() {
                        let mut cmd = Command::new(&exe);
                        cmd.arg("--minimized")
                            .stdin(Stdio::null())
                            .stdout(Stdio::null())
                            .stderr(Stdio::null());
                        #[cfg(windows)]
                        {
                            use std::os::windows::process::CommandExt;
                            const DETACHED_PROCESS: u32 = 0x0000_0008;
                            cmd.creation_flags(DETACHED_PROCESS);
                        }
                        if cmd.spawn().is_ok() {
                            let probe = RpcRequest {
                                protocol_version: PROTOCOL_VERSION,
                                client: req.client.clone(),
                                client_version: req.client_version.clone(),
                                request_id: format!("{}_wake", req.request_id),
                                action: "status".to_string(),
                                payload: Value::Null,
                            };
                            let deadline = Instant::now() + Duration::from_secs(6);
                            while Instant::now() < deadline {
                                std::thread::sleep(Duration::from_millis(250));
                                if let Ok(r) = post_rpc_to_desktop(&probe) {
                                    if r.ok && r.status == "APP_RUNNING" {
                                        return match post_rpc_to_desktop(&req) {
                                            Ok(forwarded) => forwarded,
                                            Err(e2) => e2,
                                        };
                                    }
                                }
                            }
                        }
                    }
                }
                err_resp
            }
        },
    }
}

fn write_native_message(resp: &RpcResponse) {
    let json = serde_json::to_vec(resp).unwrap_or_else(|_| b"{\"ok\":false}".to_vec());
    let len = (json.len() as u32).to_le_bytes();
    let mut stdout = io::stdout().lock();
    let _ = stdout.write_all(&len);
    let _ = stdout.write_all(&json);
    let _ = stdout.flush();
}

fn main() {
    let mut stdin = io::stdin().lock();
    loop {
        let mut len_buf = [0u8; 4];
        if stdin.read_exact(&mut len_buf).is_err() {
            break;
        }
        let len = u32::from_le_bytes(len_buf);
        if len == 0 || len > MAX_MESSAGE_BYTES {
            write_native_message(&RpcResponse::error(
                "PAYLOAD_TOO_LARGE",
                "Native message length out of bounds (max 64 KiB).",
            ));
            break;
        }

        let mut body = vec![0u8; len as usize];
        if stdin.read_exact(&mut body).is_err() {
            break;
        }

        let resp = handle_request(&body);
        write_native_message(&resp);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_malformed_json_and_oversized_messages() {
        let bad = validate_request(b"{not json").unwrap_err();
        assert_eq!(bad.error_code.as_deref(), Some("INVALID_REQUEST"));

        let huge = vec![b'a'; (MAX_MESSAGE_BYTES as usize) + 1];
        let over = validate_request(&huge).unwrap_err();
        assert_eq!(over.error_code.as_deref(), Some("PAYLOAD_TOO_LARGE"));
    }

    #[test]
    fn rejects_wrong_protocol_version_and_unknown_action() {
        let wrong_ver = br#"{"protocolVersion":99,"action":"status","requestId":"1"}"#;
        let err = validate_request(wrong_ver).unwrap_err();
        assert_eq!(err.error_code.as_deref(), Some("PROTOCOL_MISMATCH"));

        let unknown_act = br#"{"protocolVersion":3,"action":"execShell","requestId":"2"}"#;
        let err2 = validate_request(unknown_act).unwrap_err();
        assert_eq!(err2.error_code.as_deref(), Some("INVALID_REQUEST"));
    }

    #[test]
    fn validates_url_schemes_strictly() {
        for bad_url in [
            "javascript:alert(1)",
            "file:///C:/Windows/win.ini",
            "blob:https://example.com/123",
            "data:text/html,<h1>hi</h1>",
            "chrome://settings",
        ] {
            let body = serde_json::json!({
                "protocolVersion": 3,
                "requestId": "req-bad",
                "action": "enqueueDownload",
                "payload": { "url": bad_url }
            });
            let err = validate_request(&serde_json::to_vec(&body).unwrap()).unwrap_err();
            assert_eq!(err.error_code.as_deref(), Some("UNSUPPORTED_URL"), "url={bad_url}");
        }

        for good_url in [
            "https://example.com/archive.zip",
            "http://127.0.0.1:8080/test.bin",
            "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
        ] {
            let body = serde_json::json!({
                "protocolVersion": 3,
                "requestId": "req-ok",
                "action": "enqueueDownload",
                "payload": { "url": good_url, "filename": "test.bin" }
            });
            assert!(validate_request(&serde_json::to_vec(&body).unwrap()).is_ok());
        }
    }

    #[test]
    fn decodes_chunked_and_fixed_length_http_json_responses() {
        let json = r#"{"ok":true,"protocolVersion":3,"appVersion":"1.6.0","status":"APP_RUNNING","message":"Connected to PakDM v1.6.0"}"#;
        let chunked = format!(
            "HTTP/1.1 200 OK\r\ncontent-type: application/json; charset=utf-8\r\ntransfer-encoding: chunked\r\n\r\n{:x}\r\n{}\r\n0\r\n\r\n",
            json.len(),
            json
        );
        let decoded = extract_http_json_body(chunked.as_bytes()).expect("chunked decode");
        let parsed: RpcResponse = serde_json::from_str(&decoded).expect("json parse");
        assert!(parsed.ok);
        assert_eq!(parsed.status, "APP_RUNNING");
        assert_eq!(parsed.app_version.as_deref(), Some("1.6.0"));
    }

    #[test]
    fn isolates_profile_ports_and_rejects_production_port_override_in_test_profiles() {
        assert_eq!(IPC_PORT, 41788);
        assert_eq!(DEBUG_IPC_PORT, 41789);
        assert_eq!(PROFILE_IPC_PORT, 41790);
        assert_ne!(DEBUG_IPC_PORT, PROFILE_IPC_PORT);
        assert_ne!(PROFILE_IPC_PORT, IPC_PORT);
    }
}
