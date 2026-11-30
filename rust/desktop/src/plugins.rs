use crate::network::Network;
use serde_json::Value;
use std::sync::Arc;
use uuid::Uuid;

pub fn dispatch(net: &Arc<Network>, id: &str, generation: Uuid, epoch: Uuid, value: &Value) {
    let kind = value["type"].as_str().unwrap_or("");
    if net.local
        || !(crate::platform_plugins::INCOMING.contains(&kind)
            || matches!(
                kind,
                "kdeconnect.telephony"
                    | "kdeconnect.ping"
                    | "kdeconnect.share.request"
                    | "kdeconnect.notification"
            ))
    {
        return;
    }
    #[cfg(target_os = "macos")]
    if kind == "kdeconnect.telephony" {
        crate::mac_call_ui::event(id, generation, epoch, &value["body"]);
    }
    // Keep native requests bounded, including while a system service is unavailable.
    let Ok(permit) = net.effects.clone().try_acquire_owned() else {
        return;
    };
    let (net, id, kind, body) = (
        net.clone(),
        id.to_owned(),
        kind.to_owned(),
        value["body"].clone(),
    );
    tokio::task::spawn_blocking(move || {
        let _permit = permit;
        let enabled = {
            let ws = net.state.lock().unwrap();
            if !ws.session_matches(&id, generation) || ws.live[&id].tx.epoch != epoch {
                return;
            }
            ws.profile.prefs.paired[&id].notifications
        };
        #[cfg(target_os = "macos")]
        if kind == "kdeconnect.notification" {
            if enabled {
                crate::mac_notices::show(&id, generation, epoch, &body);
            }
            return;
        }
        if let Ok(Some(reply)) = crate::platform_plugins::handle(&id, &kind, &body, enabled) {
            let ws = net.state.lock().unwrap();
            if ws.session_matches(&id, generation) && ws.live[&id].tx.epoch == epoch {
                let _ = ws.live[&id].tx.try_send(reply);
            }
        }
    });
}
