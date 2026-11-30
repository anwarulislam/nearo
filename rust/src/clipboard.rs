//! Reconcile local pasteboard edits with KDE Connect events without echoing them.
use std::sync::Mutex;

#[derive(Default)]
pub struct Clipboard {
    sent: Vec<u8>,
    received: Vec<u8>,
    timestamp: i64,
}

impl Clipboard {
    fn change(&mut self, text: &[u8], source: u8, stamp: i64, now: i64) -> bool {
        if text == self.sent || text == self.received {
            return false;
        }
        match source {
            0 if !text.is_empty() => self.timestamp = now,
            1 => {
                self.received = text.to_vec();
                self.timestamp = now;
            }
            2 if stamp <= 0 || stamp >= self.timestamp => {
                self.received = text.to_vec();
                if stamp > 0 {
                    self.timestamp = stamp;
                }
            }
            _ => return false,
        }
        self.sent = text.to_vec();
        true
    }
}

#[no_mangle]
pub extern "C" fn nearo_clipboard_new() -> *mut Mutex<Clipboard> {
    Box::into_raw(Box::new(Mutex::new(Clipboard::default())))
}
#[no_mangle]
pub unsafe extern "C" fn nearo_clipboard_free(handle: *mut Mutex<Clipboard>) {
    drop(Box::from_raw(handle));
}
#[no_mangle]
pub unsafe extern "C" fn nearo_clipboard_change(
    handle: *mut Mutex<Clipboard>,
    data: *const u8,
    len: usize,
    source: u8,
    stamp: i64,
    now: i64,
) -> bool {
    let bytes = if len == 0 {
        &[]
    } else {
        std::slice::from_raw_parts(data, len)
    };
    handle
        .as_ref()
        .and_then(|h| h.lock().ok())
        .is_some_and(|mut state| state.change(bytes, source, stamp, now))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reconnect_and_echo_keep_the_latest_clipboard() {
        let mut cache = Clipboard::default();
        assert!(cache.change(b"local", 0, 0, 100));
        assert!(!cache.change(b"stale", 2, 99, 200));
        assert!(cache.change(b"remote", 2, 101, 200));
        assert!(!cache.change(b"remote", 0, 0, 300));
        assert!(cache.change(b"new", 0, 0, 301));
        assert!(!cache.change(b"remote", 1, 0, 302));
    }
}
