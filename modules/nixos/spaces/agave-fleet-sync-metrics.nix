/*
  Agave's sync with GitHub's main and its force-push gate, for the alert
  "Agave sync stale" (../monitoring-alerts.nix): a part of the fleet role
  (./agave-fleet-deploy.nix), the host's side. Its working copy stopped
  following main for two days unseen (2026-12-18, an unanswered card held
  the sync; ./agave/patches). The probe (./agave-fleet-sync-metrics.sh) runs
  in the guest as the tenant; here only its well-formed agave_fleet_* lines
  are kept, so this host reads no file the tenant controls.
*/
{
  config,
  lib,
  pkgs,
  options,
  ...
}:
let
  name = "agave-fleet";
  tenant = "t-infra";
  containerUnit = "container@${name}.service";
  # the guest's probe for the sync alert (below)
  syncMetrics = pkgs.writeShellApplication {
    name = "agave-fleet-sync-metrics";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.openssh
    ];
    bashOptions = [ ];
    text =
      builtins.replaceStrings [ "@knownHosts@" ]
        [
          "${pkgs.writeText "github-known-hosts" (
            lib.concatMapStrings (k: "github.com ${k}\n") (import ../../github-host-keys.nix)
          )}"
        ]
        (builtins.readFile ./agave-fleet-sync-metrics.sh);
  };
in
{
  config = lib.optionalAttrs (options ? hyper.textfileMetrics) {
    hyper.textfileMetrics.agave-fleet-sync = lib.mkIf config.hyper.spaces.${name}.enable {
      unit = "agave-fleet-sync-metrics";
      interval = "5min";
      onBoot = "10min";
      keep = "agave_fleet_.*";
      service = {
        description = "Agave's sync with GitHub's main and its force-push gate, for Alloy";
        after = [ containerUnit ];
        path = [
          config.systemd.package
          pkgs.gnugrep
          pkgs.coreutils
        ];
      };
      files = [
        {
          file = "agave-fleet-sync.prom";
          command = ''
            {
              systemd-run -M ${name} --wait --pipe --quiet --uid=${tenant} -p RuntimeMaxSec=150 \
                ${lib.getExe syncMetrics} </dev/null |
                grep -E '^(# TYPE agave_fleet_[a-z_]+ gauge|agave_fleet_[a-z_]+ [0-9]+)$' ||
                exit 1 # the last good file stays; its timestamp goes stale
              echo "# TYPE agave_fleet_sync_probe_last_run_timestamp_seconds gauge"
              echo "agave_fleet_sync_probe_last_run_timestamp_seconds $(date +%s)"
            }'';
        }
      ];
    };
  };
}
