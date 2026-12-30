//! Native Rust Ad-Block & Cosmetic Filter Engine powered by Brave's `adblock` crate (MPL-2.0).
//! Uses `adblock 0.13` `Engine::serialize()` / `Engine::deserialize()` with versioned `.dat`
//! binary caching, last-known-good `.bak` recovery, and automatic invalid-update rollback.

use adblock::lists::{FilterSet, ParseOptions};
use adblock::request::Request;
use adblock::resources::{MimeType, Resource, ResourceType};
use adblock::Engine;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::path::Path;
use std::sync::{OnceLock, RwLock};

static ADBLOCK_ENGINE: OnceLock<RwLock<Engine>> = OnceLock::new();

const ENGINE_CACHE_SCHEMA_VERSION: u32 = 6;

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
    snapshot_sha256: String,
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
! --- Additional Popunder, Redirect & Promo Banner Domains ---
||boreytt.com^
||gosuge789.site^
||superkilat.link^
||100prob.com^
||juicyads.com^
||trafficjunky.com^
||trafficjunky.net^
||popcash.net^
||adsterra.com^
||adsterratools.com^
||highperformanceformat.com^
||topcreativeformat.com^
||effectivegatecpm.com^
||profitabledisplaynetwork.com^
! --- Scriptlets (uBO-compatible) ---
*##+js(no-window-open-if)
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
    ".iklan",
    ".iklan-top",
    ".iklan-bottom",
    "[class*=\"iklan\"]",
    "[id*=\"iklan\"]",
    ".widget_custom_html:has(> a[target=\"_blank\"] > img)",
    "[class*=\"banner\"]:has(> a[rel*=\"nofollow\"] > img)",
    ".sponsored-post",
    ".taboola-widget",
    ".outbrain-widget",
];

fn attach_scriptlet_resources(engine: &mut Engine) {
    let resources = vec![
        Resource {
            name: "no-window-open-if.js".to_string(),
            aliases: vec![],
            kind: ResourceType::Mime(MimeType::ApplicationJavascript),
            content: base64_encode(
                r#"(() => {
  // The document-start guard owns window.open and its teardown.
  // A rule can request stricter filtering without installing another wrapper.
  window.__pakdmBlockUnrequestedOpen = true;
})();"#,
            ),
            dependencies: vec![],
            permission: Default::default(),
        },
    ];
    engine.use_resources(resources);
}

fn base64_encode(input: &str) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as usize;
        let b1 = if chunk.len() > 1 { chunk[1] as usize } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as usize } else { 0 };
        out.push(TABLE[(b0 >> 2) & 0x3f] as char);
        out.push(TABLE[((b0 & 0x03) << 4) | ((b1 >> 4) & 0x0f)] as char);
        out.push(if chunk.len() > 1 { TABLE[((b1 & 0x0f) << 2) | ((b2 >> 6) & 0x03)] as char } else { '=' });
        out.push(if chunk.len() > 2 { TABLE[b2 & 0x3f] as char } else { '=' });
    }
    out
}

fn build_engine(list_text: &str) -> Engine {
    let mut set = FilterSet::new(false);
    set.add_filter_list(list_text.to_string(), ParseOptions::default());
    let mut engine = Engine::new_with_filter_set(set);
    attach_scriptlet_resources(&mut engine);
    engine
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

/// Detailed network check:
/// - `0`: no rule matched (unresolved)
/// - `1`: blocked as Ad
/// - `2`: blocked as Tracker
/// - `3`: explicitly allowed by exception rule (`@@||...`)
pub fn check_network_detail(url: &str, source_url: &str, request_type: &str) -> i32 {
    let Ok(req) = Request::new(url, source_url, request_type, "") else {
        return 0;
    };
    let Ok(guard) = engine_lock().read() else {
        return 0;
    };
    let res = guard.check_network_request(&req);
    if res.exception.is_some() {
        return 3;
    }
    if res.filter.is_some() {
        if is_tracker_url(url) {
            2
        } else {
            1
        }
    } else {
        0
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

/// Returns generic cosmetic CSS selectors for observed DOM classes and IDs via
/// `Engine::hidden_class_id_selectors` (respecting `generichide` and exceptions).
pub fn hidden_class_id_css(
    url: &str,
    classes: &[String],
    ids: &[String],
    exceptions: &[String],
) -> String {
    if classes.is_empty() && ids.is_empty() {
        return String::new();
    }
    let Ok(guard) = engine_lock().read() else {
        return String::new();
    };
    let res = guard.url_cosmetic_resources(url);
    if res.generichide {
        return String::new();
    }
    let mut all_exceptions = res.exceptions.clone();
    all_exceptions.extend(exceptions.iter().cloned());
    let selectors = guard.hidden_class_id_selectors(classes, ids, &all_exceptions);
    if selectors.is_empty() {
        return String::new();
    }
    format!("{} {{ display: none !important; }}", selectors.join(", "))
}

/// Returns uBO-compatible `+js(...)` scriptlets for `url`.
pub fn cosmetic_scriptlet_js(url: &str) -> String {
    let Ok(guard) = engine_lock().read() else {
        return String::new();
    };
    guard.url_cosmetic_resources(url).injected_script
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
    attach_scriptlet_resources(&mut candidate);
    *engine_lock().write().map_err(|_| "Engine unavailable")? = candidate;
    Ok(())
}

/// Initializes the adblock engine from a versioned `.dat` cache inside `cache_dir`.
/// On corruption, automatically falls back to last-working `.dat.bak`, and if that
/// is also unusable, rebuilds cleanly from built-in + extra rules and re-persists.
pub fn init_cache_dir(cache_dir: &Path, extra_rules_text: &str) -> AdblockCacheStatus {
    init_cache_dir_checked(cache_dir, extra_rules_text).unwrap_or_else(|_| AdblockCacheStatus {
        version: ENGINE_CACHE_SCHEMA_VERSION,
        rules_hash: hash_rules(extra_rules_text),
        loaded_from: "error".to_string(),
        recovered_from_corruption: false,
        extra_rules_count: count_active_rules(extra_rules_text),
    })
}

// All isolates in this process share one engine and one snapshot writer.
static CACHE_WRITER: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn verified_snapshot(dir: &Path, suffix: &str) -> Option<(CacheMeta, Vec<u8>)> {
    let meta: CacheMeta = serde_json::from_slice(
        &std::fs::read(dir.join(format!("adblock_meta.json{suffix}"))).ok()?,
    ).ok()?;
    if meta.version != ENGINE_CACHE_SCHEMA_VERSION || meta.rules_hash.is_empty() {
        return None;
    }
    let bytes = std::fs::read(dir.join(format!("adblock_rules.dat{suffix}"))).ok()?;
    if bytes.is_empty() || hex::encode(Sha256::digest(&bytes)) != meta.snapshot_sha256 {
        return None;
    }
    Some((meta, bytes))
}

// Metadata is the commit record. A torn pair can never pass verified_snapshot.
fn persist_pair(dir: &Path, suffix: &str, meta: &CacheMeta, bytes: &[u8]) -> Result<(), String> {
    let json = serde_json::to_vec_pretty(meta).map_err(|e| e.to_string())?;
    write_atomic(&dir.join(format!("adblock_rules.dat{suffix}")), bytes)
        .map_err(|e| format!("Failed writing snapshot: {e}"))?;
    write_atomic(&dir.join(format!("adblock_meta.json{suffix}")), &json)
        .map_err(|e| format!("Failed writing metadata: {e}"))?;
    Ok(())
}

pub fn init_cache_dir_checked(
    cache_dir: &Path,
    extra_rules_text: &str,
) -> Result<AdblockCacheStatus, String> {
    let _writer = CACHE_WRITER.lock().map_err(|_| "Cache writer unavailable")?;
    let expected = hash_rules(extra_rules_text);
    let mut damaged = cache_dir.join("adblock_rules.dat").exists();
    if let Some((meta, bytes)) = verified_snapshot(cache_dir, "") {
        if meta.rules_hash != expected {
            // Valid, but stale. Never substitute an older backup for a requested update.
            damaged = false;
        } else if load_serialized_engine(&bytes).is_ok() {
            return Ok(AdblockCacheStatus {
                version: meta.version, rules_hash: meta.rules_hash,
                loaded_from: "cache".to_owned(), recovered_from_corruption: false,
                extra_rules_count: meta.extra_rules_count,
            });
        }
    }
    if damaged {
        // A deserializable but unpaired primary (e.g. A bytes + B metadata)
        // must be rebuilt from the requested text, not adopted as a backup.
        let unpaired = std::fs::read(cache_dir.join("adblock_rules.dat"))
            .is_ok_and(|data| Engine::default().deserialize(&data).is_ok());
        if unpaired {
            let mut status = rebuild_locked(cache_dir, extra_rules_text)?;
            status.recovered_from_corruption = true;
            return Ok(status);
        }
        if let Some((meta, bytes)) = verified_snapshot(cache_dir, ".bak") {
            let mut candidate = Engine::default();
            if candidate.deserialize(&bytes).is_ok() {
                attach_scriptlet_resources(&mut candidate);
                persist_pair(cache_dir, "", &meta, &bytes)?;
                *engine_lock().write().map_err(|_| "Engine unavailable")? = candidate;
                return Ok(AdblockCacheStatus {
                    version: meta.version, rules_hash: meta.rules_hash,
                    loaded_from: "backup".to_owned(), recovered_from_corruption: true,
                    extra_rules_count: meta.extra_rules_count,
                });
            }
        }
    }
    let mut status = rebuild_locked(cache_dir, extra_rules_text)?;
    status.recovered_from_corruption = damaged;
    Ok(status)
}

pub fn reload_and_persist(
    cache_dir: &Path,
    extra_rules_text: &str,
) -> Result<AdblockCacheStatus, String> {
    let _writer = CACHE_WRITER.lock().map_err(|_| "Cache writer unavailable")?;
    rebuild_locked(cache_dir, extra_rules_text)
}

fn rebuild_locked(cache_dir: &Path, extra_rules_text: &str) -> Result<AdblockCacheStatus, String> {
    std::fs::create_dir_all(cache_dir)
        .map_err(|e| format!("Failed creating cache dir {}: {e}", cache_dir.display()))?;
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


    let rules_hash = hash_rules(extra_rules_text);
    let extra_count = count_active_rules(extra_rules_text);
    let meta = CacheMeta {
        version: ENGINE_CACHE_SCHEMA_VERSION,
        rules_hash: rules_hash.clone(),
        snapshot_sha256: hex::encode(Sha256::digest(&serialized)),
        extra_rules_count: extra_count,
    };
    if let Some((previous, bytes)) = verified_snapshot(cache_dir, "") {
        persist_pair(cache_dir, ".bak", &previous, &bytes)?;
    } else if verified_snapshot(cache_dir, ".bak").is_none() {
        persist_pair(cache_dir, ".bak", &meta, &serialized)?;
    }
    persist_pair(cache_dir, "", &meta, &serialized)?;
    *engine_lock().write().map_err(|_| "Engine unavailable")? = new_engine;
    Ok(AdblockCacheStatus {
        version: ENGINE_CACHE_SCHEMA_VERSION,
        rules_hash,
        loaded_from: "rebuilt".to_string(),
        recovered_from_corruption: false,
        extra_rules_count: extra_count,
    })
}

fn write_atomic(target: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = Path::new(&format!("{}.tmp", target.display())).to_path_buf();
    use std::io::Write;
    let mut file = std::fs::File::create(&tmp)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    drop(file);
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

    #[test]
    fn reject_torn_pairs_and_unlabelled_backups_on_both_starts() {
        let _guard = ADBLOCK_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let dir = std::env::temp_dir().join(format!("pak_torn_{}", std::process::id()));
        for failure in ["missing", "mixed", "bad-backup"] {
            let a = "||old-host.test^";
            let b = "||new-host.test^";
            reload_and_persist(&dir, a).unwrap();
            let expected = reload_and_persist(&dir, b).unwrap();
            let dat = dir.join("adblock_rules.dat");
            let backup = dir.join("adblock_rules.dat.bak");
            if failure == "mixed" {
                std::fs::copy(&backup, &dat).unwrap();
            } else {
                std::fs::write(&dat, b"bad").unwrap();
                if failure == "missing" {
                    std::fs::remove_file(dir.join("adblock_meta.json.bak")).unwrap();
                } else {
                    std::fs::copy(dir.join("adblock_meta.json"), dir.join("adblock_meta.json.bak")).unwrap();
                }
            }
            for _ in 0..2 {
                let actual = init_cache_dir_checked(&dir, b).unwrap();
                assert_eq!(expected.rules_hash, actual.rules_hash);
                assert!(should_block("https://new-host.test/x", "https://page.test", "image"));
                assert!(!should_block("https://old-host.test/x", "https://page.test", "image"));
            }
        }
        let _ = reload_with_extra_rules("");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn recovery_restores_backup_own_metadata_on_primary_corruption() {
        let _guard = ADBLOCK_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let dir = std::env::temp_dir().join(format!("pak_adblock_gen_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let rules_a = "||gen-a.example^\n";
        let rules_b = "||gen-b.example^\n||gen-b2.example^\n";

        let st_a = reload_and_persist(&dir, rules_a).unwrap();
        let st_b = reload_and_persist(&dir, rules_b).unwrap();
        assert_ne!(st_a.rules_hash, st_b.rules_hash);

        // Corrupt primary B `.dat` while `.dat.bak` holds A
        std::fs::write(dir.join("adblock_rules.dat"), b"CORRUPT_B").unwrap();
        let recovered = init_cache_dir_checked(&dir, rules_b).unwrap();
        assert_eq!(recovered.loaded_from, "backup");
        assert!(recovered.recovered_from_corruption);
        // Must report backup A's own hash and count, NOT B's
        assert_eq!(recovered.rules_hash, st_a.rules_hash);
        assert_eq!(recovered.extra_rules_count, st_a.extra_rules_count);
        assert!(should_block("https://gen-a.example/ad.js", "https://site.test/", "script"));
        assert!(!should_block("https://gen-b.example/ad.js", "https://site.test/", "script"));

        let _ = reload_with_extra_rules("");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn hidden_class_id_css_and_explicit_exception_detail() {
        let _guard = ADBLOCK_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let _ = reload_with_extra_rules("##.promo-slot-xyz\n@@||allowed-ad.example^\n||allowed-ad.example^");
        let css = hidden_class_id_css(
            "https://example.com/page",
            &["promo-slot-xyz".to_string(), "normal-box".to_string()],
            &[],
            &[],
        );
        assert!(css.contains(".promo-slot-xyz"));
        assert_eq!(
            check_network_detail("https://allowed-ad.example/a.js", "https://example.com/", "script"),
            3
        );
        let _ = reload_with_extra_rules("");
    }
}
