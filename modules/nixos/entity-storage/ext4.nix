/*
  Entity storage on a plain ext4 root (`hyper.entityStorage.backend =
  "ext4"`; vit): the same two tiers, limits and rules as the ZFS backend
  (./default.nix), with ext4 project quotas instead of datasets. One code
  path for the rules: the same options (users, defaults.homeQuota and
  scratchQuota, scratchMaxAgeDays), the same age-out
  (./scratch-dirs-age-out.sh, shared ./age-out-lib.sh), the same quota
  series and alerts, the same agent skill.

  - Per managed user two projects on the filesystem: home (id = uid) and
    scratch (id = 1000000 + uid). The scratch tier is ~/scratch, ~/.cache,
    ~/.local/share/containers, ~/.local/state/sbox plus the user's
    `scratchPaths` (relative to the home): directories tagged in place
    with the scratch project and its inherit flag, so nothing is moved
    and paths stay what running jobs know. All the rest of the home
    counts against homeQuota.
  - Each scratch path is aged out like ~/scratch on som: daily, every
    top-level entry idle (no write, no read) for scratchMaxAgeDays goes
    (they join `scratchDirs`).
  - entity-storage-ext4 (./ext4.sh, hourly, never at a switch: the first
    walk of a big home takes a while) tags the homes as their users
    (./ext4-tag.py) and sets both limits, never below current use.
  - The filesystem's project quota feature is switched on once, in the
    initrd before the root is mounted (tune2fs needs it unmounted), at
    the first boot after every boot entry's initrd has the quota modules
    (older entries could not mount the root any more: they go with the
    store GC); until then the tool waits.
    The quota modules are in the initrd: ext4 with the quota feature
    refuses to mount without them.
  - Limits are an incentive, as on som, not a security boundary: an
    owner may reset their own files' project id (the daily re-walk puts
    them back), or set another agent's id on files outside their home
    (/var/tmp: never re-walked; `repquota -P /` plus `lsattr -p` find
    them), and files of another uid (rootless containers' subuids) keep
    project 0. Renames across projects fail with EXDEV (mv copies).
  - Once the feature is on, every generation needs the quota modules in
    its initrd: dropping this backend means `tune2fs -O ^quota,^project`
    on the unmounted root first.
*/
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  cfg = config.hyper.entityStorage;
  ext4 = cfg.enable && cfg.backend == "ext4";
  # Tagged scratch, as on ZFS; only ~/scratch (and scratchPaths) age out
  # per entry: the stores below are their tools' to manage (a container
  # store aged piecemeal breaks the engine). ~/.local/share/docker is
  # rootless docker's store, podman's counterpart.
  baseScratch = [
    "scratch"
    ".cache"
    ".local/share/containers"
    ".local/share/docker"
    ".local/state/sbox"
    # Rebuilt or downloaded again, big, and at a fixed place in the home.
    ".venv"
    ".local/share/uv"
    ".cargo/registry"
    ".cargo/git"
    ".rustup"
    ".npm"
    ".nv"
  ];
  scratchIdOffset = 1000000;
  stateDir = "/var/lib/entity-storage-ext4";
  fsDevice = config.fileSystems.${cfg.fileSystem}.device;

  userConf =
    name: u:
    let
      acc = config.users.users.${name};
      paths = baseScratch ++ u.scratchPaths;
    in
    {
      inherit (acc) home;
      homeId = if u.projectId != null then u.projectId else acc.uid;
      scratchId = scratchIdOffset + (if u.projectId != null then u.projectId else acc.uid);
      # A service's state directory gets no ~/scratch.
      makeScratch = acc.isNormalUser;
      homeQuota = if u.homeQuota != null then u.homeQuota else cfg.defaults.homeQuota;
      scratchQuota = if u.scratchQuota != null then u.scratchQuota else cfg.defaults.scratchQuota;
      scratchPaths = paths;
      ageOutDirs = map (p: "${acc.home}/${p}") ([ "scratch" ] ++ u.scratchPaths);
      # Aged out once before the first tagging (./ext4.sh): also the caches,
      # whose own age-out is the host's (scratchDirs).
      firstAgeOutDirs = map (p: "${acc.home}/${p}") (
        [
          "scratch"
          ".cache"
          ".cache/huggingface/hub"
          ".cache/huggingface/xet"
          ".cache/huggingface/datasets"
          ".cache/uv/archive-v0"
        ]
        ++ u.scratchPaths
      );
    };

  configFile = pkgs.writeText "entity-storage-ext4.json" (
    builtins.toJSON {
      fileSystem = cfg.fileSystem;
      users = lib.mapAttrs userConf cfg.users;
    }
  );

  tagger = pkgs.writers.writePython3Bin "entity-storage-ext4-tag" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./ext4-tag.py);

  tool = pkgs.writeShellApplication {
    name = "entity-storage-ext4";
    runtimeInputs = [
      tagger
      config.system.build.scratchDirsAgeOut
      pkgs.coreutils
      pkgs.e2fsprogs
      pkgs.findutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.jq
      pkgs.quota
      pkgs.util-linux
    ];
    runtimeEnv.ENTITY_STORAGE_EXT4_CONFIG = configFile;
    text = "state=${stateDir}\n" + builtins.readFile ./ext4.sh;
  };

  metrics = pkgs.writeShellApplication {
    name = "entity-storage-ext4-metrics";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.jq
      pkgs.quota
    ];
    runtimeEnv.ENTITY_STORAGE_EXT4_CONFIG = configFile;
    text = "state=${stateDir}\n" + builtins.readFile ./ext4-metrics.sh;
  };
in
{
  imports = [ ../textfile-metrics.nix ];

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = cfg.backend == "ext4" || lib.all (u: u.scratchPaths == [ ]) (lib.attrValues cfg.users);
          message = "hyper.entityStorage.users.<u>.scratchPaths is for the ext4 backend; on ZFS use entity-storage-migrate --to-scratch";
        }
      ];
    }
    (lib.mkIf ext4 {
      assertions = [
        {
          # The initrd step runs before the root mounts and reads its
          # verdict from /var/lib on that same filesystem.
          assertion = cfg.fileSystem == "/";
          message = "hyper.entityStorage.backend = ext4 supports the root filesystem only";
        }
        {
          assertion = (config.fileSystems.${cfg.fileSystem}.fsType or null) == "ext4";
          message = "hyper.entityStorage.backend = ext4 needs fileSystems.\"${cfg.fileSystem}\" to be ext4";
        }
      ]
      ++ lib.mapAttrsToList (name: u: {
        assertion = lib.all (
          p: !lib.elem "." (lib.splitString "/" p) && !lib.elem ".." (lib.splitString "/" p)
        ) u.scratchPaths;
        message = "hyper.entityStorage.users.${name}.scratchPaths: plain relative paths, no . or .. segments";
      }) cfg.users
      ++ lib.mapAttrsToList (name: _: {
        assertion = cfg.users.${name}.projectId != null || (config.users.users.${name}.uid or null) != null;
        message = "hyper.entityStorage.users.${name}: the ext4 backend needs a fixed uid (it is the quota project id) or projectId";
      }) cfg.users
      ++ [
        {
          assertion = lib.allUnique (
            lib.concatLists (
              lib.mapAttrsToList (n: u: [
                (userConf n u).homeId
                (userConf n u).scratchId
              ]) cfg.users
            )
          );
          message = "hyper.entityStorage.users: two users share a quota project (projectId)";
        }
      ];

      # ~/scratch and the extra scratch paths age out like ~/scratch on
      # ZFS hosts, by the plain-directory job.
      hyper.entityStorage.scratchDirs = lib.concatLists (
        lib.mapAttrsToList (name: u: (userConf name u).ageOutDirs) cfg.users
      );

      environment.systemPackages = [
        tool
        pkgs.quota
      ];

      # ext4 with the quota feature mounts only with the quota format
      # module at hand. Once the feature is on, every later generation
      # needs them too: to drop this backend, first switch the feature off
      # (tune2fs -O ^quota,^project on the unmounted root). The marker
      # tells ./ext4.sh which boot entries have them.
      system.systemBuilderCommands = "touch $out/entity-storage-ext4-quota-initrd";
      # A boot loader install may add an entry without the modules (a
      # revision without this backend): drop the verdict at once, the next
      # entity-storage-ext4 run checks the entries again.
      # Store path: systemd-boot's install script runs without coreutils
      # on PATH (a bare `rm` failed vit's boot install, 2026-12-17).
      boot.loader.systemd-boot.extraInstallCommands = "${pkgs.coreutils}/bin/rm -f ${stateDir}/initrd-ready";
      boot.initrd.kernelModules = [
        "quota_v2"
        "quota_tree"
      ];
      boot.kernelModules = [
        "quota_v2"
        "quota_tree"
      ];

      # Switch the project quota feature on while the root is not mounted
      # yet. Once: a no-op when it is on. A failure is logged and boot goes
      # on without quotas (entity-storage-ext4 then waits).
      boot.initrd.systemd.services.entity-storage-ext4-feature =
        let
          devUnit = "${utils.escapeSystemdPath fsDevice}.device";
        in
        {
          description = "Enable ext4 project quotas on ${fsDevice}";
          wantedBy = [ "initrd-root-device.target" ];
          requires = [ devUnit ];
          after = [
            devUnit
            "systemd-fsck-root.service"
            "systemd-fsck@${utils.escapeSystemdPath fsDevice}.service"
          ];
          before = [
            "sysroot.mount"
            "initrd-root-fs.target"
          ];
          unitConfig.DefaultDependencies = false;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            # tune2fs scans every inode to fill the new quota file (minutes
            # on a big disk); killing it halfway would leave that undone.
            TimeoutStartSec = "infinity";
          };
          script = ''
            dev=${lib.escapeShellArg fsDevice}
            header=$(dumpe2fs -h "$dev" 2>/dev/null || true)
            case "$header" in
              *"Project quota inode:"*) exit 0 ;;
            esac
            # Only once every boot entry can mount the root with the feature
            # on (./ext4.sh, initrd_ready): an older entry would not boot.
            ready=$(debugfs -R "cat ${stateDir}/initrd-ready" "$dev" 2>/dev/null || true)
            if [ "$ready" != ready ]; then
              echo "entity-storage: not enabling project quotas yet: older boot entries lack the quota modules"
              exit 0
            fi
            echo "entity-storage: enabling project quotas on $dev"
            tune2fs -O project,quota -Q prjquota "$dev" || echo "entity-storage: tune2fs failed, booting without project quotas"
          '';
        };

      systemd.services.entity-storage-ext4 = {
        description = "Entity storage on ext4: tag homes into their project quotas, set limits";
        after = [ "local-fs.target" ];
        # Never at a switch: a first walk of a big home takes a while.
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe tool;
          SyslogIdentifier = "entity-storage-ext4";
          Nice = 19;
          IOSchedulingClass = "idle";
          CPUSchedulingPolicy = "idle";
          TimeoutStartSec = "12h";
        };
      };
      # Enforcement is off after every mount until quotaon: at boot, quick.
      systemd.services.entity-storage-ext4-enforce = {
        description = "Enforce the ext4 entity storage limits";
        wantedBy = [ "multi-user.target" ];
        after = [ "local-fs.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${lib.getExe tool} --enforce-only";
          SyslogIdentifier = "entity-storage-ext4";
        };
      };
      systemd.timers.entity-storage-ext4 = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          # After scratch-dirs-age-out's first hour of boot grace, so a
          # user's first tagging finds their scratch already aged out.
          OnBootSec = "70min";
          OnUnitInactiveSec = "1h";
        };
      };

      hyper.textfileMetrics.entity-storage-ext4 = {
        unit = "entity-storage-ext4-metrics";
        interval = "5min";
        keep = "zfs_dataset_quota_(used_)?bytes|entity_storage_limits_(active|blocked)";
        service.description = "Write the ext4 entity storage quotas for Alloy";
        files = [
          {
            file = "entity-storage-ext4.prom";
            command = lib.getExe metrics;
          }
        ];
      };
    })
  ];
}
