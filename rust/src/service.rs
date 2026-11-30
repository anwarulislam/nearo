use crate::control::{
    configure, read_frame, write_frame, Endpoint, Result, REPLY_LIMIT, REQUEST_LIMIT,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use std::ffi::{c_char, CStr, CString};
use std::fs;
use std::io::BufReader;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};

type Handler = extern "C" fn(*const u8, usize, *mut Request);
struct Permit(Arc<AtomicUsize>);
impl Drop for Permit {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}
pub struct Request {
    socket: UnixStream,
    _permit: Permit,
}

pub struct Server {
    stop: Arc<AtomicBool>,
    path: PathBuf,
    worker: JoinHandle<()>,
}

fn serve(endpoint: Endpoint, handler: Handler) -> Result<Server> {
    let lock = endpoint.claim()?;
    let path = endpoint.path();
    match fs::remove_file(&path) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
        _ => {}
    }
    let listener = UnixListener::bind(&path)?;
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600))?;
    let stop = Arc::new(AtomicBool::new(false));
    let stopping = stop.clone();
    let socket_path = path.clone();
    let worker = thread::Builder::new()
        .name("nearo-control".into())
        .spawn(move || {
            let active = Arc::new(AtomicUsize::new(0));
            for incoming in listener.incoming() {
                if stopping.load(Ordering::Acquire) {
                    break;
                }
                let socket = match incoming {
                    Ok(socket) => socket,
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                    Err(_) => break,
                };
                if active.fetch_add(1, Ordering::AcqRel) >= 16 {
                    active.fetch_sub(1, Ordering::AcqRel);
                    continue;
                }
                let mut request = Box::new(Request {
                    socket,
                    _permit: Permit(active.clone()),
                });
                let _ = thread::Builder::new()
                    .name("nearo-request".into())
                    .spawn(move || {
                        if configure(&request.socket, 5).is_err() {
                            return;
                        }
                        match read_frame(&mut BufReader::new(&request.socket), REQUEST_LIMIT) {
                            Ok(frame) => {
                                handler(frame.as_ptr(), frame.len(), Box::into_raw(request))
                            }
                            Err(e) => {
                                let _ = write_frame(
                                    &mut request.socket,
                                    &json!({"error":e.to_string()}),
                                    REPLY_LIMIT,
                                );
                            }
                        }
                    });
            }
            drop(listener);
            let _ = fs::remove_file(socket_path);
            drop(lock);
        })?;
    Ok(Server { stop, path, worker })
}

// The host copies the request bytes during the callback and completes the owned
// request exactly once. It can keep the ticket across a native async operation.
#[no_mangle]
pub unsafe extern "C" fn nearo_service_start(
    profile: *const c_char,
    handler: Handler,
    error: *mut *mut c_char,
) -> *mut Server {
    let result = CStr::from_ptr(profile)
        .to_str()
        .map_err(Into::into)
        .and_then(Endpoint::new)
        .and_then(|endpoint| serve(endpoint, handler));
    match result {
        Ok(server) => Box::into_raw(Box::new(server)),
        Err(e) => {
            *error = CString::new(e.to_string()).unwrap_or_default().into_raw();
            std::ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn nearo_free_error(error: *mut c_char) {
    drop(CString::from_raw(error));
}

#[no_mangle]
pub unsafe extern "C" fn nearo_service_stop(server: *mut Server) {
    let server = Box::from_raw(server);
    server.stop.store(true, Ordering::Release);
    let _ = UnixStream::connect(&server.path);
    let _ = server.worker.join();
}

#[no_mangle]
pub unsafe extern "C" fn nearo_service_reply(
    ticket: *mut Request,
    metadata: *const u8,
    length: usize,
    content: *const u8,
    count: usize,
) {
    let mut request = Box::from_raw(ticket);
    let mut reply: Value = serde_json::from_slice(std::slice::from_raw_parts(metadata, length))
        .unwrap_or_else(|_| json!({"error":"Could not encode the service reply."}));
    if content.is_null() {
        let _ = write_frame(&mut request.socket, &reply, REPLY_LIMIT);
        return;
    }
    let bytes = std::slice::from_raw_parts(content, count);
    const CHUNK: usize = 4 << 20;
    let mut start = 0;
    loop {
        let end = (start + CHUNK).min(bytes.len());
        reply["content"] = STANDARD.encode(&bytes[start..end]).into();
        if end < count {
            reply["nextOffset"] = end.into();
        }
        if write_frame(&mut request.socket, &reply, REPLY_LIMIT).is_err() || end == count {
            break;
        }
        start = end;
        reply = json!({});
    }
}
