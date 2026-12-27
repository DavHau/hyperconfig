/*
  No GC root of this machine lasts for ever (imported by ./default.nix, on
  every machine). gcroots-sweep.service, hourly, reads every root there is
  and removes what is past its days or over its owner's limit; the paths
  go with the next GC. `guest-gcroots all` shows every root with owner,
  size and days left, `plan` what the next sweep removes, `check` fails on
  a root without an owner or an end (alert gcroots-ownerless,
  ../monitoring-alerts.nix).

  What has no end, as the machine runs it: the booted and the current
  system, the system profile's active and previous generation, a running
  container's active system. It counts against nobody.
  Everything else (./sweep.py), its days counted from when a sweep first
  saw it, so nothing goes at once after a deploy or a lost state:
    - a container's own gcroots directory (per-container/<name>): the GCs
      go by ./default.nix's copies, whose limits count; here the links
      themselves are removed after `directDays`, or over `maxClosure`
    - a link in a container's own profiles that leads anywhere but beside
      it or to this host's profiles: at once, as the container could change
      the way there between a sweep and a GC (`system`: only reported)
    - STILL OPEN: links in a container's own profiles that its root puts
      back after every sweep. The GC reads that directory itself, so for
      those the limit holds only right after a sweep. And links that
      someone in a container keeps making anew, or under other names, while
      a GC waits for the count (./default.nix): those are kept uncounted
    - a container's active profiles, its system too: `pinDays` after it
      last ran; its previous system `pinDays`; older generations as the
      host's. Its systems have a limit of their own, `systemMaxClosure`
    - an active profile of a host user: `pinDays` after that user last did
      anything here (one in another home of his, as a sandbox has: after
      an entry of that home, its .cache or .local/state last changed)
    - old generations: ../fast-nix-gc after 7 days, by their mtime; here
      8 days after they were replaced, whatever their mtime (a guest can
      set that)
    - links registered with the daemon (gcroots/auto), which any container
      can have done for any path: ../fast-nix-gc after 7 days (all but
      active profiles), here two days later what it left. Whose they are
      goes by where the link is: a container's directories (its limit), a
      host user's (`userMaxClosure`), else nobody's. Names of
      nothing in the store go after 7 days, so do paths that couldn't be
      read all that time (after one day if they stop the GC); one that
      names something else in each process, as /proc/self/fd/<n>, at once.
      With over 100000, or too many for 5 minutes, the oldest are read,
      and each owner keeps 2000 (active profiles, then the last
      loaded or made) and as many again that its processes use; the rest
      has its turn after them (reported). .direnv directories are read for
      10 s per owner; past that a shell counts from its registration, and
      stays until its directory has its turn to be read
    - what a module of this host roots directly: `hostRoots`, one entry per
      module with its days and limit
    - anything else (a removed container, user or job, a link made by hand)
      belongs to nobody: reported, and gone after `directDays`
  Making a link again starts its days anew; its size counts all the same.
  Over a limit the owner's own oldest go first, never another's: there is
  no shared limit, all containers together can keep the sum of theirs. On
  the first day of sweeps, or without an owner, nothing goes for its size.

  In use, so neither old nor removed for its size: a link whose store path
  a running process names (a job that roots what it runs), a host user's
  standard profiles (in ~/.local/state/nix/profiles, profiles/ for root
  and profiles/per-user/<name>), a stopped container's system. They count
  first; over the limit with these alone is reported (gcroots_problems,
  same alert). In a container's own gcroots that is so for the link; its
  copy, which the GCs go by, comes before the others there but has to fit
  the limit (./default.nix).
  A container's directory with over 10000 entries is emptied but for the
  system it boots, and what lies over 20 directories deep in it goes;
  both are reported. A link that can't be removed (made immutable by root of
  a container without a user namespace) is reported every hour.

  Not ended: what a running process holds open or in its environment. The
  GC spares it whatever we do, until the process ends. `all` lists what
  only processes hold, per unit; gcroots_process_only_bytes has an alert.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.guestGcroots;
  gib = 1024 * 1024 * 1024;
  metricsDir = "/run/gcroots-sweep";
in
{
  imports = [ ../textfile-metrics.nix ];

  options.hyper.guestGcroots = {
    directDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "Days a link in a container's own gcroots directory, or a root nobody owns, counts.";
    };
    userMaxClosure = lib.mkOption {
      type = lib.types.ints.positive;
      default = 40 * gib;
      description = "Bytes the links and profiles of one host user may keep.";
    };
    systemMaxClosure = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60 * gib;
      description = "Bytes this machine's older generations may keep beyond the active and the previous one; a container's own system above it is reported.";
    };
    hostRoots = lib.mkOption {
      default = { };
      description = "Roots that a module of this host makes itself, by owner. What no entry covers counts as nobody's.";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            paths = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              example = [ "infra-space/*" ];
              description = "Globs below /nix/var/nix/gcroots; `*` matches `/` too.";
            };
            days = lib.mkOption {
              type = lib.types.ints.positive;
              default = 90;
              description = "Days a link counts, from when a sweep first saw it or it was made anew.";
            };
            maxClosure = lib.mkOption {
              type = lib.types.ints.positive;
              default = 10 * gib;
              description = "Bytes they may keep together.";
            };
            last = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Those of `paths` that go last when over `maxClosure`.";
            };
            inUseWhile = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "They count for as long as this file exists.";
            };
          };
        }
      );
    };
    containersDir = lib.mkOption {
      type = lib.types.str;
      internal = true;
      description = "Where the containers' trees are.";
    };
    containerDirs = lib.mkOption {
      type = lib.types.attrsOf (lib.types.listOf lib.types.str);
      internal = true;
      description = "This host's directories a container writes in: links there are its own, whatever uid they have.";
    };
    sweepConfig = lib.mkOption {
      type = lib.types.package;
      internal = true;
      readOnly = true;
      description = "What ./sweep.py reads.";
    };
    tool = lib.mkOption {
      type = lib.types.package;
      internal = true;
      description = "The guest-gcroots command (./default.nix).";
    };
  };

  config = lib.mkIf config.nix.enable {
    environment.systemPackages = [ cfg.tool ];

    hyper.guestGcroots.sweepConfig = pkgs.writeText "gcroots-sweep.json" (
      builtins.toJSON {
        gcrootsDir = "/nix/var/nix/gcroots";
        profilesDir = "/nix/var/nix/profiles";
        stateDir = "/var/lib/guest-gcroots";
        metricsFile = "${metricsDir}/gcroots.prom";
        keepDerivations = config.nix.settings.keep-derivations or true;
        keepOutputs = config.nix.settings.keep-outputs or false;
        containers = lib.attrNames config.containers;
        # whether the GCs go by ./default.nix's copies
        guests = cfg.enable;
        inherit (cfg) containersDir containerDirs;
        containerMaxBytes = lib.mapAttrs (_: c: c.maxClosure) cfg.containers;
        defaultMaxBytes = cfg.maxClosure;
        userMaxBytes = cfg.userMaxClosure;
        systemMaxBytes = cfg.systemMaxClosure;
        inherit (cfg) linkDays pinDays directDays;
        # ../fast-nix-gc, --delete-older-than
        generationDays = 7;
        hostRoots = lib.mapAttrsToList (owner: h: {
          inherit owner;
          inherit (h)
            paths
            days
            last
            inUseWhile
            ;
          maxBytes = h.maxClosure;
        }) cfg.hostRoots;
      }
    );

    hyper.textfileMetrics.gcroots-sweep = {
      directory = metricsDir;
      unit = "gcroots-sweep";
      onBoot = "10min";
      interval = "1h";
      keep = "gcroots_ownerless|gcroots_endless|gcroots_problems|gcroots_bytes|gcroots_process_only_bytes";
      service = {
        description = "Remove GC roots past their days or over their owner's limit";
        after = [ "guest-gcroots.service" ];
        serviceConfig = {
          ExecStart = "${lib.getExe cfg.tool} sweep";
          StateDirectory = "guest-gcroots";
          StateDirectoryMode = "0700";
          TimeoutStartSec = "1h";
          Nice = 15;
          CPUWeight = 20;
          CPUQuota = "100%";
          MemoryMax = "3G";
          ProtectSystem = "strict";
          ReadWritePaths = [
            "/nix/var/nix/gcroots"
            "/nix/var/nix/profiles"
          ];
          # where the users' links are
          ProtectHome = "read-only";
          # the GC's /dev, or a name through it would lead elsewhere here (no PrivateDevices)
          DevicePolicy = "closed";
          PrivateNetwork = true;
          RestrictAddressFamilies = [ "AF_UNIX" ];
          NoNewPrivileges = true;
          # into guests' and users' directories; what processes hold
          CapabilityBoundingSet = [
            "CAP_DAC_READ_SEARCH"
            "CAP_DAC_OVERRIDE"
            "CAP_FOWNER"
            "CAP_SYS_PTRACE"
          ];
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectKernelLogs = true;
          ProtectControlGroups = true;
          ProtectClock = true;
          RestrictNamespaces = true;
          LockPersonality = true;
          SystemCallArchitectures = "native";
          SystemCallFilter = [ "@system-service" ];
        };
      };
    };
  };
}
