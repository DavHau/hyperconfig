# Torrents that must not be in bitmagnet's index (names that point to child
# sexual abuse material): the units around ./banned-names.patch, which keeps
# them out. Imported by ./default.nix; ./banlist-test.nix runs it alone.
#
#   - `termsFile`: further keywords, one per line, next to those bitmagnet
#     ships. Not in this public repo, where they would be a search list: a
#     clan var (./default.nix). bitmagnet doesn't start without the file.
#   - bitmagnet-banlist-count (daily): how many the index holds ->
#     bitmagnet_banned_torrents, alerts in ./banlist-rules.nix. Reads all
#     torrent names, and once a week (or after a hit, or with other keywords)
#     all file names.
#   - bitmagnet-banlist-purge (started by hand after the keywords changed or
#     the alert fired): deletes them with all that hangs on them, blocks the
#     hashes, vacuums, then restarts bitmagnet and `restartAfterPurge`, which
#     hold answers in memory. Goes on where it stopped, after a failure and
#     after a reboot.
#   Both read in table order at `maxMiBPerSecond` on average, and log counts
#   only, never a name or hash.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.bitmagnetBanlist;
  bm = config.services.bitmagnet;
  name = "bitmagnet-banlist";
  stateDir = "/var/lib/${name}";
  # Exists while a purge is under way; `bitmagnet banlist purge` removes it.
  underWay = "${stateDir}/purge.under-way";
  systemctl = "${config.systemd.package}/bin/systemctl";
  service = command: {
    after = [
      "bitmagnet.service"
      "postgresql.service"
    ];
    restartIfChanged = false;
    startLimitIntervalSec = 0;
    serviceConfig = {
      Type = "oneshot";
      User = bm.user;
      Group = bm.group;
      ExecStart = "${lib.getExe bm.package} banlist ${command} --stateDir ${stateDir} --maxMiBPerSecond ${toString cfg.maxMiBPerSecond} --maxPerMille ${toString cfg.maxPerMille}";
      StateDirectory = name;
      WorkingDirectory = stateDir;
      # Alloy reads the metrics.
      UMask = "0022";
      Restart = "on-failure";
      RestartSec = "5min";
      Nice = 19;
      CPUWeight = 10;
      IOWeight = 10;
      IOSchedulingClass = "idle";
      MemoryMax = "1G";
      OOMScoreAdjust = 500;
      # postgres is on a unix socket.
      PrivateNetwork = true;
      RestrictAddressFamilies = [ "AF_UNIX" ];
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
    };
  };
in
{
  imports = [ ../textfile-metrics.nix ];

  options.hyper.bitmagnetBanlist = {
    termsFile = lib.mkOption {
      type = lib.types.str;
      description = "File with further banned keywords (format: internal/banlist/matcher.go in ./banned-names.patch), readable by bitmagnet's user.";
    };
    maxMiBPerSecond = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      description = "Average read rate of a count or purge.";
    };
    maxPerMille = lib.mkOption {
      type = lib.types.ints.positive;
      default = 20;
      description = "A purge stops when a larger share of the names is banned: the keywords must be wrong then (som, 2027-01-01: 0.4).";
    };
    restartAfterPurge = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Further units that keep bitmagnet's answers in memory.";
    };
  };

  config = {
    services.bitmagnet.settings.banlist.terms_file = cfg.termsFile;

    systemd.services."${name}-count" = lib.mkMerge [
      (service "count")
      { description = "Count the banned torrents in bitmagnet's index"; }
    ];
    systemd.timers."${name}-count" = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 05:20";
        RandomizedDelaySec = "20min";
        Persistent = true;
      };
    };

    systemd.services."${name}-purge" = lib.mkMerge [
      (service "purge")
      {
        description = "Remove the banned torrents from bitmagnet's index";
        serviceConfig = {
          ExecStartPre = "${pkgs.coreutils}/bin/touch ${underWay}";
          # "+": as root. restart: a count already running saw the index before.
          ExecStartPost = [
            "+${systemctl} --no-block try-restart ${
              lib.escapeShellArgs ([ "bitmagnet.service" ] ++ cfg.restartAfterPurge)
            }"
            "+${systemctl} --no-block restart ${name}-count.service"
          ];
        };
      }
    ];
    systemd.services."${name}-purge-resume" = {
      description = "Go on with a purge of bitmagnet's index that a reboot ended";
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = underWay;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${systemctl} --no-block start ${name}-purge.service";
      };
    };

    hyper.textfileMetrics.${name} = {
      directory = stateDir;
      keep = "bitmagnet_banned_.*";
    };
  };
}
