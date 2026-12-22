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

  rawVendorDir = craneLib.vendorCargoDeps { src = vendorSrc; };

  # The vendored `v8` crate is missing `tools/moli/targets.txt`, even though
  # its build script `include_str!`s it: the checkout cargo builds from is
  # packaged with the crate's crates.io-size `exclude` list (which contains
  # `*.txt`). The crate is only ever consumed as a git dependency upstream,
  # where the full checkout has the file, so this only affects vendored
  # builds. Restore the file in a wrapped copy of the vendor dir: every other
  # entry stays a symlink; only the directory holding the v8 crate is
  # materialised. Two wrinkles:
  #   * the v8 entry is itself a symlink to the checkout, so the copy must
  #     dereference (`-L`) and not preserve the read-only source modes
  #     (`--no-preserve=mode`) — plain `cp -r` + `chmod -R` fails, because
  #     chmod would follow unmaterialised symlinks into the read-only store;
  #   * the vendor `config.toml` references the raw vendor dir by absolute
  #     path, so it is rewritten to point at this wrapped copy — otherwise
  #     cargo still reads the v8 crate (and everything else) from the raw dir.
  # Keep `v8Rev` in sync with the `v8` entry in the workspace Cargo.lock; when
  # it changes, refresh both this URL's hash and ./v8-artifacts.nix (the
  # artifact release tag tracks the same version).
  v8Rev = "ccb36a867f5e67965b760a6d8cd8eea90a18ab37";
  v8TargetsTxt = pkgs.fetchurl {
    url = "https://raw.githubusercontent.com/lexmount/moli_v8/${v8Rev}/tools/moli/targets.txt";
    sha256 = "0ichw75brjjd8mdxm00v1bq22v5zk3vrbgaqggi9n8cs0xnmbhhh";
  };

  vendorDir = pkgs.runCommand "moli-vendor-dir" { } ''
    mkdir -p $out
    for top in ${rawVendorDir}/*; do
      topBase=''${top##*/}
      if [ "$topBase" = "config.toml" ]; then
        continue
      fi
      v8Crate="$top/v8-158.1.0"
      if [ -d "$v8Crate" ]; then
        mkdir -p "$out/$topBase"
        for sibling in "$top"/*; do
          siblingBase=''${sibling##*/}
          if [ "$sibling" = "$v8Crate" ]; then
            cp -rL --no-preserve=mode "$sibling" "$out/$topBase/$siblingBase"
            cp ${v8TargetsTxt} "$out/$topBase/$siblingBase/tools/moli/targets.txt"
          else
            ln -s "$sibling" "$out/$topBase/$siblingBase"
          fi
        done
      else
        ln -s "$top" "$out/$topBase"
      fi
    done
    # Re-point the absolute raw-vendor-dir references at this wrapped copy.
    sed "s|${rawVendorDir}|$out|g" ${rawVendorDir}/config.toml > $out/config.toml
  '';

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

  # The `v8` crate is a git dependency (lexmount/moli_v8), so crane's
  # `vendorCargoDeps` vendors its real source like any other dependency; the
  # old in-tree `vendor/v8-*` path patches that needed restoring in crane's
  # dummy source are gone.
  cargoArtifacts = craneLib.buildDepsOnly commonArgs;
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
