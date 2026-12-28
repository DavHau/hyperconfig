# ./rule.nix through promtool (check zfs-growth): the grower is named, steady
# data and a pool with room are not, and the same growth that is harmless
# with much space left fires when little is. New datasets and owners count
# from 0, and of two pools only the growing one's own numbers count.
{ pkgs }:
let
  r = import ./rule.nix;
  rules = pkgs.writeText "rules.yml" (
    builtins.toJSON {
      groups = [
        {
          name = "t";
          rules = [
            {
              alert = "who";
              inherit (r) expr for;
            }
          ];
        }
      ];
    }
  );
  series = name: labels: values: {
    series = "${name}{${labels}}";
    inherit values;
  };
  # 5 min samples; GB as 1e9. 2 h flat, then 2 h of change.
  named = host: name: used: avail: step: [
    (series "zfs_pool_used_bytes" ''instance="${host}",pool="${name}"'' "${used}e9x24 ${used}e9+${step}e9x24")
    (series "zfs_pool_avail_bytes" ''instance="${host}",pool="${name}"'' "${avail}e9x24 ${avail}e9-${step}e9x24")
  ];
  pool = host: named host "z";
  ds = host: name: v: series "zfs_dataset_referenced_bytes" ''instance="${host}",dataset="${name}"'' v;
  owner = host: name: v: series "zfs_root_owner_used_bytes" ''instance="${host}",dataset="z/root",owner="${name}"'' v;
  flat = "300e9x48";
  grows = "100e9x24 100e9+1e9x24";
  cases = pkgs.writeText "cases.yml" (
    builtins.toJSON {
      rule_files = [ "${rules}" ];
      evaluation_interval = "5m";
      tests = [
        {
          interval = "5m";
          input_series =
            # tight: 60 GB left of 2000, shrinking by 1 GB per 5 min
            pool "tight" "1940" "60" "1"
            ++ [
              (ds "tight" "z/store" grows)
              (ds "tight" "z/steady" flat)
              (ds "tight" "z/root" grows)
              (owner "tight" "agent" grows)
              (owner "tight" "other" flat)
            ]
            # past 85 %, but 250 GB left: the same growth is no news
            ++ pool "room" "1750" "250" "1"
            ++ [ (ds "room" "z/store" grows) ]
            # half empty
            ++ pool "empty" "50" "50" "1"
            ++ [ (ds "empty" "z/store" grows) ]
            # tight, one grows while another shrinks: nothing is lost
            ++ pool "moved" "1970" "30" "0"
            ++ [ (ds "moved" "z/store" grows) ]
            # not there 2 h ago, then more than 100 GB within 2 h
            ++ pool "new" "1900" "120" "4"
            ++ [
              (ds "new" "z/steady" flat)
              (ds "new" "z/fresh" "_x24 2e9+4e9x24")
              (owner "new" "other" flat)
              (owner "new" "fresh" "_x24 2e9+4e9x24")
            ]
            # two pools: the full one has room, the half empty one shrinks
            ++ named "two" "big" "27000" "3000" "0"
            ++ named "two" "small" "60" "60" "1"
            ++ [
              (ds "two" "big/a" flat)
              (ds "two" "small/a" grows)
            ]
            # two pools: the grower's is the one with more room left
            ++ named "both" "big" "9500" "500" "10"
            ++ named "both" "small" "1900" "100" "0"
            ++ [
              (ds "both" "big/a" "100e9x24 100e9+10e9x24")
              (ds "both" "small/a" flat)
            ];
          alert_rule_test = [
            {
              eval_time = "2h";
              alertname = "who";
              exp_alerts = [ ];
            }
            {
              eval_time = "4h";
              alertname = "who";
              exp_alerts = map (exp_labels: { inherit exp_labels; }) [
                {
                  instance = "tight";
                  pool = "z";
                  what = "z/store";
                }
                {
                  instance = "tight";
                  pool = "z";
                  what = "files of agent in the root filesystem";
                }
                {
                  instance = "new";
                  pool = "z";
                  what = "z/fresh";
                }
                {
                  instance = "new";
                  pool = "z";
                  what = "files of fresh in the root filesystem";
                }
                {
                  instance = "both";
                  pool = "big";
                  what = "big/a";
                }
              ];
            }
          ];
        }
      ];
    }
  );
in
pkgs.runCommand "zfs-growth" { nativeBuildInputs = [ pkgs.prometheus.cli ]; } ''
  promtool test rules ${cases}
  touch $out
''
