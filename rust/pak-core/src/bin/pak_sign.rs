//! Offline release manifest generator & Ed25519 signer for PakDM Safe OTA.
//! Usage:
//!   pak_sign pubkey <seed_hex_file>
//!   pak_sign manifest <seed_hex_file> <tag> <repo_slug> <assets_dir> <out_dir>

use ed25519_dalek::{Signer, SigningKey};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::io::Read;
use std::path::Path;

fn load_signing_key(seed_path: &Path) -> SigningKey {
    let raw = fs::read_to_string(seed_path).expect("Failed to read Ed25519 seed file");
    let bytes = hex::decode(raw.trim()).expect("Seed file must contain 64 hex chars (32 bytes)");
    let arr: [u8; 32] = bytes
        .try_into()
        .expect("Ed25519 seed must be exactly 32 bytes");
    SigningKey::from_bytes(&arr)
}

fn sha256_file(path: &Path) -> (u64, String) {
    let mut f = fs::File::open(path).expect("Failed to open asset");
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 65536];
    let mut total = 0u64;
    loop {
        let n = f.read(&mut buf).expect("Read error");
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        total += n as u64;
    }
    (total, hex::encode(hasher.finalize()))
}

fn verify_asset_structure(path: &Path, name: &str) {
    let mut f = fs::File::open(path).expect("Failed to open asset for structural check");
    let mut head = [0u8; 4];
    let n = f.read(&mut head).expect("Failed to read asset header");
    let lower = name.to_ascii_lowercase();
    if lower.ends_with(".exe") {
        assert!(n >= 2 && &head[..2] == b"MZ", "Invalid PE/EXE header in {name}");
    } else if lower.ends_with(".apk") {
        assert!(n >= 4 && &head[..4] == b"PK\x03\x04", "Invalid ZIP/APK header in {name}");
        let f2 = fs::File::open(path).expect("Failed to reopen APK");
        let mut z = zip::ZipArchive::new(f2).expect("Corrupt APK archive");
        assert!(
            z.by_name("AndroidManifest.xml").is_ok(),
            "APK missing AndroidManifest.xml: {name}"
        );
    } else if lower.ends_with(".zip") {
        assert!(n >= 4 && &head[..4] == b"PK\x03\x04", "Invalid ZIP header in {name}");
        let f2 = fs::File::open(path).expect("Failed to reopen ZIP");
        let _ = zip::ZipArchive::new(f2).expect("Corrupt ZIP archive");
    }
}

fn main() {
    let args: Vec<String> = env::args().collect();
    if args.len() < 3 {
        eprintln!("Usage:");
        eprintln!("  pak_sign pubkey <seed_hex_file>");
        eprintln!("  pak_sign manifest <seed_hex_file> <tag> <repo_slug> <assets_dir> <out_dir>");
        std::process::exit(2);
    }

    match args[1].as_str() {
        "pubkey" => {
            let key = load_signing_key(Path::new(&args[2]));
            println!("{}", hex::encode(key.verifying_key().to_bytes()));
        }
        "manifest" => {
            if args.len() < 7 {
                eprintln!("Missing arguments for manifest command.");
                std::process::exit(2);
            }
            let key = load_signing_key(Path::new(&args[2]));
            let tag = &args[3];
            let repo = &args[4];
            let assets_dir = Path::new(&args[5]);
            let out_dir = Path::new(&args[6]);
            fs::create_dir_all(out_dir).expect("Failed to create out_dir");

            let version_clean = tag.trim_start_matches(['v', 'V']);
            let mut assets_map: BTreeMap<String, serde_json::Value> = BTreeMap::new();
            let mut sums_lines: Vec<String> = Vec::new();

            let mut entries: Vec<_> = fs::read_dir(assets_dir)
                .expect("Failed to read assets_dir")
                .filter_map(|e| e.ok())
                .map(|e| e.path())
                .filter(|p| p.is_file())
                .collect();
            entries.sort();

            for path in entries {
                let name = path
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or_default()
                    .to_string();
                if !name.contains(version_clean)
                    || name.ends_with(".sig")
                    || name == "update-manifest.json"
                    || name == "SHA256SUMS.txt"
                {
                    continue;
                }
                verify_asset_structure(&path, &name);
                let (size, sha256) = sha256_file(&path);
                let url = format!("https://github.com/{repo}/releases/download/{tag}/{name}");
                sums_lines.push(format!("{sha256}  {name}"));
                let base_build: u64 = env::var("PAKDM_BUILD_NUMBER")
                    .ok()
                    .and_then(|v| v.trim().parse::<u64>().ok())
                    .unwrap_or(0);
                let version_code: Option<u64> = if name.ends_with(".apk") && base_build > 0 {
                    if name.contains("x86_64") {
                        Some(4000 + base_build)
                    } else if name.contains("arm64") {
                        Some(2000 + base_build)
                    } else if name.contains("armeabi-v7a") {
                        Some(1000 + base_build)
                    } else {
                        Some(base_build)
                    }
                } else {
                    None
                };
                let mut entry_obj = serde_json::Map::new();
                entry_obj.insert("size".into(), serde_json::json!(size));
                entry_obj.insert("sha256".into(), serde_json::json!(sha256));
                entry_obj.insert("url".into(), serde_json::json!(url));
                if let Some(vc) = version_code {
                    entry_obj.insert("version_code".into(), serde_json::json!(vc));
                }
                assets_map.insert(name, serde_json::Value::Object(entry_obj));
            }

            let manifest = serde_json::json!({
                "version": tag,
                "assets": assets_map,
            });
            let manifest_str = serde_json::to_string_pretty(&manifest).unwrap() + "\n";
            let sig_hex = hex::encode(key.sign(manifest_str.as_bytes()).to_bytes());

            fs::write(out_dir.join("update-manifest.json"), &manifest_str)
                .expect("Failed to write update-manifest.json");
            fs::write(out_dir.join("update-manifest.json.sig"), format!("{sig_hex}\n"))
                .expect("Failed to write update-manifest.json.sig");
            fs::write(out_dir.join("SHA256SUMS.txt"), sums_lines.join("\n") + "\n")
                .expect("Failed to write SHA256SUMS.txt");

            println!(
                "Signed {} assets for {} (pubkey: {})",
                sums_lines.len(),
                tag,
                hex::encode(key.verifying_key().to_bytes())
            );
        }
        other => {
            eprintln!("Unknown subcommand: {other}");
            std::process::exit(2);
        }
    }
}
