//! Native Rust Ad-Block & Cosmetic Filter Engine powered by Brave's `adblock` crate (MPL-2.0).
//! Uses `adblock 0.13` `Engine::serialize()` / `Engine::deserialize()` with versioned `.dat`
//! binary caching, last-known-good `.bak` recovery, and automatic invalid-update rollback.

use adblock::lists::{FilterSet, ParseOptions};
use adblock::request::Request;
use adblock::Engine;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::path::Path;
use std::sync::{OnceLock, RwLock};

static ADBLOCK_ENGINE: OnceLock<RwLock<Engine>> = OnceLock::new();

const ENGINE_CACHE_SCHEMA_VERSION: u32 = 4;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i32)]
pub enum BlockKind {
    Allow = 0,
    Ad = 1,
    Tracker = 2,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct AdblockCacheStatus {
    pub version: u32,
    pub rules_hash: String,
    pub loaded_from: String, // "cache", "backup", "rebuilt"
    pub recovered_from_corruption: bool,
    pub extra_rules_count: usize,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct CacheMeta {
    version: u32,
    rules_hash: String,
    extra_rules_count: usize,
}

/// Known analytics / telemetry / tracker hosts classified separately for Shield stats.
const TRACKER_HOST_HINTS: &[&str] = &[
    "google-analytics.com",
    "googletagmanager.com",
    "scorecardresearch.com",
    "quantserve.com",
    "hotjar.com",
    "mixpanel.com",
    "segment.io",
    "segment.com",
    "amplitude.com",
    "sentry.io",
    "clarity.ms",
    "mc.yandex.ru",
    "connect.facebook.net",
    "pixel.facebook.com",
    "analytics.tiktok.com",
    "histats.com",
    "whos.amung.us",
    "acint.net",
    "matomo.",
    "bugsnag.com",
    "newrelic.com",
    "nr-data.net",
    "fullstory.com",
    "mouseflow.com",
    "crazyegg.com",
    "branch.io",
    "adjust.com",
    "appsflyer.com",
    "doubleverify.com",
    "moatads.com",
    "iasds01.com",
];

/// Built-in PakDM curated network, tracker, popunder, click-hijack & cosmetic ruleset.
/// Written in standard Adblock Plus / uBO filter syntax for `adblock-rust`.
const BUILTIN_RULES: &str = r#"
! --- Major Ad Networks & Ad Exchanges ---
||doubleclick.net^
||googlesyndication.com^
||googleadservices.com^
||googletagservices.com^
||adservice.google.com^
||pagead2.googlesyndication.com^
||tpc.googlesyndication.com^
||fundingchoicesmessages.google.com^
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
||mgid.co^
||revcontent.com^
||pubmatic.com^
||rubiconproject.com^
||openx.net^
||casalemedia.com^
||mediavine.com^
||adthrive.com^
||ezoic.net^
||sharethrough.com^
||indexww.com^
||33across.com^
||smartadserver.com^
||yieldmo.com^
||teads.tv^
||spotxchange.com^
||springserve.com^
||lkqd.net^
||stickyadstv.com^
||ads.yahoo.com^
||ads-twitter.com^
||ads.tiktok.com^
||ads.linkedin.com^
||ads.pinterest.com^
||ads.reddit.com^
||bidswitch.net^
||rlcdn.com^
||lijit.com^
||gumgum.com^
||undertone.com^
||kargo.com^
||triplelift.com^
||sovrn.com^
||media.net^
||contextweb.com^
||adition.com^
||zedo.com^
||infolinks.com^
||bidvertiser.com^
||chitika.net^
||buysellads.com^
||carbonads.net^
! --- Trackers & Telemetry ---
||googletagmanager.com^
||google-analytics.com^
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
||analytics.tiktok.com^
||histats.com^
||whos.amung.us^
||acint.net^
||nr-data.net^
||fullstory.com^
||mouseflow.com^
||crazyegg.com^
||doubleverify.com^
||moatads.com^
! --- Popunder, Click-Hijack, Push-Spam & Redirect Ad Networks ---
||popads.net^
||popcash.net^
||propellerads.com^
||adsterra.com^
||highperformanceformat.com^
||topcreativeformat.com^
||effectivegatecpm.com^
||profitabledisplaynetwork.com^
||pl16867032.trustedcpmrevenue.com^
||trustedcpmrevenue.com^
||exoclick.com^
||exosrv.com^
||realsrv.com^
||juicyads.com^
||trafficjunky.com^
||trafficstars.com^
||hilltopads.net^
||monetag.com^
||onclickalgo.com^
||onclickads.net^
||onclickperformance.com^
||alwingulla.com^
||adsrank.com^
||tsyndicate.com^
||magsrv.com^
||bidgear.com^
||adspyglass.com^
||acscdn.com^
||dtscout.com^
||twinrdsrv.com^
||a-ads.com^
||coinzilla.com^
||bitmedia.io^
||yllix.com^
||pushame.com^
||notifpush.com^
||pushwhy.com^
||al5sm.com^
||adskeeper.co.uk^
||adskeeper.com^
||adcash.com^
||aclk.adcash.com^
||clickadu.com^
||popunderjs.com^
||adtng.com^
||rezync.com^
||galaksion.com^
||evadav.com^
||richpush.co^
||richads.com^
||admaven.com^
||ad-maven.com^
||d222.net^
||onclkds.com^
||wpadmngr.com^
||betteradsystem.com^
||inpagepush.com^
||notix.io^
||izooto.com^
||chaturbate.com^$third-party
||stripchat.com^$third-party
||bongacams.com^$third-party
||livejasmin.com^$third-party
||camsoda.com^$third-party
||love-birdss^
! --- Observed Streaming / Torrent / Filehost Popunder & Click-Hijack Domains ---
||my.rtmark.net^
||rtmark.net^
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
||vidads.^
||adsco.re^
||adskeeper.org^
||trackwilltrk.com^
||tsyndicate.net^
||cdn-adn.rayjump.com^
||adtelligent.com^
||aniview.com^
||vdo.ai^
||primis.tech^
||connatix.com^
||revrtb.com^
||trafficforce.com^
||adspyglass.net^
||popmyads.com^
||popunder.net^
||clickaine.com^
||clksite.com^
||ad-score.com^
||reklamstore.com^
||poperblocker.com^$third-party
||pushcrew.com^
||onesignal.com^$third-party
||gravitec.net^
||sendpulse.com^$third-party
||subscribers.com^
||pushnami.com^
||webpushs.com^
||propush.me^
||pushub.net^
||monetizer101.com^
||skimresources.com^
||viglink.com^
||narrativ.com^
||adrecover.com^
||blockthrough.com^
||btloader.com^
||admiral.com^$third-party
||getadmiral.com^
||adlightning.com^
||confiant-integrations.net^
||eyeota.net^
||bluekai.com^
||krxd.net^
||demdex.net^
||omtrdc.net^
||2o7.net^
||chartbeat.com^
||parsely.com^
||taboolasyndication.com^
||outbrainimg.com^
! --- Common Ad & Popunder URL Patterns ---
/ads/banner
/adserver/
/pagead/
/doubleclick/
/popunder.js
/popads.js
/popunder/
/ad-overlay
/interstitial-ad
/tag.min.js$script,third-party
/invoke.js$script,third-party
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
##.ad-overlay
##.adsbox
##.adsbygoogle
##.popunder-overlay
##.interstitial-ad
##[id^="google_ads_"]
##[id^="div-gpt-ad"]
##[class*="ad-banner"]
##[class*="ad-container"]
##[id*="adbanner"]
##.sponsored-post
##.taboola-widget
##.outbrain-widget
##.mgid-widget
##.sticky-ad
##.floating-ad
##.video-ad-overlay
##iframe[src*="doubleclick.net"]
##iframe[src*="googlesyndication.com"]
##iframe[src*="adsterra"]
##iframe[src*="popads"]
##iframe[src*="propellerads"]
##iframe[src*="exoclick"]
##iframe[src*="hilltopads"]
##iframe[src*="monetag"]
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
    ".ad-overlay",
    ".adsbox",
    ".adsbygoogle",
    ".popunder-overlay",
    ".interstitial-ad",
    "[id^=\"google_ads_\"]",
    "[id^=\"div-gpt-ad\"]",
    "[class*=\"ad-banner\"]",
    "[id*=\"adbanner\"]",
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

fn hash_rules(extra_rules: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(ENGINE_CACHE_SCHEMA_VERSION.to_le_bytes());
    hasher.update(BUILTIN_RULES.as_bytes());
    hasher.update(b"\n--EXTRA--\n");
    hasher.update(extra_rules.as_bytes());
    hex::encode(hasher.finalize())
}

fn count_active_rules(text: &str) -> usize {
    text.lines()
        .filter(|l| {
            let t = l.trim();
            !t.is_empty() && !t.starts_with('!')
        })
        .count()
}

fn is_tracker_url(url: &str) -> bool {
    let lower = url.to_ascii_lowercase();
    TRACKER_HOST_HINTS.iter().any(|h| lower.contains(h))
}

/// Checks whether `url` loaded from `source_url` with `request_type` should be blocked.
pub fn should_block(url: &str, source_url: &str, request_type: &str) -> bool {
    check_block_kind(url, source_url, request_type) != BlockKind::Allow
}

/// Evaluates a request and classifies blocked hits into `Ad` vs `Tracker`.
pub fn check_block_kind(url: &str, source_url: &str, request_type: &str) -> BlockKind {
    let Ok(req) = Request::new(url, source_url, request_type, "") else {
        return BlockKind::Allow;
    };
    let Ok(guard) = engine_lock().read() else {
        return BlockKind::Allow;
    };
    let res = guard.check_network_request(&req);
    if res.filter.is_some() && res.exception.is_none() {
        if is_tracker_url(url) {
            BlockKind::Tracker
        } else {
            BlockKind::Ad
        }
    } else {
        BlockKind::Allow
    }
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

/// Appends custom EasyList-format rules (for user/network element-picker rules) at runtime.
pub fn reload_with_extra_rules(extra_rules_text: &str) -> usize {
    let extra_count = count_active_rules(extra_rules_text);
    let combined = format!("{BUILTIN_RULES}\n{extra_rules_text}");
    let new_engine = build_engine(&combined);
    if let Ok(mut guard) = engine_lock().write() {
        *guard = new_engine;
    }
    extra_count
}

/// Serializes the active filter engine into a compact binary snapshot (`.dat`)
/// using `adblock 0.13`'s `Engine::serialize()`.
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

/// Initializes the adblock engine from a versioned `.dat` cache inside `cache_dir`.
/// On corruption, automatically falls back to last-working `.dat.bak`, and if that
/// is also unusable, rebuilds cleanly from built-in + extra rules and re-persists.
pub fn init_cache_dir(cache_dir: &Path, extra_rules_text: &str) -> AdblockCacheStatus {
    let _ = std::fs::create_dir_all(cache_dir);
    let dat_path = cache_dir.join("adblock_rules.dat");
    let bak_path = cache_dir.join("adblock_rules.dat.bak");
    let meta_path = cache_dir.join("adblock_meta.json");

    let expected_hash = hash_rules(extra_rules_text);
    let extra_count = count_active_rules(extra_rules_text);

    let meta_matches = std::fs::read_to_string(&meta_path)
        .ok()
        .and_then(|s| serde_json::from_str::<CacheMeta>(&s).ok())
        .is_some_and(|m| {
            m.version == ENGINE_CACHE_SCHEMA_VERSION && m.rules_hash == expected_hash
        });

    let mut recovered = false;

    if meta_matches && dat_path.exists() {
        if let Ok(bytes) = std::fs::read(&dat_path) {
            if load_serialized_engine(&bytes).is_ok() {
                return AdblockCacheStatus {
                    version: ENGINE_CACHE_SCHEMA_VERSION,
                    rules_hash: expected_hash,
                    loaded_from: "cache".to_string(),
                    recovered_from_corruption: false,
                    extra_rules_count: extra_count,
                };
            }
            recovered = true;
        }
    } else if dat_path.exists() {
        // Check if existing file was corrupted vs version mismatch
        if let Ok(bytes) = std::fs::read(&dat_path) {
            let mut probe = Engine::default();
            if probe.deserialize(&bytes).is_err() {
                recovered = true;
            }
        }
    }

    // Attempt recovery from last-known-good `.dat.bak` when primary was corrupt
    // and hashes still match.
    if recovered && meta_matches && bak_path.exists() {
        if let Ok(bak_bytes) = std::fs::read(&bak_path) {
            if load_serialized_engine(&bak_bytes).is_ok() {
                let _ = write_atomic(&dat_path, &bak_bytes);
                return AdblockCacheStatus {
                    version: ENGINE_CACHE_SCHEMA_VERSION,
                    rules_hash: expected_hash,
                    loaded_from: "backup".to_string(),
                    recovered_from_corruption: true,
                    extra_rules_count: extra_count,
                };
            }
        }
    }

    // Rebuild fresh engine from built-in + extra rules and persist `.dat` + `.bak`
    let _ = reload_and_persist(cache_dir, extra_rules_text);
    AdblockCacheStatus {
        version: ENGINE_CACHE_SCHEMA_VERSION,
        rules_hash: expected_hash,
        loaded_from: "rebuilt".to_string(),
        recovered_from_corruption: recovered,
        extra_rules_count: extra_count,
    }
}

/// Rebuilds the engine with `extra_rules_text`, serializes via `Engine::serialize()`,
/// validates round-trip deserialization before committing, rotates `.dat` -> `.dat.bak`,
/// and writes atomically so invalid updates roll back cleanly.
pub fn reload_and_persist(
    cache_dir: &Path,
    extra_rules_text: &str,
) -> Result<AdblockCacheStatus, String> {
    let _ = std::fs::create_dir_all(cache_dir);
    let combined = format!("{BUILTIN_RULES}\n{extra_rules_text}");
    let new_engine = build_engine(&combined);
    let serialized = new_engine.serialize();
    if serialized.is_empty() {
        return Err("Engine::serialize() returned empty bytes".to_string());
    }

    // Verify serialized snapshot deserializes cleanly before committing!
    let mut verifier = Engine::default();
    verifier
        .deserialize(&serialized)
        .map_err(|e| format!("Serialized snapshot self-check failed: {e:?}"))?;

    let dat_path = cache_dir.join("adblock_rules.dat");
    let bak_path = cache_dir.join("adblock_rules.dat.bak");
    let meta_path = cache_dir.join("adblock_meta.json");

    if dat_path.exists() {
        let _ = std::fs::copy(&dat_path, &bak_path);
    }
    write_atomic(&dat_path, &serialized).map_err(|e| format!("Failed writing .dat: {e}"))?;
    if !bak_path.exists() {
        let _ = write_atomic(&bak_path, &serialized);
    }

    let rules_hash = hash_rules(extra_rules_text);
    let extra_count = count_active_rules(extra_rules_text);
    let meta = CacheMeta {
        version: ENGINE_CACHE_SCHEMA_VERSION,
        rules_hash: rules_hash.clone(),
        extra_rules_count: extra_count,
    };
    if let Ok(meta_bytes) = serde_json::to_vec_pretty(&meta) {
        let _ = write_atomic(&meta_path, &meta_bytes);
    }

    if let Ok(mut guard) = engine_lock().write() {
        *guard = new_engine;
    }

    Ok(AdblockCacheStatus {
        version: ENGINE_CACHE_SCHEMA_VERSION,
        rules_hash,
        loaded_from: "rebuilt".to_string(),
        recovered_from_corruption: false,
        extra_rules_count: extra_count,
    })
}

fn write_atomic(target: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = target.with_extension("tmp");
    std::fs::write(&tmp, bytes)?;
    if target.exists() {
        let _ = std::fs::remove_file(target);
    }
    std::fs::rename(&tmp, target)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    static ADBLOCK_TEST_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn blocks_known_ad_domains_and_generates_cosmetic_css() {
        let _guard = ADBLOCK_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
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
    fn classifies_ads_vs_trackers_accurately() {
        let _guard = ADBLOCK_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        assert_eq!(
            check_block_kind(
                "https://popads.net/pop.js",
                "https://example.com/",
                "script"
            ),
            BlockKind::Ad
        );
        assert_eq!(
            check_block_kind(
                "https://www.google-analytics.com/analytics.js",
                "https://example.com/",
                "script"
            ),
            BlockKind::Tracker
        );
        assert_eq!(
            check_block_kind(
                "https://example.com/main.js",
                "https://example.com/",
                "script"
            ),
            BlockKind::Allow
        );
    }

    #[test]
    fn serialize_and_reload_rejects_corrupt_snapshot() {
        let _guard = ADBLOCK_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let dat = serialize_engine();
        assert!(!dat.is_empty());
        assert!(load_serialized_engine(&dat).is_ok());
        assert!(load_serialized_engine(b"corrupt-bytes").is_err());
        assert!(should_block(
            "https://my.rtmark.net/gid.js",
            "https://example.com/",
            "script"
        ));
    }

    #[test]
    fn corrupt_dat_cache_recovers_from_backup_and_rebuilds_when_both_corrupt() {
        let _guard = ADBLOCK_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let dir = std::env::temp_dir().join(format!("pak_adblock_cache_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let extra = "||custom-banner.example^\n";
        let first = init_cache_dir(&dir, extra);
        assert_eq!(first.loaded_from, "rebuilt");
        assert!(should_block("https://custom-banner.example/ad.png", "https://site.test/", "image"));

        // Second init loads directly from cache
        let second = init_cache_dir(&dir, extra);
        assert_eq!(second.loaded_from, "cache");
        assert!(!second.recovered_from_corruption);

        // Corrupt primary `.dat` -> recovers cleanly from `.dat.bak`
        std::fs::write(dir.join("adblock_rules.dat"), b"CORRUPT_PRIMARY").unwrap();
        let third = init_cache_dir(&dir, extra);
        assert_eq!(third.loaded_from, "backup");
        assert!(third.recovered_from_corruption);
        assert!(should_block("https://custom-banner.example/ad.png", "https://site.test/", "image"));

        // Corrupt BOTH `.dat` and `.dat.bak` -> rebuilds cleanly without crashing
        std::fs::write(dir.join("adblock_rules.dat"), b"CORRUPT_1").unwrap();
        std::fs::write(dir.join("adblock_rules.dat.bak"), b"CORRUPT_2").unwrap();
        let fourth = init_cache_dir(&dir, extra);
        assert_eq!(fourth.loaded_from, "rebuilt");
        assert!(fourth.recovered_from_corruption);
        assert!(should_block("https://custom-banner.example/ad.png", "https://site.test/", "image"));

        // Reset engine back to default built-in rules so sibling tests see clean state
        let _ = reload_with_extra_rules("");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
