//! Review changed identities before the SDK shares any new room keys.
//! The SDK's pin is account-wide. Keep acknowledgements local to a room so
//! accepting a change in one chat never suppresses a warning in another.
use std::collections::BTreeMap;

use anyhow::{Context, Result, ensure};
use futures_util::{StreamExt, TryStreamExt, stream};
use matrix_sdk::{Room, RoomMemberships, ruma::OwnedUserId};
use matrix_sdk_crypto::RoomIdentityProvider;
use serde_json::{Value, json};

use super::connection::{ENCRYPTION_UNAVAILABLE, MatrixCore, sdk_error};

type Identities = BTreeMap<OwnedUserId, String>;

impl MatrixCore {
    async fn reviewed(&self, room: &Room) -> Result<Identities> {
        let record: Value = serde_json::from_str(
            &self
                .local_data(&json!({"scope":"identity", "room":room.room_id()}), false)
                .await?,
        )?;
        Ok(
            serde_json::from_value::<Option<Identities>>(record["value"].clone())?
                .unwrap_or_default(),
        )
    }

    pub(super) async fn acknowledge_identities(&self, data: &Value) -> Result<String> {
        let _gate = self.crypto_access()?;
        let room = self.writable_room(data["room"].as_str().context("Missing room")?)?;
        let changes: Identities = serde_json::from_value(data["identity_changes"].clone())?;
        ensure!(!changes.is_empty(), "Missing identity change");
        let mut reviewed = self.reviewed(&room).await?;
        for (user, key) in changes {
            let identity = room
                .user_identity(&user)
                .await
                .and_then(|i| i.other())
                .context("The encryption identity is no longer available.")?;
            ensure!(
                identity.identity_needs_user_approval()
                    && !identity.has_verification_violation()
                    && identity
                        .master_key()
                        .get_first_key()
                        .is_some_and(|k| k.to_base64() == key),
                "The encryption identity changed again. Review it before sending."
            );
            reviewed.insert(user, key);
        }
        // Even a single-device reset can retain exactly the same device ID.
        // Start a fresh session in this room before accepting the new identity.
        room.discard_room_key().await.map_err(sdk_error)?;
        self.local_data(
            &json!({"scope":"identity", "room":room.room_id(), "value":reviewed}),
            true,
        )
        .await
    }

    async fn recipient(
        &self,
        room: &Room,
        user: OwnedUserId,
    ) -> Result<(Option<String>, Option<(OwnedUserId, String)>)> {
        let encryption = self.client.encryption();
        // The device list in a restored store or a pending sync can predate
        // a reset. Refresh before checking the identity, not after sending.
        let Some(identity) = encryption
            .request_user_identity(&user)
            .await
            .map_err(sdk_error)?
        else {
            return Ok((None, None));
        };
        let devices = encryption
            .get_user_devices(&user)
            .await
            .map_err(sdk_error)?;
        let eligible = devices
            .devices()
            .any(|d| d.is_cross_signed_by_owner() && !d.is_blacklisted());
        let other = room
            .user_identity(&user)
            .await
            .and_then(|i| i.other())
            .context("Unable to check encryption identity.")?;
        ensure!(
            !other.has_verification_violation(),
            "{user} changed a previously verified identity. Verify them again before sending."
        );
        let key = identity
            .master_key()
            .get_first_key()
            .context("Missing master key")?
            .to_base64();
        ensure!(
            other
                .master_key()
                .get_first_key()
                .is_some_and(|k| k.to_base64() == key),
            "Encryption keys changed. Check the conversation and try again."
        );
        Ok((
            eligible.then(|| key.clone()),
            other.identity_needs_user_approval().then_some((user, key)),
        ))
    }

    // Recovery addresses one specific member. Apply the same per-room
    // approval policy without prompting or accepting an identity change.
    pub(super) async fn recovery_peer_key(
        &self,
        room: &Room,
        user: &OwnedUserId,
    ) -> Result<String> {
        let (eligible, changed) = self.recipient(room, user.clone()).await?;
        if let Some((_, key)) = changed {
            ensure!(
                self.reviewed(room).await?.get(user) == Some(&key),
                "Review the new identity in this conversation first"
            );
        }
        eligible.context("No signed recipient device")
    }

    pub(super) async fn review_recipients(&self, room: &Room) -> Result<Option<String>> {
        if !room.encryption_state().is_encrypted() {
            return Ok(None);
        }
        // Our other devices are recipients too. The local signature list can
        // lag a QR confirmation or a revocation, even in a room with only us.
        let encryption = self.client.encryption();
        encryption
            .request_user_identity(&self.own_user)
            .await
            .map_err(sdk_error)?;
        let own = encryption.get_own_device().await.map_err(sdk_error)?;
        if !own.is_some_and(|d| d.is_verified() && d.is_cross_signed_by_owner()) {
            return Ok(Some(ENCRYPTION_UNAVAILABLE.into()));
        }
        let users = room
            .members(RoomMemberships::ACTIVE)
            .await
            .map_err(sdk_error)?
            .into_iter()
            .map(|m| m.user_id().to_owned())
            .filter(|u| u != &self.own_user);
        let results: Vec<_> = stream::iter(users)
            .map(|user| self.recipient(room, user))
            .buffered(4)
            .try_collect()
            .await?;
        if !results.is_empty() && !results.iter().any(|r| r.0.is_some()) {
            return Ok(Some(
                json!({"encryption_unavailable":true,"no_verified_recipient":true}).to_string(),
            ));
        }
        let mut changes: Identities = results.into_iter().filter_map(|r| r.1).collect();
        if !changes.is_empty() {
            let reviewed = self.reviewed(room).await?;
            changes.retain(|user, key| reviewed.get(user) != Some(key));
            if !changes.is_empty() {
                return Ok(Some(json!({"identity_changes":changes}).to_string()));
            }
        }
        self.active()?;
        Ok(None)
    }
}
