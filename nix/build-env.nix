# Environment shared by the crane builds and the dev shell.
#
# Everything the workspace's C/C++ build scripts need must be identical in
# both places, otherwise artifacts built in one are not reused by the other:
#
#   * the pinned Rust toolchain (fenix + ./rust-toolchain)
#   * the prebuilt rusty_v8 archives (nix/v8-artifacts.nix), injected through
#     the environment so sandboxed builds never download anything
#   * AWS-LC settings (matching .cargo/config.toml)
#   * libclang for bindgen (aws-lc-sys, openssl-sys) — clang does not inherit
#     the stdenv's C header search paths, so it gets the same include flags
#     the C compiler wrapper uses
{
  crane,
  fenix,
  pkgs,
}:
let
  # The repo pins its toolchain in `rust-toolchain` (currently 1.100.0) so the
  # build always matches CI. fenix reads that file directly; only the channel
  # manifest hash has to be refreshed when the toolchain version changes:
  #
  #   nix run nixpkgs#nix-prefetch-url -- \
  #     "https://static.rust-lang.org/dist/channel-rust-$(cat rust-toolchain).toml"
  fenixPkgs = fenix.packages.${pkgs.stdenv.hostPlatform.system};
  manifestSha256 = "0n4jxws7szfmyvl6fz18jxyjrdax8a3rxl5rmk2shr0gaxcyhl9h";
  toolchain = fenixPkgs.fromToolchainFile {
    file = ../rust-toolchain;
    sha256 = manifestSha256;
  };

  craneLib = (crane.mkLib pkgs).overrideToolchain toolchain;

  # Prebuilt V8 archives; see ./v8-artifacts.nix.
  v8Artifacts = import ./v8-artifacts.nix { inherit pkgs; };
  target = pkgs.stdenv.hostPlatform.config;
  v8 =
    v8Artifacts.${target} or (throw ''
      moli-nix: no pinned rusty_v8 artifacts for target `${target}`.
      Add them to nix/v8-artifacts.nix (release + matching src binding).
    '');

  # C header search flags for bindgen, taken from the C compiler wrapper.
  libcCflags = pkgs.lib.strings.removeSuffix "\n" (
    builtins.readFile "${pkgs.stdenv.cc}/nix-support/libc-cflags"
  );
in
{
  inherit craneLib toolchain;

  # Build-time tools: AWS-LC's CMake build, bindgen's libclang, the stylo
  # property codegen's Python build script, pkg-config (fontconfig-sys probes
  # for the system fontconfig through it) and git (vergen-gitcl in
  # moli-protocol's build script embeds the commit revision, and its tests
  # assert `git rev-parse HEAD` works). Shared with the dev shell.
  nativeBuildInputs' = [
    pkgs.cmake
    pkgs.git
    pkgs.pkg-config
    pkgs.python3
    pkgs.llvmPackages.libclang
  ];

  # Libraries that end up in the binary: fontconfig backs system font
  # discovery (moli-system-fonts -> yeslogic-fontconfig-sys).
  buildInputs' = [ pkgs.fontconfig ];

  env = v8.env // {
    # TLS/crypto: always build AWS-LC from the pinned source, statically linked,
    # and skip its CPU-jitter entropy probe.
    AWS_LC_SYS_NO_JITTER_ENTROPY = "1";
    AWS_LC_SYS_USE_SYSTEM = "0";
    AWS_LC_SYS_STATIC = "1";
    # bindgen (aws-lc-sys, openssl-sys) finds libclang through this.
    LIBCLANG_PATH = "${pkgs.llvmPackages.libclang.lib}/lib";
    # bindgen parses the C headers with libclang, which does not know the
    # stdenv's include paths; hand it the wrapper's libc flags.
    BINDGEN_EXTRA_CLANG_ARGS = libcCflags;
  };
}
