#!/usr/bin/env python3
"""
Generates a Firefox-compatible MV3 build in build/pakdm-extension-firefox/
and packages build/pakdm-extension-firefox.zip with manifest.json at the zip root.
"""
import json
import shutil
import zipfile
from pathlib import Path

SKIP_FILES = {"build_firefox.py", "compile_rules.py", "source_filters.txt"}

def main():
    ext_dir = Path(__file__).resolve().parent
    root_dir = ext_dir.parent
    out_dir = root_dir / "build" / "pakdm-extension-firefox"
    out_zip = root_dir / "build" / "pakdm-extension-firefox.zip"

    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    for item in ext_dir.rglob("*"):
        if item.is_dir() or item.name in SKIP_FILES:
            continue
        rel = item.relative_to(ext_dir)
        dest = out_dir / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(item, dest)

    manifest_path = out_dir / "manifest.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    manifest["background"] = {"scripts": ["background.js"]}
    manifest["browser_specific_settings"] = {
        "gecko": {
            "id": "pakdm@madreesdigipro.com",
            "strict_min_version": "140.0",
            "data_collection_permissions": {
                "required": ["none"]
            },
        }
    }
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    with zipfile.ZipFile(out_zip, "w", zipfile.ZIP_DEFLATED) as zf:
        for f in out_dir.rglob("*"):
            if f.is_file():
                zf.write(f, f.relative_to(out_dir))

    print(f"Firefox extension folder: {out_dir}")
    print(f"Firefox extension zip:    {out_zip} ({out_zip.stat().st_size} bytes)")

if __name__ == "__main__":
    main()
