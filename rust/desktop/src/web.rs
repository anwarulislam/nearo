use crate::{
    network::{Network, PORT},
    profile::Result,
    workspace::Shared,
};
use axum::{
    body::{Body, Bytes},
    extract::{DefaultBodyLimit, Query, State},
    http::{header, HeaderMap, Method, StatusCode, Uri},
    response::{IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    net::{Ipv4Addr, SocketAddr},
    sync::Arc,
};
use uuid::Uuid;

#[derive(Clone)]
struct Web {
    shared: Shared,
    network: Arc<Network>,
    authority: String,
    token: String,
    uploads: Arc<tokio::sync::Semaphore>,
    images: Arc<tokio::sync::Semaphore>,
}

pub async fn serve(shared: Shared, network: Arc<Network>) -> Result<String> {
    let listener = tokio::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let authority = listener.local_addr()?.to_string();
    let token = Uuid::new_v4().simple().to_string();
    let address = format!("http://{authority}/#{token}");
    let web = Web {
        shared,
        network,
        authority,
        token,
        uploads: Arc::new(tokio::sync::Semaphore::new(4)),
        images: Arc::new(tokio::sync::Semaphore::new(3)),
    };
    let app = Router::new()
        .route("/api/image", get(image))
        .route("/api/upload", post(upload))
        .route("/api/state", get(api))
        .route("/api/v1/status", get(service_status))
        .route("/api/v1/devices", get(service_status))
        .route("/api/v1/command", post(service_action))
        .route("/api/action", post(api))
        .fallback(get(asset))
        .layer(DefaultBodyLimit::max(131072))
        .with_state(web);
    tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    Ok(address)
}
fn error(status: StatusCode, message: &str) -> Response {
    (status, Json(json!({"error":message}))).into_response()
}
impl Web {
    fn photo_library(&self, device: &str) -> Result<(Uuid, Arc<crate::photos::Library>)> {
        let state = self.shared.lock().unwrap();
        let session = state.live.get(device).ok_or("Phone unavailable")?;
        if !state.session_matches(device, session.generation) {
            return Err("Pair the phone first".into());
        }
        Ok((
            session.generation,
            session.photos.clone().ok_or("Refresh the photo library")?,
        ))
    }
    fn authorized(&self, headers: &HeaderMap) -> bool {
        headers
            .get(header::AUTHORIZATION)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.strip_prefix("Bearer "))
            == Some(self.token.as_str())
    }
    fn same_origin(&self, headers: &HeaderMap) -> bool {
        headers.get(header::ORIGIN).and_then(|v| v.to_str().ok())
            == Some(&format!("http://{}", self.authority))
    }
    fn allowed(&self, h: &HeaderMap) -> bool {
        h.get(header::HOST).and_then(|v| v.to_str().ok()) == Some(self.authority.as_str())
    }
}
async fn asset(State(app): State<Web>, headers: HeaderMap, uri: Uri) -> Response {
    if !app.allowed(&headers) {
        return error(StatusCode::FORBIDDEN, "Invalid host");
    }
    let (mime, bytes): (&str, &'static [u8]) = match uri.path() {
        "/" | "/menu" => (
            "text/html; charset=utf-8",
            include_bytes!("../../../Nearo/Web/NearoWeb.html"),
        ),
        "/workspace.js" => (
            "text/javascript; charset=utf-8",
            include_bytes!("../../../Nearo/Web/NearoWeb.js"),
        ),
        "/workspace.css" => (
            "text/css; charset=utf-8",
            include_bytes!("../../../Nearo/Web/NearoWeb.css"),
        ),
        "/nearo-logo.png" => (
            "image/png",
            include_bytes!("../../../Nearo/Assets.xcassets/NearoLogo.imageset/NearoLogo.png"),
        ),
        _ => return error(StatusCode::NOT_FOUND, "Not found"),
    };
    Response::builder()
        .header(header::CONTENT_TYPE, mime)
        .header(header::CACHE_CONTROL, "no-store")
        .header("X-Frame-Options", "DENY")
        .header("Referrer-Policy", "no-referrer")
        .header("X-Content-Type-Options", "nosniff")
        .body(Body::from(bytes))
        .unwrap()
}
async fn api(
    State(app): State<Web>,
    Query(q): Query<HashMap<String, String>>,
    method: Method,
    headers: HeaderMap,
    bytes: Bytes,
) -> Response {
    if !app.allowed(&headers) {
        return error(StatusCode::FORBIDDEN, "Invalid host");
    }
    if !app.authorized(&headers) {
        return error(StatusCode::UNAUTHORIZED, "Open the private link from Nearo");
    }
    if method == Method::GET {
        let query = |s: &str| q.get(s).map(String::as_str).unwrap_or("");
        return Json(app.shared.lock().unwrap().snapshot(
            query("device"),
            query("page"),
            query("thread"),
            app.network.port(),
        ))
        .into_response();
    }
    if !app.same_origin(&headers)
        || headers
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.split(';').next())
            != Some("application/json")
    {
        return error(StatusCode::FORBIDDEN, "Use the Nearo workspace");
    }
    let Ok(a) = serde_json::from_slice::<Value>(&bytes) else {
        return error(StatusCode::BAD_REQUEST, "Invalid action");
    };
    #[cfg(target_os = "macos")]
    if matches!(a["name"].as_str(), Some("checkUpdate" | "installUpdate")) {
        let result = tokio::task::spawn_blocking(move || {
            if a["name"] == "checkUpdate" {
                crate::mac_update::check()
            } else {
                crate::mac_update::install(a["value"].as_str().unwrap_or(""))?;
                Ok(json!({}))
            }
        })
        .await;
        return match result {
            Ok(Ok(v)) => Json(v).into_response(),
            Ok(Err(e)) => error(StatusCode::BAD_REQUEST, &e.to_string()),
            Err(_) => error(StatusCode::INTERNAL_SERVER_ERROR, "Update worker stopped"),
        };
    }
    let result: Result<()> = async {
        match a["name"].as_str() {
            #[cfg(target_os = "macos")]
            Some("syncCalls") => {
                let id = a["device"].as_str().ok_or("Choose a phone")?.to_owned();
                let (generation, epoch, name) = {
                    let ws = app.shared.lock().unwrap();
                    let s = ws.live.get(&id).ok_or("Phone disconnected")?;
                    if !ws.session_matches(&id, s.generation) {
                        return Err("Pair the phone first".into());
                    }
                    (
                        s.generation,
                        s.tx.epoch,
                        ws.profile.prefs.paired[&id].name.clone(),
                    )
                };
                let entries =
                    tokio::task::spawn_blocking(move || crate::mac_calls::fetch(&name)).await??;
                app.shared
                    .lock()
                    .unwrap()
                    .import_calls(&id, generation, epoch, entries)
            }
            #[cfg(target_os = "macos")]
            Some("mount" | "finder" | "eject") => {
                let id = a["device"].as_str().ok_or("Choose a phone")?.to_owned();
                if a["name"] == "mount" {
                    let generation = {
                        let mut ws = app.shared.lock().unwrap();
                        let s = ws.live.get(&id).ok_or("Phone offline")?;
                        if !ws.session_matches(&id, s.generation) || s.mounting || s.mount.is_some()
                        {
                            return Err("Phone drive unavailable".into());
                        }
                        let generation = s.generation;
                        ws.action(&json!({"name":"refreshPhotos","device":id}))?;
                        ws.live.get_mut(&id).unwrap().mounting = true;
                        generation
                    };
                    let result = async {
                        let deadline =
                            tokio::time::Instant::now() + std::time::Duration::from_secs(30);
                        loop {
                            let lib = {
                                let ws = app.shared.lock().unwrap();
                                if !ws.session_matches(&id, generation) {
                                    return Err("Phone disconnected".into());
                                }
                                let s = &ws.live[&id];
                                if let Some(err) = &s.photo_error {
                                    return Err(err.clone().into());
                                }
                                s.photos.clone()
                            };
                            if let Some(lib) = lib {
                                break crate::mac_drive::mount(
                                    app.shared.clone(),
                                    id.clone(),
                                    lib,
                                    generation,
                                )
                                .await;
                            }
                            if tokio::time::Instant::now() >= deadline {
                                return Err("The phone did not grant storage access".into());
                            }
                            tokio::time::sleep(std::time::Duration::from_millis(200)).await;
                        }
                    }
                    .await;
                    if let Some(s) = app
                        .shared
                        .lock()
                        .unwrap()
                        .live
                        .get_mut(&id)
                        .filter(|s| s.generation == generation)
                    {
                        s.mounting = false;
                    }
                    result
                } else {
                    let path = {
                        let mut ws = app.shared.lock().unwrap();
                        let s = ws.live.get_mut(&id).ok_or("Phone offline")?;
                        if a["name"] == "eject" {
                            s.mount.take()
                        } else {
                            s.mount.clone()
                        }
                        .ok_or("Drive is not mounted")?
                    };
                    if a["name"] == "finder" {
                        tokio::process::Command::new("/usr/bin/open")
                            .arg(path)
                            .status()
                            .await?;
                    }
                    Ok(())
                }
            }
            Some("sendClipboard") => {
                let text = arboard::Clipboard::new()?.get_text()?;
                app.shared
                    .lock()
                    .unwrap()
                    .action(&json!({"name":"clipboard","device":a["device"],"text":text}))
            }
            Some("savePhoto") => {
                let device = a["device"].as_str().ok_or("Choose a phone")?.to_owned();
                let (generation, library) = app.photo_library(&device)?;
                let id = a["id"].as_str().ok_or("Choose a photo")?.to_owned();
                let revision = a["value"]
                    .as_str()
                    .ok_or("Missing photo revision")?
                    .to_owned();
                let folder = app.network.downloads.clone();
                let shared = app.shared.clone();
                let permit = app.images.clone().acquire_owned().await?;
                tokio::task::spawn_blocking(move || {
                    let _permit = permit;
                    library.save(&shared, &device, generation, &id, &revision, &folder)
                })
                .await?
            }
            Some("discover") => {
                app.network
                    .announce(SocketAddr::from((Ipv4Addr::BROADCAST, PORT)))
                    .await
            }
            Some("connect") => {
                let host = a["text"]
                    .as_str()
                    .filter(|s| !s.is_empty() && s.len() <= 253)
                    .ok_or("Enter a phone address")?;
                let dest = tokio::net::lookup_host((host, PORT))
                    .await?
                    .find(|a| a.is_ipv4())
                    .ok_or("No IPv4 address for this host")?;
                app.network.announce(dest).await?;
                if let std::net::IpAddr::V4(ip) = dest.ip() {
                    let mut ws = app.shared.lock().unwrap();
                    if !ws.profile.prefs.known_hosts.contains(&ip) {
                        ws.profile.update(|p| {
                            p.known_hosts.insert(0, ip);
                            p.known_hosts.truncate(128)
                        })?;
                    }
                }
                Ok(())
            }
            _ => app.shared.lock().unwrap().action(&a),
        }
    }
    .await;
    match result {
        Ok(()) => Json(json!({})).into_response(),
        Err(e) => error(StatusCode::BAD_REQUEST, &e.to_string()),
    }
}

async fn image(
    State(app): State<Web>,
    Query(q): Query<HashMap<String, String>>,
    headers: HeaderMap,
) -> Response {
    if !app.allowed(&headers) || !app.authorized(&headers) {
        return error(StatusCode::UNAUTHORIZED, "Open the private Nearo workspace");
    }
    let result: Result<Vec<u8>> = async {
        let d = q.get("device").ok_or("Missing device")?.to_owned();
        let kind = q.get("kind").map(String::as_str);
        if !matches!(kind, Some("preview" | "thumb")) {
            return Err("Missing image".into());
        }
        let (generation, library) = app.photo_library(&d)?;
        let id = q.get("id").ok_or("Missing photo")?.to_owned();
        let revision = q.get("v").ok_or("Missing revision")?.to_owned();
        let preview = kind == Some("preview");
        let permit = app.images.clone().acquire_owned().await?;
        let bytes = tokio::task::spawn_blocking(move || {
            let _permit = permit;
            library.thumbnail(&id, &revision, preview)
        })
        .await??;
        if !app.shared.lock().unwrap().session_matches(&d, generation) {
            return Err("Phone disconnected".into());
        }
        Ok(bytes)
    }
    .await;
    match result {
        Ok(bytes) => (
            [
                (header::CONTENT_TYPE, "image/jpeg"),
                (header::CACHE_CONTROL, "no-store"),
            ],
            bytes,
        )
            .into_response(),
        Err(e) => error(StatusCode::BAD_REQUEST, &e.to_string()),
    }
}

async fn upload(
    State(app): State<Web>,
    Query(q): Query<HashMap<String, String>>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    use futures_util::StreamExt;
    use tokio::io::AsyncWriteExt;
    if !app.allowed(&headers) || !app.same_origin(&headers) || !app.authorized(&headers) {
        return error(StatusCode::FORBIDDEN, "Use the private Nearo workspace");
    }
    let Ok(_permit) = app.uploads.try_acquire() else {
        return error(StatusCode::TOO_MANY_REQUESTS, "Transfers are busy");
    };
    let result: Result<()> = async {
        let device = q.get("device").ok_or("Missing phone")?;
        let name = q.get("name").ok_or("Missing filename")?;
        let generation = {
            let ws = app.shared.lock().unwrap();
            let id = ws.live.get(device).ok_or("Phone disconnected")?.generation;
            if !ws.session_matches(device, id) {
                return Err("Pair the phone first".into());
            }
            id
        };
        let file = tempfile::NamedTempFile::new()?;
        let mut out = tokio::fs::File::from_std(file.reopen()?);
        let mut count = 0u64;
        let mut stream = body.into_data_stream();
        while let Some(chunk) =
            tokio::time::timeout(std::time::Duration::from_secs(30), stream.next()).await?
        {
            let bytes = chunk?;
            count += bytes.len() as u64;
            if count > crate::transfer::LIMIT {
                return Err("File exceeds transfer limit".into());
            }
            out.write_all(&bytes).await?;
        }
        out.flush().await?;
        drop(out);
        app.network.send_file(device, generation, name, file).await
    }
    .await;
    match result {
        Ok(()) => Json(json!({})).into_response(),
        Err(e) => error(StatusCode::BAD_REQUEST, &e.to_string()),
    }
}

async fn service_status(State(app): State<Web>, uri: Uri, headers: HeaderMap) -> Response {
    if !app.allowed(&headers) {
        return error(StatusCode::FORBIDDEN, "Invalid host");
    }
    if !app.authorized(&headers) {
        return error(StatusCode::UNAUTHORIZED, "Open the private Nearo workspace");
    }
    let mut ws = app.shared.lock().unwrap();
    let mut snapshot = ws.snapshot("", "Overview", "", app.network.port());
    if uri.path().ends_with("/devices") {
        return Json(snapshot["devices"].take()).into_response();
    }
    Json(json!({"identity":ws.profile.identity.id,"port":app.network.port(),"challenges":ws.challenges(),"devices":snapshot["devices"]})).into_response()
}
async fn service_action(
    State(app): State<Web>,
    headers: HeaderMap,
    Json(arg): Json<Value>,
) -> Response {
    if !app.allowed(&headers) || !app.same_origin(&headers) {
        return error(StatusCode::FORBIDDEN, "Invalid origin");
    }
    if !app.authorized(&headers) {
        return error(StatusCode::UNAUTHORIZED, "Open the private Nearo workspace");
    }
    let mut ws = app.shared.lock().unwrap();
    let id = arg["device"].as_str().unwrap_or("");
    let result = match arg["action"].as_str() {
        Some("accept" | "decline") => ws.answer_challenge(
            id,
            arg["challenge"].as_str().unwrap_or(""),
            arg["action"] == "accept",
        ),
        Some("ring" | "pair" | "clipboard") => {
            ws.action(&json!({"name":arg["action"],"device":id,"text":arg["text"]}))
        }
        _ => Err("Unsupported browser action".into()),
    };
    match result {
        Ok(()) => Json(json!({})).into_response(),
        Err(e) => error(StatusCode::CONFLICT, &e.to_string()),
    }
}
