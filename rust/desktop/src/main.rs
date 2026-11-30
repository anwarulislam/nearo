#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]
fn main() -> nearo_host::profile::Result<()> {
    nearo_host::run()
}
