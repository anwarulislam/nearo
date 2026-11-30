use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::Value;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::time::Duration;

pub const REQUEST_LIMIT: usize = 1 << 20;
pub const REPLY_LIMIT: usize = 32 << 20;
pub type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;

pub struct Endpoint {
    directory: PathBuf,
    name: String,
}

impl Endpoint {
    pub fn new(name: &str) -> Result<Self> {
        if name.is_empty()
            || name.len() > 32
            || !name
                .bytes()
                .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
        {
            return Err("Use 1–32 lowercase letters, digits, or hyphens for the profile.".into());
        }
        Ok(Self {
            directory: format!("/private/tmp/nearo-control-{}", unsafe { libc::getuid() }).into(),
            name: name.to_owned(),
        })
    }

    pub fn path(&self) -> PathBuf {
        self.directory.join(format!("{}.sock", self.name))
    }

    pub fn check_directory(&self, create: bool) -> Result<()> {
        if create {
            match fs::DirBuilder::new().mode(0o700).create(&self.directory) {
                Err(e) if e.kind() != io::ErrorKind::AlreadyExists => return Err(e.into()),
                _ => {}
            }
        }
        let info = fs::symlink_metadata(&self.directory)?;
        if !info.is_dir() || info.uid() != unsafe { libc::geteuid() } || info.mode() & 0o077 != 0 {
            return Err("Private control directory unavailable.".into());
        }
        Ok(())
    }

    fn lock_file(&self, create: bool) -> io::Result<File> {
        OpenOptions::new()
            .read(true)
            .write(create)
            .create(create)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(self.directory.join(format!("{}.lock", self.name)))
    }

    pub fn claim(&self) -> Result<File> {
        self.check_directory(true)?;
        let lock = self.lock_file(true)?;
        match lock.try_lock() {
            Ok(()) => Ok(lock),
            Err(std::fs::TryLockError::WouldBlock) => {
                Err(format!("A service already owns profile '{}'.", self.name).into())
            }
            Err(std::fs::TryLockError::Error(e)) => Err(e.into()),
        }
    }

    pub fn has_owner(&self) -> Result<bool> {
        self.check_directory(false)?;
        let file = match self.lock_file(false) {
            Ok(f) => f,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
            Err(e) => return Err(e.into()),
        };
        match file.try_lock_shared() {
            Ok(()) => Ok(false),
            Err(std::fs::TryLockError::WouldBlock) => Ok(true),
            Err(std::fs::TryLockError::Error(e)) => Err(e.into()),
        }
    }

    pub fn request(&self, request: &Value) -> Result<(Value, Vec<u8>)> {
        self.check_directory(false)?;
        let mut socket = UnixStream::connect(self.path())
            .map_err(|_| format!("Cannot reach nearod for profile '{}'.", self.name))?;
        let long = request["operation"]["name"] == "sendFiles"
            || matches!(
                request["action"].as_str(),
                Some("listFiles" | "photoPreview")
            )
            || matches!(
                request["operation"]["name"].as_str(),
                Some(
                    "savePhoto" | "syncCalls" | "mount" | "eject" | "checkUpdate" | "installUpdate"
                )
            );
        configure(&socket, if long { 120 } else { 5 })?;
        write_frame(&mut socket, request, REQUEST_LIMIT)?;
        let mut stream = BufReader::new(socket);
        let mut reply: Value = serde_json::from_slice(&read_frame(&mut stream, REPLY_LIMIT)?)?;
        let mut part = &mut reply;
        let mut continuation: Value;
        let mut bytes = Vec::new();
        loop {
            if !part.is_object() {
                return Err("Invalid local service reply.".into());
            }
            if let Some(e) = part["error"].as_str() {
                return Err(e.to_owned().into());
            }
            if let Some(content) = part["content"].take().as_str() {
                STANDARD.decode_vec(content, &mut bytes)?;
            }
            let Some(offset) = part["nextOffset"].as_u64() else {
                break;
            };
            if bytes.is_empty() || offset != bytes.len() as u64 {
                return Err("Incomplete workspace reply.".into());
            }
            continuation = serde_json::from_slice(&read_frame(&mut stream, REPLY_LIMIT)?)?;
            if continuation["content"].as_str().unwrap_or("").is_empty() {
                return Err("Empty workspace chunk.".into());
            }
            part = &mut continuation;
        }
        if let Some(obj) = reply.as_object_mut() {
            obj.remove("content");
            obj.remove("nextOffset");
        }
        Ok((reply, bytes))
    }
}

pub fn configure(stream: &UnixStream, seconds: u64) -> Result<()> {
    let (mut uid, mut gid) = (0, 0);
    if unsafe { libc::getpeereid(stream.as_raw_fd(), &mut uid, &mut gid) } != 0
        || uid != unsafe { libc::geteuid() }
    {
        return Err("Control peer has a different owner.".into());
    }
    // A native app embedding this library can have the default SIGPIPE handler.
    let enabled: libc::c_int = 1;
    let status = unsafe {
        libc::setsockopt(
            stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_NOSIGPIPE,
            (&enabled as *const libc::c_int).cast(),
            std::mem::size_of_val(&enabled) as libc::socklen_t,
        )
    };
    if status != 0 {
        return Err(io::Error::last_os_error().into());
    }
    let timeout = Some(Duration::from_secs(seconds));
    stream.set_read_timeout(timeout)?;
    stream.set_write_timeout(timeout)?;
    Ok(())
}

pub fn read_frame(reader: &mut impl BufRead, limit: usize) -> Result<Vec<u8>> {
    let mut bytes = Vec::new();
    reader.take(limit as u64).read_until(b'\n', &mut bytes)?;
    if bytes.pop() != Some(b'\n') {
        return Err("Incomplete or oversized control message.".into());
    }
    Ok(bytes)
}

pub fn write_frame(stream: &mut UnixStream, value: &Value, limit: usize) -> Result<()> {
    let bytes = serde_json::to_vec(value)?;
    if bytes.len() >= limit {
        return Err("Control message is too large.".into());
    }
    stream.write_all(&bytes)?;
    stream.write_all(b"\n")?;
    Ok(())
}
