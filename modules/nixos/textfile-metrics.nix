# Textfile metrics -> Mimir, the one helper for every exporter that writes
# Prometheus text files for Alloy (hyper.textfileMetrics.<name>).
#
# The clan-core monitoring client hardcodes its unix exporter collectors;
# Alloy runs `alloy run /etc/alloy` and merges every *.alloy file there into
# one config, so each entry adds /etc/alloy/<name>.alloy: its own
# `prometheus.exporter.unix` reading `directory` (plus `collectors`), a
# scrape, and a relabel keeping only `keep` before the upstream
# `prometheus.remote_write.mimir`. Inert where Alloy does not run.
#
# With `unit` set, the entry also gets that oneshot service and its timer
# (`onBoot`, `interval`, extra `timerConfig`), with `directory` as its
# RuntimeDirectory (kept across runs). The service writes the files:
#   - `files`: ordered list of { file; command; }; each command's stdout
#     goes to <directory>/<file>.tmp, and only after all of them succeeded
#     (pipefail) is each renamed into place, so Alloy never reads a
#     half-written file and a failed run keeps the last good set;
#   - or its own `service.script`/`ExecStart` (writers with their own flow
#     that rename into place themselves).
# `service` is merged into systemd.services.<unit> (user, sandboxing, path).
#
# Users: ./monitoring-zfs-pools.nix (the reference shape), ./recurring-tasks,
# ./monitoring-lan-dns.nix, ./searxng-canary, ./teamclaude-gateway/metrics.nix,
# ./exec-usage, ./restart-needed, ./unit-restarts, ./nix-daemon-reaper,
# ./voice-sophon, ./disk-health, ./io-stalls (own unit), ./laptop-health, ./zfs-growth,
# ./entity-storage/ext4.nix, ./guest-gcroots/sweep.nix, ./self-heal (written
# by its CLI, no unit), ./postgres-collation, ./postgres-dumps and
# ./slot-backup, ./bitmagnet/banlist.nix, ./bitmagnet/rematch.nix (own units). Each
# imports this file; ./spaces/agave and ./spaces/agave-fleet-sync-metrics.nix set
# entries only where the option exists. Alert
# rules: ./monitoring-alerts.nix; series dropped on laptops:
# ./monitoring-client.nix.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;

  entry =
    { name, config, ... }:
    {
      options = {
        alloyFile = mkOption {
          type = types.str;
          default = "${name}.alloy";
          description = "File name under /etc/alloy.";
        };
        component = mkOption {
          type = types.str;
          default = lib.replaceStrings [ "-" ] [ "_" ] name;
          description = "Label of the Alloy exporter and scrape components.";
        };
        relabelName = mkOption {
          type = types.str;
          default = config.component;
          description = "Label of the Alloy relabel component.";
        };
        directory = mkOption {
          type = types.str;
          default = "/run/${name}";
          description = "Directory with the *.prom files (the unit's RuntimeDirectory). Each `files` command is ONE command: its output redirect is appended to its last line.";
        };
        collectors = mkOption {
          type = types.listOf types.str;
          default = [ "textfile" ];
          description = "Collectors of the unix exporter.";
        };
        keep = mkOption {
          type = types.str;
          description = "Regex of the metric names sent to Mimir; everything else is dropped.";
        };
        scrapeInterval = mkOption {
          type = types.str;
          default = "60s";
        };
        unit = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Name of the oneshot service + timer writing the files; null if something else writes them.";
        };
        onBoot = mkOption {
          type = types.str;
          default = "1min";
          description = "OnBootSec of the timer.";
        };
        interval = mkOption {
          type = types.str;
          default = "1min";
          description = "OnUnitActiveSec of the timer.";
        };
        timerConfig = mkOption {
          type = types.attrs;
          default = { };
          description = "Extra [Timer] settings (RandomizedDelaySec, ...).";
        };
        files = mkOption {
          type = types.listOf (
            types.submodule {
              options = {
                file = mkOption { type = types.str; };
                command = mkOption {
                  type = types.str;
                  description = "Shell command whose stdout is the file.";
                };
              };
            }
          );
          default = [ ];
        };
        service = mkOption {
          type = types.attrs;
          default = { };
          description = "Merged into systemd.services.<unit> (serviceConfig, path, script or ExecStart, ...).";
        };
      };
    };

  cfg = config.hyper.textfileMetrics;
  withUnit = lib.filterAttrs (_: e: e.unit != null) cfg;

  script =
    e:
    let
      dir = e.directory;
    in
    "set -o pipefail\n"
    + lib.concatMapStrings (f: "${lib.removeSuffix "\n" f.command} > ${dir}/${f.file}.tmp\n") e.files
    + lib.concatMapStrings (f: "mv ${dir}/${f.file}.tmp ${dir}/${f.file}\n") e.files;

  alloy = e: ''
    prometheus.exporter.unix "${e.component}" {
      set_collectors = [ ${lib.concatMapStringsSep ", " (c: ''"${c}"'') e.collectors} ]
      textfile {
        directory = "${e.directory}"
      }
    }

    prometheus.scrape "${e.component}" {
      targets = prometheus.exporter.unix.${e.component}.targets
      forward_to = [prometheus.relabel.${e.relabelName}.receiver]
      scrape_interval = "${e.scrapeInterval}"
    }

    prometheus.relabel "${e.relabelName}" {
      forward_to = [prometheus.remote_write.mimir.receiver]

      rule {
        action = "keep"
        source_labels = ["__name__"]
        regex = "${e.keep}"
      }
    }
  '';
in
{
  options.hyper.textfileMetrics = mkOption {
    type = types.attrsOf (types.submodule entry);
    default = { };
    description = "Textfile exporters for Alloy -> Mimir (header of modules/nixos/textfile-metrics.nix).";
  };

  config = {
    assertions = lib.concatLists (lib.mapAttrsToList (n: e: [
      {
        assertion = e.files == [ ] || e.unit != null;
        message = "hyper.textfileMetrics.${n}: files need a unit to write them";
      }
      {
        # RuntimeDirectory is the directory's basename.
        assertion = e.unit == null || builtins.match "/run/[^/]+" e.directory != null;
        message = "hyper.textfileMetrics.${n}: directory must be /run/<name> when the helper's unit writes it";
      }
    ]) cfg);

    environment.etc = lib.mapAttrs' (
      _: e: lib.nameValuePair "alloy/${e.alloyFile}" { text = alloy e; }
    ) cfg;

    systemd.services = lib.mapAttrs' (
      _: e:
      lib.nameValuePair e.unit (
        lib.mkMerge [
          {
            serviceConfig = {
              Type = "oneshot";
              RuntimeDirectory = baseNameOf e.directory;
              RuntimeDirectoryPreserve = true;
            };
          }
          (lib.mkIf (e.files != [ ]) { script = script e; })
          e.service
        ]
      )
    ) withUnit;

    systemd.timers = lib.mapAttrs' (
      _: e:
      lib.nameValuePair e.unit {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = e.onBoot;
          OnUnitActiveSec = e.interval;
        }
        // e.timerConfig;
      }
    ) withUnit;
  };
}
