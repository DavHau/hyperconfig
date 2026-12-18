/*
  Safety net for nix-daemon (every machine, ../common.nix): every 2 min
  nix-daemon-reaper (./reaper.py) reaps per-connection workers whose
  client is verifiably gone (the accepted daemon-socket connection has no
  peer any more, checked through sock_diag, not the client pid in argv,
  which means nothing for clients in containers) for >= 15 min, and
  exports their counts plus the number of processes queued on gc.lock
  (textfile metrics, ../textfile-metrics.nix). Alerts
  (../monitoring-alerts.nix): reaped workers (a reap means a bug left
  them: look, don't rely on it), dead-client workers piling up, gc.lock
  waiters for 15 min.

  Why: until 2026-12-18 nix's in-daemon auto-GC (min-free) queued one GC
  per worker on gc.lock and a waiting worker never noticed its client
  leave; ~2500 such workers piled up on som and every build hung. That
  root cause is gone (../fast-nix-gc: min-free stays 0, one external
  free-space GC); this catches any other way a worker outlives its
  client. Live workers (a client still connected, however long its build)
  are never touched. Test: ./test.nix.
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
in
{
  imports = [ ../textfile-metrics.nix ];

  config = lib.mkIf config.nix.enable {
    environment.systemPackages = [ reaper ];
    hyper.textfileMetrics.nix-daemon-reaper = {
      directory = dir;
      unit = "nix-daemon-reaper";
      interval = "2min";
      keep = "nix_daemon_workers|nix_daemon_workers_client_closed|nix_daemon_worker_client_closed_max_age_seconds|nix_daemon_workers_reaped_total|nix_gc_lock_waiters";
      service = {
        description = "Reap nix-daemon workers whose client is gone; worker and gc.lock metrics";
        path = [
          config.systemd.package
          pkgs.iproute2
        ];
        serviceConfig = {
          StateDirectory = "nix-daemon-reaper";
          ExecStart = "${lib.getExe reaper} --after 900 --prom ${dir}/nix-daemon.prom";
        };
      };
    };
  };
}
