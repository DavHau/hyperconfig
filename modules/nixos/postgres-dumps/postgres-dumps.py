"""Dump every database of this PostgreSQL for the backup (./default.nix).

Runs as postgres. Each database becomes <dir>/<name>/pg-dump (pg_dump's custom
format) and the roles <dir>/globals.sql. A new file replaces the last one only
after it was read back and is complete, so a failed dump leaves the last good
one in place; the others still run, then the exit status is 1.
"""

import argparse
import os
import shutil
import signal
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path

LIMIT = 30 * 60  # seconds per program, so one database can't use up the night


def folder(name):
    """A database's folder and label: any name is one safe word, without a dot."""
    return urllib.parse.quote(os.fsencode(name), safe="").replace(".", "%2E")


def conninfo(name):
    """Never the bare name: libpq reads one with "=" as connection settings."""
    quoted = name.replace("\\", "\\\\").replace("'", "\\'")
    return f"dbname='{quoted}'"


def run(*args):
    subprocess.run(args, check=True, timeout=LIMIT)


def psql(query):
    # Only the server's own functions, whatever others have put into `public`,
    # and names as the bytes they are.
    env = os.environ | {
        "PGOPTIONS": "-c search_path=pg_catalog",
        "PGCLIENTENCODING": "SQL_ASCII",
    }
    args = ["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-d", "postgres", "-c", query]
    done = subprocess.run(
        args, env=env, stdout=subprocess.PIPE, text=True, check=True, timeout=LIMIT
    )
    return done.stdout.strip()


def databases():
    # template0 takes no connections and template1 is PostgreSQL's own; any
    # other database that can't be dumped is an error, not skipped.
    rows = psql(
        "select oid, encode(textsend(datname::text), 'hex') from pg_database"
        " where datname not in ('template0', 'template1') order by 2"
    )
    pairs = [line.split("|") for line in rows.splitlines()]
    return {os.fsdecode(bytes.fromhex(name)): int(oid) for oid, name in pairs}


def replace(target, make, check=None):
    """make(new), check(new), then new takes target's place."""
    new = target.with_name(target.name + ".new")
    try:
        make(new)
        if check:
            check(new)
        os.replace(new, target)
    finally:
        new.unlink(missing_ok=True)


def room(root, need):
    free = shutil.disk_usage(root).free
    if free < need:
        raise RuntimeError(f"{free >> 20} MiB free, {need >> 20} MiB needed")


def dump(root, name, oid, reserve):
    size = psql(f"select pg_database_size(oid) from pg_database where oid = {oid}")
    if not size:
        print(f"{name!r}: dropped meanwhile")
        return
    # Nearly always far more than the dump: that is compressed, without indexes.
    room(root, int(size) + reserve)
    target = root / folder(name) / "pg-dump"
    target.parent.mkdir(mode=0o700, exist_ok=True)
    replace(
        target,
        lambda new: run(
            # A lock held for longer than this must not hold up the backup.
            *["pg_dump", "-Fc", "--lock-wait-timeout=600000"],
            *[f"--file={new}", f"--dbname={conninfo(name)}"],
        ),
        # Not only -l: that reads the table of contents, at the file's start,
        # and passes a dump cut off behind it.
        lambda new: run("pg_restore", "--file=/dev/null", str(new)),
    )
    print(f"{name!r}: {target.stat().st_size} bytes")


def dump_roles(root, reserve):
    def complete(new):
        # pg_dumpall ends with success also when its writes failed.
        if b"PostgreSQL database cluster dump complete" not in new.read_bytes()[-200:]:
            raise RuntimeError("pg_dumpall's file is cut off")

    room(root, reserve)
    replace(
        root / "globals.sql",
        lambda new: run("pg_dumpall", "--globals-only", f"--file={new}"),
        complete,
    )


def forget(root, folders, keep_days):
    """Remove dumps of databases dropped or excluded keep_days ago."""
    for d in root.iterdir():
        last = d / "pg-dump"
        if d.name in folders or d.is_symlink() or not last.is_file():
            continue
        # ctime: a dump just put back from an old archive counts as new.
        if time.time() - last.stat().st_ctime > keep_days * 86400:
            shutil.rmtree(d)
            print(f"{d.name}: not dumped for {keep_days} days, removed")


def write_metrics(path, root, folders):
    files = {f: root / f / "pg-dump" for f in folders}
    # Not a label folder() can return.
    files["(roles)"] = root / "globals.sql"
    metric = "postgres_dump_last_success_timestamp_seconds"
    lines = [f"# TYPE {metric} gauge\n"]
    for label, file in files.items():
        # 0: never dumped
        when = int(file.stat().st_mtime) if file.exists() else 0
        lines.append(f'{metric}{{database="{label}"}} {when}\n')

    def write(new):
        new.write_text("".join(lines))
        new.chmod(0o644)

    replace(path, write)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--dir", type=Path, required=True)
    p.add_argument("--metrics", type=Path, required=True)
    p.add_argument("--reserve-mib", type=int, required=True)
    p.add_argument("--keep-days", type=int, required=True)
    p.add_argument("--exclude", action="append", default=[])
    a = p.parse_args()
    # A stop (timeout, shutdown) still cleans up and writes the metrics.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    # What a power cut left.
    for left in [*a.dir.glob("*.new"), *a.dir.glob("*/pg-dump.new")]:
        left.unlink()

    failed = False
    folders = None
    try:
        found = databases()
        wanted = {n: oid for n, oid in found.items() if n not in a.exclude}
        folders = {folder(n) for n in wanted}
        for n in sorted(found.keys() - wanted.keys()):
            print(f"{n!r}: excluded (hyper.postgresDumps.exclude)")
        steps = [("the roles", lambda: dump_roles(a.dir, a.reserve_mib << 20))]
        for n, oid in wanted.items():
            steps.append(
                (repr(n), lambda n=n, oid=oid: dump(a.dir, n, oid, a.reserve_mib << 20))
            )
        for what, step in steps:
            try:
                step()
            except (OSError, RuntimeError, subprocess.SubprocessError) as e:
                print(f"{what}: FAILED, the last good dump stays: {e}", file=sys.stderr)
                failed = True
    finally:
        # A server that doesn't name its databases: the last metrics stay and
        # grow old. Without any, the roles' 0 makes the alert come.
        if folders is not None or not (a.metrics.exists() and a.metrics.stat().st_size):
            write_metrics(a.metrics, a.dir, folders or set())
    forget(a.dir, folders, a.keep_days)
    sys.exit(1 if failed else 0)


main()
