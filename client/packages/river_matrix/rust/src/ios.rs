//! Native iOS previews without starting Flutter. SDK requests and token
//! rotation are serialized across the app and notification extension.
use crate::core::connection::MatrixCore;
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{ffi::{CStr, CString, c_char}, fs::{File, TryLockError}, sync::{OnceLock}, time::{Duration, Instant}};

type Load = unsafe extern "C" fn(*const c_char, *mut u8, usize) -> isize;
type Save = unsafe extern "C" fn(*const c_char, *const c_char) -> bool;
static CALLBACKS: OnceLock<(Load, Save)> = OnceLock::new();
#[unsafe(no_mangle)]
pub extern "C" fn river_ios_set_callbacks(load: Load, save: Save) {
    let _ = CALLBACKS.set((load, save));
}

pub(crate) fn configuration(store: &str) -> Result<Option<Value>> {
    let Some((load, _)) = CALLBACKS.get() else { return Ok(None) };
    let store = CString::new(store)?;
    let mut bytes = vec![0; 128 * 1024];
    let size = unsafe { load(store.as_ptr(), bytes.as_mut_ptr(), bytes.len()) };
    if size == 0 { return Ok(None) }
    ensure!(size > 0 && size as usize <= bytes.len(), "Notification session unavailable");
    Ok(Some(serde_json::from_slice(&bytes[..size as usize])?))
}

pub(crate) fn save(store: &str, session: &str) -> Result<()> {
    let Some((_, save)) = CALLBACKS.get() else { return Ok(()) };
    let store = CString::new(store)?;
    let session = CString::new(session)?;
    ensure!(unsafe { save(store.as_ptr(), session.as_ptr()) }, "Unable to save notification session");
    Ok(())
}

pub(crate) async fn lock(store: &str) -> Result<File> {
    let file = File::options().read(true).write(true).create(true).truncate(false)
        .open(format!("{store}/notification.lock"))?;
    let start = Instant::now();
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(file),
            Err(TryLockError::WouldBlock) if start.elapsed() < Duration::from_secs(8) =>
                tokio::time::sleep(Duration::from_millis(25)).await,
            Err(error) => return Err(anyhow::anyhow!("Matrix device busy: {error}")),
        }
    }
}

pub(crate) async fn open(config: &Value) -> Result<MatrixCore> {
    let text = |key| config[key].as_str().context("Invalid notification session");
    MatrixCore::open(text("homeserver")?.into(), text("user_id")?.into(),
        text("store")?.into(), text("store_key")?.into(),
        config["session"].as_str().map(str::to_owned)).await
}

#[cfg(target_os = "ios")]
pub(crate) struct Operation {
    pub(crate) core: std::sync::Arc<MatrixCore>,
    pub(crate) _lock: Option<File>,
}
#[cfg(target_os = "ios")]
impl std::ops::Deref for Operation {
    type Target = MatrixCore;
    fn deref(&self) -> &Self::Target { &self.core }
}

async fn notification(ticket: &Value) -> Result<Value> {
    let store = ticket["store"].as_str().context("Missing store")?;
    let _lock = lock(store).await?;
    let config = configuration(store)?.context("Missing notification session")?;
    ensure!(config["enabled"] == true, "Notification session disabled");
    ensure!(config["subject"].is_string() && config["subject"] == ticket["subject"], "Different notification account");
    ensure!(config["homeserver"] == "https://gravitas.cool", "Different notification server");
    let room = ticket["room_id"].as_str().context("Missing room")?;
    let event = ticket["event_id"].as_str().context("Missing event")?;
    let core = open(&config).await?;
    let work = async {
        for attempt in 0..3 {
            let preview: Value = serde_json::from_str(&core.notification(room, event).await?)?;
            if preview["needs_sync"] != true { return Ok(preview); }
            if attempt < 2 { core.sync().await?; }
        }
        Ok::<_, anyhow::Error>(json!({}))
    };
    let result = tokio::time::timeout(Duration::from_secs(20), work).await;
    // Save on errors too. A synchronous SDK callback saves every rotation
    // immediately, before another request can consume the new token.
    if let Ok(session) = core.credentials().await { save(store, &session)?; }
    core.close(false).await?;
    let current = configuration(store)?.context("Notification session unavailable")?;
    ensure!(current["enabled"] == true && current["subject"] == config["subject"] && current["generation"] == config["generation"], "Notification account changed");
    Ok(result??)
}

/// Runs on the NSE's background queue. Errors keep the generic alert and
/// never log credentials, ciphertext, keys or private message contents.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn river_ios_notification(ticket: *const c_char) -> *mut c_char {
    let result = std::panic::catch_unwind(|| {
        ensure!(!ticket.is_null(), "Missing notification");
        let ticket: Value = serde_json::from_slice(unsafe { CStr::from_ptr(ticket) }.to_bytes())?;
        static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
        let runtime = RUNTIME.get_or_init(|| tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2).enable_all().build().expect("Notification runtime"));
        runtime.block_on(async { tokio::time::timeout(Duration::from_secs(24), notification(&ticket)).await? })
    });
    let value = result.ok().and_then(Result::ok).unwrap_or_else(|| json!({}));
    CString::new(value.to_string()).unwrap().into_raw()
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn river_ios_string_free(value: *mut c_char) {
    if !value.is_null() { drop(unsafe { CString::from_raw(value) }); }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn request_lock_is_exclusive_and_released_on_cancellation() -> Result<()> {
        let path = std::env::temp_dir().join(format!("river-notification-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&path)?;
        let store = path.to_str().unwrap();
        let first = lock(store).await?;
        assert!(tokio::time::timeout(Duration::from_millis(75), lock(store)).await.is_err());
        drop(first);
        let second = tokio::time::timeout(Duration::from_secs(1), lock(store)).await??;
        drop(second);
        std::fs::remove_dir_all(path)?;
        Ok(())
    }
}
