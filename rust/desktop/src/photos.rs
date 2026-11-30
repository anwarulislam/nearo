//! Read the photo folders exported by a paired phone's SFTP plugin.
use crate::{profile::Result, workspace::Shared};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use ssh2::{Session, Sftp};
use std::{
    collections::BTreeMap,
    io::{Cursor, Read},
    net::{SocketAddr, TcpStream},
    path::{Path, PathBuf},
    sync::Arc,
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
    pub(crate) sftp: Sftp,
    pub(crate) roots: Vec<PathBuf>,
    records: BTreeMap<String, Photo>,
}
impl Library {
    pub fn len(&self) -> usize {
        self.records.len()
    }
    pub fn entries(&self) -> Vec<Value> {
        let mut items: Vec<_> = self.records.iter().collect();
        items.sort_by(|a, b| b.1.modified.cmp(&a.1.modified).then(a.0.cmp(b.0)));
        items.into_iter().map(|(id, p)| p.view(id)).collect()
    }
    fn open(&self, id: &str, revision: &str) -> Result<(&Photo, ssh2::File)> {
        let photo = self
            .records
            .get(id)
            .filter(|p| p.revision() == revision)
            .ok_or("Photo changed. Refresh the library.")?;
        let mut file = self.sftp.open(&photo.path)?;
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
        let mut reader = image::ImageReader::new(Cursor::new(bytes)).with_guessed_format()?;
        let mut limits = image::Limits::default();
        limits.max_image_width = Some(16384);
        limits.max_image_height = Some(16384);
        limits.max_alloc = Some(192 << 20);
        reader.limits(limits);
        let bound = if preview { 1440 } else { 320 };
        let image = reader.decode()?.thumbnail(bound, bound).to_rgb8();
        let mut jpeg = Vec::new();
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, 82).encode_image(&image)?;
        Ok(jpeg)
    }
    pub fn save(
        &self,
        state: &Shared,
        device: &str,
        generation: Uuid,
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
            if !state.lock().unwrap().session_matches(device, generation) {
                return Err("Phone disconnected".into());
            }
            let count = remaining.min(buf.len() as u64) as usize;
            file.read_exact(&mut buf[..count])?;
            std::io::Write::write_all(&mut tmp, &buf[..count])?;
            remaining -= count as u64;
        }
        let guard = state.lock().unwrap();
        if !guard.session_matches(device, generation) {
            return Err("Phone disconnected".into());
        }
        crate::transfer::persist(tmp, folder, &crate::transfer::filename(&photo.name))?;
        Ok(())
    }
}
fn extension(name: &str) -> bool {
    name.rsplit_once('.').is_some_and(|(_, ext)| {
        ["jpg", "jpeg", "png", "webp", "gif"].contains(&ext.to_ascii_lowercase().as_str())
    })
}
pub fn scan(
    state: Shared,
    device: &str,
    generation: Uuid,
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
        if !ws.session_matches(device, generation) {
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
    let roots: Vec<PathBuf> = roots
        .into_iter()
        .filter_map(|path| sftp.realpath(Path::new(path)).ok())
        .filter(|p| p.is_absolute())
        .collect();
    if roots.is_empty() {
        return Err("The phone did not export a storage folder".into());
    }
    let mut folders = Vec::new();
    for root in &roots {
        for (path, stat) in sftp.readdir(Path::new(root))? {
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
        if !state.lock().unwrap().session_matches(device, generation) {
            return Err("Phone disconnected".into());
        }
        seen += 1;
        if seen > 10000 || records.len() > 60000 {
            return Err("Photo library exceeds indexing limit".into());
        }
        let Ok(entries) = sftp.readdir(&folder) else {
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
                let id = format!("{:x}", Sha256::digest(path.to_string_lossy().as_bytes()));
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
    Ok(Arc::new(Library {
        sftp,
        records,
        roots,
    }))
}
