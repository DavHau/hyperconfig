/*
  PostgreSQL's text indexes, rebuilt after a glibc update changed the sort
  order.

  A text index is a list in the order of the locale (en_US.UTF-8), and that
  order comes from glibc. A new glibc can order some strings differently: the
  old index can then miss rows, or let a duplicate past a unique index.
  PostgreSQL only warns ("collation version mismatch"). `ALTER DATABASE ...
  REFRESH COLLATION VERSION` ends the warning and repairs nothing, so here it
  runs only after every affected index was rebuilt.

  postgres-collation.service (./postgres-collation.py), at every start of
  PostgreSQL and every 6 h; without a mismatch it is a few catalog queries:
  - Rebuilds the indexes that depend on a changed collation, one at a time,
    smallest first, with REINDEX INDEX CONCURRENTLY: applications keep reading
    and writing. Only a schema change (ALTER TABLE) waits until the index of
    its table is done, and queries on that table wait behind it. (An exclusion constraint's index can't be rebuilt that way;
    its table is locked meanwhile.) Per index, not REINDEX DATABASE, so an
    interrupted run goes on where it was, and one bad index stops no other.
  - Services ordered after postgresql.target (or its setup) start when it is done, or after
    `gateSeconds`. Small databases are then repaired before anyone reads them;
    a big one (hours) does not hold up the machine or a deploy.
  - Notes unfinished work in /var/lib/postgres-collation before the first
    rebuild: the version alone would hide it after a rollback to the old glibc.
    Not covered: half finished, then back to a system from before this module,
    then forward again. What was done already is not rebuilt once more.
  - Leaves an index alone if the disk lacks room for the copy, its sort files
    and its log.
  - Duplicates in a unique index: that index stays as it is and the version is
    not refreshed. It never deletes or merges rows. The alert names the
    index; once a person removed the duplicates, the next run finishes.
    To start it at once: systemctl start postgres-collation

  The journal and the metrics name databases, tables and indexes, never a
  row's content.

  Alerts: ./rules.nix. Test: ./test.nix. In a container slot (nixosModules.slot)
  nothing collects the metrics, there only the journal tells.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.postgresCollation;
  pg = config.services.postgresql;
  dir = "/run/postgres-collation";
in
{
  imports = [ ../textfile-metrics.nix ];

  options.hyper.postgresCollation = {
    enable = lib.mkOption {
      type = lib.types.bool;
      # Older ones record no version per database.
      default = pg.enable && lib.versionAtLeast pg.package.version "15";
      defaultText = lib.literalMD "wherever `services.postgresql` runs, from version 15 on";
      description = "Rebuild text indexes after a glibc change (header of modules/nixos/postgres-collation/default.nix).";
    };
    gateSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = "How long services that need the database wait for the rebuild at most.";
    };
    reserveMiB = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 2048;
      description = "Disk space a rebuild must leave free.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.postgres-collation = {
      description = "Rebuild PostgreSQL's text indexes after a glibc change";
      wantedBy = [ "postgresql.target" ];
      # Before the setup, which creates databases: that fails while template1
      # is stale.
      before = [
        "postgresql-setup.service"
        "postgresql.target"
      ];
      requires = [ "postgresql.service" ];
      after = [ "postgresql.service" ];
      # Never restarted by itself, so a limit would only refuse the start after
      # some quick restarts of PostgreSQL, or a person's.
      startLimitIntervalSec = 0;
      path = [ pg.finalPackage ];
      environment.PGPORT = toString pg.settings.port;
      serviceConfig = {
        Type = "notify";
        ExecStart = lib.escapeShellArgs [
          pkgs.python3.interpreter
          "-P"
          "${./postgres-collation.py}"
          "--state"
          "/var/lib/postgres-collation"
          "--metrics"
          dir
          "--gate"
          cfg.gateSeconds
          "--reserve-mib"
          cfg.reserveMiB
        ];
        User = "postgres";
        Group = "postgres";
        StateDirectory = "postgres-collation";
        StateDirectoryMode = "0700";
        RuntimeDirectory = "postgres-collation";
        RuntimeDirectoryPreserve = true;
        TimeoutStartSec = cfg.gateSeconds + 120;
        # The script cancels the running statement; psql must not die first.
        KillMode = "mixed";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateNetwork = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
      };
    };

    # A second try for what was locked or lacked space, and after someone
    # removed duplicates. Bound to the server: it must not start one that
    # was stopped on purpose (a restore).
    systemd.timers.postgres-collation = {
      wantedBy = [ "postgresql.target" ];
      bindsTo = [ "postgresql.service" ];
      after = [ "postgresql.service" ];
      timerConfig = {
        OnActiveSec = "6h";
        OnUnitInactiveSec = "6h";
      };
    };

    hyper.textfileMetrics.postgres-collation = {
      directory = dir;
      keep = "postgres_collation_.*";
    };
  };
}
