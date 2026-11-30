mod discovery;
// Shared phone host and web workspace for Nearo desktop apps.
mod gui;
#[cfg(target_os = "macos")]
mod mac_profile;
pub mod network;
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
mod mac_plugins;

#[cfg(target_os = "macos")]
mod mac_update;

#[cfg(target_os = "macos")]
mod mac_drive;

mod commands;

#[cfg(target_os = "macos")]
mod mac_calls;
