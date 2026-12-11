//! Payload sockets authenticate the same pinned peer as the control connection.
use crate::{network::Network, profile::Result, workspace::Shared};
use nearo_core::protocol::packet;
use serde_json::{json, Value};
use std::{
    net::{IpAddr, Ipv4Addr, SocketAddr},
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use tempfile::NamedTempFile;
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    time::timeout,
};
use uuid::Uuid;

pub const LIMIT: u64 = 8 * 1024 * 1024 * 1024;
const IDLE: Duration = Duration::from_secs(20);
pub(crate) fn filename(raw: &str) -> String {
    let name = raw
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("")
        .trim_matches(['.', ' ']);
    let safe: String = name
        .chars()
        .filter(|c| !c.is_control() && !"<>:\"|?*".contains(*c))
        .take(110)
        .collect();
    let stem = safe
        .split('.')
        .next()
        .unwrap_or("")
        .trim_end()
        .to_ascii_uppercase();
    if safe.is_empty()
        || ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"].contains(&stem.as_str())
        || ["COM", "LPT"].iter().any(|prefix| {
            stem.strip_prefix(prefix).is_some_and(|n| {
                ["1", "2", "3", "4", "5", "6", "7", "8", "9", "¹", "²", "³"].contains(&n)
            })
        })
    {
        return format!("attachment-{}", Uuid::new_v4().simple());
    }
    safe
}
pub(crate) fn persist(file: NamedTempFile, dir: &Path, name: &str) -> Result<PathBuf> {
    let mut pending = file;
    let base = Path::new(name);
    for n in 0..10000 {
        let dest = if n == 0 {
            dir.join(name)
        } else {
            let stem = base.file_stem().unwrap_or_default().to_string_lossy();
            let ext = base
                .extension()
                .map(|s| format!(".{}", s.to_string_lossy()))
                .unwrap_or_default();
            dir.join(format!("{stem} ({n}){ext}"))
        };
        match pending.persist_noclobber(&dest) {
            Ok(_) => return Ok(dest),
            Err(e) if e.error.kind() == std::io::ErrorKind::AlreadyExists => pending = e.file,
            Err(e) => return Err(e.error.into()),
        }
    }
    Err("Too many files with the same name".into())
}
fn check(state: &Shared, id: &str, generation: Uuid, epoch: Uuid) -> Result<()> {
    let ws = state.lock().unwrap();
    if !ws.session_matches(id, generation) || ws.live[id].tx.epoch != epoch {
        return Err("Phone pairing or session changed".into());
    }
    Ok(())
}
async fn copy_exact<R: AsyncRead + Unpin, W: AsyncWrite + Unpin>(
    mut source: R,
    mut dest: W,
    count: u64,
    state: &Shared,
    id: &str,
    generation: Uuid,
    epoch: Uuid,
) -> Result<()> {
    let mut left = count;
    let mut buf = vec![0; 64 * 1024];
    while left > 0 {
        check(state, id, generation, epoch)?;
        let take = left.min(buf.len() as u64) as usize;
        let n = timeout(IDLE, source.read(&mut buf[..take])).await??;
        if n == 0 {
            return Err("File transfer ended early".into());
        }
        timeout(IDLE, dest.write_all(&buf[..n])).await??;
        left -= n as u64;
    }
    timeout(IDLE, dest.flush()).await??;
    check(state, id, generation, epoch)
}
impl Network {
    pub async fn send_file(
        &self,
        id: &str,
        generation: Uuid,
        epoch: Uuid,
        name: &str,
        file: std::fs::File,
    ) -> Result<()> {
        let _permit = self.transfers.try_acquire()?;
        let size = file.metadata()?.len();
        if size > LIMIT {
            return Err("File exceeds transfer limit".into());
        }
        let name = filename(name);
        let mut listener = None;
        let ip = if self.local {
            Ipv4Addr::LOCALHOST
        } else {
            Ipv4Addr::UNSPECIFIED
        };
        for port in 1739..=1764 {
            if let Ok(sock) = TcpListener::bind((ip, port)).await {
                listener = Some(sock);
                break;
            }
        }
        let listener = listener.ok_or("No file transfer port available")?;
        let port = listener.local_addr()?.port();
        let (cert, tx) = self.state.lock().unwrap().payload_peer(id, generation)?;
        if tx.epoch != epoch {
            return Err("Phone pairing changed".into());
        }
        let mut message = packet(
            "kdeconnect.share.request",
            json!({"filename":name,"numberOfFiles":1,"totalPayloadSize":size}),
        );
        message["payloadSize"] = size.into();
        message["payloadTransferInfo"] = json!({"port":port});
        tx.try_send(message)?;
        let (socket, _) = timeout(Duration::from_secs(45), listener.accept()).await??;
        let mut tls = timeout(IDLE, self.config.accept.accept(socket)).await??;
        if tls
            .get_ref()
            .1
            .peer_certificates()
            .and_then(|c| c.first())
            .map(AsRef::as_ref)
            != Some(cert.as_slice())
        {
            return Err("File recipient certificate changed".into());
        }
        let mut source = tokio::fs::File::from_std(file);
        tokio::io::AsyncSeekExt::rewind(&mut source).await?;
        copy_exact(
            source,
            &mut tls,
            size,
            &self.state,
            id,
            generation,
            tx.epoch,
        )
        .await?;
        let _ = timeout(IDLE, tls.shutdown()).await;
        self.state
            .lock()
            .unwrap()
            .file_completed(id, generation, epoch, &name, size, false);
        Ok(())
    }
    pub fn incoming_payload(
        self: &Arc<Self>,
        id: &str,
        generation: Uuid,
        ip: IpAddr,
        value: &Value,
    ) {
        let Some(size) = value["payloadSize"].as_u64().filter(|n| *n <= LIMIT) else {
            return;
        };
        let Some(port) = value["payloadTransferInfo"]["port"]
            .as_u64()
            .filter(|p| (1739..=1764).contains(p))
        else {
            return;
        };
        enum Payload {
            File(String),
            Artwork(Uuid),
        }
        let payload = if value["type"] == "kdeconnect.mpris" {
            if size > 8 << 20 || value["body"]["transferringAlbumArt"] != true {
                return;
            }
            let Some(version) = self
                .state
                .lock()
                .unwrap()
                .expected_artwork(id, &value["body"])
            else {
                return;
            };
            Payload::Artwork(version)
        } else if let Some(name) = value["body"]["filename"].as_str() {
            Payload::File(filename(name))
        } else {
            return;
        };
        let Ok((cert, tx)) = self.state.lock().unwrap().payload_peer(id, generation) else {
            return;
        };
        let Ok(permit) = self.transfers.clone().try_acquire_owned() else {
            return;
        };
        let net = self.clone();
        let id = id.to_owned();
        tokio::spawn(async move {
            let _permit = permit;
            let result: Result<()> = async {
                let socket =
                    timeout(IDLE, TcpStream::connect(SocketAddr::new(ip, port as u16))).await??;
                let tls = timeout(
                    IDLE,
                    net.config.connect.connect(
                        rustls::pki_types::ServerName::try_from("nearo.local")?,
                        socket,
                    ),
                )
                .await??;
                if tls
                    .get_ref()
                    .1
                    .peer_certificates()
                    .and_then(|c| c.first())
                    .map(AsRef::as_ref)
                    != Some(cert.as_slice())
                {
                    return Err("File sender certificate changed".into());
                }
                let name = match payload {
                    Payload::File(name) => name,
                    Payload::Artwork(version) => {
                        let mut data = Vec::with_capacity(size as usize);
                        copy_exact(tls, &mut data, size, &net.state, &id, generation, tx.epoch)
                            .await?;
                        let jpeg =
                            tokio::task::spawn_blocking(move || crate::photos::render(&data, 384))
                                .await??;
                        let mut ws = net.state.lock().unwrap();
                        if ws.pairing_matches(&id, generation, tx.epoch) {
                            ws.store_artwork(&id, version, jpeg);
                        }
                        return Ok(());
                    }
                };
                let dir = net.receive_folder(&id);
                tokio::fs::create_dir_all(&dir).await?;
                let file = NamedTempFile::new_in(&dir)?;
                let out = tokio::fs::File::from_std(file.reopen()?);
                copy_exact(tls, out, size, &net.state, &id, generation, tx.epoch).await?;
                let mut state = net.state.lock().unwrap();
                if !state.session_matches(&id, generation) || state.live[&id].tx.epoch != tx.epoch {
                    return Err("Phone disconnected".into());
                }
                let saved = persist(file, &dir, &name)?;
                state.file_completed(
                    &id,
                    generation,
                    tx.epoch,
                    &saved.file_name().unwrap().to_string_lossy(),
                    size,
                    true,
                );
                drop(state);
                #[cfg(target_os = "macos")]
                crate::mac_notices::received_file(&saved);
                Ok(())
            }
            .await;
            if let Err(e) = result {
                eprintln!("Incoming file transfer failed: {e}");
            }
        });
    }
}
