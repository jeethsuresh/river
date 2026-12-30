//! Recover individual missed messages between owner-signed Matrix devices.
//! Requests and replies use SDK Olm to-device events. Neither is a room event
//! or an export of the Megolm session, which could unlock unrelated history.
use super::connection::{MatrixCore, sdk_error};
use anyhow::{Context, Result, ensure};
use matrix_sdk::{
    Client, Room, RoomState,
    deserialized_responses::{AlgorithmInfo, EncryptionInfo},
    event_handler::RawEvent,
    ruma::{
        EventId, OwnedDeviceId, OwnedEventId, OwnedRoomId, OwnedUserId, UserId,
        api::client::membership::get_member_events,
        events::{AnyToDeviceEvent, ToDeviceEventType},
        serde::Raw,
        time::Instant,
        to_device::DeviceIdOrAllDevices,
    },
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, VecDeque},
    sync::Arc,
    time::Duration,
};
use tokio::sync::Mutex;

const REQUEST: &str = "cool.gravitas.river.request_message.v1";
const RESPONSE: &str = "cool.gravitas.river.reencrypted_message.v1";
const BATCH: usize = 20;

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
struct Reference {
    room: OwnedRoomId,
    event: OwnedEventId,
    session: String,
    request: String,
    // Public cross-signing keys bind both sides of an outstanding request.
    // Signing in on another device keeps the identity. Resetting it does not.
    author_identity: String,
    requester_identity: String,
}

impl Reference {
    fn key(&self) -> String {
        record_key(self.room.as_str(), self.event.as_str())
    }
}

fn record_key(room: &str, event: &str) -> String {
    format!("river.repair.v1.{}:{room}{event}", room.len())
}

struct Incoming {
    sender: OwnedUserId,
    device: OwnedDeviceId,
    curve_key: String,
    reference: Reference,
    copy: Option<Value>,
}

type Inbox = Arc<Mutex<VecDeque<Incoming>>>;

#[derive(Default)]
pub(super) struct Repairs {
    inbox: Inbox,
    // Limit repeated work across syncs and double taps on this device.
    recent: Mutex<VecDeque<(String, Instant)>>,
    records: Mutex<()>,
}

impl Repairs {
    pub(super) fn listen(client: &Client) -> Self {
        let state = Self::default();
        let inbox = state.inbox.clone();
        client.add_event_handler(
            move |ev: AnyToDeviceEvent, raw: RawEvent, info: Option<EncryptionInfo>| {
                let inbox = inbox.clone();
                async move {
                    let kind = ev.event_type().to_string();
                    if !matches!(kind.as_str(), REQUEST | RESPONSE) || raw.get().len() > 128 * 1024
                    {
                        return;
                    }
                    let Some(info) = info else { return };
                    let AlgorithmInfo::OlmV1Curve25519AesSha2 {
                        curve25519_public_key_base64,
                    } = info.algorithm_info
                    else {
                        return;
                    };
                    let Some(device) = info.sender_device else {
                        return;
                    };
                    let Ok(raw) = serde_json::from_str::<Value>(raw.get()) else {
                        return;
                    };
                    if raw["sender"] != info.sender.as_str() {
                        return;
                    }
                    let Ok(reference) =
                        serde_json::from_value::<Reference>(raw["content"]["reference"].clone())
                    else {
                        return;
                    };
                    if reference.session.len() > 128
                        || reference.session.is_empty()
                        || uuid::Uuid::parse_str(&reference.request).is_err()
                    {
                        return;
                    }
                    let copy = (kind == RESPONSE).then(|| raw["content"]["copy"].clone());
                    let mut pending = inbox.lock().await;
                    if pending.len() < 128 {
                        pending.push_back(Incoming {
                            sender: info.sender,
                            device,
                            curve_key: curve25519_public_key_base64,
                            reference,
                            copy,
                        });
                    }
                }
            },
        );
        state
    }

    async fn allow(&self, key: String) -> Result<bool> {
        let mut recent = self.recent.lock().await;
        recent.retain(|(_, at)| at.elapsed() < Duration::from_secs(60));
        if recent.iter().any(|(k, _)| k == &key) {
            return Ok(false);
        }
        ensure!(recent.len() < 128, "Too many recovery requests");
        recent.push_back((key, Instant::now()));
        Ok(true)
    }
}

fn intact(event: &Value) -> bool {
    event["unsigned"].get("redacted_because").is_none() && event["removed"] != true
}

fn supported(copy: &Value) -> bool {
    matches!(copy["type"].as_str(), Some("m.room.message" | "m.sticker"))
        && copy["content"].is_object()
}

fn joined_event(event: &Value, user: &UserId) -> Option<String> {
    if event["type"] == "m.room.member"
        && event["state_key"] == user.as_str()
        && event["content"]["membership"] == "join"
        && intact(event)
    {
        event["event_id"].as_str().map(str::to_owned)
    } else {
        None
    }
}

impl MatrixCore {
    async fn send_private(
        &self,
        user: &UserId,
        devices: Vec<DeviceIdOrAllDevices>,
        kind: &str,
        content: Value,
    ) -> Result<()> {
        self.active()?;
        ensure!(!devices.is_empty(), "No eligible device");
        let count = devices.len();
        let failures = self
            .client
            .send_encrypted_to_device(
                &ToDeviceEventType::from(kind),
                BTreeMap::from([(user.to_owned(), devices)]),
                Raw::from_json_string(content.to_string())?,
            )
            .await
            .map_err(sdk_error)?;
        ensure!(
            failures.get(user).is_none_or(|failed| failed.len() < count),
            "No device received the encrypted request"
        );
        Ok(())
    }

    async fn local_recovery_identity(&self) -> Result<String> {
        self.active()?;
        let encryption = self.client.encryption();
        let identity = encryption
            .request_user_identity(&self.own_user)
            .await
            .map_err(sdk_error)?
            .context("Missing local identity")?;
        let device = encryption.get_own_device().await.map_err(sdk_error)?;
        ensure!(
            device.is_some_and(|d| d.is_verified()
                && d.is_cross_signed_by_owner()
                && !d.is_deleted()
                && !d.is_blacklisted()),
            "Verify this device before recovering messages"
        );
        ensure!(
            !identity.has_verification_violation(),
            "Local identity changed"
        );
        Ok(identity
            .master_key()
            .get_first_key()
            .context("Missing local master key")?
            .to_base64())
    }

    async fn recovery_identities(
        &self,
        room: &Room,
        peer: &OwnedUserId,
    ) -> Result<(String, String)> {
        let own = self.local_recovery_identity().await?;
        let other = if peer == &self.own_user {
            own.clone()
        } else {
            self.recovery_peer_key(room, peer).await?
        };
        Ok((own, other))
    }

    pub(super) async fn request_messages(&self, data: &Value) -> Result<String> {
        self.active()?;
        let events = data["events"].as_array().context("Missing event IDs")?;
        ensure!(
            !events.is_empty() && events.len() <= BATCH,
            "Invalid recovery batch"
        );
        let mut sent = 0;
        let mut pending = 0;
        for item in events {
            match Box::pin(self.request_one(item)).await {
                Ok(true) => sent += 1,
                Ok(false) => pending += 1,
                Err(_) => self.active()?,
            }
        }
        Ok(json!({"sent":sent, "pending":pending}).to_string())
    }

    async fn request_one(&self, item: &Value) -> Result<bool> {
        let _gate = self.crypto_access()?;
        let room = self.writable_room(item["room"].as_str().context("Missing room")?)?;
        ensure!(
            room.encryption_state().is_encrypted(),
            "Room is not encrypted"
        );
        let event = EventId::parse(item["event"].as_str().context("Missing event")?)?;
        // Re-fetch from Matrix. Never take a sender or a session from UI metadata.
        let source = room.event(&event, None).await.map_err(sdk_error)?;
        let raw: Value = serde_json::from_str(source.raw().json().get())?;
        ensure!(
            raw["event_id"] == event.as_str()
                && raw["type"] == "m.room.encrypted"
                && intact(&raw)
                && raw["content"]["algorithm"] == "m.megolm.v1.aes-sha2",
            "No missing message"
        );
        let sender = UserId::parse(raw["sender"].as_str().context("Missing sender")?)?;
        let (requester_identity, author_identity) =
            self.recovery_identities(&room, &sender).await?;
        let mut reference = Reference {
            requester_identity,
            author_identity,
            room: room.room_id().to_owned(),
            event,
            session: raw["content"]["session_id"]
                .as_str()
                .context("Missing session")?
                .to_owned(),
            request: uuid::Uuid::new_v4().to_string(),
        };
        let key = reference.key();
        let encryption = self.client.encryption();
        let devices = encryption
            .get_user_devices(&sender)
            .await
            .map_err(sdk_error)?;
        let targets = devices
            .devices()
            .filter(|d| {
                !d.is_deleted()
                    && !d.is_blacklisted()
                    && d.is_cross_signed_by_owner()
                    && !(sender == self.own_user && Some(d.device_id()) == self.client.device_id())
            })
            .map(|d| DeviceIdOrAllDevices::DeviceId(d.device_id().to_owned()))
            .collect::<Vec<_>>();
        ensure!(!targets.is_empty(), "Sender has no other active device");
        {
            let _lock = self.repairs.records.lock().await;
            let old = self.protected_record(&key, None).await?;
            if old["copy"].is_object() {
                return Ok(false);
            }
            // The original device may be offline. Retrying must not invalidate
            // a legitimate reply still waiting in its to-device queue.
            let same_parties = old["reference"]["author_identity"] == reference.author_identity
                && old["reference"]["requester_identity"] == reference.requester_identity;
            if same_parties && let Some(id) = old["reference"]["request"].as_str() {
                reference.request = id.to_owned();
                ensure!(
                    matches_request(&old, &reference, &sender),
                    "Original changed"
                );
            }
            if !self.repairs.allow(key.clone()).await? {
                return Ok(false);
            }
            if !same_parties {
                self.protected_record(&key, Some(&json!({"reference":reference, "sender":sender})))
                    .await?;
            }
        }
        if let Err(error) = self
            .send_private(&sender, targets, REQUEST, json!({"reference":reference}))
            .await
        {
            self.repairs.recent.lock().await.retain(|(k, _)| k != &key);
            return Err(error);
        }
        Ok(true)
    }

    pub(super) async fn process_repairs(&self) {
        // Do network operations after the SDK finishes processing the sync.
        // Never let a malformed or stale request break sync or trigger plaintext.
        let started = Instant::now();
        for _ in 0..BATCH {
            // Give ordinary sync (especially the iOS notification extension)
            // priority over a backlog. Leave unstarted work for the next poll.
            if started.elapsed() >= Duration::from_secs(2) {
                break;
            }
            let Some(incoming) = self.repairs.inbox.lock().await.pop_front() else {
                break;
            };
            let _ = matrix_sdk_common::timeout::timeout(
                Box::pin(self.process_one(incoming)),
                Duration::from_secs(10),
            )
            .await;
        }
    }

    async fn process_one(&self, incoming: Incoming) -> Result<()> {
        let Incoming {
            sender,
            device,
            curve_key,
            reference,
            copy,
        } = incoming;
        let _gate = self.crypto_access()?;
        let room = self.writable_room(reference.room.as_str())?;
        ensure!(room.encryption_state().is_encrypted(), "Not encrypted");
        let key = reference.key();
        if copy.is_some() {
            let record = self.protected_record(&key, None).await?;
            ensure!(
                matches_request(&record, &reference, &sender),
                "Unsolicited response"
            );
        } else {
            ensure!(
                self.repairs
                    .allow(format!("{sender}/{device}/{key}"))
                    .await?,
                "Repeated request"
            );
        }
        let encryption = self.client.encryption();
        let (own, other) = self.recovery_identities(&room, &sender).await?;
        let (requester, author) = if copy.is_some() {
            (own, other)
        } else {
            (other, own)
        };
        ensure!(
            reference.requester_identity == requester && reference.author_identity == author,
            "Identity changed since the request"
        );
        let peer = encryption
            .get_device(&sender, &device)
            .await
            .map_err(sdk_error)?
            .context("Device removed")?;
        ensure!(
            !peer.is_deleted()
                && !peer.is_blacklisted()
                && peer
                    .curve25519_key()
                    .is_some_and(|k| k.to_base64() == curve_key)
                && peer.is_cross_signed_by_owner(),
            "Unapproved device"
        );

        if let Some(copy) = copy {
            ensure!(supported(&copy), "Unsupported copy");
            let _lock = self.repairs.records.lock().await;
            let mut record = self.protected_record(&key, None).await?;
            ensure!(
                matches_request(&record, &reference, &sender),
                "Request superseded"
            );
            record["copy"] = copy;
            self.protected_record(&key, Some(&record)).await?;
            return Ok(());
        }

        // limit=0 returns state at the message. Require the same join event
        // now: a later join, leave/rejoin or lost membership is not enough.
        let context = room
            .event_with_context(&reference.event, false, 0u32.into(), None)
            .await
            .map_err(sdk_error)?;
        let event = context.event.context("Original unavailable")?;
        let info = event
            .encryption_info()
            .context("Original could not be decrypted")?;
        let original: Value = serde_json::from_str(event.raw().json().get())?;
        ensure!(
            info.sender == self.own_user
                && info.session_id() == Some(reference.session.as_str())
                && original["event_id"] == reference.event.as_str()
                && original["sender"] == self.own_user.as_str()
                && supported(&original)
                && intact(&original),
            "Not our original message"
        );
        let then = context
            .state
            .iter()
            .filter_map(|e| serde_json::from_str::<Value>(e.json().get()).ok())
            .find_map(|e| joined_event(&e, &sender))
            .context("Not a member at send time")?;
        let members = self
            .client
            .send(get_member_events::v3::Request::new(reference.room.clone()))
            .await
            .map_err(sdk_error)?;
        let mut still_joined = false;
        let mut eligible = false;
        for member in members.chunk {
            if let Ok(m) = serde_json::from_str::<Value>(member.json().get()) {
                still_joined |= joined_event(&m, &self.own_user).is_some();
                eligible |= joined_event(&m, &sender).as_ref() == Some(&then);
            }
        }
        ensure!(still_joined && eligible, "Membership changed");
        self.writable_room(reference.room.as_str())?;
        let copy = json!({"type":original["type"], "content":original["content"]});
        self.send_private(
            &sender,
            vec![DeviceIdOrAllDevices::DeviceId(device)],
            RESPONSE,
            json!({"reference":reference, "copy":copy}),
        )
        .await
    }

    pub(super) async fn repaired_event(&self, room: &Room, raw: &Value) -> Option<Value> {
        if room.state() != RoomState::Joined || raw["type"] != "m.room.encrypted" || !intact(raw) {
            return None;
        }
        let key = record_key(room.room_id().as_str(), raw["event_id"].as_str()?);
        let record = self.protected_record(&key, None).await.ok()?;
        restore(&record, room.room_id().as_str(), raw)
    }

    pub(super) async fn apply_repairs(&self, room: &Room, events: &mut [Value]) {
        for event in events {
            if let Some(repaired) = self.repaired_event(room, event).await {
                *event = repaired;
            }
        }
    }
}

fn matches_request(record: &Value, reference: &Reference, sender: &UserId) -> bool {
    record["sender"] == sender.as_str()
        && record["copy"].is_null()
        && record["reference"] == json!(reference)
}

fn restore(record: &Value, room: &str, event: &Value) -> Option<Value> {
    let reference = &record["reference"];
    let copy = &record["copy"];
    if !supported(copy)
        || !intact(event)
        || event["type"] != "m.room.encrypted"
        || reference["room"] != room
        || reference["event"] != event["event_id"]
        || record["sender"] != event["sender"]
        || reference["session"] != event["content"]["session_id"]
    {
        return None;
    }
    let mut restored = event.clone();
    restored["type"] = copy["type"].clone();
    restored["content"] = copy["content"].clone();
    restored["room_id"] = json!(room);
    restored["river_encrypted"] = json!(true);
    restored["river_recovered"] = json!(true);
    Some(restored)
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::user_id;

    #[test]
    fn requests_require_a_continuous_join() {
        let peer = user_id!("@alice:example.org");
        let mut member = json!({"type":"m.room.member", "event_id":"$join", "state_key":peer, "content":{"membership":"join"}});
        let at_send = joined_event(&member, peer).unwrap();
        assert!(joined_event(&member, user_id!("@bob:example.org")).is_none());
        for state in ["invite", "leave", "knock", "ban"] {
            member["content"]["membership"] = json!(state);
            assert!(joined_event(&member, peer).is_none());
        }
        member["content"]["membership"] = json!("join");
        member["event_id"] = json!("$later");
        assert_ne!(joined_event(&member, peer), Some(at_send));
        member["unsigned"] = json!({"redacted_because":{}});
        assert!(joined_event(&member, peer).is_none());
    }

    #[test]
    fn requested_copies_cannot_cross_rooms_senders_or_sessions_or_restore_redactions() {
        let user = user_id!("@alice:example.org");
        let room = "!chat:example.org";
        let reference: Reference = serde_json::from_value(json!({
            "room":room, "event":"$a", "session":"session", "request":uuid::Uuid::new_v4().to_string(),
            "author_identity":"author", "requester_identity":"requester"
        })).unwrap();
        let mut record = json!({"sender":user,"reference":reference});
        assert!(matches_request(&record, &reference, user));
        assert!(!matches_request(
            &record,
            &reference,
            user_id!("@other:example.org")
        ));
        let mut different = reference.clone();
        different.request = uuid::Uuid::new_v4().to_string();
        assert!(!matches_request(&record, &different, user));
        for field in ["requester_identity", "author_identity"] {
            let mut changed = record.clone();
            changed["reference"][field] = json!("replaced");
            assert!(!matches_request(&changed, &reference, user));
        }
        let event = json!({"sender":user, "event_id":"$a", "type":"m.room.encrypted", "content":{"session_id":"session"}});
        assert!(restore(&record, room, &event).is_none());
        record["copy"] = json!({"type":"m.room.message","content":{"body":"recovered"}});
        assert!(!matches_request(&record, &reference, user));
        assert!(restore(&record, "!different:example.org", &event).is_none());
        for (field, value) in [
            ("event_id", json!("$b")),
            ("sender", json!("@other:example.org")),
            ("type", json!("m.room.message")),
            ("content", json!({"session_id":"different"})),
            ("unsigned", json!({"redacted_because":{}})),
            ("removed", json!(true)),
        ] {
            let mut other = event.clone();
            other[field] = value;
            assert!(restore(&record, room, &other).is_none());
        }
        let restored = restore(&record, room, &event).unwrap();
        assert_eq!(restored["river_encrypted"], true);
        assert_eq!(restored["content"]["body"], "recovered");
        record["copy"]["type"] = json!("m.room.member");
        assert!(restore(&record, room, &event).is_none());
    }
}
