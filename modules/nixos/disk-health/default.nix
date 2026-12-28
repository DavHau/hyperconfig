/*
  Disk health for every machine with real disks: SMART values, ZFS state per
  disk and scrub results as metrics, plus regular SMART self-tests.

  ../monitoring-zfs-pools.nix only knows a pool's overall state, not which
  disk to pull, and nothing at all about disks outside ZFS. SMART alone is
  not enough either: SAS disks (bam) have no attribute table, so their
  values come from smartctl's JSON, which covers SAS, SATA and NVMe.

  Units, all ./disk-health.py:
  - disk-health (every minute, laptops 5): which known disks are there, each
    pool disk's ZFS state, error counters and read times, the last scrub's
    result, and how often the kernel had to reset an NVMe disk (its log).
  - disk-health-smart (every 30 min): SMART values. A disk in standby is not
    woken; its last values are repeated.
  - disk-health-selftest (every 10 min): starts at most one test per machine
    at a time, short ones weekly, long ones monthly (not on HDDs in a ZFS
    pool: the scrub reads them, and the test slows them). Not on battery, not
    while a scrub, resilver or borg backup (own or incoming) runs; a test is
    stopped when a scrub starts or the charger is unplugged, and repeated
    later. Long tests end before the next own backup, except on disks that
    need over 20 h (they give way to other reads and writes anyway).

  A disk is identified by its serial, the number printed on it. Every disk
  seen is remembered in /var/lib/disk-health, so one that disappears is
  still reported, by serial. A disk that left its pool first (zpool replace,
  detach) may be pulled freely; for any other one taken out for good:
  `disk-health forget <serial>`.

  Alert rules and their thresholds: ./rules.nix (used by
  ../monitoring-alerts.nix). Tests: ./test.nix (parser, scheduler, rules),
  ./vm-test.nix (a pool that loses disks).
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.diskHealth;
  zfs = config.boot.zfs.enabled;
  roaming = config.hyper.selfHeal.roaming or false;

  tool = pkgs.callPackage ./package.nix {
    zfs = if zfs then config.boot.zfs.package else null;
  };

  # Root, for raw disk access; nothing else of the system is writable.
  sandbox = {
    StateDirectory = "disk-health";
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateNetwork = true;
    NoNewPrivileges = true;
  };
in
{
  imports = [ ../textfile-metrics.nix ];

  options.hyper.diskHealth.enable = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Disk health metrics and SMART self-tests (header of modules/nixos/disk-health/default.nix).";
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [
      tool
      pkgs.smartmontools
    ];

    hyper.textfileMetrics = {
      disk-health = {
        unit = "disk-health";
        interval = if roaming then "5min" else "1min";
        keep = "disk_(info|present|resets_24h)|disk_io_.*|disk_health_.*|zfs_vdev_.*|zfs_scrub_.*|zfs_pool_data_errors";
        files = [
          {
            file = "disks.prom";
            command = "${lib.getExe tool} fast";
          }
        ];
        service = {
          description = "Write disk presence, ZFS vdev and scrub state for Alloy";
          serviceConfig = sandbox // {
            TimeoutStartSec = "3min";
          };
        };
      };
      disk-health-smart = {
        unit = "disk-health-smart";
        onBoot = "2min";
        interval = "30min";
        keep = "disk_.*";
        files = [
          {
            file = "smart.prom";
            command = "${lib.getExe tool} smart";
          }
        ];
        service = {
          description = "Write SMART values for Alloy";
          serviceConfig = sandbox // {
            TimeoutStartSec = "20min";
          };
        };
      };
    };

    systemd.services.disk-health-selftest = {
      description = "Start the next due SMART self-test";
      serviceConfig = sandbox // {
        Type = "oneshot";
        ExecStart = "${lib.getExe tool} selftest";
        TimeoutStartSec = "20min";
      };
    };
    systemd.timers.disk-health-selftest = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "15min";
        OnUnitInactiveSec = "10min";
      };
    };
  };
}
