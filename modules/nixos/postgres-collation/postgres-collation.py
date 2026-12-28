"""Rebuild the indexes a new collation version made stale, then record that
version (header of ./default.nix). Never prints row contents: errors are shown
as their SQLSTATE only.

This runs as superuser in databases other users own, so it only reads the
catalogs and gives REINDEX, DROP INDEX and REFRESH. Never a SELECT on a user's
table: planning it can already run the owner's functions, as superuser.
(REINDEX runs them as the owner.)"""
import argparse
import json
import os
import re
import signal
import socket
import subprocess
import sys
import threading
import time

DEFAULT = "100"  # oid of pg_collation "default": the database's own collation
LEFTOVER = re.compile(r"_cc(new|old)[0-9]*$")

# Session settings. terse + panic: a duplicate key's DETAIL would put the
# key's value into the server's log. The connection check ends a rebuild
# whose client was killed.
SESSION = {
    # The owner of a database can set defaults for it. With this one off, a
    # name with a backslash could end a string early.
    "standard_conforming_strings": "on",
    "log_error_verbosity": "terse",
    "log_min_error_statement": "panic",
    # an index's function can put a value into its own message
    "log_min_messages": "panic",
    "client_min_messages": "error",
    "client_connection_check_interval": "10s",
    "lock_timeout": "10min",
    "default_transaction_read_only": "off",
    "statement_timeout": "0",
    "search_path": "",
}

# Types whose order never depends on a collation. An index is left alone only
# if all its keys are of these or have a collation that did not change. jsonb
# is not here: its btree order uses the database's collation.
PLAIN = """bool bytea char int2 int4 int8 oid float4 float8 numeric money uuid
date time timetz timestamp timestamptz interval inet cidr macaddr macaddr8 bit
varbit tsvector xid xid8 tid pg_lsn point box circle polygon path lseg line"""

DATABASES = """
select coalesce(json_agg(json_build_object('oid', oid::text, 'name', datname,
  'recorded', datcollversion, 'actual', pg_database_collation_actual_version(oid),
  'sql', format('alter database %I refresh collation version', datname))
  order by pg_database_size(oid)), '[]')
from pg_database where datallowconn
  and datconnlimit <> -2  -- left by an interrupted DROP DATABASE"""

COLLATIONS = """
select coalesce(json_agg(json_build_object('oid', c.oid::text,
  'recorded', collversion, 'actual', pg_collation_actual_version(c.oid),
  'sql', format('alter collation %I.%I refresh version', nspname, collname))), '[]')
from pg_collation c join pg_namespace n on n.oid = collnamespace
where collprovider <> 'd' and collversion is not null
  -- others can't be used here, nor refreshed
  and collencoding in (-1, pg_char_to_encoding(getdatabaseencoding()))"""

# :stale = array of collation oids
INDEXES = """
select coalesce(json_agg(x order by x.size), '[]') from (
  select c.oid::text as oid, format('%I.%I', n.nspname, c.relname) as name,
    format('%I.%I', tn.nspname, t.relname) as tab,
    i.indisexclusion as excl, i.indisvalid as valid,
    pg_relation_size(c.oid) as size, pg_relation_filenode(c.oid)::text as file,
    pg_tablespace_location(coalesce(nullif(c.reltablespace, 0),
      (select dattablespace from pg_database where datname = current_database()))) as dir
  from pg_index i
  join pg_class c on c.oid = i.indexrelid join pg_namespace n on n.oid = c.relnamespace
  join pg_class t on t.oid = i.indrelid join pg_namespace tn on tn.oid = t.relnamespace
  where c.relkind = 'i' and c.relpersistence <> 't'
    -- the catalogs' own indexes are all in collation "C"
    and n.nspname not in ('pg_catalog', 'pg_toast')
    and (exists (select 1 from generate_series(0, i.indnkeyatts - 1) k
                 where i.indcollation[k] = any (:stale))
      or exists (select 1 from pg_depend d
                 where d.classid = 'pg_class'::regclass and d.objid = c.oid
                   and d.refclassid = 'pg_collation'::regclass and d.refobjid = any (:stale))
      -- computed keys and types made of others hide what they compare by
      or i.indexprs is not null or i.indpred is not null
      or exists (select 1 from generate_series(0, i.indnkeyatts - 1) k
                 join pg_attribute a on a.attrelid = i.indrelid and a.attnum = i.indkey[k]
                 join pg_type ty on ty.oid = a.atttypid
                 where ty.typtype <> 'e' and not (ty.oid < 16384
                   and (ty.typname = any (string_to_array(:plain, ' '))
                     -- these compare by the index's collation, looked at above
                     or i.indcollation[k] <> 0 and ty.typname in ('text', 'varchar', 'bpchar', 'name'))))
      -- extensions (citext, pg_trgm) fold case by the database's collation,
      -- whatever the index's is
      or exists (select 1 from generate_series(0, i.indnkeyatts - 1) k
                 join pg_opclass o on o.oid = i.indclass[k]
                 where o.oid >= 16384))  -- not built in, whatever its schema
) x"""

LEFTOVERS = """
select coalesce(json_agg(format('%I.%I', n.nspname, c.relname)), '[]')
from pg_index i join pg_class c on c.oid = i.indexrelid
join pg_namespace n on n.oid = c.relnamespace
where not i.indisvalid and n.nspname <> 'pg_toast' and c.relname ~ '_cc(new|old)[0-9]*$'"""

# Rows of a table split by ranges of text may sit in the wrong partition: no
# index rebuild repairs that.
PARTITIONS = """
select count(*) from pg_partitioned_table p
where p.partstrat = 'r' and exists (select 1 from unnest(p.partcollation::oid[]) o
    where o = any (:stale))
  or p.partstrat = 'r' and p.partexprs is not null
  or p.partstrat = 'r' and exists (select 1 from unnest(p.partattrs::int2[]) k
    join pg_attribute a on a.attrelid = p.partrelid and a.attnum = k
    join pg_type ty on ty.oid = a.atttypid
    where ty.typtype <> 'e' and not (ty.oid < 16384
      and (ty.typname = any (string_to_array(:plain, ' '))
        or ty.typname in ('text', 'varchar', 'bpchar', 'name'))))"""


class Stopped(Exception):
    pass


class SqlError(Exception):
    def __init__(self, state):
        super().__init__(f"SQLSTATE {state}")
        self.state = state


class Psql:
    def __init__(self):
        self.proc = None
        self.stopped = False
        self.env = dict(os.environ, PGOPTIONS=" ".join(f"-c {k}={v}" for k, v in SESSION.items()),
                        PGAPPNAME="postgres-collation", PGCLIENTENCODING="UTF8")

    def stop(self, *_):
        # psql turns SIGINT into a cancel request, so the server stops too.
        self.stopped = True
        if self.proc and self.proc.poll() is None:
            self.proc.send_signal(signal.SIGINT)

    def __call__(self, db, sql, **variables):
        if self.stopped:
            raise Stopped
        cmd = ["psql", "-XqAt", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=sqlstate"]
        for k, v in variables.items():
            cmd += ["-v", f"{k}={v}"]
        # a name with = or a URI would be read as connection settings
        dsn = "dbname='" + db.replace("\\", "\\\\").replace("'", "\\'") + "'"
        self.proc = subprocess.Popen(cmd + ["-d", dsn], env=self.env, encoding="utf-8", errors="replace", stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if self.stopped:
            self.stop()
        out, err = self.proc.communicate(sql)
        if self.stopped:
            raise Stopped
        if self.proc.returncode:
            m = re.search(r"(?:ERROR|FATAL|PANIC): +([0-9A-Z]{5})\b", err)
            raise SqlError(m[1] if m else "unknown (no connection?)")
        return out.strip()


def log(msg):
    print(msg, flush=True)


def notify_ready():
    addr = os.environ.pop("NOTIFY_SOCKET", None)
    if addr:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s:
            s.connect("\0" + addr[1:] if addr[0] == "@" else addr)
            s.send(b"READY=1")


def replace(path, text):
    with open(path + ".tmp", "w") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.replace(path + ".tmp", path)
    fd = os.open(os.path.dirname(path), os.O_RDONLY)
    os.fsync(fd)
    os.close(fd)


class Job:
    def __init__(self, args):
        self.args = args
        self.psql = Psql()
        if int(self.psql("postgres", "show server_version_num")) >= 170000:
            self.psql.env["PGOPTIONS"] += " -c transaction_timeout=0"
        self.data_dir = self.psql("postgres", "show data_directory")
        sysid = self.psql("postgres", "select system_identifier from pg_control_system()")
        self.path = os.path.join(args.state, f"{sysid}.json")
        try:
            with open(self.path) as f:
                self.state = json.load(f)
        except FileNotFoundError:
            self.state = {"databases": {}, "versions": {}, "last_run": int(time.time())}

    def save(self):
        replace(self.path, json.dumps(self.state))
        self.metrics()

    def metrics(self):
        def label(v):
            return '"' + v.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'

        lines = []
        for e in self.state["databases"].values():
            db = f"database={label(e['name'])}"
            lines.append(f"postgres_collation_stale{{{db},reason={label(e['reason'])}}} 1")
            lines.append(f"postgres_collation_stale_since_timestamp_seconds{{{db}}} {e['since']}")
            for name, table in e["duplicates"].items():
                lines.append(f"postgres_collation_duplicates{{{db},index={label(name)},table={label(table)}}} 1")
        lines.append(f"postgres_collation_last_run_timestamp_seconds {self.state['last_run']}")
        for d in (self.args.state, self.args.metrics):
            replace(os.path.join(d, "collation.prom"), "\n".join(lines) + "\n")

    def run(self):
        databases = json.loads(self.psql("postgres", DATABASES))
        here = {d["oid"] for d in databases}
        for key in ("databases", "versions"):
            self.state[key] = {k: v for k, v in self.state[key].items() if k in here}
        # All are noted on disk before the first rebuild: while one is worked
        # on, applications already write to the others in the new order.
        self.partitions_checked()
        work = [(d, self.guard(d, self.look, d)) for d in databases]
        self.save()
        for d, found in work:
            if found:
                self.guard(d, self.repair, d, *found)
        self.state["last_run"] = int(time.time())
        self.save()

    def partitions_checked(self):
        """Whether rows are in the right partition only a person can tell; they
        say so by writing the database's name into this file (rules.nix). Not by refreshing the version: after
        a rollback that matches too."""
        path = os.path.join(self.args.state, "partitions-checked")
        if os.path.exists(path):
            try:
                with open(path, encoding="utf-8", errors="replace") as f:
                    names = set(f.read().splitlines())
            except OSError as e:
                log(f"partitions-checked: {type(e).__name__}, ignored")
                return
            for e in self.state["databases"].values():
                if e["reason"] == "partitions" and e["name"] in names:
                    e["checked"] = True
                    names.discard(e["name"])
            for name in names:
                log(f"partitions-checked: no database {name} waits for that")
            self.save()
            os.unlink(path)

    def guard(self, d, step, *args):
        """One broken database must not stop the others."""
        try:
            return step(*args)
        except Stopped:
            raise
        except Exception as e:  # its text can hold anything: only the class
            log(f"{d['name']}: {e if isinstance(e, SqlError) else type(e).__name__}")
            entry = self.state["databases"].get(d["oid"]) or self.entry(d, {})
            entry["reason"] = "error"
            return None

    def entry(self, d, collations):
        e = {"name": d["name"], "since": int(time.time()), "reason": "running",
             "collations": collations, "done": {}, "duplicates": {}, "checked": False}
        self.state["databases"][d["oid"]] = e
        return e

    def look(self, d):
        """Note what is stale in a database; None if nothing is."""
        collations = {c["oid"]: c for c in json.loads(self.psql(d["name"], COLLATIONS))}
        if d["actual"] is not None:
            # No version is recorded in databases that pg_upgrade brought from
            # PostgreSQL 14 or older, and PostgreSQL refuses to add one: keep it here.
            own = dict(d, recorded=d["recorded"] or self.state["versions"].get(d["oid"]))
            if d["recorded"] is None:
                own["sql"] = None
            collations[DEFAULT] = own
        stale = {o for o, c in collations.items() if c["recorded"] != c["actual"] and c["actual"]}

        # Unfinished work counts even if the versions match again: after a
        # rollback to the old library some indexes are in the new order.
        entry = self.state["databases"].get(d["oid"])
        if entry:
            stale |= entry["collations"].keys() & collations.keys()
        if not stale:
            self.state["databases"].pop(d["oid"], None)
            return None
        now = {o: collations[o]["actual"] for o in stale}
        if not entry:
            entry = self.entry(d, now)
        elif entry["collations"] != now:
            entry.update(collations=now, done={}, checked=False)
        entry["name"] = d["name"]
        return entry, {o: collations[o] for o in stale}

    def repair(self, d, entry, stale):
        db = d["name"]
        for v in sorted({f"{c['recorded']} -> {c['actual']}" for c in stale.values()}):
            log(f"{db}: collation version {v}")
        reasons = self.rebuild(db, entry, stale)
        if not entry["checked"] and self.sql(db, PARTITIONS, stale) != "0":
            log(f"{db}: a table is partitioned by ranges of text, its rows may be in the wrong partition")
            reasons.add("partitions")
        if reasons:
            entry["reason"] = next(r for r in ("duplicates", "partitions", "space", "locked", "error") if r in reasons)
            log(f"{db}: not finished ({', '.join(sorted(reasons))}), version left as it was")
            return
        # The database's own last; one call, ICU alone has 800 collations.
        self.psql(db, "".join(stale[o]["sql"] + ";\n" for o in sorted(stale, key=lambda o: o == DEFAULT)
                              if stale[o]["sql"]))
        if d["actual"] is not None:
            self.state["versions"][d["oid"]] = d["actual"]
        del self.state["databases"][d["oid"]]
        self.save()
        log(f"{db}: {len(entry['done'])} indexes rebuilt, version recorded")

    def sql(self, db, sql, stale):
        return self.psql(db, sql, stale=f"'{{{','.join(sorted(stale))}}}'::oid[]",
                         plain="'" + " ".join(PLAIN.split()) + "'")

    def rebuild(self, db, entry, stale):
        """Rebuild what is not done yet; the reasons why something is left."""
        failed = {}
        while True:
            for name in json.loads(self.psql(db, LEFTOVERS)):
                log(f"{db}: dropping {name}, left by an interrupted rebuild")
                try:
                    self.psql(db, f"drop index concurrently if exists {name}")
                except SqlError as e:
                    log(f"{db}: {name}: {e}")
            # Invalid ones answer no query; whoever repairs one rebuilds it.
            indexes = [i for i in json.loads(self.sql(db, INDEXES, stale)) if i["valid"]]
            names = {i["name"] for i in indexes}
            entry["done"] = {k: v for k, v in entry["done"].items() if k in names}
            entry["duplicates"] = {k: v for k, v in entry["duplicates"].items() if k in names}
            todo = [i for i in indexes
                    if entry["done"].get(i["name"]) != [i["oid"], i["file"]] and i["name"] not in failed]
            if not todo:
                return {r for n, r in failed.items() if n in names}
            for i in todo:
                reason = self.index(db, entry, i)
                if reason:
                    failed[i["name"]] = reason
                self.save()

    def index(self, db, entry, i):
        name = i["name"]
        # The copy, its sort files and its WAL.
        need = int(i["size"] * 3.2) + self.args.reserve_mib * 2**20
        for path in {self.data_dir, os.path.join(self.data_dir, "pg_wal"), i["dir"] or self.data_dir}:
            fs = os.statvfs(path)
            if fs.f_bavail * fs.f_frsize < need:
                log(f"{db}: {name} needs {need >> 20} MiB free, {path} has {fs.f_bavail * fs.f_frsize >> 20}")
                return "space"
        # PostgreSQL can't rebuild an exclusion constraint's index concurrently
        # (REINDEX DATABASE CONCURRENTLY skips it with a warning).
        # That locks the table, so it must not queue in front of others for long.
        sql = f"set lock_timeout = '5s'; reindex index {name}" if i["excl"] else f"reindex index concurrently {name}"
        try:
            self.psql(db, sql)
        except SqlError as e:
            if e.state in ("23505", "23P01"):
                entry["duplicates"][name] = i["tab"]
                log(f"{db}: unique index {name} on {i['tab']} can't be rebuilt, there are duplicates; "
                    "nothing deleted, someone has to choose the rows that stay")
                return "duplicates"
            log(f"{db}: {name}: {e}")
            return {"55P03": "locked", "53100": "space"}.get(e.state, "error")
        entry["duplicates"].pop(name, None)
        # A concurrent rebuild gives the index a new oid.
        entry["done"][name] = self.psql(
            db, "select oid::text, pg_relation_filenode(oid)::text from pg_class where oid = to_regclass(:'name')",
            name=name).split("|")
        return None


def keep_metrics(args):
    """After a reboot /run is empty: a run that fails early must not end an
    alert, and one that never succeeds must raise one."""
    shown, kept = (os.path.join(d, "collation.prom") for d in (args.metrics, args.state))
    if not os.path.exists(shown):
        text = f"postgres_collation_last_run_timestamp_seconds {int(time.time())}\n"
        if os.path.exists(kept):
            with open(kept) as f:
                text = f.read()
        replace(shown, text)
        replace(kept, text)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--state", required=True)
    p.add_argument("--metrics", required=True)
    p.add_argument("--reserve-mib", type=int, required=True)
    p.add_argument("--gate", type=float, default=0, help="seconds after which dependants may start anyway")
    args = p.parse_args()

    gate = threading.Timer(args.gate, lambda: (log("still rebuilding, letting dependants start"), notify_ready()))
    gate.daemon = True
    if args.gate:
        gate.start()
    try:
        keep_metrics(args)
        job = Job(args)
        signal.signal(signal.SIGTERM, job.psql.stop)
        if os.path.exists(os.path.join(job.data_dir, "standby.signal")):
            # a standby gets its indexes from the primary
            job.state["last_run"] = int(time.time())
            job.save()
        else:
            # true while a restore still replays its archive
            while job.psql("postgres", "select pg_is_in_recovery()") != "f":
                time.sleep(1)
            job.run()
    except Stopped:
        log("stopped, the next start goes on")
    except SqlError as e:
        sys.exit(f"cannot ask PostgreSQL: {e}")
    finally:
        gate.cancel()
        notify_ready()


if __name__ == "__main__":
    main()
