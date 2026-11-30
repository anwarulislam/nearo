//! Phone-scoped conversation state. Keep presentation-only fields opaque while
//! preserving the complete Codable message (IDs, Unicode and attachment metadata).
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

const FOUNDATION_EPOCH: f64 = 978307200.0;

/// Decode the Android wire record into the stable model shared by native and CLI clients.
pub fn from_wire(row: &Value) -> Option<Value> {
    row.as_object()?;
    let addresses: Vec<_> = row["addresses"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|a| a["address"].as_str())
        .collect();
    let parts: Vec<_> = row["attachments"].as_array().into_iter().flatten().filter(|a| a.is_object()).map(|a| {
        let part = a["part_id"].as_i64().unwrap_or(0);
        let identifier = a["unique_identifier"].as_str().map(str::to_owned).unwrap_or_else(|| uuid::Uuid::new_v4().to_string());
        json!({"partId":part,"id":format!("{part}_{identifier}"),"uniqueIdentifier":identifier,
               "mimeType":a["mime_type"].as_str().unwrap_or("application/octet-stream"), "encodedThumbnail":a["encoded_thumbnail"].as_str()})
    }).collect();
    let unix = row["date"]
        .as_i64()
        .filter(|n| *n > 0)
        .map(|n| n as f64 / 1000.0)
        .unwrap_or_else(|| {
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs_f64()
        });
    let read = row["read"]
        .as_bool()
        .or_else(|| row["read"].as_i64().map(|n| n != 0))
        .unwrap_or(true);
    Some(
        json!({"id":uuid::Uuid::new_v4().to_string(), "event":row["event"].as_i64().unwrap_or(1),
        "type":row["type"].as_i64().unwrap_or(1),"threadId":row["thread_id"].as_i64().unwrap_or(0),
        "body":row["body"].as_str().unwrap_or(""), "addresses":addresses,
        "date":unix-FOUNDATION_EPOCH, "read":read, "subId":row["sub_id"].as_i64().filter(|n|*n>0),"attachments":parts}),
    )
}

#[derive(Default)]
pub struct History {
    devices: HashMap<String, Device>,
}
#[derive(Default)]
struct Device {
    threads: HashMap<i64, Thread>,
    files: HashMap<(Option<i64>, String), String>,
}
#[derive(Default)]
struct Thread {
    addresses: Vec<String>,
    messages: Vec<Value>,
}
impl Thread {
    fn value(&self, id: i64) -> Value {
        json!({"threadId":id,"addresses":self.addresses,"messages":self.messages})
    }
    fn last_date(&self) -> f64 {
        self.messages
            .last()
            .and_then(|m| m["date"].as_f64())
            .unwrap_or(f64::NEG_INFINITY)
    }
}

pub fn preferred_sim(data: &[u8]) -> Option<Value> {
    #[derive(Deserialize)]
    struct Input {
        thread: Option<i64>,
        conversations: Vec<Value>,
        active: Vec<i64>,
    }
    let input: Input = serde_json::from_slice(data).ok()?;
    let active: HashSet<_> = input.active.iter().copied().collect();
    let sim = |m: &Value| m["subId"].as_i64().filter(|n| active.contains(n));
    let thread = input
        .conversations
        .iter()
        .find(|c| c["threadId"].as_i64() == input.thread);
    let recent = thread
        .and_then(|c| c["messages"].as_array())
        .and_then(|ms| ms.iter().rev().find_map(sim));
    let last_sent = || {
        input
            .conversations
            .iter()
            .filter_map(|c| c["messages"].as_array())
            .flatten()
            .filter(|m| m["type"] == 2 && sim(m).is_some())
            .max_by(|a, b| {
                a["date"]
                    .as_f64()
                    .partial_cmp(&b["date"].as_f64())
                    .unwrap_or(std::cmp::Ordering::Equal)
            })
            .and_then(sim)
    };
    Some(json!(recent
        .or_else(last_sent)
        .or_else(|| input.active.first().copied())))
}

impl History {
    pub fn perform(&mut self, op: &str, arg: Value) -> Option<Value> {
        let id = arg["device"].as_str()?;
        if op == "forget" {
            self.devices.remove(id);
            return Some(Value::Null);
        }
        let device = self.devices.entry(id.to_owned()).or_default();
        let thread = arg["thread"].as_i64();
        match op {
            "conversations" => {
                let mut items: Vec<_> = device.threads.iter().collect();
                items.sort_by(|(id, a), (other, b)| {
                    b.last_date().total_cmp(&a.last_date()).then(id.cmp(other))
                });
                Some(Value::Array(
                    items.into_iter().map(|(id, t)| t.value(*id)).collect(),
                ))
            }
            "conversation" => Some(
                device
                    .threads
                    .get(&thread?)
                    .map(|t| t.value(thread.unwrap()))
                    .unwrap_or(Value::Null),
            ),
            "receive" => {
                let mut changed = HashSet::new();
                for mut message in arg["messages"].as_array()?.iter().filter_map(from_wire) {
                    let thread = message["threadId"].as_i64()?;
                    let date = message["date"].as_f64()?;
                    let t = device.threads.entry(thread).or_default();
                    if t.addresses.is_empty() {
                        t.addresses = serde_json::from_value(message["addresses"].clone()).ok()?;
                    }
                    if t.messages.iter().any(|m| {
                        m["type"] == message["type"]
                            && m["body"] == message["body"]
                            && m["date"].as_f64().is_some_and(|n| (n - date).abs() < 2.0)
                    }) {
                        continue;
                    }
                    for part in message["attachments"].as_array_mut().into_iter().flatten() {
                        let name = part["uniqueIdentifier"].as_str()?.to_owned();
                        if let Some(url) = device
                            .files
                            .get(&(Some(thread), name.clone()))
                            .or_else(|| device.files.get(&(None, name)))
                        {
                            part["localURL"] = json!(url);
                        } else if let Some(obj) = part.as_object_mut() {
                            obj.remove("localURL");
                        }
                    }
                    t.messages.push(message);
                    changed.insert(thread);
                }
                for id in changed {
                    device.threads.get_mut(&id)?.messages.sort_by(|a, b| {
                        a["date"]
                            .as_f64()
                            .partial_cmp(&b["date"].as_f64())
                            .unwrap_or(std::cmp::Ordering::Equal)
                    });
                }
                Some(Value::Null)
            }
            "earlier" => {
                let Some(t) = device.threads.get(&thread?) else {
                    return Some(Value::Null);
                };
                // Foundation's default Date epoch is 2001-01-01; the Android API uses Unix milliseconds.
                let start = t
                    .messages
                    .first()
                    .and_then(|m| m["date"].as_f64())
                    .map(|s| ((s + FOUNDATION_EPOCH) * 1000.).round() as i64)
                    .unwrap_or(-1);
                Some(json!({"start":start,"count":t.messages.len().max(50)}))
            }
            "destination" => {
                let addresses: Vec<String> =
                    serde_json::from_value(arg["addresses"].clone()).ok()?;
                let active: HashSet<i64> = serde_json::from_value(arg["active"].clone()).ok()?;
                let mut sim = arg["sim"].as_i64();
                if addresses.is_empty() {
                    return Some(Value::Null);
                }
                if let Some(thread) = thread {
                    let Some(t) = device
                        .threads
                        .get(&thread)
                        .filter(|t| t.addresses == addresses)
                    else {
                        return Some(Value::Null);
                    };
                    sim = sim.or_else(|| t.messages.iter().rev().find_map(|m| m["subId"].as_i64()));
                }
                Some(
                    json!({"addresses":addresses,"sim":sim.filter(|s|active.len()>1 && active.contains(s))}),
                )
            }
            "sent" => {
                let message = &arg["message"];
                if let Some(t) = device.threads.get_mut(&message["threadId"].as_i64()?) {
                    t.messages.push(message.clone());
                }
                Some(Value::Null)
            }
            "attachment" => {
                let name = arg["identifier"].as_str()?;
                let url = arg["url"].as_str()?;
                device.files.insert((thread, name.into()), url.into());
                for (id, t) in &mut device.threads {
                    if thread.is_some_and(|n| n != *id) {
                        continue;
                    }
                    for m in &mut t.messages {
                        for p in m["attachments"]
                            .as_array_mut()
                            .into_iter()
                            .flatten()
                            .filter(|p| p["uniqueIdentifier"] == name)
                        {
                            p["localURL"] = json!(url);
                        }
                    }
                }
                Some(Value::Null)
            }
            _ => None,
        }
    }
}
