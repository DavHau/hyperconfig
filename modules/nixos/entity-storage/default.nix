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

  scratchDirsAgeOut = pkgs.writeShellApplication {
    name = "scratch-dirs-age-out";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gawk
      pkgs.jq
      pkgs.util-linux
    ];
    runtimeEnv = {
      SCRATCH_DIRS_CONFIG = pkgs.writeText "scratch-dirs.json" (builtins.toJSON cfg.scratchDirs);
      SCRATCH_MAX_AGE_DAYS = toString (
        if cfg.scratchMaxAgeDays == null then 15 else cfg.scratchMaxAgeDays
      );
    };
    text = builtins.readFile ./age-out-lib.sh + builtins.readFile ./scratch-dirs-age-out.sh;
  };
  dirsAgeOut = cfg.scratchDirs != [ ] && cfg.scratchMaxAgeDays != null;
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
                top-level entries age out like ~/scratch's. (ZFS:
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
    (lib.mkIf dirsAgeOut {
      environment.systemPackages = [ scratchDirsAgeOut ];
      # Each deletion is in the journal under
      # SYSLOG_IDENTIFIER=scratch-dirs-age-out; `scratch-dirs-age-out
      # --dry-run` lists what would go.
      systemd.services.scratch-dirs-age-out = {
        description = "Delete scratch entries unused for ${toString cfg.scratchMaxAgeDays} days";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe scratchDirsAgeOut;
          SyslogIdentifier = "scratch-dirs-age-out";
          Nice = 19;
          IOSchedulingClass = "idle";
          CPUSchedulingPolicy = "idle";
          TimeoutStartSec = "6h";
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
