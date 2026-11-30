//! Platform-independent phone protocol and synchronization used by Nearo hosts.
#![forbid(unsafe_code)]
pub mod calls;
mod clipboard;
pub use clipboard::Clipboard;
pub mod contacts;
pub mod notifications;
pub mod phone;
pub mod protocol;
pub mod sms;
pub mod theme;
