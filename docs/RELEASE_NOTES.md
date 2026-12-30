# River 0.20.0 (Android build 57)

- Verified devices can pick up new encrypted messages sent while they were offline, including before the sender’s next sync.
- Chats and threads hide messages this device cannot open. Messages appear in their original position when recovered.
- Choose Request missing messages in the conversation menu to ask senders for encrypted copies. Recovery needs an approved device with access to the original.

# River 0.18.0 (Android build 55)

- New encrypted messages go only to devices signed by their owner. Verify your device before sending or receiving these messages.
- Reset encryption with your Gravitas password to sign out other Matrix sessions and get a new recovery key. Older messages may be lost if this device lacks their keys.
- Review a contact’s changed encryption identity before sending in each affected chat.

# River 0.17.0 (Android build 53)

- Name this device during setup and rename recent sessions in Encryption and devices.
- Sign in with a QR code from a verified River device. Approve the sign-in and trust the device to sync available encrypted history.
- Verify a session directly from grouped encrypted messages, or choose unencrypted sending for new messages in supported private conversations.
- See each device’s last observed send mode in Members. Older messages may lack device details.
