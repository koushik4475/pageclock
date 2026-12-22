# PageClock | Offline Reading Focus Tracker, Pomodoro Timer and Study Analytics App

PageClock is an offline-first reading and focus tracker built with Flutter, Riverpod, Drift (SQLite), and fl_chart. It combines reading-session timing, Pomodoro-style focus sessions, progress analytics, customizable clock themes, and local data storage so users can track focused study without an account or cloud dependency. Native Android and iOS builds are 100% offline-first with zero server dependencies; Web runs locally by default with optional, opt-in cloud synchronization across devices. The repository also documents Android release updates and installation options.


[![PageClock CI / CD & Automated Release](https://github.com/koushik4475/pageclock/actions/workflows/ci.yml/badge.svg)](https://github.com/koushik4475/pageclock/actions/workflows/ci.yml)
[![Latest Release](https://img.shields.io/github/v/release/koushik4475/pageclock?label=Latest%20APK&color=FF7A18)](https://github.com/koushik4475/pageclock/releases/latest)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Privacy: Offline-First & Honest](https://img.shields.io/badge/Privacy-Offline--First%20%7C%20Zero%20Telemetry-green.svg)](PRIVACY_POLICY.md)

PageClock is an offline-first reading focus tracker built with Flutter, Riverpod, Drift (SQLite), and fl_chart. Zero trackers, zero behavioral telemetry, and 100% local by default.

---

## 📲 Download Latest Android APK

- **Latest Release (always up to date):** [**github.com/koushik4475/pageclock/releases/latest**](https://github.com/koushik4475/pageclock/releases/latest)
- **Direct APK Download (`v1.0.2+508`):** [**PageClock-v1.0.2+508.apk**](https://github.com/koushik4475/pageclock/releases/download/v1.0.2%2B508/PageClock-v1.0.2+508.apk)
- **SHA-256 Checksum (`v1.0.2+508`):** [**PageClock-v1.0.2+508.apk.sha256**](https://github.com/koushik4475/pageclock/releases/download/v1.0.2%2B508/PageClock-v1.0.2+508.apk.sha256)

> Already have PageClock installed on Android? Open **Settings → Check for updates** inside the app to download, verify SHA-256, and update in place.

---

## ✨ Features

- **Dual-Mode Focus Experience**: Switch seamlessly between a high-density Toggl Track timeline / entry list and a full-featured Pomodoro ring countdown.
- **Apple Mac Retro Flip Clock**: Ambient Fliqlo-style flip clock with authentic matte plates, central creasing slit, and StandBy clock mode.
- **Twelve Refined Themes**:
  - `Obsidian`: Quiet dark surfaces with an indigo glow.
  - `Porcelain`: Crisp light surfaces with refined slate.
  - `Pastel Waves`: Cream, rose, butter yellow, and sky blue.
  - `Midnight Aurora`, `Ocean Mist`, `Lavender Haze`, `Forest Grove`, `Sunset Ember`, `Rose Quartz`, `Nordic Frost`, and `Solar Citrus`.
  - `PageClock Classic`: the signature warm cream, charcoal and focus-orange brand palette.
  - Theme selection is persisted locally.
- **Offline-First Persistence & Optional Web Cloud Sync**: Powered by SQLite via Drift on mobile (100% local, no cloud sync) and partitioned local storage on Web (guest mode by default; optional cloud backup and sync via Supabase Auth & Postgres).
- **Complete Data Portability**:
  - Export formatted PDF reading reports with streaks and charts.
  - Full JSON v2 database backups with schema versioning.
  - CSV export for spreadsheets.
  - Safe import with duplicate record skipping.
- **Danger Zone Purge**: Reset all sessions or factory restore the entire app with case-insensitive typed `"confirm"` confirmation dialogues.
- **Privacy & Account Sovereignty**: In-app full account deletion that cascades and permanently removes all user authentication and cloud session data from the server, reverting the client to Guest mode.

---

## 🔄 Automated In-App Android Updates

PageClock features a built-in automated in-app update mechanism powered by GitHub Releases.

1. **Automatic Discovery**:
   - PageClock queries `api.github.com/repos/koushik4475/pageclock/releases/latest` on startup when an update check is requested. Successful results are cached for up to **five minutes**; an explicit user-initiated check can force a fresh request.
   - Update checks are non-intrusive and never interrupt an active reading session.
2. **Integrity & Security**:
   - Downloads the APK directly from GitHub Releases with live percentage and progress.
   - Computes SHA-256 hash using streaming cryptography and validates it against the published `.sha256` asset before opening the installer.
   - Rejects tampered or truncated downloads automatically.
3. **Android Package Installer**:
   - Uses the non-exported `PageClockFileProvider` subclass of AndroidX `FileProvider` and `REQUEST_INSTALL_PACKAGES` to hand the checksum-verified APK to Android's system Package Installer with temporary read access.

---

## 🏗️ Architecture

PageClock follows an offline-first, layered Flutter architecture:

- **State Management (`Riverpod`):** Reactive providers manage timer state, theme persistence, and session lifecycle without tight UI coupling.
- **Local Persistence (`Drift / SQLite`):** All reading sessions, streaks, and preferences are stored locally on-device on Android/iOS, and in partitioned local storage on Web.
- **Optional Web Sync (`Supabase`):** Web builds default to local-only Guest mode, with opt-in cloud backup and multi-device sync via Supabase Auth & Postgres.
- **In-App Updates (`PageClockFileProvider`):** Queries GitHub Releases, verifies streaming SHA-256 checksums against `.sha256` sidecars, and hands verified APKs to Android's Package Installer.

---

## 🚀 Release & CI

Production Android releases are built via tag-triggered GitHub Actions (`v*`), signed with the repository's release keystore, and published with matching `.sha256` checksums. See [docs/ANDROID_RELEASE_POLICY.md](docs/ANDROID_RELEASE_POLICY.md) for the full release policy.

## 🔐 Android Release Keystore Configuration (GitHub Actions)

To enable permanent signed releases across all builds, configure the following secrets in GitHub (**Settings > Secrets and variables > Actions**):

| Secret Name | Description | Example / Generation Command |
| :--- | :--- | :--- |
| `ANDROID_KEYSTORE_BASE64` | Base64 representation of release keystore | `base64 -w 0 release.keystore` |
| `ANDROID_KEYSTORE_PASSWORD` | Keystore password | `your_keystore_password` |
| `ANDROID_KEY_ALIAS` | Release key alias | `pageclock_key` |
| `ANDROID_KEY_PASSWORD` | Key password | `your_key_password` |

### How to Generate a Release Keystore (Run Locally Once):
```bash
keytool -genkey -v -keystore release.keystore -alias pageclock_key -keyalg RSA -keysize 2048 -validity 10000
```
Then encode it to Base64:
- **macOS / Linux:**
  ```bash
  base64 -w 0 release.keystore > keystore_base64.txt
  ```
- **Windows PowerShell:**
  ```powershell
  [Convert]::ToBase64String([IO.File]::ReadAllBytes("release.keystore")) | Out-File -Encoding ascii keystore_base64.txt
  ```
Paste the output into GitHub secret `ANDROID_KEYSTORE_BASE64`.

> **Security Guard:** If `ANDROID_KEYSTORE_BASE64` is missing, PR and development branch builds will build a debug APK without publishing. Release builds on tag `v*` will fail with an error rather than generating an untrusted throwaway keystore.

---

## 📱 Installation & Distribution

### 1. Android Installation
- **Latest GitHub Release:**
  👉 **[https://github.com/koushik4475/pageclock/releases/latest](https://github.com/koushik4475/pageclock/releases/latest)**
  Download `PageClock-v*.apk` and install.

---

### 2. iOS Installation (iPhone & iPad)
- **Free Standalone PWA:**
  1. Open the hosted web application in Safari on iOS.
  2. Tap **Share** -> **Add to Home Screen**.
  3. Launches full-screen as a standalone application.

---

## 💻 Running Locally

```bash
flutter pub get
dart run build_runner build --delete-conflicting-outputs
flutter run -d chrome
```

---

## ☁️ Web Cloud Synchronization & Data Sovereignty

PageClock Web includes an optional, privacy-respecting cloud backup and multi-device synchronization engine:

1. **Local by Default (Guest Mode)**: When using PageClock on the web, you start in an isolated guest partition. No login or network connectivity is required to track reading sessions.
2. **Optional Cloud Account**: Users may optionally sign in using Google OAuth or 6-digit email OTP (via Resend) powered by Supabase.
3. **What Syncs vs What Stays Local**:
   - **Syncs**: Only completed reading sessions and explicit tombstones sync across your devices.
   - **Stays Local**: Active/paused timers, visual themes, custom goals, and UI settings remain device-local.
4. **Opt-In Guest History Merge**: Guest reading sessions are never automatically uploaded. On first sign-in, you choose whether to merge browser history into your cloud account, keep cloud data only, or decide later.
5. **Cascading Account Deletion**: Deleting your account from the in-app account menu invokes a server-side edge function that permanently purges your identity and cascades deletion of all cloud database records. The browser client wipes local user partitions and reverts cleanly to Guest mode.
6. **Free-Tier Periodic Backup Notice**: Because the community cloud tier does not provide enterprise disaster recovery, users are advised to periodically export full offline backups (**Settings → Export JSON Backup**).

---

## ⚖️ License & Policy Compliance

- **License**: MIT License (free and open source). See [LICENSE](LICENSE).
- **Privacy Policy**: Offline-first by default. Native Android/iOS builds are 100% offline-first with zero server sync and zero telemetry. Web operates locally by default with optional, opt-in cloud synchronization. See [PRIVACY_POLICY.md](PRIVACY_POLICY.md).
