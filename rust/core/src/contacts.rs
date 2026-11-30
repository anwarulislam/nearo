use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use std::collections::HashMap;

fn quoted_printable(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'=' {
            if let Some(byte) = bytes
                .get(i + 1..i + 3)
                .and_then(|s| std::str::from_utf8(s).ok())
                .and_then(|s| u8::from_str_radix(s, 16).ok())
            {
                out.push(byte);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

pub fn vcard(text: &str) -> Option<Value> {
    let mut lines: Vec<String> = Vec::new();
    for raw in text.split(['\r', '\n']) {
        if let Some(tail) = raw.strip_prefix([' ', '\t']) {
            if let Some(line) = lines.last_mut() {
                line.push_str(tail);
                continue;
            }
        }
        if !raw.is_empty() {
            lines.push(raw.into());
        }
    }
    let (mut name, mut structured, mut org) = (String::new(), String::new(), String::new());
    let (mut numbers, mut emails) = (Vec::new(), Vec::new());
    let mut photo = None;
    for line in lines {
        let Some((head, value)) = line.split_once(':') else {
            continue;
        };
        let mut parts = head.split(';');
        let property = parts.next()?.rsplit('.').next()?.to_ascii_uppercase();
        let qp = parts.any(|p| {
            p.rsplit('=')
                .next()
                .is_some_and(|v| v.eq_ignore_ascii_case("QUOTED-PRINTABLE"))
        });
        let decoded = if qp {
            quoted_printable(value)
        } else {
            value
                .replace("\\,", ",")
                .replace("\\;", ";")
                .replace("\\n", "\n")
                .replace("\\\\", "\\")
        };
        match property.as_str() {
            "FN" => name = decoded.trim().into(),
            "N" => {
                let mut fields = decoded.split(';');
                let family = fields.next().unwrap_or("");
                let given = fields.next().unwrap_or("");
                structured = [given, family]
                    .into_iter()
                    .filter(|s| !s.is_empty())
                    .collect::<Vec<_>>()
                    .join(" ")
                    .trim()
                    .into();
            }
            "ORG" => {
                org = decoded
                    .split(';')
                    .find(|v| !v.is_empty())
                    .unwrap_or(&decoded)
                    .trim()
                    .into()
            }
            "TEL" | "EMAIL" => {
                let (list, prefix) = if property == "TEL" {
                    (&mut numbers, "tel:")
                } else {
                    (&mut emails, "mailto:")
                };
                let v = decoded.strip_prefix(prefix).unwrap_or(&decoded).trim();
                if !v.is_empty() && !list.iter().any(|s| s == v) {
                    list.push(v.to_owned());
                }
            }
            "PHOTO" => {
                let encoded = value
                    .strip_prefix("data:")
                    .and_then(|v| v.split_once(','))
                    .map_or(value, |(_, v)| v);
                let compact: String = encoded
                    .chars()
                    .filter(|c| c.is_ascii_alphanumeric() || "+/=".contains(*c))
                    .collect();
                if let Ok(bytes) = STANDARD.decode(compact) {
                    if !bytes.is_empty() {
                        photo = Some(STANDARD.encode(bytes));
                    }
                }
            }
            _ => {}
        }
    }
    let display = [name, structured, org]
        .into_iter()
        .find(|s| !s.is_empty())?;
    Some(json!({"name":display,"numbers":numbers,"emails":emails,"photo":photo}))
}

/// Compare the phone's UID/timestamp response with the saved address book.
pub fn changes(
    uids: &[String],
    known: &HashMap<String, i64>,
    current: &HashMap<String, i64>,
) -> (Vec<String>, Vec<String>) {
    let changed = uids
        .iter()
        .filter(|id| known.get(*id) != current.get(*id))
        .cloned()
        .collect();
    let removed = known
        .keys()
        .filter(|id| !current.contains_key(*id))
        .cloned()
        .collect();
    (changed, removed)
}
