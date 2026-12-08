set shell := ["bash", "-c"]

# Colors fall back to empty strings when there is no terminal (e.g. CI or scripts)
red := `tput setaf 1 2>/dev/null || true`
green := `tput setaf 2 2>/dev/null || true`
yellow := `tput setaf 3 2>/dev/null || true`
cyan := `tput setaf 6 2>/dev/null || true`
nc   := `tput sgr0 2>/dev/null || true`
project_path := `pwd`
# The one version for the server, image and app; `just bump` changes it
version := `sed -n 's/^version = "\(.*\)"$/\1/p' server/Cargo.toml | head -n1`
just := just_executable()

# List available commands
default:
    @{{just}} --list --unsorted

# Build a target: just build [android [release|debug]|web|bin|fs|image]
build target mode='release':
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{target}}" in
      android)
        [[ "{{mode}}" =~ ^(release|debug)$ ]] || { echo "{{red}}Unknown mode: {{mode}} (use release or debug){{nc}}"; exit 1; }
        echo "{{cyan}}:: Building flutter Android APK ({{mode}})...{{nc}}"
        (cd flutter && flutter build apk --{{mode}})
        mkdir -p build
        cp flutter/build/app/outputs/flutter-apk/app-{{mode}}.apk build/oneup-{{mode}}.apk
        echo " > APK at {{cyan}}build/oneup-{{mode}}.apk{{nc}}"
        ;;
      web|flutter)
        echo "{{cyan}}:: Building flutter web app (release mode)...{{nc}}"
        # Bundle CanvasKit instead of loading it from gstatic, so the server's CSP can stay 'self'
        (cd flutter && flutter build web --release --no-web-resources-cdn)
        echo " > Staging web files at {{cyan}}server/web{{nc}}..."
        rm -rf server/web
        cp -r flutter/build/web server/web
        ;;
      bin)
        echo "{{cyan}}:: Building the rust binary for dockerization...{{nc}}"
        {{just}} _nix-build bin
        ;;
      fs)
        echo "{{cyan}}:: Building the file system for dockerization...{{nc}}"
        {{just}} _nix-build fs
        ;;
      image)
        echo "{{cyan}}:: Building the docker image...{{nc}}"
        {{just}} _nix-build image
        podman load < result
        {{just}} clean images
        ;;
      *)
        echo "{{red}}Unknown build target: {{target}}{{nc}}"
        echo "Usage: just build [android [release|debug]|web|bin|fs|image]"
        exit 1
        ;;
    esac

# Install a build on a USB-connected device: just install android [release|debug]
install target mode='release':
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{target}}" in
      android)
        {{just}} build android {{mode}}
        echo "{{cyan}}:: Installing Android APK ({{mode}}) on connected device...{{nc}}"
        adb install -r build/oneup-{{mode}}.apk
        ;;
      *)
        echo "{{red}}Unknown install target: {{target}}{{nc}}"
        echo "Usage: just install android [release|debug]"
        exit 1
        ;;
    esac

# Run the app: just run [server|chrome|android|mobile|image]
run target='image':
    #!/usr/bin/env bash
    case "{{target}}" in
      server)
        echo "{{cyan}}:: Running server locally...{{nc}}"
        cd server && cargo run
        ;;
      chrome)
        echo "{{cyan}}:: Running flutter dev server with hot reload in Chrome...{{nc}}"
        cd flutter && flutter run -d chrome --web-port=5555 --dart-define=API_BASE_URL=http://localhost:8080
        ;;
      android)
        echo "{{cyan}}:: Running flutter on connected Android device...{{nc}}"
        serial=$(adb get-serialno 2>/dev/null) || { echo "{{red}}No single Android device connected (see 'adb devices'){{nc}}"; exit 1; }
        cd flutter && flutter run -d "$serial"
        ;;
      mobile)
        echo "{{cyan}}:: Running flutter Linux desktop at mobile size (345x673)...{{nc}}"
        cd flutter && ONEUP_MOBILE=1 flutter run -d linux
        ;;
      image)
        echo "{{cyan}}:: Running docker image...{{nc}}"
        # keep-id maps your user to the container's so it can write the bind-mounted db/. The only
        # writable paths (/tmp and db/) are noexec, and --read-only-tmpfs=false drops podman's
        # default exec-able /run and /var/tmp tmpfs, so nothing dropped in can be run
        podman run --rm --read-only --read-only-tmpfs=false \
          --tmpfs /tmp:rw,noexec,nosuid,nodev,size=16m \
          --cap-drop=ALL --security-opt=no-new-privileges \
          --memory=256m --pids-limit=128 --userns=keep-id:uid=65532,gid=65532 \
          -v "{{project_path}}/db:/app/data:noexec,nosuid,nodev" -p 127.0.0.1:8080:8080 oneup
        ;;
      *)
        echo "{{red}}Unknown run target: {{target}}{{nc}}"
        echo "Usage: just run [server|chrome|android|mobile|image]"
        exit 1
        ;;
    esac

# Print a pairing code and QR code from the running container: just pair [name] [server-address]
[positional-arguments]
pair name='New device' server='':
    #!/usr/bin/env bash
    set -euo pipefail
    id=$(podman ps --format '{{{{.ID}} {{{{.Image}}' | awk '$2 ~ /(^|\/)oneup(:|$)/ {print $1; exit}')
    [[ -n "$id" ]] || { echo "{{red}}No running oneup container (start one with 'just run image'){{nc}}"; exit 1; }
    args=(pair --name "${1:-New device}")
    [[ -n "${2:-}" ]] && args+=(--server "$2")
    podman exec "$id" /app/oneup "${args[@]}"

# Run checks: just check [deps]
check target='deps':
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{target}}" in
      deps)
        echo "{{cyan}}:: Checking Rust dependencies for security advisories...{{nc}}"
        (cd server && cargo deny check advisories)
        ;;
      *)
        echo "{{red}}Unknown check target: {{target}}{{nc}}"
        echo "Usage: just check [deps]"
        exit 1
        ;;
    esac

# Bump the version of the server, image and app: just bump [patch|minor|major]
bump level='patch':
    #!/usr/bin/env bash
    set -euo pipefail
    IFS=. read -r major minor patch <<< "{{version}}"
    case "{{level}}" in
      major) major=$((major + 1)); minor=0; patch=0 ;;
      minor) minor=$((minor + 1)); patch=0 ;;
      patch) patch=$((patch + 1)) ;;
      *) echo "{{red}}Unknown level: {{level}}{{nc}}"; echo "Usage: just bump [patch|minor|major]"; exit 1 ;;
    esac
    new="$major.$minor.$patch"
    # The app's build number goes up with every bump so Android installs it as an upgrade
    build=$(sed -n 's/^version: .*+\([0-9]*\)$/\1/p' flutter/pubspec.yaml)
    build=$((build + 1))
    sed -i "0,/^version = \".*\"$/s//version = \"$new\"/" server/Cargo.toml
    sed -i "/^name = \"oneup-server\"$/{n;s/^version = \".*\"$/version = \"$new\"/}" server/Cargo.lock
    sed -i "s/^version: .*/version: $new+$build/" flutter/pubspec.yaml
    echo "{{cyan}}:: Bumped {{version}} -> $new{{nc}} (app build $build)"

# Publish the docker image to ghcr.io as the current version and latest
publish:
    @echo "{{cyan}}:: Publishing image {{version}} on Github...{{nc}}"
    podman tag oneup ghcr.io/phr0ze/oneup:{{version}}
    podman tag oneup ghcr.io/phr0ze/oneup:latest
    podman push ghcr.io/phr0ze/oneup:{{version}}
    podman push ghcr.io/phr0ze/oneup:latest

# Build the web app, image and Android APK from a clean, untagged version, publish the image and tag it v<version>
release:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ -z "$(git status --porcelain)" ]] || { echo "{{red}}Commit or stash changes before releasing{{nc}}"; exit 1; }
    ! git rev-parse -q --verify "refs/tags/v{{version}}" >/dev/null \
      || { echo "{{red}}v{{version}} is already released; run 'just bump' first{{nc}}"; exit 1; }
    # Build everything before publishing anything, so a failed build publishes nothing
    {{just}} build web
    {{just}} build image
    {{just}} build android
    {{just}} publish
    git tag "v{{version}}"
    echo "{{green}}:: Released ghcr.io/phr0ze/oneup:{{version}}, tagged v{{version}} locally{{nc}}"
    echo " > APK at {{cyan}}build/oneup-release.apk{{nc}}"
    echo " > Update the digest and hash pinned in nixos-config from:"
    echo "   {{cyan}}nix run nixpkgs#nix-prefetch-docker -- --image-name ghcr.io/phr0ze/oneup --image-tag {{version}}{{nc}}"

# Load the built image into dive for viewing the fs
dive:
    @echo "{{cyan}}:: Load the image result into dive for viewing the fs...{{nc}}"
    nix-shell -p dive --run "dive --source docker-archive <(gunzip -c result)"

# Remove artifacts: just clean [build|images]
clean target='build':
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{target}}" in
      build)
        echo "{{cyan}}:: Removing build output (build/, result)...{{nc}}"
        rm -rf build result
        ;;
      images)
        echo "{{cyan}}:: Removing dangling docker images...{{nc}}"
        podman images -f "dangling=true" -q | xargs -r podman rmi
        ;;
      *)
        echo "{{red}}Unknown clean target: {{target}}{{nc}}"
        echo "Usage: just clean [build|images]"
        exit 1
        ;;
    esac

# Run `nix build .#<target>` with the project path injected into the flake. The flake needs an
# absolute path for the gitignored server/web input; the original flake files are always restored.
_nix-build target:
    #!/usr/bin/env bash
    set -euo pipefail
    backup=$(mktemp -d)
    cp flake.nix flake.lock "$backup/"
    trap 'cp "$backup/flake.nix" "$backup/flake.lock" . && rm -rf "$backup"' EXIT
    sed -i 's|PROJECT_PATH|{{project_path}}|g' flake.nix
    nix build .#{{target}}
