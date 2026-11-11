# Pinned prebuilt V8 artifacts for the vendored `rusty_v8` crate.
#
# `vendor/v8-152.2.0` (V8 152.2.0, crate version 152.2.0) links a prebuilt
# static archive instead of building V8 from source. Its `build.rs` normally
# downloads that archive from the GitHub release, which cannot happen inside a
# sandboxed Nix build. Instead we declare the two artifacts the build needs as
# fixed-output derivations here and inject them through the environment:
#
#   * `RUSTY_V8_ARCHIVE`          - the static library (`librusty_v8*.a.gz`)
#   * `RUSTY_V8_SRC_BINDING_PATH` - the generated Rust bindings (`src_binding*.rs`)
#
# Bump `version` and both hashes together whenever `vendor/v8-152.2.0` changes
# (i.e. whenever the V8 version changes):
#
#   nix run nixpkgs#nix-prefetch-url -- <url>
#
# The artifact filenames encode the features the build uses. Moli enables
# `v8_enable_pointer_compression` (see the `v8` dependency in
# `moli-renderer-v8/Cargo.toml`), which yields the `ptrcomp` suffix, and
# release builds use the `release` profile:
#
#   librusty_v8_ptrcomp_release_<target>.a.gz
#   src_binding_ptrcomp_release_<target>.rs
{
  pkgs ? import <nixpkgs> { },
}:

let
  releaseBase = "https://github.com/denoland/rusty_v8/releases/download";
  version = "152.2.0";
  tag = "v${version}";

  fetchV8Artifact =
    { name, sha256 }:
    pkgs.fetchurl {
      inherit name sha256;
      url = "${releaseBase}/${tag}/${name}";
    };
in
{
  # One entry per supported target. `env` is consumed by the crane builds and
  # the dev shell so that both use the exact same prebuilt artifacts.
  "x86_64-unknown-linux-gnu" = rec {
    staticLib = fetchV8Artifact {
      name = "librusty_v8_ptrcomp_release_x86_64-unknown-linux-gnu.a.gz";
      sha256 = "0l7a05crn6ajb65fpzds58g6aqyxyhmjkncj8ps9zynd5a9sgsxa";
    };
    srcBinding = fetchV8Artifact {
      name = "src_binding_ptrcomp_release_x86_64-unknown-linux-gnu.rs";
      sha256 = "1m8rqlp3xpgcvd65xsy56aq7z9qr4nl7r7g62xh8myg0vgn5yk9y";
    };
    env = {
      RUSTY_V8_ARCHIVE = staticLib;
      RUSTY_V8_SRC_BINDING_PATH = srcBinding;
    };
  };
}
