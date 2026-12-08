# OneUp

Flutter app for point tracking

### Quick links
* [Backlog](#backlog)
  * [Next](#next)
  * [Sometime](#sometime)
* [User Journeys](#user-journeys)
  * [First run pairing](#first-run-pairing)
  * [Admin access](#admin-access)
* [Deployment](#deployment)
  * [Build docker image](#build-docker-image)
  * [Run docker image](#run-docker-image)
  * [Publish docker image](#publish-docker-image)
  * [Deploy with Nix](#deploy-with-nix)
* [Dev Env](#dev-env)
  * [NixOS Dev Shell](#-nixos-dev-shell)
  * [Claude Dev](#claude-dev)
  * [VSCode for Rust Server](#vscode-for-rust-server)
  * [VSCode for Flutter UI](#vscode-for-flutter-ui)
  * [flake.nix](#flake-nix)

## Backlog

### Next
* Add points editor for admin
* Fix negative values showing up as green occassionally
* Add user profile image support

### Sometime
* API is not logging requests
* Audit log when and what
* API Swagger specification
* Support running locally only without server

## User Journeys

### First run setup
A new server has no accounts. On startup it logs a one-time setup key at the info level
(`podman logs <container>`); every restart before setup is done logs a new one.

1. Open the app and enter the server address; the web app the server serves skips this
2. The app sees the server is new and asks for the setup key and the admin username and password.
   The first account is the admin, and the key also pairs the device it's entered on
3. The key then stops working; pair every other device as below. Connecting to a server that
   requires pairing asks for a pairing code instead, and an open server connects right away

### First run pairing
Every phone, tablet and browser pairs with the server once and then has the contributor level:
reading everything and adding points and rewards.

1. On a device with admin access open `Settings > Devices > Add Device`, name the new device and
   create a one-time code; it's shown as a QR code and as text and expires after 10 minutes
2. On the new device's setup screen enter the server address and the code, or tap `Scan` to read
   both from the QR code; browsers only need the code
3. Apps keep their device token in the platform keystore; browsers get it as an HttpOnly cookie
   that page scripts can't read. The token changes every time it's used, and if an old one is
   ever used again (a sign it was copied) the device is removed
4. Removing a device under `Settings > Devices` signs it out right away

### Admin access
Managing users, roles, categories, actions and devices needs the admin username and password,
entered with `Settings > Authorize` on a paired device. It opens a 15-minute admin session tied to that device.


`AUTH_REQUIRED` is on by default: everything but health checks, setup, login and pairing needs a
paired device. Setup pairs the first device; pair the rest from it. With it off, anyone who can
reach the server can read every user and change points and rewards, and the server logs a warning
at startup.

### Pairing from the server
If no paired device is left to create codes from, print one on the server host instead. It's the
same one-time code as under `Settings > Devices`, created in the server's database while it runs:

```bash
$ podman exec <container> /app/oneup pair --name Laptop --server https://oneup.example.com
$ just pair Laptop https://oneup.example.com    # the container started by `just run image`
```

`--server` is the address the app connects to; with it the command also prints a QR code the app
can scan. Browsers only need the code. The device still needs the admin password for admin access.

## Deployment

### Build docker image
```bash
$ just build web
$ just build image
```

### Run docker image
```bash
$ just run image
```

This runs the image hardened (see below) on `http://127.0.0.1:8080` with `db/` as its data dir.

### Run hardened
The image runs as the unprivileged user `65532:65532` on port `8080`, and only `/app/data` is
writable. Run it with a read-only root filesystem, no capabilities and a memory cap, and reach it
only through your reverse proxy's network rather than publishing a host port. The only writable
paths, `/tmp` and the data volume, are mounted `noexec`, and `--read-only-tmpfs=false` drops the
exec-able `/run` and `/var/tmp` podman otherwise adds, so a dropped binary can't be run:

```bash
$ podman network create proxy        # once; attach your reverse proxy to it too
$ podman run -d --name oneup --network proxy \
    --read-only --read-only-tmpfs=false --tmpfs /tmp:rw,noexec,nosuid,nodev,size=16m \
    --cap-drop=ALL --security-opt=no-new-privileges \
    --memory=256m --pids-limit=128 \
    -v oneup-data:/app/data:noexec,nosuid,nodev ghcr.io/phr0ze/oneup:latest
```

The proxy then forwards to `http://oneup:8080`. If you must publish a port, bind it to loopback,
e.g. `-p 127.0.0.1:8080:8080`. Prefer rootless podman, so a container escape lands as an
unprivileged user rather than root.

Setup, login and pairing are rate limited per client (10 a minute) and across all clients (30 a
minute). The device token exchange has its own per-client budget (20 a minute) and no global one,
so failed logins can't stop devices from renewing their sessions. Behind a reverse proxy every
client has the proxy's address, so set `TRUST_PROXY=true` to key on the address the proxy appends
to `X-Forwarded-For` instead. Only do that when the server can't be reached except through the
proxy, or clients could fake it. With more than one proxy in front (e.g. a tunnel into Caddy), the
last one appends the hop before it rather than the client, so have it send only the client address
it resolved, e.g. Caddy's `header_up X-Forwarded-For {client_ip}` with `trusted_proxies` set.
Password hashing runs at most two at a time (64 MiB each), so the 256 MiB cap holds under load.

Every response carries a strict Content-Security-Policy (`'self'` only, `frame-ancestors 'none'`),
`X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer` and `X-Frame-Options: DENY`.
`just build web` builds with `--no-web-resources-cdn` and the Roboto font is bundled, so the web app
loads nothing from Google's CDNs. Characters Roboto lacks, such as emoji, show as boxes on the web.
Set HSTS on the proxy that terminates TLS, e.g.
`Strict-Transport-Security: max-age=31536000; includeSubDomains`.

A named volume picks up the right owner on its own. A host directory must be writable by `65532`:
`sudo chown 65532:65532 /path/to/data` for rootful podman, or add
`--userns=keep-id:uid=65532,gid=65532` to rootless podman to map your user onto it.

### Publish docker image
1. [Create a Personal Access Token (PAT) in Github](https://github.com/phR0ze/tech-docs/blob/main/src/development/version_control/github/README.md#create-pat-for-ghcr)

2. [Log into the GHCR](https://github.com/phR0ze/tech-docs/blob/main/src/development/version_control/github/README.md#log-into-the-ghcr)

3. Bump the version, which the server, image and app share, and commit it
   ```bash
   $ just bump minor   # or: patch, major
   ```

4. Build the image and Android APK, publish the image as `:<version>` and `:latest`, then tag the
   commit `v<version>`; the APK is left at `build/oneup-release.apk`
   ```bash
   $ just release      # refuses with uncommitted changes or an already tagged version
   ```

### Build Android app
Requires Android 14 or newer. Run from the [NixOS Dev Shell](#nixos-dev-shell), which provides the
Android SDK, NDK and JDK.

1. Build the APK, which is copied to `build/oneup-release.apk` (or `build/oneup-debug.apk`)
   ```bash
   $ just build android            # or: just build android debug
   ```

2. Install it on a USB-connected device with USB debugging enabled
   ```bash
   $ just install android          # or: just install android debug
   ```

3. In the app go to Settings → Server and set the server address, e.g. `http://192.168.x.x:8080`

Release builds are currently signed with the Android debug key, which is fine for sideloading.

### Deploy with Nix
Deploy using the NixOS OCI container module from [nixos-config](https://github.com/phR0ze/nixos-config/blob/main/options/services/oci/oneup).
The module creates a dedicated user, an isolated podman network, and a persistent data directory at
`/var/lib/oneup/data` mapped to `/app/data` inside the container.

The service listens on port `2002` by default (host-side) and forwards to port `8080` in the
container. Override with `services.oci.oneup.port = <port>;` in your config. The module runs the
container as its own app user (overriding the image's `65532`) with the
[hardening flags](#run-hardened).

1. Push changes to github
   ```bash
   git push origin main
   ```

2. [Publish docker image](#publish-docker-image)


3. Enable the service
   ```nix
   services.oci.oneup = { enable = true; port = 8002; };
   ```

4. Apply the configuration:
   ```bash
   sudo ./clu update system
   ```

5. Verify the service is running:
   ```bash
   sudo systemctl status podman-oneup
   ```

6. Upgrade the image being used to latest
   ```bash
   sudo podman pull ghcr.io/phr0ze/oneup:latest
   sudo systemctl restart podman-oneup
   ```

## Dev Env
The `flake.nix` file in the root of the project provides a development environment that can be set up 
running `nix develop`. The development environment is responsible for providing the correct versions 
of dependencies for this project.

Currently this is a mix of my local system and NixOS requirements for local library lookup, but I 
plan on calling out all the other dependencies eventually.

### NixOS Dev Shell
To recreate the development environment in NixOS you can simply open a shell and run:
```bash
$ cd ~/Projects/oneup
$ nix develop
```

### Claude Dev
Start Claude from the `~/Projects/oneup` directory

1. Set up a new shell to run the server
   1. First [NixOS Dev Shell](#nixos-dev-shell)
   2. Run: `just run server`

2. Set up a new shell to run the UI in Chrome
   1. First [NixOS Dev Shell](#nixos-dev-shell)
   2. Run: `just run chrome`

### VSCode Rust API
Start vscode to work on the API with:

1. Set up [NixOS Dev Shell](#nixos-dev-shell)

2. Lauch VSCode in that shell with:
   ```bash
   $ cd ~/Projects/oneup
   $ code server
   ```

### VSCode for Flutter UI

1. Set up [NixOS Dev Shell](#nixos-dev-shell)

2. Lauch VSCode in that shell with:
   ```bash
   $ cd ~/Projects/oneup
   $ code flutter
   ```

2. Build and run the flutter UI locally simply press `F5`

3. Flutter might need a clean rebuild in some cases, run:
   ```bash
   $ cd ~/Projects/oneup/flutter
   $ flutter clean
   $ flutter build linux
   ```
