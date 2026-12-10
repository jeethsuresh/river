//! Native iOS previews without starting Flutter. SDK requests and token
//! rotation are serialized across the app and notification extension.
use crate::core::connection::MatrixCore;
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{
    ffi::{CStr, CString, c_char},
    fs::{File, TryLockError},
    sync::OnceLock,
    time::{Duration, Instant},
};

type Load = unsafe extern "C" fn(*const c_char, *mut u8, usize) -> isize;
type Save = unsafe extern "C" fn(*const c_char, *const c_char) -> bool;
static CALLBACKS: OnceLock<(Load, Save)> = OnceLock::new();
#[unsafe(no_mangle)]
pub extern "C" fn river_ios_set_callbacks(load: Load, save: Save) {
    let _ = CALLBACKS.set((load, save));
}

pub(crate) fn configuration(store: &str) -> Result<Option<Value>> {
    let Some((load, _)) = CALLBACKS.get() else {
        return Ok(None);
    };
    let store = CString::new(store)?;
    let mut bytes = vec![0; 128 * 1024];
    let size = unsafe { load(store.as_ptr(), bytes.as_mut_ptr(), bytes.len()) };
    if size == 0 {
        return Ok(None);
    }
    ensure!(
        size > 0 && size as usize <= bytes.len(),
        "Notification session unavailable"
    );
    Ok(Some(serde_json::from_slice(&bytes[..size as usize])?))
}

pub(crate) fn save(store: &str, session: &str) -> Result<()> {
    let Some((_, save)) = CALLBACKS.get() else {
        return Ok(());
    };
    let store = CString::new(store)?;
    let session = CString::new(session)?;
    ensure!(
        unsafe { save(store.as_ptr(), session.as_ptr()) },
        "Unable to save notification session"
    );
    Ok(())
}

pub(crate) async fn lock(store: &str) -> Result<File> {
    let file = File::options()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(format!("{store}/notification.lock"))?;
    let start = Instant::now();
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(file),
            Err(TryLockError::WouldBlock) if start.elapsed() < Duration::from_secs(8) => {
                tokio::time::sleep(Duration::from_millis(25)).await
            }
            Err(error) => return Err(anyhow::anyhow!("Matrix device busy: {error}")),
        }
    }
}

// Concurrent requests in the foreground share one process lease. Large media
// requests must not block the app's ordinary sync, sends or credential reads.
#[cfg(any(target_os = "ios", test))]
pub(crate) async fn shared_lock(store: &str) -> Result<std::sync::Arc<File>> {
    static LEASES: tokio::sync::Mutex<
        Option<std::collections::HashMap<String, std::sync::Weak<File>>>,
    > = tokio::sync::Mutex::const_new(None);
    let mut leases = LEASES.lock().await;
    let leases = leases.get_or_insert_with(Default::default);
    if let Some(file) = leases.get(store).and_then(std::sync::Weak::upgrade) {
        return Ok(file);
    }
    let file = std::sync::Arc::new(lock(store).await?);
    leases.retain(|_, lease| lease.strong_count() > 0);
    leases.insert(store.to_owned(), std::sync::Arc::downgrade(&file));
    Ok(file)
}
#[cfg(any(target_os = "ios", test))]
pub(crate) static RELOAD: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

pub(crate) async fn open(config: &Value) -> Result<MatrixCore> {
    let text = |key| config[key].as_str().context("Invalid notification session");
    MatrixCore::open(
        text("homeserver")?.into(),
        text("user_id")?.into(),
        text("store")?.into(),
        text("store_key")?.into(),
        config["session"].as_str().map(str::to_owned),
    )
    .await
}

#[cfg(any(target_os = "ios", test))]
pub(crate) struct Operation {
    pub(crate) core: std::sync::Arc<MatrixCore>,
    pub(crate) _lock: Option<std::sync::Arc<File>>,
}
#[cfg(any(target_os = "ios", test))]
impl std::ops::Deref for Operation {
    type Target = MatrixCore;
    fn deref(&self) -> &Self::Target {
        &self.core
    }
}

pub(crate) async fn notification(ticket: &Value) -> Result<Value> {
    let store = ticket["store"].as_str().context("Missing store")?;
    let _lock = lock(store).await?;
    let config = configuration(store)?.context("Missing notification session")?;
    ensure!(config["enabled"] == true, "Notification session disabled");
    ensure!(
        config["subject"].is_string() && config["subject"] == ticket["subject"],
        "Different notification account"
    );
    ensure!(
        config["generation"].is_string() && config["generation"] == ticket["generation"],
        "Notification account changed"
    );
    let permitted = config["homeserver"] == "https://gravitas.cool";
    #[cfg(test)]
    let permitted = permitted
        || (config["homeserver"] == "https://native.test:8448"
            && std::env::var("MATRIX_TEST_HOMESERVER").as_deref()
                == Ok("https://native.test:8448"));
    ensure!(permitted, "Different notification server");
    let room = ticket["room_id"].as_str().context("Missing room")?;
    let event = ticket["event_id"].as_str().context("Missing event")?;
    let core = open(&config).await?;
    let work = async {
        for attempt in 0..3 {
            let preview: Value = serde_json::from_str(&core.notification(room, event).await?)?;
            if preview["needs_sync"] != true {
                return Ok(preview);
            }
            if attempt < 2 {
                core.sync().await?;
            }
        }
        Ok::<_, anyhow::Error>(json!({}))
    };
    let result = tokio::time::timeout(Duration::from_secs(20), work).await;
    // Save on errors too. A synchronous SDK callback saves every rotation
    // immediately, before another request can consume the new token.
    if let Ok(session) = core.credentials().await {
        save(store, &session)?;
    }
    core.close(false).await?;
    let current = configuration(store)?.context("Notification session unavailable")?;
    ensure!(
        current["enabled"] == true
            && current["subject"] == config["subject"]
            && current["generation"] == config["generation"],
        "Notification account changed"
    );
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
        let runtime = RUNTIME.get_or_init(|| {
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .expect("Notification runtime")
        });
        runtime.block_on(async {
            tokio::time::timeout(Duration::from_secs(24), notification(&ticket)).await?
        })
    });
    let value = result
        .ok()
        .and_then(Result::ok)
        .unwrap_or_else(|| json!({}));
    CString::new(value.to_string()).unwrap().into_raw()
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn river_ios_string_free(value: *mut c_char) {
    if !value.is_null() {
        drop(unsafe { CString::from_raw(value) });
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    static SESSIONS: std::sync::LazyLock<
        std::sync::Mutex<std::collections::HashMap<String, Value>>,
    > = std::sync::LazyLock::new(Default::default);
    unsafe extern "C" fn load(store: *const c_char, output: *mut u8, capacity: usize) -> isize {
        let store = unsafe { CStr::from_ptr(store) }.to_str().unwrap();
        let sessions = SESSIONS.lock().unwrap();
        let Some(config) = sessions.get(store) else {
            return 0;
        };
        let data = config.to_string();
        if data.len() > capacity {
            return -1;
        }
        unsafe {
            std::ptr::copy_nonoverlapping(data.as_ptr(), output, data.len());
        }
        data.len() as isize
    }
    unsafe extern "C" fn save_session(store: *const c_char, session: *const c_char) -> bool {
        let store = unsafe { CStr::from_ptr(store) }.to_str().unwrap();
        let session = unsafe { CStr::from_ptr(session) }.to_str().unwrap();
        let mut sessions = SESSIONS.lock().unwrap();
        let Some(config) = sessions.get_mut(store) else {
            return false;
        };
        config["session"] = json!(session);
        true
    }
    pub(crate) fn install(config: Value) {
        river_ios_set_callbacks(load, save_session);
        SESSIONS
            .lock()
            .unwrap()
            .insert(config["store"].as_str().unwrap().to_owned(), config);
    }
    #[tokio::test]
    async fn wrong_subject_and_disabled_session_never_open_a_device() -> Result<()> {
        let path = std::env::temp_dir().join(format!("river-isolation-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&path)?;
        let store = path.to_str().unwrap();
        install(json!({"store":store,"subject":"alice","enabled":true}));
        let ticket =
            json!({"store":store,"subject":"bob","room_id":"!room:test","event_id":"$event"});
        assert!(
            notification(&ticket)
                .await
                .unwrap_err()
                .to_string()
                .contains("Different notification account")
        );
        install(json!({"store":store,"subject":"bob","enabled":false}));
        assert!(
            notification(&ticket)
                .await
                .unwrap_err()
                .to_string()
                .contains("disabled")
        );
        install(json!({"store":store,"subject":"bob","enabled":true,"generation":"new"}));
        let mut stale = ticket;
        stale["generation"] = json!("previous");
        assert!(
            notification(&stale)
                .await
                .unwrap_err()
                .to_string()
                .contains("account changed")
        );
        std::fs::remove_dir_all(path)?;
        Ok(())
    }
    #[test]
    fn unrelated_homeservers_keep_their_existing_session_storage() -> Result<()> {
        let path =
            std::env::temp_dir().join(format!("river-custom-server-{}", uuid::Uuid::new_v4()));
        {
            // Shut down SDK tasks that can retain open SQLite handles.
            let runtime = tokio::runtime::Runtime::new()?;
            runtime.block_on(async {
                let core = MatrixCore::open(
                    "https://127.0.0.1:9".into(),
                    "@alice:custom.test".into(),
                    path.to_str().unwrap().into(),
                    "isolated-custom-server-passphrase-long-enough".into(),
                    None,
                )
                .await?;
                assert!(core.ios_store.is_none());
                core.close(false).await
            })?;
        }
        std::fs::remove_dir_all(path)?;
        Ok(())
    }
    #[tokio::test]
    async fn foreground_requests_share_a_lease_while_the_extension_waits() -> Result<()> {
        let path = std::env::temp_dir().join(format!("river-concurrent-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&path)?;
        let store = path.to_str().unwrap();
        let first = shared_lock(store).await?;
        let second = tokio::time::timeout(Duration::from_millis(100), shared_lock(store)).await??;
        assert!(std::sync::Arc::ptr_eq(&first, &second));
        assert!(
            tokio::time::timeout(Duration::from_millis(75), lock(store))
                .await
                .is_err()
        );
        drop(first);
        drop(second);
        drop(tokio::time::timeout(Duration::from_secs(1), lock(store)).await??);
        std::fs::remove_dir_all(path)?;
        Ok(())
    }
    #[tokio::test]
    async fn request_lock_is_exclusive_and_released_on_cancellation() -> Result<()> {
        let path =
            std::env::temp_dir().join(format!("river-notification-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&path)?;
        let store = path.to_str().unwrap();
        let first = lock(store).await?;
        assert!(
            tokio::time::timeout(Duration::from_millis(75), lock(store))
                .await
                .is_err()
        );
        drop(first);
        let second = tokio::time::timeout(Duration::from_secs(1), lock(store)).await??;
        drop(second);
        std::fs::remove_dir_all(path)?;
        Ok(())
    }
}
