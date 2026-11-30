//! Serialize incoming call transitions and resume only playback Nearo paused.
use crate::workspace::Shared;
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    ffi::{CStr, CString},
    sync::{mpsc, Mutex, OnceLock, Weak},
    time::{Duration, Instant},
};
use uuid::Uuid;

struct Event {
    peer: String,
    generation: Uuid,
    epoch: Uuid,
    body: Value,
}
static EVENTS: OnceLock<mpsc::SyncSender<Event>> = OnceLock::new();
static OWNER: OnceLock<Weak<Mutex<crate::workspace::Workspace>>> = OnceLock::new();
extern "C" {
    fn nearo_call_panel(
        id: *const std::ffi::c_char,
        caller: *const std::ffi::c_char,
        phase: i32,
        generation: *const std::ffi::c_char,
        epoch: *const std::ffi::c_char,
    );
}

pub fn event(id: &str, generation: Uuid, epoch: Uuid, body: &Value) {
    if let Some(events) = EVENTS.get() {
        let _ = events.try_send(Event {
            peer: id.into(),
            generation,
            epoch,
            body: body.clone(),
        });
    }
}
fn panel(id: &str, caller: &str, phase: i32, generation: Uuid, epoch: Uuid) {
    if let (Ok(id), Ok(caller)) = (CString::new(id), CString::new(caller)) {
        let generation = CString::new(generation.to_string()).unwrap();
        let pairing = CString::new(epoch.to_string()).unwrap();
        unsafe {
            nearo_call_panel(
                id.as_ptr(),
                caller.as_ptr(),
                phase,
                generation.as_ptr(),
                pairing.as_ptr(),
            );
        }
    }
}

pub fn start(state: &Shared) {
    let (tx, rx) = mpsc::sync_channel::<Event>(128);
    if EVENTS.set(tx).is_err() {
        return;
    }
    let weak = std::sync::Arc::downgrade(state);
    let _ = OWNER.set(weak.clone());
    std::thread::spawn(move || {
        let mut active = BTreeMap::new();
        let mut paused = false;
        let mut resume_at = None;
        loop {
            let item = rx.recv_timeout(Duration::from_millis(500));
            let Some(state) = weak.upgrade() else {
                break;
            };
            // Disconnect, unpair and replacement all release a call's claim on playback.
            active.retain(|id: &String, (g, e): &mut (Uuid, Uuid)| {
                let live = state.lock().unwrap().pairing_matches(id, *g, *e);
                if !live {
                    panel(id, "", 0, *g, *e);
                }
                live
            });
            if let Ok(ev) = item {
                let prefs = {
                    let ws = state.lock().unwrap();
                    ws.pairing_matches(&ev.peer, ev.generation, ev.epoch)
                        .then(|| {
                            (
                                ws.profile.prefs.call_card.unwrap_or(true),
                                ws.profile.prefs.pause_calls.unwrap_or(true),
                            )
                        })
                };
                if let Some((card, pause)) = prefs {
                    let event = ev.body["event"].as_str().unwrap_or("");
                    let cancel = nearo_core::protocol::flag(&ev.body["isCancel"]);
                    if !cancel && matches!(event, "ringing" | "talking") {
                        let caller = ev.body["contactName"]
                            .as_str()
                            .or(ev.body["phoneNumber"].as_str())
                            .unwrap_or("Phone");
                        active.insert(ev.peer.clone(), (ev.generation, ev.epoch));
                        if card {
                            panel(
                                &ev.peer,
                                caller,
                                if event == "ringing" { 1 } else { 2 },
                                ev.generation,
                                ev.epoch,
                            );
                        }
                        resume_at = None;
                        if pause && !paused {
                            let playing = crate::platform_plugins::media(&["get", "--no-artwork"])
                                .ok()
                                .and_then(|data| serde_json::from_slice::<Value>(&data).ok())
                                .is_some_and(|now| now["playing"] == true);
                            paused =
                                playing && crate::platform_plugins::media(&["send", "1"]).is_ok();
                        }
                    } else if cancel || event == "missedCall" {
                        active.remove(&ev.peer);
                        panel(&ev.peer, "", 0, ev.generation, ev.epoch);
                    }
                }
            }
            if active.is_empty() && paused {
                let deadline =
                    resume_at.get_or_insert_with(|| Instant::now() + Duration::from_secs(2));
                if Instant::now() >= *deadline {
                    let _ = crate::platform_plugins::media(&["send", "0"]);
                    paused = false;
                    resume_at = None;
                }
            }
        }
    });
}

#[no_mangle]
unsafe extern "C" fn nearo_mute_call(
    id: *const std::ffi::c_char,
    generation: *const std::ffi::c_char,
    epoch: *const std::ffi::c_char,
) {
    if id.is_null() || generation.is_null() || epoch.is_null() {
        return;
    }
    let (Ok(id), Some(g), Some(e)) = (
        CStr::from_ptr(id).to_str(),
        CStr::from_ptr(generation)
            .to_str()
            .ok()
            .and_then(|s| Uuid::parse_str(s).ok()),
        CStr::from_ptr(epoch)
            .to_str()
            .ok()
            .and_then(|s| Uuid::parse_str(s).ok()),
    ) else {
        return;
    };
    if let Some(state) = OWNER.get().and_then(Weak::upgrade) {
        let mut ws = state.lock().unwrap();
        if ws.pairing_matches(id, g, e) {
            let _ = ws.action(&json!({"name":"muteCall","device":id}));
        }
    }
}
