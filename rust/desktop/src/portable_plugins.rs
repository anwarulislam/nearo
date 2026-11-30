use crate::profile::Result;
use serde_json::Value;

pub const INCOMING: &[&str] = &["kdeconnect.findmyphone.request"];
pub const OUTGOING: &[&str] = &[];

pub fn handle(_id: &str, kind: &str, body: &Value, enabled: bool) -> Result<Option<Value>> {
    let (title, text) = match kind {
        "kdeconnect.ping" => ("Nearo", "Ping from your phone"),
        "kdeconnect.findmyphone.request" => ("Nearo", "Your phone is ringing this computer"),
        "kdeconnect.telephony" if body["isCancel"] != true && body["event"] == "ringing" => (
            "Incoming call",
            body["contactName"]
                .as_str()
                .or_else(|| body["phoneNumber"].as_str())
                .unwrap_or("Phone"),
        ),
        "kdeconnect.share.request" => {
            let Some(text) = body["text"].as_str().or_else(|| body["url"].as_str()) else {
                return Ok(None);
            };
            arboard::Clipboard::new()?.set_text(text)?;
            ("Shared from your phone", "Copied to the clipboard")
        }
        "kdeconnect.notification" if enabled => {
            if let Some(n) = nearo_core::notifications::notice(body, 0.) {
                if n["silent"] != true && n["cancel"] != true {
                    show(
                        n["title"].as_str().unwrap_or("Phone notification"),
                        n["body"].as_str().unwrap_or(""),
                    )?;
                }
            }
            return Ok(None);
        }
        _ => return Ok(None),
    };
    show(title, text)?;
    Ok(None)
}

fn show(title: &str, body: &str) -> Result<()> {
    let mut notice = notify_rust::Notification::new();
    notice.appname("Nearo").summary(title).body(body);
    notice.show()?;
    Ok(())
}
