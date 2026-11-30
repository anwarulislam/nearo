//! KDE Connect decisions shared by the production service and the headless peer.
use crate::sms::History;
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::ffi::{c_char, c_void, CStr};
use std::net::Ipv4Addr;
use std::sync::Mutex;

#[derive(Deserialize)]
struct Discovery {
    known: Vec<String>,
    broadcasts: Vec<String>,
    neighbors: Vec<String>,
    connected: HashSet<String>,
    owners: HashMap<String, String>,
    devices: HashSet<String>,
    routine: bool,
}

impl Discovery {
    fn targets(self) -> Vec<String> {
        let mut targets = Vec::new();
        let mut seen = HashSet::new();
        let broadcast = !self.routine || self.connected.is_empty();
        for address in self
            .known
            .into_iter()
            .chain(self.broadcasts.into_iter().filter(|_| broadcast))
            .chain(self.neighbors)
        {
            let connected = self.connected.contains(&address)
                || self
                    .owners
                    .get(&address)
                    .is_some_and(|d| self.devices.contains(d));
            if !(self.routine && connected) && seen.insert(address.clone()) {
                targets.push(address);
            }
        }
        targets
    }
}

fn subnet_targets(interfaces: Vec<(u32, u32)>) -> Vec<String> {
    let own: HashSet<_> = interfaces.iter().map(|(ip, _)| *ip).collect();
    let mut seen = HashSet::new();
    let mut targets = Vec::new();
    for (ip, mask) in interfaces {
        let bits = !mask;
        if !(3..=1023).contains(&bits) || bits & (bits + 1) != 0 {
            continue;
        }
        for host in 1..bits {
            let address = ip & mask | host;
            if !own.contains(&address) && seen.insert(address) {
                targets.push(Ipv4Addr::from(address).to_string());
            }
        }
    }
    targets
}

#[derive(Deserialize)]
struct PairEvent {
    state: String,
    pair: bool,
    timestamp: Option<i64>,
    now: i64,
    mismatch: bool,
}
impl PairEvent {
    fn decision(&self) -> &'static str {
        if self.mismatch {
            return "ignore";
        }
        let fresh = self
            .timestamp
            .is_some_and(|stamp| stamp > 0 && stamp.abs_diff(self.now) <= 1800);
        match (self.state.as_str(), self.pair) {
            ("requested", true) => "complete",
            ("paired", true) if fresh => "replace",
            ("notPaired", true) if fresh => "challenge",
            ("paired", false) => "unpair",
            ("requested" | "requestedByPeer", false) => "cancel",
            _ => "ignore",
        }
    }
}

// Only walk the enclosing DER sequences. Return the exact SPKI bytes, including
// its tag and length, as required by the phone's verification-code protocol.
fn element<'a>(input: &mut &'a [u8]) -> Option<(u8, &'a [u8], &'a [u8])> {
    let full = *input;
    let (&tag, rest) = full.split_first()?;
    let (&length, rest) = rest.split_first()?;
    let (length, bytes) = if length < 128 {
        (length as usize, rest)
    } else {
        let count = (length & 127) as usize;
        if count == 0 || count > std::mem::size_of::<usize>() {
            return None;
        }
        let (length, bytes) = rest.split_at_checked(count)?;
        (
            length.iter().fold(0usize, |n, b| n << 8 | *b as usize),
            bytes,
        )
    };
    let (body, remaining) = bytes.split_at_checked(length)?;
    *input = remaining;
    Some((tag, body, &full[..full.len() - remaining.len()]))
}

fn spki(mut certificate: &[u8]) -> Option<&[u8]> {
    let (0x30, mut cert, _) = element(&mut certificate)? else {
        return None;
    };
    let (0x30, mut tbs, _) = element(&mut cert)? else {
        return None;
    };
    if tbs.first() == Some(&0xa0) {
        element(&mut tbs)?;
    }
    for tag in [0x02, 0x30, 0x30, 0x30, 0x30] {
        if element(&mut tbs)?.0 != tag {
            return None;
        }
    }
    let (0x30, _, encoded) = element(&mut tbs)? else {
        return None;
    };
    Some(encoded)
}

fn verification(local: &[u8], peer: &[u8], timestamp: i64) -> Option<String> {
    let (a, b) = (spki(local)?, spki(peer)?);
    let digest = Sha256::new()
        .chain_update(a.max(b))
        .chain_update(a.min(b))
        .chain_update(timestamp.to_string())
        .finalize();
    Some(format!(
        "{:08X}",
        u32::from_be_bytes(digest[..4].try_into().ok()?)
    ))
}

fn perform(operation: &str, data: &[u8], history: Option<&Mutex<History>>) -> Option<Value> {
    match operation {
        "discovery" => Some(json!(serde_json::from_slice::<Discovery>(data)
            .ok()?
            .targets())),
        "subnets" => Some(json!(subnet_targets(serde_json::from_slice(data).ok()?))),
        "pair" => Some(json!(serde_json::from_slice::<PairEvent>(data)
            .ok()?
            .decision())),
        "verification" => {
            let (local, peer, stamp): (String, String, i64) = serde_json::from_slice(data).ok()?;
            Some(json!(verification(
                &STANDARD.decode(local).ok()?,
                &STANDARD.decode(peer).ok()?,
                stamp
            )?))
        }
        "contacts" => {
            let (uids, known, current): (Vec<String>, HashMap<String, i64>, HashMap<String, i64>) =
                serde_json::from_slice(data).ok()?;
            let changed: Vec<_> = uids
                .iter()
                .filter(|id| known.get(*id) != current.get(*id))
                .collect();
            let removed: Vec<_> = known
                .keys()
                .filter(|id| !current.contains_key(*id))
                .collect();
            Some(json!({"changed":changed,"removed":removed}))
        }
        "smsMessage" => crate::sms::from_wire(&serde_json::from_slice(data).ok()?),
        "vcard" => crate::contacts::vcard(&serde_json::from_slice::<String>(data).ok()?),
        "identity" => {
            let packet: Value = serde_json::from_slice(data).ok()?;
            if packet["type"] != "kdeconnect.identity" {
                return None;
            }
            let body = &packet["body"];
            let kind = body["deviceType"]
                .as_str()
                .unwrap_or("")
                .to_ascii_lowercase();
            let device_type = match kind.as_str() {
                "smartphone" => "phone",
                "phone" | "tablet" | "laptop" | "desktop" | "tv" => &kind,
                _ => "unknown",
            };
            let capabilities = |key: &str| {
                body[key]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                    .collect::<Vec<_>>()
            };
            Some(
                json!({"deviceId":body["deviceId"].as_str()?, "deviceName":body["deviceName"].as_str().unwrap_or("Unknown Device"),
                "deviceType":device_type,"protocolVersion":body["protocolVersion"].as_i64().unwrap_or(8),
                "tcpPort":body.get("tcpPort").map(|p|p.as_i64().unwrap_or(0)),
                "incomingCapabilities":capabilities("incomingCapabilities"),"outgoingCapabilities":capabilities("outgoingCapabilities")}),
            )
        }
        "preferredSIM" => crate::sms::preferred_sim(data),
        op => history?
            .lock()
            .ok()?
            .perform(op, serde_json::from_slice(data).ok()?),
    }
}

#[no_mangle]
pub extern "C" fn nearo_history_new() -> *mut Mutex<History> {
    Box::into_raw(Box::new(Mutex::new(History::default())))
}

#[no_mangle]
pub unsafe extern "C" fn nearo_history_free(history: *mut Mutex<History>) {
    drop(Box::from_raw(history));
}

type Output = extern "C" fn(*mut c_void, *const u8, usize);

#[no_mangle]
pub unsafe extern "C" fn nearo_phone_call(
    history: *mut Mutex<History>,
    op: *const c_char,
    bytes: *const u8,
    len: usize,
    context: *mut c_void,
    output: Output,
) -> bool {
    let Ok(op) = CStr::from_ptr(op).to_str() else {
        return false;
    };
    let Some(result) = perform(op, std::slice::from_raw_parts(bytes, len), history.as_ref()) else {
        return false;
    };
    let Ok(encoded) = serde_json::to_vec(&result) else {
        return false;
    };
    output(context, encoded.as_ptr(), encoded.len());
    true
}

// The Mac host registers these descriptors with its dispatch event loop. Once
// transferred, its cancellation handler is the sole owner responsible for close.
#[no_mangle]
pub extern "C" fn nearo_discovery_socket(port: u16, udp: bool, loopback: bool) -> i32 {
    use socket2::{Domain, Socket, Type};
    use std::net::SocketAddrV4;
    use std::os::fd::IntoRawFd;
    let open = || -> std::io::Result<Socket> {
        let socket = Socket::new(
            Domain::IPV4,
            if udp { Type::DGRAM } else { Type::STREAM },
            None,
        )?;
        socket.set_reuse_address(true)?;
        if udp {
            socket.set_reuse_port(true)?;
            socket.set_broadcast(true)?;
            socket.set_nonblocking(true)?;
        }
        let ip = if loopback {
            Ipv4Addr::LOCALHOST
        } else {
            Ipv4Addr::UNSPECIFIED
        };
        socket.bind(&SocketAddrV4::new(ip, port).into())?;
        if !udp {
            socket.listen(10)?;
        }
        Ok(socket)
    };
    open().map_or(-1, IntoRawFd::into_raw_fd)
}

#[cfg(test)]
mod tests {
    #[test]
    fn vcard_accepts_multiline_json_with_escaped_characters() {
        let text = "BEGIN:VCARD\r\nFN:Alex\r\nTEL:1234\r\nEND:VCARD";
        let data = serde_json::to_vec(text).unwrap();
        assert_eq!(
            super::perform("vcard", &data, None).unwrap()["name"],
            "Alex"
        );
    }
    use super::*;
    #[test]
    fn stale_requests_and_mismatched_certificates_cannot_replace_trust() {
        let mut request = PairEvent {
            state: "paired".into(),
            pair: true,
            timestamp: Some(i64::MIN),
            now: 1700000000,
            mismatch: false,
        };
        assert_eq!(request.decision(), "ignore");
        request.timestamp = Some(request.now);
        assert_eq!(request.decision(), "replace");
        request.pair = false;
        request.mismatch = true;
        assert_eq!(request.decision(), "ignore");
        assert!(spki(&[48, 136, 255, 255, 255, 255, 255, 255, 255, 255]).is_none());
    }
    #[test]
    fn overlapping_interfaces_skip_network_broadcast_and_all_local_addresses() {
        assert_eq!(
            subnet_targets(vec![(1, !7), (2, !3)]),
            ["0.0.0.3", "0.0.0.4", "0.0.0.5", "0.0.0.6"]
        );
    }
}
