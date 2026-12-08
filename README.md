# Cipher

A private, end-to-end encrypted messaging app for Android and iOS, paired with a lightweight Go relay server. Message content is encrypted on the device; the relay only routes and temporarily stores ciphertext.

---

## How It Works

1. Each account is a Curve25519 (X25519) keypair generated on the device. The public key is the account's identity; there are no usernames or phone numbers.
2. Every payload is encrypted with the recipient's public key and the sender's private key (NaCl `crypto_box`) before it leaves the device.
3. To connect, the app proves to the relay that it holds the private key for its public key, using a challenge-response that never decrypts anything the relay sends.
4. The relay delivers the ciphertext immediately if the recipient is online, or queues it in PostgreSQL.
5. Queued messages are pushed when the recipient reconnects and deleted once the recipient's app confirms it processed each one. Undelivered messages expire after 7 days.

---

## Features

### Messaging
- End-to-end encrypted text messages (NaCl box: X25519 + XSalsa20 + Poly1305) with a random 24-byte nonce per message
- Delivery status: sending → delivered (the relay accepted or queued the message) → read
- Encrypted read receipts
- Tap a failed 1:1 message to retry it

### Contacts
- Add contacts by public key or by scanning their QR code
- Contact request flow (pending / accepted / blocked); messages to someone who hasn't accepted yet are held on the device and sent on acceptance
- Only someone you sent a request to can accept it; messages from strangers and blocked contacts are dropped
- Block and unblock contacts
- Local aliases; a contact's chosen nickname only replaces a placeholder alias, never one you set

### Group Chats
- Create encrypted groups from accepted contacts
- Messages are encrypted separately for each member (no shared group key)
- Per-member group read receipts
- Only admins can rename the group, change its picture, or add and remove members, and every member's device enforces this
- Invite new members with a QR code that carries a secret invite token; the admin's device only accepts join requests that present it
- Leave a group at any time; the other members are notified

### Disappearing Messages
- Per-contact auto-delete timer (5 min, 10 min, 1 h, 24 h, 7 days, 30 days), with a per-account default for new contacts
- Expired messages are deleted from the local database within about 30 seconds while the app runs, with SQLite `secure_delete` enabled
- The timer is local to your device and doesn't apply to group chats

### App Lock
- Biometric or device PIN/passcode authentication
- Configurable lock timeout when the app is backgrounded
- App content is covered whenever the app leaves the foreground, so it doesn't appear in the app switcher; on Android, screenshots are blocked (FLAG_SECURE) while the lock is on
- Turning the lock off requires authenticating
- Per-account setting

### Tor Integration
- Optional routing of the relay connection through an embedded Tor client, via its local SOCKS5 proxy; the relay's hostname is resolved by Tor
- Fails closed: while Tor is enabled but not ready, the app stays offline instead of connecting directly
- Per-account setting; Tor is started and stopped as you switch accounts

### Traffic Masking
- Sends dummy frames at random intervals of 30–120 seconds
- Dummy frames copy the size distribution of your real outgoing frames, and the relay acknowledges them just like real messages, so a network observer can't tell them apart by size or by the reply
- The relay knows which frames are dummies (it has to discard them); masking protects against network observers, not against the relay

### Multi-Account Support
- Create or import multiple accounts (keypairs)
- Each account has its own encrypted SQLite database and settings
- Switching accounts wipes the previous account's private key from memory and closes its database

### Profile
- Display nickname shared with contacts when a request is sent or accepted
- Profile pictures, re-encoded as small JPEGs (which strips EXIF metadata) and sent end-to-end encrypted
- QR code for easy contact sharing

---

## Architecture

```
┌─────────────────────────────┐        ┌──────────────────────────────────┐
│     Flutter Mobile App      │        │         Go Relay Server          │
│                             │        │                                  │
│  ┌──────────┐  ┌──────────┐ │  WSS   │  ┌────────┐   ┌───────────────┐  │
│  │  Crypto  │  │   Drift  │ │◄──────►│  │  Hub   │   │  PostgreSQL   │  │
│  │ (sodium) │  │ SQLite3MC│ │        │  │ Router │──►│ Offline Queue │  │
│  └──────────┘  └──────────┘ │        │  └────────┘   └───────────────┘  │
│  ┌──────────────────────┐   │        │                                  │
│  │  FlutterSecureStorage│   │        │  - Routes ciphertext only        │
│  │  (Keychain/Keystore) │   │        │  - Key-possession login          │
│  └──────────────────────┘   │        │  - Per-IP and per-connection     │
└─────────────────────────────┘        │    rate limits                   │
                                       └──────────────────────────────────┘
```

### Flutter App Stack
- **State management**: Riverpod (Notifier, AsyncNotifier, StreamProvider, family modifiers)
- **Database**: Drift on SQLite3 Multiple Ciphers (encrypted with its default cipher, ChaCha20-Poly1305), one file per account
- **Cryptography**: libsodium via `sodium_libs` (sumo build)
- **Secure storage**: `flutter_secure_storage` (Android Keystore / iOS Keychain)
- **Networking**: `dart:io` WebSocket, optionally through Tor's SOCKS5 proxy (`tor`, `socks5_proxy`)
- **Navigation**: named routes with `CupertinoPageRoute`

### Relay Server Stack
- **Language**: Go
- **WebSocket**: Gorilla WebSocket
- **Database**: PostgreSQL via `pgx` (connection pool)
- **Pattern**: Hub & Spoke — one routing goroutine, plus a read and a write goroutine per client

---

## Project Structure

```
/                        # Flutter mobile app
├── lib/
│   ├── main.dart
│   ├── core/
│   │   ├── app_router.dart          # Named route definitions
│   │   ├── providers.dart           # Riverpod provider setup
│   │   ├── database/                # Drift tables & migrations
│   │   ├── network/                 # WebSocket service, connection controller, message handler
│   │   └── security/                # Crypto service, secure storage service
│   └── features/
│       ├── app_lock/                # Biometric lock
│       ├── chat/                    # 1-to-1 chat screen & controller
│       ├── contacts/                # Contact management
│       ├── disappearing_messages/   # Auto-delete service
│       ├── groups/                  # Group chat screen, controller & repository
│       ├── key_management/          # Keypair generation & account switching
│       ├── main/                    # Home screen (chats + groups list)
│       ├── mask_traffic/            # Dummy traffic service
│       ├── profile/                 # Profile screen & QR display
│       └── tor/                     # Tor bootstrap & provider
├── assets/
└── pubspec.yaml
```

---

## Setup

### Prerequisites
- Flutter SDK `^3.11.1`
- Go `1.26.1+`
- PostgreSQL

### Relay Server

```bash
cd Secure-Relay-Server   # the separate relay repository
# create .env with APP_SECRET and the DB_* values (see the relay's README)
go run .
```

The server listens on `:8080` and expects TLS to be terminated by a reverse proxy in front of it.

To run it locally with only Docker installed, run this from the folder that holds both repositories (create `Cipher/.env` first, see below):

```bash
docker network create cipher
docker run -d --name cipher-db --network cipher -v cipher-db-data:/var/lib/postgresql/data \
  -e POSTGRES_USER=relay -e POSTGRES_PASSWORD=relay -e POSTGRES_DB=relay postgres:17
docker build -t secure-relay Secure-Relay-Server
docker run -d --name relay --network cipher -p 8080:8080 --env-file Cipher/.env \
  -e DB_HOST=cipher-db -e DB_PORT=5432 -e DB_USER=relay -e DB_PASSWORD=relay -e DB_NAME=relay \
  -e DB_SSLMODE=disable -e TRUSTED_PROXY_HOPS=0 secure-relay
```

`--env-file Cipher/.env` gives the relay the app's `APP_SECRET`. If that value changes, recreate the `relay` container. After a reboot, start both containers again with `docker start cipher-db relay`.

### Flutter App

```bash
cd Cipher
echo "APP_SECRET=<same value as the relay>" > .env
flutter pub get
flutter run
```

The app connects to the production relay unless a build passes another URL in `RELAY_URL`:

```bash
flutter run --dart-define=RELAY_URL=ws://10.0.2.2:8080/ws   # local relay, Android emulator
flutter run --dart-define=RELAY_URL=ws://<computer's LAN IP>:8080/ws   # local relay, physical device
```

A local relay has no TLS, so its URL starts with `ws://`. Turn Tor off in the app to reach it, because Tor can't reach a local network.

---

## Security Notes

- **Private keys** are stored in the OS keychain/Keystore via `flutter_secure_storage`. At login the key is loaded into a libsodium `SecureKey` (guarded, locked memory) and kept there for the session; it is wiped on logout, account switch and account deletion. Temporary buffers holding key bytes or plaintext are zeroed after use.
- **Relay login** uses a challenge-response: the relay sends an ephemeral X25519 key and a random challenge, and the app answers with a BLAKE2b MAC keyed from a `crypto_kx` key exchange. The app never decrypts data chosen by the relay.
- **Database encryption**: each account has a separate SQLite3 Multiple Ciphers database keyed with a random 32-byte secret from secure storage. The app refuses to open a database if the encryption library isn't linked. Deleting an account deletes the database and its key.
- **The shared `APP_SECRET`** ships inside the app, so it only keeps casual clients off the relay; per-user authentication is the challenge-response above.
- **What the relay can see**: who messages whom, when, ciphertext sizes, group IDs and member lists, and the client IP (unless Tor is on). It cannot read content.
- **Not provided**: forward secrecy (static keys; a leaked private key decrypts recorded past traffic), key-fingerprint verification, message padding, and multi-device support.
- **Logging**: `debugPrint` is silenced in release builds.

---

## Message Protocol

All frames are JSON over the WebSocket.

### Relay frames

| Type | Direction | Description |
|------|-----------|-------------|
| `challenge` | relay → app | Ephemeral X25519 public key and random challenge |
| `challenge_response` | app → relay | Login proof (BLAKE2b MAC of the challenge) |
| `auth_ok` | relay → app | Login accepted; nothing is routed before this |
| `message` | both | 1:1 ciphertext: `message_id`, `sender_pub_key`, `recipient_pub_key`, `encrypted_blob`; from the relay also `group_id` for group messages and `queued: true` for messages from the offline queue |
| `group_message` | app → relay | One ciphertext per member in `recipients`; the relay fans it out |
| `ack` | relay → app | The relay delivered or queued `message_id` |
| `received` | app → relay | The app processed a queued message; the relay deletes it |
| `dummy` | app → relay | Cover traffic; acknowledged and discarded |

### Encrypted payload types (inside `encrypted_blob`)

| Type | Description |
|------|-------------|
| `text` | Regular chat message |
| `contact_request` | Contact request sent after scanning a QR code (includes nickname) |
| `profile_sync` | Nickname sent when adding a contact by public key |
| `contact_request_accepted` | Acceptance with nickname |
| `messages_read` | Read receipt (array of message IDs) |
| `profile_pic_update` | Profile picture (base64 JPEG) or its removal |
| `group_invite` | Group metadata and member list, sent by the admin |
| `group_join_request` | Join request from a scanned group QR code, with its invite token |
| `group_text` | Group message, encrypted separately for each member |
| `group_update` | Rename, member added/removed/left, group picture, read receipt |
