# agents.<name>.paused (modules/core/paused.nix) on one host with two
# agents, alice and bob, switched with switch-to-configuration (a VM: a
# container test cannot switch specialisations):
#   - the failure it fixes: bob lingering with his user manager stopped
#     (as an agent paused by hand was) keeps /run/user/<uid> with a dead
#     bus, and a switch ends in "user activation for bob failed" (4);
#   - the switch that pauses bob exits 0, still reloads alice's user
#     units, drops bob's linger and runtime dir, and his gateway and
#     dashboard stop, as does the watch on his profiles; a start of
#     them is skipped, not failed; a connection to his dashboard forward
#     starts nothing;
#   - the next switch (bob paused) exits 0 as well;
#   - resuming exits 0 and brings bob's manager and gateway back; pausing
#     him while his manager runs exits 0 too.
{ pkgs, self }:
let
  hlib = self.lib;
in
pkgs.testers.runNixOSTest {
  name = "hyperhermes-paused";

  nodes.machine =
    { lib, ... }:
    {
      imports = [ self.nixosModules.core ];
      virtualisation.memorySize = 3072;
      virtualisation.cores = 2;
      services.hyperhermes = {
        pythonPackages = _: [ ];
        agents.alice.uid = 1001;
        agents.bob = {
          uid = 1002;
          # Exercises the boot starter and the upheld forward too.
          dashboardIdleExit = 600;
        };
      };
      environment.systemPackages = [ pkgs.curl ];
      specialisation.paused.configuration = {
        services.hyperhermes.agents.bob.paused = true;
      };
    };

  testScript =
    { nodes, ... }:
    let
      base = nodes.machine.system.build.toplevel;
    in
    ''
      def switch(to):
          rc, out = machine.execute(f"{to}/bin/switch-to-configuration test 2>&1")
          print(out)
          return rc, out

      base = "${base}"
      paused = f"{base}/specialisation/paused"

      machine.wait_for_unit("multi-user.target")
      machine.wait_for_unit("user@1001.service")
      machine.wait_for_unit("user@1002.service")
      machine.wait_for_unit("hermes-agent-bob.service")

      with subtest("a lingering account with a stopped manager fails the switch"):
          machine.succeed("systemctl stop user@1002.service")
          machine.succeed("test -S /run/user/1002/bus")
          rc, out = switch(base)
          assert rc == 4, rc
          assert "user activation for bob failed" in out

      with subtest("pausing exits 0 and still reloads the others' user units"):
          # The state the failure left (linger-users may have restarted it).
          machine.succeed("systemctl stop user@1002.service")
          machine.succeed("test -S /run/user/1002/bus")
          rc, out = switch(paused)
          assert rc == 0, rc
          assert "reloading user units for alice" in out, out
          assert "user activation for" not in out, out
          machine.fail("test -e /var/lib/systemd/linger/bob")
          machine.fail("test -e /run/user/1002")
          machine.succeed("test -e /var/lib/systemd/linger/alice")
          machine.succeed("systemctl is-active user@1001.service")
          machine.fail("systemctl is-active hermes-agent-bob.service")
          machine.fail("systemctl is-active hermes-dashboard-bob.service")
          for unit in ("path", "timer"):
              machine.succeed(f"systemctl is-active hermes-profile-env-alice.{unit}")
              machine.fail(f"systemctl is-active hermes-profile-env-bob.{unit}")

      with subtest("a paused agent's units are skipped, not failed"):
          machine.succeed("systemctl start hermes-agent-bob.service")
          machine.succeed("systemctl start hermes-dashboard-bob.service")
          machine.fail("curl -sS --max-time 5 http://127.0.0.1:${toString (hlib.dashboardPortFor "bob")}/")
          machine.fail("systemctl is-active hermes-agent-bob.service")
          machine.fail("systemctl is-active hermes-dashboard-bob.service")
          machine.fail("systemctl is-failed hermes-agent-bob.service hermes-dashboard-bob.service hermes-vault-migrate-bob.service")
          machine.fail("systemctl is-active user@1002.service")

      with subtest("the next switch with bob paused exits 0"):
          rc, out = switch(paused)
          assert rc == 0, rc
          assert "reloading user units for alice" in out, out
          machine.fail("test -e /var/lib/systemd/linger/bob")

      with subtest("resuming brings bob back, pausing a running manager exits 0"):
          rc, out = switch(base)
          assert rc == 0, rc
          machine.succeed("test -e /var/lib/systemd/linger/bob")
          machine.wait_for_unit("user@1002.service")
          machine.succeed("systemctl start hermes-agent-bob.service")
          machine.wait_for_unit("hermes-agent-bob.service")
          rc, out = switch(paused)
          assert rc == 0, rc
          assert "reloading user units for alice" in out, out
          machine.fail("test -e /run/user/1002")
          machine.fail("systemctl is-active user@1002.service")
    '';
}
