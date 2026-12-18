//! Native Messaging host for Chromium/Firefox browser extensions.
//! Reads 4-byte little-endian length-prefixed JSON from stdin, forwards to
//! Pak Download Manager's token-protected localhost IPC socket, and replies on stdout.

use serde::{Deserialize, Serialize};
use std::io::{self, Read, Write};
use std::net::TcpStream;
use std::path::PathBuf;
use std::time::Duration;

const MAX_MESSAGE_BYTES: u32 = 1024 * 1024; // 1 MiB browser Native Messaging limit
const IPC_PORT: u16 = 41788;

#[derive(Deserialize, Serialize)]
struct HostResponse {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

fn token_path() -> Option<PathBuf> {
    #[cfg(windows)]
    {
        std::env::var_os("APPDATA")
            .map(|d| PathBuf::from(d).join("pak_download_manager").join("ipc_token"))
    }
    #[cfg(not(windows))]
    {
        std::env::var_os("HOME").map(|h| {
            PathBuf::from(h)
                .join(".local")
                .join("share")
                .join("pak_download_manager")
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

fn forward_to_app(payload: &[u8]) -> HostResponse {
    let token = read_token();
    if token.is_empty() {
        return HostResponse {
            ok: false,
            error: Some("Pak Download Manager is not initialized yet.".to_string()),
        };
    }

    let Ok(mut stream) = TcpStream::connect(("127.0.0.1", IPC_PORT)) else {
        return HostResponse {
            ok: false,
            error: Some("Pak Download Manager is not running.".to_string()),
        };
    };

    let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));

    let header = format!(
        "POST /capture HTTP/1.1\r\nHost: 127.0.0.1:{IPC_PORT}\r\nX-Pak-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        payload.len()
    );

    if stream.write_all(header.as_bytes()).is_err() || stream.write_all(payload).is_err() {
        return HostResponse {
            ok: false,
            error: Some("Failed to send message to Pak Download Manager.".to_string()),
        };
    }

    let mut resp = String::new();
    let _ = stream.read_to_string(&mut resp);
    if resp.contains("200 OK") {
        HostResponse {
            ok: true,
            error: None,
        }
    } else {
        HostResponse {
            ok: false,
            error: Some("Pak Download Manager rejected the request.".to_string()),
        }
    }
}

fn write_native_message(resp: &HostResponse) {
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
            write_native_message(&HostResponse {
                ok: false,
                error: Some("Message size out of bounds.".to_string()),
            });
            break;
        }

        let mut body = vec![0u8; len as usize];
        if stdin.read_exact(&mut body).is_err() {
            break;
        }

        let resp = forward_to_app(&body);
        write_native_message(&resp);
    }
}
