# A switch to another hermes package restarts every agent process onto
# it (modules/core/agents.nix, stopIfChanged), and hermes-runtime-check
# (modules/core/runtime-check.nix) reports one left on the old package.
#
# The failure it guards (som, the 1.0 switch): switch-to-configuration
# stopped the gateway and dashboard before its daemon-reload; a
# connection to the on-demand dashboard's forward in that window started
# both again from the still loaded old definitions, and the switch's own
# start later was a no-op. Here the activation script of each switched-to
# system makes that connection (and waits for the units, so the race is
# not left to timing):
#   - `unfixed` (stopIfChanged forced back on): the processes run the old
#     package after the switch, and its runtime check fails, naming them;
#   - `next` (the module as it is): both run the new package and the
#     check passes.
# The "new" package is the base one with a hermes-agent-env of another
# store path (links into the old one), so the switch changes every unit
# that runs hermes and HERMES_PYTHON tells the two apart. A VM: a
# container test cannot switch specialisations.
{ pkgs, self }:
let
  hlib = self.lib;
  user = "alice";
  port = toString (hlib.dashboardPortFor user);
  units = [
    "hermes-agent-${user}.service"
    "hermes-dashboard-${user}.service"
  ];
in
pkgs.testers.runNixOSTest {
  name = "hyperhermes-package-switch";

  nodes.machine =
    { config, lib, ... }:
    let
      old = config.services.hyperhermes.package;
      newEnv = pkgs.runCommand "hermes-agent-env" { } ''
        mkdir $out
        for f in ${old.hermesVenv}/*; do ln -s "$f" "$out/"; done
      '';
      newPackage =
        pkgs.runCommand "hermes-agent-next"
          {
            passthru = (old.passthru or { }) // {
              hermesVenv = newEnv;
            };
          }
          ''
            mkdir -p $out/bin
            for f in ${old}/*; do
              [ "$(basename "$f")" = bin ] || ln -s "$f" "$out/"
            done
            for f in ${old}/bin/*; do
              sed -e 's#${old.hermesVenv}#${newEnv}#g' -e 's#${old}#'"$out"'#g' "$f" > "$out/bin/$(basename "$f")"
              chmod +x "$out/bin/$(basename "$f")"
            done
          '';
      # What a client did on som: dial the dashboard's forward between the
      # switch's stop phase and its daemon-reload. Then wait until both
      # units run, so the switch reloads only after that start.
      dialForward = {
        system.activationScripts.hh-test-dial-forward.text = ''
          if [ -d /run/systemd/system ]; then
            ${pkgs.curl}/bin/curl -s -o /dev/null --max-time 1 http://127.0.0.1:${port}/ || true
            for _ in $(seq 120); do
              ${config.systemd.package}/bin/systemctl is-active -q ${lib.escapeShellArgs units} && break
              sleep 1
            done
          fi
        '';
      };
    in
    {
      imports = [ self.nixosModules.core ];
      virtualisation.memorySize = 3072;
      virtualisation.cores = 2;
      services.hyperhermes = {
        pythonPackages = _: [ ];
        # On demand: its forward starts it (and through it the gateway).
        agents.${user} = {
          uid = 1001;
          dashboardIdleExit = 600;
        };
      };
      environment.systemPackages = [ pkgs.curl ];
      specialisation.next.configuration = {
        imports = [ dialForward ];
        services.hyperhermes.package = lib.mkForce newPackage;
      };
      specialisation.unfixed.configuration = {
        imports = [ dialForward ];
        services.hyperhermes.package = lib.mkForce newPackage;
        systemd.services = lib.genAttrs (map (lib.removeSuffix ".service") units) (_: {
          stopIfChanged = lib.mkForce true;
        });
      };
    };

  testScript =
    { nodes, ... }:
    let
      base = nodes.machine.system.build.toplevel;
      oldPython = "${nodes.machine.services.hyperhermes.package.hermesVenv}/bin/python3";
      newPython = "${nodes.machine.specialisation.next.configuration.services.hyperhermes.package.hermesVenv}/bin/python3";
    in
    ''
      units = ${builtins.toJSON units}
      base = "${base}"
      old_python = "${oldPython}"
      new_python = "${newPython}"
      assert old_python != new_python

      def switch(to):
          rc, out = machine.execute(f"{to}/bin/switch-to-configuration test 2>&1")
          print(out)
          assert rc == 0, rc
          return out

      def pythons():
          got = {}
          for unit in units:
              machine.wait_until_succeeds(f"systemctl is-active {unit}", timeout=180)
              pid = machine.succeed(f"systemctl show -p MainPID --value {unit}").strip()
              env = machine.succeed(f"tr '\\0' '\\n' < /proc/{pid}/environ | sed -n 's/^HERMES_PYTHON=//p'").strip()
              got[unit] = env
          print(got)
          return got

      def start_dashboard():
          machine.succeed("curl -s -o /dev/null --max-time 5 http://127.0.0.1:${port}/ || true")
          for unit in units:
              machine.wait_for_unit(unit)

      machine.wait_for_unit("multi-user.target")
      machine.wait_for_unit("hermes-agent-${user}.service")
      start_dashboard()

      with subtest("on the base system, both run the base package"):
          assert set(pythons().values()) == {old_python}
          machine.succeed("hermes-runtime-check")
          # the next system's check names both as stale
          out = machine.fail("${base}/specialisation/next/sw/bin/hermes-runtime-check")
          for unit in units:
              assert f"STALE {unit}" in out, out

      with subtest("stopped before the reload, a dial in between leaves the old package running"):
          switch(f"{base}/specialisation/unfixed")
          assert set(pythons().values()) == {old_python}
          out = machine.fail("hermes-runtime-check")
          for unit in units:
              assert f"STALE {unit}" in out, out
          machine.fail("systemctl start hermes-runtime-check.service")
          machine.succeed("systemctl is-failed hermes-runtime-check.service")
          # while a switch runs, the timer's service skips; a direct call still checks
          machine.succeed("mkdir -p /tmp/s/bin && printf '#!/bin/sh\\n${pkgs.coreutils}/bin/sleep 600\\n' > /tmp/s/bin/switch-to-configuration && chmod +x /tmp/s/bin/switch-to-configuration")
          machine.succeed("systemd-run --unit fake-switch /tmp/s/bin/switch-to-configuration")
          machine.wait_until_succeeds("pgrep -f '/bin/switch-to-configuration( |$)'", timeout=30)
          machine.succeed("systemctl reset-failed hermes-runtime-check.service")
          machine.succeed("systemctl start hermes-runtime-check.service")
          machine.fail("hermes-runtime-check")
          machine.succeed("systemctl stop fake-switch")
          machine.fail("systemctl start hermes-runtime-check.service")

      with subtest("back on the base package"):
          switch(base)
          start_dashboard()
          assert set(pythons().values()) == {old_python}
          machine.succeed("hermes-runtime-check")

      with subtest("restarted after the reload, both run the new package"):
          switch(f"{base}/specialisation/next")
          assert set(pythons().values()) == {new_python}
          machine.succeed("hermes-runtime-check")
          machine.succeed("systemctl reset-failed hermes-runtime-check.service || true")
          machine.succeed("systemctl start hermes-runtime-check.service")
    '';
}
