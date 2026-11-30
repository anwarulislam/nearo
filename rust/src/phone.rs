use nearo_core::{
    phone::{discovery_socket, perform},
    sms::History,
};
use std::{
    ffi::{c_char, c_void, CStr},
    os::fd::IntoRawFd,
    sync::Mutex,
};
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
    discovery_socket(port, udp, loopback).map_or(-1, IntoRawFd::into_raw_fd)
}
