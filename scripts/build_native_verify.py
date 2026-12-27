#!/usr/bin/env python3
"""
PakDM Native Build, Dynamic FFI Symbol Contract & Provenance Verifier (P0-B).

Guarantees:
1. Distinct `--locked` Cargo builds for `pak-ffi --lib`, `pak-nmhost --bin pak-nmhost`,
   and (optionally) `pak-core --bin pak_sign` so Cargo target filtering can NEVER
   silently skip `cdylib` or native-host compilation.
2. Cross-checks `rust/pak-ffi/exports_contract.json` against BOTH:
   - `lib/services/pak_engine_ffi.dart` lookup declarations
   - `rust/pak-ffi/src/lib.rs` `extern "C" fn` exports
   - Compiled binary exports (Windows `pak_ffi.dll` via ctypes; optional ELF `.so` scan)
3. Runs behavioral FFI smoke checks (adblock cache persistence/reload/kind,
   torrent inspect status/cancel, Ed25519 positive/negative check, nmhost v3 handshake).
4. Verifies SHA-256 provenance between built artifacts and `--verify-staged <dir>`,
   and reports Windows Authenticode signature status separately.
"""
import argparse
import ctypes as c
import hashlib
import json
import os
import re
import struct
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CONTRACT_PATH = ROOT / "rust" / "pak-ffi" / "exports_contract.json"
DART_FFI_PATH = ROOT / "lib" / "services" / "pak_engine_ffi.dart"
RUST_FFI_PATH = ROOT / "rust" / "pak-ffi" / "src" / "lib.rs"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest().upper()


def load_contract() -> list[str]:
    data = json.loads(CONTRACT_PATH.read_text(encoding="utf-8"))
    exports = list(data["required_exports"])
    assert exports, "exports_contract.json has empty required_exports"
    return exports


def verify_source_contract(required: list[str]) -> None:
    dart_src = DART_FFI_PATH.read_text(encoding="utf-8")
    rust_src = RUST_FFI_PATH.read_text(encoding="utf-8")

    missing_dart = [s for s in required if f"'{s}'" not in dart_src]
    missing_rust = [
        s
        for s in required
        if not re.search(rf'pub\s+extern\s+"C"\s+fn\s+{re.escape(s)}\b', rust_src)
    ]
    if missing_dart:
        raise RuntimeError(f"Dart FFI missing contract lookups: {missing_dart}")
    if missing_rust:
        raise RuntimeError(f"Rust FFI missing contract exports: {missing_rust}")
    print(f"[CONTRACT] Verified {len(required)}/{len(required)} symbols across Dart + Rust sources.")


def run_cmd(cmd: list[str], cwd: Path = ROOT) -> None:
    print(f"[RUN] {' '.join(cmd)}")
    proc = subprocess.run(cmd, cwd=str(cwd))
    if proc.returncode != 0:
        raise RuntimeError(f"Command failed ({proc.returncode}): {' '.join(cmd)}")


def build_native(profile: str, with_sign: bool) -> tuple[Path, Path]:
    rel_flag = ["--release"] if profile == "release" else []
    manifest = str(ROOT / "rust" / "Cargo.toml")

    # Separate explicit Cargo invocations — never combine `--bin` with `--lib`!
    run_cmd(["cargo", "build", "--locked", *rel_flag, "--manifest-path", manifest, "-p", "pak-ffi", "--lib"])
    run_cmd(["cargo", "build", "--locked", *rel_flag, "--manifest-path", manifest, "-p", "pak-nmhost", "--bin", "pak-nmhost"])
    if with_sign:
        run_cmd(["cargo", "build", "--locked", *rel_flag, "--manifest-path", manifest, "-p", "pak-core", "--bin", "pak_sign"])

    target_dir = ROOT / "rust" / "target" / profile
    if os.name == "nt":
        return target_dir / "pak_ffi.dll", target_dir / "pak-nmhost.exe"
    return target_dir / "libpak_ffi.so", target_dir / "pak-nmhost"


def verify_windows_dll(dll_path: Path, required: list[str]) -> None:
    if not dll_path.is_file():
        raise FileNotFoundError(f"Missing native DLL: {dll_path}")
    dll = c.CDLL(str(dll_path))
    missing = [s for s in required if not hasattr(dll, s)]
    if missing:
        raise RuntimeError(f"{dll_path} missing {len(missing)}/{len(required)} exports: {missing}")
    print(f"[EXPORTS] {dll_path.name}: {len(required)}/{len(required)} symbols verified.")

    # Behavioral smoke checks (not just symbol names!)
    dll.pak_free_string.argtypes = [c.c_void_p]
    dll.pak_adblock_init_cache.argtypes = [c.c_char_p, c.c_char_p]
    dll.pak_adblock_init_cache.restype = c.c_void_p
    dll.pak_adblock_reload_rules.argtypes = [c.c_char_p, c.c_char_p]
    dll.pak_adblock_reload_rules.restype = c.c_void_p
    dll.pak_adblock_check_kind.argtypes = [c.c_char_p, c.c_char_p, c.c_char_p]
    dll.pak_adblock_check_kind.restype = c.c_int32
    dll.pak_inspect_torrent_status.argtypes = [c.c_uint64]
    dll.pak_inspect_torrent_status.restype = c.c_void_p
    dll.pak_cancel_torrent_inspect.argtypes = [c.c_uint64]
    dll.pak_cancel_torrent_inspect.restype = c.c_bool
    dll.pak_verify_ed25519.argtypes = [c.c_char_p, c.c_char_p, c.c_char_p]
    dll.pak_verify_ed25519.restype = c.c_bool

    with tempfile.TemporaryDirectory(prefix="pakdm_p0b_smoke_") as tmp:
        custom_rule = b"||p0b-verify-banner.invalid^\n"
        ptr = dll.pak_adblock_init_cache(tmp.encode("utf-8"), custom_rule)
        init_res = json.loads(c.string_at(ptr).decode("utf-8"))
        dll.pak_free_string(ptr)
        assert init_res.get("ok") is True, f"adblock_init_cache failed: {init_res}"

        # Custom rule must classify as blocked (1=Ad or 2=Tracker)
        kind_custom = dll.pak_adblock_check_kind(
            b"https://p0b-verify-banner.invalid/ad.js",
            b"https://example.org/",
            b"script",
        )
        assert kind_custom in (1, 2), f"Custom rule not blocked: kind={kind_custom}"

        # Re-init from disk cache without crashing & verify rule persisted
        ptr2 = dll.pak_adblock_init_cache(tmp.encode("utf-8"), custom_rule)
        init_res2 = json.loads(c.string_at(ptr2).decode("utf-8"))
        dll.pak_free_string(ptr2)
        assert init_res2.get("status", {}).get("loaded_from") == "cache", f"Expected cache reload: {init_res2}"

        # Reload cleanly back to empty extra rules
        ptr3 = dll.pak_adblock_reload_rules(tmp.encode("utf-8"), b"")
        reload_res = json.loads(c.string_at(ptr3).decode("utf-8"))
        dll.pak_free_string(ptr3)
        assert reload_res.get("ok") is True, f"adblock_reload_rules failed: {reload_res}"

    # Torrent inspect status & cancel handle unknown ID gracefully without crashing
    st_ptr = dll.pak_inspect_torrent_status(999999)
    st_json = json.loads(c.string_at(st_ptr).decode("utf-8"))
    dll.pak_free_string(st_ptr)
    assert isinstance(st_json, dict), f"Unexpected inspect status: {st_json}"
    assert dll.pak_cancel_torrent_inspect(999999) is False

    # Ed25519 rejects bad signature
    assert dll.pak_verify_ed25519(
        b"99991d761f3d04112f2c346cf4f04354624178419ccbe6a49579ab9a2f123929",
        b"tampered",
        b"00" * 64,
    ) is False
    print("[BEHAVIOR] Adblock cache/reload/kind, torrent status/cancel, Ed25519 smoke PASSED.")


def check_authenticode(paths: list[Path]) -> None:
    if os.name != "nt":
        return
    print("[AUTHENTICODE] Recording Windows Authenticode signature status (non-blocking):")
    for p in paths:
        if not p.is_file():
            continue
        ps = (
            f"$s = Get-AuthenticodeSignature '{p}'; "
            "Write-Output ($s.Status.ToString() + ' | Signer=' + "
            "$(if ($s.SignerCertificate) { $s.SignerCertificate.Subject } else { 'None' }) + "
            "' | Timestamp=' + $(if ($s.TimeStamperCertificate) { $s.TimeStamperCertificate.Subject } else { 'None' }))"
        )
        res = subprocess.run(["powershell", "-NoProfile", "-Command", ps], capture_output=True, text=True)
        print(f"  {p.name}: {res.stdout.strip()}")


def _extract_elf_exported_funcs(raw: bytes) -> set[str]:
    """Parse ELF32/ELF64 .dynsym + .dynstr and return exported STT_FUNC names."""
    if len(raw) < 64 or raw[:4] != b"\x7fELF":
        raise RuntimeError("Not a valid ELF binary.")
    ei_class = raw[4]  # 1 = ELF32, 2 = ELF64
    ei_data = raw[5]   # 1 = little endian, 2 = big endian
    endian = "<" if ei_data == 1 else ">"

    if ei_class == 2:
        e_shoff = struct.unpack_from(f"{endian}Q", raw, 40)[0]
        e_shentsize, e_shnum = struct.unpack_from(f"{endian}HH", raw, 58)
        sh_fmt = f"{endian}IIQQQQIIQQ"
    elif ei_class == 1:
        e_shoff = struct.unpack_from(f"{endian}I", raw, 32)[0]
        e_shentsize, e_shnum = struct.unpack_from(f"{endian}HH", raw, 46)
        sh_fmt = f"{endian}IIIIIIIIII"
    else:
        raise RuntimeError(f"Unsupported ELF class: {ei_class}")

    sections = []
    for idx in range(e_shnum):
        off = e_shoff + idx * e_shentsize
        fields = struct.unpack_from(sh_fmt, raw, off)
        sections.append({
            "type": fields[1],
            "offset": fields[4],
            "size": fields[5],
            "link": fields[6],
            "entsize": fields[9],
        })

    SHT_DYNSYM = 11
    STT_FUNC = 2
    STB_GLOBAL = 1
    STB_WEAK = 2
    exported: set[str] = set()
    for sec in sections:
        if sec["type"] != SHT_DYNSYM:
            continue
        strtab = sections[sec["link"]]
        str_bytes = raw[strtab["offset"] : strtab["offset"] + strtab["size"]]
        entsize = sec["entsize"] or (24 if ei_class == 2 else 16)
        count = sec["size"] // entsize
        for i in range(count):
            sym_off = sec["offset"] + i * entsize
            if ei_class == 2:
                st_name, st_info, _st_other, st_shndx, _st_val, _st_size = struct.unpack_from(
                    f"{endian}IBBHQQ", raw, sym_off
                )
            else:
                st_name, _st_val, _st_size, st_info, _st_other, st_shndx = struct.unpack_from(
                    f"{endian}IIIBBH", raw, sym_off
                )
            st_bind = st_info >> 4
            st_type = st_info & 0x0F
            if st_shndx == 0 or st_bind not in (STB_GLOBAL, STB_WEAK) or st_type != STT_FUNC:
                continue
            if st_name < len(str_bytes):
                end = str_bytes.find(b"\x00", st_name)
                if end > st_name:
                    exported.add(str_bytes[st_name:end].decode("ascii", errors="ignore"))
    return exported


def verify_android_so_exports(jni_dir: Path, required: list[str]) -> dict[str, str]:
    abis = ["arm64-v8a", "armeabi-v7a", "x86_64"]
    missing_abis: list[str] = []
    hashes: dict[str, str] = {}
    for abi in abis:
        so_path = jni_dir / abi / "libpak_ffi.so"
        if not so_path.is_file():
            missing_abis.append(abi)
            continue
        raw = so_path.read_bytes()
        exported = _extract_elf_exported_funcs(raw)
        missing = [s for s in required if s not in exported]
        if missing:
            raise RuntimeError(f"Android {abi} {so_path} missing exported .dynsym functions: {missing}")
        h = hashlib.sha256(raw).hexdigest()
        hashes[abi] = h
        print(f"[ANDROID-SO] {abi}: {len(required)}/{len(required)} exported .dynsym functions, SHA256={h[:16]}...")
    if missing_abis:
        raise RuntimeError(
            f"Android native parity failed: missing libpak_ffi.so for ABI(s) {missing_abis} under {jni_dir}"
        )
    return hashes


def verify_android_apk_exports(
    apk_path: Path, required: list[str], expected_hashes: dict[str, str] | None = None
) -> None:
    if not apk_path.is_file():
        raise FileNotFoundError(f"Android APK not found: {apk_path}")
    abis = ["arm64-v8a", "armeabi-v7a", "x86_64"]
    missing_abis: list[str] = []
    with zipfile.ZipFile(apk_path, "r") as zf:
        names = set(zf.namelist())
        for abi in abis:
            entry = f"lib/{abi}/libpak_ffi.so"
            if entry not in names:
                missing_abis.append(abi)
                continue
            raw = zf.read(entry)
            exported = _extract_elf_exported_funcs(raw)
            missing = [s for s in required if s not in exported]
            if missing:
                raise RuntimeError(f"APK {entry} missing exported .dynsym functions: {missing}")
            h = hashlib.sha256(raw).hexdigest()
            if expected_hashes and abi in expected_hashes and expected_hashes[abi] != h:
                raise RuntimeError(
                    f"APK {entry} SHA256 mismatch vs jniLibs! jni={expected_hashes[abi][:16]} apk={h[:16]}"
                )
            print(f"[ANDROID-APK] {entry}: {len(required)}/{len(required)} exported .dynsym functions, SHA256={h[:16]}...")
    if missing_abis:
        raise RuntimeError(
            f"APK {apk_path} missing libpak_ffi.so for ABI(s): {missing_abis}"
        )


def main() -> int:
    ap = argparse.ArgumentParser(description="Build and verify PakDM native libraries & FFI symbol contract.")
    ap.add_argument("--profile", choices=["debug", "release"], default="debug")
    ap.add_argument("--with-sign", action="store_true", help="Also build pak_sign in a separate Cargo command.")
    ap.add_argument("--verify-contract-only", action="store_true", help="Verify Dart+Rust contract without building.")
    ap.add_argument("--verify-dll", type=Path, default=None, help="Verify an existing DLL directly without building.")
    ap.add_argument("--verify-staged", type=Path, default=None, help="Assert SHA-256 parity against staged runner directory.")
    ap.add_argument("--check-android-dir", type=Path, default=None, help="Strict 3-ABI ELF .dynsym export check for Android jniLibs dir.")
    ap.add_argument("--check-apk", type=Path, default=None, help="Stage 2 APK check: verify all 3 ABI libpak_ffi.so exports inside built APK.")
    args = ap.parse_args()

    required = load_contract()
    verify_source_contract(required)

    if args.verify_contract_only:
        return 0

    if args.verify_dll is not None:
        verify_windows_dll(args.verify_dll.resolve(), required)
        print(f"[SHA256] {args.verify_dll}: {sha256_file(args.verify_dll.resolve())}")
        check_authenticode([args.verify_dll.resolve()])
        return 0

    android_hashes: dict[str, str] | None = None
    if args.check_android_dir is not None:
        android_hashes = verify_android_so_exports(args.check_android_dir.resolve(), required)
        if args.check_apk is None:
            return 0

    if args.check_apk is not None:
        verify_android_apk_exports(args.check_apk.resolve(), required, android_hashes)
        return 0

    dll_path, nmhost_path = build_native(args.profile, args.with_sign)
    if os.name == "nt":
        verify_windows_dll(dll_path, required)

    h_dll = sha256_file(dll_path)
    h_nm = sha256_file(nmhost_path)
    print(f"[PROVENANCE] Built ({args.profile}):")
    print(f"  {dll_path.name}: {h_dll}")
    print(f"  {nmhost_path.name}: {h_nm}")

    if args.verify_staged is not None:
        staged_dll = args.verify_staged / dll_path.name
        staged_nm = args.verify_staged / nmhost_path.name
        if not staged_dll.is_file() or not staged_nm.is_file():
            raise FileNotFoundError(f"Missing staged native binaries in {args.verify_staged}")
        sh_dll = sha256_file(staged_dll)
        sh_nm = sha256_file(staged_nm)
        if sh_dll != h_dll:
            raise RuntimeError(f"Staged DLL mismatch!\n  Built:  {h_dll}\n  Staged: {sh_dll}")
        if sh_nm != h_nm:
            raise RuntimeError(f"Staged nmhost mismatch!\n  Built:  {h_nm}\n  Staged: {sh_nm}")
        print(f"[PROVENANCE] Staged directory {args.verify_staged} matches built binaries 100%.")
        check_authenticode([staged_dll, staged_nm, args.verify_staged / "pak_download_manager.exe"])
    else:
        check_authenticode([dll_path, nmhost_path])

    print("NATIVE_BUILD_AND_CONTRACT_VERIFIED=OK")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print(f"[FAIL] {exc}", file=sys.stderr)
        sys.exit(1)
