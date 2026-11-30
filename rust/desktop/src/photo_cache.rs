use crate::profile::Result;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::atomic::{AtomicUsize, Ordering},
};

pub type Catalog = BTreeMap<String, Value>;
const MAX_BYTES: u64 = 256 << 20;
const MAX_IMAGE: u64 = 12 << 20;

pub fn image_path(index: &Path, id: &str, revision: &str, preview: bool) -> PathBuf {
    let key = Sha256::digest(serde_json::to_vec(&(id, revision, preview)).unwrap());
    index.with_extension("images").join(format!("{key:x}.jpg"))
}

pub fn read(path: &Path) -> Option<Vec<u8>> {
    let file = fs::File::open(path).ok()?;
    let mut bytes = Vec::new();
    file.take(MAX_IMAGE + 1).read_to_end(&mut bytes).ok()?;
    (bytes.len() as u64 <= MAX_IMAGE && bytes.starts_with(&[0xff, 0xd8])).then_some(bytes)
}

pub fn write(path: &Path, jpeg: &[u8]) -> Result<()> {
    if jpeg.len() as u64 > MAX_IMAGE {
        return Ok(());
    }
    let dir = path.parent().ok_or("Missing image cache directory")?;
    fs::create_dir_all(dir)?;
    let mut temp = tempfile::NamedTempFile::new_in(dir)?;
    temp.write_all(jpeg)?;
    temp.persist(path)?;
    static WRITES: AtomicUsize = AtomicUsize::new(0);
    if WRITES.fetch_add(1, Ordering::Relaxed).is_multiple_of(16) {
        trim(dir)?;
    }
    Ok(())
}

fn trim(dir: &Path) -> Result<()> {
    let mut files = Vec::new();
    let mut total = 0;
    for entry in fs::read_dir(dir)?.flatten() {
        if entry.path().extension().is_none_or(|ext| ext != "jpg") {
            continue;
        }
        let Ok(meta) = entry.metadata() else { continue };
        total += meta.len();
        files.push((meta.modified().ok(), meta.len(), entry.path()));
    }
    files.sort_unstable();
    for (_, len, path) in files {
        if total <= MAX_BYTES {
            break;
        }
        if fs::remove_file(path).is_ok() {
            total -= len;
        }
    }
    Ok(())
}

#[cfg(target_os = "macos")]
pub(crate) fn import_legacy(root: &Path, index: &Path, device: &str, pairing: &str) -> Result<()> {
    use serde::Deserialize;
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct LegacyPair {
        #[serde(rename = "deviceID")]
        device: String,
        paired_since: f64,
    }
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Entry {
        library: LegacyPair,
        name: String,
        folder: String,
        relative_path: String,
        file_size: u64,
        modified_date: f64,
    }
    let digest = |s: &str| format!("{:x}", Sha256::digest(s.as_bytes()));
    let Ok(stamp) = pairing.parse::<u64>() else {
        return Ok(());
    };
    let dir = root.join(digest(device)).join(stamp.to_string());
    let Ok(file) = fs::File::open(dir.join("index.json")) else {
        return Ok(());
    };
    if file.metadata()?.len() > 48 << 20 {
        return Ok(());
    }
    let Ok(rows) = serde_json::from_reader::<_, Vec<Entry>>(std::io::BufReader::new(file)) else {
        return Ok(());
    };
    if rows.len() > 60000
        || rows
            .iter()
            .any(|row| row.library.device != device || row.library.paired_since.to_bits() != stamp)
    {
        return Ok(());
    }
    let mut catalog = Catalog::new();
    let mut budget = MAX_BYTES;
    let images = index.with_extension("images");
    fs::create_dir_all(&images)?;
    for row in rows {
        let path = row.relative_path.as_str();
        if path
            .split('/')
            .any(|p| p.is_empty() || p == "." || p == ".." || p.contains('\0'))
        {
            continue;
        }
        let id = digest(path);
        let modified = (row.modified_date + 978307200.) as u64;
        let revision = format!("{}-{modified}", row.file_size);
        let legacy_revision = format!("{stamp}-{}-{}", row.modified_date.to_bits(), row.file_size);
        for (size, preview) in [(320, false), (2048, true)] {
            let source = dir.join(format!(
                "{}.jpg",
                digest(&format!(
                    "{}:{device}:{legacy_revision}:{size}:{path}",
                    device.len()
                ))
            ));
            let Ok(meta) = fs::symlink_metadata(&source) else {
                continue;
            };
            if !meta.is_file() || meta.len() > budget.min(MAX_IMAGE) {
                continue;
            }
            let target = image_path(index, &id, &revision, preview);
            if fs::hard_link(source, target).is_ok() {
                budget -= meta.len();
            }
        }
        catalog.insert(id.clone(), serde_json::json!({"id":id,"revision":revision,"name":row.name,"album":row.folder,"size":format!("{} bytes",row.file_size),"modified":modified}));
    }
    crate::profile::save(index, &catalog)
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn imports_only_images_from_the_previous_pairing() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let id = "phone";
        let relative = "DCIM/Camera/sample.jpg";
        let digest = |s: &str| format!("{:x}", Sha256::digest(s.as_bytes()));
        let stamp = 100f64.to_bits().to_string();
        let dir = tmp.path().join(digest(id)).join(&stamp);
        fs::create_dir_all(&dir)?;
        let mut row = json!({"library":{"deviceID":id,"pairedSince":100.0},"name":"sample.jpg","relativePath":relative,"folder":"Camera","fileSize":4,"modifiedDate":2.0});
        crate::profile::save(&dir.join("index.json"), &[&row])?;
        let old_key = digest(&format!(
            "5:phone:{stamp}-{}-4:320:{relative}",
            2f64.to_bits()
        ));
        fs::write(dir.join(format!("{old_key}.jpg")), [0xff, 0xd8, 0xff, 0xd9])?;
        let index = tmp.path().join("gallery.json");
        import_legacy(tmp.path(), &index, id, &stamp)?;
        let gallery: Catalog = serde_json::from_slice(&fs::read(&index)?)?;
        let photo = &gallery[&digest(relative)];
        assert_eq!(photo["revision"], "4-978307202");
        assert!(read(&image_path(&index, &digest(relative), "4-978307202", false)).is_some());
        row["library"]["pairedSince"] = 99.0.into();
        crate::profile::save(&dir.join("index.json"), &[row])?;
        let other = tmp.path().join("other.json");
        import_legacy(tmp.path(), &other, id, &stamp)?;
        assert!(!other.exists());
        Ok(())
    }
}
