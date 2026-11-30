//! Finder's built-in WebDAV client mounts a paired phone's exported storage.
//! The mount URL is private, rotates on reconnect, and every file operation
//! checks the generation of the authenticated phone session.
use crate::{photos::Library, profile::Result, workspace::Shared};
use axum::{body::Body, extract::Request, http::StatusCode, response::IntoResponse, Router};
use bytes::{Buf, Bytes};
use dav_server::{davpath::DavPath, fakels::FakeLs, fs::*, DavHandler};
use futures_util::stream;
use ssh2::{FileStat, OpenFlags};
use std::{
    fs,
    io::{Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock, Weak},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;

#[derive(Clone)]
struct Mount {
    phone: Arc<Library>,
    state: Shared,
    id: String,
    generation: Uuid,
    epoch: Uuid,
}
impl Mount {
    fn active(&self) -> bool {
        let ws = self.state.lock().unwrap();
        ws.session_matches(&self.id, self.generation) && ws.live[&self.id].tx.epoch == self.epoch
    }
    fn remote(&self, path: &Path, create: bool) -> FsResult<PathBuf> {
        let (index, full) = self
            .phone
            .volume(path)
            .map_err(|_| FsError::Forbidden)?
            .ok_or(FsError::Forbidden)?;
        let root = &self.phone.roots[index];
        if full == *root {
            return Ok(full);
        }
        let parent = self
            .phone
            .fs
            .realpath(full.parent().ok_or(FsError::Forbidden)?)
            .map_err(error)?;
        if !parent.starts_with(root) {
            return Err(FsError::Forbidden);
        }
        match self.phone.fs.stat(&full) {
            Ok(stat) if stat.file_type().is_symlink() => Err(FsError::Forbidden),
            Err(e) if !create => Err(error(e)),
            _ => Ok(full),
        }
    }
    fn task<T: Send + 'static>(
        &self,
        f: impl FnOnce(&Self) -> FsResult<T> + Send + 'static,
    ) -> FsFuture<'static, T> {
        let mount = self.clone();
        Box::pin(async move {
            tokio::task::spawn_blocking(move || {
                if !mount.active() {
                    return Err(FsError::Forbidden);
                }
                f(&mount)
            })
            .await
            .map_err(|_| FsError::GeneralFailure)?
        })
    }
}
fn error(e: std::io::Error) -> FsError {
    match e.kind() {
        std::io::ErrorKind::NotFound => FsError::NotFound,
        std::io::ErrorKind::PermissionDenied => FsError::Forbidden,
        std::io::ErrorKind::AlreadyExists => FsError::Exists,
        _ => FsError::GeneralFailure,
    }
}
#[derive(Clone, Debug)]
struct Meta(FileStat);
fn directory_meta() -> Meta {
    Meta(FileStat {
        size: Some(0),
        uid: None,
        gid: None,
        perm: Some(0o40555),
        atime: None,
        mtime: None,
    })
}
impl DavMetaData for Meta {
    fn len(&self) -> u64 {
        self.0.size.unwrap_or(0)
    }
    fn modified(&self) -> FsResult<SystemTime> {
        Ok(UNIX_EPOCH + Duration::from_secs(self.0.mtime.unwrap_or(0)))
    }
    fn is_symlink(&self) -> bool {
        self.0.file_type().is_symlink()
    }
    fn is_dir(&self) -> bool {
        self.0.is_dir()
    }
}
struct Entry(Vec<u8>, Meta);
impl DavDirEntry for Entry {
    fn name(&self) -> Vec<u8> {
        self.0.clone()
    }
    fn metadata(&'_ self) -> FsFuture<'_, Box<dyn DavMetaData>> {
        Box::pin(async { Ok(Box::new(self.1.clone()) as Box<dyn DavMetaData>) })
    }
}
impl DavFileSystem for Mount {
    fn open<'a>(
        &'a self,
        path: &'a DavPath,
        options: OpenOptions,
    ) -> FsFuture<'a, Box<dyn DavFile>> {
        let path = path.as_pathbuf();
        self.task(move |m| {
            let path = m.remote(&path, options.create || options.create_new)?;
            let mut flags = OpenFlags::empty();
            for (on, flag) in [
                (options.read, OpenFlags::READ),
                (options.write, OpenFlags::WRITE),
                (options.truncate, OpenFlags::TRUNCATE),
                (options.append, OpenFlags::APPEND),
                (options.create, OpenFlags::CREATE),
                (options.create_new, OpenFlags::CREATE | OpenFlags::EXCLUSIVE),
            ] {
                if on {
                    flags |= flag;
                }
            }
            let file = m.phone.fs.open_mode(&path, flags).map_err(error)?;
            Ok(Box::new(RemoteFile {
                mount: m.clone(),
                file: Arc::new(Mutex::new(file)),
            }) as Box<dyn DavFile>)
        })
    }
    fn metadata<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, Box<dyn DavMetaData>> {
        let path = path.as_pathbuf();
        self.task(move |m| {
            if m.phone.roots.len() > 1 && path == Path::new("/") {
                return Ok(Box::new(directory_meta()) as Box<dyn DavMetaData>);
            }
            Ok(Box::new(Meta(
                m.phone.fs.stat(&m.remote(&path, false)?).map_err(error)?,
            )) as Box<dyn DavMetaData>)
        })
    }
    fn symlink_metadata<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, Box<dyn DavMetaData>> {
        DavFileSystem::metadata(self, path)
    }
    fn read_dir<'a>(
        &'a self,
        path: &'a DavPath,
        _: ReadDirMeta,
    ) -> FsFuture<'a, FsStream<Box<dyn DavDirEntry>>> {
        let path = path.as_pathbuf();
        self.task(move |m| {
            if m.phone.roots.len() > 1 && path == Path::new("/") {
                let entries: Vec<_> = m
                    .phone
                    .names
                    .iter()
                    .map(|name| {
                        Ok(Box::new(Entry(name.as_bytes().to_vec(), directory_meta()))
                            as Box<dyn DavDirEntry>)
                    })
                    .collect();
                return Ok(Box::pin(stream::iter(entries)) as FsStream<Box<dyn DavDirEntry>>);
            }
            let entries = m
                .phone
                .fs
                .readdir(&m.remote(&path, false)?)
                .map_err(error)?
                .into_iter()
                .filter_map(|(path, stat)| {
                    if stat.file_type().is_symlink() {
                        return None;
                    }
                    let name = path.file_name()?.as_encoded_bytes().to_vec();
                    Some(Ok(Box::new(Entry(name, Meta(stat))) as Box<dyn DavDirEntry>))
                });
            Ok(Box::pin(stream::iter(entries)) as FsStream<Box<dyn DavDirEntry>>)
        })
    }
    fn create_dir<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, ()> {
        let path = path.as_pathbuf();
        self.task(move |m| m.phone.fs.mkdir(&m.remote(&path, true)?).map_err(error))
    }
    fn remove_dir<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, ()> {
        let path = path.as_pathbuf();
        self.task(move |m| {
            let dir = m.remote(&path, false)?;
            if m.phone.roots.contains(&dir) {
                return Err(FsError::Forbidden);
            }
            m.phone.fs.remove(&dir, true).map_err(error)
        })
    }
    fn remove_file<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, ()> {
        let path = path.as_pathbuf();
        self.task(move |m| {
            m.phone
                .fs
                .remove(&m.remote(&path, false)?, false)
                .map_err(error)
        })
    }
    fn rename<'a>(&'a self, from: &'a DavPath, to: &'a DavPath) -> FsFuture<'a, ()> {
        let (from, to) = (from.as_pathbuf(), to.as_pathbuf());
        self.task(move |m| {
            let (a, b) = (m.remote(&from, false)?, m.remote(&to, true)?);
            if m.phone.roots.contains(&a) || m.phone.roots.contains(&b) {
                return Err(FsError::Forbidden);
            }
            m.phone.fs.rename(&a, &b).map_err(error)
        })
    }
}
struct RemoteFile {
    mount: Mount,
    file: Arc<Mutex<crate::phone_fs::PhoneFile>>,
}
impl std::fmt::Debug for RemoteFile {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Nearo phone file")
    }
}
impl RemoteFile {
    fn with<T: Send + 'static>(
        &self,
        f: impl FnOnce(&mut crate::phone_fs::PhoneFile) -> FsResult<T> + Send + 'static,
    ) -> FsFuture<'static, T> {
        let file = self.file.clone();
        self.mount.task(move |_| f(&mut file.lock().unwrap()))
    }
}
impl DavFile for RemoteFile {
    fn metadata(&'_ mut self) -> FsFuture<'_, Box<dyn DavMetaData>> {
        self.with(|f| Ok(Box::new(Meta(f.stat().map_err(error)?)) as Box<dyn DavMetaData>))
    }
    fn write_buf(&'_ mut self, mut buf: Box<dyn Buf + Send>) -> FsFuture<'_, ()> {
        self.write_bytes(buf.copy_to_bytes(buf.remaining()))
    }
    fn write_bytes(&'_ mut self, buf: Bytes) -> FsFuture<'_, ()> {
        self.with(move |f| f.write_all(&buf).map_err(|_| FsError::GeneralFailure))
    }
    fn read_bytes(&'_ mut self, count: usize) -> FsFuture<'_, Bytes> {
        self.with(move |f| {
            let mut buf = vec![0; count.min(1048576)];
            let count = f.read(&mut buf).map_err(|_| FsError::GeneralFailure)?;
            buf.truncate(count);
            Ok(buf.into())
        })
    }
    fn seek(&'_ mut self, pos: SeekFrom) -> FsFuture<'_, u64> {
        self.with(move |f| f.seek(pos).map_err(|_| FsError::GeneralFailure))
    }
    fn flush(&'_ mut self) -> FsFuture<'_, ()> {
        self.with(move |f| f.flush().map_err(|_| FsError::GeneralFailure))
    }
}
pub async fn mount(
    state: Shared,
    id: String,
    library: Arc<Library>,
    generation: Uuid,
    show_in_finder: bool,
) -> Result<()> {
    let (name, epoch) = {
        let ws = state.lock().unwrap();
        if !ws.session_matches(&id, generation) {
            return Err("Phone disconnected".into());
        }
        (
            crate::transfer::filename(&ws.profile.prefs.paired[&id].name),
            ws.live[&id].tx.epoch,
        )
    };
    if !library.active(&state, &id) {
        return Err("Phone pairing changed".into());
    }
    let mount = Mount {
        phone: library,
        state: state.clone(),
        id: id.clone(),
        generation,
        epoch,
    };
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await?;
    let addr = listener.local_addr()?.to_string();
    let prefix = format!("/{}", Uuid::new_v4().simple());
    let url = format!("http://{addr}{prefix}/");
    let dav = DavHandler::builder()
        .strip_prefix(&prefix)
        .filesystem(Box::new(mount.clone()))
        .locksystem(FakeLs::new())
        .hide_symlinks(true)
        .build_handler();
    let parent = dirs::data_local_dir()
        .ok_or("No app data directory")?
        .join("Nearo/Drives");
    fs::create_dir_all(&parent)?;
    let path = tempfile::Builder::new()
        .prefix("phone-")
        .tempdir_in(parent)?
        .keep();
    let server = tokio::spawn(async move {
        let handler = move |req: Request| {
            let dav = dav.clone();
            let allowed = req.headers().get("Host").and_then(|s| s.to_str().ok()) == Some(&addr)
                && !req.headers().contains_key("Origin")
                && req
                    .uri()
                    .path()
                    .strip_prefix(&prefix)
                    .is_some_and(|p| p.is_empty() || p.starts_with('/'));
            async move {
                if !allowed {
                    return StatusCode::FORBIDDEN.into_response();
                }
                dav.handle(req).await.map(Body::new)
            }
        };
        let router = Router::new().fallback(handler);
        let _ = axum::serve(listener, router).await;
    });
    let result: Result<()> = async {
        // URLMount's credential descriptor contains length-prefixed user,
        // password, proxy user, proxy password and certificate data. The
        // random loopback path authenticates this client, so all are empty.
        let mut credentials = tempfile::tempfile()?;
        credentials.write_all(&[0u8; 20])?;
        credentials.rewind()?;
        let mut cmd = tokio::process::Command::new("/sbin/mount_webdav");
        cmd.args(["-s", "-S", "-a", "0", "-v", &name, &url])
            .arg(&path)
            .process_group(0)
            .kill_on_drop(true)
            .stdin(credentials)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
        let mut child = cmd.spawn()?;
        match tokio::time::timeout(Duration::from_secs(30), child.wait()).await {
            Ok(Ok(status)) if status.success() => Ok(()),
            Ok(Ok(status)) => {
                Err(format!("Finder could not mount the phone drive ({status})").into())
            }
            Ok(Err(err)) => Err(err.into()),
            Err(_) => {
                if let Some(pid) = child.id() {
                    unsafe {
                        libc::kill(-(pid as i32), libc::SIGTERM);
                    }
                }
                let _ = child.kill().await;
                Err("Finder timed out mounting the phone drive".into())
            }
        }
    }
    .await;
    if let Err(error) = result {
        server.abort();
        let _ = fs::remove_dir(&path);
        return Err(error);
    }
    let mut opened = false;
    {
        let mut ws = state.lock().unwrap();
        if ws.pairing_matches(&id, generation, epoch) {
            ws.live.get_mut(&id).unwrap().mount = Some(path.clone());
            opened = true;
        }
    }
    if opened && show_in_finder {
        let _ = tokio::process::Command::new("/usr/bin/open")
            .arg(&path)
            .status()
            .await;
    }
    tokio::spawn(async move {
        loop {
            let active = {
                let ws = state.lock().unwrap();
                ws.session_matches(&id, generation)
                    && ws.live[&id].mount.as_ref() == Some(&path)
                    && ws.live[&id].tx.epoch == epoch
            };
            if !active || matches!(is_mounted(&path), Ok(false)) {
                break;
            }
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
        let _ = unmount(&path, true).await;
        server.abort();
        if let Some(session) = state.lock().unwrap().live.get_mut(&id) {
            if session.mount.as_ref() == Some(&path) {
                session.mount = None;
            }
        }
        let _ = fs::remove_dir(&path);
    });
    Ok(())
}

fn is_mounted(path: &Path) -> std::io::Result<bool> {
    use std::ffi::CStr;
    // Read the kernel mount table without waiting for a disconnected phone.
    let count = unsafe { libc::getfsstat(std::ptr::null_mut(), 0, libc::MNT_NOWAIT) };
    if count < 0 {
        return Err(std::io::Error::last_os_error());
    }
    let mut mounts = Vec::<libc::statfs>::with_capacity(count as usize + 16);
    let bytes = (mounts.capacity() * size_of::<libc::statfs>())
        .try_into()
        .map_err(|_| std::io::Error::other("Mount table is too large"))?;
    let read = unsafe { libc::getfsstat(mounts.as_mut_ptr(), bytes, libc::MNT_NOWAIT) };
    if read < 0 {
        return Err(std::io::Error::last_os_error());
    }
    if read as usize >= mounts.capacity() {
        return Err(std::io::Error::other("Mount table changed"));
    }
    // getfsstat initialized exactly these records. Darwin's filesystem names
    // and mount paths are NUL-terminated arrays in each statfs structure.
    unsafe { mounts.set_len(read as usize) };
    for mount in mounts {
        if unsafe { CStr::from_ptr(mount.f_mntonname.as_ptr()) }.to_bytes()
            == path.as_os_str().as_encoded_bytes()
        {
            if unsafe { CStr::from_ptr(mount.f_fstypename.as_ptr()) }.to_bytes() == b"webdav"
                && mount.f_owner == unsafe { libc::geteuid() }
            {
                return Ok(true);
            }
            return Err(std::io::Error::other(
                "Another filesystem owns this mount point",
            ));
        }
    }
    Ok(false)
}

pub(crate) async fn unmount(path: &Path, force: bool) -> Result<()> {
    if !is_mounted(path)? {
        return Ok(());
    }
    let mut cmd = tokio::process::Command::new("/sbin/umount");
    if force {
        cmd.arg("-f");
    }
    cmd.arg(path).kill_on_drop(true);
    if !tokio::time::timeout(Duration::from_secs(15), cmd.output())
        .await??
        .status
        .success()
    {
        return Err("Finder could not eject the phone drive. Close its files and retry.".into());
    }
    Ok(())
}

type Owner = (
    Weak<Mutex<crate::workspace::Workspace>>,
    tokio::runtime::Handle,
);
static OWNER: OnceLock<Owner> = OnceLock::new();

pub fn register_owner(state: &Shared, rt: &tokio::runtime::Handle) {
    let _ = OWNER.set((Arc::downgrade(state), rt.clone()));
}

#[no_mangle]
pub extern "C" fn nearo_prepare_quit() -> bool {
    let Some((state, rt)) = OWNER.get() else {
        return true;
    };
    state
        .upgrade()
        .is_none_or(|state| rt.block_on(prepare_stop(&state)).is_ok())
}

pub(crate) async fn prepare_stop(state: &Shared) -> Result<()> {
    {
        let mut ws = state.lock().unwrap();
        if ws.stopping || ws.live.values().any(|s| s.mounting) {
            return Err("Phone drive is busy. Wait for it to finish and try again.".into());
        }
        ws.stopping = true;
    }
    if let Err(err) = drain(state).await {
        state.lock().unwrap().stopping = false;
        return Err(err);
    }
    Ok(())
}

pub(crate) async fn drain(state: &Shared) -> Result<()> {
    let mounts: Vec<_> = state
        .lock()
        .unwrap()
        .live
        .iter()
        .filter_map(|(id, s)| s.mount.clone().map(|path| (id.clone(), path)))
        .collect();
    for (id, path) in mounts {
        unmount(&path, false).await?;
        if let Some(s) = state.lock().unwrap().live.get_mut(&id) {
            if s.mount.as_ref() == Some(&path) {
                s.mount = None;
            }
        }
        let _ = fs::remove_dir(&path);
    }
    Ok(())
}
