/*
  Runs the agents' evaluations and checks of pushed commits on this machine
  (vit), so that they don't wait in som's nix line. The client `remote-check`
  (./client.py) is in infra-space (../infra-space/guest.nix) and falls back
  to its own machine when this one is unreachable or full.

  Not a nix remote builder: those move builds only, and the evaluations are
  the heavy part. The callers' key gets a forced command (./server.py) of an
  unprivileged user: push a commit, start, status, log, cancel. No shell. Any
  commit's checks run, but as any user's builds do: in nix's sandbox.

  How many run at once follows from what is free (./server.py): memory,
  disk (reserved per build, as measured in its earlier runs), and whether a
  service in `protect` waits for the disk. `keepMemoryGiB` and `keepDiskGiB` stay free for the machine's own
  work. Jobs are on disk and go on after a restart. Builds run in the
  nix-daemon, so that gets the same limits here (every build on this
  machine): the last to get CPU, the first to go when memory runs out.
  Results are garbage at once; how soon that is collected is
  hyper.fastNixGc's (../fast-nix-gc), which should start above keepDiskGiB.
  When the service has not worked for 15 min, whatever the reason (stopped,
  hangs, dies at each start), remote-checks-alive.service fails, which the
  failed-unit alert reports (../monitoring-alerts.nix): with Restart=always
  the service itself is never `failed`. Its jobs end then.
  Tests: ./test.nix (queue, limits, fallback), ./vm-test.nix.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.remoteChecks;
  dir = "/var/lib/remote-checks";
  # what the service and the forced command share
  run = pkgs.writeShellScript "remote-checks" ''
    export PATH=${
      lib.makeBinPath [
        config.nix.package
        pkgs.git
        pkgs.coreutils
      ]
    } HOME=${dir} NIX_REMOTE=daemon
    export BUILD_DISK_GIB=''${BUILD_DISK_GIB:-${toString cfg.buildDiskGiB}}
    export KEEP_MEM_GIB=${toString cfg.keepMemoryGiB} KEEP_DISK_GIB=${toString cfg.keepDiskGiB} STOP_DISK_GIB=${toString cfg.stopDiskGiB}
    export PROTECT=${lib.escapeShellArg (toString cfg.protect)}
    export DISK_GIB=${lib.escapeShellArg (builtins.toJSON cfg.diskGiB)} MEMORY_MAX_GIB=${toString cfg.memoryMaxGiB}
    exec ${lib.getExe (import ./package.nix { inherit pkgs; }).server} "$1"
  '';
in
{
  options.hyper.remoteChecks = {
    enable = lib.mkEnableOption "running agents' evaluations and checks here";
    keyFile = lib.mkOption {
      type = lib.types.path;
      default =
        config.clan.core.settings.directory + "/vars/shared/infra-space-ssh/id_ed25519.pub/value";
      defaultText = lib.literalMD "the shared clan var `infra-space-ssh`";
      description = "Public key of the callers, held to the forced command.";
    };
    keepMemoryGiB = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 12;
      description = "Memory left available for the machine's own work.";
    };
    keepDiskGiB = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 50;
      description = "Disk space left free, beside what running jobs may still need.";
    };
    stopDiskGiB = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 30;
      description = "With less disk space free than this, the build started last is stopped.";
    };
    buildDiskGiB = lib.mkOption {
      type = lib.types.ints.positive;
      default = 15;
      description = "Disk space to reserve for a check until three of its runs were measured.";
    };
    diskGiB = lib.mkOption {
      type = lib.types.attrsOf lib.types.ints.positive;
      default = {
        # two members' disk images, 29 GB written on 2026-12-28
        infra-space = 32;
      };
      description = "The least to reserve for checks known to need more than `buildDiskGiB`.";
    };
    protect = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "speech-stt.service" ];
      description = "System services, directly in a top-level slice, that come first: no build starts while one of them waits for the disk over 10 % of the time.";
    };
    memoryMaxGiB = lib.mkOption {
      type = lib.types.ints.positive;
      default = 36;
      description = "MemoryMax of all evaluations together, and of all builds together.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = map (unit: {
      assertion =
        lib.hasSuffix ".service" unit
        && config.systemd.services ? ${lib.removeSuffix ".service" unit};
      message = "hyper.remoteChecks.protect: there is no ${unit} here.";
    }) cfg.protect;

    users.groups.remote-checks = { };
    users.users.remote-checks = {
      isSystemUser = true;
      group = "remote-checks";
      home = dir;
      # sshd runs the forced command with it
      shell = pkgs.bashInteractive;
      openssh.authorizedKeys.keys = [
        ''restrict,command="${run} ssh" ${lib.trim (builtins.readFile cfg.keyFile)}''
      ];
    };

    systemd.services.remote-checks = {
      description = "Agents' evaluations and checks";
      wantedBy = [ "multi-user.target" ];
      after = [ "nix-daemon.socket" ];
      serviceConfig = {
        User = "remote-checks";
        StateDirectory = "remote-checks";
        StateDirectoryMode = "0700";
        ExecStart = "${run} serve";
        Restart = "always";
        RestartSec = 5;
        # it stops its jobs itself and puts them back into the queue
        KillMode = "mixed";
        TimeoutStopSec = 90;
        MemoryMax = "${toString cfg.memoryMaxGiB}G";
        MemorySwapMax = "4G";
        # one evaluation out of memory is not the others' end
        OOMPolicy = "continue";
        Nice = 10;
        CPUWeight = 20;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
      };
    };

    # What running builds have on disk: their directories are root's alone, so
    # this may read all files, but sees little beside them. Without it all is
    # reserved in full.
    systemd.services.remote-checks-usage = {
      description = "Disk space of running builds, for remote-checks.service";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${run} usage";
        DynamicUser = true;
        AmbientCapabilities = [ "CAP_DAC_READ_SEARCH" ];
        CapabilityBoundingSet = [ "CAP_DAC_READ_SEARCH" ];
        RuntimeDirectory = "remote-checks-usage";
        ProtectHome = true;
        TemporaryFileSystem = [
          "/var"
          "/run"
        ];
        BindPaths = [ "/run/remote-checks-usage" ];
        InaccessiblePaths = [
          "-/etc/shadow"
          "-/etc/ssh"
          "-/boot"
        ];
        PrivateNetwork = true;
        RestrictAddressFamilies = "none";
        RestrictNamespaces = true;
        ProtectKernelTunables = true;
        SystemCallFilter = [ "@system-service" ];
        Restart = "always";
        RestartSec = 30;
        Nice = 19;
        IOSchedulingClass = "idle";
        MemoryMax = "512M";
        # one for each level of a tree
        LimitNOFILE = 65536;
      };
    };

    systemd.services.remote-checks-alive = {
      description = "Fails while remote-checks.service does not work";
      # Each run makes it `activating` for some seconds, and the alert wants
      # 15 min of `failed` on end: so less often than that.
      startAt = "*:0/20";
      serviceConfig = {
        Type = "oneshot";
        User = "remote-checks";
        ExecStart = "${run} alive";
        TimeoutStartSec = 60;
      };
    };

    systemd.services.nix-daemon.serviceConfig = {
      CPUWeight = 20;
      OOMScoreAdjust = 800;
      MemoryMax = "${toString cfg.memoryMaxGiB}G";
      # vit's swap is zram, so memory as well
      MemorySwapMax = "4G";
      OOMPolicy = "continue";
    };

    # Build directories of builds that a crash or reset killed: nix's own rule
    # keeps them for 7 days (18.8 GB on vit after 2026-12-28 14:07). "!": at boot
    # only, before the nix-daemon starts, never on a switch.
    systemd.tmpfiles.rules = [ "R! /nix/var/nix/builds/*" ];
  };
}
