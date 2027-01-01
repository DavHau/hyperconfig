# Every container slot of this machine backed up to another machine, daily.
#
# ./targets.nix says where (or that a machine's slots are off); the work is
# hyperhermes' `services.container-slots.slots.<name>.storage.backup`
# (hyperhermes/modules/container-slots-storage/backup.nix: snapshot, what is
# left out, load, restore). ../borgbackup-resume starts a run again that was
# cut off, within 20 h; after that the next night's goes on. A new slot is in by
# itself: generate slot-backup-<slot>, commit, deploy the target (it reads the
# public key from vars/), then this machine.
#
# Directories of the host that go the same way, with a generator of the same
# kind: `services.container-slots.storage.backup.trees.<name>`
# (../infra-space/backup.nix).
#
# Who can read a backup: this machine's root, which can read the slot
# anyway, and whoever holds the clan's vars. Generator slot-backup-<slot>
# (no prompt): an ssh key that opens this slot's repo and nothing else, and
# the repo's passphrase, which never leaves this side: the server stores what
# it can't read. The key may also delete (prune needs it); what a stolen one
# can't reach are the server's own snapshots (./targets.nix).
#
# Deleting a slot's backup for good: remove the slot's vars, deploy the
# server, delete <directory>/<machine>/<slot> there; its snapshots of the
# server's dataset run out after 6 months, unreadable without the passphrase.
#
# Alerts: a failed run by fleet-unit-failed, an old or missing backup by
# ./rules.nix. Import it where hyperhermes' container-slots is imported.
# Test: ./test.nix.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  targets = import ./targets.nix;
  machine = config.clan.core.settings.machine.name;
  target = targets.clients.${machine} or null;
  server = targets.servers.${target};
  slots = config.services.container-slots.slots;
  inherit (config.services.container-slots.storage.backup) trees;
  gen = config.clan.core.vars.generators;
  repoOf = name: {
    repo = "borg@${server.address}:.";
    sshKeyFile = gen."slot-backup-${name}".files.key.path;
    passphraseFile = gen."slot-backup-${name}".files.passphrase.path;
  };
in
{
  imports = [ ../textfile-metrics.nix ];

  options.services.container-slots.slots = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }:
        {
          config.storage.backup = lib.mkIf (target != null) (
            { enable = lib.mkDefault true; } // repoOf name
          );
        }
      )
    );
  };
  options.services.container-slots.storage.backup.trees = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule ({ name, ... }: { config = lib.mkIf (target != null) (repoOf name); })
    );
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = slots == { } && trees == { } || targets.clients ? ${machine};
          message = "modules/nixos/slot-backup/targets.nix: say where ${machine}'s container slots are backed up (null: nowhere, with the reason).";
        }
      ];
    }
    (lib.mkIf (target != null) {
      clan.core.vars.generators = lib.mapAttrs' (
        name: _:
        lib.nameValuePair "slot-backup-${name}" {
          files.key = { };
          files."key.pub".secret = false;
          files.passphrase = { };
          runtimeInputs = [
            pkgs.openssh
            pkgs.openssl
          ];
          script = ''
            ssh-keygen -q -t ed25519 -N "" -C "slot-backup-${machine}-${name}" -f "$out"/key
            openssl rand -hex 32 > "$out"/passphrase
          '';
        }
      ) (lib.filterAttrs (_: s: s.storage.backup.enable) slots // trees);

      hyper.textfileMetrics.slot-backup = {
        directory = "/var/lib/slot-backup/metrics";
        keep = "slot_backup_.*";
      };
    })
  ];
}
