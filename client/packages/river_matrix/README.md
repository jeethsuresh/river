# River Matrix adapter

River's local adapter uses Matrix Rust SDK 0.19.1 and Flutter Rust Bridge 2.13.0. It supplies the standard Matrix account/device, room, sync, timeline and encryption paths while River retains its Flutter UI and Gravitas contacts, publishing and calls.

Android, iOS, macOS, Windows and Linux bundle the native Rust library through Cargokit. Flutter web loads the same core as WebAssembly and uses IndexedDB. CI builds each platform. Rust is pinned to 1.96.0; the application and package Dart lockfiles and Rust Cargo.lock are tracked.

The bridge exposes asynchronous operations and an opaque session handle. Browser Matrix/IndexedDB objects stay on the browser event loop. No unsafe Send/Sync implementation is used. Native clients use the encrypted SQLite store; browsers use the encrypted IndexedDB store. The per-account store passphrase and Matrix session are held by Flutter secure storage. River's Go relay brokers a one-use, proof-bound SSO login token and carries encrypted device-link envelopes. It receives no Matrix access token or encryption secret.

River device codes use a five-minute request ID, the River origin, purpose, target name and a random 256-bit key. A separate local verifier protects grant redemption. The target and scanner exchange AES-GCM envelopes with fresh nonces and authenticated request, origin, purpose, name and step. Both check issuer and account. The SDK adapter checks the other device ID and Ed25519 fingerprint against the selected self-verification request before transmitting or accepting the SDK QR payload. The scanner confirms trust after reciprocation. Manual Matrix QR and SAS remain available independently.

QR verification advertises `m.qr_code.show.v1`, `m.qr_code.scan.v1` and `m.reciprocate.v1`, with SAS number comparison as a fallback. The SDK validates binary QR transaction/device/master keys and requires confirmation on the displaying device before it trusts the other device. Cross-signing, encrypted secret sharing, secret storage and encrypted room-key backups use the SDK implementations. Verification is restricted to the current user's own devices. Image scanning works on all six platforms; camera availability depends on the device and browser. Native camera capture removes the plugin's temporary frame immediately after reading it.

## Encrypted delivery and recovery

Before sending chat messages, stickers or attachments to an encrypted room, River refreshes device keys for the SDK's active members, including the local account. The SDK uses identity-based Megolm sharing. A device must have registered its encryption keys and be signed by its owner's current Matrix identity. The sender cannot guarantee that a device has already synced, that a remote server will deliver queued keys, or that a later login can open earlier messages.

River keeps missing ciphertext in the account cache and retries when keys arrive. **Request missing messages** asks for individual copies of loaded events. Both directions use the Matrix SDK's encrypted Olm to-device transport. Neither event goes into the room timeline.

- `cool.gravitas.river.request_message.v1` contains a `reference` with the original room, event and Megolm session IDs, the public cross-signing master keys of both accounts and a random request UUID. River looks up the original on the homeserver to determine the sender and targets that account's approved devices.
- `cool.gravitas.river.reencrypted_message.v1` echoes the reference and includes only the original message or sticker type and content in `copy`. The sender's verified device checks its own decrypted original, redaction status and membership. The requester must have the same join event at the time of the message and now. Even a membership profile update can prevent recovery. The reply goes only to the requesting device.
- Both ends require an SDK-authenticated Olm envelope, current matching device key, an owner-signed peer device and no known identity verification violation. A changed identity needs the same per-room approval as a new send. Replacing either identity invalidates the outstanding request. The receiving device also checks the pending request, room, original sender, event and session. Pending requests and replies use the local device's encrypted store. Duplicate replies cannot add a new timeline row, overwrite readable content or restore a known redaction.

These events never forward a room session key or trigger an unencrypted send. Older clients can continue using ordinary Matrix key sharing. If a sender has no compatible verified device with access, the message stays hidden.

## Building and testing

Build web assets from the locked sources before building the Flutter application.

```sh
bash scripts/matrix-toolchain.sh
rustup target add wasm32-unknown-unknown --toolchain 1.96.0
cargo install --locked wasm-bindgen-cli --version 0.2.129
bash scripts/build-matrix-web.sh
cd client
flutter pub get --enforce-lockfile
bash ../scripts/build-river-web.sh --release --no-pub --no-web-resources-cdn
```

Run Rust tests with `cargo test --locked --manifest-path client/packages/river_matrix/rust/Cargo.toml --lib`. The real three-device QR/backup/attachment test runs separately in the private-CA Gravitas fixture using `integration/matrix/run.sh`, and is an explicit CI prerequisite for shipping. It also verifies automatic replacement joins, direct-chat routing, encrypted history, declined replacements, unrelated-room and encryption-downgrade rejection, and existing unencrypted DMs with a non-owner participant, authorized creator upgrades, encrypted reopens, unchanged power levels, and encrypted new-DM messages on the wire. A real-time Chromium test also reopens encrypted IndexedDB state, scans a QR image painted by River, and verifies QR-only historical decryption and encrypted attachment bytes. Its test trust root and test password exist only in test code.

Cargokit retains its upstream MIT license. Local patches pin the numbered Rust toolchain and recognize numbered installed toolchains. The adapter is Apache-2.0; see LICENSE and NOTICE.
