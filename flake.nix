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
    # include generated files being ignored by .gitignore.
    # Must be an absolute path so using Justfile to substitute here
    webDir = { url = "path:PROJECT_PATH/server/web"; flake = false; };
  };
  outputs = { self, nixpkgs, flake-utils, webDir, ... }: flake-utils.lib.eachDefaultSystem (system: let
    pkgs = import nixpkgs {
      inherit system;
      config.allowUnfree = true;
      config.android_sdk.accept_license = true;
    };

    androidSdk = pkgs.androidenv.composeAndroidPackages {
      # 36 is Flutter's default compile/target SDK; 35 is required by the jni plugin
      platformVersions = [ "35" "36" ];
      buildToolsVersions = [ "36.0.0" ];
      # Native plugin builds (e.g. jni via shared_preferences_android) need the NDK version
      # Flutter pins (flutter.ndkVersion) and CMake
      includeNDK = true;
      ndkVersions = [ "28.2.13676358" ];
      cmakeVersions = [ "3.22.1" ];
      includeSystemImages = false;
      includeEmulator = false;
    };

    # Run: `nix build .#oneup`
    # Builds the OneUp server project and stores its binary in result/bin/
    bin = pkgs.rustPlatform.buildRustPackage {
      pname = "oneup";
      version = "0.1.0";
      src = pkgs.lib.cleanSource ./server;
      cargoLock = { lockFile = ./server/Cargo.lock; };
      nativeBuildInputs = with pkgs; [ pkg-config ];
      buildInputs = with pkgs; [ openssl sqlite ];
      doCheck = false; # Optional: skip tests if needed
    };

    # Build out the app directory organized as desired and ensure we copy the actual content from the 
    # /nix/store path to get a clean copy else extra /nix/store items will end up in the Docker image
    fs = pkgs.runCommand "oneup-fs" {} ''
      mkdir -p $out/app/data $out/app/web
      cp -L ${bin}/bin/oneup-server $out/app/oneup
      cp -rL ${webDir}/* $out/app/web
    '';
  in
  {
    # Define package targets used with 'nix build .#<TARGET>' syntax
    packages.bin = bin;
    packages.fs = fs; # having a target allows for examining the result locally

    # Run: `nix build .#image`
    packages.image = pkgs.dockerTools.buildImage {
      name = "oneup";
      tag = "latest";
      copyToRoot = pkgs.buildEnv {
        name = "image-root";
        paths = [ fs ];
        pathsToLink = [ "/" ];
      };
      config = {
        Cmd = [ "/app/oneup" ];
        Env = [
          "IP=0.0.0.0"
          "PORT=80"
          "RUST_LOG=debug"
          "WEB_APP_DIR=/app/web"
          "DATABASE_URL=sqlite:///app/data/sqlite.db"
        ];
        WorkingDir = "/app";
        Volumes = { "/app/data" = {}; };
        ExposedPorts = { "80/tcp" = {}; };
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
      # * By calling out both rustc and glibc here I was able to work around a GLIBC versioning 
      #   issue I was seeing related to using rustup to install my rustc system version.
      nativeBuildInputs = with pkgs; [
        clang                 # A C language family frontend for LLVM
        lldb                  # Next gen high-performance debugger for Rust
        llvm                  # Compiler infrastructure
        llvmPackages.bintools # Use lld instead of ld

        # Rust dependencies
        pkg-config            # System dependency path resolution
        cargo                 # Rust build tooling
        rustc                 # Ensure we have Rust 1.86 or newer available
        glibc                 # System dependency for SQLx macros
        sqlx-cli              # SQLx command line tool

        # Flutter dependencies
        flutter         # Flutter 3.47 or newer

        # Flutter Linux desktop dependencies
        cmake
        ninja
        gtk3
        pcre2
        util-linux.dev

        # Android build dependencies
        jdk17
        androidSdk.androidsdk
      ];

      # Set flutter and dart SDK locations to get correct versions
      FLUTTER_ROOT="${pkgs.flutter}";
      DART_ROOT="${pkgs.flutter}/bin/cache/dart-sdk";
      CHROME_EXECUTABLE ="${pkgs.chromium}/bin/chromium";

      # Set the rust source path for rust-analyzer to be happy
      RUST_SRC_PATH = "${pkgs.rust.packages.stable.rustPlatform.rustLibSrc}";

      # Launch VSCode in the dev shell
      shellHook = ''
        # The Nix store is read-only, so Android tools can't write license acceptance files
        # there. We create a writable SDK directory at ~/.local/share/android-sdk that
        # symlinks all Nix SDK components but uses a real (writable) licenses/ directory.
        NIX_SDK="${androidSdk.androidsdk}/libexec/android-sdk"
        WRITABLE_SDK="$HOME/.local/share/android-sdk"

        # Rebuild the symlink farm if the Nix SDK path has changed (e.g. after flake update)
        if [ "$(readlink "$WRITABLE_SDK/.nix-sdk-source" 2>/dev/null)" != "$NIX_SDK" ]; then
          echo "Updating Android SDK wrapper at $WRITABLE_SDK..."
          rm -rf "$WRITABLE_SDK"
          mkdir -p "$WRITABLE_SDK"
          for item in "$NIX_SDK"/*; do
            name=$(basename "$item")
            if [ "$name" != "licenses" ]; then
              ln -sf "$item" "$WRITABLE_SDK/$name"
            fi
          done
          ln -sf "$NIX_SDK" "$WRITABLE_SDK/.nix-sdk-source"
        fi

        # Ensure licenses/ is a real writable directory (not a symlink to the store)
        if [ -L "$WRITABLE_SDK/licenses" ]; then
          rm "$WRITABLE_SDK/licenses"
        fi
        mkdir -p "$WRITABLE_SDK/licenses"

        # Pre-accept standard Android SDK licenses so flutter doctor is satisfied
        # These SHA-1 hashes are the canonical values checked by sdkmanager/flutter doctor
        printf "24333f8a63b6825ea9c5514f83c2829b004d1fee\n8933bad161af4178b1185d1a37fbf41ea5269c55\nd56f5187479451eabf01fb78af6dfcb131a6481e" \
          > "$WRITABLE_SDK/licenses/android-sdk-license"
        printf "84831b9409646a918e30573bab4c9c91346d8abd\nd975f751698a77b662f1254ddbeed3901e976f5a" \
          > "$WRITABLE_SDK/licenses/android-sdk-preview-license"

        export ANDROID_HOME="$WRITABLE_SDK"
        export ANDROID_SDK_ROOT="$WRITABLE_SDK"
        export PATH="$WRITABLE_SDK/platform-tools:$PATH"

        echo "Launch VSCode for flutter or server with 'code flutter' or 'code server'"
      '';
    };
  });
}
