/*
  Fleet-wide store GC (imported by ../common.nix, so every machine gets it):
  daily fast-nix-gc (DavHau's fork, flake input fast-nix-gc) deleting
  profile generations older than 7 days (Dave, 2026-12-10), plus gcroots/auto entries older
  than that: nix-direnv devshells not loaded within the window and other
  auto roots (`nix build` result links, ...) registered before it. The
  active generation of every profile stays, plus its two newest other
  generations as rollback targets, however old. What this keeps longer than
  it is of use (a second older generation, idle profiles, roots outside
  gcroots/auto) ends in ../guest-gcroots/sweep.nix.

  Replaces nix.gc everywhere. Laptops gate the daily timer behind
  ../chores-on-ac.nix.

  Free-space GC (hyper.fastNixGc.*: 3/9 GiB by default, raised in
  ../nix-gc.nix and machines/som/storage.nix): every 30 s ./pressure.sh
  checks the store's free space and, below `freeBelow`, runs ONE
  fast-nix-gc --ensure-free `freeTarget` (unit fast-nix-gc-pressure).
  The daily and the pressure GC share /run/fast-nix-gc/lock, so they never
  queue on gc.lock behind each other. A run that frees less than
  `pressureMinGain` without getting back above `freeBelow` doubles the
  wait before the next one (`pressureMinInterval` .. `pressureMaxInterval`):
  where other data fills the filesystem (som's pool) the store cannot
  free it, and repeated full GCs would only hold gc.lock (./pressure.sh).

  It replaces nix's own min-free/max-free, which must stay off (assertion
  below): nix-daemon runs that auto-GC inside every per-connection worker
  that adds a path, each worker its own GC (the "GC already running"
  state is per process), all queued one after another on gc.lock, and a
  worker waiting there never notices that its client is gone. On som
  (2026-12-18) ~600 such workers queued behind ~90 min GCs each: every
  build, eval and deploy hung at "waiting for the big garbage collector
  lock" for hours and the dead clients' workers piled up
  (../nix-daemon-reaper reaps such leftovers and alerts). The assertion
  covers nix.conf only: a trusted client (root, @wheel, dave) can still
  pass `--option min-free` (or NIX_CONFIG) for its own connection and
  gets that worker's auto-GC; don't. That is also why small disks get no
  per-copy min-free for deploys: a 30 s check with a floor sized for
  ~30 s of a copy (3 GiB at ~100 MB/s) instead.
  Containers' links: neither GC starts before they are read, however long
  that takes, unless less than `pressureFloor` is free (./guest-roots.sh).
  They wait for the limits on those too, for `countTimeout` at most.

  nix-test-images-clean (every 10 min, ./test-images.sh) deletes the disk
  images of finished VM tests from an hour on; the GCs take them later.

  fast-nix-gc serves the GC roots socket while it runs, so builds don't
  wait for it. Test: ../nix-daemon-reaper/test.nix.
*/
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.hyper.fastNixGc;
  # 0700 root (tmpfiles below): a lock any user can open, any user can
  # hold, stopping both GCs (why fast-nix-gc makes gc.lock 0600)
  runDir = "/run/fast-nix-gc";
  lockFile = "${runDir}/lock";
  gib = 1024 * 1024 * 1024;
  guestRoots = config.hyper.guestGcroots.enable;
  # The containers' roots (../guest-gcroots) brought up to date, then the
  # command: ./guest-roots.sh.
  refreshGuestRoots = lib.getExe (
    pkgs.writeShellApplication {
      name = "with-guest-gcroots";
      runtimeInputs = [
        pkgs.bash
        pkgs.coreutils
        pkgs.util-linux
        config.systemd.package
      ];
      text = ''
        # 0: never without the containers' roots (./test-images.sh)
        floor=''${GUEST_ROOTS_FLOOR:-${toString (if cfg.freeBelow == null then gib else cfg.pressureFloor)}}
        max_count=${toString cfg.countTimeout}
        ${builtins.readFile ./guest-roots.sh}
      '';
    }
  );
  pressure = pkgs.writeShellApplication {
    name = "fast-nix-gc-pressure";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.sqlite
      pkgs.util-linux
      config.services.fast-nix-gc.package
      # `nix config show` for keep-outputs/keep-derivations
      config.nix.package
    ];
    text = builtins.readFile ./pressure.sh;
  };
  cleanTestImages = pkgs.writeShellApplication {
    name = "nix-test-images-clean";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.util-linux
      config.nix.package
    ];
    text = builtins.readFile ./test-images.sh;
  };
in
{
  imports = [
    inputs.fast-nix-gc.nixosModules.default
    # what containers build through this host's daemon
    ../guest-gcroots
  ];

  options.hyper.fastNixGc = {
    freeBelow = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.unsigned;
      # ~30 s of a deploy copy at ~100 MB/s between two checks
      default = 3 * gib;
      example = 10 * 1000 * 1000 * 1000;
      description = "Bytes free on the store's filesystem below which fast-nix-gc-pressure collects garbage; null: no free-space GC.";
    };
    freeTarget = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 3 * cfg.freeBelow;
      defaultText = lib.literalExpression "3 * freeBelow";
      description = "Bytes free that fast-nix-gc-pressure frees up to (beyond what is garbage: it collects all garbage and stops).";
    };
    pressureKeepRecent = lib.mkOption {
      type = lib.types.strMatching "[0-9]+[hd]";
      default = "3h";
      description = "fast-nix-gc --keep-recent of the free-space GC (<n>h or <n>d; fast-nix-gc reads m as months): paths registered this recently stay (running builds keep theirs through temp roots anyway).";
    };
    pressureMinGain = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = (cfg.freeTarget - cfg.freeBelow) / 4;
      defaultText = lib.literalExpression "(freeTarget - freeBelow) / 4";
      description = "A free-space GC run that frees less than this and leaves free space below freeBelow doubles the wait before the next run.";
    };
    pressureFloor = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = cfg.freeBelow / 4;
      defaultText = lib.literalExpression "freeBelow / 4";
      description = "Below this many bytes free the disk is nearly full: no backoff, at most 5 min between free-space GC runs, and at most 2 min of waiting for the containers' GC roots.";
    };
    pressureFloorKeepRecent = lib.mkOption {
      type = lib.types.strMatching "[0-9]+[hd]";
      default = cfg.pressureKeepRecent;
      defaultText = lib.literalExpression "pressureKeepRecent";
      example = "0h";
      description = "pressureKeepRecent while less than pressureFloor is free. Shorter frees a burst that is itself recent; running builds keep their paths through temp roots, but unrooted outputs are lost, a system copied and not yet activated included (that deploy fails).";
    };
    countTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10 * 60;
      description = "Seconds a GC waits at most for the limits on the containers' GC roots (guest-gcroots-account.service); then it runs with the new links kept uncounted.";
    };
    pressureMinInterval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30 * 60;
      description = "Seconds between two free-space GC runs at least, also the first backoff step.";
    };
    pressureMaxInterval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 8 * 3600;
      description = "Longest backoff in seconds after unproductive free-space GC runs.";
    };
  };

  config = lib.mkMerge [
    {
      services.fast-nix-gc = {
        enable = true;
        automatic = true;
        dates = "daily";
        randomizedDelaySec = "1h";
        deleteOlderThan = "7d";
        keepGenerations = 2;
        # Keep paths fetched for builds of the last day.
        keepRecent = "1d";
      };

      # The daily run waits for a running free-space GC on our lock (not
      # on gc.lock, where a waiter means a stuck GC to the alert); the
      # free-space GC skips while the daily one runs.
      systemd.services.fast-nix-gc.serviceConfig = {
        ExecStart = lib.mkForce (
          lib.escapeShellArgs (
            [
              "${pkgs.util-linux}/bin/flock"
              lockFile
            ]
            ++ lib.optional guestRoots refreshGuestRoots
            ++ config.services.fast-nix-gc.argv
          )
        );
        # its end counts as a free-space GC run (./pressure.sh); systemd's
        # own ExecMainExitTimestamp is gone once the unit is unloaded
        ExecStartPre = "${pkgs.coreutils}/bin/install -d -m 0700 ${runDir}";
        # not if there was none, for want of the containers' roots (75,
        # ./guest-roots.sh): then it tries again soon
        ExecStopPost = pkgs.writeShellScript "fast-nix-gc-daily-end" ''
          [ "''${EXIT_STATUS:-}" = 75 ] || ${pkgs.coreutils}/bin/touch ${runDir}/daily-end
        '';
        RestartForceExitStatus = 75;
        RestartSec = "10min";
        # bounds a stuck run (gc.lock waiters behind it don't page:
        # ../monitoring-alerts.nix); som's slowest took ~90 min
        TimeoutStartSec = "6h";
      };

      systemd.services.nix-test-images-clean = {
        description = "Delete the disk images of finished VM tests";
        environment = {
          WITH_GUEST_ROOTS = lib.optionalString guestRoots refreshGuestRoots;
          GUEST_ROOTS_FLOOR = "0";
          # it holds the GCs' lock, and uncounted links are kept anyway
          GUEST_ROOTS_COUNT = "0";
          FLOOR = toString (if cfg.freeBelow == null then gib else cfg.pressureFloor);
        };
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe cleanTestImages;
          # it holds gc.lock: shorter than the 30 min after which the alert
          # on waiters fires
          TimeoutStartSec = "20min";
          Nice = 19;
          IOSchedulingClass = "best-effort";
          IOSchedulingPriority = 7;
        };
      };
      systemd.timers.nix-test-images-clean = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "10min";
          OnUnitInactiveSec = "10min";
        };
      };

      systemd.tmpfiles.rules = [
        "d ${runDir} 0700 root root -"
        # 914cded3's state file (other format), never read
        "r /var/lib/fast-nix-gc-pressure/last"
      ];

      hyper.guestGcroots.tightFree = lib.mkIf (cfg.freeBelow != null) (lib.mkDefault (cfg.freeBelow / 2));

      # One collector: nix-collect-garbage would race fast-nix-gc on the same
      # store.
      nix.gc.automatic = false;

      # nix's in-daemon auto-GC off: with min-free 0 LocalStore::autoGC
      # returns at once. Plain priority over clan-core's and the spaces
      # flake's mkDefault 512 MiB / 3000 MiB.
      nix.settings.min-free = 0;
      nix.settings.max-free = 0;

      assertions = [
        {
          assertion = (config.nix.settings.min-free or 0) == 0;
          message = "nix.settings.min-free must stay 0: nix-daemon's per-worker auto-GC hangs every build on a busy daemon (modules/nixos/fast-nix-gc/default.nix); set hyper.fastNixGc.freeBelow/freeTarget instead.";
        }
      ];
    }
    (lib.mkIf (cfg.freeBelow != null) {
      assertions = [
        {
          assertion = cfg.freeTarget > cfg.freeBelow;
          message = "hyper.fastNixGc.freeTarget must exceed freeBelow.";
        }
        {
          assertion = cfg.pressureMaxInterval >= cfg.pressureMinInterval;
          message = "hyper.fastNixGc.pressureMaxInterval must be at least pressureMinInterval.";
        }
      ];
      systemd.services.fast-nix-gc-pressure = {
        description = "Collect store garbage when free space runs low";
        # a switch never restarts a running GC
        restartIfChanged = false;
        environment.WITH_GUEST_ROOTS = lib.optionalString guestRoots refreshGuestRoots;
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "fast-nix-gc-pressure";
          ExecStart = lib.escapeShellArgs [
            (lib.getExe pressure)
            (toString cfg.freeBelow)
            (toString cfg.freeTarget)
            cfg.pressureKeepRecent
            (toString cfg.pressureMinGain)
            (toString cfg.pressureMinInterval)
            (toString cfg.pressureMaxInterval)
            (toString cfg.pressureFloor)
            cfg.pressureFloorKeepRecent
          ];
          # som's slowest full GC took ~90 min (2026-12-18)
          TimeoutStartSec = "4h";
          # Every 30 s: systemd's own start/stop lines and the skips (info)
          # stay out of the journal; the script's other output, errors
          # included, logs at notice.
          LogLevelMax = "notice";
          SyslogLevel = "notice";
          # Low priority, but not the idle IO class: an emergency GC must
          # not starve behind the very copy that fills the disk.
          Nice = 19;
          CPUWeight = 10;
          IOSchedulingClass = "best-effort";
          IOSchedulingPriority = 7;
        };
      };
      systemd.timers.fast-nix-gc-pressure = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1min";
          OnUnitInactiveSec = "30s";
          AccuracySec = "5s";
        };
      };
    })
  ];
}
