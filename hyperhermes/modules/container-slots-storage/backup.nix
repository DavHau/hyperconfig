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
# Left out: what ./default.nix keeps on scratch (`scratchPaths`), also for a
# slot that has these paths in its root. A slot without a root is skipped.
#
# Load: at most `parallel` jobs work at once (the others wait, without a
# snapshot), each sends at most `uploadLimit`; `cpuQuota` for all together
# also bounds how fast they read (ZFS knows no I/O limit per unit). A run
# that is cut off keeps what it sent (borg's checkpoints) and the next one goes
# on from there; starting it before the next night is the host's business.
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
# the slot's setuid files are this host's.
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

  slots = lib.filterAttrs (_: s: s.storage.backup.enable) cfg.slots;
  state = "/var/lib/slot-backup";
  run = "/run/slot-backup";
  rootDataset = name: "${scfg.rootParent}/${name}";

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
  exec = cmd: name: "${lib.getExe tool} ${cmd} ${name} ${rootDataset name}";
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
        description = "Backups working at the same time, so a small slot does not wait for a big one's first upload.";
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
    };

    slots = mkOption {
      type = types.attrsOf (
        types.submodule {
          options.storage.backup = {
            enable = lib.mkEnableOption "the daily backup of this slot's root to `repo` (with or without storage.enable; the root must be on ZFS)";
            repo = mkOption {
              type = types.str;
              example = "borg@backup.example.org:.";
              description = "borg repository of this slot alone.";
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
        }
      );
    };
  };

  # The check also where every slot is off: a snapshot may be left.
  config = lib.mkIf (cfg.enable && (slots != { } || scfg.enable)) {
    systemd.tmpfiles.rules = [
      "d ${state} 0755 root root -"
      "d ${state}/metrics 0755 root root -"
      "d ${run} 0700 root root -"
    ]
    ++ map (name: "d ${state}/${name} 0700 root root -") (lib.attrNames slots);

    services.borgbackup.jobs = lib.mapAttrs' (
      name: slot:
      lib.nameValuePair "slot-${name}" {
        inherit (slot.storage.backup) repo;
        # the working directory preHook sets
        paths = [ "." ];
        exclude = map (p: "sh:${lib.removePrefix "/" p}/*") (
          lib.unique (scfg.defaultScratchPaths ++ lib.attrNames slot.storage.scratchPaths)
        );
        encryption = {
          mode = "repokey-blake2";
          passCommand = "cat ${slot.storage.backup.passphraseFile}";
        };
        environment = {
          # ControlPath=none: a connection root shares with another job to
          # the same server would carry that job's key, and lead to its repo.
          BORG_RSH = "ssh -i ${slot.storage.backup.sshKeyFile} -o IdentitiesOnly=yes -o IdentityAgent=none -o ControlMaster=no -o ControlPath=none -o StrictHostKeyChecking=yes -o BatchMode=yes";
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
          # A turn first, then the snapshot. borg inherits the lock.
          turn=
          while [ -z "$turn" ]; do
            for i in $(${pkgs.coreutils}/bin/seq ${toString bcfg.parallel}); do
              exec 8> ${run}/turn.$i
              if ${pkgs.util-linux}/bin/flock -n 8; then turn=$i; break; fi
            done
            [ -n "$turn" ] || ${pkgs.coreutils}/bin/sleep 5
          done
          root=$(${exec "prepare" name})
          cd "$root"
        '';
      }
    ) slots;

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
      ) slots)
      {
        slot-backup-check = {
          description = "Leftover snapshots and metrics of the container slots' backups";
          after = [ "zfs-mount.service" ];
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${lib.getExe tool} check ${
              lib.concatMapStringsSep " " (name: "${name} ${rootDataset name}") (lib.attrNames slots)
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
