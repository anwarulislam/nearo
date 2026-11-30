//! LAN transport for the KDE Connect v8 desktop host.
use crate::{
    profile::Result,
    tls::Config,
    workspace::{Shared, Workspace},
};
use futures_util::{SinkExt, StreamExt};
use nearo_core::{phone, protocol::packet};
use rustls::pki_types::ServerName;
use serde_json::{json, Value};
use std::{
    net::{Ipv4Addr, SocketAddr},
    sync::Arc,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream, UdpSocket},
    sync::{mpsc, Semaphore},
    time::{self, Duration},
};
use tokio_util::codec::{Framed, LinesCodec};
use uuid::Uuid;

pub const PORT: u16 = 1716;
const MAX_LINE: usize = 32 << 20;
const TIMEOUT: Duration = Duration::from_secs(10);
pub struct Network {
    pub(crate) state: Shared,
    pub(crate) config: Config,
    slots: Arc<Semaphore>,
    #[cfg(target_os = "macos")]
    pub(crate) effects: Arc<Semaphore>,
    udp: UdpSocket,
    port: u16,
    pub(crate) local: bool,
    pub(crate) transfers: Arc<Semaphore>,
    pub(crate) downloads: std::path::PathBuf,
}

impl Network {
    pub async fn start(state: Shared, local: bool) -> Result<Arc<Self>> {
        let downloads = dirs::download_dir()
            .or_else(dirs::home_dir)
            .ok_or("Download directory unavailable")?
            .join("Nearo");
        Self::start_with_downloads(state, local, downloads).await
    }

    async fn start_with_downloads(
        state: Shared,
        local: bool,
        downloads: std::path::PathBuf,
    ) -> Result<Arc<Self>> {
        let config = Config::new(&state.lock().unwrap().profile.identity)?;
        let mut bound = None;
        for port in if local { 0..=0 } else { PORT..=1764 } {
            if let Ok(sock) = phone::discovery_socket(port, false, local) {
                sock.set_nonblocking(true)?;
                bound = Some(TcpListener::from_std(sock.into())?);
                break;
            }
        }
        let listener = bound.ok_or("Could not bind a KDE Connect TCP port.")?;
        let port = listener.local_addr()?.port();
        let udp = UdpSocket::from_std(
            phone::discovery_socket(if local { 0 } else { PORT }, true, local)?.into(),
        )?;
        let net = Arc::new(Self {
            state,
            config,
            #[cfg(target_os = "macos")]
            effects: Arc::new(Semaphore::new(8)),
            slots: Arc::new(Semaphore::new(24)),
            transfers: Arc::new(Semaphore::new(4)),
            downloads,
            udp,
            port,
            local,
        });
        let this = net.clone();
        tokio::spawn(async move {
            while let Ok((socket, _)) = listener.accept().await {
                this.clone().spawn_session(socket, None);
            }
        });
        let this = net.clone();
        tokio::spawn(async move {
            let mut buf = [0u8; 65536];
            let mut interval = time::interval(Duration::from_secs(30));
            loop {
                tokio::select! {
                    _ = interval.tick(), if !this.local => {
                        let _ = this.announce(SocketAddr::from((Ipv4Addr::BROADCAST, PORT))).await;
                        let (mut hosts,tailnet)={let state=this.state.lock().unwrap();(state.profile.prefs.known_hosts.clone(),state.profile.prefs.tailscale)};
                        if tailnet {hosts.extend(crate::discovery::tailscale().await);}
                        for ip in hosts {let _=this.announce((ip,PORT).into()).await;}
                    }
                    result = this.udp.recv_from(&mut buf) => {
                        let Ok((n, src)) = result else { break };
                        let Some(info) = phone::perform("identity", &buf[..n], None) else { continue };
                        let Some(id) = info["deviceId"].as_str() else { continue };
                        let Some(port) = info["tcpPort"].as_u64().and_then(|p| u16::try_from(p).ok()) else { continue };
                        if id.is_empty() || id.len() > 128 || (!this.local && !(PORT..=1764).contains(&port)) {
                            continue;
                        }
                        this.clone().dial(id.to_owned(), SocketAddr::new(src.ip(), port));
                    }
                }
            }
        });
        if !local {
            let discovery = net.clone();
            tokio::spawn(async move {
                if let Err(error) = crate::discovery::browse(discovery).await {
                    eprintln!("Bonjour discovery unavailable: {error}");
                }
            });
        }
        Ok(net)
    }
    pub fn port(&self) -> u16 {
        self.port
    }
    pub async fn announce(&self, dest: SocketAddr) -> Result<()> {
        if self.local && !dest.ip().is_loopback() {
            return Err("The profile is limited to loopback".into());
        }
        let mut body = self.state.lock().unwrap().identity();
        body["tcpPort"] = self.port.into();
        let mut data = serde_json::to_vec(&packet("kdeconnect.identity", body))?;
        data.push(b'\n');
        self.udp.send_to(&data, dest).await?;
        Ok(())
    }
    pub fn dial(self: Arc<Self>, id: String, addr: SocketAddr) {
        {
            let mut state = self.state.lock().unwrap();
            if id == state.profile.identity.id
                || state.live.contains_key(&id)
                || state.dialing.contains(&id)
                || state.dialing.len() >= 24
            {
                return;
            }
            state.dialing.insert(id.clone());
        }
        tokio::spawn(async move {
            if let Ok(Ok(socket)) = time::timeout(TIMEOUT, TcpStream::connect(addr)).await {
                self.clone().session(socket, Some(&id)).await.ok();
            }
            self.state.lock().unwrap().dialing.remove(&id);
        });
    }
    fn phone_storage(&self, id: &str, generation: Uuid, ip: std::net::IpAddr, body: &Value) {
        let mut state = self.state.lock().unwrap();
        if !state.session_matches(id, generation) {
            return;
        }
        let session = state.live.get_mut(id).unwrap();
        if !session
            .scan_pending
            .is_some_and(|t| t.elapsed() < Duration::from_secs(15))
        {
            return;
        }
        if let Some(reason) = body["errorMessage"].as_str() {
            session.scan_pending = None;
            session.photo_error = Some(reason.to_owned());
            return;
        }
        if !body["password"].is_string() {
            return;
        }
        session.scan_pending = None;
        session.scanning = true;
        let shared = self.state.clone();
        let device = id.to_owned();
        let body = body.clone();
        tokio::task::spawn_blocking(move || {
            let result = crate::photos::scan(shared.clone(), &device, generation, ip, &body);
            let mut state = shared.lock().unwrap();
            if !state.session_matches(&device, generation) {
                return;
            }
            let session = state.live.get_mut(&device).unwrap();
            session.scanning = false;
            match result {
                Ok(library) => session.photos = Some(library),
                Err(e) => session.photo_error = Some(e.to_string()),
            }
        });
    }
    fn spawn_session(self: Arc<Self>, socket: TcpStream, target: Option<String>) {
        tokio::spawn(async move {
            if let Err(error) = self.session(socket, target.as_deref()).await {
                eprintln!("Nearo peer disconnected: {error}");
            }
        });
    }
    async fn session(self: &Arc<Self>, mut socket: TcpStream, target: Option<&str>) -> Result<()> {
        let _permit = self.slots.try_acquire()?;
        let ip = socket.peer_addr()?.ip();
        let (mut stream, info, cert) = time::timeout(TIMEOUT, async {
            let local = self.state.lock().unwrap().identity();
            let (tls, expected) = if let Some(peer) = target {
                let mut hello = local.clone();
                hello["targetDeviceId"] = json!(peer);
                hello["targetProtocolVersion"] = json!(8);
                let mut frame = serde_json::to_vec(&packet("kdeconnect.identity", hello))?;
                frame.push(b'\n');
                socket.write_all(&frame).await?;
                (
                    tokio_rustls::TlsStream::Server(self.config.accept.accept(socket).await?),
                    peer.to_owned(),
                )
            } else {
                let mut data = Vec::new();
                loop {
                    let c = socket.read_u8().await?;
                    if c == b'\n' {
                        break;
                    }
                    if data.len() >= 65536 {
                        return Err("Oversized identity".into());
                    }
                    data.push(c);
                }
                let plain: Value = serde_json::from_slice(&data)?;
                let id = phone::perform("identity", &data, None).ok_or("Invalid identity")?;
                if plain["body"]["targetDeviceId"]
                    .as_str()
                    .is_some_and(|v| v != local["deviceId"])
                {
                    return Err("Different target".into());
                }
                (
                    tokio_rustls::TlsStream::Client(
                        self.config
                            .connect
                            .connect(ServerName::try_from("nearo.local")?, socket)
                            .await?,
                    ),
                    id["deviceId"].as_str().ok_or("Missing ID")?.to_owned(),
                )
            };
            let cert = tls
                .get_ref()
                .1
                .peer_certificates()
                .and_then(|c| c.first())
                .ok_or("Missing peer certificate")?
                .to_vec();
            let mut framed = Framed::new(tls, LinesCodec::new_with_max_length(MAX_LINE));
            let mut full = local;
            full["incomingCapabilities"] = json!(crate::workspace::INCOMING);
            full["outgoingCapabilities"] = json!(crate::workspace::OUTGOING);
            #[cfg(target_os = "macos")]
            {
                full["incomingCapabilities"]
                    .as_array_mut()
                    .unwrap()
                    .extend(crate::mac_plugins::INCOMING.iter().map(|v| json!(v)));
                full["outgoingCapabilities"]
                    .as_array_mut()
                    .unwrap()
                    .extend(crate::mac_plugins::OUTGOING.iter().map(|v| json!(v)));
            }
            framed
                .send(packet("kdeconnect.identity", full).to_string())
                .await?;
            let line = framed.next().await.ok_or("Missing encrypted identity")??;
            let identity = phone::perform("identity", line.as_bytes(), None)
                .ok_or("Invalid encrypted identity")?;
            if expected.is_empty() || expected.len() > 128 || identity["deviceId"] != expected {
                return Err("Identity changed during handshake".into());
            }
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>((framed, identity, cert))
        })
        .await??;
        let id = info["deviceId"].as_str().ok_or("Missing ID")?.to_owned();
        let generation = Uuid::new_v4();
        let (tx, mut rx) = mpsc::channel(64);
        self.state
            .lock()
            .unwrap()
            .attach(&id, generation, info, cert, tx, target.is_some())?;
        let result: Result<()> = async {
            loop {
                tokio::select! {
                    outgoing = rx.recv() => {
                        let Some(message) = outgoing else { break };
                        let value=message.packet;
                        let allowed={
                            let ws=self.state.lock().unwrap();
                            if value["type"]=="kdeconnect.pair" {
                                ws.live.get(&id).map_or(value["body"]["pair"]==false,|s|s.generation==generation)
                            } else { ws.session_matches(&id,generation) && ws.live[&id].tx.epoch==message.epoch }
                        };
                        if allowed {time::timeout(TIMEOUT, stream.send(value.to_string())).await??;}
                    }
                    incoming = stream.next() => {
                        let Some(line) = incoming else { break };
                        let value: Value = serde_json::from_str(&line?)?;
                        if value["type"] == "kdeconnect.share.request" && value["payloadSize"].is_number() {
                            self.incoming_file(&id, generation, ip, &value);
                        } else if value["type"] == "kdeconnect.sftp" {
                            self.phone_storage(&id, generation, ip, &value["body"]);
                        } else {
                            let mut ws = self.state.lock().unwrap();
                            if !ws.live.get(&id).is_some_and(|link| link.generation == generation) { break; }
                            #[cfg(target_os="macos")]
                            if ws.session_matches(&id,generation) {crate::mac_plugins::dispatch(self,&id,generation,ws.live[&id].tx.epoch,&value);}
                            ws.receive(&id, value)?;
                        }
                    }
                }
            }
            Ok(())
        }.await;
        Workspace::detach(&mut self.state.lock().unwrap(), &id, generation);
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::profile::Profile;
    use std::sync::Mutex;

    async fn wait(mut condition: impl FnMut() -> bool) {
        time::timeout(Duration::from_secs(8), async {
            while !condition() {
                time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("expected peer state");
    }
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn real_peers_pair_sync_pin_and_reject_stale_approval() {
        let dir = tempfile::tempdir().unwrap();
        let host = |name: &str| {
            Arc::new(Mutex::new(Workspace::new(
                Profile::open(dir.path().join(name)).unwrap(),
            )))
        };
        let a = host("a");
        let b = host("b");
        let aid = a.lock().unwrap().profile.identity.id.clone();
        let bid = b.lock().unwrap().profile.identity.id.clone();
        let an = Network::start(a.clone(), true).await.unwrap();
        let downloads = dir.path().join("downloads");
        let bn = Network::start_with_downloads(b.clone(), true, downloads.clone())
            .await
            .unwrap();
        let dest = SocketAddr::from((Ipv4Addr::LOCALHOST, bn.port()));
        an.clone().dial(bid.clone(), dest);
        wait(|| {
            a.lock().unwrap().live.contains_key(&bid) && b.lock().unwrap().live.contains_key(&aid)
        })
        .await;
        a.lock()
            .unwrap()
            .action(&json!({"name":"pair","device":bid}))
            .unwrap();
        let request =
            || b.lock().unwrap().snapshot(&aid, "Overview", "", bn.port())["request"].clone();
        wait(|| request().is_object()).await;
        let r = request();
        let mut accept = json!({"name":"acceptPair","device":aid,"id":aid,"value":r["fingerprint"],"text":"expired"});
        assert!(b.lock().unwrap().action(&accept).is_err());
        assert!(!b.lock().unwrap().profile.prefs.paired.contains_key(&aid));
        accept["text"] = r["code"].clone();
        b.lock().unwrap().action(&accept).unwrap();
        wait(|| a.lock().unwrap().profile.prefs.paired.contains_key(&bid)).await;
        assert_eq!(
            a.lock().unwrap().snapshot(&bid, "Overview", "", an.port())["devices"][0]["online"],
            true
        );
        let peer = b.lock().unwrap().live[&aid].tx.clone();
        peer.try_send(packet("kdeconnect.sms.messages", json!({
            "messages": [{"thread_id":42, "date":100000, "body":"hello", "addresses":[{"address":"+123"}]}]
        }))).unwrap();
        peer.try_send(packet(
            "kdeconnect.contacts.response_uids_timestamps",
            json!({"uids":["contact1"], "contact1":1}),
        ))
        .unwrap();
        peer.try_send(packet("kdeconnect.contacts.response_vcards", json!({
            "uids":["contact1"], "contact1":"BEGIN:VCARD\nVERSION:3.0\nFN:Phone Contact\nTEL:+123\nEND:VCARD"
        }))).unwrap();
        peer.try_send(packet(
            "kdeconnect.telephony",
            json!({"event":"ringing", "phoneNumber":"+123"}),
        ))
        .unwrap();
        peer.try_send(packet(
            "kdeconnect.telephony",
            json!({"event":"talking", "phoneNumber":"+123"}),
        ))
        .unwrap();
        drop(peer);
        wait(|| {
            a.lock().unwrap().snapshot(&bid, "Calls", "", an.port())["detail"]["calls"][0]["kind"]
                == "Answered call"
        })
        .await;
        let paths = {
            let mut state = a.lock().unwrap();
            assert_eq!(
                state.snapshot(&bid, "Contacts", "", an.port())["detail"]["contacts"][0]["name"],
                "Phone Contact"
            );
            ["calls", "contacts"].map(|kind| state.profile.history_path(&bid, kind).unwrap())
        };
        assert!(paths.iter().all(|path| path.exists()));
        // Reopen the on-disk data without sharing the running peer's profile lock.
        let restored_dir = dir.path().join("restored");
        std::fs::create_dir(&restored_dir).unwrap();
        for file in std::fs::read_dir(dir.path().join("a")).unwrap() {
            let file = file.unwrap();
            if file.path().extension().is_some_and(|ext| ext == "json") {
                std::fs::copy(file.path(), restored_dir.join(file.file_name())).unwrap();
            }
        }
        let mut restored = Workspace::new(Profile::open(restored_dir).unwrap());
        assert_eq!(
            restored.snapshot(&bid, "Calls", "", 0)["detail"]["calls"][0]["kind"],
            "Answered call"
        );
        assert_eq!(
            restored.snapshot(&bid, "Contacts", "", 0)["detail"]["contacts"][0]["name"],
            "Phone Contact"
        );
        wait(|| {
            a.lock()
                .unwrap()
                .snapshot(&bid, "Messages", "42", an.port())["detail"]["messages"][0]["text"]
                == "hello"
        })
        .await;
        let file = tempfile::NamedTempFile::new_in(dir.path()).unwrap();
        std::fs::write(file.path(), b"isolated transfer").unwrap();
        let generation = a.lock().unwrap().live[&bid].generation;
        an.send_file(&bid, generation, "../sample.txt", file)
            .await
            .unwrap();
        let received = downloads.join("sample.txt");
        wait(|| received.is_file()).await;
        assert_eq!(std::fs::read(received).unwrap(), b"isolated transfer");

        a.lock().unwrap().live.remove(&bid);
        wait(|| !b.lock().unwrap().live.contains_key(&aid)).await;
        an.clone().dial(bid.clone(), dest);
        wait(|| a.lock().unwrap().live.contains_key(&bid)).await;
        assert_eq!(
            a.lock().unwrap().snapshot(&bid, "Overview", "", an.port())["devices"][0]["online"],
            true
        );
        a.lock()
            .unwrap()
            .action(&json!({"name":"unpair","device":bid}))
            .unwrap();
        wait(|| !b.lock().unwrap().profile.prefs.paired.contains_key(&aid)).await;
        assert!(paths.iter().all(|path| !path.exists()));
    }
}
