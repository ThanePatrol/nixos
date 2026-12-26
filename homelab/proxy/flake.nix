{
  description = "Development shell with python tools used random scripts and tax work";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/master";
    flake-utils.url = "github:numtide/flake-utils";
    rust-overlay.url = "github:oxalica/rust-overlay";

  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      rust-overlay,
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        overlays = [ (import rust-overlay) ];
        pkgs = import nixpkgs {
          inherit system overlays;
        };

        rustToolchain = pkgs.pkgsBuildHost.rust-bin.fromRustupToolchainFile ./rust-toolchain.toml;

        pyPkgs = with pkgs.python312Packages; [
          pip
        ];
        nativeBuildInputs = with pkgs; [
          rustToolchain
          pkg-config

          rustPlatform.bindgenHook
          boringssl
        ];

        pingoraPort = "4430";

      in
      with pkgs;
      {
        devShells.default = mkShell {
          inherit nativeBuildInputs;
          buildInputs = [
            python312
            uv
            sqlite
            cargo
            rustc
            rustfmt
            pre-commit
            rustPackages.clippy

            openssl
            pkg-config
            libsodium
            zlib
            binutils
            llvmPackages.libclang
            llvmPackages.clang
            llvmPackages.bintools
            llvmPackages.clang-tools
            cmake
          ]
          ++ pyPkgs;

          RUST_SRC_PATH = "${pkgs.latest.rustChannels.stable.rust-src}/lib/rustlib/src/rust/library";
          LIBCLANG_PATH = "${llvmPackages.libclang.lib}/lib";
          BINDGEN_EXTRA_CLANG_ARGS = "-isystem ${llvmPackages.libclang.lib}/lib/clang/${lib.getVersion clang}/include";

          # Setup compile and runtime dependencies in environment for reverse proxy development

          PROMETHEUS_PINGORA_ADDR = "127.0.0.1:9442";
          LOGIN_PINGORA_ADDR = "127.0.0.1:9443";

          PORT_SUFFIX = ":${pingoraPort}";
          LOCAL_PINGORA_ADDR = "0.0.0.0:${pingoraPort}";

          DEV_ROUTE_CONFIG = builtins.toJSON [
            {
              address = "login.zeruel.com:4430";
              target = {
                endpoint = "127.0.0.1:9443";
              };
            }
            {
              address = "jellyfin.zeruel.com:4430";
              target = {
                endpoint = "127.0.0.1:8096";
              };
            }
          ];
          DOMAIN_NAME = "zeruel.com";

          CERT_PATH = "./dev-cert.pem";
          KEY_PATH = "./dev-key.pem";

          shellHook = ''
            if [[ ! -f "$CERT_PATH" || ! -f "$KEY_PATH" ]]; then
              openssl req -x509 -newkey rsa:4096 \
                -keyout "$KEY_PATH" -out "$CERT_PATH"  \
                -sha256 -days 3650 -nodes -subj "/C=XX/ST=StateName/L=CityName/O=CompanyName/OU=CompanySectionName/CN=CommonNameOrHostname"
            fi

            set -a && source .env && set +a
          '';
        };
      }
    );
}
