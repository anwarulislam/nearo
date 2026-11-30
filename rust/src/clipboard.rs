use nearo_core::Clipboard;
use std::sync::Mutex;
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
