# agent-run on PATH and its user unit, which looks after the jobs a restart
# cut off, and the planned ones, when a user's manager comes up. (../long-jobs.nix; on its own in
# ../../../checks/long-jobs.)
{
  config,
  lib,
  pkgs,
  ...
}:
let
  tool = import ./package.nix (
    {
      inherit pkgs;
      systemd = config.systemd.package;
    }
    # (not declared when the check imports this file alone)
    // config.services.hyperhermes.longJobs.memory or { }
  );
in
{
  environment.systemPackages = [ tool ];
  # The same limit for the commands hermes itself puts into scopes: background
  # ones and those of a restart-safe host (hermes-worker-*), foreground ones
  # and execute_code's python (hermes-fg-*).
  systemd.user.units =
    lib.genAttrs
      [
        "hermes-worker-.scope"
        "hermes-fg-.scope"
      ]
      (_: {
        overrideStrategy = "asDropin";
        text = ''
          [Scope]
          MemoryMax=${tool.memory.max}
          MemorySwapMax=${tool.memory.swapMax}
        '';
      });
  systemd.user.services.agent-run-resume = {
    description = "Jobs of agent-run after a restart: start again or note it, set the planned ones' timers";
    wantedBy = [ "default.target" ];
    restartIfChanged = false;
    unitConfig = {
      ConditionPathExists = "%h/.local/state/agent-run";
      StartLimitIntervalSec = "2h";
      StartLimitBurst = 6;
    };
    serviceConfig = {
      Type = "oneshot";
      # The jobs want a system that is up (network, mounts), at most 3 min.
      ExecStartPre = "-${pkgs.coreutils}/bin/timeout 180 ${config.systemd.package}/bin/systemctl --system is-system-running --wait --quiet";
      ExecStart = "${tool}/bin/agent-run _resume";
      TimeoutStartSec = "15min";
      Restart = "on-failure";
      RestartSec = "1min";
    };
  };
}
