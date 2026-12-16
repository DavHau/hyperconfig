# The premises of hyperhermes' bounded shutdown stop
# (hyperhermes/modules/core/agents.nix shutdownMarker), on a real systemd:
#   - a unit's root ExecStop sees `systemctl is-system-running` = stopping
#     during a reboot, and not during a plain restart (a deploy);
#   - the marker it writes under the gateway units' UMask=0007 is readable
#     by the unprivileged service user when SIGTERM arrives (ExecStop runs
#     before the stop signal).
# The service reads the marker in its TERM trap and prints the result to
# the console. `marker` is the ExecStop script of a real gateway unit
# (hyperconfig's flake passes som's).
{ pkgs, marker }:
pkgs.testers.runNixOSTest {
  name = "hermes-shutdown-marker";
  nodes.machine = {
    users.users.agent = {
      isSystemUser = true;
      group = "users";
    };
    systemd.services.probe = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        User = "agent";
        Group = "users";
        UMask = "0007";
        ExecStart = pkgs.writeShellScript "probe" ''
          trap 'echo "probe-read: $(cat /run/hermes-system-stopping 2>&1)"; exit 0' TERM
          while :; do sleep 1; done
        '';
        ExecStop = "+${marker}";
        StandardOutput = "journal+console";
      };
    };
  };
  testScript = ''
    machine.wait_for_unit("probe.service")
    machine.wait_until_succeeds("systemctl is-system-running | grep -qE '^(running|degraded)$'", timeout=120)
    machine.succeed("systemctl restart probe.service")
    machine.wait_for_console_text("probe-read: cat: /run/hermes-system-stopping: No such file")
    machine.wait_for_unit("probe.service")
    # from a timer, so the driver's command returns before its shell goes
    machine.succeed("systemd-run --on-active=2 systemctl reboot")
    machine.wait_for_console_text("probe-read: 20")
    # done: stop the VM mid-reboot (the driver's shell is gone with it)
    machine.crash()
  '';
}
