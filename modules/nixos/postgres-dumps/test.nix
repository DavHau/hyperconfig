# checks.x86_64-linux.postgres-dumps: every database reaches the borg archive.
#
#   - with clan-core's dumps alone (node `without`, as before this module) a
#     database nobody listed is in no archive;
#   - with the module: a database created later is in the next archive, and
#     what the archive holds restores, owner included, on an emptied server;
#     only the excluded one is missing; files are postgres' alone;
#   - a dump that fails, and one cut off behind its table of contents (which
#     `pg_restore -l` would pass): the unit fails (what fleet-unit-failed
#     watches), the last good dump stays, the other databases and the borg run
#     go on, the metric keeps the old time;
#   - a roles file cut off (pg_dumpall hides failed writes) is not taken;
#   - too little disk space: nothing is written;
#   - names a database's owner chose are never run as SQL, path or connection
#     settings, nor are functions somebody put into `public`;
#   - a server that doesn't answer: the unit fails, the metrics stay.
# The alert rule goes through promtool first.
{ pkgs, clan-core }:
let
  inherit (pkgs) lib;

  rules = pkgs.writeText "rules.yml" (
    builtins.toJSON {
      groups = [
        {
          name = "t";
          rules = map (r: {
            alert = r.uid;
            inherit (r) expr for;
          }) (import ./rules.nix);
        }
      ];
    }
  );
  series = database: values: {
    series = ''postgres_dump_last_success_timestamp_seconds{instance="h",database="${database}"}'';
    inherit values;
  };
  at = eval_time: databases: {
    inherit eval_time;
    alertname = "postgres-dump-stale";
    exp_alerts = map (database: { exp_labels = { instance = "h"; inherit database; }; }) databases;
  };
  cases = pkgs.writeText "cases.yml" (
    builtins.toJSON {
      rule_files = [ "${rules}" ];
      evaluation_interval = "10m";
      tests = [
        {
          interval = "10m";
          input_series = [
            (series "stale" "0x500")
            # 0 h, then 24 h, then 48 h: a dump every night
            (series "nightly" "0x143 86400x143 172800x212")
          ];
          alert_rule_test = [
            (at "49h" [ ])
            (at "52h" [ "stale" ])
          ];
        }
      ];
    }
  );
  rulesOk = pkgs.runCommand "postgres-dumps-rules" { nativeBuildInputs = [ pkgs.prometheus.cli ]; } ''
    promtool test rules ${cases}
    touch $out
  '';
in
pkgs.testers.runNixOSTest {
  name = "postgres-dumps";

  nodes =
    let
      base =
        { config, ... }:
        {
          imports = [
            "${clan-core}/nixosModules/clanCore/state.nix"
            "${clan-core}/nixosModules/clanCore/postgresql"
          ];
          options.clan.core.settings = lib.mkOption { type = lib.types.anything; };
          config = {
            services.postgresql.package = pkgs.postgresql_17;
            # what edi has for Grafana
            clan.core.postgresql = {
              enable = true;
              users.listed = { };
              databases.listed = {
                create.options = { OWNER = "listed"; };
                restore.stopOnRestore = [ "app.service" ];
              };
            };
            systemd.services.app = {
              serviceConfig.Type = "oneshot";
              serviceConfig.RemainAfterExit = true;
              script = "true";
            };
            # as clan's borgbackup service builds its job
            services.borgbackup.jobs.nas = {
              paths = lib.unique (lib.concatMap (s: s.folders) (lib.attrValues config.clan.core.state));
              repo = "/var/lib/repo";
              encryption.mode = "none";
              startAt = [ ];
            };
            systemd.services.borgbackup-job-nas.serviceConfig.ExecStartPre = [
              "+${pkgs.writeShellScript "pre-backup" (
                lib.concatMapStrings (
                  s:
                  lib.optionalString (s.preBackupCommand != null) ''
                    /run/current-system/sw/bin/${s.preBackupCommand} || exit 1
                  ''
                ) (lib.attrValues config.clan.core.state)
              )}"
            ];
            environment.systemPackages = [ pkgs.borgbackup ];
            environment.etc."rules-ok".source = rulesOk;
            virtualisation.memorySize = 1536;
          };
        };
    in
    {
      without.imports = [ base ];
      machine = {
        imports = [
          base
          ./default.nix
        ];
        hyper.postgresDumps = {
          exclude.big = "made up by this test, which can make it up again";
          reserveMiB = 50;
        };
      };
    };

  testScript = ''
    import shlex

    DIR = "/var/backup/postgres"
    ODD = "a/../b c'\"=;$(touch /tmp/pwned)"

    def sql(m, query, db="postgres"):
        return m.succeed(f"cd /; runuser -u postgres -- psql -XqAt -v ON_ERROR_STOP=1 -d {db} <<'EOF'\n{query}\nEOF\n").strip()

    def backup(m):
        m.succeed("systemctl start --wait borgbackup-job-nas.service")
        last = m.succeed("borg list --short --last 1 /var/lib/repo").strip()
        return last, m.succeed(f"borg list --short /var/lib/repo::{last}").splitlines()

    def times():
        out = machine.succeed("cat /var/lib/postgres-dumps/dumps.prom")
        return {l.split('"')[1]: int(l.split()[-1]) for l in out.splitlines() if "{" in l}

    def digest(name):
        return machine.succeed(f"sha256sum < {DIR}/{name}/pg-dump")

    start_all()
    for m in [without, machine]:
        m.wait_for_unit("postgresql.target")
        m.wait_for_unit("multi-user.target")
        sql(m, "create role late_owner login; create database late owner late_owner")
        sql(m, "create table t (x text); insert into t select 'row ' || g from generate_series(1, 20000) g; alter table t owner to late_owner", "late")
        sql(m, "create table t (x text); insert into t values ('kept')", "listed")

    with subtest("without the module a database nobody listed is in no archive"):
        _, files = backup(without)
        assert "var/backup/postgres/listed/pg-dump" in files, files
        assert not [f for f in files if "late" in f], files

    with subtest("every database is in the archive, the excluded one is not"):
        sql(machine, "create database big")
        archive, files = backup(machine)
        for name in ["listed", "late", "postgres"]:
            assert f"var/backup/postgres/{name}/pg-dump" in files, files
        assert "var/backup/postgres/globals.sql" in files, files
        assert not [f for f in files if "big" in f], files
        machine.fail(f"find {DIR} -type f ! -perm 0600 | grep .", f"runuser -u nobody -- ls {DIR}")
        assert set(times()) == {"(roles)", "listed", "late", "postgres"}, times()

    with subtest("a database created later is in the next one"):
        sql(machine, "create database later")
        archive, files = backup(machine)
        assert "var/backup/postgres/later/pg-dump" in files, files

    with subtest("the archive's dumps restore on an emptied server"):
        sql(machine, "drop database late; drop database listed")
        sql(machine, "drop role late_owner")
        machine.succeed(f"rm -rf {DIR}/* /tmp/r; mkdir /tmp/r; cd /tmp/r; borg extract /var/lib/repo::{archive}",
                        f"cp -a /tmp/r/var/backup/postgres/. {DIR}/")
        # the roles that exist already are errors here, as on any new server
        machine.succeed(f"cd /; runuser -u postgres -- psql -Xq -d postgres -f {DIR}/globals.sql")
        machine.succeed(f"cd /; runuser -u postgres -- pg_restore -d template1 -C -c --if-exists {DIR}/late/pg-dump")
        machine.succeed(f"cd /; runuser -u postgres -- pg_restore -d template1 -C -c --if-exists {DIR}/postgres/pg-dump")
        assert sql(machine, "select count(*), max(tableowner) from t, pg_tables where tablename = 't'", "late") == "20000|late_owner"
        # clan's own command for the database it lists
        machine.succeed("cd /; postgres-db-restore-command-listed")
        assert sql(machine, "select x from t", "listed") == "kept"

    with subtest("a failing dump alerts, keeps the last good one and stops nothing else"):
        backup(machine)
        good, old = digest("late"), times()
        sql(machine, "insert into t values ('new')", "listed")
        listed = digest("listed")
        # a table whose file is gone can't be read
        path = sql(machine, "checkpoint; select pg_relation_filepath('t')", "late")
        machine.succeed(f"mv /var/lib/postgresql/17/{path} /tmp/lost", "systemctl restart postgresql.service", "sleep 1")
        _, files = backup(machine)
        assert "var/backup/postgres/late/pg-dump" in files, files
        machine.succeed("systemctl is-failed postgres-dumps.service")
        assert digest("late") == good and digest("listed") != listed
        new = times()
        assert new["late"] == old["late"] and new["listed"] > old["listed"], (old, new)
        machine.fail(f"find {DIR} -name '*.new' | grep .")
        machine.succeed(f"mv /tmp/lost /var/lib/postgresql/17/{path}", "systemctl restart postgresql.service")
        machine.succeed("systemctl start postgres-dumps.service")

    with subtest("a dump cut off behind its table of contents is not taken"):
        good = digest("late")
        machine.succeed("mkdir -p /run/cut /run/systemd/system/postgres-dumps.service.d")
        machine.succeed("""cat > /run/cut/pg_dump <<'EOF'
    #!/bin/sh
    /run/current-system/sw/bin/pg_dump "$@" || exit
    for a; do case $a in --file=*) f=''${a#--file=} ;; esac; done
    /run/current-system/sw/bin/truncate -s -2000 "$f"
    /run/current-system/sw/bin/pg_restore -l "$f" > /dev/null && echo "table of contents reads"
    EOF
    chmod 755 /run/cut/pg_dump""")
        path = machine.succeed("systemctl show -P Environment postgres-dumps | tr ' ' '\\n' | sed -n 's/^PATH=//p'").strip()
        machine.succeed(f"printf '[Service]\\nEnvironment=PATH=/run/cut:{path}\\n' > /run/systemd/system/postgres-dumps.service.d/cut.conf", "systemctl daemon-reload")
        machine.fail("systemctl start postgres-dumps.service")
        machine.succeed("journalctl -u postgres-dumps | grep 'table of contents reads'")
        assert digest("late") == good
        machine.succeed("rm -r /run/systemd/system/postgres-dumps.service.d", "systemctl daemon-reload")

    with subtest("a cut-off roles file is not taken"):
        roles = machine.succeed(f"cat {DIR}/globals.sql")
        machine.succeed("mkdir -p /run/systemd/system/postgres-dumps.service.d")
        machine.succeed("""cat > /run/cut/pg_dumpall <<'EOF'
    #!/bin/sh
    /run/current-system/sw/bin/pg_dumpall "$@" || exit
    for a; do case $a in --file=*) f=''${a#--file=} ;; esac; done
    /run/current-system/sw/bin/truncate -s -200 "$f"
    EOF
    chmod 755 /run/cut/pg_dumpall; rm /run/cut/pg_dump""")
        machine.succeed(f"printf '[Service]\\nEnvironment=PATH=/run/cut:{path}\\n' > /run/systemd/system/postgres-dumps.service.d/cut.conf", "systemctl daemon-reload")
        machine.fail("systemctl start postgres-dumps.service")
        machine.succeed("journalctl -u postgres-dumps | grep 'file is cut off'")
        assert machine.succeed(f"cat {DIR}/globals.sql") == roles
        machine.succeed("rm -r /run/systemd/system/postgres-dumps.service.d", "systemctl daemon-reload")

    with subtest("no room: the old dump stays"):
        good = digest("late")
        machine.succeed("fallocate -l $(($(df --output=avail -B1 /var/backup | tail -1) - 30000000)) /var/fill")
        machine.fail("systemctl start postgres-dumps.service")
        machine.succeed("rm /var/fill", "journalctl -u postgres-dumps | grep 'MiB needed'")
        assert digest("late") == good
        assert machine.succeed(f"cat {DIR}/globals.sql") == roles

    with subtest("a hostile name is only a name"):
        sql(machine, "create database \"" + ODD.replace('"', '""') + "\"")
        machine.succeed("systemctl start postgres-dumps.service")
        found = machine.succeed(f"cd {DIR}; ls -d a%2F*/pg-dump")
        assert found.count("\n") == 1, found
        machine.succeed(f"runuser -u postgres -- pg_restore -l {DIR}/{shlex.quote(found.strip())} | grep pwned")
        machine.fail("test -e /tmp/pwned")

    with subtest("a name that is no UTF-8 is a database of its own"):
        sql(machine, "create database raw encoding 'SQL_ASCII' locale 'C' template template0")
        machine.succeed("cd /; printf 'create database \"late\\377\"' > /tmp/raw.sql; PGCLIENTENCODING=SQL_ASCII runuser -u postgres -- psql -Xq -v ON_ERROR_STOP=1 -d raw -f /tmp/raw.sql")
        machine.succeed("systemctl start postgres-dumps.service", f"test -s {DIR}/late%FF/pg-dump")
        assert {"late", "late%FF"} <= set(times()), times()

    with subtest("functions others put into public are not run"):
        sql(machine, "create function public.encode(bytea, text) returns text language sql as $$ select 'x' $$; create function public.textsend(text) returns bytea language plpgsql as $$ begin create role taken; return null; end $$")
        machine.succeed("systemctl start postgres-dumps.service")
        assert sql(machine, "select count(*) from pg_roles where rolname = 'taken'") == "0"

    with subtest("a server that doesn't answer: the unit fails, the metrics stay"):
        # an excluded one's old dump is no reason for an alert
        machine.succeed(f"mkdir -p {DIR}/big", f"cp {DIR}/late/pg-dump {DIR}/big/", f"chown -R postgres {DIR}/big")
        before = times()
        machine.succeed("systemctl stop postgresql.service")
        machine.fail("systemctl start postgres-dumps.service")
        assert times() == before, times()
        machine.succeed("systemctl start postgresql.target")

    with subtest("a dropped database's dump goes after 35 days, not before"):
        sql(machine, "drop database later")
        machine.succeed("systemctl start postgres-dumps.service", f"test -e {DIR}/later/pg-dump")
        assert "later" not in times()
        # just put back from an old archive: stays
        machine.succeed(f"touch -d '36 days ago' {DIR}/later/pg-dump", "systemctl start postgres-dumps.service", f"test -e {DIR}/later/pg-dump")
        machine.succeed("date -s '+36 days'", "systemctl start postgres-dumps.service")
        machine.fail(f"test -e {DIR}/later")
        machine.succeed(f"test -e {DIR}/late/pg-dump")
  '';
}
