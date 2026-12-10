# River iOS releases

[River iOS TestFlight](https://github.com/jeethsuresh/river/actions/workflows/river-ios-testflight.yml)
signs `cool.gravitas.river` and delivers it to App Store Connect. A push to `main`
with a new version in `client/pubspec.yaml` starts the workflow. Increase the
build number for each release and update `changelog.json` to match. To deliver
the current release or retry a failed upload, run the workflow on `main` from
Actions. Check the build in App Store Connect before retrying an interrupted
upload because Apple reserves the build number once it accepts the delivery.

## Signing setup

Use the `ios-release` GitHub environment with a deployment branch policy for
`main`. Configure these environment secrets.

- `IOS_DISTRIBUTION_P12_BASE64` holds the base64-encoded password-protected Apple
  Distribution certificate and private key exported as a `.p12`.
- `IOS_DISTRIBUTION_P12_PASSWORD` holds the password for the `.p12` export.
- `IOS_PROVISIONING_PROFILE_BASE64` holds the base64-encoded App Store
  distribution profile for `cool.gravitas.river`, with production APNs and the
  matching distribution certificate and `group.cool.gravitas.river`.
- `IOS_NOTIFICATION_PROVISIONING_PROFILE_BASE64` holds the base64-encoded App Store
  profile for `cool.gravitas.river.NotificationService`, with the same certificate,
  River App Group and shared Keychain access.
- `IOS_ASC_KEY_BASE64` holds the base64-encoded `.p8` for an App Store Connect
  team API key with the Developer role or another role allowed to upload builds.
- `IOS_ASC_KEY_ID` and `IOS_ASC_ISSUER_ID` identify that App Store Connect key.

On macOS, pipe base64 output from a credential file directly to GitHub.

```bash
base64 -i /path/to/file | gh secret set SECRET_NAME --env ios-release --repo jeethsuresh/river
```

Set the password and IDs through the environment settings or the interactive
`gh secret set` prompt.

## Verify delivery

The Actions summary records the version, build number, and source commit after
Apple accepts the upload. In App Store Connect, open River’s TestFlight tab and
confirm that the build finishes processing. TestFlight distribution follows the
app's existing tester group configuration.

## Local notification previews

The signed app embeds `cool.gravitas.river.NotificationService`. The app and
extension share `group.cool.gravitas.river` and the app's original Keychain access
group. Before the first release with this extension:

1. In [Apple Developer identifiers](https://developer.apple.com/account/resources/identifiers/list),
   register App Group `group.cool.gravitas.river`, enable App Groups on the existing
   `cool.gravitas.river` App ID, and assign that group. Register explicit App ID
   `cool.gravitas.river.NotificationService` and assign the same group.
2. Regenerate the app's App Store distribution profile with production APNs and
   the App Group, then create an App Store profile for the extension. Select the
   existing River distribution certificate for both; no new certificate is needed.
3. Update `IOS_PROVISIONING_PROFILE_BASE64` and set
   `IOS_NOTIFICATION_PROVISIONING_PROFILE_BASE64` in the main-only `ios-release`
   environment using the base64 command above.

The release script verifies both profiles, signs both targets with the existing
permanent key, and checks the exported app/extension entitlements. Group assignment
is a one-time Developer portal step; the upload API key does not expose App Group
registration/assignment. After this setup, ordinary releases remain automatic.

Open the updated app once to migrate the existing encrypted Matrix store into
the App Group. The database key and Matrix session stay in the device-only
Keychain, available after first unlock. APNs carries event identifiers only;
Private Store sets `mutable-content: 1`. The extension fetches the event and
syncs missing encryption keys through the same Matrix device before replacing
the alert. SDK store locks and a request lock coordinate the two processes and
persist rotating credentials before another request. Logout disables previews
immediately and removes shared credentials after disconnecting the device.

Offline devices, unavailable keys, a device not yet unlocked after restart, and
iOS's extension deadline keep the generic alert. iOS notification preview
settings still control what is visible on the lock screen.

The `iOS notification previews` workflow builds the actual app and embedded
extension on every PR and runs simulator tests for replacement content, payload
validation, logout during decryption, failures and expiration. Matrix protocol
interop checks exercise actual encrypted event fetches and room-key sync.

For local iOS builds, install the Rust targets before building in Flutter or
Xcode. The app and extension build in parallel and use the same Rust toolchain.

```bash
bash scripts/matrix-toolchain.sh
rustup target add --toolchain 1.96.0 aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
```
