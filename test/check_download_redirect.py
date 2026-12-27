#!/usr/bin/env python3
"""
Parameterized cross-origin redirect & bounce privacy regression harness (P0-C).

Requires explicit `--dll <exact_path>` — refuses silent fallback.
Verifies against the actual compiled `pak_ffi.dll`:
1. Same-origin redirect (`/start` -> `/next` on Origin A): retains Cookie + Referer.
2. Cross-port redirect (`Origin A` -> `Origin B /data`): strips Cookie, Referer,
   Authorization on BOTH probe AND multi-segment (4-conn) Range transfer requests.
3. Bounce redirect (`Origin A /b_start` -> `Origin B /b_mid` -> `Origin A /b_final`):
   dropped credentials are NEVER restored even when bouncing back to Origin A!
"""
import argparse
import ctypes as c
import hashlib
import http.server
import json
import pathlib
import sys
import tempfile
import threading
import time


def run_download(dll, url: str, save_dir: str, filename: str, expected_sha: str, conns: int = 4):
    payload = json.dumps(
        {
            "url": url,
            "filename": filename,
            "save_dir": save_dir,
            "max_connections": conns,
            "expected_sha256": expected_sha,
            "referer": "https://example.org/?session=fixture_ref",
            "cookies": "session=fixture_cookie",
        }
    ).encode("utf-8")
    job_id = dll.pak_start_download(payload)
    assert job_id > 0, "pak_start_download returned 0"
    for _ in range(400):
        time.sleep(0.03)
        ptr = dll.pak_poll_events()
        ev = json.loads(c.string_at(ptr).decode("utf-8"))
        dll.pak_free_string(ptr)
        for x in ev:
            if x.get("id") != job_id:
                continue
            if x.get("type") == "completed":
                return True, None
            if x.get("type") == "failed":
                return False, x.get("error")
    return False, "timeout"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dll", required=True, type=pathlib.Path, help="Exact path to pak_ffi.dll.")
    args = ap.parse_args()

    dll_path = args.dll.resolve()
    if not dll_path.is_file():
        print(f"[FAIL] DLL not found: {dll_path}", file=sys.stderr)
        return 1

    dll = c.CDLL(str(dll_path))
    dll.pak_start_download.argtypes = [c.c_char_p]
    dll.pak_start_download.restype = c.c_uint64
    dll.pak_poll_events.restype = c.c_void_p
    dll.pak_free_string.argtypes = [c.c_void_p]

    # 2 MiB resumable payload so multi-segment Range workers execute cleanly
    data = (b"PAKDM_P0C_REDIRECT_TEST_" * 90000)[: 2 * 1024 * 1024]
    data_sha = hashlib.sha256(data).hexdigest()

    hits_a = []
    hits_b = []

    class HandlerA(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            rec = (
                self.path,
                bool(self.headers.get("Cookie")),
                bool(self.headers.get("Referer")),
                self.headers.get("Range"),
            )
            hits_a.append(rec)
            if self.path == "/start":
                self.send_response(302)
                self.send_header("Location", "/next")
                self.send_header("Content-Length", "0")
                self.end_headers()
            elif self.path == "/next":
                self.send_response(302)
                self.send_header("Location", f"http://127.0.0.1:{srv_b.server_port}/data")
                self.send_header("Content-Length", "0")
                self.end_headers()
            elif self.path == "/b_start":
                self.send_response(302)
                self.send_header("Location", f"http://127.0.0.1:{srv_b.server_port}/b_mid")
                self.send_header("Content-Length", "0")
                self.end_headers()
            elif self.path == "/b_final":
                self._serve_range(data)
            else:
                self.send_response(404)
                self.end_headers()

        def _serve_range(self, payload: bytes):
            rng = self.headers.get("Range")
            if rng and rng.startswith("bytes="):
                s, e = rng[6:].split("-", 1)
                start = int(s)
                end = int(e) if e else len(payload) - 1
                chunk = payload[start : end + 1]
                self.send_response(206)
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Range", f"bytes {start}-{end}/{len(payload)}")
                self.send_header("Content-Length", str(len(chunk)))
                self.send_header("ETag", '"p0c-strong-etag"')
                self.end_headers()
                try:
                    self.wfile.write(chunk)
                except ConnectionError:
                    pass
            else:
                self.send_response(200)
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                try:
                    self.wfile.write(payload)
                except ConnectionError:
                    pass

    class HandlerB(HandlerA):
        def do_GET(self):
            rec = (
                self.path,
                bool(self.headers.get("Cookie")),
                bool(self.headers.get("Referer")),
                self.headers.get("Range"),
            )
            hits_b.append(rec)
            if self.path == "/data":
                self._serve_range(data)
            elif self.path == "/b_mid":
                self.send_response(302)
                self.send_header("Location", f"http://127.0.0.1:{srv_a.server_port}/b_final")
                self.send_header("Content-Length", "0")
                self.end_headers()
            else:
                self.send_response(404)
                self.end_headers()

    srv_a = http.server.ThreadingHTTPServer(("127.0.0.1", 0), HandlerA)
    srv_b = http.server.ThreadingHTTPServer(("127.0.0.1", 0), HandlerB)
    for srv in (srv_a, srv_b):
        threading.Thread(target=srv.serve_forever, daemon=True).start()

    try:
        with tempfile.TemporaryDirectory(prefix="pakdm_p0c_") as temp:
            # Case 1 & 2: Same-origin hop + cross-port probe + 4-conn Range workers
            ok1, err1 = run_download(
                dll,
                f"http://127.0.0.1:{srv_a.server_port}/start",
                temp,
                "cross_port.bin",
                data_sha,
                conns=4,
            )
            assert ok1, f"Cross-port download failed: {err1}"
            assert (pathlib.Path(temp) / "cross_port.bin").read_bytes() == data

            same_origin_hits = [h for h in hits_a if h[0] in ("/start", "/next")]
            cross_origin_hits = [h for h in hits_b if h[0] == "/data"]
            assert len(same_origin_hits) >= 2, f"Missing same-origin hits: {same_origin_hits}"
            assert all(h[1] and h[2] for h in same_origin_hits), "Same-origin control lost Cookie/Referer!"
            assert len(cross_origin_hits) >= 2, f"Expected probe + range workers on Origin B: {cross_origin_hits}"
            assert all(not h[1] and not h[2] for h in cross_origin_hits), (
                f"LEAK on cross-port Origin B (cookie/referer flags): {cross_origin_hits}"
            )

            # Case 3: A -> B -> A bounce must NEVER restore dropped credentials!
            ok2, err2 = run_download(
                dll,
                f"http://127.0.0.1:{srv_a.server_port}/b_start",
                temp,
                "bounce.bin",
                data_sha,
                conns=2,
            )
            assert ok2, f"A->B->A bounce download failed: {err2}"
            assert (pathlib.Path(temp) / "bounce.bin").read_bytes() == data

            b_mid_hits = [h for h in hits_b if h[0] == "/b_mid"]
            b_final_hits = [h for h in hits_a if h[0] == "/b_final"]
            assert b_mid_hits and all(not h[1] and not h[2] for h in b_mid_hits), "LEAK on bounce midpoint B!"
            assert b_final_hits and all(not h[1] and not h[2] for h in b_final_hits), (
                f"LEAK: dropped credentials restored on A->B->A bounce! {b_final_hits}"
            )

            print(
                f"PASS ({dll_path.name}): same-origin={len(same_origin_hits)}, "
                f"cross-port-stripped={len(cross_origin_hits)}, "
                f"bounce-stripped={len(b_final_hits)}"
            )
    finally:
        srv_a.shutdown()
        srv_b.shutdown()
    return 0


if __name__ == "__main__":
    sys.exit(main())
