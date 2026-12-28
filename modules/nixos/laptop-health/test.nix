# checks.x86_64-linux.laptop-health: ./laptop-health.py against the recorded
# sysfs of amy and vit (./test_laptop_health.py), and ./rules.nix through
# promtool with made-up series.
{ pkgs }:
let
  inherit (pkgs) lib;

  rules = pkgs.writeText "rules.yml" (
    builtins.toJSON {
      groups = [
        {
          name = "t";
          rules = map (r: {
            alert = r.uid;
            inherit (r) expr for;
          }) (import ./rules.nix);
        }
      ];
    }
  );

  s = name: labels: values: {
    series = "${name}{instance=\"amy\"${lib.concatStrings (lib.mapAttrsToList (k: v: ",${k}=\"${v}\"") labels)}}";
    inherit values;
  };
  bat = {
    battery = "BAT1";
    model = "M";
    serial = "1";
  };
  ddr = {
    sensor = "ddr";
    kind = "board";
  };
  amy = {
    instance = "amy";
  };
  health = s "laptop_battery_health_ratio" bat;
  full = s "laptop_battery_full_on_ac" bat;
  temp = s "laptop_temperature_celsius" ddr;
  limit = s "laptop_temperature_full_fan_celsius" ddr;
  up = s "up" { };
  last = s "laptop_health_last_run_timestamp_seconds" { };

  at = eval_time: alertname: exp: {
    inherit eval_time alertname;
    exp_alerts = map (exp_labels: { inherit exp_labels; }) exp;
  };
  case = interval: input_series: alert_rule_test: {
    inherit interval input_series alert_rule_test;
  };

  cases = pkgs.writeText "cases.yml" (
    builtins.toJSON {
      rule_files = [ "${rules}" ];
      evaluation_interval = "1m";
      tests = [
        # amy as measured on 2026-12-28, charging to 80 %: nothing fires.
        (case "1m"
          [
            (health "0.851x2880")
            (full "0x2880")
            (temp "49x2880")
            (limit "60x2880")
            (up "1x2880")
            (last "0+60x2880")
          ]
          (map (r: at "47h" r.uid [ ]) (import ./rules.nix))
        )
        # Capacity: 4 points down is quiet, 6 fire; a new battery is quiet.
        (case "5m"
          [
            (health "0.90x2000 0.86x2000 0.84x500 _x2000")
            (s "laptop_battery_health_ratio" (bat // { serial = "2"; }) "_x4501 0.80x2000")
          ]
          [
            (at "12d" "laptop-battery-health-dropping" [ ])
            (at "15d" "laptop-battery-health-dropping" [ (amy // bat) ])
            (at "17d" "laptop-battery-health-dropping" [ ])
          ]
        )
        # Full on AC: one day (charge-full) is quiet, two days are not, and
        # neither is it any more once unplugged.
        (case "1m" [ (full "1x3000 0x100") ] [
          (at "24h" "laptop-battery-kept-full" [ ])
          (at "37h" "laptop-battery-kept-full" [ (amy // bat) ])
          (at "51h" "laptop-battery-kept-full" [ ])
        ])
        # vit: full for days, then limited to 80 % but not drained: quiet,
        # also while a charge-full (limit 100 %) runs. A limit of 100 % is
        # none.
        (case "1m"
          [
            (full "1x6000")
            (s "laptop_battery_charge_limit_ratio" { backend = "sysfs"; } "1x3000 0.8x1500 1x1440 0.8x60")
          ]
          [
            (at "49h" "laptop-battery-kept-full" [ (amy // bat) ])
            (at "51h" "laptop-battery-kept-full" [ ])
            (at "74h" "laptop-battery-kept-full" [ ])
            (at "98h" "laptop-battery-kept-full" [ ])
          ]
        )
        # Full in spite of a limit the EC should drain to: a fault.
        (case "1m"
          [
            (full "1x3000")
            (s "laptop_battery_charge_limit_ratio" { backend = "ec"; } "0.8x3000")
          ]
          [ (at "49h" "laptop-battery-kept-full" [ (amy // bat) ]) ]
        )
        # Hot board: a hot hour is quiet, more than two are not.
        (case "1m"
          [
            (temp "50x300 65x60 50x300 62x300")
            (limit "60x960")
          ]
          [
            (at "6h" "laptop-board-hot" [ ])
            (at "15h" "laptop-board-hot" [ (amy // ddr) ])
          ]
        )
        # Asleep: full, hot and worn when the lid closed, then no samples.
        (case "1m"
          [
            (health "0.90x1000 0.80x2000 _x3000")
            (full "1x3000 _x3000")
            (temp "70x3000 _x3000")
            (limit "60x3000 _x3000")
            (up "1x3000 _x3000")
            (last "0+60x3000 _x3000")
          ]
          (
            [
              (at "49h" "laptop-battery-health-dropping" [ (amy // bat) ])
              (at "49h" "laptop-battery-kept-full" [ (amy // bat) ])
              (at "49h" "laptop-board-hot" [ (amy // ddr) ])
            ]
            ++ lib.concatMap (r: [
              (at "50h10m" r.uid [ ])
              (at "60h" r.uid [ ])
            ]) (import ./rules.nix)
          )
        )
        # Hot, then asleep, then awake and cool (review of 2026-12-28).
        (case "1m" [ (temp "65x91 _x13 40x60") (limit "60x91 _x13 60x60") ] (
          map (t: at t "laptop-board-hot" [ ]) [ "95m" "100m" "106m" "112m" "115m" "125m" ]
        ))
        (case "1m" [ (temp "65x75 40x20 65x85 _x19 40x60") (limit "60x180 _x19 60x60") ] (
          map (t: at t "laptop-board-hot" [ ]) [ "3h26m" "3h30m" "3h35m" ]
        ))
        # Just awake: ten hot minutes after a night's sleep are not 2 h.
        (case "1m" [ (temp "50x10 _x600 70x20") (limit "60x10 _x600 60x20") ] [
          (at "10h28m" "laptop-board-hot" [ ])
        ])
        # Reports, but not these values: exporter broken, or stuck on an old
        # file. A server never counts.
        (case "1m"
          [
            (up "1x600")
            (last "0+60x60 3600x540")
            {
              series = ''up{instance="som"}'';
              values = "1x600";
            }
          ]
          [
            (at "90m" "laptop-health-blind" [ ])
            (at "4h" "laptop-health-blind" [ amy ])
          ]
        )
      ];
    }
  );
in
pkgs.runCommand "laptop-health-test"
  {
    nativeBuildInputs = [
      pkgs.python3
      pkgs.prometheus.cli
    ];
    LAPTOP_HEALTH_PY = ./laptop-health.py;
  }
  ''
    python3 ${./test_laptop_health.py}
    promtool test rules ${cases}
    touch $out
  ''
