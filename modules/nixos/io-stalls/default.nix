/*
  Records who used the disks while an fsync hung, so a host that stood still
  has a named suspect afterwards.

  Why: on 2026-12-28 som's services stood still for up to 74 s, 38 times over
  5 s in one evening, and nothing on record said why. TeamClaude and journald
  were waiting in fsync on zroot (seen live the night after). Pressure (PSI)
  does not show it: at 23:16 it was no higher than in quiet minutes. So this
  measures what the services feel.

  io-stalls (./io_stalls.py) writes 4 KiB and fsyncs it every 5 s on the root
  filesystem. When one takes 5 s or more it logs one JSON line: how long, who
  wrote and read most (units, containers and users), each disk's latency, the
  pressure, and what blocked tasks waited for. `journalctl -u io-stalls`.
  The top writer and reader are suspects, not a proof: they may have used
  another disk, and ZFS' own work (a scrub, freeing) has no process to name.
  Where a process and its parent both ended within the window, init.scope can
  be charged with what they wrote earlier; a process that ignores SIGCHLD can
  be charged with too little.

  Metrics io_stall_* go through ../textfile-metrics.nix; the digest warning is
  ./rule.nix, used by ../monitoring-alerts.nix. Test: ./test.nix.

  Off on roaming machines: a write every 5 s keeps their disk awake.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
{
  imports = [ ../textfile-metrics.nix ];

  options.hyper.ioStalls.enable = lib.mkOption {
    type = lib.types.bool;
    default = !(config.hyper.selfHeal.roaming or false);
    defaultText = lib.literalExpression "!config.hyper.selfHeal.roaming";
    description = "Record who used the disks while an fsync hung (header of modules/nixos/io-stalls/default.nix).";
  };

  config = lib.mkIf config.hyper.ioStalls.enable {
    hyper.textfileMetrics.io-stalls.keep = "io_stall.*";

    systemd.services.io-stalls = {
      description = "Record who used the disks while an fsync hung";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${lib.getExe pkgs.python3} -P ${./io_stalls.py} --probe /var/lib/io-stalls/probe --out /run/io-stalls/io-stalls.prom";
        Restart = "always";
        RestartSec = 30;
        StateDirectory = "io-stalls";
        RuntimeDirectory = "io-stalls";
        # Must keep running while the host is short of memory.
        MemorySwapMax = 0;
        MemoryMax = "256M";
        # Root, for the I/O counters and kernel stacks of all processes.
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateNetwork = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = [
          "CAP_SYS_PTRACE"
          "CAP_SYS_ADMIN"
          "CAP_DAC_READ_SEARCH"
        ];
      };
    };
  };
}
