# Reports an agent process that does not run this system's hermes: the
# gateway or dashboard of an agent whose main process was started from
# another package (HERMES_PYTHON, which the package's bin/hermes wrapper
# exports, names a hermes-agent-env other than this system's). A switch
# restarts both units after its daemon-reload (agents.nix,
# stopIfChanged), so this should never fire; it is the proof after a
# deploy, not a repair.
#
#   hermes-runtime-check     root; prints each stale unit, exits 1 if any
#
# The deploy tools run it right after a switch (infra-space's
# auto-deploy, deploy-parallel.sh); hermes-runtime-check.timer runs it
# every 15 min too, and a stale process leaves the service failed, which
# the fleet's failed-unit alert reports. Fix: `systemctl restart <unit>`.
# Units not active (stopped, paused, an on-demand dashboard that exited
# idle, one mid-restart) are skipped.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes;
  running = lib.attrNames (lib.filterAttrs (_: a: !(a.paused or false)) cfg.agents);
  units = lib.concatMap (user: [
    "hermes-agent-${user}.service"
    "hermes-dashboard-${user}.service"
  ]) running;
  check = pkgs.writeShellApplication {
    name = "hermes-runtime-check";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnused
      pkgs.procps
      config.systemd.package
    ];
    text = ''
      [ "$(id -u)" = 0 ] || { echo "hermes-runtime-check: run as root (reads other users' process environment)" >&2; exit 2; }
      want=${lib.escapeShellArg "${cfg.package.hermesVenv}/bin/python3"}
      stale=0
      for unit in ${lib.escapeShellArgs units}; do
        [ "$(systemctl show -p ActiveState --value "$unit")" = active ] || continue
        pid=$(systemctl show -p MainPID --value "$unit")
        [ "''${pid:-0}" != 0 ] || continue
        # Only this one variable is read: the environment holds secrets.
        got=$( (tr '\0' '\n' < "/proc/$pid/environ") 2>/dev/null | sed -n 's/^HERMES_PYTHON=//p' | head -n 1) || true
        if [ -z "$got" ]; then
          # The process may have exited between show and read (a restart):
          # not stale unless the same process is still the unit's main one.
          [ "$(systemctl show -p ActiveState --value "$unit")" = active ] || continue
          [ "$(systemctl show -p MainPID --value "$unit")" = "$pid" ] || continue
          [ -e "/proc/$pid" ] || continue
        fi
        if [ "$got" != "$want" ]; then
          started=$(ps -o lstart= -p "$pid" 2>/dev/null || true)
          echo "STALE $unit pid=$pid started=''${started:-?} HERMES_PYTHON=''${got:-unset} want=$want"
          stale=1
        fi
      done
      if [ "$stale" = 0 ]; then
        echo "hermes-runtime-check: ok (${toString (lib.length units)} units, $want)"
      else
        echo "hermes-runtime-check: stale hermes processes above; systemctl restart <unit>" >&2
      fi
      exit "$stale"
    '';
  };
in
{
  config = lib.mkIf (running != [ ]) {
    environment.systemPackages = [ check ];
    systemd.services.hermes-runtime-check = {
      description = "Check that every hermes agent process runs this system's hermes";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe check;
      };
    };
    systemd.timers.hermes-runtime-check = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        # 15 min after the timer starts, never at once: the switch that
        # first adds it starts it while it still restarts the agents.
        OnActiveSec = "15min";
        OnUnitActiveSec = "15min";
      };
    };
  };
}
