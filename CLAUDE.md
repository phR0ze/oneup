# CLAUDE.md

OneUp is a point-rewards app: a Rust/Axum server (`server/`) serves the REST API and the Flutter
web build (`flutter/`), shipped as one Nix-built container with an embedded SQLite database.

## Workflow
- Run everything inside `nix develop`; bare `just` lists the build, run and release recipes
- After changing a Freezed model in `flutter/lib/model/`, run `dart run build_runner build`
- Migrations go in `server/migrations/` (`sqlx migrate add <name>`) and apply on startup

## Versioning
One version for the server, image and app, kept in `server/Cargo.toml`; `just bump` keeps
`Cargo.lock` and `pubspec.yaml` in step and `flake.nix` reads it. After a change:
- If the current version is already tagged `v<version>`, run `just bump patch` for fixes or
  `just bump minor` for features; otherwise it's unreleased, so bump only to a higher level
- Add a line for the change under the version's heading in `CHANGELOG.md`

## Invariants
- Algorithm choices live only in `server/src/security/auth.rs`
- Endpoints that carry secrets go in `SENSITIVE_PATHS` (`routes/mod.rs`) so their bodies aren't logged
- Devices are never admins; admin needs a password session opened on a paired device
- The built-in `admin` role can't be renamed or deleted (DB triggers enforce it too)
- The CSP is strict `'self'`: bundle assets, never load them from a CDN
- Errors are `{"message": "..."}` responses via `errors::Error`

## Code patterns
- Rust: propagate with `?`, no `unwrap()` outside tests; new routes follow the existing route files
- Flutter: state changes go through `AppState`; UI in `lib/ui/`, data and API logic in `lib/providers/`
