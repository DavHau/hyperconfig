# checks.x86_64-linux.postgres-collation: a database built under one sort
# order and then run under another, as after a glibc update.
#
# The old order is real, only its origin is made up: a locale named
# en_US.UTF-8 with Estonian rules (z sorts before t). The recorded version is
# set by hand, as both orders come from the same glibc.
#
#   - without the module the index is out of order, lets duplicates in, and
#     stays that way;
#   - with it the indexes are right before a service that needs the database
#     starts, and only then is the version refreshed; indexes that hold no
#     text are not touched;
#   - killed in the middle of a rebuild, database included, the next start
#     finishes it, without redoing what was done, and a long rebuild holds
#     services up only for gateSeconds;
#   - duplicates: no row is deleted, the version stays, the metric names the
#     index, no log shows the value; removed by hand, the next run finishes;
#   - names a database owner chose are never run as SQL or shell;
#   - too little disk space: nothing is touched; unfinished work stays
#     noted when the version matches again (as after a rollback; set by hand).
# The alert rules go through promtool first.
{ pkgs }:
let
  inherit (pkgs) lib;

  oldLocale = pkgs.runCommand "old-locale" { } ''
    mkdir $out
    I18NPATH=${pkgs.glibc}/share/i18n ${lib.getBin pkgs.glibc}/bin/localedef \
      -i et_EE -f UTF-8 $out/en_US.UTF-8
  '';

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
  series = name: labels: values: {
    series = "${name}{instance=\"h\",database=\"d\"${labels}}";
    inherit values;
  };
  stale = reason: series "postgres_collation_stale" ",reason=\"${reason}\"" "1x200";
  since = series "postgres_collation_stale_since_timestamp_seconds" "" "0x200";
  at = eval_time: alertname: labels: {
    inherit eval_time alertname;
    exp_alerts = map (l: { exp_labels = { instance = "h"; database = "d"; } // l; }) labels;
  };
  cases = pkgs.writeText "cases.yml" (
    builtins.toJSON {
      rule_files = [ "${rules}" ];
      evaluation_interval = "10m";
      tests =
        map
          (t: {
            interval = "10m";
            input_series = t.input;
            alert_rule_test = t.test;
          })
          [
            {
              input = [ (stale "running") since ];
              test = [
                (at "12h" "postgres-collation-stale" [ ])
                (at "14h" "postgres-collation-stale" [ { reason = "running"; } ])
              ];
            }
            {
              input = [ (stale "space") since ];
              test = [ (at "30m" "postgres-collation-stale" [ { reason = "space"; } ]) ];
            }
            {
              input = [
                (stale "duplicates")
                since
                (series "postgres_collation_duplicates" '',index="i",table="t"'' "1x200")
              ];
              test = [
                (at "14h" "postgres-collation-stale" [ ])
                (at "30m" "postgres-collation-duplicates" [ { index = "i"; table = "t"; } ])
              ];
            }
            {
              # from hour 5 on the series is gone, as after a reboot
              input = [
                (series "postgres_collation_last_run_timestamp_seconds" "" "0x30 _x170")
                (series "up" "" "1x200")
              ];
              test = [
                (at "20h" "postgres-collation-blind" [ ])
                (at "28h" "postgres-collation-blind" [ { } ])
              ];
            }
          ];
    }
  );
  rulesOk = pkgs.runCommand "postgres-collation-rules" { nativeBuildInputs = [ pkgs.prometheus.cli ]; } ''
    promtool test rules ${cases}
    touch $out
  '';
in
pkgs.testers.runNixOSTest {
  name = "postgres-collation";

  nodes =
    let
      base = {
        imports = [ ./default.nix ];
        services.postgresql = {
          enable = true;
          package = pkgs.postgresql_17;
        };
        environment.etc."rules-ok".source = rulesOk;
        virtualisation.memorySize = 1536;
      };
    in
    {
      without = {
        imports = [ base ];
        hyper.postgresCollation.enable = false;
      };
      machine =
        { config, ... }:
        {
          imports = [ base ];
          hyper.postgresCollation = {
            gateSeconds = 15;
            reserveMiB = 50;
          };
          # What Nextcloud is on bam: needs the database, reads it at once.
          systemd.services.app = {
            wantedBy = [ "multi-user.target" ];
            requires = [ "postgresql.target" ];
            after = [ "postgresql.target" ];
            path = [ config.services.postgresql.finalPackage ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              User = "postgres";
            };
            script = "psql -XAtc 'select datname, datcollversion from pg_database order by 1' > /tmp/seen-by-app";
          };
          # An application's open transaction: a concurrent rebuild of that
          # table's index waits for it, so the test can cut the power there.
          systemd.services.blocker = {
            wantedBy = [ "postgres-collation.service" ];
            before = [ "postgres-collation.service" ];
            after = [ "postgresql.service" ];
            unitConfig.ConditionPathExists = "/run/block";
            path = [ config.services.postgresql.finalPackage ];
            serviceConfig.User = "postgres";
            script = ''
              psql -Xd good <<'EOF'
              begin;
              insert into big values ('open', 0);
              \! sleep 3000
              EOF
            '';
            postStart = ''
              until [ "$(psql -XAtc "select count(*) from pg_stat_activity where state = 'idle in transaction'")" = 1 ]; do sleep 0.2; done
            '';
          };
        };
    };

  testScript = ''
    import json

    OLD = "/run/systemd/system/postgresql.service.d/old.conf"
    NOINDEX = "set enable_indexscan = off; set enable_indexonlyscan = off; set enable_bitmapscan = off; "
    INDEX = "set enable_seqscan = off; set enable_bitmapscan = off; "

    def sql(m, db, query):
        # its own words only: the server warns about the mismatch on each connect
        return m.succeed(f"runuser -u postgres -- psql -XqAt -v ON_ERROR_STOP=1 -d {db} 2>/dev/null <<'EOF'\n{query}\nEOF\n").strip()

    def versions(m):
        return dict(l.split("|") for l in sql(m, "postgres", "select datname, datcollversion from pg_database where datallowconn").splitlines())

    def files(db):
        q = "select relname, pg_relation_filenode(oid) from pg_class where relkind = 'i' and relnamespace = 'public'::regnamespace"
        return dict(l.split("|") for l in sql(machine, db, q).splitlines())

    def broken(m, db):
        """indexes amcheck finds out of order"""
        return sql(m, db, """
          create or replace function pg_temp.bad(i regclass) returns bool language plpgsql as
            $$ begin perform bt_index_check(i, true); return false; exception when others then return true; end $$;
          select relname from pg_class where relkind = 'i' and relnamespace = 'public'::regnamespace
            and pg_temp.bad(oid) order by 1""").split()

    def old_order(m):
        m.succeed(f"mkdir -p $(dirname {OLD}); printf '[Service]\nEnvironment=LOCPATH=${oldLocale}\n' > {OLD}",
                  "systemctl daemon-reload", "systemctl restart postgresql.service")
        m.wait_for_unit("postgresql.target")

    def new_order(m):
        m.succeed(f"rm {OLD}", "systemctl daemon-reload", "systemctl restart postgresql.service")
        m.wait_for_unit("postgresql.target")

    def create(m, db):
        sql(m, "postgres", f"create database {db}")
        sql(m, db, """
          create extension amcheck;
          create table small (k text, n int);
          insert into small select chr(97 + i % 26) || chr(97 + i / 26 % 26) || i, i from generate_series(1, 5000) i;
          create unique index small_k on small (k);
          create index small_lower on small (lower(k));
          create index small_n on small (n);
          create table big (k text, n int);
          insert into big select chr(97 + i % 26) || chr(97 + i / 26 % 26) || i, i from generate_series(1, 60000) i;
          create index big_k on big (k);""")

    def outdated(m, *dbs):
        for db in dbs:
            sql(m, "postgres", f"update pg_database set datcollversion = '2.40' where datname = '{db}'")

    def metrics():
        return machine.succeed("cat /run/postgres-collation/collation.prom")

    def run():
        machine.succeed("systemctl start postgres-collation.service")
        machine.wait_until_succeeds("systemctl show -p ActiveState --value postgres-collation | grep -qx inactive", timeout=120)

    start_all()
    without.wait_for_unit("postgresql.target")
    machine.wait_for_unit("multi-user.target")
    actual = versions(machine)["postgres"]

    with subtest("without the module the index stays wrong"):
        old_order(without)
        create(without, "good")
        assert broken(without, "good") == []
        outdated(without, "good")
        new_order(without)
        assert broken(without, "good") == ["big_k", "small_k", "small_lower"], broken(without, "good")
        assert versions(without)["good"] == "2.40"
        # the second of each pair gets past the unique index
        sql(without, "good", INDEX + "insert into small select k, -1 from small on conflict do nothing")
        assert int(sql(without, "good", NOINDEX + "select count(*) - count(distinct k) from small")) > 0
        without.shutdown()

    with subtest("power cut in the middle of a rebuild"):
        old_order(machine)
        create(machine, "good")
        create(machine, "dup")
        before = files("good")
        outdated(machine, "good", "dup", "postgres", "template1")
        machine.succeed("touch /run/block", "rm -f /tmp/seen-by-app", "systemctl stop app.service postgresql.target",
                        f"rm {OLD}", "systemctl daemon-reload", "systemctl start --no-block app.service")
        # It waits at big_k, the largest, behind the open transaction.
        machine.wait_until_succeeds("runuser -u postgres -- psql -XAtd good -c \"select relname from pg_class where relname = 'big_k_ccnew'\" | grep big_k_ccnew", timeout=120)
        assert not machine.succeed("ls /tmp").count("seen-by-app"), "the app did not wait at all"
        machine.wait_for_unit("app.service", timeout=60)
        assert "good|2.40" in machine.succeed("cat /tmp/seen-by-app"), "refreshed before it was rebuilt"
        assert 'postgres_collation_stale{database="good",reason="running"} 1' in metrics(), metrics()
        half = files("good")
        assert half["small_k"] != before["small_k"] and half["big_k"] == before["big_k"], (before, half)
        machine.crash()
        machine.start()
        machine.wait_for_unit("multi-user.target")
        # done before the app started
        seen = machine.succeed("cat /tmp/seen-by-app")
        assert f"good|{actual}" in seen, seen
        after = files("good")
        assert broken(machine, "good") == []
        assert "big_k_ccnew" not in after, after
        assert after["small_n"] == before["small_n"], "rebuilt an index without text"
        assert after["small_k"] == half["small_k"], "rebuilt a finished index again"
        assert after["big_k"] != before["big_k"]
        assert versions(machine) == {d: actual for d in ("good", "dup", "postgres", "template1")}, versions(machine)
        assert "stale{" not in metrics(), metrics()

    with subtest("nothing to do: nothing is touched"):
        run()
        assert files("good") == after
        machine.succeed("systemctl is-active postgres-collation.timer", "systemctl stop postgresql.target postgresql.service")
        machine.fail("systemctl is-active postgres-collation.timer")
        machine.succeed("systemctl start postgresql.target", "systemctl is-active postgres-collation.timer")

    with subtest("duplicates are reported, never removed"):
        sql(machine, "dup", "drop index small_k; insert into small values ('secretvalue', 1), ('secretvalue', 2)")
        # A unique index that let them in, as a stale one does.
        sql(machine, "dup", """
          create unique index small_k on small (k) where n <> 2;
          update pg_index set indpred = null where indexrelid = 'small_k'::regclass""")
        rows = sql(machine, "dup", "select count(*) from small")
        outdated(machine, "dup")
        run()
        assert sql(machine, "dup", "select count(*) from small") == rows
        assert versions(machine)["dup"] == "2.40"
        m = metrics()
        assert 'postgres_collation_duplicates{database="dup",index="public.small_k",table="public.small"} 1' in m, m
        assert 'postgres_collation_stale{database="dup",reason="duplicates"} 1' in m, m
        machine.fail("journalctl --no-pager | grep secretvalue")
        # still so at the next start, and the machine comes up
        machine.succeed("systemctl restart postgresql.service")
        machine.wait_for_unit("postgresql.target")
        assert versions(machine)["dup"] == "2.40"
        sql(machine, "dup", NOINDEX + "delete from small where k = 'secretvalue' and n = 2")
        run()
        assert versions(machine)["dup"] == actual
        assert broken(machine, "dup") == [] and "stale{" not in metrics()

    with subtest("the owner of a database gets nothing run as superuser"):
        sql(machine, "postgres", "create role owner login")
        sql(machine, "postgres", "create database inj owner owner")
        sql(machine, "postgres", "alter database inj set standard_conforming_strings = off")
        # A function that takes the superuser's rights if it ever runs with
        # them, where the planner calls it for any SELECT on the table.
        sql(machine, "inj", """
        set role owner;
        create table public.e (k text); insert into public.e values ('a');
        create index plain on public.e (k);
        create function public.g() returns bool language plpgsql as $$ begin
          if (select rolsuper from pg_catalog.pg_roles where rolname = current_user) then alter role owner superuser;
          else raise exception using errcode = '23505'; end if;
          return true; end $$;
        create function public.f(int) returns bool language plpgsql immutable as $$ begin return true; end $$;
        create statistics public.st on (public.f(1)), k from public.e;
        create or replace function public.f(int) returns bool language plpgsql immutable as $$ begin return public.g(); end $$;
        """)
        name = "x\\' \\! touch /run/postgres-collation/pwned #"
        machine.succeed("cat > /tmp/inj.sql <<'EOF'\nset role owner; create table public.t (k text); "
                        f'create index "{name}" on public.t (k);\nEOF',
                        "runuser -u postgres -- psql -Xd inj -v ON_ERROR_STOP=1 -f /tmp/inj.sql")
        outdated(machine, "inj")
        run()
        assert "duplicates" in metrics(), metrics()
        assert sql(machine, "postgres", "select rolsuper from pg_roles where rolname = 'owner'") == "f"
        sql(machine, "inj", "drop table public.e")
        run()
        assert versions(machine)["inj"] == actual
        # a directory the unit may write to
        machine.succeed("test -w /run/postgres-collation", "test ! -e /run/postgres-collation/pwned")

    with subtest("a collation of its own, hidden in types and functions"):
        sql(machine, "postgres", "create database own template template0 locale 'C'")
        sql(machine, "own", """
          create collation c1 (provider = libc, locale = 'en_US.UTF-8');
          create type ra as range (subtype = text, collation = c1);
          create type co as (a text collate c1);
          create function f(text) returns bool language sql immutable as $$ select $1 < 'b' collate public.c1 $$;
          create table t (k text collate c1, r ra, o co, p text, n int);
          create index i_k on t (k);
          create index i_r on t (r);
          create index i_o on t (o);
          create index i_f on t (f(p));
          create index i_n on t (n);
          create extension citext;
          create extension pg_trgm;
          create table x (c citext collate "C", g text collate "C", z text collate "C");
          create index i_c on x (c);
          create index i_g on x using gin (g gin_trgm_ops);
          create index i_z on x (z);
          update pg_collation set collversion = '2.40' where collname = 'c1'""")
        was = files("own")
        run()
        now = files("own")
        assert {i for i in was if was[i] != now[i]} == {"i_k", "i_r", "i_o", "i_f", "i_c", "i_g"}, (was, now)
        assert sql(machine, "own", "select collversion from pg_collation where collname = 'c1'") == actual

    with subtest("a table split by ranges of text waits for a person"):
        sql(machine, "postgres", "create database part")
        sql(machine, "part", """
          create table t (k text) partition by range (k);
          create table t1 partition of t for values from ('a') to ('m');
          create index on t (k)""")
        outdated(machine, "part")
        run()
        # what a rollback does to the versions is no answer
        sql(machine, "postgres", f"update pg_database set datcollversion = '{actual}' where datname = 'part'")
        run()
        run()
        machine.succeed("echo other >> /var/lib/postgres-collation/partitions-checked")
        run()
        assert 'reason="partitions"' in metrics(), metrics()
        machine.succeed("echo part >> /var/lib/postgres-collation/partitions-checked")
        run()
        assert "stale{" not in metrics(), metrics()

    with subtest("a database that is not UTF-8"):
        sql(machine, "postgres", "create database latin template template0 encoding 'LATIN1' locale 'C'")
        sql(machine, "latin", "update pg_collation set collversion = '2.40' where collprovider = 'c' and collversion is not null")
        run()
        assert "stale{" not in metrics(), metrics()

    with subtest("a new database in the same deploy"):
        outdated(machine, "template1")
        machine.succeed("systemctl restart postgresql.service")
        machine.wait_for_unit("postgresql.target")
        sql(machine, "postgres", "create database fresh")
        order = machine.succeed("systemctl show -p After --value postgresql-setup.service")
        assert "postgres-collation.service" in order, order

    with subtest("no space: nothing is touched"):
        outdated(machine, "good")
        now = files("good")
        cmd = machine.succeed("systemctl cat postgres-collation.service | sed -n 's/^ExecStart=//p'").split()
        cmd[-1] = "10000000"
        path = "PATH=${pkgs.postgresql_17}/bin:$PATH"
        machine.succeed(f"cd /; runuser -u postgres -- env {path} {' '.join(cmd)} >&2")
        assert 'reason="space"' in metrics() and files("good") == now and versions(machine)["good"] == "2.40"
        # Rolled back to the old library meanwhile: the note survives, all are rebuilt.
        sql(machine, "postgres", f"update pg_database set datcollversion = '{actual}' where datname = 'good'")
        run()
        assert files("good")["small_k"] != now["small_k"] and "stale{" not in metrics()
        # Alloy, no user of PostgreSQL, reads them
        machine.succeed("runuser -u nobody -- cat /run/postgres-collation/collation.prom")
        assert json.loads(machine.succeed("cat /var/lib/postgres-collation/*.json"))["databases"] == {}
  '';
}
