//! Sample devices for the desktop workspace. Only the workspace assets and this
//! in-memory API are mounted. A demo never starts discovery or opens a phone profile.
use crate::{
    profile::Result,
    web::{workspace_asset, Access},
};
use axum::{
    body::Bytes,
    extract::{DefaultBodyLimit, Query, State},
    http::{header, HeaderMap, Method, StatusCode, Uri},
    response::{IntoResponse, Response},
    routing::get,
    Json, Router,
};
use nearo_core::theme;
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    net::Ipv4Addr,
    sync::{Arc, Mutex},
    time::{SystemTime, UNIX_EPOCH},
};

pub const PAGES: &[&str] = &[
    "Overview",
    "Messages",
    "Calls",
    "Photos",
    "Contacts",
    "Notifications",
    "Files",
    "Commands",
    "Settings",
];
const PHONE: &str = "mock_phone";

macro_rules! photo {
    ($name:literal, $album:literal) => {
        (
            $name,
            $album,
            include_bytes!(concat!(
                "../../../../Nearo/Preview Content/PreviewPhoto-",
                $name,
                ".jpg"
            )),
        )
    };
}
const PHOTOS: &[(&str, &str, &[u8])] = &[
    photo!("Copper arcade", "Arcade Details"),
    photo!("Library steps", "Field Notes"),
    photo!("Glass atrium", "Field Notes"),
    photo!("Courtyard arch", "Courtyard Studies"),
    photo!("North stair", "Courtyard Studies"),
    photo!("Depot clock", "Field Notes"),
    photo!("Tile workshop", "Arcade Details"),
    photo!("River bridge", "Field Notes"),
    photo!("Lantern passage", "Arcade Details"),
];

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}

#[derive(Deserialize)]
struct Samples {
    devices: Vec<Value>,
    contacts: Vec<Value>,
    notices: Vec<Value>,
    calls: Vec<Value>,
    threads: Vec<Value>,
    conversations: HashMap<String, Vec<Value>>,
    sims: Vec<Value>,
    commands: Vec<crate::commands::Entry>,
    transfers: Vec<Value>,
    media: Value,
}

struct Demo {
    data: Samples,
    settings: Value,
    theme: String,
    appearance: String,
    drive: &'static str,
    initial_page: String,
}

impl Demo {
    fn new(page: &str) -> Result<Self> {
        let mut data: Samples = serde_json::from_str(include_str!("workspace.json"))?;
        let start = now();
        for row in data
            .notices
            .iter_mut()
            .chain(&mut data.calls)
            .chain(&mut data.threads)
            .chain(data.conversations.values_mut().flatten())
        {
            row["date"] = json!(start + row["date"].as_i64().unwrap_or(0));
        }
        let paired = data.devices.iter().filter(|d| d["status"] != "Nearby")
            .map(|d| json!({"id":d["id"],"name":d["name"],"clipboard":true,"notifications":true,"method":"sftp","paired":start-5*86400})).collect::<Vec<_>>();
        Ok(Self {
            data,
            theme: "Nearo".into(),
            appearance: "system".into(),
            drive: "Mounted",
            initial_page: page.to_owned(),
            settings: json!({"mac":"Studio Mac","paired":paired,"version":env!("NEARO_DISPLAY_VERSION"),
                "build":env!("NEARO_BUILD_NUMBER"),"login":true,"autoUpdate":true,"accessibility":true,"finderMenu":true,
                "notificationStatus":"allowed","tailscaleStatus":"100.96.0.10 · Pixel 10","tailscale":true,
                "identity":"demo-computer","fingerprint":"91cc4454b6f9afa6be92c8b39e5a2655a70d7ea9e3668d2d4bd98e500def1e01","port":1716,
                "shortcuts":false,"mount":true,"callCard":true,"pauseCalls":true,"unlockKey":"X","unlockModifier":"Alt"}),
        })
    }
    fn snapshot(&self, device: &str, page: &str, thread: &str) -> Value {
        let data = &self.data;
        let id = data
            .devices
            .iter()
            .find(|d| d["id"] == device)
            .and_then(|d| d["id"].as_str())
            .unwrap_or(PHONE);
        let mut devices = data.devices.clone();
        if let Some(phone) = devices.iter_mut().find(|d| d["id"] == PHONE) {
            phone["photos"] = json!(PHOTOS.len());
            phone["notifications"] = json!(data.notices.len());
            phone["commands"] = json!(data.commands.len());
        }
        let detail = if id == PHONE {
            self.phone_detail(page, thread)
        } else {
            json!({})
        };
        let palettes = theme::palettes();
        let mut state = json!({"demo":true,"initialPage":self.initial_page,"platform":std::env::consts::OS,
            "devices":devices,"device":id,"selected":id,"detail":detail,"computerName":self.settings["mac"],
            "theme":self.theme,"themeColors":palettes[&self.theme],"appearance":self.appearance,
            "reduceMotion":self.settings["reduceMotion"],"unlockKey":self.settings["unlockKey"],"unlockModifier":self.settings["unlockModifier"]});
        if page == "Settings" {
            state["settings"] = self.settings.clone();
            for phone in state["settings"]["paired"].as_array_mut().unwrap() {
                phone["mounted"] = json!(phone["id"] == PHONE && self.drive == "Mounted");
            }
            state["themeOptions"] = json!(theme::THEMES.iter().map(|t| t.0).collect::<Vec<_>>());
            state["themePalettes"] = palettes;
        }
        state
    }
    fn phone_detail(&self, page: &str, requested_thread: &str) -> Value {
        let data = &self.data;
        match page {
            "Overview" => {
                json!({"threads":data.threads, "notices":data.notices, "media":data.media, "drive":self.drive})
            }
            "Messages" => {
                let thread = data
                    .threads
                    .iter()
                    .find(|t| t["id"] == requested_thread)
                    .or(data.threads.first())
                    .and_then(|t| t["id"].as_str())
                    .unwrap_or("");
                json!({"threads":data.threads, "thread":thread, "messages":data.conversations.get(thread),
                       "sims":data.sims, "defaultSIM":"1"})
            }
            "Calls" => json!({"calls":data.calls}),
            "Contacts" => json!({"contacts":data.contacts}),
            "Commands" => {
                let commands = data
                    .commands
                    .iter()
                    .map(|c| json!({"id":c.id,"name":c.name,"code":c.command}))
                    .collect::<Vec<_>>();
                json!({"commands":commands,"shortcuts":self.settings["shortcuts"]})
            }
            "Notifications" => json!({"notices":data.notices}),
            "Files" => json!({"transfers":data.transfers,"drive":self.drive}),
            "Photos" => {
                let photos = PHOTOS.iter().map(|(name, album, bytes)| json!({
                    "id":name, "name":format!("{name}.jpg"), "album":album, "size":format!("{} KB", bytes.len()/1000), "revision":"1"
                })).collect::<Vec<_>>();
                json!({"photos":photos})
            }
            _ => json!({}),
        }
    }

    fn action(&mut self, a: &Value) -> Result<()> {
        let field = |k: &str| a[k].as_str().unwrap_or("");
        let id = field("id");
        let value = field("value");
        match field("name") {
            "setting" => match id {
                "theme" if theme::THEMES.iter().any(|t| t.0 == value) => self.theme = value.into(),
                "appearance" if ["system", "light", "dark"].contains(&value) => {
                    self.appearance = value.into()
                }
                "mac" => self.settings["mac"] = a["text"].clone(),
                "method" | "adb" | "deviceClipboard" | "deviceNotifications" => {
                    let device = self.settings["paired"]
                        .as_array_mut()
                        .unwrap()
                        .iter_mut()
                        .find(|p| p["id"] == a["device"])
                        .ok_or("Unknown demo device")?;
                    match id {
                        "deviceClipboard" => device["clipboard"] = json!(value == "true"),
                        "deviceNotifications" => device["notifications"] = json!(value == "true"),
                        _ => device[id] = json!(value),
                    }
                }
                "unlockKey" | "unlockModifier" => self.settings[id] = json!(value),
                "mount" | "shortcuts" | "login" | "awayLock" | "callCard" | "pauseCalls"
                | "reduceMotion" | "copyCodes" | "autoUpdate" | "tailscale" => {
                    self.settings[id] = json!(value.parse::<bool>()?)
                }
                _ => return Err("This setting requires a live workspace.".into()),
            },
            "receiveFolder" => {
                let phone = self.settings["paired"].as_array_mut().unwrap().iter_mut()
                    .find(|p| p["id"] == a["device"]).ok_or("Unknown demo device")?;
                phone["receiveFolder"] = json!(value);
            }
            "remoteInput" if self.data.devices.iter().any(|phone| {
                phone["id"] == a["device"] && phone["online"] == true && phone["canInput"] == true
            }) => {}
            "openThread" | "earlier" | "selectDevice" | "refreshPhotos" | "refreshContacts"
            | "refreshMessages" | "syncCalls" | "discover" => {}
            _ if field("device") != PHONE => {
                return Err("Use the sample Pixel 10 to try this action.".into())
            }
            "saveCommand" | "deleteCommand" | "duplicateCommand" => {
                crate::commands::edit_catalog(&mut self.data.commands, a)?
            }
            "sms" => {
                let addresses = a["addresses"]
                    .as_array()
                    .filter(|ns| !ns.is_empty())
                    .ok_or("Choose a recipient")?;
                let pos = self
                    .data
                    .threads
                    .iter()
                    .position(|t| t["id"] == id || t["addresses"] == a["addresses"]);
                let mut thread=pos.map(|i| self.data.threads.remove(i)).unwrap_or_else(||
                    json!({"id":uuid::Uuid::new_v4().to_string(),"addresses":addresses,"name":addresses[0]}));
                let date = now();
                thread["date"] = json!(date);
                thread["snippet"] = a["text"].clone();
                self.data
                    .conversations
                    .entry(thread["id"].as_str().unwrap().to_owned())
                    .or_default()
                    .push(json!({"date":date,"out":true,"text":a["text"],"attachments":0}));
                self.data.threads.insert(0, thread);
            }
            "clear" => self.data.notices.clear(),
            "dismiss" => self.data.notices.retain(|n| n["id"] != id),
            "playPause" => self.data.media["playing"] = json!(self.data.media["playing"] != true),
            "volume" => {
                self.data.media["volume"] = json!(field("text").parse::<f64>()?.clamp(0., 1.))
            }
            "mount" => self.drive = "Mounted",
            "eject" => self.drive = "Ejected",
            _ => return Err("This action requires a real connected device.".into()),
        }
        Ok(())
    }
}

#[derive(Clone)]
struct Server {
    access: Access,
    demo: Arc<Mutex<Demo>>,
}

pub async fn serve(page: &str) -> Result<String> {
    let listener = tokio::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let access = Access::new(listener.local_addr()?);
    let url = access.url();
    let state = Server {
        access,
        demo: Arc::new(Mutex::new(Demo::new(page)?)),
    };
    let router = Router::new()
        .fallback(get(request).post(request))
        .layer(DefaultBodyLimit::max(131072))
        .with_state(state);
    tokio::spawn(async move {
        let _ = axum::serve(listener, router).await;
    });
    Ok(url)
}

async fn request(
    State(server): State<Server>,
    Query(query): Query<HashMap<String, String>>,
    method: Method,
    uri: Uri,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    if !server.access.allowed(&headers) {
        return StatusCode::FORBIDDEN.into_response();
    }
    let path = uri.path();
    if !path.starts_with("/api/") && method == Method::GET {
        return workspace_asset(path);
    }
    if !server.access.authorized(&headers)
        || (method == Method::POST && !server.access.same_origin(&headers))
    {
        return StatusCode::UNAUTHORIZED.into_response();
    }
    let param = |key: &str| query.get(key).map(String::as_str).unwrap_or("");
    match (method, path) {
        (Method::GET, "/api/state") => Json(server.demo.lock().unwrap().snapshot(
            param("device"),
            param("page"),
            param("thread"),
        ))
        .into_response(),
        (Method::GET, "/api/image")
            if param("device") == PHONE && ["thumb", "preview"].contains(&param("kind")) =>
        {
            PHOTOS
                .iter()
                .find(|p| p.0 == param("id"))
                .map(|p| ([(header::CONTENT_TYPE, "image/jpeg")], p.2).into_response())
                .unwrap_or_else(|| StatusCode::NOT_FOUND.into_response())
        }
        (Method::POST, "/api/action") => {
            let Ok(action) = serde_json::from_slice(&body) else {
                return StatusCode::BAD_REQUEST.into_response();
            };
            match server.demo.lock().unwrap().action(&action) {
                Ok(()) => Json(json!({})).into_response(),
                Err(e) => (
                    StatusCode::BAD_REQUEST,
                    Json(json!({"error":e.to_string()})),
                )
                    .into_response(),
            }
        }
        _ => (
            StatusCode::NOT_FOUND,
            Json(json!({"error":"This action requires a live workspace."})),
        )
            .into_response(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sample_workspace_starts_fresh_and_keeps_device_details_separate() {
        let mut demo = Demo::new("Photos").unwrap();
        let phone = demo.snapshot("", "Photos", "");
        assert_eq!(phone["device"], PHONE);
        assert_eq!(phone["initialPage"], "Photos");
        assert_eq!(
            phone["detail"]["photos"].as_array().unwrap().len(),
            PHOTOS.len()
        );
        assert_eq!(
            demo.snapshot("mock_tablet", "Messages", "")["detail"],
            json!({})
        );
        demo.action(&json!({"name":"sms","device":PHONE,"id":"102","addresses":["+1 202 555 0162"],"text":"See you there."})).unwrap();
        let thread = demo.snapshot(PHONE, "Messages", "102");
        assert_eq!(thread["detail"]["messages"][1]["text"], "See you there.");
        assert_eq!(thread["detail"]["threads"][0]["id"], "102");
        demo.action(&json!({"name":"clear","device":PHONE}))
            .unwrap();
        assert_eq!(
            demo.snapshot(PHONE, "Overview", "")["devices"][0]["notifications"],
            0
        );
        assert_eq!(
            Demo::new("Overview")
                .unwrap()
                .snapshot(PHONE, "Overview", "")["devices"][0]["notifications"],
            3
        );
    }
}
