# TwoOfUs

**A private space for two people.** Pair once, send encrypted messages and voice notes, start a call, or save a photo and a few words to a shared timeline.

[Run locally](#run-locally) · [Privacy](#what-stays-private) · [Key recovery](#changing-phones) · [Architecture](#architecture) · [Tests](#testing) · [Deployment](#deployment)

<p align="center">
  <img src="docs/images/login.png" width="30%" alt="TwoOfUs sign-in with email or Google" />
  &nbsp;
  <img src="docs/images/chat.png" width="30%" alt="Dark mode conversation about a sunrise hike, with voice and video call controls" />
  &nbsp;
  <img src="docs/images/backup.png" width="30%" alt="Chat key backup screen with separate save and restore actions" />
</p>
<p align="center"><sub>Sign-in · Conversation · Key recovery preview &nbsp;—&nbsp; Flutter screens rendered with sample data</sub></p>

## From pairing to a first conversation

1. **Connect.** Create two accounts on separate devices. Share the pairing PIN or scan the QR code from the other device.
2. **Verify.** Compare the 60-digit safety number in person or over another trusted channel. The verification QR code serves the same purpose. Repeat this check if the safety number changes.
3. **Chat or call.** Send messages, files and voice notes. Search the conversation, reply to a message, or switch to a voice or video call.
4. **Keep a memory.** Add a note or photo to a date on the shared timeline.

> [!IMPORTANT]
> Before reinstalling or changing phones, [check your recovery options](#changing-phones). Signing in again restores account access. Reading existing encrypted conversations also requires the original key.

## What stays private

| Data | What the devices do | What the service handles |
| --- | --- | --- |
| Messages | Encrypt before sending and decrypt after receipt | Ciphertext, nonces, sender and recipient IDs, timestamps |
| Attachments and voice notes | Encrypt each file with a fresh key and encrypt that key for the pair | Encrypted bytes, wrapped key, size, type and delivery state |
| Shared timeline | Encrypt new entries and photos | Encrypted content, dates, authorship and other entry metadata |
| Voice and video | Establish a WebRTC media connection protected by DTLS-SRTP | Signaling, call participants, status, timing and duration |
| Accounts and profiles | Store the private chat key in device secure storage | Public keys, email, username, bcrypt password hashes, pairing records and push tokens. Profile avatars are public |

The [Flutter encryption service](frontend/twoofus_flutter/lib/services/e2ee_service.dart) uses X25519 for key agreement, HKDF-SHA256 for key derivation and AES-256-GCM for authenticated encryption. The [API](backend/app/main.py) rejects new plaintext chat, attachment and diary submissions. Older records may predate these checks.

**View Once** marks media as consumed during file retrieval. The current release does not reliably enforce a single view across all access paths. Avoid relying on it for sensitive content. Recipients can also make copies, and backups may retain data.

**Trust boundaries.** The server distributes public keys, so comparing safety numbers matters. Someone with access to an unlocked device may see decrypted content. Network observers can infer timing and volume. Calls can travel through a TURN relay when a direct connection fails.

## Changing phones

**Key backup is in development.** The third screenshot previews this feature. If your build has no backup option, keep the original device and its app data intact. A password reset cannot recover your chat key.

For builds with **Chat key backup**, follow these steps.

| When | What to do |
| --- | --- |
| On the original phone | Open **Security Center → Chat key backup → Save encrypted key file**. Confirm your identity and save the file somewhere accessible outside the phone. |
| Before leaving the screen | Store the displayed recovery code separately, for example in a password manager. The code disappears when you leave. |
| On the new phone | Sign in to the same account. Open **Chat key backup**, enter the code and tap **Choose file and restore**. Reopen an old conversation to verify it before wiping the original phone. |

The preview checks the recovered key against the account’s registered public key. It needs a connection, the encrypted file and its matching code. A 2FA backup code cannot substitute for the chat recovery code. The file contains the encrypted key only. It cannot recover deleted messages or missing uploads.

## Run locally

These instructions target an **Android emulator** and a fresh checkout. Use Python 3.11, a Flutter SDK with Dart [`^3.12.1`](frontend/twoofus_flutter/pubspec.yaml), Android SDK tools and JDK 17. Run `flutter doctor` to check the mobile toolchain.

### 1. Start the API

From the repository root, create a virtual environment.

```sh
cd backend
python -m venv venv
```

Activate it with `.\venv\Scripts\Activate.ps1` in PowerShell or `source venv/bin/activate` in Bash or Zsh. Use `python3.11` when creating the virtual environment if needed.

[The environment template](backend/.env.example) targets production. For an isolated local setup, use the commands below in a shell without production credentials. They create a development configuration with a random signing secret, SQLite and database-backed uploads. The file creation step refuses to overwrite an existing `.env`.

```sh
python -m pip install -r requirements.txt
python -c "import secrets; open('.env', 'x').write('ENV=development\nRENDER=false\nDATABASE_URL=sqlite:///./dev.db\nSTORAGE_BACKEND=database\nSECRET_KEY=' + secrets.token_hex(32) + '\n')"
python -m uvicorn app.main:app --host 127.0.0.1 --port 8000 --reload
```

Open [health](http://127.0.0.1:8000/health) and check that both `db` and `storage` report `ok`. Explore [interactive API docs](http://127.0.0.1:8000/docs) or the [OpenAPI schema](http://127.0.0.1:8000/openapi.json).

### 2. Connect the Android emulator

> [!WARNING]
> The client defaults to the hosted API and can retry authentication there after a connection failure. For local-only testing, use a fresh emulator and make the temporary change below **before signing in**. Use test accounts.

In [`api_service.dart`](frontend/twoofus_flutter/lib/services/api_service.dart), temporarily replace these two constants in your local checkout. Setting `allowsDeveloperServer` to `false` skips discovery and saved server overrides.

```dart
static const String productionServerUrl = 'http://10.0.2.2:8000';
static const bool allowsDeveloperServer = false;
```

In a second terminal, start from the repository root.

```sh
cd frontend/twoofus_flutter
flutter pub get
flutter run --debug
```

Register a test account and confirm that the local API logs the request. To test pairing, repeat on a second emulator pointing to the same API. **Revert both temporary constants before committing or building a release.**

<details>
<summary>Troubleshooting and optional services</summary>

| Symptom | Check |
| --- | --- |
| Startup asks for PostgreSQL or Android attestation | Check `ENV`, `RENDER` and any inherited shell variables. Shell values take precedence over `.env`. |
| Emulator cannot reach the API | Open `http://10.0.2.2:8000/health` in the emulator browser. Its own `localhost` points back to the emulator. |
| Email codes or password resets fail | Configure an email provider using the settings in [config.py](backend/app/core/config.py). |
| Google sign-in fails | Match the Web client ID in [GoogleAuthService](frontend/twoofus_flutter/lib/services/google_auth_service.dart) to the server’s `GOOGLE_CLIENT_ID`. |
| Incoming calls only ring in the foreground | Check notification permissions, Android’s `android/app/google-services.json` and the backend’s `FIREBASE_CREDENTIALS_JSON`. |
| Calls ring but media never connects | Check microphone and camera permissions, then test TURN connectivity across two different networks. |

</details>

## Architecture

```mermaid
flowchart LR
    A["Flutter · Device A"] <-->|HTTPS and WSS| API["FastAPI · Render"]
    B["Flutter · Device B"] <-->|HTTPS and WSS| API
    A <-->|WebRTC · direct or via TURN| B
    API --> DB[("Neon PostgreSQL")]
    API --> Cache[("Redis")]
    API --> Push["Firebase Cloud Messaging"]
    API -.-> Objects["Optional S3 or R2 storage"]
```

**A message** travels through the API as ciphertext. **A call** uses the API to establish a session and WebSocket signaling to negotiate a media path. WebRTC carries the audio and video.

| Area | Technology and responsibility | Start reading |
| --- | --- | --- |
| Mobile | Flutter and Dart render the interface, poll for messages and presence, and manage local state | [App entry](frontend/twoofus_flutter/lib/main.dart) · [Chat](frontend/twoofus_flutter/lib/screens/chat_screen.dart) |
| Identity | FastAPI handles registration, JWT sessions, two-factor authentication and pairing | [Endpoints](backend/app/main.py) · [Passwords and tokens](backend/app/core/security.py) |
| Calls | WebRTC handles media, WebSockets exchange signaling, and Firebase can deliver incoming call alerts | [WebRTC client](frontend/twoofus_flutter/lib/services/webrtc_manager.dart) · [Signaling](backend/app/services/signaling_manager.py) |
| Shared state | Redis supports rate limiting, short-lived WebSocket tickets and session revocation | [Rate limiter](backend/app/core/rate_limiter.py) · [Call routes](backend/app/routes/call_signaling.py) |
| Persistence | SQLAlchemy manages application data. The storage service handles uploads in the database, on local disk or in S3-compatible storage | [Models](backend/app/models) · [Storage](backend/app/services/storage.py) · [Migrations](backend/app/core/migrations.py) |

## Testing

Run backend tests in a **disposable development environment** with the virtual environment active. Some tests create or drop tables. Keep production credentials out of the shell and `.env`. The [backend test directory](backend/tests) also contains live-service tests, so the command below selects local suites explicitly.

In a separate terminal, activate the virtual environment in `backend/`. Keep `DATABASE_URL_DIRECT` and `TEST_DATABASE_URL` unset. Use the local configuration above and override `DATABASE_URL` for this terminal only.

| Shell | Dedicated SQLite test database |
| --- | --- |
| PowerShell | `$env:DATABASE_URL = 'sqlite:///./test_local.db'` |
| Bash or Zsh | `export DATABASE_URL=sqlite:///./test_local.db` |

```sh
python -m pip install pytest
python -m pytest -q tests/test_startup_smoke.py tests/test_database_storage.py tests/test_encryption_rejection.py tests/test_media_roundtrip.py tests/test_call_signaling.py tests/test_call_signaling_ws.py
```

The PostgreSQL migration check skips unless `TEST_DATABASE_URL` points to a disposable PostgreSQL database. Run it before shipping schema changes.

From [the Flutter project](frontend/twoofus_flutter), run the analyzer and widget, service and visual regression tests.

```sh
flutter analyze
flutter test
```

**Before release**, use two physical devices to verify pairing, encrypted media, key restoration, biometric unlock and incoming calls with the app closed. Repeat a call with one phone on mobile data to exercise a different network path.

## Deployment

The [Render blueprint](render.yaml) runs FastAPI from `backend/`. Use the [production configuration checks](backend/app/core/config.py) alongside the blueprint. Store secrets in the deployment environment.

| Setting | Production configuration |
| --- | --- |
| `ENV`, `SECRET_KEY` | Use `production` and a strong, stable signing secret. The blueprint generates a secret for a new service. |
| `DATABASE_URL` | Use the pooled Neon PostgreSQL URL with TLS. If supplied, `DATABASE_URL_DIRECT` must reach the same database without pooling. Startup migrations use the direct URL when available. |
| `REDIS_URL` | Provide the Redis connection URL for shared rate limits and session coordination. Socket delivery still uses process-local connections. Verify cross-worker signaling before scaling out. |
| `ANDROID_EXPECTED_PACKAGE_NAMES`, `ANDROID_EXPECTED_SIGNING_DIGESTS` | Match the installed app’s package name and signing certificate digests. Keep attestation and strict revocation checks enabled. |
| `STORAGE_BACKEND` | The blueprint uses `database`. Include `upload_chunks` in backups. Local disk is for development. |

<details>
<summary>Optional S3 or Cloudflare R2 storage</summary>

Set `STORAGE_BACKEND=s3` and provide `S3_ENDPOINT_URL`, `S3_BUCKET`, `S3_REGION`, `S3_ACCESS_KEY_ID` and `S3_SECRET_ACCESS_KEY`. For R2, use the bucket’s S3-compatible endpoint and `S3_REGION=auto`.

Switching this setting does **not** copy existing objects. Copy and verify the files under their original keys before switching. Back up the bucket alongside the database.

</details>

### Deploy without losing data

1. **Before deploying**, confirm the database and storage targets, take a restorable backup and rehearse the migration on a copy.
2. **At startup**, the backend applies pending changes and records their versions in `schema_migrations`. Start one instance first to avoid concurrent migrations.
3. **After deploying**, check `GET /health`. An HTTP 200 alone is insufficient. Verify `db` and `storage`, then open an existing conversation and download an older attachment using a test account.
4. **If rollback is needed**, check whether the previous application version can read the current schema. Rolling back application code leaves database changes and uploaded objects in place.

### Android release

Restore the intended HTTPS server URL and the original debug configuration. Set up release signing in `android/key.properties` using the fields in [the Gradle build](frontend/twoofus_flutter/android/app/build.gradle.kts). Keep the keystore and passwords out of Git.

From `frontend/twoofus_flutter/`, run `flutter build apk --release`. The APK is written to `build/app/outputs/flutter-apk/app-release.apk`.

## License

This repository currently has no license file. Contact the maintainer for permission to reuse or redistribute the code.
