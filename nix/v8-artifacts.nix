# Pinned prebuilt V8 artifacts for the git-pinned `v8` crate.
#
# The workspace patches `v8` to the lexmount/moli_v8 git fork (see
# `[patch.crates-io]` in the root Cargo.toml; V8 158.1.0). Like the old
# vendored crate it replaced, it links a prebuilt static archive instead of
# building V8 from source. Its `build.rs` normally downloads that archive from
# the GitHub release, which cannot happen inside a sandboxed Nix build.
# Instead we declare the two artifacts the build needs as fixed-output
# derivations here and inject them through the environment:
#
#   * `RUSTY_V8_ARCHIVE`          - the static library (`librusty_v8*.a.gz`)
#   * `RUSTY_V8_SRC_BINDING_PATH` - the generated Rust bindings (`src_binding*.rs`)
#
# Bump `tag` and both hashes together whenever the `v8` dependency changes
# (i.e. whenever upstream bumps the V8 version or the pinned fork revision):
#
#   nix store prefetch-file <url>   # SRI; convert with: nix hash convert --to nix32 <sri>
#
# The fork's release tags are named `moli-<v8-version>-r<release-number>`;
# use the newest release whose artifacts match the pinned revision.
#
# The artifact filenames encode the features the build uses. Moli enables
# `v8_enable_pointer_compression` (see the `v8` dependency in
# `moli-v8-init/Cargo.toml`), which yields the `ptrcomp` suffix, and release
# builds use the `release` profile:
#
#   librusty_v8_ptrcomp_release_<target>.a.gz
#   src_binding_ptrcomp_release_<target>.rs
{
  pkgs ? import <nixpkgs> { },
}:

let
  releaseBase = "https://github.com/lexmount/moli_v8/releases/download";
  tag = "moli-158.1.0-r6";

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
      sha256 = "0gs77ia2v6kdgasfgxaar5jpycifirpbrqpl27kc5206p7nzsgr8";
    };
    srcBinding = fetchV8Artifact {
      name = "src_binding_ptrcomp_release_x86_64-unknown-linux-gnu.rs";
      sha256 = "1ql9bwjjs7ig37i5dj8m68669g9wgrpi38i9njxpbi6anyskhah5";
    };
    env = {
      RUSTY_V8_ARCHIVE = staticLib;
      RUSTY_V8_SRC_BINDING_PATH = srcBinding;
    };
  };
}
