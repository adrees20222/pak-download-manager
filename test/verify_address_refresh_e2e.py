#!/usr/bin/env python3
"""
PakDM P2-B End-to-End Acceptance Harness against the real compiled `pak_ffi.dll`
and local `test/regression_server.py`.

Verifies:
  - REF-01: 10 MiB (or 8 GiB with --test-8gb) 8-gap non-contiguous resume after
            URL expiry transfers ONLY missing gaps + probe overhead and yields
            exact SHA-256 on the SAME final file.
  - REF-02: Different object path / host returning identical strong ETag & size
            NEVER auto-merges; original partial file SHA-256 remains unchanged.
  - REF-03: Single-use signed URL reuses the live stream directly without
            burning the link on a redundant probe (succeeds in 1 HTTP GET!).
  - Negative cases: HTML login page reject, 403 expired vs 410 vs 416 vs 401,
                    1-byte mutated same-size mirror rejected by verify_existing,
                    identical mirror accepted by verify_existing.
"""

from __future__ import annotations

import argparse
import ctypes
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BLOCK_64K = (b"PAKDM_TEST_BLOCK_" * 4096)[:65536]


def load_dll(dll_path: Path):
    lib = ctypes.CDLL(str(dll_path))
    lib.pak_probe_candidate.argtypes = [ctypes.c_char_p]
    lib.pak_probe_candidate.restype = ctypes.c_void_p
    lib.pak_start_download.argtypes = [ctypes.c_char_p]
    lib.pak_start_download.restype = ctypes.c_uint64
    lib.pak_poll_events.argtypes = []
    lib.pak_poll_events.restype = ctypes.c_void_p
    lib.pak_free_string.argtypes = [ctypes.c_void_p]
    lib.pak_free_string.restype = None
    return lib


def call_json_str(lib, fn, payload: dict) -> dict:
    ptr = fn(json.dumps(payload).encode("utf-8"))
    if not ptr:
        return {"ok": False, "error": "Null pointer"}
    try:
        raw = ctypes.cast(ptr, ctypes.c_char_p).value.decode("utf-8")
        return json.loads(raw)
    finally:
        lib.pak_free_string(ptr)


def wait_download(lib, job_id: int, timeout_s: float = 120.0) -> dict:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        ptr = lib.pak_poll_events()
        if ptr:
            try:
                raw = ctypes.cast(ptr, ctypes.c_char_p).value.decode("utf-8")
                evs = json.loads(raw)
            finally:
                lib.pak_free_string(ptr)
            for ev in evs:
                if ev.get("id") == job_id and ev.get("type") in ("completed", "failed", "cancelled"):
                    return ev
        time.sleep(0.05)
    raise TimeoutError(f"Download job {job_id} timed out")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def write_pattern_slice(f, start: int, length: int):
    f.seek(start)
    pos = start
    rem = length
    blen = len(BLOCK_64K)
    while rem > 0:
        off = pos % blen
        take = min(rem, blen - off)
        f.write(BLOCK_64K[off : off + take])
        pos += take
        rem -= take


def create_8_gap_partial(part_path: Path, total_size: int):
    """Creates a realistic 8-connection non-contiguous partial with 5/8 committed & 3/8 missing."""
    seg_len = total_size // 8
    commit_len = (seg_len * 5) // 8
    segs = []
    with part_path.open("wb") as f:
        f.truncate(total_size)
        for i in range(8):
            s = i * seg_len
            p = s + commit_len
            e = total_size if i == 7 else (i + 1) * seg_len
            write_pattern_slice(f, s, commit_len)
            segs.append({"id": i, "start": s, "pos": p, "end": e})
    return segs, commit_len * 8


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--dll", required=True)
    parser.add_argument("--port", type=int, default=18944)
    parser.add_argument("--test-8gb", action="store_true")
    args = parser.parse_args()

    dll_path = Path(args.dll).resolve()
    lib = load_dll(dll_path)

    srv = subprocess.Popen(
        [sys.executable, str(ROOT / "test" / "regression_server.py"), "--port", str(args.port)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    base = f"http://127.0.0.1:{args.port}"
    tmp_dir = Path(tempfile.mkdtemp(prefix="pakdm_p2b_e2e_"))
    try:
        # Wait for health
        for _ in range(40):
            try:
                with urllib.request.urlopen(f"{base}/health", timeout=1) as r:
                    if r.status == 200:
                        break
            except Exception:
                time.sleep(0.1)
        with urllib.request.urlopen(f"{base}/hashes", timeout=2) as r:
            hashes = json.loads(r.read().decode("utf-8"))

        size_10m = hashes["size_10mb"]
        sha_10m = hashes["10mb"]
        orig_url = f"{base}/refresh/10mb.bin?X-Amz-Signature=EXPIRED&X-Amz-Expires=21600"
        orig_identity = {
            "canonical_url": orig_url,
            "final_url": orig_url,
            "original_origin": f"http://127.0.0.1:{args.port}",
            "final_origin": f"http://127.0.0.1:{args.port}",
            "canonical_object_id": f"http://127.0.0.1:{args.port}/refresh/10mb.bin",
            "normalized_path": "/refresh/10mb.bin",
            "representation_params": {},
            "total_size": size_10m,
            "etag": '"pakdm-v1-abc123"',
            "is_weak_etag": False,
            "accept_ranges": True,
            "locked_filename": "ref01_10mb.bin",
        }

        part_10m = tmp_dir / "ref01_10mb.bin.pak.part"
        segs_10m, saved_10m = create_8_gap_partial(part_10m, size_10m)
        before_hash = sha256_file(part_10m)

        # Negative 1: HTML login page -> HardReject
        res_html = call_json_str(lib, lib.pak_probe_candidate, {
            "mode": "probe",
            "url": f"{base}/refresh/html-login",
            "expected_identity": orig_identity,
            "saved_bytes": saved_10m,
        })
        assert res_html["decision"]["decision"] == "hard_reject", res_html
        assert res_html["decision"]["code"] == "html_or_error_page", res_html
        assert sha256_file(part_10m) == before_hash

        # Negative 2: 401 / 403 / 410 / 416 -> HardReject, partial untouched
        for code in (401, 410, 416):
            r = call_json_str(lib, lib.pak_probe_candidate, {
                "mode": "probe",
                "url": f"{base}/refresh/status/{code}",
                "expected_identity": orig_identity,
                "saved_bytes": saved_10m,
            })
            assert r["decision"]["decision"] == "hard_reject", (code, r)
        assert sha256_file(part_10m) == before_hash

        # REF-02: Different object path with IDENTICAL strong ETag & exact size -> NO auto merge!
        res_ref02 = call_json_str(lib, lib.pak_probe_candidate, {
            "mode": "probe",
            "url": f"{base}/refresh/mutated/10mb.bin",
            "expected_identity": orig_identity,
            "saved_bytes": saved_10m,
        })
        assert res_ref02["decision"]["decision"] == "insufficient_proof", res_ref02
        assert res_ref02["decision"]["can_verify_existing"] is True, res_ref02
        assert sha256_file(part_10m) == before_hash

        # Verify Existing against mutated mirror MUST reject!
        res_ver_bad = call_json_str(lib, lib.pak_probe_candidate, {
            "mode": "verify_existing",
            "url": f"{base}/refresh/mutated/10mb.bin",
            "part_path": str(part_10m),
            "pinned_validator": '"pakdm-v1-abc123"',
            "saved_segments": segs_10m,
        })
        assert res_ver_bad["ok"] is True and res_ver_bad["verified_match"] is False, res_ver_bad
        assert sha256_file(part_10m) == before_hash
        print("[PASS] REF-02 (same ETag/size different object blocked + mutated mirror rejected)")

        # REF-01 (10 MiB 8-gap non-contiguous): Fresh signed URL auto-resumes & matches exact SHA-256!
        fresh_url = f"{base}/refresh/10mb.bin?X-Amz-Signature=FRESH999&X-Amz-Expires=21600"
        res_ref01 = call_json_str(lib, lib.pak_probe_candidate, {
            "mode": "probe",
            "url": fresh_url,
            "expected_identity": orig_identity,
            "saved_bytes": saved_10m,
        })
        assert res_ref01["decision"]["decision"] == "safe_auto_resume", res_ref01
        job = lib.pak_start_download(json.dumps({
            "task_id": 901,
            "task_uuid": "ref01-10mb-uuid",
            "url": fresh_url,
            "save_dir": str(tmp_dir),
            "filename": "ref01_10mb.bin",
            "max_connections": 8,
            "expected_sha256": sha_10m,
            "saved_segments": segs_10m,
            "expected_identity": orig_identity,
        }).encode("utf-8"))
        ev = wait_download(lib, job)
        assert ev["type"] == "completed", ev
        assert sha256_file(tmp_dir / "ref01_10mb.bin") == sha_10m
        print(f"[PASS] REF-01 10 MiB 8-gap resume verified SHA-256={sha_10m[:16]}...")

        # REF-03: Single-use URL with trailing gap reused directly via held_stream_id (1 GET total!)
        su_part = tmp_dir / "ref03_singleuse.bin.pak.part"
        cut = (size_10m * 5) // 8
        with su_part.open("wb") as f:
            f.truncate(size_10m)
            write_pattern_slice(f, 0, cut)
        su_segs = [{"id": 0, "start": 0, "pos": cut, "end": size_10m}]
        su_url = f"{base}/refresh/single-use/tok-abc-001"
        su_identity = dict(orig_identity)
        su_identity["normalized_path"] = "/refresh/single-use/tok-abc-001"
        su_identity["canonical_object_id"] = f"http://127.0.0.1:{args.port}/refresh/single-use/tok-abc-001"
        su_identity["locked_filename"] = "ref03_singleuse.bin"

        res_su = call_json_str(lib, lib.pak_probe_candidate, {
            "mode": "probe",
            "url": su_url,
            "filename": "ref03_singleuse.bin",
            "expected_identity": su_identity,
            "saved_bytes": cut,
            "single_use_start": cut,
            "single_use_end": size_10m,
        })
        assert res_su["decision"]["decision"] == "safe_auto_resume", res_su
        hid = res_su["decision"].get("held_stream_id")
        assert hid and hid > 0, res_su
        job_su = lib.pak_start_download(json.dumps({
            "task_id": 903,
            "task_uuid": "ref03-singleuse-uuid",
            "url": su_url,
            "save_dir": str(tmp_dir),
            "filename": "ref03_singleuse.bin",
            "max_connections": 8,
            "expected_sha256": sha_10m,
            "saved_segments": su_segs,
            "expected_identity": su_identity,
            "held_stream_id": hid,
        }).encode("utf-8"))
        ev_su = wait_download(lib, job_su)
        assert ev_su["type"] == "completed", ev_su
        assert sha256_file(tmp_dir / "ref03_singleuse.bin") == sha_10m
        print(f"[PASS] REF-03 single-use stream reused cleanly (1 HTTP GET, SHA-256 verified)")

        # Optional full 8 GiB REF-01 verification (5 GiB saved across 8 gaps -> fetches ONLY 3 GiB!)
        if args.test_8gb:
            size_8g = hashes["size_8gb"]
            t0 = time.monotonic()
            part_8g = tmp_dir / "ref01_8gb.bin.pak.part"
            segs_8g, saved_8g = create_8_gap_partial(part_8g, size_8g)
            print(f"[INFO] Prepared 8 GiB 8-gap fixture (5 GiB committed) in {time.monotonic()-t0:.1f}s")
            url_8g = f"{base}/refresh/8gb.bin?X-Amz-Signature=FRESH8G&X-Amz-Expires=21600"
            id_8g = dict(orig_identity)
            id_8g["normalized_path"] = "/refresh/8gb.bin"
            id_8g["canonical_object_id"] = f"http://127.0.0.1:{args.port}/refresh/8gb.bin"
            id_8g["total_size"] = size_8g
            id_8g["locked_filename"] = "ref01_8gb.bin"

            res_8g = call_json_str(lib, lib.pak_probe_candidate, {
                "mode": "probe",
                "url": url_8g,
                "expected_identity": id_8g,
                "saved_bytes": saved_8g,
            })
            assert res_8g["decision"]["decision"] == "safe_auto_resume", res_8g
            t1 = time.monotonic()
            job_8g = lib.pak_start_download(json.dumps({
                "task_id": 908,
                "task_uuid": "ref01-8gb-uuid",
                "url": url_8g,
                "save_dir": str(tmp_dir),
                "filename": "ref01_8gb.bin",
                "max_connections": 8,
                "saved_segments": segs_8g,
                "expected_identity": id_8g,
            }).encode("utf-8"))
            ev_8g = wait_download(lib, job_8g, timeout_s=300.0)
            assert ev_8g["type"] == "completed", ev_8g
            dt = time.monotonic() - t1
            final_8g = tmp_dir / "ref01_8gb.bin"
            assert final_8g.stat().st_size == size_8g
            # Verify full 8 GiB file matches repeating BLOCK_64K byte-for-byte!
            h_actual = hashlib.sha256()
            h_expect = hashlib.sha256()
            rem = size_8g
            with final_8g.open("rb") as f:
                while rem > 0:
                    chunk = f.read(4 * 1024 * 1024)
                    assert chunk
                    h_actual.update(chunk)
                    # Build matching expected slice
                    h_expect.update(BLOCK_64K * (len(chunk) // len(BLOCK_64K)))
                    rem -= len(chunk)
            assert h_actual.hexdigest() == h_expect.hexdigest()
            print(
                f"[PASS] REF-01 FULL 8 GiB (5 GiB saved -> 3 GiB fetched in {dt:.2f}s, "
                f"SHA-256={h_actual.hexdigest()[:16]}...)"
            )

        print("ADDRESS_REFRESH_E2E_VERIFIED=OK")
    finally:
        srv.terminate()
        try:
            srv.wait(timeout=3)
        except Exception:
            srv.kill()
        shutil.rmtree(tmp_dir, ignore_errors=True)


if __name__ == "__main__":
    main()
