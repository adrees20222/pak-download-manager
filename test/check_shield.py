#!/usr/bin/env python3
"""
Parameterized Playwright Edge Shield regression harness (P0-B).
Requires explicit `--dll <path>` — refuses silent fallback to stale DLLs.
"""
import argparse
import ctypes as c
import json
import pathlib
import sys
from playwright.sync_api import sync_playwright


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dll", required=True, type=pathlib.Path, help="Exact path to pak_ffi.dll to test.")
    args = ap.parse_args()

    dll_path = args.dll.resolve()
    if not dll_path.is_file():
        print(f"[FAIL] DLL not found: {dll_path}", file=sys.stderr)
        return 1

    root = pathlib.Path(__file__).resolve().parent.parent
    dll = c.CDLL(str(dll_path))
    dll.pak_adblock_cosmetic_css.argtypes = [c.c_char_p]
    dll.pak_adblock_cosmetic_css.restype = c.c_void_p
    dll.pak_free_string.argtypes = [c.c_void_p]

    css_ptr = dll.pak_adblock_cosmetic_css(b"https://fixture.test/")
    css = c.string_at(css_ptr).decode("utf-8")
    dll.pak_free_string(css_ptr)

    js = (
        (root / "lib" / "services" / "browser_sniffer_service.dart")
        .read_text("utf8")
        .split("_documentStartShieldJs = r'''")[1]
        .split("'''")[0]
        .replace("__PAKDM_EARLY_CSS__", json.dumps(css))
    )

    with sync_playwright() as p:
        b = p.chromium.launch(channel="msedge", headless=True)
        page = b.new_page()
        page.route(
            "**/*",
            lambda r: r.fulfill(
                path=str(root / "test" / "fixtures" / "adblock_lab" / "index.html"),
                content_type="text/html",
            ),
        )
        page.add_init_script(script=js)
        page.goto("https://fixture.test/")
        page.wait_for_timeout(750)
        for k in [
            "static-ad-banner",
            "dynamic-ad-banner",
            "transparent-trap",
            "legit-login-dialog",
            "cookie-consent-banner",
            "custom-promo-box",
        ]:
            visible = page.locator("#" + k).is_visible()
            assert visible == (k in ["legit-login-dialog", "cookie-consent-banner", "custom-promo-box"]), k

        a = page.locator("#real-post-link").bounding_box()
        page.mouse.click(a["x"] + 6, a["y"] + 5)
        assert page.locator("#status").inner_text() == "POST_CLICKED_FIRST_TRY"

        page.locator("#popunder-btn").click(timeout=1000)
        assert page.locator("#status").inner_text() == "POPUP_BLOCKED"

        page.evaluate(
            """()=>{let el=document.createElement('div');el.id='late-placeholder';el.onclick=()=>document.querySelector('#status').textContent='LATE_OVERLAY_TOOK_CLICK';document.body.append(el)}"""
        )
        page.wait_for_timeout(350)
        page.evaluate(
            """()=>document.querySelector('#late-placeholder').style.cssText='position:fixed;inset:0;z-index:9999999;background:transparent'"""
        )
        page.wait_for_timeout(600)
        page.mouse.click(a["x"] + 6, a["y"] + 5)
        assert page.locator("#status").inner_text() == "POST_CLICKED_FIRST_TRY"

        for i in range(30):
            page.evaluate(
                """() => {
                  document.querySelector('#status').textContent='WAITING';
                  const box=document.createElement('div');
                  box.id='deferred';
                  box.onclick=()=>document.querySelector('#status').textContent='TRAPPED';
                  document.body.appendChild(box);
                }"""
            )
            page.wait_for_timeout(70)
            page.evaluate(
                "document.querySelector('#deferred').id='transparent-trap';document.querySelector('#transparent-trap').className='changed'"
            )
            page.wait_for_timeout(120)
            page.mouse.click(a["x"] + 6, a["y"] + 5)
            assert page.locator("#status").inner_text() == "POST_CLICKED_FIRST_TRY", i

        page.evaluate("window.__pakdmShieldCleanup()")
        assert not page.evaluate("!!window.__pakdmAdShieldV3")
        page.evaluate(js)
        page.wait_for_timeout(100)
        assert page.evaluate("!!window.__pakdmAdShieldV3")
        print(f"PASS: 30/30 delayed overlay clicks + cleanup/reactivation verified ({dll_path.name})")
        b.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
