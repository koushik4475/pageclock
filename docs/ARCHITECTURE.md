# PageClock Architecture

PageClock is an **offline-first** reading and focus tracker built with Flutter, Riverpod, Drift (SQLite), and `fl_chart`. Native Android and iOS builds run 100% locally with zero server dependencies, while Web runs locally by default with optional, opt-in cloud sync via Supabase.

## Core Layers

1. **Presentation (`lib/`)**
   - Dual-mode focus UI: Toggl-style timeline/entry list and Pomodoro ring countdown, plus an ambient Fliqlo-style retro flip clock.
   - Twelve persisted themes (`Obsidian`, `Porcelain`, `PageClock Classic`, etc.).
2. **State Management (`Riverpod`)**
   - Reactive providers manage active timer state, theme selection, and session lifecycle without coupling UI widgets to storage details.
3. **Local Persistence (`Drift` / `SQLite`)**
   - Structured local database for reading sessions, streaks, and preferences on mobile, and partitioned local storage on Web.
   - Supports versioned JSON v2 backups, CSV export, PDF report generation, and duplicate-safe imports.
4. **Optional Web Sync (`Supabase`)**
   - Guest mode by default; opt-in Supabase Auth & Postgres sync for cross-device web backups, with cascading in-app account deletion.
5. **In-App Android Updates (`PageClockFileProvider`)**
   - Queries GitHub Releases (`/releases/latest`), streams the APK download, verifies its SHA-256 hash against the published `.sha256` asset, and hands the verified APK to Android's Package Installer.
