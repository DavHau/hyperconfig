# Backup of container slots to another machine (part of ./default.nix):
# `slots.<name>.storage.backup`, one borg repo per slot with its own ssh key
# and passphrase, so one user's data can be restored, handed over or deleted
# alone. The host supplies repo and secrets.
#
# Each run (borgbackup-job-slot-<slot>, nixpkgs' services.borgbackup) reads
# the slot's root from one ZFS snapshot, never from the live tree: all files
# of the same moment, so a PostgreSQL inside starts from a restored copy as
# after a power cut. A slot that is still a plain directory is read from a
# snapshot of the dataset that holds the directory. ./backup.sh makes the
# snapshot, mounts it in the job's own mount namespace, and removes it after
# every run, failed ones too; slot-backup-check.timer (hourly) removes one a
# power cut left. So there is at most one per slot, for at most `maxRuntime`.
#
# Besides slots: `storage.backup.trees.<name>`, directories of this host that
# belong together (an agent's home and its state), all on one dataset and so
# from one snapshot; everything below is the same for them. A SQLite database
# and its -wal in there are of the same moment, and opening the restored pair
# recovers it. A tree that is missing or empty fails its job: it was lost, and
# the good copies must not be pruned away behind it. maxTiB is not for trees
# (the host names them, and counting millions of files is load of its own).
#
# Left out: what ./default.nix keeps on scratch (`scratchPaths`), also for a
# slot that has these paths in its root. A slot without a root is skipped.
#
# Load: at most `parallel` jobs work at once (the others wait, without a
# snapshot), each sends at most `uploadLimit`; `cpuQuota` for all together
# also bounds how fast they read (ZFS knows no I/O limit per unit). A run
# that is cut off keeps what it sent (borg's checkpoints) and the next one goes
# on from there; starting it before the next night is the host's business.
#
# Turns go to the jobs in the order they came. A first upload can take days:
# after `turnTime` it gives its turn to whoever waits (borg makes a checkpoint)
# and queues again, in the same run and with the same snapshot, so its unit
# neither fails nor counts as cut off.
#
# Metrics, for the host's monitoring: /var/lib/slot-backup/metrics/*.prom,
# for each slot that has data.
#
# Restore (host root, slot stopped; ids are the slot's own):
#   borg-job-slot-<slot> list
#   mkdir -m 0700 <dir> && mkdir <dir>/root && cd <dir>/root
#   borg-job-slot-<slot> extract --numeric-ids ::<archive>
# then put <dir>/root's content in place of /var/lib/nixos-containers/<slot>'s.
# Two levels, as extract gives <dir>/root the slot's own mode, and until then
# the slot's setuid files are this host's. A tree's archive has one directory
# per entry of `paths`.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.container-slots;
  scfg = cfg.storage;
  bcfg = scfg.backup;
  inherit (lib) mkOption types;

  slots = lib.optionalAttrs cfg.enable (lib.filterAttrs (_: s: s.storage.backup.enable) cfg.slots);
  state = "/var/lib/slot-backup";
  run = "/run/slot-backup";
  inherit (bcfg) trees;
  # Where the tool finds the data (./backup.sh): a slot's dataset, or
  # <name>=<path>,... of a tree.
  sources =
    lib.mapAttrs (name: _: "${scfg.rootParent}/${name}") slots
    // lib.mapAttrs (
      _: t: lib.concatStringsSep "," (lib.mapAttrsToList (n: p: "${n}=${p}") t.paths)
    ) trees;

  repoOptions = {
    repo = mkOption {
      type = types.str;
      example = "borg@backup.example.org:.";
      description = "borg repository of this slot (or tree) alone.";
    };
    sshKeyFile = mkOption {
      type = types.str;
      description = "Private ssh key that opens this repo only.";
    };
    passphraseFile = mkOption {
      type = types.str;
      description = "Passphrase of this repo (repokey: the server holds the key encrypted with it, never the passphrase).";
    };
  };
  jobs =
    lib.mapAttrs (_: slot: {
      inherit (slot.storage.backup) repo sshKeyFile passphraseFile;
      exclude = map (p: "sh:${lib.removePrefix "/" p}/*") (
        lib.unique (scfg.defaultScratchPaths ++ lib.attrNames slot.storage.scratchPaths)
      );
      patterns = [ ];
    }) slots
    // lib.mapAttrs (_: t: {
      inherit (t) repo sshKeyFile passphraseFile patterns;
      exclude = [ ];
    }) trees;

  tool = pkgs.writeShellApplication {
    name = "slot-backup";
    runtimeInputs = [
      config.boot.zfs.package
      config.systemd.package
      pkgs.coreutils
      pkgs.findutils
      pkgs.gawk
      pkgs.util-linux
    ];
    runtimeEnv.SLOT_BACKUP_MAX_TIB = bcfg.maxTiB;
    text = builtins.readFile ./backup.sh;
  };
  exec = cmd: name: "${lib.getExe tool} ${cmd} ${name} ${sources.${name}}";
in
{
  options.services.container-slots = {
    storage.backup = {
      startAt = mkOption {
        type = types.str;
        default = "*-*-* 05:30:00";
        description = "When the slots' backups start (systemd.time).";
      };
      parallel = mkOption {
        type = types.ints.positive;
        default = 2;
        description = "Backups working at the same time, the others wait for a turn.";
      };
      turnTime = mkOption {
        type = types.ints.positive;
        default = 3600;
        description = "Seconds after which a backup gives its turn to one that waits; without one it goes on.";
      };
      uploadLimit = mkOption {
        type = types.ints.positive;
        default = 1000;
        description = "KiB/s each running backup may send.";
      };
      cpuQuota = mkOption {
        type = types.str;
        default = "30%";
        description = "CPUQuota= of all slot backups together.";
      };
      maxRuntime = mkOption {
        type = types.str;
        default = "6d";
        description = "A run (and so its snapshot) ends after this at the latest; the next one goes on from what is stored.";
      };
      maxTiB = mkOption {
        type = types.ints.positive;
        default = 4;
        description = "A slot whose files (scratch paths in its root too) add up to more, holes included, fails its backup at once.";
      };
      keep = mkOption {
        type = types.attrsOf (types.either types.int types.str);
        default = {
          within = "1d";
          daily = 7;
          weekly = 4;
        };
        description = "borg prune's --keep-* per slot.";
      };
      trees = mkOption {
        default = { };
        description = "Directories of this host backed up like a slot, by name (also the metrics' label `slot`; never a slot's name).";
        type = types.attrsOf (
          types.submodule {
            options = repoOptions // {
              paths = mkOption {
                type = types.attrsOf (types.strMatching "/[a-zA-Z0-9/._-]+");
                example = {
                  home = "/home/alice";
                };
                description = "Name in the archive -> directory. All on one ZFS dataset, without another file system mounted below.";
              };
              patterns = mkOption {
                type = types.listOf types.str;
                default = [ ];
                example = [ "! sh:home/.cache" ];
                description = "borg patterns (`borg help patterns`) on <name>/<path>; the first match wins, what matches none is backed up.";
              };
            };
          }
        );
      };
    };

    slots = mkOption {
      type = types.attrsOf (
        types.submodule {
          options.storage.backup = repoOptions // {
            enable = lib.mkEnableOption "the daily backup of this slot's root to `repo` (with or without storage.enable; the root must be on ZFS)";
          };
        }
      );
    };
  };

  # The check also where every slot is off: a snapshot may be left.
  config = lib.mkIf (trees != { } || cfg.enable && (slots != { } || scfg.enable)) {
    assertions = [
      {
        assertion = lib.intersectAttrs trees cfg.slots == { };
        message = "services.container-slots.storage.backup.trees: ${toString (lib.attrNames (lib.intersectAttrs trees cfg.slots))} is a slot's name.";
      }
    ]
    ++ lib.mapAttrsToList (name: t: {
      assertion = t.paths != { } && builtins.all (n: builtins.match "[a-z0-9-]+" n != null) (lib.attrNames t.paths);
      message = "services.container-slots.storage.backup.trees.${name}.paths: at least one, names of a-z, 0-9 and -.";
    }) trees;
    systemd.tmpfiles.rules = [
      "d ${state} 0755 root root -"
      "d ${state}/metrics 0755 root root -"
      "d ${run} 0700 root root -"
    ]
    ++ map (name: "d ${state}/${name} 0700 root root -") (lib.attrNames jobs);

    services.borgbackup.jobs = lib.mapAttrs' (
      name: job:
      lib.nameValuePair "slot-${name}" {
        inherit (job) repo exclude patterns;
        # the working directory preHook sets
        paths = [ "." ];
        encryption = {
          mode = "repokey-blake2";
          passCommand = "cat ${job.passphraseFile}";
        };
        environment = {
          # ControlPath=none: a connection root shares with another job to
          # the same server would carry that job's key, and lead to its repo.
          BORG_RSH = "ssh -i ${job.sshKeyFile} -o IdentitiesOnly=yes -o IdentityAgent=none -o ControlMaster=no -o ControlPath=none -o StrictHostKeyChecking=yes -o BatchMode=yes";
          # cache of its own: jobs run side by side
          BORG_BASE_DIR = "${state}/${name}";
        };
        extraArgs = "--lock-wait 600 --upload-ratelimit ${toString bcfg.uploadLimit}";
        extraCreateArgs = "--numeric-ids --stats";
        compression = "auto,zstd";
        inherit (bcfg) startAt;
        persistentTimer = true;
        prune.keep = bcfg.keep;
        readWritePaths = [
          "${state}/${name}"
          run
        ];
        preHook = ''
          # Opened once: a turn that the subshell around `borg create` takes
          # is the whole run's.
          turns=()
          for i in $(${pkgs.coreutils}/bin/seq ${toString bcfg.parallel}); do
            exec {fd}> ${run}/turn.$i
            turns+=("$fd")
          done
          # The first in the queue holds its lock and looks for a free turn;
          # the kernel hands the lock on in the order they came.
          takeTurn() {
            exec 7> ${run}/queue
            ${pkgs.util-linux}/bin/flock 7
            while :; do
              for turn in "''${turns[@]}"; do
                if ${pkgs.util-linux}/bin/flock -n "$turn"; then break 2; fi
              done
              ${pkgs.coreutils}/bin/sleep 5
            done
            exec 7>&-
          }
          # what the job's script calls: `create` in turns, the rest as it is
          borg() {
            if [ "$1" != create ]; then
              command borg "$@"
              return
            fi
            local rc watch f=${run}/${name}
            while :; do
              ${pkgs.coreutils}/bin/rm -f "$f.yield"
              (
                ${pkgs.coreutils}/bin/sleep ${toString bcfg.turnTime}
                # shared: two that look at the same time don't see each other
                while ${pkgs.util-linux}/bin/flock -s -n ${run}/queue true; do
                  ${pkgs.coreutils}/bin/sleep 5
                done
                echo > "$f.yield"
                kill -INT "$(< "$f.pid")"
                # borg makes its checkpoint at once, but ends only after the
                # file it is sending, maybe hours later; a second one ends it
                ${pkgs.coreutils}/bin/sleep ${toString (lib.min 300 bcfg.turnTime)}
                kill -INT "$(< "$f.pid")"
              ) &
              watch=$!
              (
                echo "$BASHPID" > "$f.pid"
                exec borg "$@"
              ) && rc=0 || rc=$?
              kill "$watch" 2>/dev/null || true
              # what borg ends with after one SIGINT, and after two
              case $rc in 2 | 130) ;; *) return "$rc" ;; esac
              [ -e "$f.yield" ] || return "$rc"
              echo "slot-backup: gives its turn to a slot that waits; goes on from its checkpoint after that"
              ${pkgs.util-linux}/bin/flock -u "$turn"
              takeTurn
              echo "slot-backup: goes on"
            done
          }
          # a turn first, then the snapshot
          takeTurn
          root=$(${exec "prepare" name})
          cd "$root"
        '';
      }
    ) jobs;

    systemd.slices.slot-backup.sliceConfig.CPUQuota = bcfg.cpuQuota;
    systemd.services = lib.mkMerge [
      (lib.mapAttrs' (
        name: _:
        lib.nameValuePair "borgbackup-job-slot-${name}" {
          restartIfChanged = false;
          serviceConfig = {
            Slice = "slot-backup.slice";
            RuntimeMaxSec = bcfg.maxRuntime;
            ExecCondition = "+${exec "has-data" name}";
            ExecStopPost = [ "+${exec "finish" name}" ];
          };
        }
      ) jobs)
      {
        slot-backup-check = {
          description = "Leftover snapshots and metrics of the container slots' backups";
          after = [ "zfs-mount.service" ];
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${lib.getExe tool} check ${
              lib.concatMapStringsSep " " (name: "${name} ${sources.${name}}") (lib.attrNames jobs)
            }";
          };
        };
      }
    ];
    systemd.timers.slot-backup-check = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnActiveSec = "1min";
        OnUnitActiveSec = "1h";
      };
    };
  };
}
