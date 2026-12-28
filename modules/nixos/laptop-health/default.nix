# Battery health, board temperatures and fan speed of the laptops as
# metrics (laptop_*), for the alerts in ./rules.nix. amy's battery swelled
# unnoticed: nothing recorded capacity or temperatures for longer than a
# week.
#
# laptop-health.service (./laptop-health.py, every 5 min, read-only) reads
# sysfs, and on Framework laptops the embedded controller through
# framework_tool: the real cycle count (sysfs has only its low byte: 8 for
# 264), the charge limit and the limits its fan control works with. The
# file goes to Mimir like the other textfiles (../textfile-metrics.nix);
# ../monitoring-client.nix's frugal filter lets laptop_* through.
#
# Per battery (label serial, so a replacement starts its own series; vit's
# reports none, a replacement there continues the old one):
# laptop_battery_{full,design}_capacity, _health_ratio, _charge_ratio,
# _full_on_ac, _voltage_volts, _cycles; laptop_battery_charge_limit_ratio,
# laptop_ac_online, laptop_temperature_celsius{sensor,kind=board|battery|charger|cpu},
# laptop_temperature_full_fan_celsius, laptop_fan_rpm. ASUS (vit) has no
# board sensor.
#
# laptop_health_last_run_timestamp_seconds is missing when a Framework
# laptop's EC gives no sensors or limits, so that this is noticed too.
#
# Test: ./test.nix.
{
  lib,
  pkgs,
  ...
}:
let
  tool = pkgs.writeShellApplication {
    name = "laptop-health";
    runtimeInputs = [
      pkgs.python3
      pkgs.framework-tool
    ];
    text = "exec python3 -P ${./laptop-health.py}";
  };
in
{
  imports = [ ../textfile-metrics.nix ];

  hyper.textfileMetrics.laptop-health = {
    unit = "laptop-health";
    interval = "5min";
    keep = "laptop_.*";
    files = [
      {
        file = "laptop.prom";
        command = lib.getExe tool;
      }
    ];
    service = {
      description = "Write battery, temperature and fan values for Alloy";
      # Root for /dev/cros_ec.
      serviceConfig = {
        TimeoutStartSec = "2min";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateNetwork = true;
        NoNewPrivileges = true;
      };
    };
  };
}
