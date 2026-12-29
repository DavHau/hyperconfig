/*
  Per-user ZFS datasets: a backed-up home with a hard limit and a larger
  scratch space that is not snapshotted
  (docs/superpowers/specs/2026-11-05-som-entity-storage-design.md).

    <dataset>/home/<u>        /home/<u>          refquota homeQuota
    <nobackup>/scratch/<u>    /home/<u>/scratch  quota scratchQuota

  and bind mounts from that one scratch dataset:

    ~/scratch/.cache          -> ~/.cache
    ~/scratch/.containers     -> ~/.local/share/containers
    ~/scratch/.sbox-state     -> ~/.local/state/sbox

  Two datasets per user, one rule set for everything scratch-like (no
  snapshots, no backup, age-out, one quota). scratch stays a dataset of
  its own per user for the quota: podman's subuid-owned files escape
  userquota, a dataset quota catches them. Snapshots follow
  com.sun:auto-snapshot, inherited: the homes from <dataset>, scratch
  from <nobackup> (off). ~/scratch is temporary: a daily timer deletes
  its top-level entries untouched for `scratchMaxAgeDays` (15), whole
  (./scratch-age-out.sh), never the three bind sources. Only the users
  listed in `users` are managed, so they can be moved over one at a time.

  Older users had a child dataset per bind (<scratch>/<u>/cache,
  containers, sbox-state): the reconciler keeps those mounted ("not
  folded yet") and never creates new ones; `entity-storage-migrate
  --fold <user>` (or --fold-all) moves them into ~/scratch, retires the
  children to <nobackup>/scratch-retired/<u>-<name> (canmount=noauto,
  mountpoint=none)
  and --finalize-fold destroys them.

  Hosts without ZFS (vit, ext4) get the same rule for plain directories:
  `scratchDirs` (shell globs over /home and the like) are aged out daily after
  scratchMaxAgeDays by ./scratch-dirs-age-out.sh (scratch-dirs-age-out),
  independent of `enable`; no datasets, no quotas. Keep them out of any
  backup (../../backup-exclude.nix).

  entity-storage.service reconciles at boot (before tmpfiles and any
  login, user manager or agent unit) and on every switch that changes the
  config. It creates or mounts a dataset, or binds, only over an absent
  or empty directory. Below a home, which the user can rearrange at any
  moment, root works only through directories it opened and checked
  level by level (no symlink followed; common.sh "Below a home"), and
  scratch is canmount=noauto so that only the reconciler mounts it, that
  way. So a newly listed user
  with an existing home is refused (logged, unit fails) until
  `entity-storage-migrate <user>` moved the home onto its datasets.

  A NEW user (account and entry in the same switch) gets the datasets
  before anything writes the home. On a switch NixOS runs: stop changed
  units, activation (creates the account and its empty home), restart
  sysinit-reactivation.target (systemd-tmpfiles-resetup, which creates
  tmpfiles' directories inside homes, e.g. hyperhermes' ~/hermes), then
  start or restart the other units (agents, linger's user manager). A
  changed unit is stopped first, so the users' list being in the script
  makes the target's restart start this unit again, in order: before
  tmpfiles-resetup, as it runs before tmpfiles-setup at boot. Restarted
  with the normal units instead it would come after tmpfiles and refuse
  the home tmpfiles just filled. Units that write into a home may still
  order after this one (som's hermes agents do) to make it explicit.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.entityStorage;
  quotaType = lib.types.strMatching "[0-9]+[KMGTP]?";
  homesDir = "/home";

  configFile = pkgs.writeText "entity-storage.json" (
    builtins.toJSON {
      homeParent = "${cfg.dataset}/home";
      inherit homesDir;
      scratchParent = "${cfg.nobackupDataset}/scratch";
      users = lib.mapAttrs (name: u: {
        inherit (config.users.users.${name}) home group;
        homeQuota = if u.homeQuota != null then u.homeQuota else cfg.defaults.homeQuota;
        scratchQuota = if u.scratchQuota != null then u.scratchQuota else cfg.defaults.scratchQuota;
      }) cfg.users;
    }
  );

  inputs = [
    config.boot.zfs.package
    config.systemd.package
    pkgs.coreutils
    pkgs.findutils
    pkgs.gawk
    pkgs.gnused
    pkgs.jq
    pkgs.procps
    pkgs.shadow
    pkgs.util-linux
  ];

  reconcile = pkgs.writeShellApplication {
    name = "entity-storage-reconcile";
    runtimeInputs = inputs;
    runtimeEnv.ENTITY_STORAGE_CONFIG = configFile;
    text = builtins.readFile ./common.sh + builtins.readFile ./reconcile.sh;
  };

  migrate = pkgs.writeShellApplication {
    name = "entity-storage-migrate";
    runtimeInputs = inputs ++ [
      pkgs.rsync
      reconcile
    ];
    runtimeEnv.ENTITY_STORAGE_CONFIG = configFile;
    text = builtins.readFile ./common.sh + builtins.readFile ./migrate.sh;
  };

  scratchAgeOut = pkgs.writeShellApplication {
    name = "entity-storage-scratch-age-out";
    runtimeInputs = inputs;
    runtimeEnv = {
      ENTITY_STORAGE_CONFIG = configFile;
      SCRATCH_MAX_AGE_DAYS = toString (
        if cfg.scratchMaxAgeDays == null then 15 else cfg.scratchMaxAgeDays
      );
    };
    text =
      builtins.readFile ./common.sh
      + builtins.readFile ./age-out-lib.sh
      + builtins.readFile ./scratch-age-out.sh;
    # common.sh's helpers and arrays serve the other two tools.
    excludeShellChecks = [
      "SC2034"
      "SC2329"
    ];
  };

  # read-quietly COMMAND...: runs it with every disk mounted noatime, in a
  # mount namespace of its own, so that its reads don't count as use.
  readQuietly = pkgs.writeShellApplication {
    name = "read-quietly";
    runtimeInputs = [ pkgs.util-linux ];
    text = ''
      if [ "''${READ_QUIETLY_INSIDE:-}" != 1 ]; then
        if [ $# = 0 ] || [ "$(id -u)" != 0 ]; then
          echo "usage, as root: read-quietly COMMAND..." >&2
          exit 2
        fi
        READ_QUIETLY_INSIDE=1 exec unshare --mount --propagation private -- "$0" "$@"
      fi
      unset READ_QUIETLY_INSIDE
      while IFS= read -r m; do
        mount -o remount,bind,noatime "$(printf '%b' "$m")"
      done < <(findmnt -rn -t ext4,xfs,btrfs,zfs -O rw -o TARGET)
      exec "$@"
    '';
  };

  maxAge = if cfg.scratchMaxAgeDays == null then 15 else cfg.scratchMaxAgeDays;
  treeRm = pkgs.writers.writePython3Bin "tree-rm" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./tree-rm.py);

  scratchDirsAgeOut = pkgs.writeShellApplication {
    name = "scratch-dirs-age-out";
    runtimeInputs = [
      pkgs.acl
      pkgs.coreutils
      pkgs.findutils
      pkgs.gawk
      pkgs.jq
      pkgs.util-linux
      treeRm
    ];
    runtimeEnv = {
      SCRATCH_DIRS_CONFIG = pkgs.writeText "scratch-dirs.json" (
        builtins.toJSON (
          map (path: {
            kind = "scratch";
            inherit path;
            days = null;
          }) cfg.scratchDirs
          ++ map (c: {
            kind = "cache";
            inherit (c) path;
            days = if c.maxAgeDays == null then maxAge else c.maxAgeDays;
          }) cfg.caches
          ++ map (path: {
            kind = "engine";
            inherit path;
            days = maxAge;
          }) cfg.engineStores
        )
      );
      PRESSURE_FS = cfg.fileSystem;
      PRESSURE_FREE = toString cfg.pressure.freeBelow;
      PRESSURE_DAYS = toString cfg.pressure.cacheDays;
      SCRATCH_MAX_AGE_DAYS = toString (
        if cfg.scratchMaxAgeDays == null then 15 else cfg.scratchMaxAgeDays
      );
    };
    text = builtins.readFile ./age-out-lib.sh + builtins.readFile ./scratch-dirs-age-out.sh;
  };
  # A quota ("10G") in MiB, and the sum of every user's two limits.
  mib =
    q:
    let
      m = builtins.match "([0-9]+)([KMGTP]?)" q;
    in
    lib.toInt (lib.head m)
    * {
      "" = 1.0 / 1048576;
      K = 1.0 / 1024;
      M = 1.0;
      G = 1024.0;
      T = 1048576.0;
      P = 1073741824.0;
    }
    .${lib.elemAt m 1};
  limitsMiB = lib.foldl' (
    sum: u:
    sum
    + mib (if u.homeQuota != null then u.homeQuota else cfg.defaults.homeQuota)
    + mib (if u.scratchQuota != null then u.scratchQuota else cfg.defaults.scratchQuota)
  ) 0.0 (lib.attrValues cfg.users);
  dirsAgeOut =
    (cfg.scratchDirs != [ ] || cfg.caches != [ ] || cfg.engineStores != [ ])
    && cfg.scratchMaxAgeDays != null;
  ageOutService = {
    Type = "oneshot";
    SyslogIdentifier = "scratch-dirs-age-out";
    Nice = 19;
    IOSchedulingClass = "idle";
    CPUSchedulingPolicy = "idle";
    TimeoutStartSec = "6h";
  };
in
{
  imports = [ ./ext4.nix ];

  options.hyper.entityStorage = {
    enable = lib.mkEnableOption "per-user home and scratch tiers (datasets, or ext4 project quotas)";
    backend = lib.mkOption {
      type = lib.types.enum [
        "zfs"
        "ext4"
      ];
      default = "zfs";
      description = "zfs: a dataset per tier (this file); ext4: project quotas on `fileSystem` (./ext4.nix).";
    };
    fileSystem = lib.mkOption {
      type = lib.types.str;
      default = "/";
      description = "ext4 backend: the mount point (a fileSystems entry) holding /home.";
    };
    dataset = lib.mkOption {
      type = lib.types.str;
      default = "zroot/root";
      description = "Snapshotted dataset the homes go under (as <dataset>/home/<user>).";
    };
    nobackupDataset = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.dataset}/nobackup";
      defaultText = lib.literalExpression ''"''${dataset}/nobackup"'';
      description = "Existing dataset with snapshots off; scratch goes under it (as <nobackupDataset>/scratch/<user>).";
    };
    scratchMaxAgeDays = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      # Dave: one number for everything scratch-like (2026-12-05).
      default = 15;
      description = ''
        Daily, delete each top-level entry of a managed user's ~/scratch
        once nothing in its tree changed for this many days (whole entries
        only, ./scratch-age-out.sh). null: never.
      '';
    };
    scratchDirs = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "/[^[:space:]]+");
      default = [ ];
      example = [
        "/home/*/jobs"
        "/home/*/.cache"
      ];
      description = ''
        Plain scratch directories (shell globs, any filesystem): daily,
        delete each top-level entry once nothing in its tree was changed or
        read for scratchMaxAgeDays, as the directory's owner; entries a
        process uses are kept (./scratch-dirs-age-out.sh). Works without
        `enable` and without ZFS.
      '';
    };
    caches = lib.mkOption {
      default = [ ];
      example = [
        "/home/*/.cache"
        {
          path = "/var/lib/x/huggingface/hub";
          maxAgeDays = 30;
        }
      ];
      description = ''
        Like scratchDirs (same globs, same guards), for what can be
        downloaded or built again: these also go early when the disk gets
        tight (`pressure`). A Hugging Face `hub` goes model by model.
      '';
      type = lib.types.listOf (
        lib.types.coercedTo (lib.types.strMatching "/[^[:space:]]+") (path: { inherit path; }) (
          lib.types.submodule {
            options = {
              path = lib.mkOption {
                type = lib.types.strMatching "/[^[:space:]]+";
                description = "Directory (shell glob); its top-level entries age.";
              };
              maxAgeDays = lib.mkOption {
                type = lib.types.nullOr lib.types.ints.positive;
                default = null;
                description = "Days without a read or a change; null: scratchMaxAgeDays.";
              };
            };
          }
        )
      );
    };
    engineStores = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "/[^[:space:]]+");
      default = [ ];
      example = [ "/home/*/.local/share/docker" ];
      description = ''
        Stores of container engines (globs), emptied whole once unused for
        scratchMaxAgeDays; never one that holds a container or a volume.
      '';
    };
    capacity = {
      size = lib.mkOption {
        type = lib.types.nullOr quotaType;
        default = null;
        example = "899G";
        description = ''
          What the disk can hold (df: used + avail). Set: the evaluation
          fails when every limit in use at once, plus `reserve`, would not
          fit, so that the limits really keep the disk from filling up.
        '';
      };
      reserve = lib.mkOption {
        type = quotaType;
        default = "0G";
        description = "Room for what has no limit: the store, the system, builds.";
      };
    };
    pressure = {
      freeBelow = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 0;
        description = ''
          Hourly, while less than this many bytes are free on `fileSystem`:
          `caches` and `engineStores` unused for cacheDays go. 0: never.
        '';
      };
      cacheDays = lib.mkOption {
        # atimes are only accurate to a day (relatime).
        type = lib.types.ints.between 2 365;
        default = 3;
        description = "Days without use after which a cache goes while the disk is tight.";
      };
    };
    defaults = {
      homeQuota = lib.mkOption {
        type = quotaType;
        default = "20G";
        description = "refquota of a home dataset.";
      };
      scratchQuota = lib.mkOption {
        type = quotaType;
        default = "200G";
        description = "quota of a scratch dataset (~/scratch, ~/.cache, containers, sbox state).";
      };
    };
    users = lib.mkOption {
      default = { };
      description = "The managed users (normal accounts with their home at /home/<name>).";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            homeQuota = lib.mkOption {
              type = lib.types.nullOr quotaType;
              default = null;
              description = "refquota of the home; null: defaults.homeQuota.";
            };
            scratchQuota = lib.mkOption {
              type = lib.types.nullOr quotaType;
              default = null;
              description = "quota of scratch; null: defaults.scratchQuota.";
            };
            projectId = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.positive;
              default = null;
              description = "ext4 backend: quota project of the home; null: the uid. For a service user whose uid isn't declared.";
            };
            scratchPaths = lib.mkOption {
              type = lib.types.listOf (lib.types.strMatching "[^/[:space:]][^[:space:]]*");
              default = [ ];
              example = [
                "jobs"
                "models"
              ];
              description = ''
                ext4 backend: more directories of the home (relative paths)
                in the scratch tier, next to ~/scratch, ~/.cache and co.:
                tagged in place, they count against scratchQuota and their
                top-level entries age out like ~/scratch's. A name may
                hold * and ? (`runs-*`). (ZFS:
                entity-storage-migrate --to-scratch moves such paths into
                ~/scratch.)
              '';
            };
          };
        }
      );
    };
  };

  config = lib.mkMerge [
    { system.build.scratchDirsAgeOut = scratchDirsAgeOut; }
    {
      assertions = lib.optional (cfg.capacity.size != null) {
        assertion = limitsMiB + mib cfg.capacity.reserve <= mib cfg.capacity.size;
        message = "hyper.entityStorage: all limits (${
          toString (builtins.floor (limitsMiB / 1024))
        }G) plus the reserve ${cfg.capacity.reserve} don't fit on the disk (${toString cfg.capacity.size}): lower one";
      };
    }
    (lib.mkIf dirsAgeOut {
      environment.systemPackages = [
        scratchDirsAgeOut
        readQuietly
      ];
      # Each deletion is in the journal under
      # SYSLOG_IDENTIFIER=scratch-dirs-age-out; `scratch-dirs-age-out
      # --dry-run` lists what would go.
      systemd.services.scratch-dirs-age-out = {
        description = "Delete scratch entries unused for ${toString cfg.scratchMaxAgeDays} days";
        serviceConfig = ageOutService // {
          ExecStart = lib.getExe scratchDirsAgeOut;
        };
      };
      systemd.timers.scratch-dirs-age-out = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "daily";
          RandomizedDelaySec = "1h";
          Persistent = true;
        };
      };
      # Not idle class: a disk that fills is busy, and this must get a turn.
      systemd.services.scratch-dirs-pressure = lib.mkIf (cfg.pressure.freeBelow > 0) {
        description = "Delete caches unused for ${toString cfg.pressure.cacheDays} days while the disk is tight";
        serviceConfig = ageOutService // {
          ExecStart = "${lib.getExe scratchDirsAgeOut} --pressure";
          IOSchedulingClass = "best-effort";
          IOSchedulingPriority = 7;
          CPUSchedulingPolicy = "other";
        };
      };
      systemd.timers.scratch-dirs-pressure = lib.mkIf (cfg.pressure.freeBelow > 0) {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "65min";
          OnUnitInactiveSec = "1h";
        };
      };
    })
    (lib.mkIf (cfg.enable && cfg.backend == "zfs") {
      assertions = lib.mapAttrsToList (
        name: _:
        let
          u = config.users.users.${name} or null;
        in
        {
          assertion = u != null && u.isNormalUser && u.home == "${homesDir}/${name}";
          message = "hyper.entityStorage.users.${name}: needs a normal user ${name} with home ${homesDir}/${name}";
        }
      ) cfg.users;

      environment.systemPackages = [
        migrate
        scratchAgeOut
      ];

      # ~/scratch is temporary: entries untouched for scratchMaxAgeDays go,
      # whole (./scratch-age-out.sh; `entity-storage-scratch-age-out
      # --dry-run` lists them). Each deletion is in the journal under
      # SYSLOG_IDENTIFIER=scratch-age-out.
      systemd.services.scratch-age-out = lib.mkIf (cfg.scratchMaxAgeDays != null) {
        description = "Delete ~/scratch entries untouched for ${toString cfg.scratchMaxAgeDays} days";
        after = [ "entity-storage.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe scratchAgeOut;
          SyslogIdentifier = "scratch-age-out";
          Nice = 19;
          IOSchedulingClass = "idle";
          CPUSchedulingPolicy = "idle";
          TimeoutStartSec = "6h";
        };
      };
      systemd.timers.scratch-age-out = lib.mkIf (cfg.scratchMaxAgeDays != null) {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "daily";
          RandomizedDelaySec = "1h";
          Persistent = true;
        };
      };

      systemd.services.entity-storage = {
        description = "Per-user home and scratch datasets";
        # Early, so tmpfiles, logins, user managers and the users' services
        # (hermes-agent-<user>, ...) all find the datasets mounted. Users
        # exist by then: the activation script creates them.
        # On a switch: restarted (when changed) with the sysinit units, ahead
        # of tmpfiles-resetup and of every normal unit (header comment).
        # Wanted, not required: one refused user must not fail the target.
        wantedBy = [
          "sysinit.target"
          "sysinit-reactivation.target"
        ];
        after = [
          "zfs-import.target"
          "zfs-mount.service"
          "local-fs.target"
        ];
        before = [
          "sysinit.target"
          "sysinit-reactivation.target"
          "systemd-tmpfiles-setup.service"
          "systemd-tmpfiles-resetup.service"
          "systemd-user-sessions.service"
          "shutdown.target"
        ];
        conflicts = [ "shutdown.target" ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          # The config is in the script: a changed config restarts the unit
          # on switch.
          ExecStart = lib.getExe reconcile;
          TimeoutStartSec = "5min";
        };
      };
    })
  ];
}
