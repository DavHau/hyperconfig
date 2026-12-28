/*
  Safety net for nix-daemon (every machine, ../common.nix): every 2 min
  nix-daemon-reaper (./reaper.py) reaps per-connection workers whose
  client is verifiably gone (POLLHUP on a pidfd_getfd copy of the
  worker's daemon-socket connection, not the client pid in argv, which
  means nothing for clients in containers) for >= 15 min, and exports
  their counts, the number of processes queued on gc.lock and whether a
  scheduled GC unit holds it (textfile metrics, ../textfile-metrics.nix).
  Alerts (../monitoring-alerts.nix): reaped workers (a reap means a bug
  left them: look, don't rely on it), dead-client workers piling up,
  gc.lock waiters for 30 min while no fast-nix-gc unit holds it (a GC
  unit's run is bounded by its TimeoutStartSec, ../fast-nix-gc).

  Why: until 2026-12-18 nix's in-daemon auto-GC (min-free) queued one GC
  per worker on gc.lock and a waiting worker never noticed its client
  leave; ~2500 such workers piled up on som and every build hung. That
  root cause is gone (../fast-nix-gc: min-free stays 0, one external
  free-space GC); this catches any other way a worker outlives its
  client. Live workers (a client still connected, however long its build)
  are never touched.

  nix-build-dirs-clean (hourly, ./build-dirs.sh) removes the build
  directories such a worker left, and those of `--keep-failed` after 7
  days. nix's tmpfiles rule only takes what nobody read for 7 days, and on
  som something reads them (2026-12-28: 13 were left, the oldest 12 days
  old). Test: ./test.nix.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  dir = "/run/nix-daemon-reaper";
  reaper = pkgs.writers.writePython3Bin "nix-daemon-reaper" {
    flakeIgnore = [ "E501" "E203" "W503" ];
  } (builtins.readFile ./reaper.py);
  cleanBuildDirs = pkgs.writeShellApplication {
    name = "nix-build-dirs-clean";
    runtimeInputs = [ pkgs.coreutils ];
    text = builtins.readFile ./build-dirs.sh;
  };
in
{
  imports = [ ../textfile-metrics.nix ];

  config = lib.mkIf config.nix.enable {
    environment.systemPackages = [ reaper ];
    systemd.services.nix-build-dirs-clean = {
      description = "Remove build directories of killed nix-daemon workers";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe cleanBuildDirs;
        Nice = 19;
        IOSchedulingClass = "idle";
        TimeoutStartSec = "1h";
      };
      startAt = "hourly";
    };
    hyper.textfileMetrics.nix-daemon-reaper = {
      directory = dir;
      unit = "nix-daemon-reaper";
      interval = "2min";
      keep = "nix_daemon_workers|nix_daemon_workers_client_closed|nix_daemon_worker_client_closed_max_age_seconds|nix_daemon_workers_reaped_total|nix_gc_lock_waiters|nix_gc_lock_held_by_gc_unit";
      service = {
        description = "Reap nix-daemon workers whose client is gone; worker and gc.lock metrics";
        path = [ config.systemd.package ];
        serviceConfig = {
          StateDirectory = "nix-daemon-reaper";
          ExecStart = "${lib.getExe reaper} --after 900 --prom ${dir}/nix-daemon.prom";
          # a hang must not stop every later run and freeze the metrics
          TimeoutStartSec = "5min";
        };
      };
    };
  };
}
