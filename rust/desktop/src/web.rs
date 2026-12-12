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
pub(crate) struct Web {
    shared: Shared,
    network: Arc<Network>,
    access: Access,
    uploads: Arc<tokio::sync::Semaphore>,
    images: Arc<tokio::sync::Semaphore>,
}

pub async fn serve(shared: Shared, network: Arc<Network>) -> Result<(String, Web)> {
    let listener = tokio::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let access = Access::new(listener.local_addr()?);
    let address = access.url();
    let web = Web {
        shared,
        network,
        access,
        uploads: Arc::new(tokio::sync::Semaphore::new(4)),
        images: Arc::new(tokio::sync::Semaphore::new(3)),
    };
    let app = Router::new()
        .route("/api/image", get(image))
        .route("/api/upload", post(upload))
        .route("/api/state", get(api))
        .route("/api/v1/files", get(storage))
        .route("/api/v1/photos/preview", get(storage))
        .route("/api/v1/status", get(service_status))
        .route("/api/v1/devices", get(service_status))
        .route("/api/v1/command", post(service_action))
        .route("/api/action", post(api))
        .fallback(get(asset))
        .layer(DefaultBodyLimit::max(131072))
        .with_state(web.clone());
    tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    Ok((address, web))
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
}

#[derive(Clone)]
pub(crate) struct Access {
    authority: String,
    token: String,
}

impl Access {
    pub(crate) fn new(addr: SocketAddr) -> Self {
        Self {
            authority: addr.to_string(),
            token: Uuid::new_v4().simple().to_string(),
        }
    }
    pub(crate) fn url(&self) -> String {
        format!("http://{}/#{}", self.authority, self.token)
    }
    pub(crate) fn authorized(&self, headers: &HeaderMap) -> bool {
        headers
            .get(header::AUTHORIZATION)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.strip_prefix("Bearer "))
            == Some(self.token.as_str())
    }
    pub(crate) fn same_origin(&self, headers: &HeaderMap) -> bool {
        headers.get(header::ORIGIN).and_then(|v| v.to_str().ok())
            == Some(&format!("http://{}", self.authority))
    }
    pub(crate) fn allowed(&self, h: &HeaderMap) -> bool {
        h.get(header::HOST).and_then(|v| v.to_str().ok()) == Some(self.authority.as_str())
    }
}
async fn asset(State(app): State<Web>, headers: HeaderMap, uri: Uri) -> Response {
    if !app.access.allowed(&headers) {
        return error(StatusCode::FORBIDDEN, "Invalid host");
    }
    workspace_asset(uri.path())
}

pub(crate) fn workspace_asset(path: &str) -> Response {
    let (mime, bytes): (&str, &'static [u8]) = match path {
        "/remote" => (
            "text/html; charset=utf-8",
            include_bytes!("../../../Nearo/Web/Remote.html"),
        ),
        "/remote.js" => (
            "text/javascript; charset=utf-8",
            include_bytes!("../../../Nearo/Web/Remote.js"),
        ),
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
        "/handset.svg" => (
            "image/svg+xml",
            include_bytes!("../../../Nearo/Assets.xcassets/Interface/Handset.imageset/handset.svg"),
        ),
        "/app-icon.png" => (
            "image/png",
            include_bytes!("../../../Nearo/Assets.xcassets/AppIcon.appiconset/icon_128x128.png"),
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
    if !app.access.allowed(&headers) {
        return error(StatusCode::FORBIDDEN, "Invalid host");
    }
    if !app.access.authorized(&headers) {
        return error(StatusCode::UNAUTHORIZED, "Open the private link from Nearo");
    }
    if method == Method::GET {
        let query = |s: &str| q.get(s).map(String::as_str).unwrap_or("");
        let mut state = app.shared.lock().unwrap().snapshot(
            query("device"),
            query("page"),
            query("thread"),
            app.network.port(),
        );
        if query("page") == "Settings" {
            state["settings"]["tailscaleStatus"] = json!(crate::discovery::tailscale().await.status);
        }
        return Json(state).into_response();
    }
    if !app.access.same_origin(&headers)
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
    match dispatch(&app, a).await {
        Ok(v) => Json(v).into_response(),
        Err(e) => error(StatusCode::BAD_REQUEST, &e.to_string()),
    }
}

pub(crate) async fn dispatch(app: &Web, a: Value) -> Result<Value> {
    if let Some(token) = a["pairing"].as_str() {
        let id = a["device"].as_str().ok_or("Choose a phone")?;
        let generation = Uuid::parse_str(a["generation"].as_str().ok_or("Missing session")?)?;
        if !app
            .shared
            .lock()
            .unwrap()
            .pairing_matches(id, generation, Uuid::parse_str(token)?)
        {
            return Err("Phone pairing changed".into());
        }
    }
    #[cfg(target_os = "macos")]
    if matches!(a["name"].as_str(), Some("checkUpdate" | "installUpdate")) {
        let shared = app.shared.clone();
        return tokio::task::spawn_blocking(move || {
            if a["name"] == "checkUpdate" {
                crate::mac_update::check(&shared)
            } else {
                crate::mac_update::install(a["value"].as_str().unwrap_or(""))?;
                Ok(json!({}))
            }
        })
        .await?;
    }
    let result: Result<()> = async {
        match a["name"].as_str() {
            Some("refreshPhotos") => app
                .network
                .refresh_storage(a["device"].as_str().ok_or("Choose a paired phone")?),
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
            Some("downloads") => {
                let device = a["device"].as_str().ok_or("Choose a paired phone")?;
                if !app
                    .shared
                    .lock()
                    .unwrap()
                    .profile
                    .prefs
                    .paired
                    .contains_key(device)
                {
                    return Err("Choose a paired phone".into());
                }
                let folder = app.network.receive_folder(device);
                tokio::fs::create_dir_all(&folder).await?;
                if !tokio::process::Command::new("/usr/bin/open")
                    .arg(folder)
                    .status()
                    .await?
                    .success()
                {
                    return Err("Finder could not open the downloads folder".into());
                }
                Ok(())
            }
            #[cfg(target_os = "macos")]
            Some("mount" | "finder" | "eject") => {
                let id = a["device"].as_str().ok_or("Choose a phone")?.to_owned();
                if a["name"] == "mount" {
                    let generation = {
                        let mut ws = app.shared.lock().unwrap();
                        let s = ws.live.get(&id).ok_or("Phone offline")?;
                        if ws.stopping
                            || !ws.session_matches(&id, s.generation)
                            || s.mounting
                            || s.mount.is_some()
                        {
                            return Err("Phone drive unavailable".into());
                        }
                        let generation = s.generation;

                        ws.live.get_mut(&id).unwrap().mounting = true;
                        generation
                    };
                    let result = async {
                        let library = app.network.storage(&id, false).await?;
                        crate::mac_drive::mount(
                            app.shared.clone(),
                            id.clone(),
                            library,
                            generation,
                            a["automatic"] != true,
                        )
                        .await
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
                        s.mount_error = result.as_ref().err().map(ToString::to_string);
                    }
                    result
                } else {
                    let path = {
                        let ws = app.shared.lock().unwrap();
                        ws.live
                            .get(&id)
                            .and_then(|s| s.mount.clone())
                            .ok_or("Drive is not mounted")?
                    };
                    if a["name"] == "eject" {
                        crate::mac_drive::unmount(&path, false).await?;
                        if let Some(s) = app.shared.lock().unwrap().live.get_mut(&id) {
                            if s.mount.as_ref() == Some(&path) {
                                s.mount = None;
                            }
                        }
                    } else if !tokio::process::Command::new("/usr/bin/open")
                        .arg(&path)
                        .status()
                        .await?
                        .success()
                    {
                        return Err("Finder could not open the drive".into());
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
                let (_, library) = app.photo_library(&device)?;
                let id = a["id"].as_str().ok_or("Choose a photo")?.to_owned();
                let revision = a["value"]
                    .as_str()
                    .ok_or("Missing photo revision")?
                    .to_owned();
                let folder = app.network.receive_folder(&device);
                let shared = app.shared.clone();
                let permit = app.images.clone().acquire_owned().await?;
                tokio::task::spawn_blocking(move || {
                    let _permit = permit;
                    library.save(&shared, &device, &id, &revision, &folder)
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
    result?;
    Ok(json!({}))
}

async fn image(
    State(app): State<Web>,
    Query(q): Query<HashMap<String, String>>,
    headers: HeaderMap,
) -> Response {
    if !app.access.allowed(&headers) || !app.access.authorized(&headers) {
        return error(StatusCode::UNAUTHORIZED, "Open the private Nearo workspace");
    }
    let result: Result<Vec<u8>> = async {
        let d = q.get("device").ok_or("Missing device")?.to_owned();
        let kind = q.get("kind").map(String::as_str);
        if kind == Some("artwork") {
            let version = Uuid::parse_str(q.get("id").ok_or("Missing artwork")?)?;
            return app
                .shared
                .lock()
                .unwrap()
                .artwork(&d, version)
                .map(<[u8]>::to_vec)
                .ok_or_else(|| "Artwork changed".into());
        }
        if !matches!(kind, Some("preview" | "thumb")) {
            return Err("Missing image".into());
        }
        let id = q.get("id").ok_or("Missing photo")?.to_owned();
        let revision = q.get("v").ok_or("Missing revision")?.to_owned();
        let preview = kind == Some("preview");
        let permit = app.images.clone().acquire_owned().await?;
        tokio::task::spawn_blocking(move || {
            let _permit = permit;
            let cache = || {
                app.shared
                    .lock()
                    .unwrap()
                    .cached_photo(&d, &id, &revision, preview)
            };
            let path = cache().ok_or("Photo changed or phone was forgotten")?;
            if let Some(bytes) = crate::photo_cache::read(&path) {
                if cache().as_ref() == Some(&path) {
                    return Ok(bytes);
                }
                return Err("Phone pairing changed".into());
            }
            let (_, library) = app.photo_library(&d)?;
            let bytes = library.thumbnail(&id, &revision, preview)?;
            let ws = app.shared.lock().unwrap();
            if !library.belongs_to(&ws, &d)
                || ws.cached_photo(&d, &id, &revision, preview).as_ref() != Some(&path)
            {
                return Err("Phone disconnected".into());
            }
            let _ = crate::photo_cache::write(&path, &bytes);
            Ok(bytes)
        })
        .await?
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
    if !app.access.allowed(&headers)
        || !app.access.same_origin(&headers)
        || !app.access.authorized(&headers)
    {
        return error(StatusCode::FORBIDDEN, "Use the private Nearo workspace");
    }
    let Ok(_permit) = app.uploads.try_acquire() else {
        return error(StatusCode::TOO_MANY_REQUESTS, "Transfers are busy");
    };
    let result: Result<()> = async {
        let device = q.get("device").ok_or("Missing phone")?;
        let name = q.get("name").ok_or("Missing filename")?;
        let (generation, epoch) = {
            let ws = app.shared.lock().unwrap();
            let id = ws.live.get(device).ok_or("Phone disconnected")?.generation;
            if !ws.session_matches(device, id) {
                return Err("Pair the phone first".into());
            }
            let epoch = ws.live[device].tx.epoch;
            if let Some(expected) = q.get("generation") {
                if Uuid::parse_str(expected)? != id
                    || q.get("pairing").and_then(|v| Uuid::parse_str(v).ok()) != Some(epoch)
                {
                    return Err("Phone pairing changed while choosing files".into());
                }
            }
            (id, epoch)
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
        app.network
            .send_file(device, generation, epoch, name, file.into_file())
            .await
    }
    .await;
    match result {
        Ok(()) => Json(json!({})).into_response(),
        Err(e) => error(StatusCode::BAD_REQUEST, &e.to_string()),
    }
}

pub(crate) enum StorageItem {
    Files(Vec<Value>),
    Photo(Vec<u8>),
}

impl Web {
    pub(crate) async fn read_storage(
        &self,
        id: &str,
        path: &str,
        preview: Option<bool>,
    ) -> Result<StorageItem> {
        let _permit = self.images.clone().acquire_owned().await?;
        let library = self.network.storage(id, preview.is_some()).await?;
        let source = library.clone();
        let path = path.to_owned();
        let result = tokio::task::spawn_blocking(move || match preview {
            Some(full_size) => source
                .preview_path(&path, full_size)
                .map(StorageItem::Photo),
            None => source.list(&path).map(StorageItem::Files),
        })
        .await??;
        if !library.active(&self.shared, id) {
            return Err("Phone pairing changed".into());
        }
        Ok(result)
    }
}
async fn storage(
    State(app): State<Web>,
    uri: Uri,
    Query(q): Query<HashMap<String, String>>,
    headers: HeaderMap,
) -> Response {
    if !app.access.allowed(&headers) || !app.access.authorized(&headers) {
        return error(StatusCode::UNAUTHORIZED, "Open the private Nearo workspace");
    }
    let id = q.get("device").map(String::as_str).unwrap_or("");
    let path = q.get("path").map(String::as_str).unwrap_or("");
    let preview = uri
        .path()
        .ends_with("/preview")
        .then(|| q.get("size").is_none_or(|s| s != "thumbnail"));
    match app.read_storage(id, path, preview).await {
        Ok(StorageItem::Files(entries)) => Json(entries).into_response(),
        Ok(StorageItem::Photo(jpeg)) => (
            [
                (header::CONTENT_TYPE, "image/jpeg"),
                (header::CACHE_CONTROL, "no-store"),
            ],
            jpeg,
        )
            .into_response(),
        Err(e) => error(StatusCode::CONFLICT, &e.to_string()),
    }
}
async fn service_status(State(app): State<Web>, uri: Uri, headers: HeaderMap) -> Response {
    if !app.access.allowed(&headers) {
        return error(StatusCode::FORBIDDEN, "Invalid host");
    }
    if !app.access.authorized(&headers) {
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
    if !app.access.allowed(&headers) || !app.access.same_origin(&headers) {
        return error(StatusCode::FORBIDDEN, "Invalid origin");
    }
    if !app.access.authorized(&headers) {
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

#[cfg(target_os = "macos")]
pub(crate) async fn auto_mount(app: Web) {
    let mut attempted = std::collections::BTreeSet::new();
    let mut enabled = false;
    loop {
        tokio::time::sleep(std::time::Duration::from_secs(2)).await;
        let (on, ready) = {
            let ws = app.shared.lock().unwrap();
            let on = ws.profile.prefs.auto_mount.unwrap_or(true);
            let keys = ws
                .live
                .iter()
                .filter(|(id, s)| ws.session_matches(id, s.generation))
                .map(|(id, s)| (id.clone(), s.generation, s.tx.epoch))
                .collect::<std::collections::BTreeSet<_>>();
            (on, keys)
        };
        attempted.retain(|key| on && ready.contains(key));
        if enabled && !on {
            let _ = crate::mac_drive::drain(&app.shared).await;
        }
        enabled = on;
        if !on {
            continue;
        }
        for (id, g, e) in ready {
            if attempted.insert((id.clone(), g, e)) {
                let app = app.clone();
                tokio::spawn(async move {
                    let result=dispatch(&app,json!({"name":"mount","automatic":true,"device":id,"generation":g,"pairing":e})).await;
                    if let Err(err) = result {
                        eprintln!("Cannot automatically mount phone: {err}");
                    }
                });
            }
        }
    }
}
