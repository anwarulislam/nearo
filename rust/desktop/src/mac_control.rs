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
    pub fn run(self, state: Shared, net: Arc<Network>, url: String, rt: Handle) {
        std::thread::spawn(move || {
            let slots = Arc::new(Semaphore::new(12));
            for socket in self.socket.incoming().flatten() {
                let Ok(slot) = slots.clone().try_acquire_owned() else {
                    continue;
                };
                let (ws, net, url, rt) = (state.clone(), net.clone(), url.clone(), rt.clone());
                std::thread::spawn(move || {
                    let _slot = slot;
                    let mut socket = socket;
                    if configure(&socket, 10).is_err() {
                        return;
                    }
                    let result: Result<Value> = (|| {
                        let input = read_frame(&mut BufReader::new(&socket), REQUEST_LIMIT)?;
                        let arg: Value = serde_json::from_slice(&input)?;
                        handle(&ws, &net, &rt, &url, &arg)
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
fn handle(state: &Shared, net: &Arc<Network>, rt: &Handle, url: &str, a: &Value) -> Result<Value> {
    let value = |key: &str| a[key].as_str().unwrap_or("");
    let id = value("device");
    match value("action") {
        "stop" => return Ok(json!({"stopping":true})),
        "web" => return Ok(json!({"webURL":url})),
        "status" | "devices" => {
            let mut ws = state.lock().unwrap();
            let data = ws.snapshot(id, "Overview", "", net.port());
            return Ok(
                json!({"identity":ws.profile.identity.id,"port":net.port(),"devices":data["devices"],"challenges":ws.challenges()}),
            );
        }
        "workspace" => {
            let data =
                state
                    .lock()
                    .unwrap()
                    .snapshot(id, value("section"), value("path"), net.port());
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
            let generation = state
                .lock()
                .unwrap()
                .live
                .get(id)
                .ok_or("Phone disconnected")?
                .generation;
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
                let mut source = fs::File::open(path)?;
                if !source.metadata()?.is_file()
                    || source.metadata()?.len() > crate::transfer::LIMIT
                {
                    return Err("Unsupported file".into());
                }
                let mut copy = tempfile::NamedTempFile::new()?;
                std::io::copy(&mut source, &mut copy)?;
                rt.block_on(net.send_file(id, generation, name, copy))?;
            }
        }
        "command" => {
            let op = &a["operation"];
            let mut ws = state.lock().unwrap();
            if let Some(g) = op["generation"].as_str() {
                if !ws.session_matches(
                    op["device"].as_str().unwrap_or(""),
                    uuid::Uuid::parse_str(g)?,
                ) {
                    return Err("Phone session changed".into());
                }
            }
            let _enter = rt.enter();
            if matches!(
                op["name"].as_str(),
                Some("saveCommand" | "deleteCommand" | "duplicateCommand")
            ) {
                crate::commands::edit(&mut ws, op)?;
            } else {
                ws.action(op)?;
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
