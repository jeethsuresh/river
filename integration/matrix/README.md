# Encrypted Matrix interoperability tests

The River Matrix interoperability job runs against the CI-pinned Gravitas test server and independent modern and legacy Synapse homeservers. Both runs use temporary accounts and private container networks.

The federation regression creates an encrypted direct conversation through River’s Matrix engine and waits for the Synapse account to receive and accept the invitation. It then repeats the same checks in a conversation created on Synapse and joined by River.

- The room has encryption enabled before the recipient joins.
- Sends are rejected before joining and after leaving.
- Messages, replies and attachments reach both clients and decrypt with the expected content.
- Both homeservers return encrypted events. The test compares the downloaded attachment bytes with the original bytes.

Run from River’s repository root with the Gravitas fixture checkout pinned in `.github/workflows/gravitas.yml` at `.matrix-server`.

```sh
docker build -f .matrix-server/Dockerfile.tests -t river-matrix-server:test .matrix-server
docker build -f Dockerfile.matrix-tests -t river-matrix-client:test .
docker build --target matrix-browser-interop-client -t river-matrix-browser:test .

bash integration/matrix/run.sh river-matrix-server:test river-matrix-client:test .matrix-server river-matrix-browser:test
bash integration/matrix/run.sh river-matrix-server:test river-matrix-client:test .matrix-server '' legacy
```

The modern run checks delivery to the sender’s other device and three receiving devices. It sends an event before the new phone registers, verifies the phone, then sends twice before the next sender or recipient sync. The two older receiving devices remain offline until recovery succeeds. The test opens the iOS notification bridge against encrypted SQLite, verifies that a missing key yields no preview, and restarts the requesting device before the encrypted reply arrives. It checks for one restored message at the original timestamp, an encrypted original on the wire and no restored body after redaction.

The modern run also reopens an existing Matrix device and its encrypted SQLite history, verifies devices with the QR code in both directions, recovers history with a recovery key, and checks that Synapse can deliver a Megolm message to a newly verified memory-only device. Ending that session removes its Matrix device while leaving the original device connected. The suite also exercises encrypted browser storage and private-room access by a separate account. The legacy run exercises the federation regression with the Synapse 1.56 fixture and negotiated room versions.
