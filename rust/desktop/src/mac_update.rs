//! Only archives signed by the installed app's certificate can replace it.
use crate::profile::Result;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    ffi::CString,
    fs,
    os::unix::ffi::OsStrExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::Mutex,
};

static INSTALLING: Mutex<()> = Mutex::new(());
const BASE: &str = "https://github.com/anwarulislam/nearo/releases";
fn version(value: &str) -> Result<[u32; 3]> {
    value
        .split('.')
        .map(str::parse)
        .collect::<std::result::Result<Vec<u32>, _>>()?
        .try_into()
        .map_err(|_| "Invalid release version".into())
}
fn app() -> Result<PathBuf> {
    std::env::current_exe()?
        .ancestors()
        .find(|p| p.extension().is_some_and(|e| e == "app"))
        .map(Path::to_owned)
        .ok_or_else(|| "Open the installed Nearo app to check for updates".into())
}
fn download(url: &str, limit: u64, path: &Path) -> Result<()> {
    for attempt in 0..2 {
        let status = Command::new("/usr/bin/curl")
            .args([
                "--fail",
                "--silent",
                "--show-error",
                "--location",
                "--proto",
                "=https",
                "--proto-redir",
                "=https",
                "--max-time",
                "90",
                "--max-filesize",
                &limit.to_string(),
                "--output",
            ])
            .arg(path)
            .arg(url)
            .status()?;
        if status.success() && fs::metadata(path)?.len() <= limit {
            return Ok(());
        }
        // A new request writes the whole file after an interrupted transfer.
        if attempt != 0 || !matches!(status.code(), Some(18 | 28 | 55 | 56 | 92)) {
            break;
        }
    }
    Err("Could not download the Nearo release".into())
}
struct Release {
    version: String,
    name: String,
    size: u64,
    digest: String,
}
fn latest(dir: &Path) -> Result<Option<Release>> {
    let file = dir.join("manifest");
    download(
        &format!("{BASE}/latest/download/latest.json"),
        262144,
        &file,
    )?;
    let feed: Value = serde_json::from_slice(&fs::read(file)?)?;
    let v = feed["version"].as_str().ok_or("Missing release version")?;
    let this = app()?;
    let info = plist::Value::from_file(this.join("Contents/Info.plist"))?;
    let installed = info
        .as_dictionary()
        .and_then(|d| d.get("CFBundleShortVersionString"))
        .and_then(plist::Value::as_string)
        .ok_or("Missing installed version")?;
    if version(v)? <= version(installed)? {
        return Ok(None);
    }
    let arch = if cfg!(target_arch = "aarch64") {
        "AppleSilicon"
    } else {
        "Intel"
    };
    let asset = &feed["archives"][arch];
    let name = format!("Nearo-{v}-{arch}.zip");
    let size = asset["size"]
        .as_u64()
        .filter(|s| (1..=64 * 1024 * 1024).contains(s))
        .ok_or("Invalid release size")?;
    let digest = asset["sha256"]
        .as_str()
        .filter(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
        .ok_or("Invalid release checksum")?;
    if feed["tag"] != format!("v{v}") || asset["name"] != name {
        return Err("Unexpected release archive".into());
    }
    Ok(Some(Release {
        version: v.into(),
        name,
        size,
        digest: digest.to_ascii_lowercase(),
    }))
}
pub fn check(shared: &crate::workspace::Shared) -> Result<Value> {
    let dir = tempfile::tempdir()?;
    let available = latest(dir.path())?.map(|r| r.version);
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)?
        .as_secs();
    shared.lock().unwrap().profile.update(|p| {
        p.available_update = available.clone();
        p.last_update_check = now;
    })?;
    Ok(serde_json::json!({"available":available}))
}
pub(crate) async fn schedule(shared: crate::workspace::Shared) {
    use std::time::{Duration, SystemTime, UNIX_EPOCH};
    tokio::time::sleep(Duration::from_secs(30)).await;
    loop {
        let due = {
            let ws = shared.lock().unwrap();
            let prefs = &ws.profile.prefs;
            let now = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs();
            prefs.auto_update.unwrap_or(true)
                && now.saturating_sub(prefs.last_update_check) >= 86400
        };
        if due {
            let state = shared.clone();
            let _ = tokio::task::spawn_blocking(move || check(&state)).await;
        }
        tokio::time::sleep(Duration::from_secs(3600)).await;
    }
}
fn signing_cert(bundle: &Path) -> Result<Vec<u8>> {
    let dir = tempfile::tempdir()?;
    let result = Command::new("/usr/bin/codesign")
        .current_dir(dir.path())
        .args(["-d", "--extract-certificates"])
        .arg(bundle)
        .output()?;
    if !result.status.success() {
        return Err("Cannot read the app signature".into());
    }
    fs::read(dir.path().join("codesign0"))
        .map_err(|_| "Automatic installation requires a certificate-signed Nearo app".into())
}
fn validate(candidate: &Path, installed: &Path, expected: &str) -> Result<()> {
    let cert = signing_cert(installed)?;
    let result = Command::new("/usr/bin/codesign")
        .args(["--verify", "--deep", "--strict", "--all-architectures"])
        .arg(candidate)
        .output()?;
    if !result.status.success() || signing_cert(candidate)? != cert {
        return Err("Update signature does not match the installed Nearo".into());
    }
    let info = plist::Value::from_file(candidate.join("Contents/Info.plist"))?;
    let info = info.as_dictionary().ok_or("Invalid app metadata")?;
    let field = |k| info.get(k).and_then(plist::Value::as_string);
    if field("CFBundleIdentifier") != Some("com.anwar.Nearo")
        || field("CFBundleShortVersionString") != Some(expected)
        || field("CFBundleExecutable") != Some("Nearo")
    {
        return Err("Update bundle or version mismatch".into());
    }
    let arch = if cfg!(target_arch = "aarch64") {
        "arm64"
    } else {
        "x86_64"
    };
    if !Command::new("/usr/bin/lipo")
        .arg(candidate.join("Contents/MacOS/Nearo"))
        .args(["-verify_arch", arch])
        .status()?
        .success()
    {
        return Err("Wrong update architecture".into());
    }
    Ok(())
}
pub fn install(expected: &str) -> Result<()> {
    let _install = INSTALLING
        .try_lock()
        .map_err(|_| "An update is already running")?;
    let installed = app()?;
    let stage = tempfile::Builder::new()
        .prefix(".Nearo-update-")
        .tempdir_in(installed.parent().ok_or("Invalid app path")?)?;
    let release = latest(stage.path())?
        .filter(|r| r.version == expected)
        .ok_or("Check for the current update first")?;
    signing_cert(&installed)?;
    let zip = stage.path().join("release.zip");
    download(
        &format!("{BASE}/download/v{}/{}", release.version, release.name),
        release.size,
        &zip,
    )?;
    if fs::metadata(&zip)?.len() != release.size
        || format!("{:x}", Sha256::digest(fs::read(&zip)?)) != release.digest
    {
        return Err("Update checksum mismatch".into());
    }
    let expanded = stage.path().join("expanded");
    fs::create_dir(&expanded)?;
    let result = Command::new("/usr/bin/ditto")
        .args(["-x", "-k"])
        .arg(&zip)
        .arg(&expanded)
        .status()?;
    let candidate = expanded.join("Nearo.app");
    if !result.success() || fs::symlink_metadata(&candidate)?.file_type().is_symlink() {
        return Err("Invalid update archive".into());
    }
    validate(&candidate, &installed, expected)?;
    // APFS exchanges the bundle names atomically. The old app stays in the
    // private staging directory until the replacement has launched.
    let a = CString::new(candidate.as_os_str().as_bytes())?;
    let b = CString::new(installed.as_os_str().as_bytes())?;
    extern "C" {
        fn renamex_np(a: *const std::ffi::c_char, b: *const std::ffi::c_char, flags: u32) -> i32;
    }
    if unsafe { renamex_np(a.as_ptr(), b.as_ptr(), 2) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    let launch = Command::new("/bin/sh")
        .args([
            "-c",
            "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open -n -a \"$2\"",
            "nearo-update",
            &std::process::id().to_string(),
        ])
        .arg(&installed)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
    if let Err(e) = launch {
        if unsafe { renamex_np(a.as_ptr(), b.as_ptr(), 2) } != 0 {
            let _ = stage.keep();
        }
        return Err(e.into());
    }
    drop(stage);
    std::thread::spawn(|| {
        std::thread::sleep(std::time::Duration::from_millis(500));
        std::process::exit(0)
    });
    Ok(())
}
#[cfg(test)]
mod tests {
    #[test]
    fn verify_update_bundle() {
        if let Some(dir) = std::env::var_os("NEARO_SIGNED_TEST_BUNDLES") {
            let dir = std::path::PathBuf::from(dir);
            assert!(super::validate(&dir.join("new.app"), &dir.join("old.app"), "1.0.1").is_ok());
            assert!(super::validate(&dir.join("new.app"), &dir.join("old.app"), "2.0.0").is_err());
            assert!(
                super::validate(&dir.join("modified.app"), &dir.join("old.app"), "1.0.1").is_err()
            );
        }
    }
}
