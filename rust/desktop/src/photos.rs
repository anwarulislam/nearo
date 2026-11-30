//! Read the photo folders exported by a paired phone's SFTP plugin.
use crate::phone_fs::{PhoneFile, PhoneFs};
use crate::{profile::Result, workspace::Shared};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use ssh2::Session;
use std::{
    collections::BTreeMap,
    io::Read,
    net::{SocketAddr, TcpStream},
    path::{Path, PathBuf},
    sync::{Arc, OnceLock},
    time::Duration,
};
use uuid::Uuid;

#[derive(Clone)]
pub struct Photo {
    path: PathBuf,
    pub name: String,
    album: String,
    size: u64,
    modified: u64,
}
impl Photo {
    pub fn revision(&self) -> String {
        format!("{}-{}", self.size, self.modified)
    }
    fn view(&self, id: &str) -> Value {
        json!({"id":id,"name":self.name,"album":self.album,"size":format!("{} bytes",self.size),"modified":self.modified,"revision":self.revision()})
    }
}
pub struct Library {
    pub(crate) fs: PhoneFs,
    pub(crate) roots: Vec<PathBuf>,
    pub(crate) names: Vec<String>,
    generation: Uuid,
    epoch: Uuid,
    records: OnceLock<BTreeMap<String, Photo>>,
}
impl Library {
    fn photo_id(&self, path: &Path) -> Result<String> {
        for (i, root) in self.roots.iter().enumerate() {
            if let Ok(relative) = path.strip_prefix(root) {
                let relative = relative
                    .to_string_lossy()
                    .replace(std::path::MAIN_SEPARATOR, "/");
                let name = if self.roots.len() > 1 {
                    format!("{}/{relative}", self.names[i])
                } else {
                    relative
                };
                return Ok(format!("{:x}", Sha256::digest(name.as_bytes())));
            }
        }
        Err("Photo is outside shared storage".into())
    }
    pub fn active(&self, state: &Shared, id: &str) -> bool {
        self.belongs_to(&state.lock().unwrap(), id)
    }
    pub(crate) fn belongs_to(&self, ws: &crate::workspace::Workspace, id: &str) -> bool {
        ws.pairing_matches(id, self.generation, self.epoch)
    }
    pub(crate) fn volume(&self, path: &Path) -> Result<Option<(usize, PathBuf)>> {
        use std::path::Component;
        let mut parts = path
            .components()
            .filter(|p| !matches!(p, Component::RootDir | Component::CurDir));
        let index = if self.roots.len() == 1 {
            0
        } else {
            let Some(Component::Normal(label)) = parts.next() else {
                if path == Path::new("/") || path.as_os_str().is_empty() {
                    return Ok(None);
                }
                return Err("Invalid storage path".into());
            };
            self.names
                .iter()
                .position(|name| Some(name.as_str()) == label.to_str())
                .ok_or("Unknown shared folder")?
        };
        let mut full = self.roots[index].clone();
        for p in parts {
            if let Component::Normal(name) = p {
                full.push(name);
            } else {
                return Err("Invalid storage path".into());
            }
        }
        Ok(Some((index, full)))
    }
    fn relative(&self, path: &str) -> Result<(usize, PathBuf)> {
        let (index, path) = self
            .volume(Path::new(path))?
            .ok_or("Choose a shared folder")?;
        let full = self.fs.realpath(&path)?;
        if !full.starts_with(&self.roots[index]) {
            return Err("Path is outside the shared storage".into());
        }
        Ok((index, full))
    }
    pub fn list(&self, path: &str) -> Result<Vec<Value>> {
        if self.roots.len() > 1 && path.trim_matches('/').is_empty() {
            return Ok(self
                .names
                .iter()
                .map(|name| json!({"name":name,"path":name,"directory":true,"size":0}))
                .collect());
        }
        let (index, dir) = self.relative(path)?;
        let mut rows = Vec::new();
        for (file, stat) in self.fs.readdir(&dir)? {
            if file.parent() != Some(dir.as_path()) || stat.file_type().is_symlink() {
                continue;
            }
            if rows.len() >= 20000 {
                return Err("Folder exceeds the listing limit".into());
            }
            let relative = file
                .strip_prefix(&self.roots[index])?
                .to_string_lossy()
                .replace(std::path::MAIN_SEPARATOR, "/");
            let view_path = if self.names.len() > 1 {
                format!("{}/{}", self.names[index], relative)
            } else {
                relative
            };
            rows.push(
                json!({"name":file.file_name().unwrap_or_default().to_string_lossy(),
                "path":view_path, "size":stat.size,
                "directory":stat.is_dir(),"modified":stat.mtime.map(|t| t as f64 - 978307200.)}),
            );
        }
        rows.sort_by(|a, b| a["path"].as_str().cmp(&b["path"].as_str()));
        Ok(rows)
    }
    pub fn preview_path(&self, path: &str, preview: bool) -> Result<Vec<u8>> {
        let (_, file) = self.relative(path)?;
        let id = self.photo_id(&file)?;
        let photo = self
            .records
            .get()
            .and_then(|r| r.get(&id))
            .ok_or("Photo unavailable")?;
        self.thumbnail(&id, &photo.revision(), preview)
    }
    fn open(&self, id: &str, revision: &str) -> Result<(&Photo, PhoneFile)> {
        let photo = self
            .records
            .get()
            .and_then(|records| records.get(id))
            .filter(|p| p.revision() == revision)
            .ok_or("Photo changed. Refresh the library.")?;
        let current = self.fs.realpath(&photo.path)?;
        if current != photo.path || !self.roots.iter().any(|root| current.starts_with(root)) {
            return Err("Photo moved outside its shared folder".into());
        }
        let mut file = self.fs.open(&current)?;
        let stat = file.stat()?;
        if stat.size != Some(photo.size) || stat.mtime.unwrap_or(0) != photo.modified {
            return Err("Photo changed on the phone".into());
        }
        Ok((photo, file))
    }
    pub fn thumbnail(&self, id: &str, revision: &str, preview: bool) -> Result<Vec<u8>> {
        let (photo, file) = self.open(id, revision)?;
        if photo.size > 48 << 20 {
            return Err("Image too large for a preview".into());
        }
        let mut bytes = Vec::new();
        file.take(photo.size).read_to_end(&mut bytes)?;
        render(&bytes, if preview { 2048 } else { 320 })
    }
    pub fn save(
        &self,
        state: &Shared,
        device: &str,
        id: &str,
        revision: &str,
        folder: &Path,
    ) -> Result<()> {
        let (photo, mut file) = self.open(id, revision)?;
        std::fs::create_dir_all(folder)?;
        let mut tmp = tempfile::NamedTempFile::new_in(folder)?;
        let mut buf = [0; 65536];
        let mut remaining = photo.size;
        while remaining > 0 {
            if !state
                .lock()
                .unwrap()
                .pairing_matches(device, self.generation, self.epoch)
            {
                return Err("Phone disconnected".into());
            }
            let count = remaining.min(buf.len() as u64) as usize;
            file.read_exact(&mut buf[..count])?;
            std::io::Write::write_all(&mut tmp, &buf[..count])?;
            remaining -= count as u64;
        }
        let guard = state.lock().unwrap();
        if !guard.pairing_matches(device, self.generation, self.epoch) {
            return Err("Phone disconnected".into());
        }
        crate::transfer::persist(tmp, folder, &crate::transfer::filename(&photo.name))?;
        Ok(())
    }
}
fn extension(name: &str) -> bool {
    name.rsplit_once('.').is_some_and(|(_, ext)| {
        [
            "jpg", "jpeg", "png", "webp", "gif", "bmp", "tiff", "tif", "heif", "heic",
        ]
        .contains(&ext.to_ascii_lowercase().as_str())
    })
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn render(bytes: &[u8], bound: u32) -> Result<Vec<u8>> {
    let mut reader = image::ImageReader::new(std::io::Cursor::new(bytes)).with_guessed_format()?;
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(16384);
    limits.max_image_height = Some(16384);
    limits.max_alloc = Some(192 << 20);
    reader.limits(limits);
    let image = reader.decode()?.thumbnail(bound, bound).to_rgb8();
    let mut jpeg = Vec::new();
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, 82).encode_image(&image)?;
    Ok(jpeg)
}

#[cfg(target_os = "macos")]
pub(crate) fn render(bytes: &[u8], bound: u32) -> Result<Vec<u8>> {
    extern "C" {
        fn nearo_photo_jpeg(bytes: *const u8, len: usize, bound: u32, size: *mut usize) -> *mut u8;
    }
    let mut size = 0;
    let ptr = unsafe { nearo_photo_jpeg(bytes.as_ptr(), bytes.len(), bound, &mut size) };
    if ptr.is_null() {
        return Err("macOS could not open this photo".into());
    }
    let result = unsafe { std::slice::from_raw_parts(ptr, size).to_vec() };
    unsafe { libc::free(ptr.cast()) };
    Ok(result)
}
pub fn scan(
    state: Shared,
    device: &str,
    generation: Uuid,
    epoch: Uuid,
    ip: std::net::IpAddr,
    body: &Value,
) -> Result<Arc<Library>> {
    let user = body["user"].as_str().ok_or("Missing file server user")?;
    let pass = body["password"]
        .as_str()
        .ok_or("Phone did not grant storage access")?;
    let port = body["port"]
        .as_u64()
        .and_then(|p| u16::try_from(p).ok())
        .filter(|p| *p != 0)
        .ok_or("Invalid file server port")?;
    let mut session = Session::new()?;
    session.set_timeout(10000);
    session.set_tcp_stream(TcpStream::connect_timeout(
        &SocketAddr::new(ip, port),
        Duration::from_secs(10),
    )?);
    session.handshake()?;
    let key = session
        .host_key()
        .ok_or("File server identity unavailable")?
        .0;
    let pin = format!("{:x}", Sha256::digest(key));
    {
        let mut ws = state.lock().unwrap();
        if !ws.pairing_matches(device, generation, epoch) {
            return Err("Pairing changed".into());
        }
        match ws.profile.prefs.paired[device].ssh_pin.as_deref() {
            Some(current) if current != pin => {
                return Err("The phone's SSH host key has changed".into())
            }
            None => ws
                .profile
                .update(|prefs| prefs.paired.get_mut(device).unwrap().ssh_pin = Some(pin))?,
            _ => {}
        }
    }
    session.userauth_password(user, pass)?;
    let sftp = session.sftp()?;
    let roots: Vec<&str> = body["multiPaths"]
        .as_array()
        .map(|a| a.iter().filter_map(Value::as_str).collect())
        .unwrap_or_else(|| vec![body["path"].as_str().unwrap_or("/")]);
    let mut names = Vec::new();
    let mut volumes = Vec::new();
    for (i, raw) in roots.into_iter().take(256).enumerate() {
        let Ok(path) = sftp.realpath(Path::new(raw)) else {
            continue;
        };
        if !path.to_string_lossy().starts_with('/') || volumes.contains(&path) {
            continue;
        }
        let fallback = format!("Storage {}", i + 1);
        let name = body["pathNames"]
            .get(i)
            .and_then(Value::as_str)
            .or_else(|| path.file_name()?.to_str())
            .filter(|n| {
                !n.is_empty()
                    && *n != "."
                    && *n != ".."
                    && !n.contains(['/', '\\'])
                    && !n.chars().any(char::is_control)
            })
            .unwrap_or(&fallback);
        let mut label = name.to_owned();
        let mut suffix = 2;
        while names.contains(&label) {
            label = format!("{name} ({suffix})");
            suffix += 1;
        }
        names.push(label);
        volumes.push(path);
    }
    let roots = volumes;
    if roots.is_empty() {
        return Err("The phone did not export a storage folder".into());
    }
    index(
        state,
        device,
        generation,
        epoch,
        PhoneFs::Sftp(sftp),
        roots,
        names,
    )
}

pub(crate) fn index(
    state: Shared,
    device: &str,
    generation: Uuid,
    epoch: Uuid,
    fs: PhoneFs,
    roots: Vec<PathBuf>,
    names: Vec<String>,
) -> Result<Arc<Library>> {
    let library = Arc::new(Library {
        fs,
        roots,
        names,
        generation,
        epoch,
        records: OnceLock::new(),
    });
    {
        let mut ws = state.lock().unwrap();
        if !ws.pairing_matches(device, generation, epoch) {
            return Err("Phone pairing changed".into());
        }
        ws.live.get_mut(device).unwrap().photos = Some(library.clone());
    }
    let storage = &library.fs;
    let mut folders = Vec::new();
    for root in &library.roots {
        for (path, stat) in storage.readdir(Path::new(root))? {
            if stat.is_dir()
                && matches!(
                    path.file_name().and_then(|p| p.to_str()),
                    Some("DCIM" | "Pictures" | "Download")
                )
            {
                folders.push((path, 0));
            }
        }
    }
    let mut records = BTreeMap::new();
    let mut seen = 0;
    while let Some((folder, depth)) = folders.pop() {
        if !state
            .lock()
            .unwrap()
            .pairing_matches(device, generation, epoch)
        {
            return Err("Phone disconnected".into());
        }
        seen += 1;
        if seen > 10000 || records.len() > 60000 {
            return Err("Photo library exceeds indexing limit".into());
        }
        let Ok(entries) = storage.readdir(&folder) else {
            continue;
        };
        for (path, stat) in entries {
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if name.starts_with('.')
                || name.contains(['/', '\\'])
                || path.parent() != Some(folder.as_path())
            {
                continue;
            }
            if stat.is_dir() && depth < 48 {
                folders.push((path, depth + 1));
            } else if stat.is_file() && extension(name) {
                let album = folder.file_name().unwrap_or_default().to_string_lossy();
                let id = library.photo_id(&path)?;
                records.insert(
                    id,
                    Photo {
                        name: name.into(),
                        path,
                        album: if album.eq_ignore_ascii_case("DCIM") {
                            "Camera".into()
                        } else {
                            album.into_owned()
                        },
                        size: stat.size.unwrap_or(0),
                        modified: stat.mtime.unwrap_or(0),
                    },
                );
            }
        }
    }
    let catalog: crate::photo_cache::Catalog = records
        .iter()
        .map(|(id, p)| (id.clone(), p.view(id)))
        .collect();
    let _ = library.records.set(records);
    let index = state
        .lock()
        .unwrap()
        .profile
        .history_path(device, "photos")
        .ok_or("Phone pairing changed")?;
    let staged = (|| -> Result<tempfile::NamedTempFile> {
        let mut temp = tempfile::NamedTempFile::new_in(index.parent().unwrap())?;
        let mut output = std::io::BufWriter::new(&mut temp);
        serde_json::to_writer(&mut output, &catalog)?;
        std::io::Write::flush(&mut output)?;
        drop(output);
        Ok(temp)
    })();
    let mut ws = state.lock().unwrap();
    if !ws.pairing_matches(device, generation, epoch) {
        return Err("Phone pairing changed".into());
    }
    ws.set_photo_catalog(device, catalog);
    if let Ok(temp) = staged {
        let _ = temp.persist(index);
    }
    Ok(library)
}
