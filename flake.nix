{
  description = "Moli — headless browser for AI agents: Nix package, dev shell and NixOS module";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # Vendors cargo dependencies (including the `[patch.crates-io]` git ones)
    # and caches dependency artifacts.
    crane.url = "github:ipetkov/crane";

    # Pins the Rust toolchain to the version in ./rust-toolchain (1.96.1).
    fenix = {
      url = "github:nix-community/fenix";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.rust-analyzer-src.follows = "";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      crane,
      fenix,
    }:
    let
      inherit (nixpkgs) lib;
      inherit (lib) genAttrs;

      # Everything targets x86_64-linux: the pinned rusty_v8 prebuilt artifacts
      # (nix/v8-artifacts.nix) and the workspace build requirements are only
      # wired up for it. Widen this (and the artifact pinning) to support more
      # systems.
      systems = [ "x86_64-linux" ];

      # Merges each system's outputs into the top-level flake schema
      # (`packages.<system>`, `checks.<system>`, ...).
      eachSystem =
        systems: f:
        let
          op =
            attrs: system:
            let
              ret = f system;
              op =
                attrs: key:
                attrs
                // {
                  ${key} = (attrs.${key} or { }) // {
                    ${system} = ret.${key};
                  };
                };
            in
            builtins.foldl' op attrs (builtins.attrNames ret);
        in
        builtins.foldl' op { } systems;

      perSystem =
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};

          # The Rust build never reads this repository's Nix packaging, so keep
          # it out of its source: editing `nix/`, `.github/`, `flake.nix` or
          # `flake.lock` must not invalidate every cached Rust artifact in a repo
          # whose whole point is packaging. Only the *top-level* cargo `target/`
          # is dropped — `cleanSourceFilter` does not remove it, and this checkout
          # holds a 1.7 GB one, while crates have their own `target` modules
          # (e.g. `moli-protocol/src/conn/target`).
          src = lib.cleanSourceWith {
            src = ./.;
            filter =
              path: type:
              let
                p = toString path;
                base = baseNameOf p;
                # Match the build directory by path, never by basename.
                cargoTarget = toString ./. + "/target";
                inCargoTarget = p == cargoTarget || lib.hasPrefix (cargoTarget + "/") p;
              in
              lib.cleanSourceFilter path type
              && base != "nix"
              && base != "flake.nix"
              && base != "flake.lock"
              && base != ".github"
              && !inCargoTarget;
          };

          moli = pkgs.callPackage ./nix/package.nix {
            inherit crane fenix src;
            # Timestamp for the synthetic commit the build creates (see
            # nix/package.nix). `lastModifiedDate` is `YYYYMMDDHHMMSS`; git
            # wants an ISO 8601 date.
            sourceDate =
              let
                d = self.lastModifiedDate or "19700101000000";
              in
              "${builtins.substring 0 4 d}-${builtins.substring 4 2 d}-${builtins.substring 6 2 d}T"
              + "${builtins.substring 8 2 d}:${builtins.substring 10 2 d}:${builtins.substring 12 2 d}";
          };
          inherit (moli)
            cargoArtifacts
            commonArgs
            craneLib
            default
            fontconfigSetup
            ;

          # Rust-side checks (fmt/clippy/nextest) mirror the repository's CI
          # (see .github/workflows/ci.yml). They are expensive — AWS-LC and the
          # workspace dependencies have to be compiled again, on top of the
          # release artifacts the package build already cached — so they live
          # under `ci` instead of `checks`:
          #   nix build .#ci.x86_64-linux.clippy
          checkArgs = commonArgs // {
            inherit cargoArtifacts;
            # The package build disables checks; test binaries run here.
            doCheck = true;
          };

          ci = {
            fmt = craneLib.cargoFmt { inherit src; };

            # CI lints the default profile; the workspace is not lint-clean in
            # release (`moli-selector` trips `drop_non_drop`), so `--release`
            # must not be used here.
            clippy = craneLib.cargoClippy (
              checkArgs
              // {
                CARGO_PROFILE = "dev";
                cargoClippyExtraArgs = "--workspace --all-targets --all-features -- --deny warnings";
              }
            );

            # Upstream CI runs this in the default (`dev`) profile, which is
            # what is reproduced here. A dev build of this workspace is very
            # large — `moli-renderer-v8` alone is ~57k lines over 3162 files and
            # pulls in the V8 bindings — and on a laptop with little RAM the
            # rustc invocations get OOM-killed. Two knobs keep it within reach:
            # no debug info (a test failure still prints the assertion, and
            # line numbers come from the `#[track_caller]`-style context in the
            # message), and a bounded job count so several heavy crates are not
            # compiled at once. Both were measured to be necessary.
            nextest = craneLib.cargoNextest (
              checkArgs
              // {
                CARGO_PROFILE = "dev";
                # `[profile.dev] panic = "abort"` cannot apply to test binaries:
                # panics must unwind for `#[should_panic]` and nextest's
                # per-test process model.
                CARGO_PROFILE_DEV_PANIC = "unwind";
                CARGO_PROFILE_DEV_DEBUG = "0";
                CARGO_BUILD_JOBS = "2";
                # Measured: capping the thread count does NOT help the
                # deadline-sensitive suite on a loaded machine. Four threads ran
                # 1447s and still failed 10 of 22760 tests (eight threads ran
                # 943s and failed 8, with a different, overlapping set) — the
                # failures move around, because they are deadlines being missed
                # while the machine is swapping, not contention this can fix.
                # So the suite runs at CI's default parallelism.
                cargoNextestExtraArgs = "--workspace --profile ci";

                # Only the test binaries paint glyphs, so the fontconfig
                # environment is needed here and nowhere else. Overriding
                # `preConfigure` keeps it out of the package and clippy builds,
                # whose cached artifacts stay valid.
                preConfigure = commonArgs.preConfigure + "\n" + fontconfigSetup + "\n";
              }
            );

            # Boots a VM and exercises the NixOS module. Needs KVM.
            nixos-module = pkgs.testers.runNixOSTest (
              import ./nix/tests/moli-service.nix {
                moliModule = self.nixosModules.default;
                inherit pkgs;
              }
            );
          };
        in
        {
          packages.default = default;
          packages.moli = default;

          apps.default = {
            type = "app";
            program = "${default}/bin/moli";
            meta = default.meta;
          };

          devShells.default = pkgs.callPackage ./nix/devshell.nix { inherit crane fenix; };

          # Cheap default check: evaluate the NixOS module (option wiring and
          # the `moli serve` command line it produces) without building Moli.
          checks.module-eval =
            let
              nixos = lib.nixosSystem {
                inherit system;
                modules = [
                  (import ./nix/modules/nixos.nix { flake = self; })
                  {
                    services.moli = {
                      enable = true;
                      # Stand-in so this check never builds the real package.
                      package = pkgs.hello;
                      layout = true;
                      scrollbars = true;
                      debugger = true;
                      screencastIntervalMs = 250;
                      logLevel = "debug";
                      userAgent = "MoliEval/1.0";
                      openFirewall = true;
                      remoteAllowOrigins = [ "https://example.test" ];
                      extraEnvironment.MOLI_LAYOUT = "true";
                      extraArgs = [ "--obey-robots" ];
                    };
                  }
                ];
              };
            in
            pkgs.writeText "moli-nixos-module-eval" (
              builtins.toJSON {
                inherit (nixos.config.systemd.services.moli) serviceConfig;
                firewall = nixos.config.networking.firewall.allowedTCPPorts;
                user = nixos.config.users.users.moli;
                tmpfiles = nixos.config.systemd.tmpfiles.rules;
              }
            );

          inherit ci;
        };

    in
    eachSystem systems perSystem
    // {
      nixosModules.default = import ./nix/modules/nixos.nix { flake = self; };

      formatter = genAttrs systems (system: nixpkgs.legacyPackages.${system}.nixfmt);
    };
}
