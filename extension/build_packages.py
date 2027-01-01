#!/usr/bin/env python3
"""
Builds PakDM Companion Extension packages cleanly while preserving strict
Debug vs. Production isolation:

  DEBUG MODE (`--debug-only` — NEVER touches production com.pakdm.host):
    1. build/pakdm-extension-debug/          (Full Debug — MV3, com.pakdm.host.debug / port 41789)
    2. build/pakdm-extension-store-debug/    (Store-Equivalent Debug — exact CWS MV3 permissions,
                                              no fixed key, wired strictly to com.pakdm.host.debug)
    3. build/pakdm-extension-firefox-debug/  (Firefox Debug — MV2, pakdm-debug@madreesdigipro.com,
                                              wired strictly to com.pakdm.host.debug)

  FULL MODE (release packaging — static-validated only during debug phase):
    4. build/pakdm-extension-v<ver>.zip               (Full Power Edition — MV3, deterministic fixed ID)
    5. build/pakdm-extension-chrome-store-v<ver>.zip  (Chrome/Edge/Brave Web Store Edition — MV3, no fixed key)
    6. build/pakdm-firefox-v<ver>.zip                 (Firefox AMO Edition — MV2, gecko ID + data_collection_permissions)
"""
import json
import shutil
import sys
import zipfile
from pathlib import Path

SKIP_ALWAYS = {"build_firefox.py", "build_packages.py"}
STORE_EXCLUDED_FILES = SKIP_ALWAYS | {"guide.html"}
FIREFOX_EXCLUDED_FILES = SKIP_ALWAYS | {"guide.html"}


def write_zip(src_dir: Path, out_zip: Path, skip_names: set[str]):
    if out_zip.exists():
        out_zip.unlink()
    with zipfile.ZipFile(out_zip, "w", zipfile.ZIP_DEFLATED) as zf:
        for item in sorted(src_dir.rglob("*")):
            if item.is_dir() or item.name in skip_names:
                continue
            zf.write(item, item.relative_to(src_dir).as_posix())


def build_store_manifest(base_manifest: dict, *, debug_variant: bool = False) -> dict:
    cws_manifest = json.loads(json.dumps(base_manifest))
    cws_manifest.pop("key", None)
    cws_manifest["name"] = (
        "PakDM Companion [STORE DEBUG]"
        if debug_variant
        else "PakDM Companion"
    )
    cws_manifest["description"] = (
        "Connects browser file downloads and HTML5 media streams to the locally installed "
        "Pak Download Manager desktop app."
    )
    cws_manifest["content_scripts"] = [
        {
            "matches": ["http://*/*", "https://*/*"],
            "js": ["page_hook.js"],
            "world": "MAIN",
            "all_frames": True,
            "match_about_blank": True,
            "run_at": "document_start",
        },
        {
            "matches": ["http://*/*", "https://*/*"],
            "js": ["active_media_detector.js", "player_button.js", "site_adapters.js"],
            "css": ["styles.css"],
            "all_frames": True,
            "match_about_blank": True,
            "run_at": "document_start",
        },
    ]
    return cws_manifest


ALLOWED_STORE_PERMISSIONS = {
    "nativeMessaging",
    "downloads",
    "contextMenus",
    "activeTab",
    "storage",
    "alarms",
    "webRequest",
    "cookies",
    "tabs",
}


def build_firefox_manifest(base_manifest: dict, *, debug_variant: bool = False) -> dict:
    ff_manifest = json.loads(json.dumps(base_manifest))
    ff_manifest.pop("key", None)
    # COMPATIBILITY: Firefox must remain on Manifest V2 (`manifest_version: 2`).
    # Reason: Preserves the approved Firefox AMO behavior with `<all_urls>` in
    # required `permissions` (zero per-site manual user clicks on install/upgrade).
    # Chrome, Edge, and Brave stay on Manifest V3. Review permissions and upgrade
    # UX tests before ever considering a Firefox MV3 migration.
    ff_manifest["manifest_version"] = 2
    if debug_variant:
        ff_manifest["name"] = "PakDM Companion [FIREFOX DEBUG]"
    ff_manifest["permissions"] = list(base_manifest.get("permissions", [])) + ["<all_urls>"]
    ff_manifest.pop("host_permissions", None)
    ff_action = ff_manifest.pop("action", None)
    if ff_action:
        ff_manifest["browser_action"] = ff_action
    ff_manifest["background"] = {"scripts": ["background.js"]}
    ff_manifest["web_accessible_resources"] = ["page_hook.js"]
    ff_manifest["content_scripts"] = [
        {
            "matches": ["http://*/*", "https://*/*"],
            "js": ["active_media_detector.js", "player_button.js", "site_adapters.js"],
            "css": ["styles.css"],
            "all_frames": True,
            "match_about_blank": True,
            "run_at": "document_start",
        }
    ]
    ff_manifest["browser_specific_settings"] = {
        "gecko": {
            "id": (
                "pakdm-debug@madreesdigipro.com"
                if debug_variant
                else "pakdm@madreesdigipro.com"
            ),
            "strict_min_version": "140.0",
            "data_collection_permissions": {"required": ["none"]},
        }
    }
    return ff_manifest


def validate_store_dir(store_dir: Path, expected_host: str) -> None:
    manifest = json.loads((store_dir / "manifest.json").read_text(encoding="utf-8"))
    # COMPATIBILITY: Chrome/Edge/Brave packages must remain on Manifest V3.
    assert manifest.get("manifest_version") == 3, "Must be MV3"
    assert "key" not in manifest, "Store manifest must NOT include fixed key"
    perms = set(manifest.get("permissions", []))
    assert "declarativeNetRequest" not in perms, "Store build must have ZERO ad-blocking"
    assert "declarativeNetRequestWithHostAccess" not in perms, "Store build must have ZERO ad-blocking"
    undocumented = perms - ALLOWED_STORE_PERMISSIONS
    assert not undocumented, f"Undocumented Store permissions: {sorted(undocumented)}"
    assert (store_dir / "page_hook.js").exists(), "Store build must include page_hook.js"
    assert (store_dir / "site_adapters.js").exists(), "Store build must include site_adapters.js"
    assert not (store_dir / "guide.html").exists(), "Store build must NOT contain sideload guide.html"
    bg_src = (store_dir / "background.js").read_text(encoding="utf-8")
    assert f'const HOST_NAME = "{expected_host}";' in bg_src, f"Expected HOST_NAME={expected_host}"
    assert "const STORE_COMPLIANCE_MODE = false;" in bg_src, "Store build MUST keep STORE_COMPLIANCE_MODE = false"
    popup_js = (store_dir / "popup.js").read_text(encoding="utf-8")
    assert "innerHTML" not in popup_js, "Store popup.js must avoid innerHTML"


def validate_firefox_dir(
    ff_dir: Path,
    expected_host: str = "com.pakdm.host",
    expected_gecko_id: str = "pakdm@madreesdigipro.com",
) -> None:
    manifest = json.loads((ff_dir / "manifest.json").read_text(encoding="utf-8"))
    assert manifest.get("manifest_version") == 2, "Firefox AMO must be MV2 for <all_urls> auto-permission"
    assert "key" not in manifest, "Firefox manifest must NOT include Chromium key"
    assert "host_permissions" not in manifest, "MV2 must put <all_urls> in permissions"
    assert "optional_permissions" not in manifest, "Firefox MV2 must keep <all_urls> required, not optional"
    bg = manifest.get("background", {})
    assert bg.get("scripts") == ["background.js"] and "service_worker" not in bg, (
        "Firefox MV2 must use background.scripts"
    )
    gecko = manifest.get("browser_specific_settings", {}).get("gecko", {})
    assert gecko.get("id") == expected_gecko_id, f"Expected Firefox gecko ID {expected_gecko_id}"
    assert gecko.get("data_collection_permissions") == {"required": ["none"]}, (
        "Firefox AMO requires data_collection_permissions"
    )
    perms = set(manifest.get("permissions", []))
    assert "<all_urls>" in perms, "Firefox MV2 must request <all_urls> in permissions"
    assert "declarativeNetRequest" not in perms, "Firefox build must have ZERO ad-blocking"
    undocumented = perms - (ALLOWED_STORE_PERMISSIONS | {"<all_urls>"})
    assert not undocumented, f"Undocumented Firefox permissions: {sorted(undocumented)}"
    assert (ff_dir / "page_hook.js").exists(), "Firefox build must include page_hook.js"
    assert not (ff_dir / "guide.html").exists(), "Firefox AMO build must NOT contain sideload guide.html"
    bg_src = (ff_dir / "background.js").read_text(encoding="utf-8")
    assert f'const HOST_NAME = "{expected_host}";' in bg_src, f"Expected HOST_NAME={expected_host}"
    popup_js = (ff_dir / "popup.js").read_text(encoding="utf-8")
    assert "innerHTML" not in popup_js, "Firefox popup.js must avoid innerHTML for AMO linter"


def copy_tree(src_dir: Path, dest_dir: Path, skip_names: set[str]) -> None:
    if dest_dir.exists():
        shutil.rmtree(dest_dir)
    dest_dir.mkdir(parents=True, exist_ok=True)
    for item in src_dir.rglob("*"):
        if item.is_dir() or item.name in skip_names:
            continue
        dest = dest_dir / item.relative_to(src_dir)
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(item, dest)


def main():
    ext_dir = Path(__file__).resolve().parent
    root_dir = ext_dir.parent
    build_dir = root_dir / "build"
    build_dir.mkdir(parents=True, exist_ok=True)

    base_manifest = json.loads((ext_dir / "manifest.json").read_text(encoding="utf-8"))
    ver = base_manifest["version"]
    debug_only = "--debug-only" in sys.argv

    if not debug_only:
        # 1. Full Power Edition (Chromium Bundled / GitHub — deterministic fixed ID)
        full_zip = build_dir / f"pakdm-extension-v{ver}.zip"
        write_zip(ext_dir, full_zip, SKIP_ALWAYS)
        print(f"[1/3] Full Power ZIP:   {full_zip} ({full_zip.stat().st_size} bytes)")

        # 2. Chrome / Edge Web Store Edition
        cws_dir = build_dir / "pakdm-extension-chrome-store"
        copy_tree(ext_dir, cws_dir, STORE_EXCLUDED_FILES)
        cws_manifest = build_store_manifest(base_manifest, debug_variant=False)
        (cws_dir / "manifest.json").write_text(
            json.dumps(cws_manifest, indent=2) + "\n", encoding="utf-8"
        )
        validate_store_dir(cws_dir, "com.pakdm.host")
        cws_zip = build_dir / f"pakdm-extension-chrome-store-v{ver}.zip"
        write_zip(cws_dir, cws_zip, set())
        print(f"[2/3] Chrome Store ZIP: {cws_zip} ({cws_zip.stat().st_size} bytes)")

        # 3. Firefox AMO Edition (MV2 for <all_urls> auto-permission on install)
        ff_dir = build_dir / "pakdm-extension-firefox"
        copy_tree(ext_dir, ff_dir, FIREFOX_EXCLUDED_FILES)
        ff_manifest = build_firefox_manifest(base_manifest, debug_variant=False)
        (ff_dir / "manifest.json").write_text(
            json.dumps(ff_manifest, indent=2) + "\n", encoding="utf-8"
        )
        validate_firefox_dir(
            ff_dir,
            expected_host="com.pakdm.host",
            expected_gecko_id="pakdm@madreesdigipro.com",
        )
        ff_zip = build_dir / f"pakdm-firefox-v{ver}.zip"
        write_zip(ff_dir, ff_zip, set())
        try:
            shutil.copy2(ff_zip, build_dir / "pakdm-extension-firefox.zip")
        except OSError:
            pass
        print(f"[3/3] Firefox AMO ZIP:  {ff_zip} ({ff_zip.stat().st_size} bytes)")

    # 4. Isolated Full Debug Extension (`com.pakdm.host.debug` / port 41789)
    dbg_dir = build_dir / "pakdm-extension-debug"
    copy_tree(ext_dir, dbg_dir, SKIP_ALWAYS)
    dbg_manifest = json.loads(json.dumps(base_manifest))
    dbg_manifest.pop("key", None)
    dbg_manifest["name"] = "PakDM Companion [DEBUG]"
    (dbg_dir / "manifest.json").write_text(
        json.dumps(dbg_manifest, indent=2) + "\n", encoding="utf-8"
    )
    bg_path = dbg_dir / "background.js"
    bg_path.write_text(
        bg_path.read_text(encoding="utf-8").replace(
            'const HOST_NAME = "com.pakdm.host";',
            'const HOST_NAME = "com.pakdm.host.debug";',
        ),
        encoding="utf-8",
    )
    print(f"[DBG 1/3] Full Debug Dir:        {dbg_dir}")

    # 5. Isolated Store-Equivalent Debug Extension (`com.pakdm.host.debug` / port 41789)
    # Matches exact Chrome Web Store permissions & feature restrictions while never
    # touching the production `com.pakdm.host` desktop instance.
    store_dbg_dir = build_dir / "pakdm-extension-store-debug"
    copy_tree(ext_dir, store_dbg_dir, STORE_EXCLUDED_FILES)
    store_dbg_manifest = build_store_manifest(base_manifest, debug_variant=True)
    (store_dbg_dir / "manifest.json").write_text(
        json.dumps(store_dbg_manifest, indent=2) + "\n", encoding="utf-8"
    )
    sbg_path = store_dbg_dir / "background.js"
    sbg_path.write_text(
        sbg_path.read_text(encoding="utf-8")
        .replace(
            'const HOST_NAME = "com.pakdm.host";',
            'const HOST_NAME = "com.pakdm.host.debug";',
        ),
        encoding="utf-8",
    )
    validate_store_dir(store_dbg_dir, "com.pakdm.host.debug")
    print(f"[DBG 2/3] Store-Equiv Debug Dir: {store_dbg_dir}")

    # 6. Isolated Firefox Debug Extension (`com.pakdm.host.debug` / MV2)
    # Allows live Firefox MV2 verification without touching production Firefox AMO profile.
    ff_dbg_dir = build_dir / "pakdm-extension-firefox-debug"
    copy_tree(ext_dir, ff_dbg_dir, FIREFOX_EXCLUDED_FILES)
    ff_dbg_manifest = build_firefox_manifest(base_manifest, debug_variant=True)
    (ff_dbg_dir / "manifest.json").write_text(
        json.dumps(ff_dbg_manifest, indent=2) + "\n", encoding="utf-8"
    )
    ff_bg_path = ff_dbg_dir / "background.js"
    ff_bg_path.write_text(
        ff_bg_path.read_text(encoding="utf-8").replace(
            'const HOST_NAME = "com.pakdm.host";',
            'const HOST_NAME = "com.pakdm.host.debug";',
        ),
        encoding="utf-8",
    )
    validate_firefox_dir(
        ff_dbg_dir,
        expected_host="com.pakdm.host.debug",
        expected_gecko_id="pakdm-debug@madreesdigipro.com",
    )
    print(f"[DBG 3/3] Firefox Debug Dir:     {ff_dbg_dir}")


if __name__ == "__main__":
    main()
