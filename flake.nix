# Standard Rust dev shell with a few extras for SQLx
# - https://nixos.wiki/wiki/Rust
#
# nativeBuildInputs vs buildInputs vs packages
# - for mkShells they are all treated the same
# - [longer explanation](https://discourse.nixos.org/t/use-buildinputs-or-nativebuildinputs-for-nix-shell/8464)
{
  inputs = {
    # nixos-unstable from 2026.10.30 (matches NixOS system pin)
    nixpkgs.url = "github:nixos/nixpkgs/1c89083e451e891152365b799595cf7790a43325";
    # flake-utils from 2024.11.13
    flake-utils.url = "github:numtide/flake-utils/11707dc2f618dd54ca8739b309ec4fc024de578b";
    # The gitignored web build in server/web. Flakes need an absolute path for it, so `just build`
    # passes it with --override-input instead of writing it here; PROJECT_PATH is a placeholder.
    webDir = { url = "path:PROJECT_PATH/server/web"; flake = false; };
  };
  outputs = { self, nixpkgs, flake-utils, webDir, ... }: flake-utils.lib.eachDefaultSystem (system: let
    pkgs = import nixpkgs {
      inherit system;
      config.allowUnfree = true;
      config.android_sdk.accept_license = true;
    };

    androidSdk = pkgs.androidenv.composeAndroidPackages {
      # Flutter's default compile/target SDK; plugins are compiled against it too (see
      # flutter/android/build.gradle.kts)
      platformVersions = [ "36" ];
      buildToolsVersions = [ "36.0.0" ];
      # Native plugin builds (e.g. jni via shared_preferences_android) need the NDK version
      # Flutter pins (flutter.ndkVersion) and CMake
      includeNDK = true;
      ndkVersions = [ "28.2.13676358" ];
      cmakeVersions = [ "3.22.1" ];
      includeSystemImages = false;
      includeEmulator = false;
      # Accept every license nixpkgs knows (allowed by `android_sdk.accept_license` above). They're
      # written to the SDK's read-only licenses/, which satisfies flutter doctor and Gradle.
      extraLicenses = pkgs.lib.attrNames
        (pkgs.lib.importJSON "${pkgs.path}/pkgs/development/mobile/androidenv/repo.json").licenses;
    };
    androidHome = "${androidSdk.androidsdk}/libexec/android-sdk";

    # Run: `nix build .#oneup`
    # Builds the OneUp server project and stores its binary in result/bin/
    bin = pkgs.rustPlatform.buildRustPackage {
      pname = "oneup";
      # The one version for the server, image and app lives in server/Cargo.toml
      version = (builtins.fromTOML (builtins.readFile ./server/Cargo.toml)).package.version;
      src = pkgs.lib.cleanSource ./server;
      cargoLock = { lockFile = ./server/Cargo.lock; };
      nativeBuildInputs = with pkgs; [ pkg-config ];
      buildInputs = with pkgs; [ openssl sqlite ];
      doCheck = false; # Optional: skip tests if needed
    };

    # Unprivileged user and group the container runs as (the distroless "nonroot" ID)
    appUid = 65532;

    # Build out the app directory organized as desired and ensure we copy the actual content from the 
    # /nix/store path to get a clean copy else extra /nix/store items will end up in the Docker image
    fs = pkgs.runCommand "oneup-fs" {} ''
      mkdir -p $out/app/web
      cp -L ${bin}/bin/oneup-server $out/app/oneup
      cp -rL ${webDir}/* $out/app/web
    '';
  in
  {
    # Define package targets used with 'nix build .#<TARGET>' syntax
    packages.bin = bin;
    packages.fs = fs; # having a target allows for examining the result locally

    # Run: `nix build .#image`
    # Runs as an unprivileged user on 8080 with only /app/data writable by it, so the container
    # also works with a read-only root filesystem (see README "Run hardened")
    packages.image = pkgs.dockerTools.buildLayeredImage {
      name = "oneup";
      tag = "latest";
      contents = [ fs ];
      fakeRootCommands = ''
        mkdir -p ./app/data ./tmp
        chown ${toString appUid}:${toString appUid} ./app/data
        chmod 0700 ./app/data
        chmod 1777 ./tmp
      '';
      config = {
        Cmd = [ "/app/oneup" ];
        User = "${toString appUid}:${toString appUid}";
        Env = [
          "IP=0.0.0.0"
          "PORT=8080"           # Unprivileged port; no CAP_NET_BIND_SERVICE needed
          "RUST_LOG=info"       # Debug logs request and response bodies
          "WEB_APP_DIR=/app/web"
          "DATABASE_URL=sqlite:///app/data/sqlite.db"
          "AUTH_REQUIRED=true"  # Only paired devices may use the API
        ];
        WorkingDir = "/app";
        Volumes = { "/app/data" = {}; };
        ExposedPorts = { "8080/tcp" = {}; };
      };
    };

    # Run `nix develop`
    # Creates a development shell to work from
    devShells.default = pkgs.mkShell {

      # Supporting tooling
      packages = with pkgs; [
        bashInteractive                           # Solve for normal shell operation
        mysql-workbench                           # Useful for designing relational table EER Diagrams
        sqlitebrowser                             # Useful for examining the database
        vscode                                    # Code editor
        rust-analyzer                             # Rust Analyzer binary
        vscode-extensions.rust-lang.rust-analyzer # Rust Analyzer extension
      ];

      # Build packages
      # * No explicit glibc: its headers would come before libstdc++'s and break C++ builds of
      #   Flutter Linux plugins (`'stdlib.h' file not found`); the toolchain wrappers provide it
      nativeBuildInputs = with pkgs; [
        clang                 # A C language family frontend for LLVM
        lldb                  # Next gen high-performance debugger for Rust
        llvm                  # Compiler infrastructure
        llvmPackages.bintools # Use lld instead of ld

        # Rust dependencies
        pkg-config            # System dependency path resolution
        cargo                 # Rust build tooling
        rustc                 # Ensure we have Rust 1.86 or newer available
        sqlx-cli              # SQLx command line tool
        cargo-deny            # Dependency advisory checks (just check deps)

        # Flutter dependencies
        flutter         # Flutter 3.47 or newer

        # Flutter Linux desktop dependencies
        cmake
        ninja
        gtk3
        libsecret             # Keyring for flutter_secure_storage's device token
        pcre2
        util-linux.dev

        # Android build dependencies
        jdk                   # The default JDK (21); AGP 9.1 needs 17 or newer
        androidSdk.androidsdk # Also puts adb and the other SDK tools on PATH
      ];

      # Android SDK location for Flutter and Gradle
      ANDROID_HOME = androidHome;
      ANDROID_SDK_ROOT = androidHome;

      # Set flutter and dart SDK locations to get correct versions
      FLUTTER_ROOT="${pkgs.flutter}";
      DART_ROOT="${pkgs.flutter}/bin/cache/dart-sdk";
      CHROME_EXECUTABLE ="${pkgs.chromium}/bin/chromium";

      # Set the rust source path for rust-analyzer to be happy
      RUST_SRC_PATH = "${pkgs.rust.packages.stable.rustPlatform.rustLibSrc}";

      # Launch VSCode in the dev shell
      shellHook = ''
        echo "Launch VSCode for flutter or server with 'code flutter' or 'code server'"
      '';
    };
  });
}
