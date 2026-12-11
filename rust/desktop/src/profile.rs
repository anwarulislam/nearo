use rcgen::{CertificateParams, DistinguishedName, DnType, KeyPair};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    fs::{self, File, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
};
use uuid::Uuid;

pub type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;

#[derive(Serialize, Deserialize)]
pub struct Identity {
    pub id: String,
    pub cert: Vec<u8>,
    pub key: Vec<u8>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Trust {
    pub fingerprint: String,
    pub name: String,
    pub kind: String,
    #[serde(default = "enabled")]
    pub clipboard: bool,
    #[serde(default = "enabled")]
    pub notifications: bool,
    #[serde(default)]
    pub since: i64,
    #[serde(default)]
    pub last_seen: Option<i64>,
    #[serde(default)]
    pub ssh_pin: Option<String>,
    #[serde(default)]
    pub cache_id: Option<String>,
    #[serde(default)]
    pub receive_folder: Option<PathBuf>,
    #[serde(default)]
    pub use_adb: bool,
    #[serde(default)]
    pub adb: Option<std::net::SocketAddr>,
}

fn enabled() -> bool {
    true
}
#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Preferences {
    pub paired: BTreeMap<String, Trust>,
    pub theme: Option<String>,
    pub appearance: Option<String>,
    pub name: Option<String>,
    pub reduce_motion: bool,
    pub unlock_modifier: Option<String>,
    pub unlock_key: Option<String>,
    pub tailscale: bool,
    pub commands: Vec<crate::commands::Entry>,
    pub known_hosts: Vec<std::net::Ipv4Addr>,
    pub away_lock: bool,
    pub auto_mount: Option<bool>,
    pub selected_device: Option<String>,
    pub copy_codes: bool,
    pub shortcuts: bool,
    pub pause_calls: Option<bool>,
    pub call_card: Option<bool>,
    pub auto_update: Option<bool>,
    pub last_update_check: u64,
    pub available_update: Option<String>,
}

pub struct Profile {
    dir: PathBuf,
    _lock: File,
    pub identity: Identity,
    pub prefs: Preferences,
}

impl Profile {
    pub fn open(dir: PathBuf) -> Result<Self> {
        Self::open_with(dir, || Ok(None))
    }
    pub(crate) fn open_with(
        dir: PathBuf,
        import: impl FnOnce() -> Result<Option<(Identity, Preferences)>>,
    ) -> Result<Self> {
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            builder.mode(0o700);
        }
        builder.create(&dir)?;
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(dir.join("service.lock"))?;
        lock.try_lock()
            .map_err(|e| io::Error::other(format!("Cannot open Nearo profile: {e}")))?;
        let cert_file = dir.join("identity.json");
        let mut initial = Preferences::default();
        let identity = match fs::read(&cert_file) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                if let Some((identity, prefs)) = import()? {
                    initial = prefs;
                    identity
                } else {
                    let id = Uuid::new_v4().simple().to_string();
                    let mut params = CertificateParams::default();
                    params.distinguished_name = DistinguishedName::new();
                    params.distinguished_name.push(DnType::CommonName, &id);
                    let key = KeyPair::generate()?;
                    let cert = params.self_signed(&key)?;
                    let identity = Identity {
                        id,
                        cert: cert.der().to_vec(),
                        key: key.serialize_der(),
                    };
                    save(&cert_file, &identity)?;
                    identity
                }
            }
            Err(e) => return Err(e.into()),
        };
        let prefs = match fs::read(dir.join("preferences.json")) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(e) if e.kind() == io::ErrorKind::NotFound => initial,
            Err(e) => return Err(e.into()),
        };
        Ok(Self {
            dir,
            _lock: lock,
            identity,
            prefs,
        })
    }
    pub fn history_path(&self, id: &str, kind: &str) -> Option<PathBuf> {
        let trust = self.prefs.paired.get(id)?;
        Some(history_file(&self.dir, id, trust, kind))
    }

    pub fn load_history<T: DeserializeOwned + Default>(&self, id: &str, kind: &str) -> T {
        let Some(path) = self.history_path(id, kind) else {
            return T::default();
        };
        match fs::read(path) {
            Ok(data) => serde_json::from_slice(&data).unwrap_or_else(|err| {
                eprintln!("Could not decode saved {kind}: {err}");
                T::default()
            }),
            Err(err) => {
                if err.kind() != io::ErrorKind::NotFound {
                    eprintln!("Could not read saved {kind}: {err}");
                }
                T::default()
            }
        }
    }

    pub fn save_history(&self, id: &str, kind: &str, value: &impl Serialize) {
        if let Some(path) = self.history_path(id, kind) {
            if let Err(err) = save(&path, value) {
                eprintln!("Could not save {kind}: {err}");
            }
        }
    }

    pub fn update(&mut self, apply: impl FnOnce(&mut Preferences)) -> Result<()> {
        let mut next = self.prefs.clone();
        apply(&mut next);
        save(&self.dir.join("preferences.json"), &next)?;
        self.prefs = next;
        Ok(())
    }
}
pub(crate) fn save(path: &Path, value: &impl Serialize) -> Result<()> {
    let mut file = tempfile::NamedTempFile::new_in(path.parent().ok_or("Invalid profile path")?)?;
    serde_json::to_writer(&mut file, value)?;
    file.flush()?;
    file.as_file().sync_all()?;
    file.persist(path)?;
    Ok(())
}

pub(crate) fn history_file(dir: &Path, id: &str, trust: &Trust, kind: &str) -> PathBuf {
    let key = Sha256::new()
        .chain_update(id)
        .chain_update(&trust.fingerprint)
        .chain_update(trust.since.to_be_bytes())
        .chain_update(trust.cache_id.as_deref().unwrap_or(""))
        .finalize();
    dir.join(format!("{key:x}-{kind}.json"))
}
