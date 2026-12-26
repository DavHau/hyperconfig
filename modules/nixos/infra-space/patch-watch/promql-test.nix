# ./promql.nix through promtool: an overdue finding pages, one being worked
# on or mitigated only reaches the digest, a healthy fleet fires nothing, a
# check that stopped (its file still scraped) and one whose series vanished
# or never was both fire the blind alert.
{ pkgs }:
let
  promql = import ./promql.nix;
  rules = pkgs.writeText "rules.yml" (
    builtins.toJSON {
      groups = [
        {
          name = "t";
          rules = pkgs.lib.mapAttrsToList (alert: expr: { inherit alert expr; }) promql;
        }
      ];
    }
  );
  finding =
    host: mitigated: values: {
      series = ''patch_watch_finding_overdue{instance="som",host="${host}",bug="CVE-1",severity="critical",running="6.18.67",mitigated="${mitigated}",blocked="x"}'';
      inherit values;
    };
  check = instance: values: {
    series = ''patch_watch_last_check_timestamp_seconds{instance="${instance}"}'';
    inherit values;
  };
  at = eval_time: alertname: labels: {
    inherit eval_time alertname;
    exp_alerts = map (exp_labels: { inherit exp_labels; }) labels;
  };
  openLabels = host: mitigated: {
    instance = "som";
    inherit host mitigated;
    bug = "CVE-1";
    running = "6.18.67";
    severity = "critical";
  };
  cases = pkgs.writeText "cases.yml" (
    builtins.toJSON {
      rule_files = [ "${rules}" ];
      evaluation_interval = "10m";
      tests = [
        {
          interval = "10m";
          input_series = [
            # overdue after 12 h, fixed after 20 h
            (finding "a" "no" "0x71 1x47 _x40")
            (finding "b" "yes" "0x160")
            # checked at every sample; from 8 h on stopped, the old file
            # still scraped
            (check "som" "0+600x48 28800x120")
            {
              series = ''patch_watch_host_unknown_since_timestamp_seconds{instance="som",host="lap"}'';
              values = "0x1200";
            }
            # out of service: never reported as unseen
            {
              series = ''patch_watch_host_unknown_since_timestamp_seconds{instance="som",host="joy"}'';
              values = "0x1200";
            }
          ];
          alert_rule_test = [
            (at "11h" "overdue" [ ])
            (at "11h" "open" [
              (openLabels "a" "no")
              (openLabels "b" "yes")
            ])
            (at "13h" "overdue" [
              {
                instance = "som";
                host = "a";
                bug = "CVE-1";
                running = "6.18.67";
                blocked = "x";
              }
            ])
            (at "13h" "open" [ (openLabels "b" "yes") ])
            (at "22h" "overdue" [ ])
            (at "2h" "blind" [ ])
            (at "9h" "blind" [ ])
            (at "11h" "blind" [ { instance = "som"; } ])
            (at "24h" "unseen" [ ])
            (at "170h" "unseen" [
              {
                instance = "som";
                host = "lap";
              }
            ])
          ];
        }
        {
          # vanished after 1 h
          interval = "10m";
          input_series = [ (check "som" "0+600x6 _x60") ];
          alert_rule_test = [
            (at "2h" "blind" [ ])
            (at "4h" "blind" [ { instance = "som"; } ])
          ];
        }
        {
          # never reported at all
          interval = "10m";
          input_series = [ ];
          alert_rule_test = [ (at "3h" "blind" [ { instance = "som"; } ]) ];
        }
      ];
    }
  );
in
pkgs.runCommand "patch-watch-promql-test" { nativeBuildInputs = [ pkgs.prometheus.cli ]; } ''
  promtool test rules ${cases}
  touch $out
''
