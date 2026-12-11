//! macOS login, permissions and the optional disconnect lock.
use crate::{profile::Result, workspace::Shared};
use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::CString,
    net::IpAddr,
    time::{Duration, Instant},
};
use uuid::Uuid;

extern "C" {
    fn nearo_login_item(value: i32) -> i32;
    fn nearo_request_permission(kind: i32);
    fn nearo_ax_trusted() -> bool;
    fn nearo_finder_enabled() -> bool;
    fn nearo_finder_settings();
    fn nearo_notification_status() -> i32;
}
pub fn notification_status() -> &'static str {
    match unsafe { nearo_notification_status() } {
        1 => "denied",
        2..=4 => "allowed",
        _ => "needed",
    }
}
pub fn finder_enabled() -> bool {
    unsafe { nearo_finder_enabled() }
}
pub fn login() -> bool {
    unsafe { nearo_login_item(-1) == 1 }
}
pub fn accessibility() -> bool {
    unsafe { nearo_ax_trusted() }
}
pub fn set_login(enabled: bool) -> Result<()> {
    if unsafe { nearo_login_item(i32::from(enabled)) } < 0 {
        return Err(
            "macOS could not change Open at Login. Check System Settings → General → Login Items."
                .into(),
        );
    }
    Ok(())
}
pub fn permission(key: &str) -> Result<()> {
    let kind = match key {
        "accessibilityPermission" => 1,
        "notificationsPermission" => 2,
        "finderPermission" => {
            unsafe { nearo_finder_settings() };
            return Ok(());
        }
        _ => return Err("Unknown permission".into()),
    };
    unsafe {
        nearo_request_permission(kind);
    }
    Ok(())
}
fn lock_screen() {
    let binary =
        CString::new("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login")
            .unwrap();
    unsafe {
        let lib = libc::dlopen(binary.as_ptr(), libc::RTLD_LAZY);
        if lib.is_null() {
            return;
        }
        let symbol = libc::dlsym(lib, c"SACLockScreenImmediate".as_ptr());
        if !symbol.is_null() {
            let lock: unsafe extern "C" fn() = std::mem::transmute(symbol);
            lock();
        }
        libc::dlclose(lib);
    }
}
pub async fn monitor(state: Shared) {
    let mut online: BTreeMap<String, Uuid> = BTreeMap::new();
    let mut pending: BTreeMap<String, (Uuid, Instant)> = BTreeMap::new();
    let mut interfaces = BTreeSet::new();
    let mut network_changed = Instant::now();
    loop {
        tokio::time::sleep(Duration::from_secs(2)).await;
        let ws = state.lock().unwrap();
        if !ws.profile.prefs.away_lock {
            pending.clear();
            online.clear();
            continue;
        }
        let current: BTreeSet<IpAddr> = if_addrs::get_if_addrs()
            .unwrap_or_default()
            .iter()
            .filter(|i| !i.is_loopback())
            .map(|i| i.ip())
            .collect();
        if current != interfaces {
            interfaces = current;
            network_changed = Instant::now();
            pending.clear();
        }
        let next: BTreeMap<_, _> = ws
            .live
            .iter()
            .filter(|(id, s)| ws.session_matches(id, s.generation))
            .map(|(id, s)| (id.clone(), s.tx.epoch))
            .collect();
        for (id, g) in &online {
            if !next.contains_key(id)
                && ws.profile.prefs.paired.contains_key(id)
                && network_changed.elapsed() >= Duration::from_secs(5)
                && !interfaces.is_empty()
            {
                pending.insert(id.clone(), (*g, Instant::now()));
            }
        }
        online = next;
        pending
            .retain(|id, _| !online.contains_key(id) && ws.profile.prefs.paired.contains_key(id));
        if pending
            .values()
            .any(|(_, since)| since.elapsed() >= Duration::from_secs(30))
        {
            pending.clear();
            drop(ws);
            lock_screen();
        }
    }
}
