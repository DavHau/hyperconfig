# Consistent copies of a service's database for the machine's backup
# (hyper.backupDumps.<name>): borg must not read a live database file. Each
# entry becomes one `clan.core.state` entry, so the clan borgbackup job
# (dave-backup in ../flake-parts/nixosConfigurations.nix) takes the copy and
# the entry's plain folders, and runs the dump right before.
#
# Restore: stop the service, put the copy back in place of the database
# (SQLite: also delete its -wal and -shm; PostgreSQL, the dump being root's:
# runuser -u postgres -- pg_restore -d postgres -C -c < db.pgdump) and
# the folders, start it. Services with a dump unit of their own keep it
# (./hycanvas, ./webtor, ./headwind-mdm, ./hermes-agents-backup).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.backupDumps;
  root = "/var/backup/dumps";
in
{
  options.hyper.backupDumps = lib.mkOption {
    default = { };
    description = "Services whose database is copied for the backup, by name.";
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = {
          sqlite = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Path of the SQLite database.";
          };
          postgres = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Name of the database in this host's PostgreSQL.";
          };
          folders = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Folders backed up as they are; never one holding the live database.";
          };
        };
      }
    );
  };

  config = {
    # clan-core's own PostgreSQL dumps (clan.core.postgresql) come out 0644
    # in 0755 folders: on som every tenant could read the PDS' accounts
    # (security-audit 2026-12-27). The group must be able to enter: clan's
    # restore drops the database, then opens the dump as postgres.
    systemd.tmpfiles.rules =
      lib.optional config.clan.core.postgresql.enable "d /var/backup/postgres 0750 root postgres -"
      ++ lib.optional (cfg != { }) "d ${root} 0700 root root -";

    # The borg job runs this as root, outside its sandbox. A failed dump
    # fails the job, which alerts; the last good copy stays.
    clan.core.state = lib.mapAttrs (name: d: {
      folders = [ "${root}/${name}" ] ++ d.folders;
      preBackupScript = ''
        set -euo pipefail
        umask 077
        ${pkgs.coreutils}/bin/mkdir -p ${root}/${name}
      ''
      + lib.optionalString (d.sqlite != null) ''
        ${pkgs.coreutils}/bin/rm -f ${root}/${name}/db.sqlite.new
        ${lib.getExe pkgs.sqlite} -readonly -cmd '.timeout 60000' ${lib.escapeShellArg d.sqlite} \
          ".backup ${root}/${name}/db.sqlite.new"
        ${pkgs.coreutils}/bin/mv ${root}/${name}/db.sqlite.new ${root}/${name}/db.sqlite
      ''
      + lib.optionalString (d.postgres != null) ''
        ${pkgs.util-linux}/bin/runuser -u postgres -- \
          ${config.services.postgresql.finalPackage}/bin/pg_dump -Fc ${lib.escapeShellArg d.postgres} \
          > ${root}/${name}/db.pgdump.new
        ${pkgs.coreutils}/bin/mv ${root}/${name}/db.pgdump.new ${root}/${name}/db.pgdump
      '';
    }) cfg;
  };
}
