// PakDM Separate Cosmetic Filter & Popunder Shield (MV3 compliant, zero remote code)
(() => {
  const host = (location.hostname || "").toLowerCase();

  function applyCosmeticShield() {
    if (document.getElementById("pakdm-cosmetic-css")) return;
    const style = document.createElement("style");
    style.id = "pakdm-cosmetic-css";
    style.textContent = [
      ".ad-banner, .ad-container, .ad-wrapper, .ad-slot, .adsbox, .adsbygoogle,",
      '[id^="google_ads_"], [id^="div-gpt-ad"], [class*="ad-banner"],',
      ".sponsored-post, .taboola-widget, .outbrain-widget,",
      "ytd-ad-slot-renderer, ytd-promoted-sparkles-web-renderer,",
      ".ytp-ad-module, .ytp-ad-overlay-container {",
      "  display: none !important;",
      "}"
    ].join("\n");
    (document.head || document.documentElement).appendChild(style);
  }

  chrome.storage.local.get(
    { adblockEnabled: true, whitelistedHosts: [] },
    (res) => {
      const list = Array.isArray(res.whitelistedHosts) ? res.whitelistedHosts : [];
      if (!res.adblockEnabled || (host && list.includes(host))) return;
      applyCosmeticShield();
    }
  );
})();
