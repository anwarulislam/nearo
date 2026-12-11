//! Optional wireless-debugging storage. The owner selects an address for a
//! specific paired phone. Android's platform tools retain their own trust keys.
use crate::{
    transfer::LIMIT,
    workspace::{Shared, Workspace},
};
use ssh2::{FileStat, OpenFlags};
use std::{
    io::{self, Seek, SeekFrom, Write},
    net::SocketAddr,
    path::{Component, Path, PathBuf},
    sync::{Arc, Mutex, Weak},
    time::Duration,
};
use tokio::{io::AsyncReadExt, process::Command, runtime::Handle, time::timeout};
use uuid::Uuid;

pub const ROOT: &str = "/storage/emulated/0";
#[derive(Clone)]
pub struct Adb {
    program: PathBuf,
    serial: String,
    id: String,
    generation: Uuid,
    epoch: Uuid,
    state: Weak<Mutex<Workspace>>,
    rt: Handle,
}
impl Adb {
    pub(crate) fn program() -> PathBuf {
        #[cfg(target_os = "macos")]
        {
            let known = [
                dirs::home_dir()
                    .unwrap_or_default()
                    .join("Library/Android/sdk/platform-tools/adb"),
                "/opt/homebrew/bin/adb".into(),
                "/usr/local/bin/adb".into(),
            ];
            let path = std::env::var_os("PATH").unwrap_or_default();
            if let Some(program) = known
                .into_iter()
                .chain(std::env::split_paths(&path).map(|dir| dir.join("adb")))
                .find(|p| p.is_file())
            {
                return program;
            }
        }
        "adb".into()
    }

    pub fn connect(
        state: &Shared,
        id: &str,
        generation: Uuid,
        epoch: Uuid,
        addr: SocketAddr,
    ) -> io::Result<Self> {
        let program = Self::program();
        let fs = Self {
            program,
            serial: addr.to_string(),
            id: id.to_owned(),
            generation,
            epoch,
            state: Arc::downgrade(state),
            rt: Handle::current(),
        };
        fs.active()?;
        fs.run(&["connect", &fs.serial], 4096)?;
        if fs.run(&["-s", &fs.serial, "get-state"], 128)?.trim_ascii() != b"device" {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Authorize this computer in Android wireless debugging",
            ));
        }
        Ok(fs)
    }
    fn active(&self) -> io::Result<()> {
        let state = self
            .state
            .upgrade()
            .ok_or_else(|| io::Error::other("Phone host stopped"))?;
        let ws = state.lock().unwrap();
        if !ws.pairing_matches(&self.id, self.generation, self.epoch)
            || !ws.profile.prefs.paired[&self.id].use_adb
            || ws.profile.prefs.paired[&self.id]
                .adb
                .as_ref()
                .map(ToString::to_string)
                .as_deref()
                != Some(&self.serial)
        {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Phone pairing or storage settings changed",
            ));
        }
        Ok(())
    }
    fn command(&self, args: &[&str]) -> Command {
        let mut cmd = Command::new(&self.program);
        cmd.args(args)
            .kill_on_drop(true)
            .stdin(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped());
        cmd
    }
    fn run(&self, args: &[&str], limit: usize) -> io::Result<Vec<u8>> {
        self.active()?;
        self.rt.block_on(async {
            timeout(Duration::from_secs(30), async {
                let mut child = self.command(args).spawn()?;
                let mut bytes = Vec::new();
                child
                    .stdout
                    .take()
                    .unwrap()
                    .take(limit as u64 + 1)
                    .read_to_end(&mut bytes)
                    .await?;
                if bytes.len() > limit {
                    return Err(io::Error::other("Phone response exceeds limit"));
                }
                let status = child.wait().await?;
                if !status.success() {
                    return Err(match status.code() {
                        Some(44) => io::ErrorKind::NotFound.into(),
                        Some(45) => io::ErrorKind::PermissionDenied.into(),
                        _ => io::Error::other("Android rejected the storage operation"),
                    });
                }
                self.active()?;
                Ok(bytes)
            })
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "Android storage timed out"))?
        })
    }
    fn shell(&self, script: &str, limit: usize) -> io::Result<Vec<u8>> {
        self.run(&["-s", &self.serial, "shell", "-T", script], limit)
    }
    fn path(&self, path: &Path) -> io::Result<String> {
        if !path.starts_with(ROOT)
            || path
                .components()
                .any(|p| matches!(p, Component::ParentDir | Component::Prefix(_)))
        {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        let path = path
            .to_str()
            .ok_or(io::ErrorKind::InvalidInput)?
            .replace(std::path::MAIN_SEPARATOR, "/");
        Ok(format!("'{}'", path.replace('\'', "'\"'\"'")))
    }
    pub fn realpath(&self, path: &Path) -> io::Result<PathBuf> {
        let raw = self.shell(&format!("readlink -f {}", self.path(path)?), 16384)?;
        let path = std::str::from_utf8(&raw)
            .map_err(io::Error::other)?
            .trim_end_matches('\n');
        let canonical = PathBuf::from(path);
        self.path(&canonical)?;
        Ok(canonical)
    }
    fn checked(&self, path: &Path) -> io::Result<String> {
        let q = self.path(path)?;
        if path != Path::new(ROOT) {
            let parent = path.parent().ok_or(io::ErrorKind::PermissionDenied)?;
            if self.realpath(parent)? != parent {
                return Err(io::ErrorKind::PermissionDenied.into());
            }
        }
        Ok(q)
    }
    pub fn stat(&self, path: &Path) -> io::Result<FileStat> {
        let q = self.checked(path)?;
        let raw = self.shell(
            &format!("[ -e {q} ] || [ -L {q} ] || exit 44; stat -c '%f %s %Y' {q}"),
            128,
        )?;
        parse_stat(&raw)
    }
    pub fn readdir(&self, path: &Path) -> io::Result<Vec<(PathBuf, FileStat)>> {
        let canonical = self.realpath(path)?;
        let q = self.path(&canonical)?;
        let script=format!("cd {q} || exit 45; for f in ./* ./.[!.]* ./..?*; do [ -e \"$f\" ] || [ -L \"$f\" ] || continue; m=$(stat -c '%f %s %Y' \"$f\") || continue; printf '%s\\000%s\\000' \"${{f#./}}\" \"$m\"; done");
        let raw = self.shell(&script, 8 << 20)?;
        let mut fields = raw.split(|b| *b == 0);
        let mut items = Vec::new();
        while let Some(name) = fields.next().filter(|s| !s.is_empty()) {
            let stat = parse_stat(fields.next().ok_or(io::ErrorKind::InvalidData)?)?;
            let Ok(name) = std::str::from_utf8(name) else {
                continue;
            };
            if !matches!(
                Path::new(name).components().collect::<Vec<_>>().as_slice(),
                [Component::Normal(_)]
            ) || name.contains('\\')
            {
                continue;
            }
            items.push((canonical.join(name), stat));
        }
        Ok(items)
    }
    pub fn file(&self, path: &Path, flags: OpenFlags) -> io::Result<AdbFile> {
        let q = self.checked(path)?;
        let old = match self.stat(path) {
            Ok(stat) if stat.is_file() => Some(stat),
            Ok(_) => return Err(io::ErrorKind::PermissionDenied.into()),
            Err(e) if e.kind() == io::ErrorKind::NotFound && flags.contains(OpenFlags::CREATE) => {
                None
            }
            Err(e) => return Err(e),
        };
        if old.is_some() && flags.contains(OpenFlags::EXCLUSIVE) {
            return Err(io::ErrorKind::AlreadyExists.into());
        }
        let mut local = tempfile::NamedTempFile::new()?;
        let truncate = flags.contains(OpenFlags::TRUNCATE);
        if let Some(stat) = old.as_ref().filter(|_| !truncate) {
            let size = stat.size.unwrap_or(0);
            if size > LIMIT {
                return Err(io::Error::other("File exceeds transfer limit"));
            }
            self.rt.block_on(async {
                let mut child = self
                    .command(&["-s", &self.serial, "shell", "-T", &format!("cat {q}")])
                    .spawn()?;
                let mut out = child.stdout.take().unwrap();
                let mut buf = [0u8; 65536];
                let mut received = 0u64;
                loop {
                    self.active()?;
                    let n = timeout(Duration::from_secs(20), out.read(&mut buf))
                        .await
                        .map_err(io::Error::other)??;
                    if n == 0 {
                        break;
                    }
                    received += n as u64;
                    if received > size {
                        return Err(io::Error::other("Phone file changed"));
                    }
                    local.write_all(&buf[..n])?;
                }
                if received != size || !child.wait().await?.success() {
                    return Err(io::Error::other("Phone file transfer interrupted"));
                }
                Ok(())
            })?;
            local.seek(if flags.contains(OpenFlags::APPEND) {
                SeekFrom::End(0)
            } else {
                SeekFrom::Start(0)
            })?;
        }
        let dirty = flags.contains(OpenFlags::WRITE) && (old.is_none() || truncate);
        Ok(AdbFile {
            fs: self.clone(),
            path: path.into(),
            local,
            old,
            dirty,
        })
    }
    pub fn change(&self, cmd: &str, src: &Path, dest: Option<&Path>) -> io::Result<()> {
        if src == Path::new(ROOT) || dest == Some(Path::new(ROOT)) {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        let a = self.checked(src)?;
        let script = match (cmd, dest) {
            ("mv", Some(to)) => format!("mv -- {a} {}", self.checked(to)?),
            ("rm" | "rmdir" | "mkdir", None) => format!("{cmd} -- {a}"),
            _ => return Err(io::ErrorKind::InvalidInput.into()),
        };
        self.shell(&script, 4096)?;
        Ok(())
    }
}
fn parse_stat(bytes: &[u8]) -> io::Result<FileStat> {
    let mut v = std::str::from_utf8(bytes)
        .map_err(io::Error::other)?
        .split_whitespace();
    let mut field = || v.next().ok_or(io::ErrorKind::InvalidData);
    Ok(FileStat {
        perm: Some(u32::from_str_radix(field()?, 16).map_err(io::Error::other)?),
        size: Some(field()?.parse().map_err(io::Error::other)?),
        mtime: Some(field()?.parse().map_err(io::Error::other)?),
        uid: None,
        gid: None,
        atime: None,
    })
}
pub struct AdbFile {
    fs: Adb,
    path: PathBuf,
    pub local: tempfile::NamedTempFile,
    old: Option<FileStat>,
    dirty: bool,
}
impl AdbFile {
    pub fn stat(&self) -> io::Result<FileStat> {
        Ok(FileStat {
            size: Some(self.local.as_file().metadata()?.len()),
            mtime: self.old.as_ref().and_then(|s| s.mtime),
            perm: Some(0o100600),
            atime: None,
            gid: None,
            uid: None,
        })
    }
    pub fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if self
            .local
            .stream_position()?
            .saturating_add(buf.len() as u64)
            > LIMIT
        {
            return Err(io::Error::other("File exceeds transfer limit"));
        }
        self.dirty = true;
        self.local.write(buf)
    }
    pub fn flush(&mut self) -> io::Result<()> {
        if !self.dirty {
            return Ok(());
        }
        self.local.flush()?;
        let temp = self
            .path
            .with_file_name(format!(".nearo-{}", Uuid::new_v4()));
        let quoted = self.fs.checked(&temp)?;
        // Only clean up a staging file after no-clobber creation succeeds.
        self.fs.shell(&format!("set -C; : > {quoted}"), 256)?;
        let result = (|| {
            let local = self.local.reopen()?;
            let mut cmd = self.fs.command(&[
                "-s",
                &self.fs.serial,
                "shell",
                "-T",
                &format!("cat > {quoted}"),
            ]);
            cmd.stdin(local);
            self.fs.rt.block_on(async {
                let mut child = cmd.spawn()?;
                let deadline = tokio::time::Instant::now() + Duration::from_secs(300);
                loop {
                    self.fs.active()?;
                    if let Some(status) = child.try_wait()? {
                        return if status.success() {
                            Ok(())
                        } else {
                            Err(io::Error::other("Android write failed"))
                        };
                    }
                    if tokio::time::Instant::now() >= deadline {
                        return Err(io::ErrorKind::TimedOut.into());
                    }
                    tokio::time::sleep(Duration::from_millis(75)).await;
                }
            })?;
            if self.fs.stat(&temp)?.size != self.stat()?.size {
                return Err(io::Error::other("Incomplete Android write"));
            }
            let current = match self.fs.stat(&self.path) {
                Ok(s) => Some(s),
                Err(e) if e.kind() == io::ErrorKind::NotFound => None,
                Err(e) => return Err(e),
            };
            if current.as_ref().map(|s| (s.size, s.mtime, s.perm))
                != self.old.as_ref().map(|s| (s.size, s.mtime, s.perm))
            {
                return Err(io::Error::other("Phone file changed during upload"));
            }
            self.fs.change("mv", &temp, Some(&self.path))?;
            self.old = Some(self.fs.stat(&self.path)?);
            self.dirty = false;
            Ok(())
        })();
        if result.is_err() {
            let _ = self.fs.change("rm", &temp, None);
        }
        result
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use crate::{
        profile::{Profile, Trust},
        workspace::Workspace,
    };
    use serde_json::json;
    use sha2::{Digest, Sha256};
    use std::io::Read;
    use std::os::unix::fs::PermissionsExt;
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn shared_folder_honors_filenames_atomic_writes_and_revocation(
    ) -> crate::profile::Result<()> {
        let dir = tempfile::tempdir()?;
        let root = dir.path().join("phone");
        std::fs::create_dir(&root)?;
        let name = "a' b; literal.txt";
        std::fs::write(root.join(name), b"first")?;
        // Emulate the three Android toybox utilities against a temporary handset.
        let program = dir.path().join("adb");
        std::fs::write(
            &program,
            r#"#!/usr/bin/python3
import os, pathlib, stat, subprocess, sys
root=str((pathlib.Path(__file__).parent/"phone").resolve())
script=sys.argv[-1].replace("/storage/emulated/0",root)
defs="""stat() { python3 -c 'import os,sys;s=os.lstat(sys.argv[-1]);print(format(s.st_mode,"x"),s.st_size,int(s.st_mtime))' "$@"; }
"""
p=subprocess.run(["/bin/sh","-c",defs+script],stdout=subprocess.PIPE)
out=p.stdout
if script.startswith("readlink "): out=out.replace(root.encode(),b"/storage/emulated/0")
sys.stdout.buffer.write(out)
sys.exit(p.returncode)
"#,
        )?;
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700))?;
        let mut profile = Profile::open(dir.path().join("profile"))?;
        let cert = profile.identity.cert.clone();
        let addr: SocketAddr = "127.0.0.1:12345".parse()?;
        profile.update(|p| {
            p.paired.insert(
                "fixture".into(),
                Trust {
                    fingerprint: format!("{:x}", Sha256::digest(&cert)),
                    name: "Fixture".into(),
                    kind: "phone".into(),
                    clipboard: false,
                    notifications: false,
                    since: 0,
                    last_seen: None,
                    ssh_pin: None,
                    cache_id: None,
                    receive_folder: None,
                    use_adb: true,
                    adb: Some(addr),
                },
            );
        })?;
        let mut ws = Workspace::new(profile);
        let g = Uuid::new_v4();
        let (tx, _rx) = tokio::sync::mpsc::channel(32);
        ws.attach("fixture", g, json!({}), cert, tx, false)?;
        let e = ws.live["fixture"].tx.epoch;
        let shared = Arc::new(Mutex::new(ws));
        let adb = Adb {
            program,
            serial: addr.to_string(),
            id: "fixture".into(),
            generation: g,
            epoch: e,
            state: Arc::downgrade(&shared),
            rt: Handle::current(),
        };
        let camera = root.join("DCIM/Camera");
        std::fs::create_dir_all(&camera)?;
        image::RgbImage::new(16, 24).save(camera.join("sample.png"))?;
        let (state, storage) = (shared.clone(), adb.clone());
        let library = tokio::task::spawn_blocking(move || {
            crate::photos::index(
                state,
                "fixture",
                g,
                e,
                crate::phone_fs::PhoneFs::Adb(storage),
                vec![ROOT.into()],
                vec!["Internal storage".into()],
            )
        })
        .await??;
        if std::env::var_os("NEARO_TEST_FINDER").is_some() {
            crate::mac_drive::mount(shared.clone(), "fixture".into(), library.clone(), g, false)
                .await?;
            let mount = shared.lock().unwrap().live["fixture"]
                .mount
                .clone()
                .unwrap();
            let observed = tokio::fs::read(mount.join(name)).await;
            crate::mac_drive::drain(&shared).await?;
            assert_eq!(observed?, b"first");
            assert!(shared.lock().unwrap().live["fixture"].mount.is_none());
        }
        {
            let s = shared.clone();
            tokio::task::spawn_blocking(move || -> crate::profile::Result<()> {
                let pixels = library.preview_path("DCIM/Camera/sample.png", false)?;
                let mut ws = s.lock().unwrap();
                let page = ws.snapshot("fixture", "Photos", "", 1716);
                let photo = &page["detail"]["photos"][0];
                assert_eq!(photo["name"], "sample.png");
                let file = ws
                    .cached_photo(
                        "fixture",
                        photo["id"].as_str().unwrap(),
                        photo["revision"].as_str().unwrap(),
                        false,
                    )
                    .unwrap();
                crate::photo_cache::write(&file, &pixels)?;
                assert_eq!(crate::photo_cache::read(&file), Some(pixels));
                Ok(())
            })
            .await??;
        }
        tokio::task::spawn_blocking(move || -> io::Result<()> {
            let path = Path::new(ROOT).join(name);
            let rows = adb.readdir(Path::new(ROOT))?;
            assert!(rows.iter().any(|(p, s)| p == &path && s.size == Some(5)));
            let mut file = adb.file(&path, OpenFlags::READ)?;
            let mut bytes = Vec::new();
            file.local.read_to_end(&mut bytes)?;
            assert_eq!(bytes, b"first");
            let mut writer = adb.file(&path, OpenFlags::WRITE | OpenFlags::TRUNCATE)?;
            writer.write(b"replacement")?;
            assert_eq!(std::fs::read(root.join(name))?, b"first");
            writer.flush()?;
            assert_eq!(std::fs::read(root.join(name))?, b"replacement");
            assert!(adb.file(Path::new("/outside"), OpenFlags::READ).is_err());
            shared.lock().unwrap().live.remove("fixture");
            assert!(adb.stat(&path).is_err());
            let mut ws = shared.lock().unwrap();
            let page = ws.snapshot("fixture", "Photos", "", 1716);
            let photo = &page["detail"]["photos"][0];
            assert_eq!(photo["name"], "sample.png");
            let id = photo["id"].as_str().unwrap();
            let revision = photo["revision"].as_str().unwrap();
            let file = ws.cached_photo("fixture", id, revision, false).unwrap();
            ws.action(&json!({"name":"unpair","device":"fixture"}))
                .map_err(io::Error::other)?;
            assert!(ws.cached_photo("fixture", id, revision, false).is_none());
            assert!(!file.exists());
            Ok(())
        })
        .await??;
        Ok(())
    }
}
