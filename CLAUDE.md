# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

OneUp is a Flutter + Rust full-stack point-rewards management system. The Rust backend serves both the REST API and the compiled Flutter web app as static files. Deployment is a single Docker container with an embedded SQLite database.

## Development Environment

This project uses a NixOS flake for development. Always enter the dev shell first:

```bash
nix develop
```

The flake provides Rust, Flutter/Dart, sqlx-cli, sqlite, and other tooling.

## Build & Run Commands

### Backend (Rust)
```bash
cd server
cargo build                    # Build debug
cargo build --release          # Build release
cargo run                      # Run server (default: 0.0.0.0:8080)
cargo test                     # Run all tests
cargo test <test_name>         # Run a single test
cargo test routes::            # Run tests in a module
```

### Frontend (Flutter)
```bash
cd flutter
flutter run -d chrome          # Run as web app
flutter run                    # Run as Linux desktop
flutter build web              # Build for web
flutter build linux            # Build for Linux desktop
dart run build_runner build    # Regenerate Freezed/JSON models
dart run build_runner watch    # Watch and regenerate on change
```

### Full Stack Build & Deployment
```bash
just                         # List available commands
just build web               # Build Flutter web and copy to server/web/ (alias: flutter)
just build android [debug]   # Build Android APK (release default) to build/oneup-<mode>.apk
just build bin               # Build Rust binary only
just build fs                # Build filesystem layout for Docker
just build image             # Build Docker image via Nix and load into podman
just release                 # Build web and image, then publish (build web, build image, publish)
just install android [debug] # Build and install APK on the USB-connected device
just run [server|chrome|android|mobile|image]  # Run dev targets or the Docker container
just pair [name] [server]    # Print a pairing code (and QR) from the running container
just publish                 # Push image to ghcr.io/phr0ze/oneup
just clean [build|images]    # Remove build output or dangling images
just check deps              # Check Rust dependencies for security advisories (cargo-deny)
```

### Database
```bash
cd server
sqlx migrate run               # Apply pending migrations
sqlx migrate add <name>        # Create a new migration
```

## Architecture

### Backend (`server/`)

**`src/main.rs`** — Non-async init, custom Tokio runtime, SIGINT/SIGTERM handling, WAL checkpoint on shutdown.

**`src/cli.rs`** — Subcommands; no arguments runs the server. `pair [--name] [--server]` prints a one-time pairing code (and a QR code with `--server`) from the server's own database, to pair a device when none is left (`podman exec <container> /app/oneup pair`, `just pair`).

**`src/state/`** — `Config` (IP, port, DB URL, web dir, log level) and `State` (SQLitePool + config + in-memory setup key). State init runs migrations and, while there are no users, logs a one-time setup key for creating the first (admin) account.

**`src/routes/`** — Axum route definitions in three tiers wired in `routes/mod.rs`: public (health, login, pairing), contributor (any paired device; open to anyone if `AUTH_REQUIRED` is turned off) and admin (admin password session). Setup, login and pairing are rate limited per client and globally; the token exchange per client only, with its own budget (`routes/ratelimit.rs`, `TRUST_PROXY`). Also CORS (`CORS_ORIGINS`), security headers (strict `'self'` CSP; the web build uses `--no-web-resources-cdn` and bundles Roboto so nothing loads from Google's CDNs) and tracing middleware.

**`src/db/`** — SQLx data access layer. One module per entity (user, password, role, action, category, point, reward, apikey, device). All functions are async.

**`src/security/auth.rs`** — All algorithm choices in one place: Argon2id password hashing on the blocking pool, at most 2 at once to cap memory (legacy PBKDF2 hashes are upgraded on login; unknown users still cost a hash), HS512 JWTs (15-minute expiry), device tokens and pairing codes (stored as SHA-384 hashes).

**`src/errors/`** — Custom `Error` type that maps to HTTP status codes and JSON responses.

**`src/utils/observe.rs`** — Tracing/logging setup. Request/response bodies are logged at DEBUG level (`routes/mod.rs`), except for endpoints carrying secrets (`SENSITIVE_PATHS`: setup, login, passwords, pairing, token exchange).

**Migrations** live in `server/migrations/`. SQLx applies them automatically on startup.

### Frontend (`flutter/`)

**`lib/main.dart`** — Entry point; sets up Provider and renders `Layout()`.

**`lib/providers/appstate.dart`** — Central `AppState` provider. Manages auth token, login/logout, and API call coordination.

**`lib/providers/api.dart`** — Dio HTTP client. Uses relative URLs for web, absolute for native. An interceptor attaches the admin session JWT or a device JWT, renewing it from the device token and retrying once on a 401.

**`lib/model/`** — Immutable models generated with Freezed. After modifying any `*.freezed.dart`-adjacent model file, run `dart run build_runner build`.

**`lib/ui/`** — `layout.dart` is the main nav shell. Views under `views/` (points, rewards, settings/*).

### Database Schema

SQLite with tables: `user`, `password` (salt+hash), `role`, `user_role`, `action`, `category`, `point`, `reward`, `apikey` (JWT signing key), `device`, `device_token` (rotating token hashes), `pairing_code`. Foreign keys use CASCADE deletes. Timestamps are managed by SQLite triggers.

### API Contract

- Public: `GET /api/health` (reports `auth_required` and `setup_required`), `POST /api/setup` (setup key → first account, which is the admin, plus a device pairing for the device it's done on; works once), `POST /api/login`, `POST /api/devices/pair` (code → device token), `POST /api/devices/token` (device token → JWT + next device token)
- Device tokens rotate on every exchange (OAuth refresh token rotation); reusing an old one removes the device. Browsers pair with `cookie: true` and keep the token in an HttpOnly cookie scoped to `/api/devices/token`; apps keep it in the platform keystore
- Contributor (any paired device; open to anyone if `AUTH_REQUIRED` is turned off): reads, points and rewards, creating actions
- Admin (JWT from the admin password, tied to the device it was entered on): users, passwords, roles, categories, editing actions, devices and pairing codes
- Devices are never admins; removing a device revokes its tokens immediately
- Admin is granted by the built-in `admin` role (`role.builtin`), which can't be renamed or deleted (enforced by DB triggers too)
- Error responses: `{"message": "..."}` with appropriate HTTP status

## Code Patterns

### Rust
- Use `Result`/`Option` with `?` propagation — avoid `unwrap()` in non-test code
- Follow async/await patterns; tokio ecosystem throughout
- New routes follow the pattern in existing route files: extract `State`, validate JWT claims, call `db::` functions, return JSON

### Flutter/Dart
- Models use Freezed for immutability — always regenerate after model changes
- State changes go through `AppState` via `Provider.of<AppState>(context)`
- Keep UI components in `lib/ui/`, data/API logic in `lib/providers/`

## Environment Variables (Runtime)

| Variable        | Default                        | Purpose                                                        |
| --------------- | ------------------------------ | -------------------------------------------------------------- |
| `IP`            | `0.0.0.0`                      | Bind address                                                   |
| `PORT`          | `8080`                         | Listen port                                                    |
| `DATABASE_URL`  | `sqlite:///app/data/sqlite.db` | SQLite path                                                    |
| `WEB_APP_DIR`   | `./web`                        | Flutter web build directory                                    |
| `RUST_LOG`      | `info`                         | Log level (debug, info, warn, error)                           |
| `AUTH_REQUIRED` | `true`                         | Require a paired device for all but health/setup/login/pairing |
| `CORS_ORIGINS`  | empty (same origin only)       | Comma-separated origins (with cookies), `*` any (no cookies)   |
| `TRUST_PROXY`   | `false`                        | Rate limit by the proxy-appended `X-Forwarded-For` address     |
