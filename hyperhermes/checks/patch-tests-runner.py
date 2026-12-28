"""pytest for ./patch-tests.nix: the given test files against the installed, patched hermes.

Must be started under the file name `pytest`: hermes refuses to open the user's real state.db in a
process below a test run, and knows one by that name (persistence/sqlite/_state/guard.py), also where a
test gives its child a fresh environment.

PATCH_TESTS_SHARDS=<n> splits the files over n processes, NIX_BUILD_CORES of them at once. n is fixed per
check, not taken from the machine: which files share a process decides whether one trips over another's
leftovers, so it must be the same everywhere. A file added or removed shifts the split: a failure that comes
or goes with that is such a leftover. Any failing process fails the check.
"""

import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path


def split_args(args):
    """The options, and every test file once, though a directory and a file in it may both be named."""
    if "-p" in args:
        sys.exit("write -p <plugin> as -p<plugin>: a separate value would be taken for a test file")
    files = {}
    for arg in args:
        if not arg.startswith("-"):
            path = Path(arg)
            if not path.exists():
                sys.exit(f"no such test: {arg}")
            found = sorted(map(str, path.rglob("test_*.py"))) if path.is_dir() else [arg]
            if not found:
                sys.exit(f"no tests in {arg}")
            files.update(dict.fromkeys(found))
    if not files:
        sys.exit("no tests named")  # pytest without a file would run all of tests/
    return [a for a in args if a.startswith("-")], list(files)


def run_shards(count, options, files):
    names = sorted(files)
    count = min(count, len(names))
    base = Path(os.environ["TMPDIR"])

    def run(n):
        # Short names: tests put unix sockets below TMPDIR.
        home, tmp = base / f"s{n}h", base / f"s{n}"
        home.mkdir(exist_ok=True)
        tmp.mkdir(exist_ok=True)
        env = {**os.environ, "PATCH_TESTS_SHARDS": "1", "HOME": str(home), "TMPDIR": str(tmp)}
        print(f"== process {n + 1} of {count} starts: {' '.join(names[n::count])}", flush=True)  # for one that hangs
        done = subprocess.run([sys.executable, __file__, *options, *names[n::count]], env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
        print(f"== process {n + 1} of {count}, {len(names[n::count])} files, exit {done.returncode}\n{done.stdout}", flush=True)
        return done.returncode

    workers = int(os.environ.get("NIX_BUILD_CORES") or 0) or os.cpu_count()
    with ThreadPoolExecutor(workers) as pool:
        codes = list(pool.map(run, range(count)))
    print(f"{len(names)} files in {count} processes, exits {codes}")
    return int(any(codes))


def run_here(args):
    import pytest

    return pytest.main(args)


def prepare():
    import agent.vault_store as vault_store
    import persistence.core.io_guard as io_guard

    # These tests use the file vault, as on a host without a broker.
    vault_store.BROKER_DIR = "/nonexistent/hermes-vault"
    # The package is installed elsewhere than this tests/ tree: name the tree's files as upstream's
    # lock guard lists them (tests/...).
    roots = (*io_guard._root_prefixes(), os.getcwd() + os.sep)
    io_guard._root_prefixes = lambda: roots
    # The wheel leaves that list out.
    with open(os.environ["PATCH_TESTS_IO_ALLOWLIST"], encoding="utf-8") as f:
        known = frozenset(line for line in map(str.strip, f) if line and not line.startswith("#"))
    io_guard.allowlist = lambda: known


SHARDS = int(os.environ.get("PATCH_TESTS_SHARDS") or 1)
# A test's multiprocessing "spawn" child imports this file again: it needs the preparation, but must
# not run the suite.
if __name__ != "__main__":
    prepare()
elif SHARDS > 1:
    sys.exit(run_shards(SHARDS, *split_args(sys.argv[1:])))
else:
    options, files = split_args(sys.argv[1:])
    prepare()
    sys.exit(run_here([*options, *files]))
