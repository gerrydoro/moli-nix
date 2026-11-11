# NixOS module that runs Moli — the headless browser for AI agents — as a
# systemd service and installs its CLI.
#
# Basic usage from a flake-based configuration:
#
#   {
#     inputs.moli-nix.url = "github:gerrydoro/moli-nix";
#     # ...
#     outputs = { self, moli-nix, ... }: {
#       nixosConfigurations.my-host = nixpkgs.lib.nixosSystem {
#         system = "x86_64-linux";
#         modules = [
#           moli-nix.nixosModules.default
#           { services.moli.enable = true; }
#         ];
#       };
#     };
#   }
#
# Moli reads no configuration file, so every option below is translated into a
# `moli serve` flag (see `moli/src/cli.rs`). Anything that is not modelled
# explicitly can be passed through `services.moli.extraArgs`.
#
# The module is passed the flake's outputs so it can default
# `services.moli.package` to the package this flake builds. It can also be
# imported directly (`import (moliNix + /nix/modules/nixos.nix) { }`), in which
# case `services.moli.package` must be set explicitly.
{
  flake ? null,
}:

{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    concatStringsSep
    escapeShellArgs
    genAttrs
    hasPrefix
    literalExpression
    mapAttrsToList
    mkEnableOption
    mkIf
    mkOption
    optional
    types
    ;

  cfg = config.services.moli;

  # The flake's packages are keyed by host system; the module itself runs on
  # the host, so one lookup covers both.
  system = pkgs.stdenv.hostPlatform.system;

  stateDir = toString cfg.stateDir;
  profileDir = toString cfg.profileDir;

  # Default to the package built by this flake; require an explicit package
  # when the module is used without the flake outputs (or on an unsupported
  # system, since the package currently only builds for x86_64-linux).
  flakePackage =
    if flake != null && flake.packages ? ${system} then
      flake.packages.${system}.default
    else
      throw "moli-nix: no package for `${system}`. Set services.moli.package explicitly (or import the module from the flake).";

  # `moli serve` command line; see moli/src/cli.rs for all available flags.
  # Each flag (and each flag's value) is emitted on its own list element, since
  # `lib.optional` wraps a single element rather than a whole `[ flag value ]`
  # pair.
  serveArgs = [
    "--host"
    cfg.host
    "--port"
    (toString cfg.port)
    "--timeout"
    (toString cfg.timeoutSecs)
    "--profile-dir"
    profileDir
  ]
  ++ optional cfg.debugger "--debugger"
  ++ optional cfg.layout "--layout"
  # Native scrollbars only make sense with the real layout engine.
  ++ optional (cfg.layout && cfg.scrollbars) "--scrollbars"
  # `--screencast-interval-ms` requires `--layout` on the CLI side.
  ++ optional (cfg.screencastIntervalMs != null) "--screencast-interval-ms"
  ++ optional (cfg.screencastIntervalMs != null) (toString cfg.screencastIntervalMs)
  ++ optional (cfg.remoteAllowOrigins != [ ]) "--remote-allow-origins"
  ++ optional (cfg.remoteAllowOrigins != [ ]) (concatStringsSep "," cfg.remoteAllowOrigins)
  ++ optional (cfg.logLevel != null) "--log-level"
  ++ optional (cfg.logLevel != null) cfg.logLevel
  ++ optional (cfg.userAgent != null) "--user-agent"
  ++ optional (cfg.userAgent != null) cfg.userAgent
  ++ optional (cfg.httpProxy != null) "--http-proxy"
  ++ optional (cfg.httpProxy != null) cfg.httpProxy
  ++ cfg.extraArgs;

  logLevels = [
    "debug"
    "info"
    "warn"
    "error"
    "fatal"
  ];
in
{
  options.services.moli = {
    enable = mkEnableOption "the Moli headless browser server (`moli serve`)";

    package = mkOption {
      type = types.package;
      default = flakePackage;
      defaultText = literalExpression "moli-nix.packages.\${system}.default";
      description = "Moli package to run.";
    };

    user = mkOption {
      type = types.str;
      default = "moli";
      description = "User account under which the Moli server runs.";
    };

    group = mkOption {
      type = types.str;
      default = "moli";
      description = "Group under which the Moli server runs.";
    };

    manageUser = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether to create the dedicated system user and group. Disable this
        when the account is managed elsewhere.
      '';
    };

    stateDir = mkOption {
      type = types.path;
      default = "/var/lib/moli";
      example = "/var/lib/moli-prod";
      description = ''
        Directory for the service's working directory and systemd state.
        Created on activation and owned by the service user.
      '';
    };

    profileDir = mkOption {
      type = types.path;
      default = cfg.stateDir + "/profile";
      example = "/var/lib/moli/profiles/agents";
      description = ''
        Browser profile directory passed as `--profile-dir`, where cookies,
        localStorage, IndexedDB, OPFS and the HTTP cache are persisted.
        Without a profile Moli only keeps temporary files.
      '';
    };

    host = mkOption {
      type = types.str;
      default = "127.0.0.1";
      example = "0.0.0.0";
      description = "Address the Moli server binds to (passed as `--host`).";
    };

    port = mkOption {
      type = types.port;
      default = 9222;
      description = ''
        TCP port the Moli server listens on, shared by its CLI, CDP,
        WebDriver Classic and WebDriver BiDi endpoints (`--port`).
      '';
    };

    timeoutSecs = mkOption {
      type = types.ints.unsigned;
      default = 10;
      description = "Per-request timeout in seconds (`--timeout`).";
    };

    debugger = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Pause execution on `debugger` statements and breakpoints
        (`--debugger`). Off by default.
      '';
    };

    layout = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Enable the real on-demand layout renderer and screenshot surfaces
        (`--layout`). Required for screenshots and scrollbar/screencast
        support; off, Moli keeps lightweight compatibility geometry.
      '';
    };

    scrollbars = mkOption {
      type = types.bool;
      default = false;
      description = "Show native scrollbars (`--scrollbars`); requires `layout`.";
    };

    screencastIntervalMs = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      example = 250;
      description = ''
        Base screencast interval in milliseconds
        (`--screencast-interval-ms`); requires `layout`.
      '';
    };

    remoteAllowOrigins = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "https://studio.example" ];
      description = ''
        Origins allowed to send browser requests to the server, in addition to
        same-origin and Origin-less requests (`--remote-allow-origins`).
      '';
    };

    logLevel = mkOption {
      type = types.nullOr (types.enum logLevels);
      default = null;
      description = ''
        Server log level (`--log-level`); `null` keeps Moli's own default
        (`info`).
      '';
    };

    userAgent = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "User agent used for outbound requests (`--user-agent`).";
    };

    httpProxy = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "socks5h://127.0.0.1:9050";
      description = ''
        HTTP(S)/WebSocket proxy for outbound requests (`--http-proxy`).
      '';
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Open the TCP port above in the firewall. Only enable this when
        `services.moli.host` is reachable from outside the machine.
      '';
    };

    firewallInterfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "eth0" ];
      description = ''
        Interfaces the port is opened on when `openFirewall` is enabled;
        empty means all interfaces.
      '';
    };

    extraArgs = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [
        "--image"
        "--obey-robots"
      ];
      description = ''
        Extra arguments appended to the `moli serve` command line, for
        everything the module does not model explicitly.
      '';
    };

    extraEnvironment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = {
        MOLI_LAYOUT = "true";
      };
      description = ''
        Extra environment variables for the service. Useful for Moli's
        environment-driven flags such as `MOLI_LAYOUT`, `MOLI_RESOURCE`,
        `MOLI_SCROLLBARS` or `MOLI_BLOCK_PRIVATE_NETWORKS`.
      '';
    };

    installCli = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Add {option}`services.moli.package` to `environment.systemPackages`
        so every user can run `moli`.
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.screencastIntervalMs == null || cfg.layout;
        message = "services.moli.screencastIntervalMs requires services.moli.layout = true.";
      }
      {
        assertion = cfg.package != null;
        message = "services.moli.package must be set when the module is imported without the moli-nix flake outputs.";
      }
    ];

    environment.systemPackages = mkIf cfg.installCli [ cfg.package ];

    users.users.${cfg.user} = mkIf (cfg.manageUser && cfg.user != "root") {
      isSystemUser = true;
      group = cfg.group;
      description = "Moli headless browser server user";
    };

    users.groups.${cfg.group} = mkIf (cfg.manageUser && cfg.user != "root") { };

    # `systemd.services.moli.StateDirectory` only covers /var/lib; create a
    # custom state directory (and its profile, when outside the state
    # directory) through tmpfiles instead.
    systemd.tmpfiles.rules =
      optional (!(hasPrefix "/var/lib/" stateDir)) "d '${stateDir}' 0750 ${cfg.user} ${cfg.group} - -"
      ++ optional (
        !(hasPrefix stateDir profileDir)
      ) "d '${profileDir}' 0750 ${cfg.user} ${cfg.group} - -";

    networking.firewall = mkIf cfg.openFirewall {
      allowedTCPPorts = [ cfg.port ];
      interfaces = genAttrs cfg.firewallInterfaces (_: {
        allowedTCPPorts = [ cfg.port ];
      });
    };

    systemd.services.moli = {
      description = "Moli headless browser server (CLI, CDP, WebDriver)";
      documentation = [ "https://github.com/lexmount/moli" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];

      serviceConfig = {
        ExecStart = escapeShellArgs (
          [
            "${cfg.package}/bin/moli"
            "serve"
          ]
          ++ serveArgs
        );

        Restart = "on-failure";
        RestartSec = lib.mkDefault 5;

        User = cfg.user;
        Group = cfg.group;
        WorkingDirectory = cfg.stateDir;
        UMask = "0077";

        StateDirectory = mkIf (hasPrefix "/var/lib/" stateDir) (baseNameOf stateDir);
        StateDirectoryMode = "0750";

        # Anything not covered by StateDirectory has to be writable
        # explicitly under ProtectSystem = "strict".
        ReadWritePaths = [ cfg.stateDir ] ++ optional (!(hasPrefix stateDir profileDir)) [ cfg.profileDir ];

        # Filesystem, kernel and privilege hardening.
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = mkIf (!(hasPrefix "/home" stateDir) && !(hasPrefix "/home" profileDir)) true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectSystem = "strict";
        ProtectProc = "invisible";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          # V8 and libcurl create anonymous/eventfd pairs locally.
          "AF_UNIX"
          # glibc's getaddrinfo lists interfaces over netlink; Moli resolves
          # hostnames on every request.
          "AF_NETLINK"
        ];
        RestrictNamespaces = true;
        # Deliberately no `RestrictRealm`: systemd 260 (NixOS 26.05) does not
        # know that key and logs "Unknown key 'RestrictRealm' in section
        # [Service], ignoring", so it would be a no-op that only adds noise.
        # The settings above already restrict namespaces, syscalls and
        # privileges.
        RestrictSUIDSGID = true;
        LockPersonality = true;
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        # Deny-list rather than the @system-service allow-list: V8 JIT code and
        # its sandbox reservation need a handful of extra calls.
        SystemCallFilter = [
          "~@privileged"
          "~@resources"
        ];
        SystemCallArchitectures = "native";
        # V8 just-in-time code needs writable-executable pages, so this cannot
        # be enabled. The rest of the sandboxing above still applies.
        MemoryDenyWriteExecute = false;

        Environment = mapAttrsToList (name: value: "${name}=${value}") cfg.extraEnvironment;
      };
    };
  };
}
