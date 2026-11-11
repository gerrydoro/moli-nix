# Builds the `moli` binary from this workspace with crane.
#
# Inputs:
#   pkgs        - a nixpkgs instantiation
#   crane       - the crane flake
#   fenix       - the fenix flake, used to pin the Rust toolchain to the version
#                 recorded in ./rust-toolchain
#   src         - a cleaned checkout of this repository
#   extraArgs   - optional overrides merged into the shared crane arguments
#
# Outputs:
#   default        - the `moli` package
#   cargoArtifacts - cached dependency artifacts, shared with the dev shell and
#                    the `ci` checks so nothing is compiled twice
{
  crane,
  fenix,
  pkgs,
  src,
  extraArgs ? { },
  # Timestamp for the commit vergen-gitcl embeds; pass the flake's
  # `lastModifiedDate` so the metadata tracks the source rather than the build.
  sourceDate ? "1970-01-01T00:00:00Z",
}:

let
  inherit (pkgs) lib;

  inherit (import ./build-env.nix { inherit crane fenix pkgs; })
    buildInputs'
    craneLib
    env
    nativeBuildInputs'
    ;

  # Name/version come from the package that ships the binary, not from the
  # (package-less) workspace root manifest.
  inherit (craneLib.crateNameFromCargoToml { cargoToml = ../moli/Cargo.toml; })
    pname
    version
    ;

  # `moli-protocol/build.rs` runs vergen-gitcl, which embeds
  # `VERGEN_GIT_SHA` into the CDP revision metadata; `moli-protocol`'s tests
  # also assert that `git rev-parse HEAD` resolves in the source root. Nix
  # sources are plain directory copies (no `.git`), and the sandbox cannot
  # fetch one, so commit the already-deterministic source into a throwaway
  # repository with fixed metadata: the resulting hash identifies the exact
  # source content while staying reproducible.
  gitWorktree = pkgs.writeShellScript "moli-git-worktree" ''
    set -eu
    git_bin='${pkgs.git}/bin/git'
    "$git_bin" init -q .
    "$git_bin" config user.email 'nix-build@invalid'
    "$git_bin" config user.name 'Nix Build'
    "$git_bin" config commit.gpgsign false
    "$git_bin" add -A --force
    GIT_AUTHOR_DATE='${sourceDate}' GIT_COMMITTER_DATE='${sourceDate}' \
      "$git_bin" commit -q --no-gpg-sign -m 'moli ${version}'
  '';

  # The path-patched crates under vendor/ must keep their real sources in
  # crane's dummy source (see below). They get their own filtered source so the
  # cached dependency build is not invalidated by unrelated file edits.
  isPatchedCrate =
    path:
    let
      p = toString path;
    in
    lib.hasInfix "/vendor/v8-152.2.0" p || lib.hasInfix "/vendor/deno_v8-0.3.0" p;

  patchedCrateSrc = lib.cleanSourceWith {
    src = ../.;
    name = "moli-patched-crates";
    filter =
      path: _type:
      isPatchedCrate path || toString path == toString ./. || lib.hasSuffix "/vendor" (toString path);
  };

  # Manifests only, used to resolve and vendor dependencies: `cargo vendor`
  # reads the workspace and (path-patched) crate manifests but none of their
  # sources, so editing a Rust file — or anything else that is not a manifest —
  # leaves the cached dependency build intact and only relinks the workspace.
  isCargoFile =
    path: type:
    let
      base = baseNameOf (toString path);
      p = toString path;
    in
    type == "directory"
    || lib.hasSuffix ".toml" base
    || base == "Cargo.lock"
    || lib.hasInfix "/.cargo/config" p;

  vendorSrc = lib.cleanSourceWith {
    src = ../.;
    name = "moli-cargo-src";
    filter = isCargoFile;
  };
  vendorDir = craneLib.vendorCargoDeps { src = vendorSrc; };

  # curl-sys's build script locates the bundled Brotli headers the way a normal
  # cargo build lays them out ("$CARGO_HOME/registry/src/<registry>/<crate>"),
  # but crane replaces the registry with a store path. Expose the vendored
  # sources under that layout so the static curl build finds them.
  registryShim = pkgs.writeShellScript "moli-cargo-registry-shim" ''
    registry_src="$CARGO_HOME/registry/src"
    mkdir -p "$registry_src"
    for source_dir in ${vendorDir}/*/; do
      [ -d "$source_dir" ] || continue
      ln -s "${vendorDir}/$(basename "$source_dir")" \
        "$registry_src/$(basename "$source_dir")"
    done
  '';

  # The sandbox has no /etc/fonts, so fontconfig starts with no configuration
  # and no writable cache ("Cannot load default config file", "No writable cache
  # directories"), which breaks the tests that paint real glyphs — on any
  # machine, not just a small one. Generate the config inside the (writable)
  # build tree instead of pointing at a read-only store path.
  #
  # This is a plain string, not a script, and must be appended to a
  # `preConfigure` string: stdenv `eval`s that hook in the build's own shell, so
  # the `export` survives into the check phase. An executed script would lose it
  # (which is also why the filesystem-based shims above work as scripts — their
  # side effects outlive the process, an exported variable does not).
  fontconfigSetup = ''
    mkdir -p "$PWD/.moli-fontconfig-cache"
    printf '%s\n' \
      '<?xml version="1.0"?>' \
      '<!DOCTYPE fontconfig SYSTEM "fonts.dtd">' \
      '<fontconfig>' \
      '  <dir>${pkgs.dejavu_fonts}</dir>' \
      '  <cachedir>'"$PWD"'/.moli-fontconfig-cache</cachedir>' \
      '  <include ignore_missing="yes">${pkgs.fontconfig}/etc/fonts/conf.d</include>' \
      '</fontconfig>' \
      > "$PWD/moli-fonts.conf"
    export FONTCONFIG_FILE="$PWD/moli-fonts.conf"
  '';

  commonArgs = {
    inherit
      env
      pname
      src
      version
      ;

    cargoVendorDir = vendorDir;

    # Runs after the source is unpacked and CARGO_HOME exists, but before
    # crane's vendored-sources hook. (stdenv only executes the hook arrays it
    # declares, so the `preConfigure` string is the reliable place for these.)
    preConfigure = registryShim + "\n" + gitWorktree + "\n";

    # Keep only what the build actually needs, so Rust source edits do not
    # rebuild every dependency.
    strictDeps = true;

    # AWS-LC (the TLS backend) is built from source with CMake and generates
    # bindings with bindgen (libclang); the stylo property codegen runs Python;
    # fontconfig-sys probes the system library through pkg-config. Matches the
    # CI setup (cmake + libclang).
    nativeBuildInputs = nativeBuildInputs';
    buildInputs = buildInputs';

    # Dependencies only have to compile; test binaries are built by the `ci`
    # checks that actually run them.
    doCheck = false;
  }
  // extraArgs;

  cargoArtifacts = craneLib.buildDepsOnly (
    commonArgs
    // {
      # crane's dummy source stubs every Cargo.toml it finds, and that includes
      # the path-patched `vendor/v8-152.2.0` / `vendor/deno_v8-0.3.0` crates:
      # their real `lib.rs` is replaced by an empty stub, which silently removes
      # the whole V8 Rust API (`deno_v8` re-exports nothing, and `serde_v8`
      # fails with hundreds of "cannot find `Local` in `v8`" errors). Restore
      # the patched crates from the real source so the dependency build sees the
      # same code as the package build.
      extraDummyScript = ''
        rm -rf "$out/vendor/v8-152.2.0" "$out/vendor/deno_v8-0.3.0"
        cp -r ${patchedCrateSrc}/vendor/v8-152.2.0 "$out/vendor/v8-152.2.0"
        cp -r ${patchedCrateSrc}/vendor/deno_v8-0.3.0 "$out/vendor/deno_v8-0.3.0"
        chmod -R u+w "$out/vendor"
      '';
    }
  );
in
{
  inherit
    cargoArtifacts
    commonArgs
    craneLib
    fontconfigSetup
    ;

  default = craneLib.buildPackage (
    commonArgs
    // {
      inherit cargoArtifacts;

      # Only the `moli` binary crate needs to be linked here; every dependency
      # (and the rest of the workspace) is already in cargoArtifacts.
      cargoExtraArgs = "-p moli --locked";

      meta = {
        description = "Headless browser for AI agents";
        homepage = "https://github.com/lexmount/moli";
        changelog = "https://github.com/lexmount/moli/releases";
        license = with lib.licenses; [
          mit
          asl20
        ];
        mainProgram = "moli";
        platforms = [ "x86_64-linux" ];
        sourceProvenance = [ lib.sourceTypes.fromSource ];
      };
    }
  );
}
