#[cfg(all(test, not(target_family = "wasm")))]
mod avatar_test;
pub(crate) mod connection;
mod conversation;
#[cfg(all(test, not(target_family = "wasm")))]
mod credential_refresh_test;
#[cfg(all(test, not(target_family = "wasm")))]
mod interop;
mod local;
mod media;
mod notification;
mod recipients;
mod repair;
mod reset;
mod security;
#[cfg(all(test, not(target_family = "wasm")))]
mod sync_recovery_test;
mod timeline;
mod upgrades;
