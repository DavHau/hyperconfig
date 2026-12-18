/*
  Fleet-wide store GC (imported by ../common.nix, so every machine gets it):
  daily fast-nix-gc (DavHau's fork, flake input fast-nix-gc) deleting
  profile generations older than 7 days (Dave, 2026-12-10), plus gcroots/auto entries older
  than that: nix-direnv devshells not loaded within the window and other
  auto roots (`nix build` result links, ...) registered before it. The
  active generation of every profile stays, plus its two newest other
  generations as rollback targets, however old.

  Replaces nix.gc everywhere. Laptops gate the daily timer behind
  ../chores-on-ac.nix.

  Free-space GC (hyper.fastNixGc.freeBelow/freeTarget: 512 MiB/1.5 GiB by
  default, raised in ../nix-gc.nix, ../nix-gc-server.nix,
  machines/som/storage.nix): every
  2 min ./pressure.sh checks the store's free space and, below
  `freeBelow`, runs ONE fast-nix-gc --ensure-free `freeTarget` (unit
  fast-nix-gc-pressure). It replaces nix's own min-free/max-free, which
  must stay off (assertion below): nix-daemon runs that auto-GC inside
  every per-connection worker that adds a path, each worker its own GC
  (the "GC already running" state is per process), all queued one after
  another on gc.lock, and a worker waiting there never notices that its
  client is gone. On som (2026-12-18) ~600 such workers queued behind
  ~90 min GCs each: every build, eval and deploy hung at "waiting for the
  big garbage collector lock" for hours and the dead clients' workers
  piled up (../nix-daemon-reaper reaps such leftovers and alerts).
  fast-nix-gc frees the same in minutes and serves the GC roots socket
  while it runs, so builds don't wait for it. Test:
  ../nix-daemon-reaper/test.nix.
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
  pressure = pkgs.writeShellApplication {
    name = "fast-nix-gc-pressure";
    runtimeInputs = [
      pkgs.coreutils
      config.systemd.package
      config.services.fast-nix-gc.package
      # `nix config show` for keep-outputs/keep-derivations
      config.nix.package
    ];
    text = builtins.readFile ./pressure.sh;
  };
in
{
  imports = [ inputs.fast-nix-gc.nixosModules.default ];

  options.hyper.fastNixGc = {
    freeBelow = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.unsigned;
      # the net clan-core's nix settings gave every machine (min-free)
      default = 512 * 1024 * 1024;
      example = 10 * 1000 * 1000 * 1000;
      description = "Bytes free on the store's filesystem below which fast-nix-gc-pressure collects garbage; null: no free-space GC.";
    };
    freeTarget = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 3 * cfg.freeBelow;
      defaultText = lib.literalExpression "3 * freeBelow";
      description = "Bytes free that fast-nix-gc-pressure frees up to.";
    };
    pressureKeepRecent = lib.mkOption {
      type = lib.types.str;
      default = "3h";
      description = "fast-nix-gc --keep-recent of the free-space GC: paths registered this recently stay (running builds keep theirs through temp roots anyway).";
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
      ];
      systemd.services.fast-nix-gc-pressure = {
        description = "Collect store garbage when free space runs low";
        # a switch never restarts a running GC
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "fast-nix-gc-pressure";
          ExecStart = lib.escapeShellArgs [
            (lib.getExe pressure)
            (toString cfg.freeBelow)
            (toString cfg.freeTarget)
            cfg.pressureKeepRecent
          ];
        };
      };
      systemd.timers.fast-nix-gc-pressure = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "2min";
          OnUnitInactiveSec = "2min";
        };
      };
    })
  ];
}
