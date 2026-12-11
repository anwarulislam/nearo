mod demo;
mod discovery;
// Shared phone host and web workspace for Nearo desktop apps.
mod gui;
#[cfg(target_os = "macos")]
mod mac_profile;
pub mod network;
mod photo_cache;
mod photos;
pub mod profile;
pub mod tls;
pub mod transfer;
mod web;
pub mod workspace;

pub use gui::run;

#[cfg(target_os = "macos")]
mod mac_control;

#[cfg(target_os = "macos")]
#[path = "mac_plugins.rs"]
mod platform_plugins;
#[cfg(not(target_os = "macos"))]
#[path = "portable_plugins.rs"]
mod platform_plugins;
mod plugins;

#[cfg(target_os = "macos")]
mod mac_update;

#[cfg(target_os = "macos")]
mod mac_drive;

mod commands;

#[cfg(target_os = "macos")]
mod mac_calls;

#[cfg(target_os = "macos")]
mod mac_call_ui;
#[cfg(target_os = "macos")]
mod mac_notices;

mod adb;
mod phone_fs;

#[cfg(target_os = "macos")]
mod mac_system;
