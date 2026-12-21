#!/usr/bin/env python3
"""
PakDM Phase 0 Local Regression Test Server (127.0.0.1).
Provides deterministic endpoints for testing Range requests, ETag mismatches,
connection drops, 429 rate limits, expiring URLs, Unicode filenames, and HLS/DASH.
"""

import argparse
import hashlib
import http.server
import socketserver
import time
import urllib.parse

PAYLOAD_1MB = (b"PAKDM_TEST_BLOCK_" * 65536)[: 1024 * 1024]  # Exact 1 MiB
PAYLOAD_5MB = PAYLOAD_1MB * 5
ETAG_V1 = '"pakdm-v1-abc123"'
ETAG_V2 = '"pakdm-v2-xyz999"'

STATE = {
    "etag_hits": 0,
    "drop_hits": 0,
    "ratelimit_hits": 0,
}


class ThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


class RegressionHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        pass  # Keep test output clean

    def _send_range_response(self, data: bytes, etag: str, content_type: str = "application/octet-stream", filename: str | None = None, drop_at_half: bool = False):
        total = len(data)
        range_hdr = self.headers.get("Range")
        if_range = self.headers.get("If-Range")

        if if_range and if_range != etag:
            # Server file changed: ignore Range and return full 200 OK
            range_hdr = None

        if range_hdr and range_hdr.startswith("bytes="):
            spec = range_hdr[6:].split(",")[0].strip()
            start_s, end_s = spec.split("-", 1)
            start = int(start_s) if start_s else 0
            end = int(end_s) if end_s else total - 1
            if start >= total or start > end:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{total}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            end = min(end, total - 1)
            chunk = data[start : end + 1]
            self.send_response(206)
            self.send_header("Content-Type", content_type)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("ETag", etag)
            self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
            self.send_header("Content-Length", str(len(chunk)))
            if filename:
                self.send_header("Content-Disposition", f"attachment; filename*=UTF-8''{urllib.parse.quote(filename)}")
            self.end_headers()
            if drop_at_half and len(chunk) > 1024:
                half = len(chunk) // 2
                self.wfile.write(chunk[:half])
                self.wfile.flush()
                return  # Simulate sudden mid-stream TCP drop
            self.wfile.write(chunk)
        else:
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("ETag", etag)
            self.send_header("Content-Length", str(total))
            if filename:
                self.send_header("Content-Disposition", f"attachment; filename*=UTF-8''{urllib.parse.quote(filename)}")
            self.end_headers()
            self.wfile.write(data)

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)

        if path == "/health":
            body = b'{"ok":true}'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        if path == "/range/5mb.bin":
            self._send_range_response(PAYLOAD_5MB, ETAG_V1)
            return

        if path == "/no-range/1mb.bin":
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(PAYLOAD_1MB)))
            self.end_headers()
            self.wfile.write(PAYLOAD_1MB)
            return

        if path == "/etag-change/file.bin":
            STATE["etag_hits"] += 1
            etag = ETAG_V1 if STATE["etag_hits"] <= 2 else ETAG_V2
            self._send_range_response(PAYLOAD_1MB, etag)
            return

        if path == "/drop-50/file.bin":
            STATE["drop_hits"] += 1
            self._send_range_response(PAYLOAD_1MB, ETAG_V1, drop_at_half=(STATE["drop_hits"] == 1))
            return

        if path == "/rate-limit/429":
            STATE["ratelimit_hits"] += 1
            if STATE["ratelimit_hits"] == 1:
                self.send_response(429)
                self.send_header("Retry-After", "1")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self._send_range_response(PAYLOAD_1MB[:65536], ETAG_V1)
            return

        if path == "/expiring/media.mp4":
            exp = int(qs.get("exp", ["0"])[0])
            if time.time() > exp:
                self.send_response(403)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self._send_range_response(PAYLOAD_1MB[:131072], ETAG_V1, content_type="video/mp4")
            return

        if path == "/unicode/file":
            self._send_range_response(PAYLOAD_1MB[:65536], ETAG_V1, filename="ٹیسٹ_ویڈیو_🎬.bin")
            return

        if path == "/hls/master.m3u8":
            m3u8 = (
                "#EXTM3U\n"
                '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,URI="/hls/audio.m3u8"\n'
                '#EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=1280x720,AUDIO="aud"\n'
                "/hls/video.m3u8\n"
            ).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/vnd.apple.mpegurl")
            self.send_header("Content-Length", str(len(m3u8)))
            self.end_headers()
            self.wfile.write(m3u8)
            return

        self.send_response(404)
        self.send_header("Content-Length", "0")
        self.end_headers()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=18923)
    args = parser.parse_args()
    srv = ThreadingHTTPServer(("127.0.0.1", args.port), RegressionHandler)
    print(f"PakDM Regression Server listening on http://127.0.0.1:{args.port}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
