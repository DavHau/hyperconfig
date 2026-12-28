# checks.x86_64-linux.disk-health: ./disk-health.py against recorded smartctl
# JSON (./test_disk_health.py), and ./rules.nix through promtool with made-up
# series. The pool test is ./vm-test.nix.
{ pkgs }:
let
  inherit (pkgs) lib;
  health = import ./rules.nix;

  rules = pkgs.writeText "rules.yml" (
    builtins.toJSON {
      groups = [
        {
          name = "t";
          rules =
            map (
              r:
              {
                alert = r.uid;
                expr = if r ? threshold then "(${r.expr}) > ${toString r.threshold}" else r.expr;
                inherit (r) for;
              }
              // lib.optionalAttrs (r ? keepFiringFor) { keep_firing_for = r.keepFiringFor; }
            ) health.rules
            ++ [
              {
                alert = "zpool";
                expr = health.zpoolUnhealthy;
                for = "5m";
              }
            ];
        }
      ];
    }
  );

  s = name: labels: values: {
    series = "${name}{instance=\"h\"${lib.concatStrings (lib.mapAttrsToList (k: v: ",${k}=\"${v}\"") labels)}}";
    inherit values;
  };
  A.serial = "A";
  info = s "disk_info" { serial = "A"; model = "M"; pool = "tank"; } "1x2000";
  up = s "up" { } "1x2000";
  vdev = s "zfs_vdev_state_code" { serial = "A"; model = "M"; pool = "tank"; vdev = "v"; };
  labels = { instance = "h"; serial = "A"; model = "M"; pool = "tank"; };

  # One alert's firing instances at a time; { } = none.
  at = eval_time: alertname: exp: {
    inherit eval_time alertname;
    exp_alerts = map (exp_labels: { inherit exp_labels; }) exp;
  };
  # Samples every 10 min: 6 per hour, 144 per day.
  case = input_series: alert_rule_test: {
    interval = "10m";
    inherit input_series alert_rule_test;
  };

  cases = pkgs.writeText "cases.yml" (
    builtins.toJSON {
      rule_files = [ "${rules}" ];
      evaluation_interval = "10m";
      tests = [
        # A worn but steady disk like nas' and bam's worst: nothing fires.
        (case
          [
            info
            up
            (vdev "0x1000")
            (s "disk_present" A "1x1000")
            (s "disk_smart_passed" A "1x1000")
            (s "disk_resets_24h" A "0x1000")
            (s "disk_selftest_failed" A "0x1000")
            (s "disk_new_errors" (A // { kind = "uncorrected"; }) "0x1000")
            (s "disk_new_errors" (A // { kind = "defects"; }) "0x1000")
            (s "disk_temperature_celsius" A "55x1000")
            (s "disk_temperature_limit_celsius" A "60x1000")
            (s "disk_wear_percent" A "12x1000")
            (s "disk_power_on_hours" A "33061x1000")
            # 144 a day, then 720 in the day of a scrub
            (s "disk_delayed_corrected_errors" A "198383+1x500 198883+5x144 199603+1x300")
            (s "disk_smart_last_contact_timestamp_seconds" A "0+600x1000")
            (s "disk_health_last_run_timestamp_seconds" { part = "smart"; } "0+600x1000")
            (s "disk_health_last_run_timestamp_seconds" { part = "fast"; } "0+600x1000")
            (s "disk_selftest_ok_timestamp_seconds" (A // { kind = "short"; }) "0+600x1000")
            (s "zfs_scrub_last_end_timestamp_seconds" { pool = "tank"; } "0+600x1000")
            (s "zfs_scrub_errors" { pool = "tank"; } "0x1000")
            (s "zfs_pool_data_errors" { pool = "tank"; } "0x1000")
            (s "zfs_vdev_errors" (A // { model = "M"; pool = "tank"; type = "read"; }) "0x1000")
            (s "node_zfs_zpool_state" { state = "degraded"; zpool = "tank"; } "0x1000")
          ]
          (lib.concatMap (t: map (r: at t r.uid [ ]) health.rules) [ "20h" "4d" "6d" ])
        )
        # Offline: names the disk, one page for disk and pool together.
        (case
          [
            info
            (vdev "0x6 3x100")
            (s "disk_present" A "1x6 0x100")
            (s "node_zfs_zpool_state" { state = "degraded"; zpool = "tank"; } "0x6 1x100")
            (s "node_zfs_zpool_state" { state = "suspended"; zpool = "dead"; } "0x6 1x100")
          ]
          [
            (at "1h" "disk-pool-member-offline" [ ])
            (at "2h" "disk-pool-member-offline" [ (labels // { vdev = "v"; }) ])
            (at "2h" "disk-gone" [ ])
            (at "2h" "zpool" [ { instance = "h"; state = "suspended"; zpool = "dead"; } ])
          ]
        )
        # Degraded with every disk online still pages through the pool rule.
        (case
          [
            (vdev "0x100")
            (s "node_zfs_zpool_state" { state = "degraded"; zpool = "tank"; } "1x100")
          ]
          [ (at "2h" "zpool" [ { instance = "h"; state = "degraded"; zpool = "tank"; } ]) ]
        )
        # A disk outside any pool disappears.
        (case [ info (s "disk_present" A "1x6 0x100") ] [
          (at "1h" "disk-gone" [ ])
          (at "2h" "disk-gone" [ labels ])
        ])
        (case
          [
            info
            (s "disk_smart_passed" A "1x6 0x100")
            (s "disk_selftest_failed" A "0x12 1x100")
          ]
          [
            (at "90m" "disk-failing" [ (labels // { why = "its SMART verdict is FAILED"; }) ])
            (at "3h" "disk-failing" [
              (labels // { why = "its SMART verdict is FAILED"; })
              (labels // { why = "its last self-test failed"; })
            ])
          ]
        )
        # One reset; an hour later the machine reboots and counts from 0.
        (case [ info (s "disk_resets_24h" A "0x12 1x5 0x200") ] [
          (at "2h" "disk-reset" [ ])
          (at "130m" "disk-reset" [ labels ])
          (at "26h" "disk-reset" [ labels ])
          (at "28h" "disk-reset" [ ])
        ])
        # New errors page, also while the disk moves to another pool.
        (case
          [
            info
            (s "disk_info" { serial = "A"; model = "M"; pool = ""; } "0x900")
            (s "disk_new_errors" (A // { kind = "uncorrected"; }) "0x20 1x100 0x100")
            (s "disk_new_errors" (A // { kind = "defects"; }) "0x900")
          ]
          [
            (at "3h" "disk-errors-growing" [ ])
            (at "5h" "disk-errors-growing" [ (labels // { kind = "uncorrected"; why = "uncorrected errors"; }) ])
            (at "30h" "disk-errors-growing" [ ])
          ]
        )
        (case
          [
            info
            (s "disk_power_on_hours" A "33061x900")
            # 2880 a day on a disk used to 144
            (s "disk_delayed_corrected_errors" A "198383+1x144 198527+20x500")
          ]
          [
            (at "1d" "disk-corrected-errors-rising" [ ])
            (at "48h" "disk-corrected-errors-rising" [ labels ])
          ]
        )
        # bam 2026-12-28 (ms per read of its four disks), then the slow one
        # recovers; two more without reads must not hide it. Silent: a spread
        # at 2 to 8 ms, a nearly idle pool, HDDs beside an SSD.
        (case
          (lib.concatLists (
            lib.mapAttrsToList
              (serial: d: [
                (s "disk_info" { inherit serial; inherit (d) pool; model = "M"; } "1x2000")
                (s "disk_io_reads_total" { inherit serial; inherit (d) pool; type = d.type or "hdd"; } "0+${toString d.reads}x400")
                (s "disk_io_read_seconds_total" { inherit serial; inherit (d) pool; type = d.type or "hdd"; } d.seconds)
              ])
              {
                A = { pool = "tank"; reads = 18000; seconds = "0+2592x100 259200+900x300"; };
                B = { pool = "tank"; reads = 18000; seconds = "0+900x400"; };
                C = { pool = "tank"; reads = 18000; seconds = "0+1044x400"; };
                D = { pool = "tank"; reads = 18000; seconds = "0+900x400"; };
                E = { pool = "tank"; reads = 0; seconds = "0x400"; };
                E2 = { pool = "tank"; reads = 0; seconds = "0x400"; };
                F = { pool = "quick"; reads = 18000; seconds = "0+34x400"; };
                G = { pool = "quick"; reads = 18000; seconds = "0+140x400"; };
                H = { pool = "idle"; reads = 60; seconds = "0+1x400"; };
                I = { pool = "idle"; reads = 60; seconds = "0+9x400"; };
                J = { pool = "mixed"; reads = 18000; seconds = "0+9x400"; type = "ssd"; };
                K = { pool = "mixed"; reads = 18000; seconds = "0+900x400"; };
              }
          ))
          [
            (at "12h" "disk-slow" [ (labels // { type = "hdd"; }) ])
            (at "40h" "disk-slow" [ ])
          ]
        )
        # Stalled 13 % (bam before 12-24), 50 % for two hours, 50 % for 17 h,
        # over: it goes on firing for six hours after the average fell.
        (case
          [ (s "node_pressure_io_stalled_seconds_total" { } "0+78x100 7878+300x11 11256+78x99 19278+300x99 48978x200") ]
          (
            map (t: at t "host-io-stalled" [ ]) [ "16h" "18h" "19h" "20h" "22h" "34h" "61h" ]
            ++ map (t: at t "host-io-stalled" [ { instance = "h"; } ]) [ "50h" "60h" ]
          )
        )
        (case
          [
            info
            (s "disk_temperature_celsius" A "61x4 50x200 60x100")
            (s "disk_temperature_limit_celsius" A "60x400")
          ]
          [
            (at "9h" "disk-hot" [ ])
            (at "45h" "disk-hot" [ labels ])
          ]
        )
        (case
          [
            info
            up
            (s "zfs_scrub_errors" { pool = "tank"; } "2x100")
            (s "zfs_vdev_errors" (A // { model = "M"; pool = "tank"; type = "read"; }) "3x100")
            (s "zfs_vdev_errors" (A // { model = "M"; pool = "tank"; type = "checksum"; }) "4x100")
            (s "disk_wear_percent" A "90x100")
          ]
          [
            (at "1h" "zfs-scrub-errors" [
              { instance = "h"; pool = "tank"; why = "the last scrub ended with errors it could not repair"; }
            ])
            (at "1h" "zfs-vdev-errors" [ labels ])
            (at "2h" "disk-worn" [ labels ])
          ]
        )
        # Scrub 41 days old (time starts at 0, so only the age counts).
        (case [ (s "zfs_scrub_last_end_timestamp_seconds" { pool = "tank"; } "0x6000") ] [
          (at "39d" "zfs-scrub-overdue" [ ])
          (at "41d" "zfs-scrub-overdue" [ { instance = "h"; pool = "tank"; } ])
        ])
        # Units stopped, their series gone; and one disk that is mute.
        (case
          [
            up
            (s "disk_health_last_run_timestamp_seconds" { part = "fast"; } "0+600x12 _x2000")
            (s "disk_health_last_run_timestamp_seconds" { part = "smart"; } "0+600x2000")
            (s "disk_smart_last_contact_timestamp_seconds" A "0+600x12 7200x2000")
          ]
          [
            (at "3h" "disk-health-blind" [ ])
            # Still there after a week without the series.
            (at "10d" "disk-health-blind" [
              {
                instance = "h";
                part = "fast";
                why = "its disk-health units have not run (journalctl -u disk-health -u disk-health-smart)";
              }
              { instance = "h"; serial = "A"; why = "smartctl gets no answer from this disk"; }
            ])
          ]
        )
        # A laptop that sleeps does not count as blind; cm-pi has no disks.
        (case
          [
            (s "up" { } "1x12 _x500")
            {
              series = ''up{instance="cm-pi"}'';
              values = "1x500";
            }
            (s "disk_health_last_run_timestamp_seconds" { part = "fast"; } "0+600x12 _x500")
          ]
          [ (at "20h" "disk-health-blind" [ ]) ]
        )
      ];
    }
  );
in
pkgs.runCommand "disk-health-test"
  {
    nativeBuildInputs = [
      pkgs.python3
      pkgs.prometheus.cli
    ];
    DISK_HEALTH_PY = ./disk-health.py;
    FIXTURES = ./fixtures;
  }
  ''
    python3 ${./test_disk_health.py}
    promtool test rules ${cases}
    touch $out
  ''
