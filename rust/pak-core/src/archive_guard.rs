use crate::error::PakError;
use std::io::Read;
use std::path::{Component, Path, PathBuf};
use zip::ZipArchive;

pub struct ArchiveGuardLimits {
    pub max_total_bytes: u64,
    pub max_files: usize,
    pub max_compression_ratio: u64,
}

impl Default for ArchiveGuardLimits {
    fn default() -> Self {
        Self {
            max_total_bytes: 2 * 1024 * 1024 * 1024, // 2 GiB
            max_files: 5000,
            max_compression_ratio: 100, // Reject >100:1 Zip bombs
        }
    }
}

/// Safely extracts a `.zip` archive with Zip-bomb, path-traversal, and symlink guards.
pub fn safe_extract_zip(
    zip_path: &Path,
    dest_dir: &Path,
    limits: &ArchiveGuardLimits,
) -> Result<Vec<PathBuf>, PakError> {
    let file = std::fs::File::open(zip_path)?;
    let mut archive = ZipArchive::new(file)
        .map_err(|e| PakError::Io(std::io::Error::new(std::io::ErrorKind::InvalidData, e)))?;

    if archive.len() > limits.max_files {
        return Err(PakError::InvalidUrl(format!(
            "Archive exceeds max file limit ({})",
            limits.max_files
        )));
    }

    std::fs::create_dir_all(dest_dir)?;
    let canonical_dest = std::fs::canonicalize(dest_dir)?;
    let mut total_written = 0u64;
    let mut extracted = Vec::new();

    for i in 0..archive.len() {
        let mut entry = archive
            .by_index(i)
            .map_err(|e| PakError::Io(std::io::Error::new(std::io::ErrorKind::InvalidData, e)))?;

        if entry.is_symlink() {
            return Err(PakError::InvalidUrl("Symlink entries are blocked for safety".into()));
        }

        let Some(rel) = entry.enclosed_name() else {
            return Err(PakError::InvalidUrl("Path traversal entry blocked".into()));
        };
        if rel.components().any(|c| matches!(c, Component::ParentDir | Component::RootDir | Component::Prefix(_))) {
            return Err(PakError::InvalidUrl("Unsafe archive path blocked".into()));
        }

        let out_path = canonical_dest.join(&rel);
        if entry.is_dir() {
            std::fs::create_dir_all(&out_path)?;
            continue;
        }

        let declared = entry.size();
        let compressed = entry.compressed_size().max(1);
        if declared > 1024 * 1024 && (declared / compressed) > limits.max_compression_ratio {
            return Err(PakError::InvalidUrl("Zip-bomb compression ratio detected".into()));
        }

        if let Some(parent) = out_path.parent() {
            // Reject any pre-existing symlink/junction along the target path
            // before creating directories or writing files.
            let mut probe = canonical_dest.clone();
            if let Some(rel_parent) = rel.parent() {
                for comp in rel_parent.components() {
                    probe.push(comp);
                    if let Ok(meta) = std::fs::symlink_metadata(&probe) {
                        if meta.file_type().is_symlink() {
                            return Err(PakError::InvalidUrl(
                                "Symlink/junction directory in destination blocked".into(),
                            ));
                        }
                    }
                }
            }
            std::fs::create_dir_all(parent)?;
            let canon_parent = std::fs::canonicalize(parent)?;
            if !canon_parent.starts_with(&canonical_dest) {
                return Err(PakError::InvalidUrl(
                    "Destination directory escapes archive root".into(),
                ));
            }
        }

        let mut out_file = std::fs::File::create(&out_path)?;
        let mut buf = [0u8; 32768];
        loop {
            let n = entry.read(&mut buf)?;
            if n == 0 {
                break;
            }
            total_written += n as u64;
            if total_written > limits.max_total_bytes {
                return Err(PakError::InvalidUrl("Archive exceeded max uncompressed size".into()));
            }
            std::io::Write::write_all(&mut out_file, &buf[..n])?;
        }
        extracted.push(out_path);
    }

    Ok(extracted)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use zip::write::SimpleFileOptions;

    #[test]
    fn blocks_path_traversal_and_extracts_safe_zip() {
        let tmp = std::env::temp_dir().join("pakdm_zip_test");
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();

        let safe_zip = tmp.join("safe.zip");
        {
            let f = std::fs::File::create(&safe_zip).unwrap();
            let mut zw = zip::ZipWriter::new(f);
            zw.start_file("hello.txt", SimpleFileOptions::default()).unwrap();
            zw.write_all(b"safe content").unwrap();
            zw.finish().unwrap();
        }
        let out_dir = tmp.join("out");
        let files = safe_extract_zip(&safe_zip, &out_dir, &ArchiveGuardLimits::default()).unwrap();
        assert_eq!(files.len(), 1);
        assert_eq!(std::fs::read_to_string(&files[0]).unwrap(), "safe content");

        let evil_zip = tmp.join("evil.zip");
        {
            let f = std::fs::File::create(&evil_zip).unwrap();
            let mut zw = zip::ZipWriter::new(f);
            zw.start_file("../escape.txt", SimpleFileOptions::default()).unwrap();
            zw.write_all(b"bad").unwrap();
            zw.finish().unwrap();
        }
        assert!(safe_extract_zip(&evil_zip, &out_dir, &ArchiveGuardLimits::default()).is_err());

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
