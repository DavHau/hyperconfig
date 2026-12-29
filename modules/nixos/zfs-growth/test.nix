# ./rule.nix through promtool (check zfs-growth): the grower is named, steady
# data and a pool with room are not, and the same growth that is harmless
# with much space left fires when little is. New datasets and owners count
# from 0, and of two pools only the growing one's own numbers count. som's
# 2026-12-18 names the owner in either place, within an hour of its start.
{ pkgs }:
let
  inherit (pkgs) lib;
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
    (series "zfs_pool_used_bytes" ''instance="${host}",pool="${name}"''
      "${used}e9x24 ${used}e9+${step}e9x24"
    )
    (series "zfs_pool_avail_bytes" ''instance="${host}",pool="${name}"''
      "${avail}e9x24 ${avail}e9-${step}e9x24"
    )
  ];
  pool = host: named host "z";
  ds =
    host: name: v:
    series "zfs_dataset_referenced_bytes" ''instance="${host}",dataset="${name}"'' v;
  ownerIn =
    dataset: host: name: v:
    series "zfs_root_owner_used_bytes" ''instance="${host}",dataset="${dataset}",owner="${name}"'' v;
  owner = ownerIn "z/root";
  tmp = "z/root/nobackup/var-tmp";
  # som on 2026-12-18 from 05:00 UTC, in 15 min steps (Mimir), stretched to
  # this test's 5 min samples: 223 GB into one user's /var/tmp, 06:45-09:00.
  stretch = map (v: "${toString v}e9 ${toString v}e9 ${toString v}e9");
  usedThen = [
    2226
    2225
    2225
    2228
    2226
    2221
    2225
    2227
    2259
    2274
    2297
    2331
    2355
    2377
    2353
    2354
    2373
  ];
  availThen = [
    283
    283
    283
    280
    282
    287
    283
    281
    252
    237
    214
    179
    156
    134
    158
    157
    139
  ];
  rootThen = [
    158
    158
    158
    158
    158
    158
    158
    158
    185
    202
    238
    273
    295
    318
    341
    364
    381
  ];
  # The owner's own series starts at 1 GB: absent before.
  grewThen = lib.drop 8 (map (v: v - 158) rootThen);
  dec18 = host: [
    (series "zfs_pool_used_bytes" ''instance="${host}",pool="z"'' (toString (stretch usedThen)))
    (series "zfs_pool_avail_bytes" ''instance="${host}",pool="z"'' (toString (stretch availThen)))
    (owner host "root" "33e9x51")
  ];
  grower = "_x24 ${toString (stretch grewThen)}";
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
            ]
            # /var/tmp in the root filesystem, as it was
            ++ dec18 "then"
            ++ [
              (ds "then" "z/root" (toString (stretch rootThen)))
              (owner "then" "agent" grower)
            ]
            # and on its own dataset, as it is now
            ++ dec18 "now"
            ++ [
              (ds "now" "z/root" "158e9x51")
              (ds "now" tmp grower)
              (ownerIn tmp "now" "agent" grower)
            ];
          alert_rule_test = [
            {
              eval_time = "2h";
              alertname = "who";
              exp_alerts = [ ];
            }
            {
              eval_time = "2h50m";
              alertname = "who";
              exp_alerts = map (exp_labels: { inherit exp_labels; }) [
                {
                  instance = "new";
                  pool = "z";
                  what = "z/fresh";
                }
                {
                  instance = "new";
                  pool = "z";
                  what = "files of fresh in z/root";
                }
                {
                  instance = "then";
                  pool = "z";
                  what = "files of agent in z/root";
                }
                {
                  instance = "now";
                  pool = "z";
                  what = "files of agent in ${tmp}";
                }
              ];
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
                  what = "files of agent in z/root";
                }
                {
                  instance = "new";
                  pool = "z";
                  what = "z/fresh";
                }
                {
                  instance = "new";
                  pool = "z";
                  what = "files of fresh in z/root";
                }
                {
                  instance = "both";
                  pool = "big";
                  what = "big/a";
                }
                {
                  instance = "then";
                  pool = "z";
                  what = "files of agent in z/root";
                }
                {
                  instance = "now";
                  pool = "z";
                  what = "files of agent in ${tmp}";
                }
              ];
            }
          ];
        }
      ];
    }
  );
  # ./plain-rule.nix: hourly samples, a flat day and then a day of growth.
  p = import ./plain-rule.nix;
  plainRules = pkgs.writeText "plain-rules.yml" (
    builtins.toJSON {
      groups = [
        {
          name = "t";
          rules = [
            {
              alert = "who";
              inherit (p) expr for;
            }
          ];
        }
      ];
    }
  );
  dir =
    host: name: v:
    series "plain_dir_used_bytes" ''instance="${host}",dir="${name}"'' v;
  left = host: v: series "plain_fs_avail_bytes" ''instance="${host}"'' v;
  plainCases = pkgs.writeText "plain-cases.yml" (
    builtins.toJSON {
      rule_files = [ "${plainRules}" ];
      evaluation_interval = "15m";
      tests = [
        {
          # As often as Alloy scrapes, near enough: an instant query looks
          # back 5 min only.
          interval = "4m";
          input_series = [
            # 36 GB a day with 140 GB left; a neighbour that stays as it is
            (left "tight" "140e9x800")
            (dir "tight" "/home/a" "50e9x360 50e9+0.1e9x440")
            (dir "tight" "/home/b" "300e9x800")
            # the same with 460 GB left
            (left "room" "460e9x800")
            (dir "room" "/home/a" "50e9x360 50e9+0.1e9x440")
            # new since: counts from 0
            (left "new" "140e9x800")
            (dir "new" "/home/b" "300e9x800")
            (dir "new" "/var/lib/x" "_x360 2e9+0.1e9x440")
          ];
          alert_rule_test = [
            {
              eval_time = "24h";
              alertname = "who";
              exp_alerts = [ ];
            }
            {
              eval_time = "46h";
              alertname = "who";
              exp_alerts = [
                {
                  exp_labels = {
                    instance = "tight";
                    dir = "/home/a";
                  };
                }
                {
                  exp_labels = {
                    instance = "new";
                    dir = "/var/lib/x";
                  };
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
  promtool test rules ${plainCases}
  touch $out
''
