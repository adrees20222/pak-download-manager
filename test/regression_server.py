#!/usr/bin/env python3
"""
PakDM Local Deterministic Regression & Stress Test Server (127.0.0.1).
Supports:
  - /health
  - /hashes                               (exact SHA-256 fixtures)
  - /range/5mb.bin                        (5 MiB Range-capable)
  - /stream/50mb.bin                      (50 MiB low-RAM Range-capable stream)
  - /stream/4gb.bin                       (4.1 GiB 64-bit Range-capable stream)
  - /no-range/1mb.bin                     (1 MiB 200 OK without Accept-Ranges)
  - /ignore-range/1mb.bin                 (returns 200 OK even when Range sent)
  - /short-range/1mb.bin                  (returns 206 with truncated slice)
  - /unknown/clean.bin                    (256 KiB chunked unknown-size, clean EOF)
  - /unknown/drop.bin                     (chunked unknown-size, sudden mid-stream drop)
  - /zero.bin                             (0-byte 200 OK)
  - /slow/2mb.bin?bps=131072              (throttled deterministic Range stream)
  - /etag-change/file.bin                 (changes ETag after 2 hits)
  - /drop-50/file.bin                     (drops TCP at 50% on first hit)
  - /rate-limit/429                       (429 Retry-After: 1 on first hit)
  - /expiring/media.mp4?exp=<unix_ts>     (403 if expired)
  - /unicode/file                         (UTF-8 Content-Disposition filename)
  - /hls/master.m3u8                      (HLS master playlist fixture)
"""

import argparse
import hashlib
import http.server
import json
import socketserver
import time
import urllib.parse

BLOCK_64K = (b"PAKDM_TEST_BLOCK_" * 4096)[: 65536]  # Exact 64 KiB deterministic block
PAYLOAD_256K = BLOCK_64K * 4
PAYLOAD_1MB = BLOCK_64K * 16
PAYLOAD_5MB = PAYLOAD_1MB * 5
SIZE_10MB = 10 * 1024 * 1024
SIZE_50MB = 50 * 1024 * 1024
SIZE_4_1GB = (4 * 1024 * 1024 * 1024) + (100 * 1024 * 1024)  # > 4 GiB (64-bit)
SIZE_8GB = 8 * 1024 * 1024 * 1024

ETAG_V1 = '"pakdm-v1-abc123"'
ETAG_V2 = '"pakdm-v2-xyz999"'

STATE = {
    "etag_hits": 0,
    "drop_hits": 0,
    "ratelimit_hits": 0,
    "retry_503_hits": 0,
    "unknown_clean_hits": 0,
    "consumed_single_use": set(),
    "refresh_bytes_served": 0,
}


def sha256_repeated(total_bytes: int) -> str:
    h = hashlib.sha256()
    rem = total_bytes
    while rem > 0:
        take = min(rem, len(BLOCK_64K))
        h.update(BLOCK_64K[:take])
        rem -= take
    return h.hexdigest()


SHA_256K = hashlib.sha256(PAYLOAD_256K).hexdigest()
SHA_1MB = hashlib.sha256(PAYLOAD_1MB).hexdigest()
SHA_5MB = hashlib.sha256(PAYLOAD_5MB).hexdigest()
SHA_10MB = sha256_repeated(SIZE_10MB)
SHA_50MB = sha256_repeated(SIZE_50MB)
SHA_ZERO = hashlib.sha256(b"").hexdigest()


class ThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        import sys
        _, exc, _ = sys.exc_info()
        if isinstance(exc, (ConnectionAbortedError, ConnectionResetError, BrokenPipeError)):
            return
        super().handle_error(request, client_address)


class RegressionHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        pass  # Keep test output clean

    def _stream_repeating_range(
        self,
        total: int,
        etag: str,
        bps: int = 0,
        short_range: bool = False,
        ignore_range: bool = False,
    ):
        range_hdr = None if ignore_range else self.headers.get("Range")
        if_range = self.headers.get("If-Range")
        if if_range and if_range != etag:
            range_hdr = None

        start = 0
        end = total - 1
        is_partial = False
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
            if short_range and (end - start + 1) > 32768:
                end = start + 32768 - 1
            is_partial = True

        length = end - start + 1
        if is_partial:
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
        else:
            self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        if not ignore_range:
            self.send_header("Accept-Ranges", "bytes")
        self.send_header("ETag", etag)
        self.send_header("Content-Length", str(length))
        self.end_headers()

        pos = start
        rem = length
        blen = len(BLOCK_64K)
        t0 = time.monotonic()
        sent = 0
        try:
            while rem > 0:
                off = pos % blen
                take = min(rem, blen - off)
                self.wfile.write(BLOCK_64K[off : off + take])
                pos += take
                rem -= take
                sent += take
                if bps > 0:
                    self.wfile.flush()
                    expected_elapsed = sent / float(bps)
                    actual = time.monotonic() - t0
                    if expected_elapsed > actual:
                        time.sleep(expected_elapsed - actual)
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def _send_range_response(
        self,
        data: bytes,
        etag: str,
        content_type: str = "application/octet-stream",
        filename: str | None = None,
        drop_at_half: bool = False,
    ):
        total = len(data)
        range_hdr = self.headers.get("Range")
        if_range = self.headers.get("If-Range")

        if if_range and if_range != etag:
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
                self.send_header(
                    "Content-Disposition",
                    f"attachment; filename*=UTF-8''{urllib.parse.quote(filename)}",
                )
            self.end_headers()
            if drop_at_half and len(chunk) > 1024:
                half = len(chunk) // 2
                self.wfile.write(chunk[:half])
                self.wfile.flush()
                return
            self.wfile.write(chunk)
        else:
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("ETag", etag)
            self.send_header("Content-Length", str(total))
            if filename:
                self.send_header(
                    "Content-Disposition",
                    f"attachment; filename*=UTF-8''{urllib.parse.quote(filename)}",
                )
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

        if path == "/hashes":
            body = json.dumps(
                {
                    "unknown_clean_256k": SHA_256K,
                    "1mb": SHA_1MB,
                    "5mb": SHA_5MB,
                    "10mb": SHA_10MB,
                    "50mb": SHA_50MB,
                    "zero": SHA_ZERO,
                    "size_10mb": SIZE_10MB,
                    "size_50mb": SIZE_50MB,
                    "size_4_1gb": SIZE_4_1GB,
                    "size_8gb": SIZE_8GB,
                    "unknown_clean_hits": STATE["unknown_clean_hits"],
                    "refresh_bytes_served": STATE["refresh_bytes_served"],
                }
            ).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        if path == "/range/5mb.bin":
            self._send_range_response(PAYLOAD_5MB, ETAG_V1)
            return

        if path == "/stream/50mb.bin":
            self._stream_repeating_range(SIZE_50MB, ETAG_V1)
            return

        if path == "/stream/4gb.bin":
            self._stream_repeating_range(SIZE_4_1GB, ETAG_V1)
            return

        if path in ("/refresh/10mb.bin", "/refresh/50mb.bin", "/refresh/8gb.bin"):
            sig = qs.get("X-Amz-Signature", [""])[0]
            if sig == "EXPIRED":
                body = b"Request has expired"
                self.send_response(403)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            sz = (
                SIZE_10MB
                if path.endswith("10mb.bin")
                else (SIZE_50MB if path.endswith("50mb.bin") else SIZE_8GB)
            )
            self._stream_repeating_range(sz, ETAG_V1)
            return

        if path.startswith("/refresh/single-use/"):
            tok = path.rsplit("/", 1)[-1]
            if tok in STATE["consumed_single_use"]:
                body = b"Single-use token already consumed"
                self.send_response(410)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            STATE["consumed_single_use"].add(tok)
            self._stream_repeating_range(SIZE_10MB, ETAG_V1)
            return

        if path == "/refresh/mutated/10mb.bin":
            # Same size and same strong ETag as /refresh/10mb.bin, different byte content!
            mut_block = bytearray(BLOCK_64K)
            mut_block[1024] ^= 0xFF
            mut_data = bytes(mut_block) * (SIZE_10MB // len(BLOCK_64K))
            self._send_range_response(mut_data, ETAG_V1)
            return

        if path == "/refresh/html-login":
            body = b"<!doctype html><html><body><h1>Sign in to download</h1></body></html>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        if path == "/refresh/status/503":
            STATE["retry_503_hits"] += 1
            if STATE["retry_503_hits"] == 1:
                self.send_response(503)
                self.send_header("Retry-After", "1")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self._send_range_response(PAYLOAD_1MB[:65536], ETAG_V1)
            return

        if path.startswith("/refresh/status/"):
            code = int(path.rsplit("/", 1)[-1])
            self.send_response(code)
            if code == 416:
                self.send_header("Content-Range", f"bytes */{SIZE_10MB}")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if path == "/slow/2mb.bin":
            bps = max(8192, int(qs.get("bps", ["131072"])[0]))
            self._stream_repeating_range(2 * 1024 * 1024, ETAG_V1, bps=bps)
            return

        if path == "/short-range/1mb.bin":
            self._stream_repeating_range(len(PAYLOAD_1MB), ETAG_V1, short_range=True)
            return

        if path == "/ignore-range/1mb.bin":
            self._stream_repeating_range(len(PAYLOAD_1MB), ETAG_V1, ignore_range=True)
            return

        if path == "/no-range/1mb.bin":
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(PAYLOAD_1MB)))
            self.end_headers()
            self.wfile.write(PAYLOAD_1MB)
            return

        if path == "/zero.bin":
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if path == "/unknown/clean.bin":
            STATE["unknown_clean_hits"] += 1
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                for i in range(0, len(PAYLOAD_256K), 16384):
                    chunk = PAYLOAD_256K[i : i + 16384]
                    self.wfile.write(f"{len(chunk):x}\r\n".encode("ascii"))
                    self.wfile.write(chunk)
                    self.wfile.write(b"\r\n")
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError):
                pass
            self.close_connection = True
            return

        if path == "/unknown/drop.bin":
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.end_headers()
            # Send half of the payload then abruptly terminate TCP without 0\r\n\r\n!
            chunk = PAYLOAD_256K[:65536]
            self.wfile.write(f"{len(chunk):x}\r\n".encode("ascii"))
            self.wfile.write(chunk)
            self.wfile.write(b"\r\n")
            self.wfile.flush()
            self.close_connection = True
            return

        if path == "/etag-change/file.bin":
            STATE["etag_hits"] += 1
            etag = ETAG_V1 if STATE["etag_hits"] <= 2 else ETAG_V2
            self._send_range_response(PAYLOAD_1MB, etag)
            return

        if path == "/drop-50/file.bin":
            STATE["drop_hits"] += 1
            self._send_range_response(
                PAYLOAD_1MB, ETAG_V1, drop_at_half=(STATE["drop_hits"] == 1)
            )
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
            self._send_range_response(
                PAYLOAD_1MB[:131072], ETAG_V1, content_type="video/mp4"
            )
            return

        if path == "/unicode/file":
            self._send_range_response(
                PAYLOAD_1MB[:65536], ETAG_V1, filename="ٹیسٹ_ویڈیو_🎬.bin"
            )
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
    print(
        f"PakDM Regression Server listening on http://127.0.0.1:{args.port}",
        flush=True,
    )
    srv.serve_forever()


if __name__ == "__main__":
    main()
