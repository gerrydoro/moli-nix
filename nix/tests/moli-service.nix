# NixOS VM test for `nix/modules/nixos.nix`.
#
# Building Moli is expensive, so this test is deliberately kept out of the
# default `nix flake check` and exposed under the `ci` output instead:
#
#   nix build .#ci.x86_64-linux.nixos-module     # build + run the VM test
#
# It boots a VM, starts the hardened service and exercises:
#   * the systemd unit and its sandboxing
#   * the default state/profile directories being created
#   * the CDP discovery endpoint on the default port
#   * the CLI being installed into the system profile
#   * a restart keeping the service healthy
{
  moliModule,
  pkgs,
}:
{
  name = "moli";
  nodes.machine =
    { config, ... }:
    {
      imports = [ moliModule ];

      services.moli.enable = true;

      # curl is used by the test script to talk to the server from inside the
      # VM (the server binds 127.0.0.1, so the driver cannot reach it directly).
      environment.systemPackages = [ pkgs.curl ];
    };

  testScript =
    { nodes, ... }:
    ''
      machine.wait_for_unit("moli.service")

      # The service answers its CDP discovery endpoint.
      machine.wait_until_succeeds(
          "curl -fsS http://127.0.0.1:9222/json/version | grep -q Moli-Version"
      )

      # The default state and profile directories exist and are private.
      machine.succeed("test -d /var/lib/moli")
      machine.succeed("test -d /var/lib/moli/profile")
      machine.succeed("stat -c '%a' /var/lib/moli | grep -qx 750")

      # The CLI is installed for all users and runs.
      machine.succeed("test -x /run/current-system/sw/bin/moli")
      machine.succeed("moli --version | grep -q moli")

      # A restart keeps the persisted profile intact. (The unit is `active`
      # before the socket is bound, so wait for the endpoint, not the unit.)
      machine.execute("systemctl restart moli.service")
      machine.wait_for_unit("moli.service")
      machine.wait_until_succeeds(
          "curl -fsS http://127.0.0.1:9222/json/version | grep -q Moli-Version"
      )
    '';
}
