#[cfg(target_os = "android")]
mod android;
pub mod api;
mod core;
mod frb_generated;

#[cfg(not(target_family = "wasm"))]
mod ios;
