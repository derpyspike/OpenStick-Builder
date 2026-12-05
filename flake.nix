{
  description = "OpenStick-Builder extras (fix-attach-apn, dongie-leds, flash tweaks, Tailscale, dongie-rs + dongie-ims) for MSM8916 4G sticks";
  # (muxtastic isn't built here yet: build_extras.sh builds it with zig, or MUXTASTIC_PREBUILT)

  # nix build .#extras      -> rootfs/ (the tree build_extras.sh stages into dist/) + files/ (source archives)
  # nix build .#dongie      -> bin/{dongie,dongie-ims} (static aarch64) + sources/*.tar.xz
  # nix develop             -> shell with the Rust/Go toolchains and linters
  # nix develop .#flash      -> flashing tools, pinned: edl, fastboot/adb, the MSM8916 loader
  # nix run .#edl -- ...     -> just edl
  #
  # Use the Nix-built dongie in a normal image build:
  #   sudo DONGIE_PREBUILT=$(nix build --print-out-paths .#dongie) ./build.sh
  # The image itself is still built by the scripts (debootstrap/chroot as root).
  # .#extras/rootfs is for looking at: the Nix store makes every file 0444, so
  # don't copy it into an image (DONGIE_PREBUILT keeps the right modes).

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, rust-overlay }:
    let
      lib = nixpkgs.lib;
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAll = f: lib.genAttrs systems (system: f (import nixpkgs {
        inherit system;
        overlays = [ (import rust-overlay) ];
        # edl ships Qualcomm loaders, so nixpkgs marks it unfree; allow that one only
        config.allowUnfreePredicate = p: builtins.elem (lib.getName p) [ "edl" "edlclient" ];
      }));

      # configs/extras/dongie-versions: KEY=value lines, shared with build_extras.sh
      versions = builtins.listToAttrs (map
        (l: let m = builtins.match "([A-Z0-9_]+)=(.*)" l; in {
          name = builtins.elemAt m 0;
          value = builtins.elemAt m 1;
        })
        (builtins.filter (l: builtins.match "[A-Z0-9_]+=.*" l != null)
          (lib.splitString "\n" (builtins.readFile ./configs/extras/dongie-versions))));

      # Update after a version bump: set to lib.fakeHash, `nix build .#extras` prints the right ones.
      hashes = {
        dongie-rs = {
          src = "sha256-ffKfggWlCZMGiAhC991h5ZWarlqpfKEAB6lWr6o6PWI=";
          cargo = "sha256-7pBs1WqBW1tgkBybG6oJbe8e9sQbZ2DSVe5q9YY4w3I=";
        };
        dongie-ims = {
          src = "sha256-03/3s3gX9SBAjRUa1ScNoVQsqw3/8HV/R36tfG3GaUI=";
          vendor = "sha256-4miYfz9gonoteifEcQuiHZFMfW5vs2GAlddD2UjFMuU=";
        };
      };

      # same tarball and sha256 as build_extras.sh downloads
      tailscale-tgz = builtins.fetchurl {
        url = "https://pkgs.tailscale.com/stable/tailscale_${versions.TAILSCALE_VERSION}_arm64.tgz";
        sha256 = versions.TAILSCALE_SHA256;
      };

      # Flashing: the edl commit and loader we flash the sticks with.
      flash = {
        # bkerler/edl, version 3.62 (2026-09-19), with its Loaders submodule
        edlRev = "1cda1a616748d608667b2d13b73a28d3197ceb45";
        edlHash = "sha256-cMb7HeaDKBRVVmt9yWwGfiAlw4J44Sl9DN8fB0lAQ7E=";
        # MSM8916 eMMC firehose loader as bundled by Basistiy/openstick-installer
        # (commit 5978163); sha256 hex 959439aa5864685999b713c3ed12ad5fa408149648b670a9a9ef77bcc9dcab14
        loaderUrl = "https://raw.githubusercontent.com/Basistiy/openstick-installer/597816370632b2cbc34c0a83d8e2030fceb802bc/loaders/prog_emmc_firehose_8916.mbn";
        loaderHash = "sha256-lZQ5qlhkaFmZtxPD7RKtX6QIFJZItnCpqe93vMncqxQ=";
      };

      tarFlags = "--sort=name --mtime=@1 --owner=0 --group=0 --numeric-owner";
    in
    {
      packages = forAll (pkgs:
        let
          rust = pkgs.rust-bin.stable.latest.minimal.override {
            targets = [ "aarch64-unknown-linux-musl" ];
          };

          dongie-rs = pkgs.stdenv.mkDerivation rec {
            pname = "dongie-rs";
            version = lib.removePrefix "v" versions.DONGIE_RS_REF;
            src = pkgs.fetchFromGitHub {
              owner = "derpyspike";
              repo = "dongie-rs";
              rev = versions.DONGIE_RS_REF;
              hash = hashes.dongie-rs.src;
            };
            cargoDeps = pkgs.rustPlatform.fetchCargoVendor {
              inherit src;
              hash = hashes.dongie-rs.cargo;
            };
            nativeBuildInputs = [ rust pkgs.rustPlatform.cargoSetupHook ];
            # the repo's .cargo/config.toml links with rust-lld, statically
            buildPhase = ''
              runHook preBuild
              cargo build --release --offline --locked --target aarch64-unknown-linux-musl
              runHook postBuild
            '';
            installPhase = ''
              runHook preInstall
              install -D -m 0755 target/aarch64-unknown-linux-musl/release/dongie $out/bin/dongie
              runHook postInstall
            '';
            dontStrip = true; # aarch64 binary, host strip can't handle it
            dontPatchELF = true;
            meta.license = lib.licenses.eupl12;
          };

          dongie-ims = pkgs.buildGoModule {
            pname = "dongie-ims";
            version = lib.removePrefix "v" versions.DONGIE_IMS_REF;
            src = pkgs.fetchFromGitHub {
              owner = "derpyspike";
              repo = "dongie-ims";
              rev = versions.DONGIE_IMS_REF;
              hash = hashes.dongie-ims.src;
            };
            vendorHash = hashes.dongie-ims.vendor;
            # dongie-ims >= 0.3.0: patch the vendored ims-go (VoLTE ESP socket),
            # as its scripts/vendor.sh does
            modPostBuild = ''
              chmod -R u+w vendor/github.com/damonto/ims-go
              patch -p1 -d vendor/github.com/damonto/ims-go < patches/ims-go-esp-numeric.patch
            '';
            env.CGO_ENABLED = 0;
            ldflags = [ "-s" "-w" ];
            # cross-compile for the stick; tests can't run on an x86 host
            preBuild = ''
              export GOOS=linux GOARCH=arm64
            '';
            doCheck = false;
            postInstall = ''
              if [ -d $out/bin/linux_arm64 ]; then
                mv $out/bin/linux_arm64/* $out/bin/ && rmdir $out/bin/linux_arm64
              fi
            '';
            dontStrip = true;
            dontPatchELF = true;
            meta.license = lib.licenses.gpl3Only;
          };

          # complete corresponding source with vendored dependencies, same layout
          # as the archives build_extras.sh writes
          dongie-sources = pkgs.runCommand "dongie-sources" { nativeBuildInputs = [ pkgs.xz ]; } ''
            mkdir -p work $out
            cp -r ${dongie-rs.src} work/dongie-rs
            cp -r ${dongie-ims.src} work/dongie-ims
            chmod -R u+w work
            # fetchCargoVendor nests the crates in source-registry-0/; use the plain
            # `cargo vendor` layout (no git dependencies in Cargo.lock)
            cp -r ${dongie-rs.cargoDeps}/source-registry-0 work/dongie-rs/vendor
            cp -r ${dongie-ims.goModules} work/dongie-ims/vendor
            chmod -R u+w work
            mkdir -p work/dongie-rs/.cargo
            printf '\n[source.crates-io]\nreplace-with = "vendored-sources"\n\n[source.vendored-sources]\ndirectory = "vendor"\n' \
              >> work/dongie-rs/.cargo/config.toml
            tar -C work ${tarFlags} -cJf $out/sources-dongie-rs-${versions.DONGIE_RS_REF}.tar.xz dongie-rs
            tar -C work ${tarFlags} -cJf $out/sources-dongie-ims-${versions.DONGIE_IMS_REF}.tar.xz dongie-ims
          '';

          dongie = pkgs.runCommand "dongie-${versions.DONGIE_RS_REF}" { } ''
            install -D -m 0755 ${dongie-rs}/bin/dongie $out/bin/dongie
            install -D -m 0755 ${dongie-ims}/bin/dongie-ims $out/bin/dongie-ims
            mkdir -p $out/sources
            cp ${dongie-sources}/*.tar.xz $out/sources/
          '';

          # runs the same scripts/build_extras.sh, with the Nix-built dongie
          # (without muxtastic and Leviculum: their builds need the network, not in the sandbox)
          extras = pkgs.runCommand "openstick-extras" { nativeBuildInputs = [ pkgs.sudo ]; } ''
            cp -r ${self} src && chmod -R u+w src && cd src
            DIST=$out/rootfs DONGIE_PREBUILT=${dongie} TAILSCALE_TGZ=${tailscale-tgz} WITH_MUXTASTIC=0 WITH_LEVICULUM=0 sh -e scripts/build_extras.sh
            mv files $out/files
          '';

          # nixpkgs' edl recipe at our commit (newer than nixpkgs': pyproject build)
          edl = pkgs.edl.overridePythonAttrs (old: {
            pname = "edlclient"; # its name in pyproject.toml
            version = "3.62-unstable-2026-09-19";
            src = pkgs.fetchFromGitHub {
              owner = "bkerler";
              repo = "edl";
              rev = flash.edlRev;
              fetchSubmodules = true;
              hash = flash.edlHash;
            };
            format = null;
            pyproject = true;
            build-system = [ pkgs.python3Packages.setuptools ];
            postPatch = "";
            dependencies = with pkgs.python3Packages; [
              pyusb pyserial docopt pycryptodome pycryptodomex lxml colorama
              capstone keystone-engine pylzma paramiko passlib requests
            ];
            propagatedBuildInputs = [ ];
            # Exscript (not in nixpkgs) is only used by the telnet helpers in
            # edlclient/Tools (enableadb, boottodwnload, sierrakeygen), not by edl
            pythonRemoveDeps = [ "Exscript" ];
            pythonRelaxDeps = true;
          });

          firehose-8916 = pkgs.fetchurl {
            name = "prog_emmc_firehose_8916.mbn";
            url = flash.loaderUrl;
            hash = flash.loaderHash;
          };
        in
        {
          inherit dongie-rs dongie-ims dongie-sources dongie extras edl firehose-8916;
          default = extras;
        });

      devShells = forAll (pkgs: {
        # Flashing and backups. pyusb in nixpkgs finds libusb by itself (no
        # LD_LIBRARY_PATH); the USB device still needs a udev rule (05c6:9008,
        # e.g. edl's Drivers/51-edl.rules) for access without root.
        # Basistiy's openstick-installer runs in here too (python main.py): it
        # uses the edl from PATH.
        flash = pkgs.mkShell {
          packages = [
            self.packages.${pkgs.stdenv.hostPlatform.system}.edl
            pkgs.android-tools # fastboot, adb, simg2img
            pkgs.usbutils
            (pkgs.python3.withPackages (p: with p; [
              pyusb pyserial docopt colorama pycryptodome pycryptodomex lxml
              capstone cryptography requests rich
            ]))
          ];
          OPENSTICK_LOADER = self.packages.${pkgs.stdenv.hostPlatform.system}.firehose-8916;
          shellHook = ''
            echo "flash tools: edl ${flash.edlRev}, $(fastboot --version | head -n 1)"
            echo "MSM8916 loader: \$OPENSTICK_LOADER (edl ... --loader=\$OPENSTICK_LOADER)"
          '';
        };
        default = pkgs.mkShell {
          packages = [
            (pkgs.rust-bin.stable.latest.default.override { targets = [ "aarch64-unknown-linux-musl" ]; })
            pkgs.go
            pkgs.zig # muxtastic's C parts (scripts/zigcc-aarch64-musl)
            pkgs.cmake
            pkgs.git
            pkgs.xz
            pkgs.shellcheck
            pkgs.actionlint
          ];
        };
      });
    };
}
