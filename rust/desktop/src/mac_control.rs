//! The CLI socket uses the same peer generation and pairing challenges as WebKit.
use crate::{network::Network, profile::Result, workspace::Shared};
use base64::{engine::general_purpose::STANDARD, Engine};
use nearo_service::control::{
    configure, read_frame, write_frame, Endpoint, REPLY_LIMIT, REQUEST_LIMIT,
};
use serde_json::{json, Value};
use std::{
    fs,
    io::BufReader,
    os::unix::{fs::PermissionsExt, net::UnixListener},
    sync::Arc,
};
use tokio::{runtime::Handle, sync::Semaphore};

pub struct Listener {
    socket: UnixListener,
    _lock: fs::File,
    endpoint: Endpoint,
}
impl Listener {
    pub fn claim(name: &str) -> Result<Self> {
        let endpoint = Endpoint::new(name)?;
        let lock = endpoint.claim()?;
        let path = endpoint.path();
        match fs::remove_file(&path) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
            _ => {}
        }
        let socket = UnixListener::bind(&path)?;
        fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
        Ok(Self {
            socket,
            _lock: lock,
            endpoint,
        })
    }
    pub fn run(
        self,
        state: Shared,
        net: Arc<Network>,
        app: crate::web::Web,
        url: String,
        rt: Handle,
    ) {
        std::thread::spawn(move || {
            let slots = Arc::new(Semaphore::new(12));
            for socket in self.socket.incoming().flatten() {
                let Ok(slot) = slots.clone().try_acquire_owned() else {
                    continue;
                };
                let (ws, net, app, url, rt) = (
                    state.clone(),
                    net.clone(),
                    app.clone(),
                    url.clone(),
                    rt.clone(),
                );
                std::thread::spawn(move || {
                    let _slot = slot;
                    let mut socket = socket;
                    if configure(&socket, 10).is_err() {
                        return;
                    }
                    let result: Result<Value> = (|| {
                        let input = read_frame(&mut BufReader::new(&socket), REQUEST_LIMIT)?;
                        let arg: Value = serde_json::from_slice(&input)?;
                        handle(&ws, &net, &app, &rt, &url, &arg)
                    })();
                    let exit = result.as_ref().is_ok_and(|v| v["stopping"] == true);
                    let reply = result.unwrap_or_else(|e| json!({"error":e.to_string()}));
                    let _ = write_frame(&mut socket, &reply, REPLY_LIMIT);
                    if exit {
                        std::process::exit(0);
                    }
                });
            }
        });
    }
}
impl Drop for Listener {
    fn drop(&mut self) {
        let _ = fs::remove_file(self.endpoint.path());
    }
}
fn handle(
    state: &Shared,
    net: &Arc<Network>,
    app: &crate::web::Web,
    rt: &Handle,
    url: &str,
    a: &Value,
) -> Result<Value> {
    let value = |key: &str| a[key].as_str().unwrap_or("");
    let id = value("device");
    match value("action") {
        "phoneConnected" => {
            return Ok(json!({"connected":state.lock().unwrap().phone_connected()}))
        }
        "noticeResponse" => {
            crate::mac_notices::respond(&mut state.lock().unwrap(), &a["response"])?;
            return Ok(json!({}));
        }
        "stop" => {
            rt.block_on(crate::mac_drive::prepare_stop(state))?;
            return Ok(json!({"stopping":true}));
        }
        "web" => return Ok(json!({"webURL":url})),
        "widgetStatus" => {
            let snapshot = state
                .lock()
                .unwrap()
                .snapshot("", "Overview", "", net.port());
            let devices: Vec<_> = snapshot["devices"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|device| device["status"] != "Nearby")
                .map(|device| {
                    let connected = device["online"] == true;
                    let mut status = json!({
                        "id":device["id"],"name":device["name"],"connected":connected,
                        "charging":connected && device["charging"] == true
                    });
                    if connected {
                        if let Some(percent) =
                            device["battery"].as_i64().filter(|p| (0..=100).contains(p))
                        {
                            status["batteryPercent"] = json!(percent);
                        }
                    }
                    status
                })
                .collect();
            let mut response = json!({"version":1});
            if devices
                .iter()
                .any(|device| device["id"] == snapshot["selected"])
            {
                response["primaryDeviceId"] = snapshot["selected"].clone();
            }
            response["devices"] = json!(devices);
            return Ok(response);
        }
        "status" | "devices" => {
            let mut ws = state.lock().unwrap();
            let data = ws.snapshot(id, "Overview", "", net.port());
            return Ok(
                json!({"identity":ws.profile.identity.id,"port":net.port(),"devices":data["devices"],"challenges":ws.challenges()}),
            );
        }
        "listFiles" | "photoPreview" => {
            let preview = (a["action"] == "photoPreview").then(|| a["thumbnail"] != true);
            return Ok(
                match rt.block_on(app.read_storage(id, value("path"), preview))? {
                    crate::web::StorageItem::Files(items) => json!({"files":items}),
                    crate::web::StorageItem::Photo(jpeg) => json!({"jpeg":STANDARD.encode(jpeg)}),
                },
            );
        }
        "workspace" => {
            let section = value("section").to_ascii_lowercase();
            let thread = value("path");
            let mut ws = state.lock().unwrap();
            let page = match section.as_str() {
                "contacts" => "Contacts",
                "messages" | "sims" => "Messages",
                "calls" => "Calls",
                "files" | "transfers" | "drives" => "Files",
                "notifications" => "Notifications",
                "photos" => "Photos",
                "commands" => "Commands",
                "settings" | "preferences" => "Settings",
                "overview" | "media" | "web" | "updates" => "Overview",
                _ => return Err("Unknown workspace section".into()),
            };
            if !matches!(
                section.as_str(),
                "settings" | "preferences" | "drives" | "web" | "updates" | "commands"
            ) && (id.is_empty()
                || (!ws.live.contains_key(id) && !ws.profile.prefs.paired.contains_key(id)))
            {
                return Err("Choose a known phone".into());
            }
            let mut snapshot = ws.snapshot(id, page, thread, net.port());
            let detail = &mut snapshot["detail"];
            let data = match section.as_str() {
                "messages" if !thread.is_empty() => {
                    if detail["thread"] != thread {
                        return Err("Unknown conversation".into());
                    }
                    json!({"threadId":thread,"messages":detail["messages"],"addresses":detail["threads"].as_array().and_then(|rows|rows.iter().find(|v|v["id"]==thread)).map(|v|&v["addresses"])})
                }
                "messages" => detail["threads"]
                    .as_array()
                    .cloned()
                    .unwrap_or_default()
                    .into(),
                "files" | "transfers" => detail["transfers"]
                    .as_array()
                    .cloned()
                    .unwrap_or_default()
                    .into(),
                "notifications" => detail["notices"]
                    .as_array()
                    .cloned()
                    .unwrap_or_default()
                    .into(),
                "contacts" | "calls" | "photos" | "commands" | "sims" => detail[&section]
                    .as_array()
                    .cloned()
                    .unwrap_or_default()
                    .into(),
                "media" => detail["media"].take(),
                "overview" => snapshot["devices"]
                    .as_array()
                    .and_then(|r| r.iter().find(|v| v["id"] == id))
                    .cloned()
                    .unwrap_or(Value::Null),
                "web" => json!({"enabled":true,"link":url,"configuring":false}),
                "updates" => {
                    json!({"automatic":ws.profile.prefs.auto_update.unwrap_or(true),"lastChecked":ws.profile.prefs.last_update_check,"available":ws.profile.prefs.available_update})
                }
                "drives" => {
                    let mounts: std::collections::BTreeMap<_, _> = ws
                        .live
                        .iter()
                        .filter_map(|(id, s)| Some((id, s.mount.as_ref()?)))
                        .collect();
                    json!({"enabled":ws.profile.prefs.auto_mount.unwrap_or(true),"mounts":mounts,"mounting":ws.live.iter().filter(|(_,s)|s.mounting).map(|(id,_)|id).collect::<Vec<_>>()})
                }
                "preferences" => {
                    let mut prefs = snapshot["settings"].take();
                    for key in ["appearance", "theme", "reduceMotion"] {
                        prefs[key] = snapshot[key].take();
                    }
                    if let Some(t) = ws.profile.prefs.paired.get(id) {
                        prefs["deviceClipboard"] = t.clipboard.into();
                        prefs["deviceNotifications"] = t.notifications.into();
                        prefs["receiveFolder"] = json!(net.downloads);
                        if let Some(ref folder) = t.receive_folder {
                            prefs["receiveFolder"] = json!(folder);
                        }
                        prefs["method"] = json!(if t.use_adb { "adb" } else { "sftp" });
                        prefs["adb"] = json!(t.adb);
                    }
                    prefs
                }
                _ => snapshot["settings"].take(),
            };
            return Ok(json!({"content":STANDARD.encode(serde_json::to_vec(&data)?)}));
        }
        "connect" => {
            let addr = std::net::SocketAddr::new(
                value("host").parse()?,
                u16::try_from(a["port"].as_u64().ok_or("Missing port")?)?,
            );
            if net.local && !addr.ip().is_loopback() {
                return Err("Loopback profile requires a loopback address".into());
            }
            let _enter = rt.enter();
            net.clone().dial(id.to_owned(), addr);
        }
        "accept" | "decline" => state.lock().unwrap().answer_challenge(
            id,
            value("challenge"),
            a["action"] == "accept",
        )?,
        "command" if a["operation"]["name"] == "sendFiles" => {
            let op = &a["operation"];
            let id = op["device"].as_str().ok_or("Missing phone")?;
            let (generation, epoch) = {
                let ws = state.lock().unwrap();
                let s = ws.live.get(id).ok_or("Phone disconnected")?;
                if !ws.session_matches(id, s.generation) {
                    return Err("Pair the phone first".into());
                }
                (s.generation, s.tx.epoch)
            };
            if op["generation"]
                .as_str()
                .is_some_and(|g| uuid::Uuid::parse_str(g).ok() != Some(generation))
            {
                return Err("Phone session changed".into());
            }
            for item in op["addresses"].as_array().ok_or("Missing files")? {
                let path = std::path::Path::new(item.as_str().ok_or("Invalid filename")?);
                let name = path
                    .file_name()
                    .and_then(|s| s.to_str())
                    .ok_or("Invalid filename")?;
                let source = fs::File::open(path)?;
                if !source.metadata()?.is_file()
                    || source.metadata()?.len() > crate::transfer::LIMIT
                {
                    return Err("Unsupported file".into());
                }
                rt.block_on(net.send_file(id, generation, epoch, name, source))?;
            }
        }
        "command" => {
            let op = &a["operation"];
            if let Some(g) = op["generation"].as_str() {
                if !state.lock().unwrap().session_matches(
                    op["device"].as_str().unwrap_or(""),
                    uuid::Uuid::parse_str(g)?,
                ) {
                    return Err("Phone session changed".into());
                }
            }
            if matches!(
                op["name"].as_str(),
                Some("saveCommand" | "deleteCommand" | "duplicateCommand" | "receiveFolder")
            ) || (op["name"] == "setting"
                && matches!(
                    op["id"].as_str(),
                    Some(
                        "receiveFolder"
                            | "method"
                            | "adb"
                            | "shortcuts"
                            | "login"
                            | "awayLock"
                            | "mount"
                            | "notificationsPermission"
                            | "accessibilityPermission"
                            | "finderPermission"
                    )
                ))
            {
                state.lock().unwrap().edit_local(op)?;
            } else {
                return rt.block_on(crate::web::dispatch(app, op.clone()));
            }
        }
        "pair" | "ring" | "clipboard" => state
            .lock()
            .unwrap()
            .action(&json!({"device":id,"name":a["action"],"text":a["text"]}))?,
        _ => return Err("Unsupported local service request".into()),
    }
    Ok(json!({}))
}

#[no_mangle]
unsafe extern "C" fn nearo_share_item(
    device: *const std::ffi::c_char,
    generation: *const std::ffi::c_char,
    kind: *const std::ffi::c_char,
    value: *const std::ffi::c_char,
) -> bool {
    let parse = |p: *const std::ffi::c_char| {
        if p.is_null() {
            None
        } else {
            std::ffi::CStr::from_ptr(p).to_str().ok()
        }
    };
    let (Some(device), Some(generation), Some(kind), Some(value)) =
        (parse(device), parse(generation), parse(kind), parse(value))
    else {
        return false;
    };
    let mut op = json!({"device":device,"generation":generation});
    match kind {
        "file" => {
            op["name"] = json!("sendFiles");
            op["addresses"] = json!([value]);
        }
        "text" | "url" => {
            op["name"] = json!(if kind == "url" {
                "shareURL"
            } else {
                "shareText"
            });
            op["text"] = json!(value);
        }
        _ => return false,
    }
    Endpoint::new("desktop")
        .and_then(|e| e.request(&json!({"action":"command","operation":op})))
        .is_ok()
}
