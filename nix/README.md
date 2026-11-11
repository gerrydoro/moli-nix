# Moli on Nix

Builds [Moli](https://github.com/lexmount/moli) — the headless browser for AI
agents — from this repository and wires it into NixOS as a service.

```
.
├── flake.nix                 # outputs: package, app, dev shell, NixOS module, ci checks
├── .github/workflows/nix.yml# builds and VM-tests everything above in CI
├── nix/
│   ├── build-env.nix         # toolchain + build environment shared by every derivation
│   ├── package.nix           # crane build of the `moli` binary
│   ├── v8-artifacts.nix      # pinned prebuilt rusty_v8 archives (fetched, not downloaded at build time)
│   ├── devshell.nix          # development shell with the pinned toolchain
│   ├── modules/nixos.nix     # NixOS module (`services.moli`)
│   └── tests/moli-service.nix# NixOS VM test for the module
```

## Usage

Build the binary:

```sh
nix build .#packages.x86_64-linux.default   # or: nix build github:gerrydoro/moli-nix
nix run .#                                  # run `moli` straight from the flake
```

Run the server on NixOS:

```nix
{
  inputs.moli-nix.url = "github:gerrydoro/moli-nix";

  outputs = { self, nixpkgs, moli-nix, ... }: {
    nixosConfigurations.my-host = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        moli-nix.nixosModules.default
        {
          services.moli = {
            enable = true;
            # CDP / WebDriver endpoints on 127.0.0.1:9222 by default.
            openFirewall = false;
          };
        }
      ];
    };
  };
}
```

Then:

```sh
systemctl status moli
journalctl -u moli -f
curl -s http://127.0.0.1:9222/json/version
```

`services.moli` translates every option into a `moli serve` flag (Moli reads no
config file), and anything it does not model can be passed through
`extraArgs`. Useful knobs beyond `enable`:

| Option | Default | Meaning |
| --- | --- | --- |
| `package` | flake package | which `moli` to run |
| `host` / `port` | `127.0.0.1` / `9222` | bind address, also the CDP port |
| `layout` | `false` | real layout engine + screenshots/screencasts |
| `scrollbars`, `debugger`, `screencastIntervalMs` | off | layout/breakpoint switches |
| `profileDir` | `/var/lib/moli/profile` | persistent cookies/localStorage/IndexedDB/OPFS/HTTP cache |
| `stateDir` | `/var/lib/moli` | service working dir + systemd state |
| `user` / `group` / `manageUser` | `moli` | service account |
| `remoteAllowOrigins` | `[]` | browser-side origin allowlist |
| `logLevel`, `userAgent`, `httpProxy` | Moli defaults | request/logging knobs |
| `openFirewall`, `firewallInterfaces` | off | open the port (only with a non-loopback `host`) |
| `extraArgs`, `extraEnvironment` | `[]` / `{}` | escape hatch, incl. `MOLI_LAYOUT`-style env flags |
| `installCli` | `true` | also put `moli` in `environment.systemPackages` |

The unit runs with a dedicated system account, a private `/var/lib/moli` state
directory, and a hardened sandbox (read-only filesystem, no privileges,
address-family and syscall filtering). `MemoryDenyWriteExecute` is deliberately
left off: V8's JIT needs writable-executable pages.

Development shell (matches CI: Rust 1.96.1, cmake, libclang, git, nextest):

```sh
nix develop
cargo nextest run
```

## Notes

* **Platform.** `x86_64-linux` only for now. The pinned `rusty_v8` prebuilt
  archives in `nix/v8-artifacts.nix` are per-target; supporting another system
  means adding its artifacts there and listing it in `systems` in `flake.nix`.
* **Toolchain.** The build pins the Rust version from `rust-toolchain` via
  [fenix](https://github.com/nix-community/fenix). When you bump
  `rust-toolchain`, also refresh `manifestSha256` in `nix/build-env.nix`:

  ```sh
  nix run nixpkgs#nix-prefetch-url -- \
    "https://static.rust-lang.org/dist/channel-rust-$(cat rust-toolchain).toml"
  ```
* **V8 artifacts.** The vendored `v8` crate links a prebuilt archive that its
  build script would otherwise download. `nix/v8-artifacts.nix` fetches the
  release assets with fixed-output derivations and injects them through
  `RUSTY_V8_ARCHIVE` / `RUSTY_V8_SRC_BINDING_PATH`, so the sandboxed build
  never needs the network. Refresh both hashes when `vendor/v8-*` changes:

  ```sh
  nix run nixpkgs#nix-prefetch-url -- \
    "https://github.com/denoland/rusty_v8/releases/download/v152.2.0/<artifact>"
  ```
* **Build quirks worth knowing** (all handled in `nix/`):
  * the Rust source excludes this repository's Nix code (`nix/`, `.github/`,
    `flake.nix`, `flake.lock`) so editing packaging never invalidates a cached
    Rust build,
    *and* the top-level cargo `target/` — but only that one: the workspace has
    its own `moli-protocol/src/conn/target` modules, so the filter must match
    the path, never the basename;
  * crane's dummy source stubs *every* `Cargo.toml` it finds — including the
    path-patched `vendor/v8-152.2.0` / `vendor/deno_v8-0.3.0` crates, whose
    real sources are restored in `nix/package.nix`;
  * `curl-sys`'s build script looks for the bundled Brotli headers in a
    `$CARGO_HOME/registry/src` layout, so the vendored sources are exposed
    there;
  * `moli-protocol`'s build script embeds the git revision (`vergen-gitcl`)
    and its tests assert `git rev-parse HEAD` works, so the sandboxed build
    commits the source into a throwaway, reproducible repository;
  * `bindgen` (AWS-LC) needs the stdenv's C header search paths and
    `libclang`; `stylo`'s codegen needs Python; `fontconfig-sys` needs
    pkg-config; `fontconfig` ends up as a runtime dependency of the binary;
  * `preConfigure` is a string that stdenv `eval`s, which is why the two shims
    above work as scripts (their side effects outlive the process) while an
    exported variable — the fontconfig setup for the test binaries — must be
    inlined into that same string.
* **Checks.** `nix flake check` validates the NixOS module cheaply (option
  wiring and the generated `moli serve` command line) without building Moli.
  The expensive Rust and VM checks live under `ci`, and
  `.github/workflows/nix.yml` runs all of them on the self-hosted pool. The
  `moli-ci` runners have neither Nix nor KVM, so the workflow installs Nix on
  the runner and the VM-test job is skipped there — it needs a KVM-capable
  runner (a larger GitHub-hosted runner with nested virtualization) or a local
  `nix build .#ci.x86_64-linux.nixos-module`.

  ```sh
  nix build .#ci.x86_64-linux.fmt
  nix build .#ci.x86_64-linux.clippy
  nix build .#ci.x86_64-linux.nextest
  nix build .#ci.x86_64-linux.nixos-module   # boots a VM, needs KVM
  ```

  `fmt`, `clippy` and `nextest` run the same commands as
  `.github/workflows/ci.yml` — including the default (dev) cargo profile, which
  matters: the workspace is not lint-clean under `--release`. Because those
  checks build the dependencies a second time (dev profile next to the cached
  release artifacts), they take a while on a first run.

  Three knobs in `ci.x86_64-linux.nextest` exist purely to fit a dev build of
  this workspace into a machine with less RAM than CI has, and none of them
  change which tests run:

  * the Nix sandbox has no `/etc/fonts`, so a generated fontconfig config (plus
    DejaVu) is injected — without it every test that paints glyphs fails, on any
    machine;
  * `[profile.dev] panic = "abort"` cannot apply to test binaries, so the
    profile is forced back to `unwind` for `#[should_panic]` and nextest's
    per-test process model;
  * debug info is off and cargo's job count is capped, because
    `moli-renderer-v8` alone is ~57k lines over 3162 files and its rustc
    invocations otherwise get OOM-killed.

  Expect the full suite (22,760 tests) to pass on CI hardware. On a small,
  memory-constrained machine a handful of deadline-sensitive tests — the fetch
  readiness windows, the `wpt_compat` cases, the SQLite admission test — fail,
  and **which** ones changes from run to run. That was measured, not assumed:
  capping the suite at four test threads instead of one per core failed 10 of
  22,760 (in 1447s) where the default parallelism failed 8 (in 943s), with a
  different but overlapping set. The failures are deadlines being missed while
  the machine is swapping, so the suite keeps CI's default parallelism rather
  than trading 50% more runtime for a knob that does not help.

  Expect the full suite (22,760 tests) to pass on CI hardware. On a small,
  memory-constrained machine the deadline-sensitive tests — the readiness plans,
  the `wpt_compat` cases and the SQLite admission test — can time out under
  load; every remaining failure observed locally was one of those timeouts, not
  a regression.
* **Build time.** A first build compiles AWS-LC, SQLite, libcurl, the V8 Rust
  bindings and the whole workspace (~100 crates), so expect tens of minutes on
  a small machine. Dependencies are cached separately, so rebuilding after a
  Rust edit only relinks the workspace.
