//! Revalidate a native banner action against the current phone and notification.
use crate::{
    profile::Result,
    workspace::{Shared, Workspace},
};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    ffi::{c_char, CStr, CString},
    sync::{Arc, Mutex, OnceLock, Weak},
};
use uuid::Uuid;

static OWNER: OnceLock<Weak<Mutex<Workspace>>> = OnceLock::new();
pub fn register(state: &Shared) {
    let _ = OWNER.set(Arc::downgrade(state));
}

fn revision(notice: &Value) -> String {
    let content = json!([
        notice["title"],
        notice["body"],
        notice["app"],
        notice["replyId"],
        notice["dismiss"]
    ]);
    format!("{:x}", Sha256::digest(content.to_string().as_bytes()))
}

pub fn show(peer: &str, generation: Uuid, epoch: Uuid, body: &Value) {
    let Some(n) = nearo_core::notifications::notice(body, 0.) else {
        return;
    };
    if n["silent"] == true && n["cancel"] != true {
        return;
    }
    let Some(id) = n["id"].as_str() else { return };
    let key = json!([peer, id]).to_string();
    let context = json!({"device":peer, "generation":generation, "pairing":epoch, "id":id,"revision":revision(&n)});
    let flags = u8::from(n["reply"] == true)
        | (u8::from(n["dismiss"] == true) << 1)
        | (u8::from(n["code"].is_string()) << 2);
    let (Ok(key), Ok(title), Ok(text), Ok(context)) = (
        CString::new(key),
        CString::new(n["title"].as_str().unwrap_or("")),
        CString::new(n["body"].as_str().unwrap_or("")),
        CString::new(context.to_string()),
    ) else {
        return;
    };
    extern "C" {
        fn nearo_show_notice(
            key: *const c_char,
            title: *const c_char,
            text: *const c_char,
            remove: bool,
            context: *const c_char,
            flags: u8,
        );
    }
    unsafe {
        nearo_show_notice(
            key.as_ptr(),
            title.as_ptr(),
            text.as_ptr(),
            n["cancel"] == true,
            context.as_ptr(),
            flags,
        )
    }
}

pub fn received_file(path: &std::path::Path) {
    use std::os::unix::ffi::OsStrExt;
    extern "C" {
        fn nearo_received_file(path: *const c_char);
    }
    if let Ok(path) = CString::new(path.as_os_str().as_bytes()) {
        unsafe { nearo_received_file(path.as_ptr()) };
    }
}

pub fn respond(ws: &mut Workspace, response: &Value) -> Result<()> {
    let ctx = &response["context"];
    let get = |key: &str| ctx[key].as_str().unwrap_or("");
    let (peer, id) = (get("device"), get("id"));
    if !ws.pairing_matches(
        peer,
        Uuid::parse_str(get("generation"))?,
        Uuid::parse_str(get("pairing"))?,
    ) || !ws.profile.prefs.paired[peer].notifications
    {
        return Err("The phone that posted this notification is no longer connected".into());
    }
    let notice = ws.notice(peer, id).ok_or("Notification expired")?;
    if revision(notice) != get("revision") {
        return Err("Notification changed".into());
    }
    match response["name"].as_str() {
        Some("copyCode") => {
            let code = notice["code"]
                .as_str()
                .ok_or("No code in this notification")?;
            arboard::Clipboard::new()?.set_text(code)?;
            Ok(())
        }
        Some("dismiss") if notice["dismiss"] == true => {
            ws.action(&json!({"name":"dismiss","device":peer,"id":id}))
        }
        Some("reply") if notice["reply"] == true => {
            let text = response["text"]
                .as_str()
                .filter(|s| !s.trim().is_empty() && s.len() <= 16384)
                .ok_or("Invalid reply")?;
            ws.action(&json!({"name":"reply","device":peer,"id":id,"text":text}))
        }
        _ => Err("Notification action unavailable".into()),
    }
}

#[no_mangle]
unsafe extern "C" fn nearo_notice_response(raw: *const c_char) {
    if raw.is_null() {
        return;
    }
    let Ok(response) = serde_json::from_slice::<Value>(CStr::from_ptr(raw).to_bytes()) else {
        return;
    };
    if let Some(owner) = OWNER.get().and_then(Weak::upgrade) {
        let _ = respond(&mut owner.lock().unwrap(), &response);
    } else if let Ok(endpoint) = nearo_service::control::Endpoint::new("desktop") {
        let _ = endpoint.request(&json!({"action":"noticeResponse","response":response}));
    }
}
