//! KDE Connect packet transformations independent of the transport and UI.
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::time::{SystemTime, UNIX_EPOCH};

pub fn packet(kind: &str, body: Value) -> Value {
    let millis = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64;
    json!({"id":millis,"type":kind,"body":body})
}
pub fn flag(value: &Value) -> bool {
    match value {
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_i64().is_some_and(|v| v != 0),
        Value::String(s) => s.eq_ignore_ascii_case("true") || s == "1",
        _ => false,
    }
}
pub fn battery(body: &Value) -> Option<Value> {
    let charge = body["currentCharge"].as_i64()?;
    (charge>=0).then(||json!({"currentCharge":charge, "isCharging":flag(&body["isCharging"]), "thresholdBatteryEvent":body["thresholdEvent"].as_i64().unwrap_or(0)}))
}
pub fn signal(body: &Value) -> Option<Value> {
    let mut subscriptions = BTreeMap::new();
    for (key, row) in body["signalStrengths"].as_object()? {
        let Ok(sim) = key.parse::<i64>() else {
            continue;
        };
        if !row.is_object() {
            continue;
        }
        subscriptions.insert(sim, json!({"networkType":row["networkType"].as_str().unwrap_or("Unknown"),"strength":row["signalStrength"].as_i64().unwrap_or(0)}));
    }
    let strongest = subscriptions
        .values()
        .max_by_key(|v| v["strength"].as_i64());
    Some(json!({"strongest":strongest,"subscriptions":subscriptions}))
}
pub fn sms_request(addresses: &[String], text: &str, sim: Option<i64>) -> Option<Value> {
    if text.is_empty() || addresses.is_empty() {
        return None;
    }
    let mut body = json!({"version":2,"addresses":addresses.iter().map(|a|json!({"address":a})).collect::<Vec<_>>(),"messageBody":text});
    if let Some(sim) = sim {
        body["subID"] = sim.into();
    }
    Some(packet("kdeconnect.sms.request", body))
}
