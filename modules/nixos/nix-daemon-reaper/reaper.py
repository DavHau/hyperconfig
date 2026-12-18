# Reaps nix-daemon workers whose client is gone and writes worker/gc.lock metrics (./default.nix).
"""nix-daemon-reaper (./default.nix): reap nix-daemon per-connection
workers whose client is verifiably gone, and write metrics for Alloy.

A worker is any process in nix-daemon.service's cgroup but its main
process with `nix-daemon <client pid>` as argv (workers of an earlier
daemon instance outlive a daemon restart: NixOS' KillMode=process).
Its client is gone when the connection it accepted on the daemon socket
reports POLLHUP (both directions shut: the client end was released),
checked on a copy of the worker's fd (pidfd_getfd). Neither the client
pid in argv nor `ss` on the host works for clients in containers: the
pid is from another pid namespace, and an accepted unix socket lives in
the client's network namespace, so the host's sock_diag never lists it
(som 2026-12-19: 11 such workers, invisible to `ss`). Such a worker is killed only after it was seen
client-less for `--after` seconds on consecutive runs (state file keyed by
pid + start time, ages on the monotonic clock within one boot), through a pidfd, so a reused pid is never signalled:
SIGTERM, then SIGKILL after --grace s (a worker parked in nix's GC wait
ignores SIGTERM: it only sets the interrupt flag nothing checks there).

Metrics (textfile, one write via .tmp + rename):
  nix_daemon_workers                     workers now
  nix_daemon_workers_client_closed       of those, client gone (any age)
  nix_daemon_worker_client_closed_max_age_seconds
  nix_daemon_workers_reaped_total        counter, persisted in the state
  nix_gc_lock_waiters                    processes queued on gc.lock
  nix_gc_lock_held_by_gc_unit            1 while fast-nix-gc(-pressure).service
                                         holds it (a normal, bounded GC)
"""

import argparse
import ctypes
import json
import os
import re
import select
import signal
import socket
import subprocess
import sys
import time

DAEMON_SOCKET = "/nix/var/nix/daemon-socket/socket"
GC_LOCK = "/nix/var/nix/gc.lock"


def log(msg):
    print(msg, flush=True)


def main_pid(unit):
    out = subprocess.run(
        ["systemctl", "show", "-p", "MainPID", "--value", unit],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()
    return int(out or 0)


def cgroup_procs(unit):
    """Every process in the unit's cgroup tree: with nix's `use-cgroups`
    workers sit in a sub-cgroup (nix-daemon.service/nix-daemon), and a
    flat read would silently see none."""
    root = f"/sys/fs/cgroup/system.slice/{unit}"
    pids = []
    for d, _, files in os.walk(root):
        if "cgroup.procs" not in files:
            continue
        try:
            with open(os.path.join(d, "cgroup.procs")) as f:
                pids += [int(x) for x in f.read().split()]
        except OSError:
            continue
    return pids


def stat_fields(pid):
    """(ppid, starttime) from /proc/<pid>/stat, or None."""
    try:
        with open(f"/proc/{pid}/stat") as f:
            s = f.read()
    except OSError:
        return None
    rest = s[s.rindex(")") + 2 :].split()
    return int(rest[1]), int(rest[19])


def is_worker(pid):
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            argv = f.read().split(b"\0")
    except OSError:
        return False
    return (
        len(argv) >= 2
        and os.path.basename(argv[0]) == b"nix-daemon"
        and argv[1].isdigit()
    )


_libc = ctypes.CDLL(None, use_errno=True)
SYS_pidfd_getfd = 438


def pidfd_getfd(pidfd, fd):
    r = _libc.syscall(SYS_pidfd_getfd, pidfd, fd, 0)
    if r < 0:
        e = ctypes.get_errno()
        raise OSError(e, os.strerror(e))
    return r


def client_state(pid):
    """'closed' / 'open' / None (no daemon-socket connection found) for
    the connection a worker serves. Copies each socket fd of the worker
    (pidfd_getfd), keeps the one connected on the daemon socket and polls
    it: POLLHUP = the client released its end. Works for clients in any
    namespace (an accepted unix socket lives in the CLIENT's netns, so
    `ss` on the host does not list connections from containers)."""
    try:
        fds = os.listdir(f"/proc/{pid}/fd")
    except OSError:
        return None
    try:
        pidfd = os.pidfd_open(pid)
    except OSError:
        return None
    found = None
    try:
        for fd in fds:
            try:
                if not os.readlink(f"/proc/{pid}/fd/{fd}").startswith("socket:"):
                    continue
                mine = pidfd_getfd(pidfd, int(fd))
            except OSError:
                continue
            try:
                s = socket.socket(fileno=mine)
                try:
                    if s.family != socket.AF_UNIX or s.type != socket.SOCK_STREAM:
                        continue
                    if s.getsockopt(socket.SOL_SOCKET, socket.SO_ACCEPTCONN):
                        continue
                    if s.getsockname() != DAEMON_SOCKET:
                        continue
                    p = select.poll()
                    p.register(s.fileno(), select.POLLHUP | select.POLLRDHUP)
                    ev = p.poll(0)
                    closed = bool(ev) and bool(ev[0][1] & select.POLLHUP)
                    if found is not None:
                        return None  # more than one: not ours to judge
                    found = "closed" if closed else "open"
                finally:
                    # detach + close only our copy; never shutdown()
                    os.close(s.detach())
            except OSError:
                continue
    finally:
        os.close(pidfd)
    return found


def unit_of(pid):
    try:
        with open(f"/proc/{pid}/cgroup") as f:
            for line in f:
                if line.startswith("0::"):
                    return line.strip().rsplit("/", 1)[-1]
    except OSError:
        pass
    return None


def gc_lock(gc_units):
    """(waiters, held by a scheduled GC unit) for gc.lock, matched by
    device and inode in /proc/locks. A holder line carries the pid of
    the flock(2) taker (fast-nix-gc, nix); OFD locks show -1."""
    try:
        st = os.stat(GC_LOCK)
    except FileNotFoundError:
        return 0, False
    want = (os.major(st.st_dev), os.minor(st.st_dev), st.st_ino)
    waiters = 0
    by_gc_unit = False
    with open("/proc/locks") as f:
        for line in f:
            m = re.search(r"\s(-?\d+)\s+([0-9a-f]+):([0-9a-f]+):(\d+)\s", line)
            if not m:
                continue
            if (int(m.group(2), 16), int(m.group(3), 16), int(m.group(4))) != want:
                continue
            if "->" in line:
                waiters += 1
            elif unit_of(int(m.group(1))) in gc_units:
                by_gc_unit = True
    return waiters, by_gc_unit


def alive(pid, start):
    """Same process (start time) and not a zombie."""
    try:
        with open(f"/proc/{pid}/stat") as f:
            s = f.read()
    except OSError:
        return False
    rest = s[s.rindex(")") + 2 :].split()
    return rest[0] != "Z" and int(rest[19]) == start


def kill_all(victims, grace):
    """SIGTERM every victim, wait up to `grace` s once, SIGKILL the rest.
    Signals go through a pidfd opened after the start-time check, so a
    reused pid is never hit. Returns the pids that are gone."""
    fds = {}
    for pid, start in victims:
        try:
            pfd = os.pidfd_open(pid)
        except ProcessLookupError:
            continue
        if not alive(pid, start):
            os.close(pfd)
            continue
        fds[pid] = (pfd, start)
        try:
            signal.pidfd_send_signal(pfd, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.monotonic() + grace
    while time.monotonic() < deadline and any(alive(p, s) for p, (_, s) in fds.items()):
        time.sleep(0.2)
    for pid, (pfd, start) in fds.items():
        if alive(pid, start):
            try:
                signal.pidfd_send_signal(pfd, signal.SIGKILL)
            except ProcessLookupError:
                pass
    # SIGKILL lands once the task leaves an uninterruptible sleep: count
    # only what is really gone; the rest stays recorded for the next run
    deadline = time.monotonic() + 2
    while time.monotonic() < deadline and any(alive(p, s) for p, (_, s) in fds.items()):
        time.sleep(0.1)
    gone = []
    for pid, (pfd, start) in fds.items():
        if not alive(pid, start):
            gone.append(pid)
        else:
            log(f"worker {pid} still there after SIGKILL (uninterruptible?)")
        os.close(pfd)
    return gone


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--unit", default="nix-daemon.service")
    ap.add_argument("--after", type=int, default=900, help="seconds client-less before reaping")
    ap.add_argument("--grace", type=float, default=5.0)
    ap.add_argument("--state", default="/var/lib/nix-daemon-reaper/state.json")
    ap.add_argument("--prom", default=None, help="textfile to write")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--gc-unit", action="append", help="unit whose gc.lock hold is a normal GC (repeatable)")
    args = ap.parse_args()

    # Ages on the monotonic clock (system-wide, immune to NTP steps such
    # as cm-pi's at boot); it restarts at boot, so the first-seen times
    # only count within one boot_id.
    now = time.monotonic()
    with open("/proc/sys/kernel/random/boot_id") as f:
        boot_id = f.read().strip()
    try:
        with open(args.state) as f:
            state = json.load(f)
    except (FileNotFoundError, ValueError):
        state = {}
    seen = state.get("closed_since", {}) if state.get("boot_id") == boot_id else {}
    reaped_total = int(state.get("reaped_total", 0))

    mpid = main_pid(args.unit)
    workers = 0
    closed = 0
    max_age = 0.0
    new_seen = {}
    victims = []
    reaped = 0
    for pid in cgroup_procs(args.unit) if mpid else []:
        if pid == mpid or not is_worker(pid):
            continue
        sf = stat_fields(pid)
        if sf is None:
            continue
        workers += 1
        if client_state(pid) != "closed":
            continue
        closed += 1
        key = f"{pid}:{sf[1]}"
        since = float(seen.get(key, now))
        new_seen[key] = since
        age = now - since
        max_age = max(max_age, age)
        if age < args.after:
            continue
        if args.dry_run:
            log(f"would reap worker {pid}: client gone for {int(age)} s")
            continue
        victims.append((pid, sf[1], key, age))

    for pid in kill_all([(p, st) for p, st, _, _ in victims], args.grace):
        _, st, key, age = next(v for v in victims if v[0] == pid)
        new_seen.pop(key, None)
        reaped += 1
        log(f"reaped worker {pid}: client gone for {int(age)} s")
    reaped_total += reaped
    os.makedirs(os.path.dirname(args.state), exist_ok=True)
    tmp = args.state + ".tmp"
    with open(tmp, "w") as f:
        json.dump({"boot_id": boot_id, "closed_since": new_seen, "reaped_total": reaped_total}, f)
    os.replace(tmp, args.state)

    waiters, by_gc_unit = gc_lock(args.gc_unit or ["fast-nix-gc.service", "fast-nix-gc-pressure.service"])
    log(f"workers={workers} client_closed={closed} reaped={reaped} reaped_total={reaped_total} gc_lock_waiters={waiters} gc_lock_held_by_gc_unit={int(by_gc_unit)}")
    if args.prom:
        lines = [
            "# TYPE nix_daemon_workers gauge",
            f"nix_daemon_workers {workers}",
            "# TYPE nix_daemon_workers_client_closed gauge",
            f"nix_daemon_workers_client_closed {closed}",
            "# TYPE nix_daemon_worker_client_closed_max_age_seconds gauge",
            f"nix_daemon_worker_client_closed_max_age_seconds {int(max_age)}",
            "# TYPE nix_daemon_workers_reaped_total counter",
            f"nix_daemon_workers_reaped_total {reaped_total}",
            "# TYPE nix_gc_lock_waiters gauge",
            f"nix_gc_lock_waiters {waiters}",
            "# TYPE nix_gc_lock_held_by_gc_unit gauge",
            f"nix_gc_lock_held_by_gc_unit {int(by_gc_unit)}",
        ]
        tmp = args.prom + ".tmp"
        with open(tmp, "w") as f:
            f.write("\n".join(lines) + "\n")
        os.replace(tmp, args.prom)
    return 0


if __name__ == "__main__":
    sys.exit(main())
