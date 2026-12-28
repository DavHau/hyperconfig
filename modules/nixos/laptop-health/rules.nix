# Alert rules on the metrics of ./laptop-health.py, for
# ../monitoring-alerts.nix (its `rule` function takes these attrsets) and
# ./test.nix (promtool).
#
# A sleeping laptop sends nothing, and that is no alert: every expression
# needs a current sample (5 min lookback), and what must last is measured
# over a window of samples, not with a long `for`, which each sleep would
# reset. A warning that was already due (hot or full for long enough) can
# still land in the first minutes of a sleep, while the last sample lives.
# All are warnings: they go into the daily digest.
let
  battery = "Battery of {{ .Labels.instance }} ({{ .Labels.model }})";

  # Machines that import ./default.nix.
  laptops = "amy|joy|vit";
in
[
  {
    uid = "laptop-battery-health-dropping";
    title = "Battery losing capacity fast";
    # Share of the design capacity, against its best of the last 28 days
    # (Mimir keeps 30). amy's first battery lost 15 points in 264 cycles,
    # so 5 points are about 90 full cycles' worth. A new battery has its own
    # serial and starts afresh.
    expr = "max_over_time(laptop_battery_health_ratio[28d]) - laptop_battery_health_ratio > 0.05";
    for = "1h";
    severity = "warning";
    summary = "${battery} lost {{ with .Values.A }}{{ humanizePercentage .Value }}{{ end }} of its design capacity within 28 days. Look for swelling (touchpad or bottom cover lifting, laptop rocking on a table); swollen = stop using it and replace it";
  }
  {
    uid = "laptop-battery-kept-full";
    title = "Battery kept full on the charger";
    # Hours at >= 95 % on AC, one sample a minute, only while awake. A
    # one-time `charge-full` (../charge-limit) ends after 24 h.
    # Not with a charge limit in the kernel's threshold (vit), set now or
    # within 2 days (a charge-full is running): that firmware doesn't drain
    # a battery that was full before. ../charge-limit notices when it
    # charges above the limit, but not after a reboot. A Framework's EC
    # drains to the limit, so there a full battery stays worth a warning.
    expr = ''
      sum_over_time(laptop_battery_full_on_ac[7d]) / 60 > 36 and laptop_battery_full_on_ac == 1
        unless on (instance) min_over_time(laptop_battery_charge_limit_ratio{backend="sysfs"}[2d]) < 0.95'';
    for = "10m";
    severity = "warning";
    summary = "${battery} spent {{ with .Values.A }}{{ humanize .Value }}{{ end }} h of the last 7 days full on the charger, which wears it out and can make it swell: set a charge limit (hyper.chargeLimit)";
  }
  {
    uid = "laptop-board-hot";
    title = "Laptop hot inside for hours";
    # Average over 2 h at or above the temperature where the EC already
    # runs the fan at full speed, and still about that hot: the average
    # alone would fire on a laptop that slept and is cool again. 90 of 120
    # samples: not just after waking.
    # Only Framework laptops have board (or battery) sensors.
    expr = ''
      avg_over_time(laptop_temperature_celsius{kind=~"board|battery"}[2h]) >= laptop_temperature_full_fan_celsius
        and count_over_time(laptop_temperature_celsius{kind=~"board|battery"}[2h]) >= 90
        and laptop_temperature_celsius >= laptop_temperature_full_fan_celsius - 5'';
    # Longer than the 5 min a last sample lives on after falling asleep.
    for = "10m";
    severity = "warning";
    summary = "{{ .Labels.instance }} averaged {{ with .Values.A }}{{ humanize .Value }}{{ end }} C at its {{ .Labels.kind }} sensor {{ .Labels.sensor }} over 2 h, where the fan already runs at full speed; heat ages the battery. Check what loads it, the vents and the fan";
  }
  {
    uid = "laptop-health-blind";
    title = "Laptop battery not monitored";
    # Only while the laptop reports at all. Also fires for a laptop that
    # was not deployed with this module yet.
    expr = ''
      count by (instance) (up{instance=~"${laptops}"} == 1)
        unless on (instance) time() - laptop_health_last_run_timestamp_seconds < 3600'';
    for = "1h";
    severity = "warning";
    summary = "{{ .Labels.instance }} sends no battery and temperature values: journalctl -u laptop-health (or it is not deployed since 2026-12-28)";
  }
]
