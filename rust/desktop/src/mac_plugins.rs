//! Native effects for authenticated phone packets. Protocol state stays in Workspace.
use crate::profile::Result;
use nearo_core::protocol::packet;
use serde_json::{json, Value};
use std::{ffi::CString, process::Command};

extern "C" {
    fn nearo_notice(
        id: *const std::ffi::c_char,
        title: *const std::ffi::c_char,
        body: *const std::ffi::c_char,
        remove: bool,
    );
    fn nearo_ring();
    fn nearo_pointer(
        dx: f64,
        dy: f64,
        scroll: bool,
        button: u8,
        clicks: u8,
        hold: bool,
        release: bool,
    );
    fn nearo_key(code: i32, text: *const std::ffi::c_char, modifiers: u8);
}
pub const INCOMING: &[&str] = &[
    "kdeconnect.findmyphone.request",
    "kdeconnect.battery.request",
    "kdeconnect.systemvolume.request",
    "kdeconnect.mpris.request",
    "kdeconnect.mousepad.request",
    "kdeconnect.presenter",
];
pub const OUTGOING: &[&str] = &[
    "kdeconnect.battery",
    "kdeconnect.systemvolume",
    "kdeconnect.mpris",
    "kdeconnect.mousepad.keyboardstate",
    "kdeconnect.mousepad.echo",
];

fn notify(id: &str, title: &str, text: &str, remove: bool) {
    if let (Ok(id), Ok(title), Ok(text)) =
        (CString::new(id), CString::new(title), CString::new(text))
    {
        unsafe {
            nearo_notice(id.as_ptr(), title.as_ptr(), text.as_ptr(), remove);
        }
    }
}
fn script(code: &str) -> Result<String> {
    let result = Command::new("/usr/bin/osascript")
        .args(["-e", code])
        .output()?;
    if !result.status.success() {
        return Err("macOS rejected the audio operation".into());
    }
    Ok(String::from_utf8(result.stdout)?.trim().to_owned())
}
fn volume(body: &Value) -> Result<Value> {
    if body["name"] == "default" || body["name"] == "Mac" {
        if let Some(level) = body["volume"].as_i64() {
            script(&format!("set volume output volume {}", level.clamp(0, 100)))?;
        }
        if let Some(mute) = body["muted"].as_bool() {
            script(if mute {
                "set volume with output muted"
            } else {
                "set volume without output muted"
            })?;
        }
    }
    let level = script("output volume of (get volume settings)")?.parse::<u8>()?;
    let muted = script("output muted of (get volume settings)")? == "true";
    Ok(
        json!({"sinkList":[{"name":"default","description":"Mac audio","volume":level,"muted":muted,"maxVolume":100,"enabled":true}]}),
    )
}
pub(crate) fn media(args: &[&str]) -> Result<Vec<u8>> {
    let exe = std::env::current_exe()?;
    let contents = exe
        .parent()
        .and_then(|p| p.parent())
        .ok_or("Run the Mac app to access Now Playing")?;
    let proc = Command::new("/usr/bin/perl")
        .arg(contents.join("Resources/mediaremote-adapter.pl"))
        .arg(contents.join("Frameworks/MediaRemoteAdapter.framework"))
        .args(args)
        .output()?;
    if !proc.status.success() {
        return Err("Now Playing is unavailable".into());
    }
    Ok(proc.stdout)
}
fn playback(body: &Value) -> Result<Value> {
    if body["requestPlayerList"] == true || body["player"] != "This Mac" {
        return Ok(json!({"playerList":["This Mac"],"supportAlbumArtPayload":false}));
    }
    if let Some(command) = body["action"].as_str().and_then(|v| match v {
        "Play" => Some("0"),
        "Pause" => Some("1"),
        "PlayPause" => Some("2"),
        "Next" => Some("4"),
        "Previous" => Some("5"),
        _ => None,
    }) {
        media(&["send", command])?;
    }
    if let Some(position) = body["SetPosition"].as_i64() {
        media(&["seek", &position.max(0).saturating_mul(1000).to_string()])?;
    }
    if let Some(level) = body["setVolume"].as_i64() {
        script(&format!("set volume output volume {}", level.clamp(0, 100)))?;
    }
    let data: Value =
        serde_json::from_slice(&media(&["get", "--no-artwork"])?).unwrap_or(Value::Null);
    let ms = |key: &str| (data[key].as_f64().unwrap_or_default() * 1000.) as i64;
    let volume = script("output volume of (get volume settings)")?.parse::<u8>()?;
    Ok(
        json!({"player":"This Mac","title":data["title"],"artist":data["artist"],"album":data["album"],"length":ms("duration"),"pos":ms("elapsedTime"),"isPlaying":data["playing"]==true,"canPlay":true,"canPause":true,"canGoNext":true,"canGoPrevious":true,"canSeek":ms("duration")>0,"volume":volume}),
    )
}
fn battery() -> Result<Value> {
    let output = Command::new("/usr/bin/pmset")
        .args(["-g", "batt"])
        .output()?;
    let data = std::str::from_utf8(&output.stdout)?;
    let charge = data
        .split('%')
        .next()
        .and_then(|v| v.rsplit(|c: char| !c.is_ascii_digit()).next())
        .and_then(|v| v.parse::<u8>().ok())
        .unwrap_or(100);
    Ok(json!({"currentCharge":charge,"isCharging":data.contains("AC Power"),"thresholdEvent":0}))
}
fn input(body: &Value) {
    let delta = |k: &str| body[k].as_f64().unwrap_or(0.).clamp(-32767., 32767.);
    let flag = |k: &str| nearo_core::protocol::flag(&body[k]);
    let button = if flag("rightclick") {
        1
    } else if flag("middleclick") {
        2
    } else {
        0
    };
    let clicks = if flag("doubleclick") {
        2
    } else {
        u8::from(button != 0 || flag("singleclick"))
    };
    unsafe {
        nearo_pointer(
            delta("dx"),
            delta("dy"),
            flag("scroll"),
            button,
            clicks,
            flag("singlehold"),
            flag("singlerelease"),
        );
    }
    const KEYS: [i32; 15] = [
        -1, 51, 48, 36, 123, 126, 124, 125, 116, 121, 115, 119, 36, 117, 53,
    ];
    let code = body["specialKey"]
        .as_u64()
        .and_then(|n| usize::try_from(n).ok())
        .and_then(|n| KEYS.get(n))
        .copied()
        .unwrap_or(-1);
    let raw = body["key"].as_str().unwrap_or("");
    if code < 0 && (raw.is_empty() || raw.len() > 4096) {
        return;
    }
    let Ok(text) = CString::new(raw) else {
        return;
    };
    let modifiers = ["ctrl", "alt", "shift", "super"]
        .iter()
        .enumerate()
        .fold(0, |bits, (i, k)| bits | (u8::from(flag(k)) << i));
    unsafe {
        nearo_key(code, text.as_ptr(), modifiers);
    }
}

pub(crate) fn handle(
    id: &str,
    kind: &str,
    body: &Value,
    _sync_notifications: bool,
) -> Result<Option<Value>> {
    let result = match kind {
        "kdeconnect.findmyphone.request" => {
            unsafe { nearo_ring() };
            return Ok(None);
        }
        "kdeconnect.ping" => {
            notify(
                &format!("ping-{id}"),
                "Nearo",
                body["message"].as_str().unwrap_or("Ping from your phone"),
                false,
            );
            return Ok(None);
        }
        "kdeconnect.telephony" => {
            if body["isCancel"] != true && body["event"] == "ringing" {
                notify(
                    &format!("call-{id}"),
                    "Incoming call",
                    body["contactName"]
                        .as_str()
                        .or(body["phoneNumber"].as_str())
                        .unwrap_or("Phone"),
                    false,
                );
            }
            return Ok(None);
        }
        "kdeconnect.share.request" => {
            if let Some(text) = body["text"].as_str().or(body["url"].as_str()) {
                arboard::Clipboard::new()?.set_text(text)?;
                notify(
                    &format!("share-{id}"),
                    "Shared from your phone",
                    "Copied to the clipboard",
                    false,
                );
            }
            return Ok(None);
        }
        "kdeconnect.systemvolume.request" => packet("kdeconnect.systemvolume", volume(body)?),
        "kdeconnect.mpris.request" => packet("kdeconnect.mpris", playback(body)?),
        "kdeconnect.battery.request" => packet("kdeconnect.battery", battery()?),
        "kdeconnect.presenter" | "kdeconnect.mousepad.request" => {
            input(body);
            if body["sendAck"] == true {
                let mut echo = body.clone();
                echo["isAck"] = true.into();
                packet("kdeconnect.mousepad.echo", echo)
            } else {
                return Ok(None);
            }
        }
        _ => return Ok(None),
    };
    Ok(Some(result))
}
