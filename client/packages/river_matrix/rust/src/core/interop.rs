//! Real-device integration test. Uses only the disposable private-CA fixture;
//! production clients never accept a TLS bypass or a test certificate.
use super::connection::MatrixCore;
use anyhow::{Context, Result};
use matrix_sdk::{
    Client, ClientBuilder, RoomState,
    ruma::{
        EventId, RoomId,
        api::client::{
            account::register,
            room::{create_room, get_room_event},
            uiaa,
        },
        events::StateEventType,
        serde::Base64,
    },
};
use serde_json::{Value, json};
use std::{io::Cursor, time::Duration};

async fn device(name: &str) -> Result<MatrixCore> {
    device_as(name, "cryptoalice").await
}

async fn device_as(name: &str, user: &str) -> Result<MatrixCore> {
    let homeserver = std::env::var("MATRIX_TEST_HOMESERVER")?;
    anyhow::ensure!(
        homeserver == "https://native.test:8448",
        "Only the isolated fixture is allowed"
    );
    let client = fixture_client(&homeserver, |builder| builder).await?;
    client
        .matrix_auth()
        .login_username(user, "password123")
        .device_id(name)
        .send()
        .await?;
    let core = fixture_core(client)?;
    if user == "deactlater" {
        verify_fixture_peer(&core).await?;
    }
    Ok(core)
}

async fn fixture_client(
    homeserver: &str,
    customize: impl FnOnce(ClientBuilder) -> ClientBuilder,
) -> Result<Client> {
    fixture_client_at(homeserver, customize, None).await
}

async fn fixture_client_at(
    homeserver: &str,
    customize: impl FnOnce(ClientBuilder) -> ClientBuilder,
    store: Option<&std::path::Path>,
) -> Result<Client> {
    anyhow::ensure!(
        matches!(
            homeserver,
            "https://native.test:8448" | "https://reference.test:8448"
        ),
        "Only the isolated fixture is allowed"
    );
    let ca = std::fs::read(std::env::var("MATRIX_TEST_CA")?)?;
    let _ = rustls::crypto::ring::default_provider().install_default();
    let default_store =
        std::env::temp_dir().join(format!("river-matrix-test-{}", uuid::Uuid::new_v4()));
    let store = store.unwrap_or(&default_store);
    Ok(customize(MatrixCore::client_builder())
        .homeserver_url(homeserver)
        .respect_login_well_known(false)
        .add_root_certificates(vec![matrix_sdk::reqwest::Certificate::from_pem(&ca)?])
        .sqlite_store(&store, Some("isolated-test-store-passphrase-long-enough"))
        .build()
        .await?)
}

fn fixture_core(client: Client) -> Result<MatrixCore> {
    let user = client
        .user_id()
        .context("Test login did not establish a session")?
        .to_owned();
    let mut core = MatrixCore::from_client(client, user, uuid::Uuid::new_v4().to_string());
    core.local_key = Some(zeroize::Zeroizing::new(
        "isolated-test-store-passphrase-long-enough".to_owned(),
    ));
    Ok(core)
}

async fn synapse_device() -> Result<MatrixCore> {
    let client = fixture_client("https://reference.test:8448", |builder| builder).await?;
    let mut request = register::v3::Request::new();
    request.username = Some(format!("riverinterop{}", uuid::Uuid::new_v4().simple()));
    request.password = Some("isolated-test-device".into());
    request.auth = Some(uiaa::AuthData::Dummy(uiaa::Dummy::new()));
    client.matrix_auth().register(request).await?;
    let core = fixture_core(client)?;
    step(&[&core]).await?;
    bootstrap_peer(&core, "isolated-test-device").await?;
    Ok(core)
}

// The disposable Gravitas fixture uses one peer across multiple test devices.
// Restore its real cross-signing identity instead of relaxing the send policy.
async fn verify_fixture_peer(core: &MatrixCore) -> Result<()> {
    static RECOVERY: tokio::sync::OnceCell<String> = tokio::sync::OnceCell::const_new();
    step(&[core]).await?;
    if let Some(key) = RECOVERY.get() {
        core.recover(key.clone()).await?;
    } else {
        bootstrap_peer(core, "password123").await?;
        RECOVERY.set(core.client.encryption().recovery().enable().await?)?;
    }
    let state: Value = serde_json::from_str(&core.security().await?)?;
    assert_eq!(state["device_verified"], true);
    Ok(())
}

async fn bootstrap_peer(core: &MatrixCore, password: &str) -> Result<()> {
    let encryption = core.client.encryption();
    if let Err(error) = encryption.bootstrap_cross_signing(None).await {
        let Some(challenge) = error.as_uiaa_response() else {
            return Err(error.into());
        };
        let auth = serde_json::from_value(json!({
            "type":"m.login.password", "session":challenge.session,
            "identifier":{"type":"m.id.user", "user":core.own_user}, "password":password
        }))?;
        encryption.bootstrap_cross_signing(Some(auth)).await?;
    }
    step(&[core]).await?;
    Ok(())
}

async fn step(clients: &[&MatrixCore]) -> Result<()> {
    for core in clients {
        core.sync()
            .await
            .context("River production sync path failed")?;
    }
    Ok(())
}

async fn assert_encrypted_wire_event(
    core: &MatrixCore,
    room: &RoomId,
    event: &EventId,
    plaintext: &str,
) -> Result<()> {
    let response = core
        .client
        .send(get_room_event::v3::Request::new(
            room.to_owned(),
            event.to_owned(),
        ))
        .await?;
    let wire: Value = serde_json::from_str(response.event.json().get())?;
    assert_eq!(wire["type"], "m.room.encrypted");
    assert_eq!(wire["content"]["algorithm"], "m.megolm.v1.aes-sha2");
    assert!(wire["content"]["ciphertext"].is_string());
    assert!(!wire["content"].to_string().contains(plaintext));
    Ok(())
}

async fn decrypted_event(core: &MatrixCore, room: &RoomId, event: &EventId) -> Result<Value> {
    tokio::time::timeout(Duration::from_secs(80), async {
        loop {
            core.sync().await?;
            let history: Value =
                serde_json::from_str(&core.history(room.to_string(), None).await?)?;
            if let Some(found) = history["events"]
                .as_array()
                .context("Missing room timeline")?
                .iter()
                .find(|item| item["event_id"] == event.as_str() && item["type"] == "m.room.message")
            {
                assert_eq!(found["river_encrypted"], true);
                return Ok(found.clone());
            }
        }
    })
    .await
    .with_context(|| format!("{event} did not decrypt for {} in {room}", core.own_user))?
}

async fn federated_round_trip(host: &MatrixCore, joiner: &MatrixCore, room: &RoomId) -> Result<()> {
    let room_id = room.to_string();
    let host_room = host
        .client
        .get_room(room)
        .context("Host cannot see its new room")?;
    host_room.request_encryption_state().await?;
    assert!(
        host_room.encryption_state().is_encrypted(),
        "Encryption must be set before the invite is accepted"
    );

    tokio::time::timeout(Duration::from_secs(80), async {
        loop {
            joiner.sync().await?;
            if joiner
                .client
                .get_room(room)
                .is_some_and(|room| room.state() == RoomState::Invited)
            {
                return Ok::<_, anyhow::Error>(());
            }
        }
    })
    .await
    .context("Federated invitation did not reach the other homeserver")??;
    assert_eq!(
        joiner
            .send(
                room_id.clone(),
                "m.room.message".into(),
                json!({"msgtype":"m.text", "body":"must be rejected before joining"}).to_string(),
                uuid::Uuid::new_v4().to_string(),
            )
            .await
            .expect_err("An invite must not allow a message to be sent")
            .to_string(),
        "Join this conversation before sending."
    );
    assert_eq!(
        joiner
            .send_attachment(
                room_id.clone(),
                "pre-join.txt".into(),
                "text/plain".into(),
                b"must be rejected before joining".to_vec(),
                uuid::Uuid::new_v4().to_string(),
            )
            .await
            .expect_err("An invite must not allow an attachment to be uploaded")
            .to_string(),
        "Join this conversation before sending."
    );

    let response: Value = serde_json::from_str(
        &joiner
            .action(
                json!({
                    "action": "join", "room": room_id, "via": [host.own_user.server_name()],
                })
                .to_string(),
            )
            .await?,
    )?;
    assert_eq!(response["room_id"], room_id);
    tokio::time::timeout(Duration::from_secs(80), async {
        loop {
            host.sync().await?;
            let list: Value = serde_json::from_str(&host.members(room_id.clone()).await?)?;
            if list["members"]
                .as_array()
                .context("Missing room members")?
                .iter()
                .any(|member| {
                    member["user_id"] == joiner.own_user.as_str() && member["membership"] == "join"
                })
            {
                return Ok::<_, anyhow::Error>(());
            }
        }
    })
    .await
    .context("Accepted membership did not reach the room host")??;

    let mut previous = None;
    for (sender, recipient) in [(host, joiner), (joiner, host)] {
        let body = format!("Encrypted message from {}", sender.own_user);
        let mut content = json!({"msgtype":"m.text", "body":body});
        if let Some(ref event) = previous {
            content["m.relates_to"] = json!({"m.in_reply_to":{"event_id":event}});
        }
        let sent: Value = serde_json::from_str(
            &sender
                .send(
                    room_id.clone(),
                    "m.room.message".into(),
                    content.to_string(),
                    uuid::Uuid::new_v4().to_string(),
                )
                .await?,
        )?;
        let event = EventId::parse(
            sent["event_id"]
                .as_str()
                .context("Missing encrypted send ID")?,
        )?;
        assert_encrypted_wire_event(sender, room, &event, &body).await?;
        let received = decrypted_event(recipient, room, &event).await?;
        assert_eq!(received["sender"], sender.own_user.as_str());
        assert_eq!(received["content"]["body"], body);
        if let Some(ref replied_to) = previous {
            assert_eq!(
                received["content"]["m.relates_to"]["m.in_reply_to"]["event_id"],
                json!(replied_to)
            );
        }
        assert_encrypted_wire_event(recipient, room, &event, &body).await?;
        previous = Some(event);

        let filename = "federated-attachment.txt";
        let bytes = format!("Encrypted attachment sent by {}", sender.own_user).into_bytes();
        let uploaded: Value = serde_json::from_str(
            &sender
                .send_attachment(
                    room_id.clone(),
                    filename.into(),
                    "text/plain".into(),
                    bytes.clone(),
                    uuid::Uuid::new_v4().to_string(),
                )
                .await?,
        )?;
        let attachment = EventId::parse(
            uploaded["event_id"]
                .as_str()
                .context("Missing attachment ID")?,
        )?;
        let received = decrypted_event(recipient, room, &attachment).await?;
        assert_eq!(received["content"]["body"], filename);
        assert!(received["content"]["file"].is_object());
        assert_eq!(
            recipient
                .download_attachment(received["content"].to_string())
                .await?,
            bytes
        );
        assert_encrypted_wire_event(sender, room, &attachment, filename).await?;
        assert_encrypted_wire_event(recipient, room, &attachment, filename).await?;

        // The composer prepares media separately so it can attach the same
        // encrypted source to messages, stickers, threads, and River posts.
        let encoded: Base64 = Base64::new(bytes.clone());
        let upload: Value = serde_json::from_str(
            &sender
                .action(
                    json!({
                        "action": "composer_upload",
                        "bytes": encoded,
                        "mime": "text/plain",
                        "encrypted": true,
                    })
                    .to_string(),
                )
                .await?,
        )?;
        assert!(upload["url"].is_null());
        let name = "from-the-composer.txt";
        let result: Value = serde_json::from_str(
            &sender
                .send(
                    room_id.clone(),
                    "m.room.message".into(),
                    json!({"msgtype": "m.file", "body": name, "file": upload["file"]}).to_string(),
                    uuid::Uuid::new_v4().to_string(),
                )
                .await?,
        )?;
        let media_event = EventId::parse(
            result["event_id"]
                .as_str()
                .context("Missing composer event")?,
        )?;
        let received = decrypted_event(recipient, room, &media_event).await?;
        assert_encrypted_wire_event(recipient, room, &media_event, name).await?;
        assert_eq!(
            recipient
                .download_attachment(received["content"].to_string())
                .await?,
            bytes
        );
    }

    joiner
        .action(json!({"action":"leave", "room":room_id}).to_string())
        .await?;
    assert_eq!(
        joiner
            .send(
                room_id,
                "m.room.message".into(),
                json!({"msgtype":"m.text", "body":"must be rejected after leaving"}).to_string(),
                uuid::Uuid::new_v4().to_string(),
            )
            .await
            .expect_err("A departed member must not send a message")
            .to_string(),
        "Join this conversation before sending."
    );
    println!(
        "RIVER MATRIX {}-hosted encrypted invite, join, bidirectional text/reply and media, and membership checks PASS",
        host.own_user.server_name()
    );
    Ok(())
}

#[tokio::test]
#[ignore = "requires the isolated Gravitas and Synapse HTTPS fixtures"]
async fn federated_encrypted_conversations() -> Result<()> {
    let river = device_as(
        &format!("RIVER-FEDERATION-{}", uuid::Uuid::new_v4()),
        "deactlater",
    )
    .await?;
    let external = synapse_device().await?;
    tokio::try_join!(river.sync(), external.sync())?;

    let response: Value = serde_json::from_str(
        &river
            .action(
                json!({
                    "action": "direct", "user": external.own_user,
                })
                .to_string(),
            )
            .await?,
    )?;
    let room = RoomId::parse(
        response["room_id"]
            .as_str()
            .context("River did not create a direct room")?,
    )?;
    federated_round_trip(&river, &external, &room).await?;

    let room = external.client.create_dm(&river.own_user).await?;
    federated_round_trip(&external, &river, room.room_id()).await?;

    river.close(true).await?;
    external.close(true).await?;
    Ok(())
}
fn image(code: &Value) -> Result<Vec<u8>> {
    let width = code["size"].as_u64().context("QR size")? as usize;
    let pixels = code["pixels"].as_array().context("QR pixels")?;
    let scale = 8;
    let mut image = image::GrayImage::from_pixel(
        ((width + 8) * scale) as u32,
        ((width + 8) * scale) as u32,
        image::Luma([255]),
    );
    for (index, color) in pixels.iter().enumerate() {
        if color.as_bool() == Some(true) {
            for dy in 0..scale {
                for dx in 0..scale {
                    image.put_pixel(
                        (((index % width) + 4) * scale + dx) as u32,
                        (((index / width) + 4) * scale + dy) as u32,
                        image::Luma([0]),
                    );
                }
            }
        }
    }
    let mut png = Cursor::new(Vec::new());
    image.write_to(&mut png, image::ImageFormat::Png)?;
    Ok(png.into_inner())
}

async fn automatic_room_replacements(first: &MatrixCore) -> Result<()> {
    use matrix_sdk::ruma::{
        RoomVersionId, api::client::room::upgrade_room,
        events::room::tombstone::RoomTombstoneEventContent,
    };
    let peer = device_as(
        &format!("RIVER-UPGRADE-{}", uuid::Uuid::new_v4()),
        "deactlater",
    )
    .await?;
    step(&[first, &peer]).await?;
    for encrypted in [false, true] {
        let mut create = create_room::v3::Request::new();
        create.room_version = Some(RoomVersionId::V11);
        create.invite = vec![peer.own_user.clone()];
        if encrypted {
            create.initial_state = vec![serde_json::from_value(
                json!({"type":"m.room.encryption","state_key":"","content":{"algorithm":"m.megolm.v1.aes-sha2"}}),
            )?];
        }
        let old = first.client.create_room(create).await?;
        step(&[first, &peer]).await?;
        peer.client.join_room_by_id(old.room_id()).await?;
        for (core, target) in [(first, &peer.own_user), (&peer, &first.own_user)] {
            core.client
                .account()
                .mark_as_dm(old.room_id(), &[target.clone()])
                .await?;
        }
        step(&[first, &peer]).await?;
        let sent: Value = serde_json::from_str(
            &first
                .send(
                    old.room_id().to_string(),
                    "m.room.message".into(),
                    json!({"msgtype":"m.text","body":"history survives the version upgrade"})
                        .to_string(),
                    uuid::Uuid::new_v4().to_string(),
                )
                .await?,
        )?;
        step(&[first, &peer]).await?;
        let response = first
            .client
            .send(upgrade_room::v3::Request::new(
                old.room_id().to_owned(),
                RoomVersionId::V12,
            ))
            .await?;
        for _ in 0..8 {
            step(&[first, &peer]).await?;
            if peer
                .client
                .get_room(&response.replacement_room)
                .is_some_and(|r| r.state() == matrix_sdk::RoomState::Joined)
            {
                break;
            }
        }
        let target = peer
            .client
            .get_room(&response.replacement_room)
            .context("Replacement missing")?;
        assert_eq!(
            target.state(),
            matrix_sdk::RoomState::Joined,
            "River must accept a mutually linked replacement"
        );
        target.request_encryption_state().await?;
        assert_eq!(target.encryption_state().is_encrypted(), encrypted);
        let snapshot: Value = serde_json::from_str(&peer.rooms().await?)?;
        let historical = snapshot["rooms"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["room_id"] == old.room_id().as_str())
            .context("Historical room missing")?;
        assert_eq!(
            historical["replacement_room"],
            response.replacement_room.as_str()
        );
        let opened: Value = serde_json::from_str(
            &peer
                .action(json!({"action":"direct","user":first.own_user}).to_string())
                .await
                .with_context(|| format!("Open replacement direct (encrypted={encrypted})"))?,
        )?;
        assert_eq!(opened["room_id"], response.replacement_room.as_str());
        let delivered: Value = serde_json::from_str(
            &peer
                .send(
                    target.room_id().to_string(),
                    "m.room.message".into(),
                    json!({"msgtype":"m.text","body":"River sends through the replacement"})
                        .to_string(),
                    uuid::Uuid::new_v4().to_string(),
                )
                .await?,
        )?;
        if encrypted {
            let members = target
                .members_no_sync(matrix_sdk::RoomMemberships::JOIN)
                .await?;
            assert_eq!(
                members.len(),
                2,
                "Encryption must load both replacement members"
            );
        }
        let mut received = false;

        for _ in 0..16 {
            step(&[first, &peer]).await?;
            let after: Value =
                serde_json::from_str(&first.history(target.room_id().to_string(), None).await?)?;
            if after["events"].as_array().unwrap().iter().any(|e| {
                e["event_id"] == delivered["event_id"]
                    && e["content"]["body"] == "River sends through the replacement"
            }) {
                received = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(250)).await;
        }
        assert!(received, "Replacement delivery encrypted={encrypted}");
        assert!(
            first
                .send(
                    old.room_id().to_string(),
                    "m.room.message".into(),
                    json!({"body":"must not go to old room"}).to_string(),
                    uuid::Uuid::new_v4().to_string()
                )
                .await
                .is_err()
        );
        let history: Value =
            serde_json::from_str(&peer.history(old.room_id().to_string(), None).await?)?;
        assert!(
            history["events"]
                .as_array()
                .unwrap()
                .iter()
                .any(|e| e["event_id"] == sent["event_id"]
                    && e["content"]["body"] == "history survives the version upgrade")
        );
        target.leave().await?;
        step(&[first, &peer]).await?;
        peer.rooms().await?;
        assert_eq!(
            target.state(),
            matrix_sdk::RoomState::Left,
            "A declined replacement must not be rejoined"
        );
    }
    for downgrade in [false, true] {
        let mut create = create_room::v3::Request::new();
        create.room_version = Some(RoomVersionId::V11);
        create.invite = vec![peer.own_user.clone()];
        if downgrade {
            create.initial_state = vec![serde_json::from_value(
                json!({"type":"m.room.encryption","state_key":"","content":{"algorithm":"m.megolm.v1.aes-sha2"}}),
            )?];
        }
        let old = first.client.create_room(create).await?;
        step(&[first, &peer]).await?;
        peer.client.join_room_by_id(old.room_id()).await?;
        step(&[first, &peer]).await?;
        let mut candidate = create_room::v3::Request::new();
        candidate.room_version = Some(RoomVersionId::V12);
        candidate.invite = vec![peer.own_user.clone()];
        if downgrade {
            candidate.creation_content = Some(serde_json::from_value(
                json!({"predecessor":{"room_id":old.room_id()}}),
            )?);
        }
        let candidate = first.client.create_room(candidate).await?;
        old.send_state_event(RoomTombstoneEventContent::new(
            "Test replacement".into(),
            candidate.room_id().to_owned(),
        ))
        .await?;
        step(&[first, &peer]).await?;
        assert_ne!(
            peer.client
                .get_room(candidate.room_id())
                .context("Candidate invite missing")?
                .state(),
            matrix_sdk::RoomState::Joined,
            "Unrelated or plaintext replacements must not remain joined"
        );
    }
    peer.close(true).await?;
    println!(
        "RIVER MATRIX automatic replacements, encrypted history, declined invites and downgrade rejection PASS"
    );
    Ok(())
}

async fn restored_member_cache(first: &MatrixCore) -> Result<()> {
    use matrix_sdk::ruma::api::client::membership::invite_user::v3::{
        InvitationRecipient, InviteUserId, Request,
    };
    let peer = device_as(
        &format!("RIVER-ROSTER-{}", uuid::Uuid::new_v4()),
        "deactlater",
    )
    .await?;
    // Discover this recipient's new device before deliberately making only
    // the room roster stale below.
    step(&[&peer, first]).await?;
    let mut create = create_room::v3::Request::new();
    create.initial_state = vec![serde_json::from_value(
        json!({"type":"m.room.encryption","state_key":"","content":{"algorithm":"m.megolm.v1.aes-sha2"}}),
    )?];
    let room = first.client.create_room(create).await?;
    step(&[first]).await?;
    assert_eq!(
        room.members(matrix_sdk::RoomMemberships::ACTIVE)
            .await?
            .len(),
        1
    );
    assert!(room.are_members_synced());
    // Another device can change membership while this device is offline. Use
    // the raw API so this sender retains its stale, supposedly complete roster.
    first
        .client
        .send(Request::new(
            room.room_id().to_owned(),
            InvitationRecipient::UserId(InviteUserId::new(peer.own_user.clone())),
        ))
        .await?;
    step(&[&peer]).await?;
    peer.client.join_room_by_id(room.room_id()).await?;
    assert_eq!(
        room.members_no_sync(matrix_sdk::RoomMemberships::JOIN)
            .await?
            .len(),
        1
    );
    let restored = MatrixCore::from_client(
        first.client.clone(),
        first.own_user.clone(),
        uuid::Uuid::new_v4().to_string(),
    );
    let sent: Value = serde_json::from_str(
        &restored
            .send(
                room.room_id().to_string(),
                "m.room.message".into(),
                json!({"msgtype":"m.text","body":"restored devices reload recipients"}).to_string(),
                uuid::Uuid::new_v4().to_string(),
            )
            .await?,
    )?;
    assert_eq!(
        room.members_no_sync(matrix_sdk::RoomMemberships::JOIN)
            .await?
            .len(),
        2
    );
    let mut received = false;
    for _ in 0..16 {
        step(&[&peer]).await?;
        let history: Value =
            serde_json::from_str(&peer.history(room.room_id().to_string(), None).await?)?;
        if history["events"].as_array().unwrap().iter().any(|e| {
            e["event_id"] == sent["event_id"]
                && e["content"]["body"] == "restored devices reload recipients"
        }) {
            received = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    assert!(
        received,
        "A restored device must refresh stale recipients before encrypting"
    );
    peer.close(true).await?;
    println!("RIVER MATRIX restored stale member cache and encrypted recipient delivery PASS");
    Ok(())
}

async fn direct_room_permissions(first: &MatrixCore) -> Result<()> {
    let peer = device_as(&format!("RIVER-DM-{}", uuid::Uuid::new_v4()), "deactlater").await?;
    step(&[first, &peer]).await?;
    let mut create = create_room::v3::Request::new();
    create.is_direct = true;
    create.invite = vec![peer.own_user.clone()];
    create.power_level_content_override = Some(serde_json::from_value(json!({
        "users": { first.own_user.as_str(): 100 },
        "users_default": 0, "state_default": 100, "events_default": 0
    }))?);
    let legacy = first.client.create_room(create).await?;
    step(&[first, &peer]).await?;
    peer.action(json!({"action":"join", "room":legacy.room_id()}).to_string())
        .await?;
    peer.client
        .account()
        .mark_as_dm(legacy.room_id(), &[first.own_user.clone()])
        .await?;
    step(&[first, &peer]).await?;
    let joined = peer
        .client
        .get_room(legacy.room_id())
        .context("Joined DM missing")?;
    joined.request_encryption_state().await?;
    assert!(!joined.encryption_state().is_encrypted());
    assert!(
        !joined
            .power_levels_or_default()
            .await
            .user_can_send_state(&peer.own_user, StateEventType::RoomEncryption)
    );
    let acl_event = serde_json::to_value(
        joined
            .get_state_event(StateEventType::RoomPowerLevels, "")
            .await?,
    )?;
    let acl = acl_event["content"].clone();
    assert_eq!(acl["state_default"], 100);
    let opened: Value = serde_json::from_str(
        &peer
            .action(json!({"action":"direct", "user":first.own_user}).to_string())
            .await?,
    )?;
    assert_eq!(opened["room_id"], legacy.room_id().as_str());
    assert!(!joined.encryption_state().is_encrypted());
    assert_eq!(
        serde_json::to_value(
            joined
                .get_state_event(StateEventType::RoomPowerLevels, "")
                .await?
        )?["content"],
        acl
    );

    // The creator can upgrade the same legacy DM. The other participant then
    // reopens it without changing its encryption state or power levels.
    let upgraded: Value = serde_json::from_str(
        &first
            .action(json!({"action":"direct", "user":peer.own_user}).to_string())
            .await?,
    )?;
    assert_eq!(upgraded["room_id"], legacy.room_id().as_str());
    step(&[first, &peer]).await?;
    assert!(joined.encryption_state().is_encrypted());
    peer.action(json!({"action":"direct", "user":first.own_user}).to_string())
        .await?;
    assert!(joined.encryption_state().is_encrypted());
    assert_eq!(
        serde_json::to_value(
            joined
                .get_state_event(StateEventType::RoomPowerLevels, "")
                .await?
        )?["content"],
        acl
    );

    let fallback: Value = serde_json::from_str(
        &first
            .action(
                json!({
                    "action": "unencrypted_fallback", "room": legacy.room_id(),
                })
                .to_string(),
            )
            .await?,
    )?;
    let fallback_id = matrix_sdk::ruma::RoomId::parse(
        fallback["room_id"]
            .as_str()
            .context("Unencrypted room ID missing")?,
    )?;
    assert_ne!(
        fallback_id.as_ref() as &matrix_sdk::ruma::RoomId,
        legacy.room_id()
    );
    step(&[first, &peer]).await?;
    step(&[first, &peer]).await?;
    for core in [first, &peer] {
        let rooms: Value = serde_json::from_str(&core.rooms().await?)?;
        assert!(rooms["rooms"].as_array().unwrap().iter().any(|r| {
            r["room_id"] == fallback_id.as_str()
                && r["fallback_for"] == legacy.room_id().as_str()
                && r["encrypted"] == false
        }));
        let reused: Value = serde_json::from_str(
            &core
                .action(
                    json!({
                        "action": "unencrypted_fallback", "room": legacy.room_id(),
                    })
                    .to_string(),
                )
                .await?,
        )?;
        assert_eq!(reused["room_id"], fallback_id.as_str());
    }
    let content = json!({"msgtype": "m.text", "body": "Explicit unencrypted fallback"});
    let sent: Value = serde_json::from_str(
        &first
            .send(
                fallback_id.to_string(),
                "m.room.message".into(),
                content.to_string(),
                uuid::Uuid::new_v4().to_string(),
            )
            .await?,
    )?;
    let raw = peer
        .client
        .send(
            matrix_sdk::ruma::api::client::room::get_room_event::v3::Request::new(
                fallback_id.clone(),
                matrix_sdk::ruma::EventId::parse(
                    sent["event_id"]
                        .as_str()
                        .context("Missing fallback event")?,
                )?,
            ),
        )
        .await?;
    let raw: Value = serde_json::from_str(raw.event.json().get())?;
    assert_eq!(raw["type"], "m.room.message");
    let mut expected = content.clone();
    expected["cool.gravitas.river.device.v1"] =
        json!({"id":first.client.device_id(), "name":"Kitchen tablet"});
    assert_eq!(raw["content"], expected);
    assert!(joined.encryption_state().is_encrypted());

    peer.action(json!({"action": "leave", "room": fallback_id}).to_string())
        .await?;
    assert!(
        first
            .send(
                fallback_id.to_string(),
                "m.room.message".into(),
                content.to_string(),
                uuid::Uuid::new_v4().to_string(),
            )
            .await
            .is_err(),
        "A stale sync roster must not authorize unencrypted sending"
    );

    let new_peer = matrix_sdk::ruma::UserId::parse("@deactclient:native.test:8448")?;
    assert!(first.client.get_dm_room(&new_peer).is_none());
    let created: Value = serde_json::from_str(
        &first
            .action(json!({"action":"direct", "user":new_peer}).to_string())
            .await?,
    )?;
    let created_id =
        matrix_sdk::ruma::RoomId::parse(created["room_id"].as_str().context("New DM ID missing")?)?;
    let room = first
        .client
        .get_room(&created_id)
        .context("New DM missing")?;
    room.request_encryption_state().await?;
    assert!(room.encryption_state().is_encrypted());
    let blocked = send_text(first, created_id.as_str(), "no signed devices yet").await?;
    assert_eq!(
        blocked,
        json!({"encryption_unavailable":true,"no_verified_recipient":true})
    );
    let verified = device_as(
        &format!("RIVER-DM-VERIFIED-{}", uuid::Uuid::new_v4()),
        "deactclient",
    )
    .await?;
    step(&[&verified]).await?;
    Box::pin(bootstrap_peer(&verified, "password123")).await?;
    let sent: Value = serde_json::from_str(
        &first
            .send(
                created_id.to_string(),
                "m.room.message".into(),
                json!({"msgtype":"m.text", "body":"new DM stays encrypted"}).to_string(),
                format!("dm-encrypted-{}", uuid::Uuid::new_v4()),
            )
            .await?,
    )?;
    let raw = first
        .client
        .send(
            matrix_sdk::ruma::api::client::room::get_room_event::v3::Request::new(
                created_id,
                matrix_sdk::ruma::EventId::parse(
                    sent["event_id"].as_str().context("DM message ID missing")?,
                )?,
            ),
        )
        .await?;
    let raw: Value = serde_json::from_str(raw.event.json().get())?;
    assert_eq!(raw["type"], "m.room.encrypted");
    assert!(
        !raw["content"]
            .to_string()
            .contains("new DM stays encrypted")
    );
    verified.close(true).await?;
    let fresh = device_as(
        &format!("RIVER-PLAIN-{}", uuid::Uuid::new_v4()),
        "deactclient",
    )
    .await?;
    let result: Value = serde_json::from_str(
        &fresh
            .action(
                json!({
                    "action":"direct", "user":peer.own_user, "prefer_encryption":false,
                })
                .to_string(),
            )
            .await?,
    )?;
    let wire = result["room_id"]
        .as_str()
        .context("Plain direct room missing")?;
    step(&[&fresh, &peer]).await?;
    let room = fresh.room(wire)?;
    assert!(!room.encryption_state().is_encrypted());
    let result: Value = serde_json::from_str(
        &fresh
            .send(
                wire.into(),
                "m.room.message".into(),
                json!({"msgtype":"m.text", "body":"direct chat without verification"}).to_string(),
                uuid::Uuid::new_v4().to_string(),
            )
            .await?,
    )?;
    assert!(result["event_id"].is_string());
    // Keep the nested Matrix setup futures off the fixture thread's stack.
    Box::pin(unverified_session_delivery(&fresh, &peer)).await?;
    fresh.close(true).await?;
    peer.close(true).await?;
    println!("RIVER MATRIX new/encrypted/legacy DM permissions and unchanged ACL PASS");
    Ok(())
}

async fn unverified_session_delivery(fresh: &MatrixCore, peer: &MatrixCore) -> Result<()> {
    let mut request = create_room::v3::Request::new();
    request.preset = Some(create_room::v3::RoomPreset::PrivateChat);
    request.invite = vec![peer.own_user.clone()];
    request.initial_state = vec![serde_json::from_value(json!({
        "type": "m.room.encryption", "state_key": "",
        "content": {"algorithm": "m.megolm.v1.aes-sha2"},
    }))?];
    let encrypted = fresh.client.create_room(request).await?;
    step(&[fresh, peer]).await?;
    peer.client.join_room_by_id(encrypted.room_id()).await?;
    step(&[fresh, peer]).await?;
    let transaction = uuid::Uuid::new_v4().to_string();
    let content = json!({"msgtype": "m.text", "body": "Send from an unverified session"});
    let blocked: Value = serde_json::from_str(
        &fresh
            .send(
                encrypted.room_id().to_string(),
                "m.room.message".into(),
                content.to_string(),
                transaction.clone(),
            )
            .await?,
    )?;
    assert_eq!(blocked, json!({"encryption_unavailable": true}));
    let fallback: Value =
        serde_json::from_str(&Box::pin(fresh.open_fallback(encrypted.room_id().as_str())).await?)?;
    let route = RoomId::parse(
        fallback["room_id"]
            .as_str()
            .context("Missing fallback room")?,
    )?;
    step(&[fresh, peer]).await?;
    step(&[fresh, peer]).await?;
    let sent: Value = serde_json::from_str(
        &fresh
            .send(
                route.to_string(),
                "m.room.message".into(),
                content.to_string(),
                transaction,
            )
            .await?,
    )?;
    assert_eq!(sent["river_encrypted"], false);
    let delivered = peer
        .client
        .send(
            matrix_sdk::ruma::api::client::room::get_room_event::v3::Request::new(
                route,
                matrix_sdk::ruma::EventId::parse(
                    sent["event_id"]
                        .as_str()
                        .context("Missing fallback event")?,
                )?,
            ),
        )
        .await?;
    let delivered: Value = serde_json::from_str(delivered.event.json().get())?;
    let mut expected = content;
    expected["cool.gravitas.river.device.v1"] = fresh.sender_device().await;
    assert_eq!(delivered["content"], expected);
    Ok(())
}

async fn notification_device() -> Result<(MatrixCore, std::path::PathBuf)> {
    let store =
        std::env::temp_dir().join(format!("river-notification-test-{}", uuid::Uuid::new_v4()));
    let client = fixture_client_at(
        "https://native.test:8448",
        |builder| {
            builder.cross_process_store_config(
                matrix_sdk_common::cross_process_lock::CrossProcessLockConfig::multi_process(
                    uuid::Uuid::new_v4().to_string(),
                ),
            )
        },
        Some(&store),
    )
    .await?;
    client
        .matrix_auth()
        .login_username("deactlater", "password123")
        .device_id(&format!("RIVER-NOTIFY-{}", uuid::Uuid::new_v4()))
        .request_refresh_token()
        .send()
        .await?;
    let peer = fixture_core(client)?;
    verify_fixture_peer(&peer).await?;
    let config = json!({"enabled":true,"subject":"notification-recipient","generation":"fixture-login",
        "store":store,"store_key":"isolated-test-store-passphrase-long-enough",
        "homeserver":"https://native.test:8448","user_id":peer.own_user,
        "session":peer.credentials().await?});
    crate::ios::tests::install(config);
    Ok((peer, store))
}

async fn encrypted_notification_previews(first: &MatrixCore) -> Result<()> {
    let (peer, store) = notification_device().await?;
    step(&[first, &peer]).await?;
    let mut create = create_room::v3::Request::new();
    create.name = Some("Notification friends".into());
    create.invite = vec![peer.own_user.clone()];
    create.initial_state = vec![serde_json::from_value(
        json!({"type":"m.room.encryption","state_key":"",
        "content":{"algorithm":"m.megolm.v1.aes-sha2"}}),
    )?];
    let room = first.client.create_room(create).await?;
    step(&[first, &peer]).await?;
    peer.client.join_room_by_id(room.room_id()).await?;
    step(&[&peer, first]).await?;
    let sent: Value = serde_json::from_str(
        &first
            .send(
                room.room_id().to_string(),
                "m.room.message".into(),
                json!({"msgtype":"m.text","body":"Hello 🌊🔐 from another device"}).to_string(),
                uuid::Uuid::new_v4().to_string(),
            )
            .await?,
    )?;
    let event = sent["event_id"].as_str().unwrap();
    // Do not sync the recipient: the notification operation must fetch its
    // to-device room key itself using the ordinary shared SDK sync.
    peer.close(false).await?;
    let ticket = json!({"subject":"notification-recipient","store":store,"generation":"fixture-login",
        "room_id":room.room_id(),"event_id":event});
    // Open the device from persistent storage as the real notification bridge
    // does. Fetch the to-device keys while the foreground client is closed.
    let result = crate::ios::notification(&ticket).await?;
    assert_eq!(result["title"], "Notification friends");
    assert_eq!(result["body"], "Hello 🌊🔐 from another device");
    let raw = first
        .client
        .send(
            matrix_sdk::ruma::api::client::room::get_room_event::v3::Request::new(
                room.room_id().to_owned(),
                matrix_sdk::ruma::EventId::parse(event)?,
            ),
        )
        .await?;
    assert_eq!(
        serde_json::from_str::<Value>(raw.event.json().get())?["type"],
        "m.room.encrypted"
    );
    let own: Value =
        serde_json::from_str(&first.notification(room.room_id().as_str(), event).await?)?;
    assert!(own.as_object().unwrap().is_empty());
    room.redact(&matrix_sdk::ruma::EventId::parse(event)?, None, None)
        .await?;
    let removed = crate::ios::notification(&ticket).await?;
    assert!(removed.as_object().unwrap().is_empty());

    let config = crate::ios::configuration(store.to_str().unwrap())?.unwrap();
    let peer = crate::ios::open(&config).await?;
    let mut create = create_room::v3::Request::new();
    create.name = Some("Unencrypted notification friends".into());
    create.invite = vec![peer.own_user.clone()];
    let plain = first.client.create_room(create).await?;
    step(&[first, &peer]).await?;
    peer.client.join_room_by_id(plain.room_id()).await?;
    step(&[&peer, first]).await?;
    let sent: Value = serde_json::from_str(
        &first
            .send(
                plain.room_id().to_string(),
                "m.room.message".into(),
                json!({"msgtype":"m.text","body":"Hello without encryption"}).to_string(),
                uuid::Uuid::new_v4().to_string(),
            )
            .await?,
    )?;
    peer.close(false).await?;
    let ticket = json!({"subject":"notification-recipient","store":store,"generation":"fixture-login",
        "room_id":plain.room_id(),"event_id":sent["event_id"]});
    let result = crate::ios::notification(&ticket).await?;
    assert_eq!(result["body"], "Hello without encryption");
    let peer =
        crate::ios::open(&crate::ios::configuration(store.to_str().unwrap())?.unwrap()).await?;
    peer.close(true).await?;
    println!(
        "RIVER MATRIX encrypted notification fetch, to-device key sync, emoji preview and redaction PASS"
    );
    Ok(())
}

#[tokio::test]
#[ignore = "requires the isolated Gravitas/Synapse fixture; run integration/matrix/run.sh"]
async fn qr_verification_recovers_historical_encrypted_messages() -> Result<()> {
    // Keep the large Matrix SDK futures from accumulating in this test's
    // async state as we finish onboarding and move on to the room checks.
    let (first, second, third) = Box::pin(verify_recover_and_federate()).await?;
    Box::pin(direct_room_permissions(&first)).await?;
    Box::pin(automatic_room_replacements(&first)).await?;
    Box::pin(restored_member_cache(&first)).await?;
    Box::pin(encrypted_notification_previews(&first)).await?;
    Box::pin(device_delivery(&first, &second)).await?;
    Box::pin(reset_and_review(&first, &second, &third)).await?;
    first.close(true).await?;
    second.close(false).await?;
    third.close(false).await?;
    Ok(())
}

async fn verify_recover_and_federate() -> Result<(MatrixCore, MatrixCore, MatrixCore)> {
    let prefix = uuid::Uuid::new_v4().simple().to_string();
    let homeserver = "https://native.test:8448".to_owned();
    let store = std::env::temp_dir().join(format!("river-upgrade-{prefix}"));
    let store = store.to_str().context("Matrix test store path")?.to_owned();
    let passphrase = "isolated-test-store-passphrase-long-enough".to_owned();
    let client = fixture_client_at(
        &homeserver,
        // Seed a pre-upgrade store with a session shared with an unsigned
        // device. MatrixCore::open below must rotate it on the next send.
        |builder| {
            builder.with_room_key_recipient_strategy(matrix_sdk_crypto::CollectStrategy::AllDevices)
        },
        Some(std::path::Path::new(&store)),
    )
    .await?;
    client
        .matrix_auth()
        .login_username("cryptoalice", "password123")
        .device_id(&format!("RIVER-A-{prefix}"))
        .send()
        .await?;
    let first = fixture_core(client)?;
    step(&[&first]).await?;
    first.rename_device("", "Kitchen tablet").await?;
    let mut recovery: Value = serde_json::from_str(&first.setup_recovery(None).await?)?;
    if let Some(auth) = recovery.get("authentication") {
        recovery = serde_json::from_str(
            &first
                .setup_recovery(Some(
                    json!({
                        "type": "m.login.password", "session": auth["session"],
                        "identifier": {"type":"m.id.user", "user":first.own_user},
                        "password":"password123"
                    })
                    .to_string(),
                ))
                .await?,
        )?;
    }
    let key = recovery["recovery_key"]
        .as_str()
        .context("No recovery key was returned")?
        .to_owned();
    let mut create = create_room::v3::Request::new();
    create.initial_state.push(serde_json::from_value(
        json!({"type":"m.room.encryption", "state_key":"",
        "content":{"algorithm":"m.megolm.v1.aes-sha2"}}),
    )?);
    let room = first.client.create_room(create).await?;
    step(&[&first]).await?;
    let room_id = room.room_id().to_string();
    let sliding: Value = serde_json::from_str(&first.sync().await?)?;
    assert!(
        sliding["rooms"]
            .as_array()
            .unwrap()
            .iter()
            .any(|r| r["room_id"] == room_id && r["encrypted"] == true)
    );
    let unsigned = device(&format!("RIVER-UNSIGNED-{prefix}")).await?;
    step(&[&unsigned, &first]).await?;
    first
        .client
        .encryption()
        .request_user_identity(&first.own_user)
        .await?;
    let event: Value = serde_json::from_str(
        &first
            .send(
                room_id.clone(),
                "m.room.message".into(),
                json!({"msgtype":"m.text","body":"history before the second device"}).to_string(),
                format!("history-{prefix}"),
            )
            .await?,
    )?;
    let event_id = matrix_sdk::ruma::EventId::parse(event["event_id"].as_str().unwrap())?;
    let raw = first
        .client
        .send(
            matrix_sdk::ruma::api::client::room::get_room_event::v3::Request::new(
                room.room_id().to_owned(),
                event_id.clone(),
            ),
        )
        .await?;
    let raw: Value = serde_json::from_str(raw.event.json().get())?;
    assert_eq!(raw["type"], "m.room.encrypted");
    assert!(
        !raw["content"]
            .to_string()
            .contains("history before the second device")
    );
    step(&[&first]).await?;
    tokio::time::timeout(
        Duration::from_secs(45),
        first.client.encryption().backups().wait_for_steady_state(),
    )
    .await??;
    decrypted_event(&unsigned, room.room_id(), &event_id).await?;
    // Reopen the pre-onboarding SQLite store and Matrix login with the current
    // client before reusing its existing device identity to approve a peer.
    let user = first.own_user.to_string();
    let device_id = first.client.device_id().unwrap().to_owned();
    let session = first.credentials().await?;
    first.close(false).await?;
    drop(room);
    drop(first);
    let first = MatrixCore::open(homeserver, user, store, passphrase, Some(session)).await?;
    assert_eq!(first.client.device_id(), Some(device_id.as_ref()));
    let previous: Value = serde_json::from_str(&first.history(room_id.clone(), None).await?)?;
    assert!(previous["events"].as_array().unwrap().iter().any(|event| {
        event["event_id"] == event_id.as_str()
            && event["content"]["body"] == "history before the second device"
    }));
    let rotated = send_text(&first, &room_id, "after the policy upgrade").await?;
    let after = EventId::parse(rotated["event_id"].as_str().context("post-upgrade event")?)?;
    let wire = first
        .client
        .send(get_room_event::v3::Request::new(
            RoomId::parse(&room_id)?,
            after.clone(),
        ))
        .await?;
    let rotated_wire: Value = serde_json::from_str(wire.event.json().get())?;
    assert_eq!(rotated_wire["type"], "m.room.encrypted");
    assert_ne!(
        rotated_wire["content"]["session_id"],
        raw["content"]["session_id"]
    );
    assert_locked(&unsigned, &room_id, &after).await?;
    unsigned.close(true).await?;
    let second = device(&format!("RIVER-B-{prefix}")).await?;
    step(&[&first, &second]).await?;
    let request: Value = serde_json::from_str(
        &first
            .request_verification(second.client.device_id().unwrap().to_string())
            .await?,
    )?;
    let flow = request["id"].as_str().unwrap().to_owned();
    step(&[&second]).await?;
    second
        .verification_action(flow.clone(), "accept".into())
        .await?;
    step(&[&first]).await?;
    let code: Value = serde_json::from_str(&first.verification_qr(flow.clone()).await?)?;
    let png = image(&code)?;
    assert!(
        second
            .scan_verification_image("another-transaction".into(), png.clone())
            .await
            .is_err()
    );
    second.scan_verification_image(flow.clone(), png).await?;
    step(&[&first]).await?;
    let status: Value = serde_json::from_str(&first.security().await?)?;
    assert!(
        status["requests"]
            .as_array()
            .unwrap()
            .iter()
            .any(|r| r["id"] == flow && r["scanned"] == true)
    );
    // The displaying device requires a human confirmation; scanning alone
    // must not mark the other device trusted.
    let other = first
        .client
        .encryption()
        .get_device(&first.own_user, second.client.device_id().unwrap())
        .await?
        .unwrap();
    assert!(!other.is_verified());
    first
        .verification_action(flow.clone(), "confirm_qr".into())
        .await?;
    for _ in 0..6 {
        step(&[&first, &second]).await?;
    }
    let mut status: Value = serde_json::from_str(&second.security().await?)?;
    for _ in 0..20 {
        if status["identity_verified"] == true
            && status["has_private_identity"] == true
            && status["backup_enabled"] == true
        {
            break;
        }
        step(&[&first, &second]).await?;
        tokio::time::sleep(Duration::from_millis(250)).await;
        status = serde_json::from_str(&second.security().await?)?;
    }
    assert_eq!(status["identity_verified"], true);
    assert_eq!(status["has_private_identity"], true);
    assert_eq!(
        status["backup_enabled"], true,
        "QR verification must transfer the encrypted backup secret"
    );
    let mut recovered = false;
    for _ in 0..20 {
        let historical: Value =
            serde_json::from_str(&second.history(room_id.clone(), None).await?)?;
        if historical["events"]
            .as_array()
            .unwrap()
            .iter()
            .any(|e| e["content"]["body"] == "history before the second device")
        {
            recovered = true;
            break;
        }
        step(&[&first, &second]).await?;
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    assert!(
        recovered,
        "Historical encrypted message was not recovered from backup"
    );
    let attachment = vec![0x5a; 32 * 1024 * 1024];
    assert!(
        first
            .send_attachment(
                room_id.clone(),
                "too-large.bin".into(),
                "application/octet-stream".into(),
                vec![0x5a; attachment.len() + 1],
                format!("oversize-{prefix}"),
            )
            .await
            .is_err()
    );
    let sent = first
        .send_attachment(
            room_id.clone(),
            "proof.txt".into(),
            "text/plain".into(),
            attachment.clone(),
            format!("file-{prefix}"),
        )
        .await?;
    let sent: Value = serde_json::from_str(&sent)?;
    for _ in 0..3 {
        step(&[&first, &second]).await?;
    }
    let files: Value = serde_json::from_str(&second.history(room_id.clone(), None).await?)?;
    let file = files["events"]
        .as_array()
        .unwrap()
        .iter()
        .find(|e| e["event_id"] == sent["event_id"])
        .context("attachment not found")?;
    assert!(file["content"]["file"].is_object());
    assert_eq!(
        file["content"]["cool.gravitas.river.device.v1"]["id"],
        first.client.device_id().unwrap().as_str()
    );
    assert_eq!(
        second
            .download_attachment(file["content"].to_string())
            .await?,
        attachment
    );
    // A third device exercises the separate recovery-key path without QR.
    let third = device(&format!("RIVER-C-{prefix}")).await?;
    step(&[&third]).await?;
    third.recover(key).await?;
    let status: Value = serde_json::from_str(&third.security().await?)?;
    assert_eq!(status["identity_verified"], true);
    let mut recovered = false;
    for _ in 0..20 {
        let history: Value = serde_json::from_str(&third.history(room_id.clone(), None).await?)?;
        if history["events"].as_array().unwrap().iter().any(|e| {
            e["event_id"] == event["event_id"]
                && e["content"]["body"] == "history before the second device"
        }) {
            recovered = true;
            break;
        }
        step(&[&third]).await?;
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    assert!(
        recovered,
        "Recovery-key device did not decrypt historical messages"
    );
    let restored: Value =
        serde_json::from_str(&second.retry_decryption(&json!({"events":[raw]})).await?)?;
    assert_eq!(
        restored["events"][0]["content"]["body"],
        "history before the second device"
    );
    Box::pin(one_scan_link(&first, &prefix, &room_id)).await?;
    Box::pin(temporary_device_receives_federated_message(&first, &prefix)).await?;
    println!(
        "RIVER MATRIX QR, cross-signing, backup recovery, historical decryption and encrypted attachment PASS"
    );
    Ok((first, second, third))
}

async fn one_scan_link(first: &MatrixCore, prefix: &str, room: &str) -> Result<()> {
    let target_id = format!("LINK-{prefix}");
    let target = device(&target_id).await?;
    let first_id = first.client.device_id().unwrap().as_str();
    step(&[first, &target]).await?;
    let info: Value = serde_json::from_str(&first.security().await?)?;
    assert!(
        info["devices"]
            .as_array()
            .unwrap()
            .iter()
            .any(|d| d["is_current"] == true && d["name"] == "Kitchen tablet")
    );
    let source_key = first.client.encryption().ed25519_key().await.unwrap();
    let target_key = target.client.encryption().ed25519_key().await.unwrap();
    let request: Value =
        serde_json::from_str(&first.request_verification(target_id.clone()).await?)?;
    let flow = request["id"].as_str().unwrap();
    step(&[&target]).await?;
    target
        .verification_action(flow.into(), "accept".into())
        .await?;
    step(&[first]).await?;
    let payload: Value =
        serde_json::from_str(&first.link_payload(flow, &target_id, &target_key).await?)?;
    let code = payload["code"].as_str().unwrap();
    assert!(
        target
            .receive_link(flow, first_id, &target_key, code)
            .await
            .is_err()
    );
    target
        .receive_link(flow, first_id, &source_key, code)
        .await?;
    step(&[first]).await?;
    first
        .verification_action(flow.into(), "confirm_qr".into())
        .await?;
    for _ in 0..24 {
        step(&[first, &target]).await?;
        let state: Value = serde_json::from_str(&target.security().await?)?;
        if state["device_verified"] == true
            && state["has_private_identity"] == true
            && state["backup_enabled"] == true
        {
            let history: Value =
                serde_json::from_str(&target.history(room.to_owned(), None).await?)?;
            if history["events"].as_array().unwrap().iter().any(|event| {
                event["content"]["body"] == "history before the second device"
                    && event["content"]["cool.gravitas.river.device.v1"]["name"] == "Kitchen tablet"
                    && event["river_encrypted"] == true
            }) {
                target.close(true).await?;
                println!("RIVER single-scan QR payload and named device history PASS");
                return Ok(());
            }
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    anyhow::bail!("Linked device did not recover the named sender's message")
}

async fn temporary_device_receives_federated_message(
    trusted: &MatrixCore,
    prefix: &str,
) -> Result<()> {
    let home = "https://native.test:8448".to_owned();
    let temporary = MatrixCore::open(
        home.clone(),
        trusted.own_user.to_string(),
        String::new(),
        "isolated-test-store-passphrase-long-enough".into(),
        None,
    )
    .await?;
    let name = format!("RIVER-TEMP-{prefix}");
    temporary
        .client
        .matrix_auth()
        .login_username("cryptoalice", "password123")
        .device_id(&name)
        .send()
        .await?;
    step(&[trusted, &temporary]).await?;

    // Reverse the QR direction from the permanent device test. The new device
    // shows the code and the existing trusted device scans it.
    let request: Value = serde_json::from_str(
        &temporary
            .request_verification(trusted.client.device_id().unwrap().to_string())
            .await?,
    )?;
    let flow = request["id"].as_str().context("QR flow ID")?.to_owned();
    step(&[trusted]).await?;
    trusted
        .verification_action(flow.clone(), "accept".into())
        .await?;
    step(&[&temporary]).await?;
    let code: Value = serde_json::from_str(&temporary.verification_qr(flow.clone()).await?)?;
    trusted
        .scan_verification_image(flow.clone(), image(&code)?)
        .await?;
    step(&[&temporary]).await?;
    let status: Value = serde_json::from_str(&temporary.security().await?)?;
    assert!(
        status["requests"]
            .as_array()
            .unwrap()
            .iter()
            .any(|request| {
                request["id"] == flow && request["scanned"] == true && request["done"] == false
            }),
        "The displaying device must still explicitly confirm the matching QR scan"
    );
    temporary
        .verification_action(flow, "confirm_qr".into())
        .await?;
    let mut verified = false;
    for _ in 0..12 {
        step(&[trusted, &temporary]).await?;
        let status: Value = serde_json::from_str(&temporary.security().await?)?;
        if status["device_verified"] == true
            && status["requests"]
                .as_array()
                .unwrap()
                .iter()
                .any(|request| request["done"] == true)
        {
            verified = true;
            break;
        }
    }
    assert!(
        verified,
        "The temporary device should be cross-signed when it displays the QR code"
    );

    let remote = synapse_device().await?;
    let room = remote.client.create_dm(&trusted.own_user).await?;
    let id = room.room_id();
    let mut invite = None;
    for _ in 0..15 {
        step(&[trusted, &remote]).await?;
        if let Some(room) = trusted
            .client
            .get_room(id)
            .filter(|r| r.state() == RoomState::Invited)
        {
            invite = Some(room);
            break;
        }
    }
    invite
        .context("Federated invite did not reach the account")?
        .join()
        .await?;
    step(&[trusted, &temporary, &remote]).await?;
    let body = "A federated message to a newly verified temporary device";
    let event: Value = serde_json::from_str(
        &remote
            .send(
                id.to_string(),
                "m.room.message".into(),
                json!({"msgtype": "m.text", "body": body}).to_string(),
                format!("temp-{prefix}"),
            )
            .await?,
    )?;
    let event_id = EventId::parse(event["event_id"].as_str().context("Federated event ID")?)?;
    assert_eq!(event["river_encrypted"], true);
    assert_encrypted_wire_event(&remote, id, &event_id, body).await?;
    let mut received = false;
    for _ in 0..15 {
        step(&[&temporary]).await?;
        let history: Value = serde_json::from_str(&temporary.history(id.to_string(), None).await?)?;
        if history["events"]
            .as_array()
            .unwrap()
            .iter()
            .any(|event| event["event_id"] == event_id.as_str() && event["content"]["body"] == body)
        {
            received = true;
            break;
        }
    }
    assert!(
        received,
        "The temporary device did not decrypt the federated message"
    );

    let session = temporary.credentials().await?;
    temporary.close(true).await?;
    assert!(temporary.credentials().await.is_err());
    let devices = trusted.client.devices().await?;
    assert!(
        !devices
            .devices
            .iter()
            .any(|device| device.device_id.as_str() == name)
    );
    assert!(
        devices
            .devices
            .iter()
            .any(|device| Some(device.device_id.as_ref()) == trusted.client.device_id())
    );
    assert!(
        MatrixCore::open(
            home,
            trusted.own_user.to_string(),
            String::new(),
            "isolated-test-store-passphrase-long-enough".into(),
            Some(session),
        )
        .await
        .is_err(),
        "Temporary sessions must not be restored"
    );
    remote.close(true).await?;
    println!("RIVER MATRIX upgraded SQLite session and temporary QR onboarding over Synapse PASS");
    Ok(())
}

async fn send_text(sender: &MatrixCore, room: &str, body: &str) -> Result<Value> {
    let result = sender
        .send(
            room.into(),
            "m.room.message".into(),
            json!({"msgtype":"m.text","body":body}).to_string(),
            uuid::Uuid::new_v4().to_string(),
        )
        .await?;
    Ok(serde_json::from_str(&result)?)
}

async fn assert_locked(device: &MatrixCore, room: &str, event: &EventId) -> Result<()> {
    for _ in 0..3 {
        step(&[device]).await?;
    }
    let history: Value = serde_json::from_str(&device.history(room.into(), None).await?)?;
    let locked = history["events"]
        .as_array()
        .unwrap()
        .iter()
        .find(|e| e["event_id"] == event.as_str())
        .context("The unsigned device should see the ciphertext")?;
    assert_eq!(locked["type"], "m.room.encrypted");
    assert!(locked["content"]["body"].is_null());
    Ok(())
}

async fn reset_and_review(
    current: &MatrixCore,
    second: &MatrixCore,
    third: &MatrixCore,
) -> Result<()> {
    let peer = device_as("RESET-SENDER", "deactlater").await?;
    let unsigned = device("RESET-UNSIGNED").await?;
    let mut rooms = Vec::new();
    for _ in 0..2 {
        let mut request = create_room::v3::Request::new();
        request.invite = vec![current.own_user.clone()];
        request.initial_state.push(serde_json::from_value(json!({
            "type":"m.room.encryption", "state_key":"",
            "content":{"algorithm":"m.megolm.v1.aes-sha2"}
        }))?);
        let room = peer.client.create_room(request).await?;
        let id = room.room_id();
        step(&[&peer, current]).await?;
        current.client.join_room_by_id(id).await?;
        step(&[current, second, third, &unsigned, &peer]).await?;
        let sent = send_text(&peer, id.as_str(), "verified only").await?;
        let event = EventId::parse(
            sent["event_id"]
                .as_str()
                .context("missing protected event")?,
        )?;
        decrypted_event(current, id, &event).await?;
        decrypted_event(second, id, &event).await?;
        assert_locked(&unsigned, id.as_str(), &event).await?;
        rooms.push(id.to_owned());
    }
    let reset = |password: &str| {
        json!({"action":"reset_devices","user":current.own_user,
        "device":current.client.device_id(),"password":password})
        .to_string()
    };
    let before = current.client.devices().await?.devices.len();
    assert!(before >= 4);
    assert!(current.action(reset("incorrect")).await.is_err());
    assert_eq!(current.client.devices().await?.devices.len(), before);
    assert!(second.client.devices().await.is_ok());
    let old: Value = serde_json::from_str(&current.setup_recovery(None).await?)?;
    let result: Value = serde_json::from_str(&current.action(reset("password123")).await?)?;
    let new_key = result["recovery_key"]
        .as_str()
        .context("missing replacement recovery")?;
    assert!(old["recovery_key"] != new_key);
    let devices = current.client.devices().await?.devices;
    assert_eq!(devices.len(), 1);
    assert_eq!(
        Some(devices[0].device_id.as_ref()),
        current.client.device_id()
    );
    for revoked in [second, third, &unsigned] {
        assert!(revoked.client.devices().await.is_err());
    }
    unsigned.close(false).await?;
    let status: Value = serde_json::from_str(&current.security().await?)?;
    assert_eq!(status["device_verified"], true);
    assert_eq!(status["backup_enabled"], true);
    for id in rooms {
        let room = peer.room(id.as_str())?;
        assert!(
            peer.recovery_peer_key(&room, &current.own_user)
                .await
                .is_err()
        );
        let warning = send_text(&peer, id.as_str(), "requires approval").await?;
        assert!(warning["event_id"].is_null());
        assert!(warning["identity_changes"][current.own_user.as_str()].is_string());
        let again: Value = serde_json::from_str(
            &peer
                .send_attachment(
                    id.to_string(),
                    "check.txt".into(),
                    "text/plain".into(),
                    vec![42],
                    uuid::Uuid::new_v4().to_string(),
                )
                .await?,
        )?;
        assert_eq!(again, warning);
        let mut accept = json!({"action":"acknowledge_identities","room":id,"identity_changes":warning["identity_changes"]});
        accept["identity_changes"][current.own_user.as_str()] = json!("stale");
        assert!(peer.action(accept.to_string()).await.is_err());
        accept["identity_changes"] = warning["identity_changes"].clone();
        peer.action(accept.to_string()).await?;
        assert!(
            peer.recovery_peer_key(&room, &current.own_user)
                .await
                .is_ok()
        );
        for body in ["approved", "no duplicate warning"] {
            let sent = send_text(&peer, id.as_str(), body).await?;
            let event = EventId::parse(
                sent["event_id"]
                    .as_str()
                    .context("missing approved event")?,
            )?;
            let received = decrypted_event(current, &id, &event).await?;
            assert_eq!(received["content"]["body"], body);
        }
    }
    let replacement = device("RESET-RESTORED").await?;
    step(&[&replacement]).await?;
    assert!(
        replacement
            .recover(old["recovery_key"].as_str().unwrap().to_owned())
            .await
            .is_err()
    );
    let recovered: Value = serde_json::from_str(&replacement.recover(new_key.to_owned()).await?)?;
    assert_eq!(recovered["device_verified"], true);
    replacement.close(true).await?;
    peer.close(true).await?;
    println!(
        "RIVER MATRIX signed-only delivery, recovery rotation, device revocation and per-room review PASS"
    );
    Ok(())
}

async fn device_delivery(sender: &MatrixCore, other: &MatrixCore) -> Result<()> {
    let first = device_as("DELIVERY-FIRST", "deactlater").await?;
    let second = device_as("DELIVERY-SECOND", "deactlater").await?;
    step(&[&first, &second, sender]).await?;
    let mut request = create_room::v3::Request::new();
    request.is_direct = true;
    request.preset = Some(create_room::v3::RoomPreset::PrivateChat);
    request.invite = vec![first.own_user.clone()];
    request.initial_state = vec![serde_json::from_value(json!({
        "type":"m.room.encryption","state_key":"","content":{"algorithm":"m.megolm.v1.aes-sha2"}
    }))?];
    let r = sender.client.create_room(request).await?;
    let room = r.room_id();
    step(&[sender, &first]).await?;
    first.client.join_room_by_id(room).await?;
    step(&[&first, &second, sender, sender]).await?;

    async fn message(
        from: &MatrixCore,
        id: &RoomId,
        tag: &str,
    ) -> Result<matrix_sdk::ruma::OwnedEventId> {
        let sent: Value = serde_json::from_str(
            &from
                .send(
                    id.to_string(),
                    "m.room.message".into(),
                    json!({"msgtype":"m.text","body":tag}).to_string(),
                    uuid::Uuid::new_v4().to_string(),
                )
                .await?,
        )?;
        assert_eq!(sent["river_encrypted"], true);
        let event = EventId::parse(sent["event_id"].as_str().context("No event")?)?;
        assert_encrypted_wire_event(from, id, &event, tag).await?;
        Ok(event)
    }

    let baseline = message(sender, room, "baseline").await?;
    for client in [&first, &second] {
        assert_eq!(
            decrypted_event(client, room, &baseline).await?["content"]["body"],
            "baseline"
        );
    }
    step(&[sender]).await?;
    // Start a new session before the missed event. The earlier backup
    // cannot provide this key, and the other recipient devices stay offline
    // until the requesting device has recovered its own copy.
    r.discard_room_key().await?;
    let missed = message(sender, room, "old send").await?;
    let (third, store) = Box::pin(notification_device()).await?;
    step(&[&third, &third]).await?;
    assert_eq!(third.room(room.as_str())?.state(), RoomState::Joined);
    assert!(
        sender
            .client
            .encryption()
            .get_device(&third.own_user, third.client.device_id().unwrap())
            .await?
            .is_none()
    );
    // The iOS app is closed with its device registered.
    third.close(false).await?;
    drop(third);
    // Still no sender sync. No recipient syncs between these two sends.
    let current = message(sender, room, "new send").await?;
    let later = message(sender, room, "later send").await?;
    // Exercise the native notification path first, then reopen the same
    // encrypted SQLite store as the foreground app would.
    let ticket = json!({"subject":"notification-recipient","store":store,"generation":"fixture-login",
        "room_id":room,"event_id":later});
    let preview = Box::pin(crate::ios::notification(&ticket)).await?;
    assert_eq!(preview["body"], "later send");
    let config = crate::ios::configuration(store.to_str().unwrap())?.unwrap();
    let third = Box::pin(crate::ios::open(&config)).await?;
    let hidden: Value =
        serde_json::from_str(&third.notification(room.as_str(), missed.as_str()).await?)?;
    assert!(hidden.get("body").is_none());
    println!("RIVER MATRIX offline iOS store and notification sync PASS");
    for client in [&third, other] {
        for (event, body) in [(&later, "later send"), (&current, "new send")] {
            assert_eq!(
                decrypted_event(client, room, event).await?["content"]["body"],
                body
            );
        }
    }
    println!("RIVER MATRIX registered devices before sender sync PASS");
    let locked: Value = serde_json::from_str(&third.history(room.to_string(), None).await?)?;
    let old = locked["events"]
        .as_array()
        .unwrap()
        .iter()
        .find(|e| e["event_id"] == missed.as_str())
        .unwrap();
    assert_eq!(old["type"], "m.room.encrypted");
    let action = json!({"action":"request_messages","events":[{"room":room,"event":missed}]});
    let sent: Value = serde_json::from_str(&third.action(action.to_string()).await?)?;
    assert_eq!(sent["sent"], 1);
    let repeated: Value = serde_json::from_str(&third.action(action.to_string()).await?)?;
    assert_eq!(repeated["pending"], 1);
    // A pending request must survive a restart while the sender is offline.
    third.close(false).await?;
    drop(third);
    step(&[sender]).await?;
    let config = crate::ios::configuration(store.to_str().unwrap())?.unwrap();
    let third = Box::pin(crate::ios::open(&config)).await?;
    step(&[&third, sender, &third]).await?;
    let restored = decrypted_event(&third, room, &missed).await?;
    assert_eq!(restored["river_recovered"], true);
    assert_eq!(restored["content"]["body"], "old send");
    assert_eq!(restored["origin_server_ts"], old["origin_server_ts"]);
    assert_encrypted_wire_event(&third, room, &missed, "old send").await?;
    let page: Value = serde_json::from_str(&third.history(room.to_string(), None).await?)?;
    assert_eq!(
        page["events"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|e| e["content"]["body"] == "old send")
            .count(),
        1
    );
    // The two older receiving devices missed all three sends.
    for client in [&first, &second] {
        for (event, body) in [
            (&missed, "old send"),
            (&current, "new send"),
            (&later, "later send"),
        ] {
            assert_eq!(
                decrypted_event(client, room, event).await?["content"]["body"],
                body
            );
        }
    }
    r.redact(&missed, None, None).await?;
    step(&[&third]).await?;
    let page: Value = serde_json::from_str(&third.history(room.to_string(), None).await?)?;
    assert!(
        !page["events"]
            .as_array()
            .unwrap()
            .iter()
            .any(|e| e["content"]["body"] == "old send")
    );
    for core in [third, second, first] {
        core.close(true).await?;
    }
    println!("RIVER MATRIX device-only encrypted repair and redaction PASS");
    Ok(())
}
