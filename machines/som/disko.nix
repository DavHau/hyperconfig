{ config, ... }:
{
  disko.devices = {
    disk.main = {
      type = "disk";
      device = "/dev/disk/by-id/nvme-WD_BLACK_SN7100_2TB_2512ET401381";
      content = {
        type = "gpt";
        partitions = {
          ESP = {
            size = "1G";
            type = "EF00";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = [ "umask=0077" ];
            };
          };
          zfs = {
            size = "100%";
            content = {
              type = "zfs";
              pool = "zroot";
            };
          };
        };
      };
    };

    zpool.zroot = {
      type = "zpool";
      options.ashift = "12";
      rootFsOptions = {
        mountpoint = "none";
        compression = "zstd-1";
        acltype = "posixacl";
        xattr = "sa";
        "com.sun:auto-snapshot" = "true";
      };
      datasets = {
        "root" = {
          type = "zfs_fs";
          mountpoint = "/";
          options = {
            encryption = "aes-256-gcm";
            keyformat = "passphrase";
            # Install-time only, and only on the installer: clan uploads this
            # var to /run/partitioning-secrets before disko runs, because
            # files.passphrase.neededFor = "partitioning".
            keylocation = "file://${config.clan.core.vars.generators.zfs-key.files.passphrase.path}";
            # No /.zfs: root's snapshots keep files with the modes they had,
            # so tenants could read there what was closed since. Homes keep
            # theirs: entity-storage creates root/home without the property,
            # so after a reinstall `zfs set snapdir=hidden zroot/root/home`.
            # Set by hand on the live pool (2026-12-27); disko applies this
            # on a fresh install only. Turning it off needs /.zfs/snapshot/*
            # unmounted and the dentry cache dropped to take effect.
            snapdir = "disabled";
          };
          # The key material stays exactly as created - only the pointer moves,
          # since the installer's /run path is gone on the booted system. Must
          # be `zfs set`, not `zfs change-key`: change-key rekeys the dataset
          # and blocks asking for a new passphrase. At boot the key arrives via
          # `zfs load-key -L file:///dev/stdin` (ssh) or the console prompt.
          postCreateHook = "zfs set keylocation=prompt zroot/root";
        };
        "root/nix" = {
          type = "zfs_fs";
          mountpoint = "/nix";
          options.mountpoint = "/nix";
          options."com.sun:auto-snapshot" = "false";
        };
        "root/nobackup" = {
          type = "zfs_fs";
          options = {
            mountpoint = "none";
            compression = "zstd-6";
            "com.sun:auto-snapshot" = "false";
          };
        };
        "root/nobackup/bigfiles" = {
          type = "zfs_fs";
          mountpoint = "/home/grmpf/bigfiles";
          options = {
            mountpoint = "/home/grmpf/bigfiles";
            recordsize = "1M";
          };
        };
        "root/nobackup/temp" = {
          type = "zfs_fs";
          mountpoint = "/home/grmpf/temp";
          options.mountpoint = "/home/grmpf/temp";
        };
        # /tmp on disk instead of tmpfs, emptied at every boot by rolling
        # back to @blank (../../modules/nixos/zfs-ephemeral-tmp.nix). Legacy
        # mountpoint: only fileSystems."/tmp" mounts it, after the rollback.
        # Created by hand on the live pool; disko applies this on a fresh
        # install only.
        "root/nobackup/tmp" = {
          type = "zfs_fs";
          mountpoint = "/tmp";
          options = {
            mountpoint = "legacy";
            sync = "disabled";
            devices = "off";
            setuid = "off";
          };
          postCreateHook = "zfs snapshot zroot/root/nobackup/tmp@blank";
        };
        # Emergency headroom: never mounted, holds 30G back from the pool.
        # When the pool is full: `zfs set refreservation=none zroot/reserved`.
        # Created by hand on the live pool (2026-11-05).
        "reserved" = {
          type = "zfs_fs";
          options = {
            mountpoint = "none";
            canmount = "off";
            refreservation = "30G";
          };
        };
      };
    };
  };
}
