use crate::profile::{Profile, Result, Trust};
use nearo_core::{
    phone,
    protocol::{self, packet},
    sms::History,
    theme,
};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    sync::{Arc, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tokio::sync::mpsc;
use uuid::Uuid;

pub type Shared = Arc<Mutex<Workspace>>;
pub const INCOMING: &[&str] = &[
    "kdeconnect.runcommand.request",
    "kdeconnect.share.request",
    "kdeconnect.ping",
    "kdeconnect.sftp",
    "kdeconnect.battery",
    "kdeconnect.connectivity_report",
    "kdeconnect.clipboard",
    "kdeconnect.clipboard.connect",
    "kdeconnect.sms.messages",
    "kdeconnect.contacts.response_uids_timestamps",
    "kdeconnect.contacts.response_vcards",
    "kdeconnect.notification",
    "kdeconnect.telephony",
    "kdeconnect.mpris",
];
pub const OUTGOING: &[&str] = &[
    "kdeconnect.runcommand",
    "kdeconnect.runcommand.output",
    "kdeconnect.lock.request",
    "kdeconnect.telephony.request_mute",
    "kdeconnect.mousepad.request",
    "kdeconnect.sftp.request",
    "kdeconnect.ping",
    "kdeconnect.findmyphone.request",
    "kdeconnect.clipboard",
    "kdeconnect.sms.request",
    "kdeconnect.sms.request_conversation",
    "kdeconnect.sms.request_conversations",
    "kdeconnect.contacts.request_all_uids_timestamps",
    "kdeconnect.contacts.request_vcards_by_uid",
    "kdeconnect.notification.request",
    "kdeconnect.notification.reply",
    "kdeconnect.mpris.request",
    "kdeconnect.share.request",
];
fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}
fn fingerprint(cert: &[u8]) -> String {
    format!("{:x}", Sha256::digest(cert))
}
struct Challenge {
    id: Uuid,
    incoming: bool,
    code: String,
    deadline: Instant,
}
pub(crate) struct Outgoing {
    pub packet: Value,
    pub epoch: Uuid,
}
#[derive(Clone)]
pub(crate) struct Sender {
    tx: mpsc::Sender<Outgoing>,
    pub epoch: Uuid,
}
impl Sender {
    pub fn try_send(&self, packet: Value) -> Result<()> {
        self.tx
            .try_send(Outgoing {
                packet,
                epoch: self.epoch,
            })
            .map_err(|_| "Phone connection busy or closed".into())
    }
}
pub struct Session {
    pub generation: Uuid,
    jobs: BTreeMap<u32, tokio::sync::oneshot::Sender<()>>,
    info: Value,
    cert: Vec<u8>,
    fingerprint: String,
    pub(crate) tx: Sender,
    outgoing: bool,
    challenge: Option<Challenge>,
    pub photos: Option<Arc<crate::photos::Library>>,
    pub(crate) peer_ip: Option<std::net::IpAddr>,
    pub scan_pending: Option<Instant>,
    pub scanning: bool,
    #[cfg(target_os = "macos")]
    pub(crate) mount: Option<std::path::PathBuf>,
    #[cfg(target_os = "macos")]
    pub(crate) mounting: bool,
    #[cfg(target_os = "macos")]
    pub(crate) mount_error: Option<String>,
    pub photo_error: Option<String>,
}
impl Session {
    fn send(&self, name: &str, body: Value) -> Result<()> {
        self.tx
            .try_send(packet(name, body))
            .map_err(|_| "Phone connection busy or closed".into())
    }
    fn challenge(&self) -> Option<&Challenge> {
        self.challenge
            .as_ref()
            .filter(|c| Instant::now() < c.deadline)
    }
    fn sync(&self, notifications: bool) -> Result<()> {
        #[cfg(target_os = "macos")]
        self.send(
            "kdeconnect.mousepad.keyboardstate",
            json!({"state":crate::mac_system::accessibility(),"nearoInputPlatform":"macos"}),
        )?;
        for (name, body) in [
            ("kdeconnect.sms.request_conversations", json!({})),
            ("kdeconnect.contacts.request_all_uids_timestamps", json!({})),
            (
                "kdeconnect.mpris.request",
                json!({"requestPlayerList":true}),
            ),
        ] {
            self.send(name, body)?;
        }
        if notifications {
            self.send("kdeconnect.notification.request", json!({"request":true}))?;
        }
        Ok(())
    }
}
#[derive(Default)]
struct Library {
    last_seen: Option<i64>,
    artwork: Option<Artwork>,
    photos: crate::photo_cache::Catalog,
    battery: Value,
    signal: Value,
    contacts: BTreeMap<String, Value>,
    stamps: HashMap<String, i64>,
    expected_stamps: HashMap<String, i64>,
    notices: BTreeMap<String, Value>,
    calls: nearo_core::calls::CallLog,
    media: Value,
    transfers: Vec<Value>,
}
struct Artwork {
    player: String,
    url: String,
    version: Uuid,
    jpeg: Option<Vec<u8>>,
}
pub struct Workspace {
    #[cfg(target_os = "macos")]
    pub(crate) stopping: bool,
    pub profile: Profile,
    pub live: BTreeMap<String, Session>,
    pub dialing: HashSet<String>,
    libraries: BTreeMap<String, Library>,
    history: History,
    pub clipboard: nearo_core::Clipboard,
    pub(crate) shortcut_names: Vec<crate::commands::Entry>,
    pub pending_clipboard: Option<(String, Uuid, String)>,
}
impl Workspace {
    #[cfg(target_os = "macos")]
    pub(crate) fn phone_connected(&self) -> bool {
        self.live
            .iter()
            .any(|(id, s)| self.session_matches(id, s.generation))
    }

    pub(crate) fn expected_artwork(&self, peer: &str, body: &Value) -> Option<Uuid> {
        let art = self.libraries.get(peer)?.artwork.as_ref()?;
        (art.jpeg.is_none() && body["player"] == art.player && body["albumArtUrl"] == art.url)
            .then_some(art.version)
    }
    pub(crate) fn store_artwork(&mut self, peer: &str, version: Uuid, jpeg: Vec<u8>) {
        if let Some(lib) = self.libraries.get_mut(peer) {
            if let Some(art) = lib.artwork.as_mut().filter(|a| a.version == version) {
                art.jpeg = Some(jpeg);
                lib.media["artwork"] = json!(version);
            }
        }
    }
    pub(crate) fn artwork(&self, peer: &str, version: Uuid) -> Option<&[u8]> {
        if !self.session_matches(peer, self.live.get(peer)?.generation) {
            return None;
        }
        self.libraries
            .get(peer)?
            .artwork
            .as_ref()
            .filter(|art| art.version == version)?
            .jpeg
            .as_deref()
    }
    pub(crate) fn set_photo_catalog(&mut self, peer: &str, catalog: crate::photo_cache::Catalog) {
        self.libraries.entry(peer.to_owned()).or_default().photos = catalog;
    }
    pub(crate) fn cached_photo(
        &self,
        peer: &str,
        id: &str,
        revision: &str,
        preview: bool,
    ) -> Option<std::path::PathBuf> {
        let item = self.libraries.get(peer)?.photos.get(id)?;
        if item["revision"] != revision {
            return None;
        }
        Some(crate::photo_cache::image_path(
            &self.profile.history_path(peer, "photos")?,
            id,
            revision,
            preview,
        ))
    }
    #[cfg(target_os = "macos")]
    pub(crate) fn notice(&self, peer: &str, id: &str) -> Option<&Value> {
        self.libraries.get(peer)?.notices.get(id)
    }
    pub fn new(profile: Profile) -> Self {
        let libraries = profile
            .prefs
            .paired
            .keys()
            .map(|id| {
                let (contacts, stamps) = profile.load_history(id, "contacts");
                let calls =
                    nearo_core::calls::CallLog::with_entries(profile.load_history(id, "calls"));
                (
                    id.clone(),
                    Library {
                        last_seen: profile.load_history(id, "last-seen"),
                        photos: profile.load_history(id, "photos"),
                        contacts,
                        stamps,
                        calls,
                        ..Default::default()
                    },
                )
            })
            .collect();
        Self {
            profile,
            #[cfg(target_os = "macos")]
            stopping: false,
            live: BTreeMap::new(),
            dialing: HashSet::new(),
            libraries,
            history: History::default(),
            clipboard: Default::default(),
            shortcut_names: Vec::new(),
            pending_clipboard: None,
        }
    }
    pub fn identity(&self) -> Value {
        json!({"deviceId":self.profile.identity.id,"deviceName":self.profile.prefs.name.as_deref().unwrap_or("Nearo Desktop"),"deviceType":"desktop","protocolVersion":8})
    }
    pub(crate) fn attach(
        &mut self,
        id: &str,
        generation: Uuid,
        info: Value,
        cert: Vec<u8>,
        tx: mpsc::Sender<Outgoing>,
        outgoing: bool,
    ) -> Result<()> {
        let fp = fingerprint(&cert);
        if id == self.profile.identity.id {
            return Err("Local device".into());
        }
        let trust = self.profile.prefs.paired.get(id);
        if trust.is_some_and(|t| t.fingerprint != fp) {
            return Err("Paired device certificate changed".into());
        }
        if let Some(existing) = self.live.get(id) {
            if existing.fingerprint != fp
                || existing.outgoing == outgoing
                || outgoing != (self.profile.identity.id.as_str() < id)
            {
                return Err("Already connected".into());
            }
        }
        let session = Session {
            jobs: BTreeMap::new(),
            generation,
            info,
            cert,
            fingerprint: fp,
            tx: Sender {
                tx,
                epoch: Uuid::new_v4(),
            },
            outgoing,
            challenge: None,
            photos: None,
            peer_ip: None,
            scan_pending: None,
            scanning: false,
            #[cfg(target_os = "macos")]
            mount: None,
            #[cfg(target_os = "macos")]
            mounting: false,
            #[cfg(target_os = "macos")]
            mount_error: None,
            photo_error: None,
        };
        if let Some(trust) = trust {
            session.send(
                "kdeconnect.runcommand",
                crate::commands::configuration(
                    self.profile.prefs.commands.iter().chain(
                        self.shortcut_names
                            .iter()
                            .filter(|_| self.profile.prefs.shortcuts),
                    ),
                ),
            )?;
            session.sync(trust.notifications)?;
            let connected = now();
            self.libraries.entry(id.to_owned()).or_default().last_seen = Some(connected);
            self.profile.save_history(id, "last-seen", &connected);
        }
        if let Some(lib) = self.libraries.get_mut(id) {
            lib.artwork = None;
            lib.media = Value::Null;
        }
        self.live.insert(id.into(), session);
        Ok(())
    }
    pub fn sync_local_clipboard(&mut self, text: &str, initial: bool) {
        if !self.clipboard.change(text.as_bytes(), 0, 0, now() * 1000) || initial {
            return;
        }
        for (id, link) in &self.live {
            if self
                .profile
                .prefs
                .paired
                .get(id)
                .is_some_and(|p| p.clipboard)
            {
                let _ = link.send("kdeconnect.clipboard", json!({"content":text}));
            }
        }
    }
    pub fn session_matches(&self, id: &str, generation: Uuid) -> bool {
        self.live.get(id).is_some_and(|s| {
            s.generation == generation
                && self
                    .profile
                    .prefs
                    .paired
                    .get(id)
                    .is_some_and(|p| p.fingerprint == s.fingerprint)
        })
    }
    pub(crate) fn pairing_matches(&self, id: &str, generation: Uuid, epoch: Uuid) -> bool {
        self.session_matches(id, generation) && self.live[id].tx.epoch == epoch
    }
    pub(crate) fn payload_peer(&self, id: &str, generation: Uuid) -> Result<(Vec<u8>, Sender)> {
        if !self.session_matches(id, generation) {
            return Err("Phone disconnected or unpaired".into());
        }
        let session = &self.live[id];
        Ok((session.cert.clone(), session.tx.clone()))
    }
    pub fn file_completed(
        &mut self,
        id: &str,
        generation: Uuid,
        epoch: Uuid,
        name: &str,
        size: u64,
        incoming: bool,
    ) {
        if !self.pairing_matches(id, generation, epoch) {
            return;
        }
        let rows = &mut self.libraries.entry(id.into()).or_default().transfers;
        rows.insert(0,json!({"id":Uuid::new_v4().to_string(),"name":name,"size":format!("{size} bytes"),"status":"Completed","direction":if incoming{"Received"}else{"Sent"}}));
        rows.truncate(256);
    }
    pub fn detach(&mut self, id: &str, generation: Uuid) {
        if self
            .live
            .get(id)
            .is_some_and(|s| s.generation == generation)
        {
            self.live.remove(id);
            if let Some(lib) = self.libraries.get_mut(id) {
                lib.calls.disconnect();
            }
        }
    }
    fn trust(&mut self, id: &str) -> Result<()> {
        let link = self.live.get(id).ok_or("Phone disconnected")?;
        let record = Trust {
            fingerprint: link.fingerprint.clone(),
            since: now(),
            last_seen: Some(now()),
            ssh_pin: None,
            cache_id: Some(Uuid::new_v4().to_string()),
            receive_folder: None,
            use_adb: false,
            adb: None,
            clipboard: true,
            notifications: true,
            name: link.info["deviceName"].as_str().unwrap_or(id).into(),
            kind: link.info["deviceType"].as_str().unwrap_or("phone").into(),
        };
        self.profile.update(|p| {
            p.paired.insert(id.into(), record);
        })?;
        let link = self.live.get_mut(id).unwrap();
        link.challenge = None;
        link.tx.epoch = Uuid::new_v4();
        link.send(
            "kdeconnect.runcommand",
            crate::commands::configuration(
                self.profile.prefs.commands.iter().chain(
                    self.shortcut_names
                        .iter()
                        .filter(|_| self.profile.prefs.shortcuts),
                ),
            ),
        )?;
        link.sync(self.profile.prefs.paired[id].notifications)
    }
    fn clear_trust(&mut self, id: &str) -> Result<()> {
        let images = self
            .profile
            .history_path(id, "photos")
            .map(|p| p.with_extension("images"));
        let histories =
            ["calls", "contacts", "photos"].map(|kind| self.profile.history_path(id, kind));
        self.profile.update(|p| {
            p.paired.remove(id);
        })?;
        for path in histories.into_iter().flatten() {
            if let Err(error) = std::fs::remove_file(path) {
                if error.kind() != std::io::ErrorKind::NotFound {
                    eprintln!("Could not remove saved phone history: {error}");
                }
            }
        }
        if let Some(images) = images {
            let _ = std::fs::remove_dir_all(images);
        }
        self.history.perform("forget", json!({"device":id}));
        self.libraries.remove(id);
        if self
            .pending_clipboard
            .as_ref()
            .is_some_and(|(peer, _, _)| peer == id)
        {
            self.pending_clipboard = None;
        }
        Ok(())
    }
    fn forget(&mut self, id: &str) -> Result<()> {
        self.clear_trust(id)?;
        self.live.remove(id);
        Ok(())
    }
    fn start_challenge(&mut self, id: &str, incoming: bool, stamp: i64) -> Result<()> {
        let link = self.live.get_mut(id).ok_or("Phone disconnected")?;
        let code = phone::verification(&self.profile.identity.cert, &link.cert, stamp)
            .ok_or("Cannot compare phone certificates")?;
        link.challenge = Some(Challenge {
            id: Uuid::new_v4(),
            incoming,
            code,
            deadline: Instant::now() + Duration::from_secs(30),
        });
        Ok(())
    }
    pub fn receive(&mut self, id: &str, value: Value) -> Result<()> {
        let kind = value["type"].as_str().unwrap_or("");
        let body = &value["body"];
        let link = self.live.get(id).ok_or("Phone disconnected")?;
        let paired = self.profile.prefs.paired.contains_key(id);
        if kind == "kdeconnect.pair" {
            let Some(pair) = body["pair"].as_bool() else {
                return Ok(());
            };
            let state = link
                .challenge()
                .map(|c| {
                    if c.incoming {
                        "requestedByPeer"
                    } else {
                        "requested"
                    }
                })
                .unwrap_or(if paired { "paired" } else { "notPaired" });
            let stamp = body["timestamp"].as_i64();
            let op = phone::perform(
                "pair",
                &serde_json::to_vec(
                    &json!({"state":state,"pair":pair,"timestamp":stamp,"now":now(),"mismatch":false}),
                )?,
                None,
            );
            match op.as_ref().and_then(Value::as_str) {
                Some("complete") => self.trust(id)?,
                Some("challenge") => self.start_challenge(id, true, stamp.unwrap())?,
                Some("replace") => {
                    self.clear_trust(id)?;
                    let s = self.live.get_mut(id).unwrap();
                    s.tx.epoch = Uuid::new_v4();
                    s.jobs.clear();
                    s.photos = None;
                    s.scan_pending = None;
                    s.scanning = false;
                    s.photo_error = None;
                    #[cfg(target_os = "macos")]
                    {
                        s.mount = None;
                        s.mounting = false;
                    }
                    self.start_challenge(id, true, stamp.unwrap())?;
                }
                Some("cancel") => self.live.get_mut(id).unwrap().challenge = None,
                Some("unpair") => self.forget(id)?,
                _ => {}
            }
            return Ok(());
        }
        if !paired {
            return Ok(());
        }
        if kind == "kdeconnect.runcommand.request" {
            if body["requestCommandList"] == true {
                return link.send(
                    "kdeconnect.runcommand",
                    crate::commands::configuration(
                        self.profile.prefs.commands.iter().chain(
                            self.shortcut_names
                                .iter()
                                .filter(|_| self.profile.prefs.shortcuts),
                        ),
                    ),
                );
            }
            if body["stop"] == true {
                if let Some(key) = body["id"].as_u64().and_then(|v| u32::try_from(v).ok()) {
                    if let Some(cancel) = self.live.get_mut(id).unwrap().jobs.remove(&key) {
                        let _ = cancel.send(());
                    }
                }
            } else if let Some(key) = body["key"].as_str() {
                self.run_command(id, key)?;
            }
            return Ok(());
        }
        let lib = self.libraries.entry(id.into()).or_default();
        match kind {
            "kdeconnect.battery" => {
                if let Some(v) = protocol::battery(body) {
                    lib.battery = v
                }
            }
            "kdeconnect.connectivity_report" => {
                if let Some(v) = protocol::signal(body) {
                    lib.signal = v
                }
            }
            "kdeconnect.sms.messages" => {
                self.history
                    .perform("receive", json!({"device":id,"messages":body["messages"]}));
            }
            "kdeconnect.contacts.response_uids_timestamps" => {
                let Some(uids) = body["uids"].as_array() else {
                    return Ok(());
                };
                let uids: Vec<_> = uids
                    .iter()
                    .filter_map(Value::as_str)
                    .map(str::to_owned)
                    .collect();
                lib.expected_stamps = uids
                    .iter()
                    .map(|uid| (uid.clone(), body[uid].as_i64().unwrap_or(0)))
                    .collect();
                let (changed, removed) =
                    nearo_core::contacts::changes(&uids, &lib.stamps, &lib.expected_stamps);
                if !removed.is_empty() {
                    for uid in removed {
                        lib.contacts.remove(&uid);
                        lib.stamps.remove(&uid);
                    }
                    self.profile
                        .save_history(id, "contacts", &(&lib.contacts, &lib.stamps));
                }
                // The Android plugin accepts a single UID list and splits large
                // responses itself. This also avoids filling the control queue.
                if !changed.is_empty() {
                    link.send(
                        "kdeconnect.contacts.request_vcards_by_uid",
                        json!({"uids":changed}),
                    )?;
                }
            }
            "kdeconnect.contacts.response_vcards" => {
                if let Some(uids) = body["uids"].as_array() {
                    for uid in uids.iter().filter_map(Value::as_str) {
                        if let Some(mut card) =
                            body[uid].as_str().and_then(nearo_core::contacts::vcard)
                        {
                            card["id"] = json!(uid);
                            lib.contacts.insert(uid.into(), card);
                            lib.stamps.insert(
                                uid.into(),
                                lib.expected_stamps.get(uid).copied().unwrap_or(0),
                            );
                        }
                    }
                }
                self.profile
                    .save_history(id, "contacts", &(&lib.contacts, &lib.stamps));
            }
            "kdeconnect.notification" if self.profile.prefs.paired[id].notifications => {
                if let Some(notice) = nearo_core::notifications::notice(body, now() as f64) {
                    let key = notice["id"].as_str().unwrap().to_owned();
                    if self.profile.prefs.copy_codes
                        && link.challenge().is_none()
                        && notice["cancel"] != true
                        && notice["silent"] != true
                    {
                        if let Some(code) = notice["code"].as_str() {
                            self.pending_clipboard =
                                Some((id.into(), link.generation, code.to_owned()));
                        }
                    }
                    if notice["cancel"] == true {
                        lib.notices.remove(&key);
                    } else {
                        lib.notices.insert(key, notice);
                    }
                }
            }
            "kdeconnect.telephony" => {
                lib.calls
                    .record(body, value["id"].as_i64().unwrap_or(0), now() as f64);
                self.profile.save_history(id, "calls", &lib.calls.entries);
            }
            "kdeconnect.clipboard" | "kdeconnect.clipboard.connect"
                if self.profile.prefs.paired[id].clipboard =>
            {
                if let Some(v) = body["content"].as_str() {
                    let ms = now() * 1000;
                    if self.clipboard.change(
                        v.as_bytes(),
                        if kind.ends_with(".connect") { 2 } else { 1 },
                        body["timestamp"].as_i64().unwrap_or(0),
                        ms,
                    ) {
                        self.pending_clipboard = Some((id.into(), link.generation, v.into()));
                    }
                }
            }
            "kdeconnect.mpris" => {
                if let Some(players) = body["playerList"].as_array() {
                    if let Some(player) = players.first().and_then(Value::as_str) {
                        link.send(
                            "kdeconnect.mpris.request",
                            json!({"player":player,"requestNowPlaying":true,"requestVolume":true}),
                        )?
                    } else {
                        lib.media = Value::Null;
                        lib.artwork = None;
                    }
                } else if let Some(player) = body["player"].as_str() {
                    if lib.media["player"] != player {
                        lib.artwork = None;
                        lib.media = json!({"player": player, "volume": 0., "canSetVolume": false});
                    }
                    if let Some(url) = body["albumArtUrl"].as_str() {
                        if !lib.artwork.as_ref().is_some_and(|art| art.url == url) {
                            lib.artwork = None;
                            lib.media["artwork"] = Value::Null;
                            if !url.is_empty() && url.len() <= 8192 {
                                link.send(
                                    "kdeconnect.mpris.request",
                                    json!({"player":player,"albumArtUrl":url}),
                                )?;
                                lib.artwork = Some(Artwork {
                                    player: player.to_owned(),
                                    url: url.to_owned(),
                                    version: Uuid::new_v4(),
                                    jpeg: None,
                                });
                            }
                        }
                    }
                    for (field, source) in [
                        ("title", "title"),
                        ("artist", "artist"),
                        ("album", "album"),
                        ("playing", "isPlaying"),
                        ("canSeek", "canSeek"),
                        ("pos", "pos"),
                        ("length", "length"),
                    ] {
                        if let Some(value) = body.get(source) {
                            lib.media[field] = value.clone();
                        }
                    }
                    if let Some(volume) = body["volume"].as_f64() {
                        lib.media["volume"] = json!(volume.clamp(0., 100.) / 100.);
                        lib.media["canSetVolume"] = true.into();
                    }
                }
            }
            _ => {}
        }
        Ok(())
    }
    pub fn snapshot(&mut self, device: &str, page: &str, thread: &str, port: u16) -> Value {
        let prefs = &self.profile.prefs;
        let mut ids: Vec<_> = self
            .live
            .keys()
            .chain(prefs.paired.keys())
            .cloned()
            .collect();
        ids.sort();
        ids.dedup();
        let selected = ids
            .iter()
            .find(|id| id.as_str() == device)
            .or_else(|| {
                prefs
                    .selected_device
                    .as_ref()
                    .filter(|id| prefs.paired.contains_key(*id) && self.live.contains_key(*id))
            })
            .or_else(|| {
                ids.iter()
                    .find(|id| prefs.paired.contains_key(*id) && self.live.contains_key(*id))
            })
            .or_else(|| ids.iter().find(|id| prefs.paired.contains_key(*id)))
            .or(ids.first())
            .cloned()
            .unwrap_or_default();
        let devices: Vec<_> = ids
            .iter()
            .map(|id| {
                let link = self.live.get(id);
                let trust = prefs.paired.get(id);
                let library = self.libraries.get(id);
                let online = trust.is_some() && link.is_some();
                let name = link
                    .and_then(|s| s.info["deviceName"].as_str())
                    .or_else(|| trust.map(|t| t.name.as_str()))
                    .unwrap_or(id);
                let kind = link
                    .and_then(|s| s.info["deviceType"].as_str())
                    .or_else(|| trust.map(|t| t.kind.as_str()))
                    .unwrap_or("unknown");
                let status = if online {
                    "Connected"
                } else if trust.is_some() {
                    "Offline"
                } else {
                    "Nearby"
                };
                let challenge = link.and_then(Session::challenge);
                json!({
                    "id": id, "name": name, "type": kind, "status": status, "online": online,
                    "pairing":link.map(|s|s.tx.epoch),"generation":link.map(|s|s.generation),"canInput":link.is_some_and(|s| s.info["incomingCapabilities"].as_array().is_some_and(|a| a.iter().any(|v|v=="kdeconnect.mousepad.request"))), "canLock": link.is_some_and(|s| s.info["incomingCapabilities"].as_array().is_some_and(|c| c.iter().any(|v| v == "kdeconnect.lock.request"))), "statusLine": status, "connection": "Wi-Fi",
                    "battery": library.map(|l| &l.battery["currentCharge"]),
                    "charging": library.map(|l| &l.battery["isCharging"]),
                    "network": library.and_then(|l| l.signal["strongest"]["networkType"].as_str()),
                    "awaiting": challenge.is_some(), "pairCode": challenge.map(|c| &c.code),
                    "contacts": library.map_or(0, |l| l.contacts.len()),
                    "commands": prefs.commands.len(),
                    "calls": library.map_or(0, |l| l.calls.entries.len()),
                    "notifications": library.map_or(0, |l| l.notices.len()),
                    "photos": library.map_or(0, |lib| lib.photos.len()),
                })
            })
            .collect();
        let palettes = theme::palettes();
        let name = prefs.theme.as_deref().unwrap_or("Nearo");
        let mut state = json!({
            "devices": devices, "device": selected, "selected": selected,
            "appearance": prefs.appearance.as_deref().unwrap_or("system"),
            "theme": name, "themeColors": palettes[name], "reduceMotion": prefs.reduce_motion,
            "unlockModifier": prefs.unlock_modifier.as_deref().unwrap_or("Alt"),
            "unlockKey": prefs.unlock_key.as_deref().unwrap_or("X"),
            "computerName": self.identity()["deviceName"],
            "platform": std::env::consts::OS, "availableUpdate":prefs.available_update,
            "pages": ["Overview", "Messages", "Contacts", "Calls", "Notifications", "Files", "Photos", "Commands"],
            "detail": {},
        });
        if let Some((id, link)) = self
            .live
            .iter()
            .find(|(_, s)| s.challenge().is_some_and(|c| c.incoming))
        {
            state["request"] = json!({"id":id,"name":link.info["deviceName"],"code":link.challenge().unwrap().code,"fingerprint":link.fingerprint});
        }
        if page == "Commands" {
            #[cfg(target_os = "macos")]
            {
                state["detail"]["shortcuts"] = json!(prefs.shortcuts);
            }
            state["detail"]["commands"] = json!(prefs
                .commands
                .iter()
                .map(|v| json!({"id":v.id,"name":v.name,"code":v.command}))
                .collect::<Vec<_>>());
            return state;
        }
        if page == "Settings" {
            state["themeOptions"] = json!(theme::THEMES.iter().map(|t| t.0).collect::<Vec<_>>());
            state["themePalettes"] = palettes;
            state["settings"] = json!({"mac":self.identity()["deviceName"],"identity":self.profile.identity.id,"fingerprint":fingerprint(&self.profile.identity.cert),"port":port,"version":env!("NEARO_DISPLAY_VERSION"),"lastChecked":prefs.last_update_check,"autoUpdate":prefs.auto_update.unwrap_or(true),"copyCodes":prefs.copy_codes,"shortcuts":prefs.shortcuts,"pauseCalls":prefs.pause_calls.unwrap_or(true),"callCard":prefs.call_card.unwrap_or(true),"tailscale":prefs.tailscale,"reduceMotion":prefs.reduce_motion,
                "paired":prefs.paired.iter().map(|(id,p)|json!({"id":id,"name":p.name,"type":p.kind,"method":if p.use_adb{"adb"}else{"sftp"},"adb":p.adb,"receiveFolder":p.receive_folder,"clipboard":p.clipboard,"notifications":p.notifications,"paired":p.since,"lastSeen":self.libraries.get(id).and_then(|l| l.last_seen).or(p.last_seen)})).collect::<Vec<_>>()});
            #[cfg(target_os = "macos")]
            {
                state["settings"]["build"] = json!(env!("NEARO_BUILD_NUMBER"));
                state["settings"]["notificationStatus"] = json!(crate::mac_system::notification_status());
                state["settings"]["adbInstalled"] = json!(crate::adb::Adb::program().is_file());
                for phone in state["settings"]["paired"].as_array_mut().unwrap() {
                    let link = phone["id"].as_str().and_then(|id| self.live.get(id));
                    phone["mounted"] = json!(link.is_some_and(|s| s.mount.is_some()));
                    phone["driveError"] = json!(link.and_then(|s| s.mount_error.as_deref()));
                }
                state["settings"]["finderMenu"] = json!(crate::mac_system::finder_enabled());
                state["settings"]["login"] = json!(crate::mac_system::login());
                state["settings"]["accessibility"] = json!(crate::mac_system::accessibility());
                state["settings"]["awayLock"] = json!(prefs.away_lock);
                state["settings"]["mount"] = json!(prefs.auto_mount.unwrap_or(true));
            }
        }
        #[cfg(target_os = "macos")]
        if page == "Files" {
            if let Some(s) = self.live.get(&selected) {
                state["detail"]["drive"] = json!(if s.mount.is_some() {
                    "Mounted"
                } else if s.mounting {
                    "Mounting"
                } else {
                    "Ejected"
                });
            }
        }
        if page == "Photos" {
            let mut photos: Vec<_> = self
                .libraries
                .get(&selected)
                .into_iter()
                .flat_map(|lib| lib.photos.values())
                .collect();
            photos.sort_by_key(|photo| std::cmp::Reverse(photo["modified"].as_u64()));
            let s = self.live.get(&selected);
            state["detail"] = json!({"photos":photos,"loading":s.is_some_and(|s| s.scanning||s.scan_pending.is_some_and(|t|t.elapsed()<Duration::from_secs(15))),"problem":s.and_then(|s|s.photo_error.as_ref())});
            return state;
        }
        let Some(lib) = self.libraries.get(&selected) else {
            if self.live.contains_key(&selected) {
                for key in ["threads", "notices", "sims", "contacts", "calls"] {
                    state["detail"][key] = json!([]);
                }
            }
            return state;
        };
        let detail = &mut state["detail"];
        if matches!(page, "Overview" | "Notifications") {
            let mut notices: Vec<_> = lib.notices.values().collect();
            notices.sort_by(|a, b| {
                b["date"]
                    .as_f64()
                    .partial_cmp(&a["date"].as_f64())
                    .unwrap_or(std::cmp::Ordering::Equal)
            });
            detail["notices"] = json!(notices);
            detail["media"] = lib.media.clone();
        }
        if page == "Contacts" {
            detail["contacts"] = json!(lib
                .contacts
                .values()
                .map(|c| {
                    let mut card = c.clone();
                    card["photo"] = json!(false);
                    card
                })
                .collect::<Vec<_>>());
        }
        if page == "Files" {
            detail["transfers"] = json!(lib.transfers);
        }
        if page == "Calls" {
            detail["calls"] = json!(lib.calls.entries.iter().map(|call| {
                let name = call.name.as_deref().or(call.number.as_deref()).unwrap_or("Unknown caller");
                json!({"caller": name, "number": call.number, "kind": call.kind.label(), "date": call.date})
            }).collect::<Vec<_>>());
        }
        if matches!(page, "Overview" | "Messages") {
            let conversations = self
                .history
                .perform("conversations", json!({"device":selected}))
                .unwrap_or(json!([]));
            let mut threads = Vec::new();
            for c in conversations.as_array().into_iter().flatten() {
                let id = c["threadId"].to_string();
                let messages = c["messages"]
                    .as_array()
                    .map(Vec::as_slice)
                    .unwrap_or_default();
                let last = messages.last();
                let address = c["addresses"].get(0).and_then(Value::as_str).unwrap_or("");
                let name = lib
                    .contacts
                    .values()
                    .find(|v| {
                        v["numbers"]
                            .as_array()
                            .is_some_and(|ns| ns.iter().any(|n| n == address))
                    })
                    .and_then(|c| c["name"].as_str())
                    .unwrap_or(address);
                if detail["thread"].is_null() || id == thread {
                    detail["thread"] = json!(id);
                    detail["messages"] =
                        json!(messages.iter().map(|message| json!({
                        "text": message["body"], "out": message["type"] == 2,
                        "date": message["date"].as_f64().unwrap_or(0.) + 978307200.,
                        "attachments": message["attachments"].as_array().map_or(0, Vec::len),
                    })).collect::<Vec<_>>());
                }
                threads.push(json!({
                    "id": id, "name": name, "addresses": c["addresses"], "snippet": last.map(|m| &m["body"]),
                    "date": last.and_then(|m| m["date"].as_f64()).unwrap_or(0.) + 978307200.,
                }));
            }
            detail["threads"] = json!(threads);
            detail["sims"] = json!(lib.signal["subscriptions"]
                .as_object()
                .into_iter()
                .flatten()
                .enumerate()
                .map(|(i, (id, _))| json!({"id":id,"name":format!("SIM {}",i+1)}))
                .collect::<Vec<_>>());
        }
        state
    }
    #[cfg(target_os = "macos")]
    pub(crate) fn import_calls(
        &mut self,
        id: &str,
        generation: Uuid,
        epoch: Uuid,
        calls: Vec<nearo_core::calls::Entry>,
    ) -> Result<()> {
        if !self.session_matches(id, generation) || self.live[id].tx.epoch != epoch {
            return Err("Phone session changed".into());
        }
        let lib = self.libraries.entry(id.to_owned()).or_default();
        lib.calls.merge(calls);
        self.profile.save_history(id, "calls", &lib.calls.entries);
        Ok(())
    }
    pub fn challenges(&self) -> Vec<Value> {
        self.live
            .iter()
            .filter_map(|(id, s)| {
                s.challenge()
                    .map(|c| json!({"device":id,"id":c.id,"code":c.code,"incoming":c.incoming}))
            })
            .collect()
    }
    pub fn answer_challenge(&mut self, id: &str, request: &str, accept: bool) -> Result<()> {
        let s = self.live.get(id).ok_or("Phone disconnected")?;
        let c = s
            .challenge()
            .filter(|c| c.incoming && Uuid::parse_str(request).ok() == Some(c.id))
            .ok_or("Pairing request expired")?;
        self.action(&json!({"name": if accept {"acceptPair"} else {"declinePair"},"device":id,"id":id,"text":c.code,"value":s.fingerprint}))
    }
    fn run_command(&mut self, id: &str, key: &str) -> Result<()> {
        let command = self
            .profile
            .prefs
            .commands
            .iter()
            .chain(
                self.shortcut_names
                    .iter()
                    .filter(|_| self.profile.prefs.shortcuts),
            )
            .find(|v| v.id == key)
            .ok_or("Unknown local command")?
            .clone();
        let session = self.live.get_mut(id).ok_or("Phone disconnected")?;
        session.jobs.retain(|_, job| !job.is_closed());
        if session.jobs.len() >= 4 {
            return Err("Four commands are already running".into());
        }
        let execution = Uuid::new_v4().as_fields().0;
        let (cancel, rx) = tokio::sync::oneshot::channel();
        session.jobs.insert(execution, cancel);
        let tx = session.tx.clone();
        tokio::spawn(async move {
            let _ = crate::commands::run(command, tx, rx, execution).await;
        });
        Ok(())
    }
    pub(crate) fn edit_local(&mut self, op: &Value) -> Result<()> {
        #[cfg(target_os = "macos")]
        if op["name"] == "setting" {
            match op["id"].as_str() {
                Some(
                    key @ ("notificationsPermission"
                    | "accessibilityPermission"
                    | "finderPermission"),
                ) => return crate::mac_system::permission(key),
                Some(key @ ("login" | "awayLock" | "mount")) => {
                    let on = op["value"]
                        .as_str()
                        .ok_or("Missing value")?
                        .parse::<bool>()?;
                    return match key {
                        "login" => crate::mac_system::set_login(on),
                        "awayLock" => self.profile.update(|p| p.away_lock = on),
                        _ => self.profile.update(|p| p.auto_mount = Some(on)),
                    };
                }
                _ => {}
            }
        }
        if op["name"] == "setting" && op["id"] == "shortcuts" {
            let value = op["value"]
                .as_str()
                .ok_or("Missing value")?
                .parse::<bool>()?;
            self.profile.update(|p| p.shortcuts = value)?;
            crate::commands::publish(self);
            return Ok(());
        }
        if op["name"] == "setting" && matches!(op["id"].as_str(), Some("method" | "adb")) {
            let id = op["device"]
                .as_str()
                .filter(|id| self.profile.prefs.paired.contains_key(*id))
                .ok_or("Choose a paired phone")?;
            let val = op["value"]
                .as_str()
                .ok_or("Missing storage preference")?
                .trim();
            let mut trust = self.profile.prefs.paired[id].clone();
            match op["id"].as_str() {
                Some("method") if matches!(val, "adb" | "sftp") => trust.use_adb = val == "adb",
                Some("adb") if val.is_empty() => trust.adb = None,
                Some("adb") => trust.adb = Some(val.parse::<std::net::SocketAddr>()?),
                _ => return Err("Choose SFTP or ADB".into()),
            }
            if self.live.get(id).is_some_and(|s| {
                s.scanning
                    || s.scan_pending
                        .is_some_and(|t| t.elapsed() < Duration::from_secs(15))
            }) {
                return Err("Wait for the current storage request to finish".into());
            }
            #[cfg(target_os = "macos")]
            if self
                .live
                .get(id)
                .is_some_and(|s| s.mount.is_some() || s.mounting)
            {
                return Err("Eject the phone drive before changing its settings".into());
            }
            self.profile.update(|p| {
                p.paired.insert(id.into(), trust);
            })?;
            if let Some(s) = self.live.get_mut(id) {
                s.photos = None;
                s.photo_error = None;
                s.scan_pending = None;
            }
            return Ok(());
        }
        if op["name"] == "receiveFolder" || (op["name"] == "setting" && op["id"] == "receiveFolder")
        {
            let id = op["device"]
                .as_str()
                .filter(|id| self.profile.prefs.paired.contains_key(*id))
                .ok_or("Choose a paired phone")?;
            let value = op["value"].as_str().ok_or("Missing folder")?;
            let folder = std::path::Path::new(value);
            if !value.is_empty() && !(folder.is_absolute() && folder.is_dir()) {
                return Err("Choose an existing absolute folder".into());
            }
            return self.profile.update(|p| {
                p.paired.get_mut(id).unwrap().receive_folder =
                    (!value.is_empty()).then(|| folder.to_owned())
            });
        }
        crate::commands::edit(self, op)
    }
    pub fn action(&mut self, a: &Value) -> Result<()> {
        let field = |key: &str| a[key].as_str().unwrap_or("");
        let name = field("name");
        let id = field("device");
        let key = field("id");
        let text = field("text");
        if name == "selectDevice" {
            if !self.profile.prefs.paired.contains_key(id) {
                return Err("Choose a paired device".into());
            }
            return self
                .profile
                .update(|p| p.selected_device = Some(id.to_owned()));
        }
        if name == "setting" {
            let value = field("value");
            match key {
                "copyCodes" | "pauseCalls" | "callCard" | "autoUpdate"
                    if ["true", "false"].contains(&value) =>
                {
                    let on = value == "true";
                    self.profile.update(|p| match key {
                        "copyCodes" => p.copy_codes = on,
                        "pauseCalls" => p.pause_calls = Some(on),
                        "callCard" => p.call_card = Some(on),
                        _ => p.auto_update = Some(on),
                    })?;
                }
                "tailscale" if ["true", "false"].contains(&value) => {
                    self.profile.update(|p| p.tailscale = value == "true")?
                }
                "theme" if theme::THEMES.iter().any(|t| t.0 == value) => {
                    self.profile.update(|p| p.theme = Some(value.into()))?
                }
                "unlockModifier"
                    if ["Alt", "Control", "Meta", "Control-Alt", "Meta-Shift"].contains(&value) =>
                {
                    self.profile
                        .update(|p| p.unlock_modifier = Some(value.into()))?
                }
                "unlockKey"
                    if value.len() == 1
                        && value
                            .bytes()
                            .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit()) =>
                {
                    self.profile.update(|p| p.unlock_key = Some(value.into()))?
                }
                "appearance" if ["system", "light", "dark"].contains(&value) => {
                    self.profile.update(|p| p.appearance = Some(value.into()))?
                }
                "reduceMotion" if ["false", "true"].contains(&value) => {
                    self.profile.update(|p| p.reduce_motion = value == "true")?
                }
                "deviceClipboard" | "deviceNotifications"
                    if ["true", "false"].contains(&value)
                        && self.profile.prefs.paired.contains_key(id) =>
                {
                    self.profile.update(|p| {
                        let trust = p.paired.get_mut(id).unwrap();
                        if key == "deviceClipboard" {
                            trust.clipboard = value == "true"
                        } else {
                            trust.notifications = value == "true"
                        }
                    })?;
                }
                "mac" if !text.trim().is_empty() && text.len() <= 128 => {
                    self.profile.update(|p| p.name = Some(text.trim().into()))?
                }
                _ => return Err("Unknown preference or invalid value".into()),
            }
            return Ok(());
        }
        if name == "unpair" {
            if !self.profile.prefs.paired.contains_key(id) {
                return Err("Unknown pairing".into());
            }
            if let Some(link) = self.live.get(id) {
                link.send("kdeconnect.pair", json!({"pair":false}))?
            }
            return self.forget(id);
        }
        let link = self.live.get(id).ok_or("Phone disconnected")?;
        if name == "pair" {
            if link.challenge().is_some() || self.profile.prefs.paired.contains_key(id) {
                return Err("Pairing already active".into());
            }
            let stamp = now();
            link.send("kdeconnect.pair", json!({"pair":true,"timestamp":stamp}))?;
            return self.start_challenge(id, false, stamp);
        }
        if matches!(name, "acceptPair" | "declinePair") {
            if key != id
                || field("value") != link.fingerprint
                || !link
                    .challenge()
                    .is_some_and(|c| c.incoming && c.code == text)
            {
                return Err("Pairing request expired".into());
            }
            if name == "acceptPair" {
                link.send("kdeconnect.pair", json!({"pair":true}))?;
                self.trust(id)?;
            } else {
                link.send("kdeconnect.pair", json!({"pair":false}))?;
                self.live.get_mut(id).unwrap().challenge = None;
            }
            return Ok(());
        }
        if !self
            .profile
            .prefs
            .paired
            .get(id)
            .is_some_and(|p| p.fingerprint == link.fingerprint)
        {
            return Err("Pair this phone first".into());
        }
        if name == "run" {
            return self.run_command(id, key);
        }
        if name == "refreshPhotos" {
            let s = self.live.get_mut(id).unwrap();
            if !s.scanning
                && !s
                    .scan_pending
                    .is_some_and(|t| t.elapsed() < Duration::from_secs(15))
            {
                s.send("kdeconnect.sftp.request", json!({"startBrowsing":true}))?;
                s.scan_pending = Some(Instant::now());
                s.photo_error = None;
            }
            return Ok(());
        }
        let lib = self.libraries.entry(id.into()).or_default();
        let (packet_type, body) = match name {
            "refreshHandset" => return link.sync(self.profile.prefs.paired[id].notifications),
            "refreshMedia" => (
                "kdeconnect.mpris.request",
                json!({"requestPlayerList":true}),
            ),
            "seek" => (
                "kdeconnect.mpris.request",
                json!({"player":lib.media["player"],"SetPosition":text.parse::<u64>()?}),
            ),
            "muteCall" => ("kdeconnect.telephony.request_mute", json!({})),
            "remoteInput" => {
                if text.len() > 16384 {
                    return Err("Input packet is too large".into());
                }
                let body: Value = serde_json::from_str(text)?;
                if !body.is_object() {
                    return Err("Invalid input packet".into());
                }
                ("kdeconnect.mousepad.request", body)
            }
            "lock" => ("kdeconnect.lock.request", json!({"setLocked":true})),
            "shareText" => ("kdeconnect.share.request", json!({"text":text})),
            "shareURL" => ("kdeconnect.share.request", json!({"url":text})),
            "ring" => ("kdeconnect.findmyphone.request", json!({})),
            "ping" => ("kdeconnect.ping", json!({})),
            "clipboard" => ("kdeconnect.clipboard", json!({"content":text})),
            "refreshContacts" => ("kdeconnect.contacts.request_all_uids_timestamps", json!({})),
            "refreshMessages" => ("kdeconnect.sms.request_conversations", json!({})),
            "openThread" | "earlier" => {
                let thread = key.parse::<i64>()?;
                let mut body =
                    json!({"threadID":thread,"rangeStartTimestamp":-1,"numberToRequest":50});
                if name == "earlier" {
                    let page = self
                        .history
                        .perform("earlier", json!({"device":id,"thread":thread}))
                        .ok_or("Thread unavailable")?;
                    body["rangeStartTimestamp"] = page["start"].clone();
                    body["numberToRequest"] = page["count"].clone();
                }
                ("kdeconnect.sms.request_conversation", body)
            }
            "sms" => {
                let addresses = a["addresses"]
                    .as_array()
                    .cloned()
                    .or_else(|| {
                        self.history.perform(
                            "conversation",
                            json!({"device":id,"thread":key.parse::<i64>().ok()}),
                        )?["addresses"]
                            .as_array()
                            .cloned()
                    })
                    .ok_or("Choose a recipient")?;
                let active = lib.signal["subscriptions"]
                    .as_object()
                    .into_iter()
                    .flatten()
                    .filter_map(|(k, _)| k.parse::<i64>().ok())
                    .collect::<Vec<_>>();
                let request = json!({
                    "thread": key.parse::<i64>().ok(), "device": id, "addresses": addresses, "active": active,
                    "sim": field("sim").parse::<i64>().ok().or(a["sim"].as_i64()),
                });
                let dest = self
                    .history
                    .perform("destination", request)
                    .ok_or("Invalid recipient")?;
                let recipients: Vec<String> = serde_json::from_value(dest["addresses"].clone())?;
                let msg = protocol::sms_request(&recipients, text, dest["sim"].as_i64())
                    .ok_or("Message is empty")?;
                link.tx.try_send(msg)?;
                return Ok(());
            }
            "reply" => {
                let code = lib
                    .notices
                    .get(key)
                    .and_then(|n| n["replyId"].as_str())
                    .ok_or("Notification cannot be replied to")?;
                (
                    "kdeconnect.notification.reply",
                    json!({"requestReplyId":code,"message":text}),
                )
            }
            "dismiss" => ("kdeconnect.notification.request", json!({"cancel":key})),
            "clear" => {
                for (key, n) in &lib.notices {
                    if n["dismiss"] == true {
                        link.send("kdeconnect.notification.request", json!({"cancel":key}))?;
                    }
                }
                return Ok(());
            }
            "previous" | "next" | "playPause" => (
                "kdeconnect.mpris.request",
                json!({"player":lib.media["player"],"action":match name{"previous"=>"Previous","next"=>"Next",_=>"PlayPause"}}),
            ),
            "volume" => (
                "kdeconnect.mpris.request",
                json!({"player":lib.media["player"],"setVolume":(text.parse::<f64>()?.clamp(0.,1.)*100.).round() as u32}),
            ),
            _ => return Err("This operation is unavailable on this host".into()),
        };
        link.send(packet_type, body)
    }
}
