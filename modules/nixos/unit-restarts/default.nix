# Pushes how often systemd restarted each system service by itself
# (systemd_unit_auto_restarts_total, NRestarts), for the alert
# fleet-unit-restart-loop (../monitoring-alerts.nix): a service that starts
# and dies again every few minutes is never `failed`, so the failed-unit
# alert does not see it. Only services restarted at least once have a series.
#
# A deploy or a restart by hand is none of these; it sets the count back.
# Not the unix exporter's own enable_restarts: that asks systemd about every
# service (som: 760) one by one at each 15 s scrape.
#
# The hermes agents' user units: hyperhermes/modules/core/upkeep.nix.
{
  config,
  lib,
  pkgs,
  ...
}:
{
  imports = [ ../textfile-metrics.nix ];

  hyper.textfileMetrics.unit-restarts = {
    unit = "unit-restarts-metrics";
    interval = "5min";
    keep = "systemd_unit_auto_restarts_total";
    service = {
      description = "Write the services' automatic restarts for Alloy";
      path = [
        config.systemd.package
        pkgs.gawk
      ];
      serviceConfig.TimeoutStartSec = "2min";
    };
    files = [
      {
        file = "unit-restarts.prom";
        command = "${lib.getExe pkgs.bash} ${./unit-restarts.sh}";
      }
    ];
  };
}
