/*
  Every database of the machine's PostgreSQL, dumped for the backup.

  Before each borg run postgres-dumps.service (./postgres-dumps.py) asks the
  server which databases there are and dumps them all, one at a time, to
  /var/backup/postgres/<name>/pg-dump, plus the roles to globals.sql. So a new
  database is in the next backup without a word in the config, and one stays
  out only through `hyper.postgresDumps.exclude`, with a reason. This is the
  only dump of this server: it also replaces the ones clan-core makes per
  `clan.core.postgresql.databases` entry (world-readable, unchecked), in the
  same place, so clan's restore commands work on these files.

  A dump replaces the last one only after it was read back completely. If one
  fails, the last good one stays, the others and the machine's backup go on,
  and the failed unit alerts (fleet-unit-failed); after two days ./rules.nix
  does, critically.

  Restore one database (as root; `cd /` first, postgres can't enter /root):
    stop its service, then
    runuser -u postgres -- env PGOPTIONS='-c default_transaction_read_only=off' \
      pg_restore -d template1 -C -c --if-exists /var/backup/postgres/<name>/pg-dump
  On a new server first the roles: psql -d postgres -f globals.sql. A name's
  special characters are %XX in the path. The next run replaces the dump:
  restore an older one from a copy elsewhere.

  Not here, each with a cluster of its own and a dump in its own state entry:
  ../hycanvas, ../headwind-mdm, ../webtor. Not in borg at all: the clusters
  inside container slots. A slot belongs to its user; its root is one dataset
  the host snapshots, which holds the cluster as after a power cut
  (PostgreSQL recovers from that), on the same machine only.

  Test: ./test.nix.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.postgresDumps;
  pg = config.services.postgresql;
  dir = "/var/backup/postgres";
  metrics = "/var/lib/postgres-dumps";
in
{
  imports = [ ../textfile-metrics.nix ];

  options.hyper.postgresDumps = {
    exclude = lib.mkOption {
      type = lib.types.attrsOf (lib.types.strMatching ".{20,}");
      default = { };
      example.cache = "rebuilt from the source files within minutes, nobody writes to it";
      description = "Databases left out of the backup: name -> why losing it is fine.";
    };
    reserveMiB = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 2048;
      description = "Disk space a dump must leave free; with less, it fails before it starts.";
    };
  };

  config = lib.mkIf pg.enable {
    assertions = [
      {
        assertion = config.services.borgbackup.jobs != { };
        message = "This machine runs PostgreSQL but has no backup job: add it to dave-backup's clients (modules/flake-parts/nixosConfigurations.nix).";
      }
    ];

    # Z: clan-core's dumps were root's.
    systemd.tmpfiles.rules = [
      "d ${dir} 0700 postgres postgres -"
      "Z ${dir} - postgres postgres -"
    ];

    systemd.services.postgres-dumps = {
      description = "Dump every PostgreSQL database for the backup";
      # Ordering only: it must not start a server stopped on purpose.
      after = [ "postgresql.target" ];
      # A switch lets a running dump finish, like the borg job behind it.
      restartIfChanged = false;
      path = [ pg.finalPackage ];
      environment.PGPORT = toString pg.settings.port;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.escapeShellArgs (
          [
            pkgs.python3.interpreter
            "-P"
            "${./postgres-dumps.py}"
            "--dir"
            dir
            "--metrics"
            "${metrics}/dumps.prom"
            "--reserve-mib"
            cfg.reserveMiB
            # the last dump of a dropped database
            "--keep-days"
            35
          ]
          ++ map (n: "--exclude=${n}") (lib.attrNames cfg.exclude)
        );
        User = "postgres";
        Group = "postgres";
        UMask = "0077";
        StateDirectory = baseNameOf metrics;
        # Bounded, as the backup waits for it (per database: LIMIT in the script).
        TimeoutStartSec = "2h";
        Nice = 19;
        IOSchedulingClass = "idle";
        CPUSchedulingPolicy = "idle";
        ProtectSystem = "strict";
        ReadWritePaths = [ dir ];
        ProtectHome = true;
        PrivateTmp = true;
        PrivateNetwork = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
      };
    };

    clan.core.state = lib.mkMerge [
      {
        postgres = {
          folders = [ dir ];
          # A failing pre-backup command would cancel the whole machine's
          # backup; the failed unit alerts.
          preBackupScript = ''
            ${config.systemd.package}/bin/systemctl start postgres-dumps.service ||
              echo "postgres-dumps failed: the backup takes the last good dumps" >&2
          '';
        };
      }
      # clan-core's own dump of the same database. Its folder stays listed,
      # inside ours: borg stores such a file once.
      (lib.mapAttrs' (
        _: db: lib.nameValuePair db.service { preBackupScript = lib.mkForce null; }
      ) config.clan.core.postgresql.databases)
    ];

    hyper.textfileMetrics.postgres-dumps = {
      directory = metrics;
      keep = "postgres_dump_.*";
    };
  };
}
