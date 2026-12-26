#!/usr/bin/env python3
"""
Builds all 3 PakDM Companion Extension packages from the single shared codebase:
  1. build/pakdm-extension-v<ver>.zip               (Full Power Edition — deterministic fixed ID)
  2. build/pakdm-extension-chrome-store-v<ver>.zip  (Chrome/Edge Web Store Edition — no key, no YouTube/site_adapters)
  3. build/pakdm-firefox-v<ver>.zip                 (Firefox AMO Edition — gecko ID + data_collection_permissions)
"""
import json
import shutil
import zipfile
from pathlib import Path

SKIP_ALWAYS = {"build_firefox.py", "build_packages.py"}


def write_zip(src_dir: Path, out_zip: Path, skip_names: set[str]):
    if out_zip.exists():
        out_zip.unlink()
    with zipfile.ZipFile(out_zip, "w", zipfile.ZIP_DEFLATED) as zf:
        for item in sorted(src_dir.rglob("*")):
            if item.is_dir() or item.name in skip_names:
                continue
            zf.write(item, item.relative_to(src_dir).as_posix())


def main():
    ext_dir = Path(__file__).resolve().parent
    root_dir = ext_dir.parent
    build_dir = root_dir / "build"
    build_dir.mkdir(parents=True, exist_ok=True)

    base_manifest = json.loads((ext_dir / "manifest.json").read_text(encoding="utf-8"))
    ver = base_manifest["version"]

    if "--debug-only" not in __import__("sys").argv:
        # 1. Full Power Edition (Chromium Bundled / GitHub — deterministic fixed ID)
        full_zip = build_dir / f"pakdm-extension-v{ver}.zip"
        write_zip(ext_dir, full_zip, SKIP_ALWAYS)
        print(f"[1/3] Full Power ZIP:   {full_zip} ({full_zip.stat().st_size} bytes)")

        # 2. Chrome / Edge Web Store Edition (no 'key', no site_adapters.js, excludes YouTube)
        cws_dir = build_dir / "pakdm-extension-chrome-store"
        if cws_dir.exists():
            shutil.rmtree(cws_dir)
        cws_dir.mkdir(parents=True, exist_ok=True)
        for item in ext_dir.rglob("*"):
            if item.is_dir() or item.name in (SKIP_ALWAYS | {"site_adapters.js"}):
                continue
            dest = cws_dir / item.relative_to(ext_dir)
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(item, dest)

        cws_manifest = json.loads(json.dumps(base_manifest))
        cws_manifest.pop("key", None)
        cws_manifest["name"] = "PakDM Companion — Pak Download Manager Bridge"
        cws_manifest["description"] = (
            "Connects browser file downloads and HTML5 media streams to the locally installed "
            "Pak Download Manager desktop app."
        )
        cws_manifest["content_scripts"] = [
            {
                "matches": ["http://*/*", "https://*/*"],
                "exclude_matches": [
                    "*://*.youtube.com/*",
                    "*://youtube.com/*",
                    "*://youtu.be/*",
                    "*://*.pixeldrain.com/*",
                ],
                "js": ["player_button.js"],
                "css": ["styles.css"],
                "run_at": "document_idle",
            }
        ]
        (cws_dir / "manifest.json").write_text(
            json.dumps(cws_manifest, indent=2) + "\n", encoding="utf-8"
        )
        cws_zip = build_dir / f"pakdm-extension-chrome-store-v{ver}.zip"
        write_zip(cws_dir, cws_zip, set())
        print(f"[2/3] Chrome Store ZIP: {cws_zip} ({cws_zip.stat().st_size} bytes)")

        # 3. Firefox AMO Edition (gecko ID + data_collection_permissions, no Chromium 'key')
        ff_dir = build_dir / "pakdm-extension-firefox"
        if ff_dir.exists():
            shutil.rmtree(ff_dir)
        ff_dir.mkdir(parents=True, exist_ok=True)
        for item in ext_dir.rglob("*"):
            if item.is_dir() or item.name in SKIP_ALWAYS:
                continue
            dest = ff_dir / item.relative_to(ext_dir)
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(item, dest)

        ff_manifest = json.loads(json.dumps(base_manifest))
        ff_manifest.pop("key", None)
        ff_manifest["background"] = {"scripts": ["background.js"]}
        ff_manifest["browser_specific_settings"] = {
            "gecko": {
                "id": "pakdm@madreesdigipro.com",
                "strict_min_version": "140.0",
                "data_collection_permissions": {"required": ["none"]},
            }
        }
        (ff_dir / "manifest.json").write_text(
            json.dumps(ff_manifest, indent=2) + "\n", encoding="utf-8"
        )
        ff_zip = build_dir / f"pakdm-firefox-v{ver}.zip"
        write_zip(ff_dir, ff_zip, set())
        # Also keep legacy build/pakdm-extension-firefox.zip alias updated when unlocked
        try:
            shutil.copy2(ff_zip, build_dir / "pakdm-extension-firefox.zip")
        except OSError:
            pass
        print(f"[3/3] Firefox AMO ZIP:  {ff_zip} ({ff_zip.stat().st_size} bytes)")

    # 4. Isolated Local Debug Extension folder (NEVER published; connects ONLY
    # to `com.pakdm.host.debug` on port 41789 so production browser extension
    # `com.pakdm.host` remains 100% untouched during live debug testing).
    dbg_dir = build_dir / "pakdm-extension-debug"
    if dbg_dir.exists():
        shutil.rmtree(dbg_dir)
    dbg_dir.mkdir(parents=True, exist_ok=True)
    for item in ext_dir.rglob("*"):
        if item.is_dir() or item.name in SKIP_ALWAYS:
            continue
        dest = dbg_dir / item.relative_to(ext_dir)
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(item, dest)
    dbg_manifest = json.loads(json.dumps(base_manifest))
    dbg_manifest.pop("key", None)  # Separate dev ID so it never clashes with production fixed ID
    dbg_manifest["name"] = "PakDM Companion [DEBUG]"
    (dbg_dir / "manifest.json").write_text(
        json.dumps(dbg_manifest, indent=2) + "\n", encoding="utf-8"
    )
    bg_path = dbg_dir / "background.js"
    bg_src = bg_path.read_text(encoding="utf-8").replace(
        'const HOST_NAME = "com.pakdm.host";',
        'const HOST_NAME = "com.pakdm.host.debug";',
    )
    bg_path.write_text(bg_src, encoding="utf-8")
    print(f"[DBG] Isolated Debug Dir: {dbg_dir}")


if __name__ == "__main__":
    main()
