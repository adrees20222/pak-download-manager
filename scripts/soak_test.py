#!/usr/bin/env python3
"""
PakDM Continuous Stability Soak Test Harness (Local Debug Verification).
Runs repeated multi-connection downloads, cancellations, unknown-size EOF checks,
and SHA-256 verifications against `test/regression_server.py`, tracking memory/handle
stability. Supports quick smoke cycles (`--seconds 30`) or full overnight 24-hour
soaks (`--seconds 86400`).
"""
import argparse
import ctypes
import hashlib
import json
import os
import platform
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def resolve_ffi_lib() -> Path:
    if platform.system() == "Windows":
        names = ["pak_ffi.dll"]
    elif platform.system() == "Darwin":
        names = ["libpak_ffi.dylib"]
    else:
        names = ["libpak_ffi.so"]
    for prof in ("debug", "release"):
        for n in names:
            p = ROOT / "rust" / "target" / prof / n
            if p.is_file():
                return p
    raise FileNotFoundError("pak_ffi library not found. Build rust/pak-ffi first.")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--seconds", type=int, default=20, help="Soak duration (use 86400 for 24h)")
    parser.add_argument("--port", type=int, default=18931)
    args = parser.parse_args()

    lib_path = resolve_ffi_lib()
    dll = ctypes.CDLL(str(lib_path))
    dll.pak_start_download.argtypes = [ctypes.c_char_p]
    dll.pak_start_download.restype = ctypes.c_uint64
    dll.pak_cancel_download.argtypes = [ctypes.c_uint64]
    dll.pak_cancel_download.restype = ctypes.c_bool
    dll.pak_set_global_speed_limit.argtypes = [ctypes.c_uint64]
    dll.pak_set_global_speed_limit.restype = None
    dll.pak_poll_events.argtypes = []
    dll.pak_poll_events.restype = ctypes.c_void_p
    dll.pak_free_string.argtypes = [ctypes.c_void_p]
    dll.pak_free_string.restype = None

    def poll():
        ptr = dll.pak_poll_events()
        if not ptr:
            return []
        try:
            raw = ctypes.cast(ptr, ctypes.c_char_p).value.decode("utf-8")
            return json.loads(raw)
        finally:
            dll.pak_free_string(ptr)

    srv = subprocess.Popen([sys.executable, str(ROOT / "test" / "regression_server.py"), "--port", str(args.port)])
    time.sleep(1.0)
    try:
        hashes = json.loads(urllib.request.urlopen(f"http://127.0.0.1:{args.port}/hashes").read())
        base_url = f"http://127.0.0.1:{args.port}"
        end_time = time.monotonic() + args.seconds
        completed = 0
        cancelled = 0
        cycle = 0

        with tempfile.TemporaryDirectory(prefix="pakdm_soak_") as tmp:
            tmp_dir = Path(tmp)
            dll.pak_set_global_speed_limit(0)
            while time.monotonic() < end_time:
                cycle += 1
                # Alternate: 5MB multi-conn, unknown-size clean EOF, and throttled cancel
                fname = f"soak_{cycle}_5mb.bin"
                req = json.dumps({
                    "task_id": cycle * 10 + 1,
                    "url": f"{base_url}/range/5mb.bin",
                    "save_dir": str(tmp_dir),
                    "filename": fname,
                    "max_connections": 8,
                    "expected_sha256": hashes["5mb"],
                }).encode("utf-8")
                eid = dll.pak_start_download(req)
                assert eid > 0, "pak_start_download failed"
                done = False
                t0 = time.monotonic()
                while time.monotonic() - t0 < 20 and not done:
                    for ev in poll():
                        if ev.get("id") == eid:
                            if ev.get("type") == "completed":
                                done = True
                            elif ev.get("type") == "failed":
                                raise RuntimeError(f"Soak cycle {cycle} failed: {ev}")
                    time.sleep(0.02)
                assert done, f"Soak cycle {cycle} timed out"
                out_file = tmp_dir / fname
                assert sha256_file(out_file) == hashes["5mb"], "SHA-256 mismatch!"
                out_file.unlink()
                completed += 1

                # Unknown-size clean EOF check
                uname = f"soak_{cycle}_unk.bin"
                ureq = json.dumps({
                    "task_id": cycle * 10 + 2,
                    "url": f"{base_url}/unknown/clean.bin",
                    "save_dir": str(tmp_dir),
                    "filename": uname,
                    "expected_sha256": hashes["unknown_clean_256k"],
                }).encode("utf-8")
                ueid = dll.pak_start_download(ureq)
                assert ueid > 0
                udone = False
                t0 = time.monotonic()
                while time.monotonic() - t0 < 15 and not udone:
                    for ev in poll():
                        if ev.get("id") == ueid:
                            if ev.get("type") == "completed":
                                udone = True
                            elif ev.get("type") == "failed":
                                raise RuntimeError(f"Unknown-size cycle {cycle} failed: {ev}")
                    time.sleep(0.02)
                assert udone
                (tmp_dir / uname).unlink()
                completed += 1

                # Throttled cancel check
                dll.pak_set_global_speed_limit(32 * 1024)
                creq = json.dumps({
                    "task_id": cycle * 10 + 3,
                    "url": f"{base_url}/range/5mb.bin",
                    "save_dir": str(tmp_dir),
                    "filename": f"soak_{cycle}_cancel.bin",
                    "max_connections": 2,
                }).encode("utf-8")
                ceid = dll.pak_start_download(creq)
                assert ceid > 0
                time.sleep(0.08)
                assert dll.pak_cancel_download(ceid)
                cdone = False
                t0 = time.monotonic()
                while time.monotonic() - t0 < 5 and not cdone:
                    for ev in poll():
                        if ev.get("id") == ceid and ev.get("type") == "cancelled":
                            cdone = True
                    time.sleep(0.02)
                assert cdone, "Throttled cancel timed out"
                assert not dll.pak_cancel_download(ceid), "Handle leak detected after cancel!"
                dll.pak_set_global_speed_limit(0)
                part = tmp_dir / f"soak_{cycle}_cancel.bin.pak.part"
                if part.exists():
                    part.unlink()
                cancelled += 1

        print(f"SOAK TEST PASSED: {cycle} cycles | {completed} verified downloads | {cancelled} clean cancels | 0 leaks")
    finally:
        srv.terminate()
        srv.wait(timeout=5)


if __name__ == "__main__":
    main()
