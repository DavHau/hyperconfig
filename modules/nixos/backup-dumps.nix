# Consistent copies of a service's database for the machine's backup
# (hyper.backupDumps.<name>): borg must not read a live database file. Each
# entry becomes one `clan.core.state` entry, so the clan borgbackup job
# (dave-backup in ../flake-parts/nixosConfigurations.nix) takes the copy and
# the entry's plain folders, and runs the dump right before.
#
# Restore: stop the service, put the copy back in place of the database (also
# delete its -wal and -shm) and the folders, start it. PostgreSQL databases
# need no entry: ./postgres-dumps takes them all. Services with a dump unit of
# their own keep it (./hycanvas, ./webtor, ./headwind-mdm,
# ./hermes-agents-backup).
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
    systemd.tmpfiles.rules = lib.optional (cfg != { }) "d ${root} 0700 root root -";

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
      '';
    }) cfg;
  };
}
