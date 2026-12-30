//! Explicit account-wide reset. Only the current Matrix session survives.
//! Never put the password or recovery key in diagnostics, sync data or the relay.
use anyhow::{Context, Result, bail, ensure};
use matrix_sdk::{
    encryption::CrossSigningResetAuthType,
    ruma::{OwnedDeviceId, api::client::uiaa::AuthData},
};
use serde_json::{Value, json};

use super::connection::{MatrixCore, sdk_error};

const INTERRUPTED: &str = "Reset interrupted. Other devices may have been signed out or recovery changed. Stay signed in and retry the reset.";

impl MatrixCore {
    async fn other_devices(&self) -> Result<Vec<OwnedDeviceId>> {
        let current = self.client.device_id().context("Missing Matrix device")?;
        let list = self.client.devices().await.map_err(sdk_error)?.devices;
        ensure!(
            list.iter().any(|d| d.device_id == current),
            "Reconnect this device first."
        );
        Ok(list
            .into_iter()
            .map(|d| d.device_id)
            .filter(|id| id != current)
            .collect())
    }

    fn reset_auth(&self, session: Option<&str>, password: &str) -> Result<AuthData> {
        Ok(serde_json::from_value(json!({
            "type": "m.login.password",
            "session": session.context("Gravitas password confirmation is unavailable.")?,
            "identifier": {"type":"m.id.user", "user":self.own_user},
            "password": password
        }))?)
    }

    pub(super) async fn reset_devices(&self, data: &Value) -> Result<String> {
        ensure!(
            !self.temporary,
            "Use a permanent device to reset encryption."
        );
        let _exclusive = self
            .crypto_gate
            .try_write()
            .context("Encryption is busy. Try again.")?;
        self.active()?;
        ensure!(
            data["user"] == self.own_user.as_str()
                && data["device"] == self.client.device_id().context("Missing device")?.as_str(),
            "This session changed. Check the account before resetting."
        );
        let password = data["password"]
            .as_str()
            .filter(|s| !s.is_empty())
            .context("Enter your Gravitas password.")?;
        let others = self.other_devices().await?;

        // Gravitas binds a one-use password challenge to the exact list (100
        // devices max). Authenticate even when this is the last device: an
        // empty deletion validates the password before any backup is touched.
        for batch in others
            .chunks(100)
            .chain(others.is_empty().then_some(&[][..]))
        {
            self.active()?;
            let challenge = self
                .client
                .delete_devices(batch, None)
                .await
                .err()
                .context("Gravitas did not ask for password confirmation. Check your devices.")?;
            let info = challenge
                .as_uiaa_response()
                .context("Could not confirm the device list. Check your connection.")?;
            let auth = self.reset_auth(info.session.as_deref(), password)?;
            if let Err(error) = self.client.delete_devices(batch, Some(auth)).await {
                if error.as_uiaa_response().is_some() {
                    bail!("Password confirmation failed. Check your Gravitas password.");
                }
                bail!(INTERRUPTED);
            }
        }
        let key = self
            .replace_identity(password)
            .await
            .map_err(|_| anyhow::anyhow!(INTERRUPTED))?;
        Ok(json!({"recovery_key":key}).to_string())
    }

    async fn replace_identity(&self, password: &str) -> Result<String> {
        self.active()?;
        ensure!(
            self.other_devices().await?.is_empty(),
            "Device list changed"
        );
        let encryption = self.client.encryption();
        let recovery = encryption.recovery();
        // The SDK deletes old backup versions, disables secret storage and
        // generates a new cross-signing identity bound to this device.
        if let Some(handle) = recovery.reset_identity().await.map_err(sdk_error)? {
            let CrossSigningResetAuthType::Uiaa(info) = handle.auth_type() else {
                bail!("Password authentication required");
            };
            let auth = self.reset_auth(info.session.as_deref(), password)?;
            handle.reset(Some(auth)).await.map_err(sdk_error)?;
        }
        self.active()?;
        self.verification_flows.lock().await.clear();
        *self.device_activity.lock().await = Default::default();
        for room in self.client.joined_rooms() {
            if room.encryption_state().is_encrypted() {
                room.discard_room_key().await.map_err(sdk_error)?;
            }
        }
        // Fetch server signatures, not the settings panel's activity filter.
        let status: Value = serde_json::from_str(&self.security().await?)?;
        ensure!(
            status["device_verified"] == true && status["has_private_identity"] == true,
            "Current device is not signed"
        );
        ensure!(
            self.other_devices().await?.is_empty(),
            "Device list changed"
        );
        recovery.enable().await.map_err(sdk_error)
    }
}
