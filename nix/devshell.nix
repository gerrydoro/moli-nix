# Development shell: the pinned Rust toolchain plus the system libraries the
# workspace's C/C++ build scripts need (AWS-LC, libcurl, SQLite, rusty_v8).
#
# The environment variables mirror the package build (see nix/build-env.nix) so
# that local builds stay reproducible and work offline — the V8 archive is read
# from the Nix store instead of being downloaded.
{
  crane,
  fenix,
  pkgs,
}:

let
  inherit (import ./build-env.nix { inherit crane fenix pkgs; })
    buildInputs'
    craneLib
    env
    nativeBuildInputs'
    ;
in
craneLib.devShell {
  inherit env;

  packages =
    nativeBuildInputs'
    ++ buildInputs'
    ++ [
      pkgs.cargo-nextest
      pkgs.git
    ];

  shellHook = ''
    echo "moli dev shell: $(cargo --version), $(rustc --version)"
    echo "run 'cargo nextest run' for the test suite (see AGENTS.md)"
  '';
}
