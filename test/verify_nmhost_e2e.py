#!/usr/bin/env python3
"""
Portable End-to-End Verification for PakDM Native Messaging Host (`pak-nmhost`).
Validates Protocol v3 framing, authentication, deduplication, scheme allowlist,
size limits, closed/missing desktop states, capture status polling, and isolated
debug profile (`--debug`) routing.
"""
import json
import os
import platform
import struct
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def resolve_nmhost() -> Path:
    exe = "pak-nmhost.exe" if platform.system() == "Windows" else "pak-nmhost"
    candidates = [
        ROOT / "rust" / "target" / "debug" / exe,
    ]
    for c in candidates:
        if c.is_file():
            return c
    raise FileNotFoundError(
        f"pak-nmhost binary not found in {candidates}. Run `cargo build --manifest-path rust/Cargo.toml -p pak-nmhost` first."
    )


def call_nmhost(nmhost: Path, messages, env, extra_args=()):
    proc = subprocess.Popen(
        [str(nmhost), *extra_args],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
    )
    out_resps = []
    for raw in messages:
        data = raw if isinstance(raw, bytes) else json.dumps(raw).encode("utf-8")
        try:
            proc.stdin.write(struct.pack("<I", len(data)) + data)
            proc.stdin.flush()
        except (BrokenPipeError, OSError):
            break
    try:
        proc.stdin.close()
    except OSError:
        pass

    while True:
        hdr = proc.stdout.read(4)
        if len(hdr) < 4:
            break
        n = struct.unpack("<I", hdr)[0]
        payload = proc.stdout.read(n)
        out_resps.append(json.loads(payload.decode("utf-8")))
    proc.wait(timeout=15)
    return out_resps


def main():
    nmhost = resolve_nmhost()
    token = "f" * 64
    seen_reqs = {}

    class MockIpc(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def do_POST(self):
            if self.headers.get("X-Pak-Token") != token:
                self.send_response(401)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            length = int(self.headers.get("Content-Length", "0"))
            body = json.loads(self.rfile.read(length).decode("utf-8"))
            action = body.get("action")
            rid = body.get("requestId", "")
            payload = body.get("payload") or {}
            if action == "status":
                resp = {
                    "ok": True,
                    "protocolVersion": 3,
                    "appVersion": "1.6.2-debug",
                    "status": "APP_RUNNING",
                }
            elif action == "cancelCapture":
                resp = {"ok": True, "protocolVersion": 3, "status": "EXPIRED"}
            elif action == "getCaptureStatus":
                cid = payload.get("captureId", "")
                resp = {
                    "ok": True,
                    "protocolVersion": 3,
                    "status": "COMMITTED" if cid == "cap-ok" else "DISMISSED",
                    "taskId": "42" if cid == "cap-ok" else None,
                }
            elif action == "enqueueDownload":
                if rid in seen_reqs:
                    resp = {
                        "ok": True,
                        "protocolVersion": 3,
                        "status": "DUPLICATE_REQUEST",
                        "taskId": seen_reqs[rid],
                        "errorCode": "DUPLICATE_REQUEST",
                    }
                else:
                    tid = str(len(seen_reqs) + 1)
                    seen_reqs[rid] = tid
                    resp = {
                        "ok": True,
                        "protocolVersion": 3,
                        "appVersion": "1.6.2-debug",
                        "status": "TASK_ACCEPTED",
                        "taskId": tid,
                    }
            else:
                resp = {
                    "ok": False,
                    "protocolVersion": 3,
                    "status": "ERROR",
                    "errorCode": "INVALID_REQUEST",
                }
            raw = json.dumps(resp).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

    server = ThreadingHTTPServer(("127.0.0.1", 0), MockIpc)
    port = server.server_address[1]
    threading.Thread(target=server.serve_forever, daemon=True).start()

    try:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            tok_file = tmp_path / "ipc_token"
            tok_file.write_text(token, encoding="utf-8")
            exe_name = (
                "pak_download_manager.exe"
                if platform.system() == "Windows"
                else "pak_download_manager"
            )
            fake_exe = tmp_path / exe_name
            fake_exe.write_bytes(b"stub")

            env_running = os.environ.copy()
            env_running["PAKDM_IPC_PORT"] = str(port)
            env_running["PAKDM_IPC_TOKEN_FILE"] = str(tok_file)
            env_running["PAKDM_DESKTOP_EXE"] = str(fake_exe)

            # 1. Running IPC: status, enqueue, dedup, getCaptureStatus, scheme check, protocol mismatch, malformed JSON
            resps = call_nmhost(
                nmhost,
                [
                    {"protocolVersion": 3, "requestId": "s1", "action": "status"},
                    {
                        "protocolVersion": 3,
                        "requestId": "d1",
                        "action": "enqueueDownload",
                        "payload": {"url": "https://example.com/a.zip", "source": "auto_capture"},
                    },
                    {
                        "protocolVersion": 3,
                        "requestId": "d1",
                        "action": "enqueueDownload",
                        "payload": {"url": "https://example.com/a.zip", "source": "auto_capture"},
                    },
                    {
                        "protocolVersion": 3,
                        "requestId": "cap1",
                        "action": "getCaptureStatus",
                        "payload": {"captureId": "cap-ok"},
                    },
                    {
                        "protocolVersion": 3,
                        "requestId": "bad1",
                        "action": "enqueueDownload",
                        "payload": {"url": "javascript:alert(1)"},
                    },
                    {"protocolVersion": 99, "requestId": "bad2", "action": "status"},
                    b"{malformed",
                    {"protocolVersion":3, "requestId":"expire1","action":"cancelCapture",
                     "payload":{"captureId":"cap-expired","reason":"EXTENSION_TIMEOUT"}},
                ],
                env_running,
            )

            assert resps[0]["status"] == "APP_RUNNING", resps[0]
            assert resps[1]["status"] == "TASK_ACCEPTED" and resps[1]["taskId"] == "1", resps[1]
            assert resps[2]["status"] == "DUPLICATE_REQUEST" and resps[2]["taskId"] == "1", resps[2]
            assert resps[3]["status"] == "COMMITTED" and resps[3]["taskId"] == "42", resps[3]
            assert resps[4]["errorCode"] == "UNSUPPORTED_URL", resps[4]
            assert resps[5]["errorCode"] == "PROTOCOL_MISMATCH", resps[5]
            assert resps[6]["errorCode"] == "INVALID_REQUEST", resps[6]
            assert resps[7]["status"] == "EXPIRED", resps[7]
            print("[PASS] Running IPC: status, TASK_ACCEPTED, DUPLICATE_REQUEST, getCaptureStatus, UNSUPPORTED_URL, PROTOCOL_MISMATCH, INVALID_REQUEST")

            # 2. Oversized > 64 KiB rejected
            big = b'{"protocolVersion":3,"action":"status","pad":"' + (b"x" * 70000) + b'"}'
            big_resp = call_nmhost(nmhost, [big], env_running)
            assert big_resp[0]["errorCode"] == "PAYLOAD_TOO_LARGE", big_resp
            print("[PASS] Oversized (>64 KiB) native message rejected cleanly")

            # 3. Wrong X-Pak-Token -> AUTH_REQUIRED
            bad_tok = tmp_path / "bad_token"
            bad_tok.write_text("0" * 64, encoding="utf-8")
            env_bad_tok = env_running.copy()
            env_bad_tok["PAKDM_IPC_TOKEN_FILE"] = str(bad_tok)
            auth_resp = call_nmhost(
                nmhost,
                [
                    {
                        "protocolVersion": 3,
                        "requestId": "a1",
                        "action": "enqueueDownload",
                        "payload": {"url": "https://example.com/b.zip"},
                    }
                ],
                env_bad_tok,
            )
            assert auth_resp[0]["errorCode"] == "AUTH_REQUIRED", auth_resp
            print("[PASS] Wrong X-Pak-Token rejected with AUTH_REQUIRED")

            # 4. Closed app (unbound port) + installed exe -> APP_NOT_RUNNING
            env_closed = env_running.copy()
            env_closed["PAKDM_IPC_PORT"] = "49111"
            closed_resp = call_nmhost(
                nmhost,
                [{"protocolVersion": 3, "requestId": "c1", "action": "status"}],
                env_closed,
            )
            assert closed_resp[0]["status"] == "APP_NOT_RUNNING", closed_resp
            print("[PASS] Installed-but-closed status returns APP_NOT_RUNNING")

            # 5. Not installed (exe missing) -> APP_NOT_INSTALLED
            env_missing = env_closed.copy()
            env_missing["PAKDM_DESKTOP_EXE"] = str(tmp_path / "does_not_exist")
            miss_resp = call_nmhost(
                nmhost,
                [{"protocolVersion": 3, "requestId": "m1", "action": "status"}],
                env_missing,
            )
            assert miss_resp[0]["status"] == "APP_NOT_INSTALLED", miss_resp
            print("[PASS] Missing desktop exe returns APP_NOT_INSTALLED")

            # 6. Debug flag (--debug) still works with isolated debug port override
            dbg_resp = call_nmhost(
                nmhost,
                [{"protocolVersion": 3, "requestId": "dbg1", "action": "status"}],
                env_running,
                extra_args=("--debug",),
            )
            assert dbg_resp[0]["status"] == "APP_RUNNING", dbg_resp
            print("[PASS] Isolated --debug flag routing works cleanly")

            print("ALL NATIVE MESSAGING HOST PROTOCOL V3 E2E TESTS PASSED!")
    finally:
        server.shutdown()


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        sys.exit(1)
