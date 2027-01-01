# bitmagnet's slow pass over the torrents indexed before ./strict-match.patch:
# films and series that only the names of the video files reveal, newest first.
#
# Nothing starts by itself with a deploy. `bitmagnet-rematch` (root):
#   start    run it, now and after every restart, until it is through
#   pause    stop it; `start` goes on from there
#   status   how far it is, as JSON
#   undo     take its matches back: all, or --content tv_show:tmdb:30688
#   reset    the next start begins with the newest torrent again; needed
#            after a longer TMDB outage, whose new torrents stay unmatched
# `undo` runs the default workflow without any lookup, so its rules for
# deleting (banned keywords) apply to those torrents as they stand then.
# Every match of the strict rules, by the pass or by the crawler, carries the
# tag `strict-match` in torrent_tags; `undo` goes by it. To keep the crawler
# from making new ones, set services.bitmagnet.settings.classifier.flags
# .strict_match_enabled = false first.
#
# A banned name (./banlist.nix) is skipped before any rule reads it; removing
# those torrents is the purge's part.
#
# Load: it reads small batches, writes only the matches found, without waiting
# for an fsync (synchronous_commit=off: a crash costs the last moment's work,
# which is done again), and waits while the disk is busy, for 5 min after
# ../io-stalls saw an fsync hang, and while new torrents wait for the
# classifier. Its TMDB requests (4/s at most) leave like bitmagnet's own.
#
# Progress: bitmagnet_rematch_* through ../textfile-metrics.nix; alert when it
# runs but gets nowhere: ./rematch-rule.nix. Test: ./rematch-test.nix.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.bitmagnet;
  main = config.systemd.services.bitmagnet.serviceConfig;
  unit = "bitmagnet-rematch";
  wanted = "/var/lib/${unit}/wanted";
  dsn = lib.concatStringsSep " " [
    "host=${config.services.bitmagnet.settings.postgres.host}"
    "user=${config.services.bitmagnet.settings.postgres.user}"
    "dbname=${config.services.bitmagnet.settings.postgres.name}"
    "application_name=${unit}"
    "synchronous_commit=off"
  ];
  bitmagnet = lib.getExe' config.services.bitmagnet.package "bitmagnet";
  cli = pkgs.writeShellApplication {
    name = unit;
    runtimeInputs = [
      config.systemd.package
      pkgs.coreutils
    ];
    text = ''
      # As the service: its user, tunnel and TMDB key.
      as_service() {
        systemd-run --quiet --pipe --wait --collect \
          -p User=${main.User} -p Group=${main.Group} -p WorkingDirectory=/var/lib/bitmagnet \
          ${lib.concatMapStringsSep " " (f: "-p EnvironmentFile=${f}") (lib.toList (main.EnvironmentFile or [ ]))} \
          -p BindReadOnlyPaths=/etc/xdg/bitmagnet/config.yml -p Nice=19 -p IOWeight=10 \
          -E POSTGRES_DSN=${lib.escapeShellArg dsn} ${bitmagnet} rematch "$@"
      }
      case "''${1-}" in
        start)
          mkdir -p ${dirOf wanted}
          touch ${wanted}
          systemctl start --no-block ${unit}.service
          ;;
        pause)
          rm -f ${wanted}
          systemctl stop ${unit}.service
          ;;
        # The program logs to stdout too, e.g. while the database starts.
        status) as_service status | tail -n 1 ;;
        undo | reset)
          if systemctl is-active --quiet ${unit}.service; then
            echo "pause it first: ${unit} pause" >&2
            exit 1
          fi
          as_service "$@"
          ;;
        *)
          echo "usage: ${unit} start|pause|status|undo [--content <type>:<source>:<id>]|reset" >&2
          exit 2
          ;;
      esac
    '';
  };
in
{
  imports = [ ../textfile-metrics.nix ];

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ cli ];
    hyper.textfileMetrics.${unit}.keep = "bitmagnet_rematch_.*";

    systemd.services.${unit} = {
      description = "bitmagnet: recognise films and series among the torrents already indexed";
      wantedBy = [ "multi-user.target" ];
      requires = [ "bitmagnet-db.service" ];
      # The crawler's process brings the database up to date first.
      after = [
        "bitmagnet-db.service"
        "bitmagnet.service"
      ];
      unitConfig.ConditionPathExists = wanted;
      environment = {
        POSTGRES_DSN = dsn;
        TMDB_RATE_LIMIT = "250ms";
      };
      serviceConfig =
        removeAttrs main [
          "ExecStart"
          "ExecStartPre"
          "ExecStartPost"
          "StateDirectory"
          # It hides /proc/pressure.
          "ProcSubset"
        ]
        // {
          ExecStart = "${bitmagnet} rematch run --metrics /run/${unit}/${unit}.prom";
          Restart = "on-failure";
          RestartSec = 60;
          RuntimeDirectory = unit;
          # The alert has to see through a crash loop.
          RuntimeDirectoryPreserve = "restart";
          # Alloy reads the metrics.
          UMask = "0022";
          MemoryMax = "1G";
          MemorySwapMax = "512M";
          CPUWeight = 5;
          IOWeight = 5;
          IOSchedulingClass = "idle";
          CPUSchedulingPolicy = "idle";
          Nice = 19;
          OOMScoreAdjust = 800;
        };
    };
  };
}
