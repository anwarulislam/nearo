use crate::profile::Result;
use nearo_core::calls::{Entry, Kind};
use std::ffi::{c_char, c_void, CString};
use uuid::Uuid;

struct Exchange {
    connected: bool,
    connection: Vec<u8>,
    input: Vec<u8>,
    cards: Vec<u8>,
}
fn field(id: u8, data: &[u8]) -> Vec<u8> {
    let mut packet = vec![id];
    packet.extend_from_slice(&((data.len() + 3) as u16).to_be_bytes());
    packet.extend_from_slice(data);
    packet
}
impl Exchange {
    fn start() -> Vec<u8> {
        let mut data = vec![0x10, 0, 0x40, 0];
        data.extend(field(
            0x46,
            &[
                0x79, 0x61, 0x35, 0xf0, 0xf0, 0xc5, 0x11, 0xd8, 0x09, 0x66, 0x08, 0x00, 0x20, 0x0c,
                0x9a, 0x66,
            ],
        ));
        field(0x80, &data)
    }
    fn next(&mut self, chunk: &[u8]) -> Result<Option<Vec<u8>>> {
        self.input.extend_from_slice(chunk);
        if self.input.len() > 65535 {
            return Err("Bluetooth response is too large".into());
        }
        if self.input.len() < 3 {
            return Ok(Some(vec![]));
        }
        let len = u16::from_be_bytes([self.input[1], self.input[2]]) as usize;
        if len < 3 || self.input.len() > len {
            return Err("Invalid Bluetooth response length".into());
        }
        if self.input.len() < len {
            return Ok(Some(vec![]));
        }
        let packet = std::mem::take(&mut self.input);
        let code = packet[0];
        if !matches!(code, 0x90 | 0xa0) {
            return Err("Phone denied call history access".into());
        }
        let mut idx = if self.connected { 3 } else { 7 };
        if idx > len {
            return Err("Incomplete Bluetooth response".into());
        }
        while idx < len {
            let k = packet[idx];
            let size = match k >> 6 {
                0 | 1 => {
                    let n = packet.get(idx + 1..idx + 3).ok_or("Invalid OBEX header")?;
                    u16::from_be_bytes([n[0], n[1]]) as usize
                }
                2 => 2,
                _ => 5,
            };
            if size < 2 || (k >> 6 < 2 && size < 3) || idx + size > len {
                return Err("Invalid OBEX header".into());
            }
            if k == 0xcb {
                self.connection = packet[idx..idx + size].to_vec();
            }
            if self.connected && matches!(k, 0x48 | 0x49) {
                if self.cards.len() + size > 2_000_000 {
                    return Err("Phone history exceeds limit".into());
                }
                self.cards.extend_from_slice(&packet[idx + 3..idx + size]);
            }
            idx += size;
        }
        let mut out = self.connection.clone();
        if !self.connected {
            self.connected = true;
            let name = "telecom/cch.vcf\0"
                .encode_utf16()
                .flat_map(u16::to_be_bytes)
                .collect::<Vec<_>>();
            out.extend(field(1, &name));
            out.extend(field(0x42, b"x-bt/phonebook\0"));
            out.extend(field(0x4c, &[4, 2, 0, 200, 7, 1, 1]));
        } else if code == 0xa0 {
            return Ok(None);
        }
        Ok(Some(field(0x83, &out)))
    }
}
unsafe extern "C" fn step(
    ctx: *mut c_void,
    bytes: *const u8,
    len: usize,
    out: *mut u8,
    cap: usize,
) -> i32 {
    let state = &mut *ctx.cast::<Exchange>();
    let packet = if bytes.is_null() {
        Exchange::start()
    } else {
        match state.next(std::slice::from_raw_parts(bytes, len)) {
            Ok(Some(p)) => p,
            Ok(None) => return -1,
            Err(_) => return -3,
        }
    };
    if packet.len() > cap {
        return -3;
    }
    std::ptr::copy_nonoverlapping(packet.as_ptr(), out, packet.len());
    packet.len() as i32
}
pub fn fetch(name: &str) -> Result<Vec<Entry>> {
    extern "C" {
        fn nearo_phonebook(
            name: *const c_char,
            ctx: *mut c_void,
            step: unsafe extern "C" fn(*mut c_void, *const u8, usize, *mut u8, usize) -> i32,
        ) -> i32;
    }
    let mut exchange = Exchange {
        connected: false,
        connection: vec![],
        input: vec![],
        cards: vec![],
    };
    match unsafe {
        nearo_phonebook(
            CString::new(name)?.as_ptr(),
            (&mut exchange as *mut Exchange).cast(),
            step,
        )
    } {
        0 => {}
        -2 => return Err("Allow Bluetooth access for Nearo in System Settings".into()),
        -4 => return Err("Choose a uniquely named Bluetooth-paired phone in macOS first".into()),
        _ => return Err("The phone did not share its Bluetooth call history".into()),
    }
    let input = std::str::from_utf8(&exchange.cards)?;
    let mut entries = Vec::new();
    for card in input.split("END:VCARD") {
        let Some(line) = card
            .lines()
            .find(|l| l.to_ascii_uppercase().starts_with("X-IRMC-CALL-DATETIME;"))
        else {
            continue;
        };
        let Some((tag, timestamp)) = line.split_once(':') else {
            continue;
        };
        let upper = tag.to_ascii_uppercase();
        let kind = if upper.contains("MISSED") {
            Kind::Missed
        } else if upper.contains("DIALED") {
            Kind::Outgoing
        } else if upper.contains("RECEIVED") {
            Kind::Incoming
        } else {
            continue;
        };
        let Some(date) = timestamp_value(timestamp.trim()) else {
            continue;
        };
        let v = nearo_core::contacts::vcard(&format!("{card}END:VCARD")).unwrap_or_default();
        let number = card
            .lines()
            .find(|l| l.starts_with("TEL"))
            .and_then(|l| l.split_once(':'))
            .map(|(_, s)| s.trim().to_owned());
        entries.push(Entry {
            id: Uuid::new_v4().to_string(),
            date,
            kind,
            number,
            name: v["name"].as_str().map(str::to_owned),
            from_phone: Some(true),
        });
    }
    Ok(entries)
}
fn timestamp_value(s: &str) -> Option<f64> {
    let text = CString::new(s.trim_end_matches('Z')).ok()?;
    unsafe {
        let mut tm: libc::tm = std::mem::zeroed();
        tm.tm_isdst = -1;
        let end = libc::strptime(text.as_ptr(), c"%Y%m%dT%H%M%S".as_ptr(), &mut tm);
        if end.is_null() || *end != 0 {
            return None;
        }
        Some(if s.ends_with('Z') {
            libc::timegm(&mut tm)
        } else {
            libc::mktime(&mut tm)
        } as f64)
    }
}
