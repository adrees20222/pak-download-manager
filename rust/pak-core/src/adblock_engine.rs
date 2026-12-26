//! Native Rust Ad-Block & Cosmetic Filter Engine powered by Brave's `adblock` crate (MPL-2.0).
//! Supports Adblock Plus / EasyList / EasyPrivacy network blocking and CSS element-hiding rules.

use adblock::lists::{FilterSet, ParseOptions};
use adblock::request::Request;
use adblock::Engine;
use std::sync::{OnceLock, RwLock};

static ADBLOCK_ENGINE: OnceLock<RwLock<Engine>> = OnceLock::new();

/// Built-in EasyList/EasyPrivacy-compatible starter ruleset (network + cosmetic selectors).
/// Attribution: Rules follow Adblock Plus / EasyList syntax (GPLv3 / CC BY-SA 3.0 compatible).
const BUILTIN_RULES: &str = r#"
! --- Major Ad Networks & Trackers ---
||doubleclick.net^
||googlesyndication.com^
||googleadservices.com^
||googletagservices.com^
||googletagmanager.com^
||google-analytics.com^
||adservice.google.com^
||pagead2.googlesyndication.com^
||tpc.googlesyndication.com^
||amazon-adsystem.com^
||adnxs.com^
||adsrvr.org^
||advertising.com^
||adform.net^
||adroll.com^
||criteo.com^
||criteo.net^
||outbrain.com^
||taboola.com^
||mgid.com^
||revcontent.com^
||pubmatic.com^
||rubiconproject.com^
||openx.net^
||casalemedia.com^
||mediavine.com^
||scorecardresearch.com^
||quantserve.com^
||hotjar.com^
||mixpanel.com^
||segment.io^
||segment.com^
||amplitude.com^
||sentry.io^
||clarity.ms^
||mc.yandex.ru^
||connect.facebook.net^$third-party
||pixel.facebook.com^
||ads.tiktok.com^
||analytics.tiktok.com^
||ads-twitter.com^
||ads.yahoo.com^
||popads.net^
||popcash.net^
||propellerads.com^
||adsterra.com^
||highperformanceformat.com^
||topcreativeformat.com^
||exoclick.com^
||juicyads.com^
||trafficjunky.com^
||hilltopads.net^
||monetag.com^
||onclickalgo.com^
||alwingulla.com^
||adsrank.com^
||exosrv.com^
||realsrv.com^
||tsyndicate.com^
||magsrv.com^
||bidgear.com^
||trafficstars.com^
||adspyglass.com^
||onclickperformance.com^
||acscdn.com^
||dtscout.com^
||twinrdsrv.com^
||a-ads.com^
||coinzilla.com^
||bitmedia.io^
||yllix.com^
||pushame.com^
||notifpush.com^
||adskeeper.co.uk^
||adskeeper.com^
||mgid.co^
||chaturbate.com^$third-party
||stripchat.com^$third-party
||bongacams.com^$third-party
||livejasmin.com^$third-party
||camsoda.com^$third-party
||love-birdss^
! --- Observed Popunder / Click-Hijack / Fingerprinting Domains ---
||my.rtmark.net^
||llvpn.com^
||luugy.com^
||ads.mixrootmod.com^
||gm.irruptbutment.com^
||abscloud.org^
||static.nresystems.com^
||directyp.org^
||vinnyvower.cfd^
||potencetoph.cfd^
||ixoraarsheen.rest^
||popunderjs.com^
||clickadu.com^
||adcash.com^
||adtng.com^
||rezync.com^
||histats.com^
||whos.amung.us^
||acint.net^
||pushwhy.com^
||al5sm.com^
! --- Common Ad URL Patterns ---
/ads/banner
/adserver/
/pagead/
/doubleclick/
/tag.min.js$script,third-party
js_build=iclick
||youtube.com/pagead/
||youtube.com/api/stats/ads
||youtube.com/ptracking
||youtube.com/get_midroll_
! --- Cosmetic Element Hiding ---
##.ad-banner
##.ad-container
##.ad-wrapper
##.ad-slot
##.adsbox
##.adsbygoogle
##[id^="google_ads_"]
##[id^="div-gpt-ad"]
##[class*="ad-banner"]
##.sponsored-post
##.taboola-widget
##.outbrain-widget
youtube.com##ytd-ad-slot-renderer
youtube.com##ytd-promoted-sparkles-web-renderer
youtube.com##.ytp-ad-module
youtube.com##.ytp-ad-overlay-container
"#;

const GENERIC_COSMETIC_SELECTORS: &[&str] = &[
    ".ad-banner",
    ".ad-container",
    ".ad-wrapper",
    ".ad-slot",
    ".adsbox",
    ".adsbygoogle",
    "[id^=\"google_ads_\"]",
    "[id^=\"div-gpt-ad\"]",
    "[class*=\"ad-banner\"]",
    ".sponsored-post",
    ".taboola-widget",
    ".outbrain-widget",
];

fn build_engine(list_text: &str) -> Engine {
    let mut set = FilterSet::new(false);
    set.add_filter_list(list_text.to_string(), ParseOptions::default());
    Engine::new_with_filter_set(set)
}

fn engine_lock() -> &'static RwLock<Engine> {
    ADBLOCK_ENGINE.get_or_init(|| RwLock::new(build_engine(BUILTIN_RULES)))
}

/// Checks whether `url` loaded from `source_url` with `request_type` should be blocked.
pub fn should_block(url: &str, source_url: &str, request_type: &str) -> bool {
    let Ok(req) = Request::new(url, source_url, request_type, "") else {
        return false;
    };
    let Ok(guard) = engine_lock().read() else {
        return false;
    };
    let res = guard.check_network_request(&req);
    res.filter.is_some() && res.exception.is_none()
}

/// Returns CSS hiding rules (`selector1, selector2 { display: none !important; }`) for `url`.
pub fn cosmetic_css(url: &str) -> String {
    let Ok(guard) = engine_lock().read() else {
        return String::new();
    };
    let res = guard.url_cosmetic_resources(url);
    let mut selectors: Vec<&str> = res.hide_selectors.iter().map(String::as_str).collect();
    if !res.generichide {
        selectors.extend_from_slice(GENERIC_COSMETIC_SELECTORS);
    }
    if selectors.is_empty() {
        return String::new();
    }
    format!("{} {{ display: none !important; }}", selectors.join(", "))
}

/// Appends custom EasyList-format rules (for user/subscription updates) at runtime.
pub fn reload_with_extra_rules(extra_rules_text: &str) -> usize {
    let extra_count = extra_rules_text
        .lines()
        .filter(|l| {
            let t = l.trim();
            !t.is_empty() && !t.starts_with('!')
        })
        .count();
    let combined = format!("{BUILTIN_RULES}\n{extra_rules_text}");
    let new_engine = build_engine(&combined);
    if let Ok(mut guard) = engine_lock().write() {
        *guard = new_engine;
    }
    extra_count
}

/// Serializes the active filter engine into a compact binary snapshot (`.dat`).
pub fn serialize_engine() -> Vec<u8> {
    let Ok(guard) = engine_lock().read() else {
        return Vec::new();
    };
    guard.serialize()
}

/// Restores a previously serialized `.dat` snapshot, returning `Err` and leaving
/// the existing engine untouched if the snapshot is corrupt or incompatible.
pub fn load_serialized_engine(bytes: &[u8]) -> Result<(), String> {
    if bytes.is_empty() {
        return Err("empty adblock snapshot".to_string());
    }
    let mut candidate = Engine::default();
    candidate
        .deserialize(bytes)
        .map_err(|e| format!("corrupt adblock snapshot: {e:?}"))?;
    if let Ok(mut guard) = engine_lock().write() {
        *guard = candidate;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blocks_known_ad_domains_and_generates_cosmetic_css() {
        assert!(should_block(
            "https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js",
            "https://example.com/",
            "script"
        ));
        assert!(should_block(
            "https://popads.net/pop.js",
            "https://example.com/",
            "script"
        ));
        assert!(should_block(
            "https://llvpn.com/tag.min.js",
            "https://vegamoviez.im/page/2/",
            "script"
        ));
        assert!(should_block(
            "https://my.rtmark.net/gid.js",
            "https://vegamoviez.im/page/2/",
            "script"
        ));
        assert!(should_block(
            "https://luugy.com/5/1234/?js_build=iclick-v1.2046.0",
            "https://nexdrive.beer/",
            "script"
        ));
        assert!(should_block(
            "https://ads.mixrootmod.com/js/vgm.js",
            "https://vegamoviez.im/",
            "script"
        ));
        assert!(should_block(
            "https://oxanic.ixoraarsheen.rest/pop",
            "https://two.vegadrive.me/",
            "script"
        ));
        assert!(!should_block(
            "https://example.com/assets/app.js",
            "https://example.com/",
            "script"
        ));
        let css = cosmetic_css("https://example.com/article");
        assert!(css.contains(".adsbygoogle"));
        assert!(css.contains("display: none !important"));
    }

    #[test]
    fn serialize_and_reload_rejects_corrupt_snapshot() {
        let dat = serialize_engine();
        assert!(!dat.is_empty());
        assert!(load_serialized_engine(&dat).is_ok());
        assert!(load_serialized_engine(b"corrupt-bytes").is_err());
        // Engine remains functional after rejected corrupt snapshot
        assert!(should_block(
            "https://my.rtmark.net/gid.js",
            "https://example.com/",
            "script"
        ));
    }
}
