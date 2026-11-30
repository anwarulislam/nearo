//! Finder's built-in WebDAV client mounts only a phone-exported SFTP directory.
//! The mount URL is private, rotates on reconnect, and every file operation
//! checks the generation of the authenticated phone session.
use crate::{photos::Library, profile::Result, workspace::Shared};
use axum::{body::Body, extract::Request, http::StatusCode, response::IntoResponse, Router};
use bytes::{Buf, Bytes};
use dav_server::{davpath::DavPath, fakels::FakeLs, fs::*, DavHandler};
use futures_util::stream;
use ssh2::{FileStat, OpenFlags, OpenType};
use std::{
    fs,
    io::{Read, Seek, SeekFrom, Write},
    path::{Component, Path, PathBuf},
    sync::{Arc, Mutex},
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
        let root = &self.phone.roots[0];
        let mut full = root.clone();
        for part in path.components() {
            match part {
                Component::RootDir | Component::CurDir => {}
                Component::Normal(name) => full.push(name),
                _ => return Err(FsError::Forbidden),
            }
        }
        if full == *root {
            return Ok(full);
        }
        let parent = self
            .phone
            .sftp
            .realpath(full.parent().ok_or(FsError::Forbidden)?)
            .map_err(error)?;
        if !parent.starts_with(root) {
            return Err(FsError::Forbidden);
        }
        match self.phone.sftp.lstat(&full) {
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
fn error(e: ssh2::Error) -> FsError {
    match e.code() {
        ssh2::ErrorCode::SFTP(2) => FsError::NotFound,
        ssh2::ErrorCode::SFTP(3) => FsError::Forbidden,
        ssh2::ErrorCode::SFTP(11) => FsError::Exists,
        _ => FsError::GeneralFailure,
    }
}
#[derive(Clone, Debug)]
struct Meta(FileStat);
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
            let file = m
                .phone
                .sftp
                .open_mode(&path, flags, 0o600, OpenType::File)
                .map_err(error)?;
            Ok(Box::new(RemoteFile {
                mount: m.clone(),
                file: Arc::new(Mutex::new(file)),
            }) as Box<dyn DavFile>)
        })
    }
    fn metadata<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, Box<dyn DavMetaData>> {
        let path = path.as_pathbuf();
        self.task(move |m| {
            Ok(Box::new(Meta(
                m.phone.sftp.stat(&m.remote(&path, false)?).map_err(error)?,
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
            let entries = m
                .phone
                .sftp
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
        self.task(move |m| {
            m.phone
                .sftp
                .mkdir(&m.remote(&path, true)?, 0o700)
                .map_err(error)
        })
    }
    fn remove_dir<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, ()> {
        let path = path.as_pathbuf();
        self.task(move |m| {
            let dir = m.remote(&path, false)?;
            if dir == m.phone.roots[0] {
                return Err(FsError::Forbidden);
            }
            m.phone.sftp.rmdir(&dir).map_err(error)
        })
    }
    fn remove_file<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, ()> {
        let path = path.as_pathbuf();
        self.task(move |m| m.phone.sftp.unlink(&m.remote(&path, false)?).map_err(error))
    }
    fn rename<'a>(&'a self, from: &'a DavPath, to: &'a DavPath) -> FsFuture<'a, ()> {
        let (from, to) = (from.as_pathbuf(), to.as_pathbuf());
        self.task(move |m| {
            let (a, b) = (m.remote(&from, false)?, m.remote(&to, true)?);
            if a == m.phone.roots[0] || b == m.phone.roots[0] {
                return Err(FsError::Forbidden);
            }
            m.phone.sftp.rename(&a, &b, None).map_err(error)
        })
    }
}
struct RemoteFile {
    mount: Mount,
    file: Arc<Mutex<ssh2::File>>,
}
impl std::fmt::Debug for RemoteFile {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Nearo phone file")
    }
}
impl RemoteFile {
    fn with<T: Send + 'static>(
        &self,
        f: impl FnOnce(&mut ssh2::File) -> FsResult<T> + Send + 'static,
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
    let parent = dirs::data_local_dir()
        .ok_or("No app data directory")?
        .join("Nearo/Drives");
    fs::create_dir_all(&parent)?;
    let point = tempfile::Builder::new()
        .prefix("phone-")
        .tempdir_in(parent)?;
    let path = point.keep();
    let result = tokio::process::Command::new("/sbin/mount_webdav")
        .args(["-s", "-v", &name, &url])
        .arg(&path)
        .output()
        .await?;
    if !result.status.success() {
        server.abort();
        let _ = fs::remove_dir(&path);
        return Err("Finder could not mount the phone drive".into());
    }
    let mut opened = false;
    {
        let mut ws = state.lock().unwrap();
        if ws.session_matches(&id, generation) {
            ws.live.get_mut(&id).unwrap().mount = Some(path.clone());
            opened = true;
        }
    }
    if opened {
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
            if !active {
                break;
            }
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
        let _ = tokio::process::Command::new("/sbin/umount")
            .arg(&path)
            .status()
            .await;
        server.abort();
        let _ = fs::remove_dir(&path);
    });
    Ok(())
}
