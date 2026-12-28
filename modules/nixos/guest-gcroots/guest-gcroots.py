"""guest-gcroots: honour the GC roots that containers register with this host's nix-daemon.

  guest-gcroots register                   (guest-gcroots.service, what a GC waits for)
  guest-gcroots account                    (guest-gcroots-account.service, the limits)
  guest-gcroots changed                    (guest-gcroots-again.service: were links registered since?)
  guest-gcroots list [CONTAINER]
  guest-gcroots forget CONTAINER PATH|--all

What it does and why: ./default.nix. Everything below a container's directories is written by an
untrusted guest: it is only ever reached through read_link(), which follows no link, and the only
thing taken from it is the name of a store path.
"""

import copy
import ctypes
import errno
import fcntl
import glob
import hashlib
import heapq
import itertools
import json
import os
import re
import signal
import socket
import sqlite3
import stat
import subprocess
import sys
import time
import traceback

# exactly a store path, as nix's own root links have it
STORE_PATH = re.compile(r"/nix/store/[0-9a-df-np-sv-z]{32}-[0-9A-Za-z+._?=-]{1,211}")
GENERATION = re.compile(r"(.+)-[0-9]+-link", re.S)
DAY = 86400
ORDER = {"pin": 0, "profile": 1, "own": 2, "link": 3}
# The guest's own gcroots directory, which the GCs don't see (../fast-nix-gc): its links to store
# paths are copied like registered ones, kind "own".
OWN, OWN_ENTRIES, OWN_DEPTH = "/nix/var/nix/gcroots", 10_000, 20
# the store path a link there leads into, as the GC reads it
OWN_TOP = re.compile(STORE_PATH.pattern + r"(?=/|\Z)")
# what one container may cost per run: database rows read, refused links shown
MAX_ROWS, SMALL_ROWS = 2_000_000, 30_000  # Budget, about 1 s per million (cold cache, busy disk: a minute)
MAX_REFUSED = 50
# registrations held in memory at once (more are read all the same), bytes of a path
MAX_ENTRIES, MAX_PATH = 100_000, 1024
RESCAN = 5  # seconds
UNCOUNTED, UNREAD = "kept, not counted yet", "could not be read"
# Not a guest's build links: its system's own (/etc/static is that whole system), rooted by its
# profile already. Another container could register them to use up this one's share.
SYSTEM_DIRS = (b"/nix/", b"/etc/", b"/bin/", b"/lib/", b"/lib64/", b"/sbin/", b"/usr/", b"/run/", b"/dev/", b"/proc/", b"/sys/")

SYS_OPENAT2 = 437  # the same number on every architecture
RESOLVE_NO_XDEV, RESOLVE_NO_MAGICLINKS, RESOLVE_NO_SYMLINKS, RESOLVE_BENEATH = 1, 2, 4, 8
libc = ctypes.CDLL(None, use_errno=True)


class OpenHow(ctypes.Structure):
    _fields_ = [("flags", ctypes.c_uint64), ("mode", ctypes.c_uint64), ("resolve", ctypes.c_uint64)]


class Progress:
    """Tells systemd that work goes on, so that TimeoutStartSec only ends a run that is stuck."""

    def __init__(self, seconds):
        self.seconds, self.told, self.address = seconds, 0, os.environ.get("NOTIFY_SOCKET")

    def __call__(self):
        now = time.monotonic()
        if not self.address or now - self.told < 1:
            return
        self.told = now
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM | socket.SOCK_CLOEXEC) as s:
            try:
                s.sendto(b"EXTEND_TIMEOUT_USEC=%d" % (self.seconds * 1_000_000), self.address)
            except OSError as e:
                print(f"notify: {e}", file=sys.stderr)  # the next one may get through


class Refused(Exception):
    pass


class Unavailable(Exception):
    """The container's directory is not there now (dataset not mounted, never started)."""


def read_link(dirfd, rel):
    """The target of the symlink `rel` below dirfd; None if there is no such symlink.

    The kernel resolves it in one step: no symlink on the way, not above dirfd, not into another
    mount. O_PATH opens nothing (no FIFO or device), and the link is read through the descriptor,
    so a guest swapping files meanwhile changes nothing but the name we get.
    """
    how = OpenHow(
        os.O_PATH | os.O_NOFOLLOW | os.O_CLOEXEC,
        0,
        RESOLVE_NO_XDEV | RESOLVE_NO_MAGICLINKS | RESOLVE_NO_SYMLINKS | RESOLVE_BENEATH,
    )
    for _ in range(20):
        fd = libc.syscall(SYS_OPENAT2, dirfd, os.fsencode(rel), ctypes.byref(how), ctypes.sizeof(how))
        e = ctypes.get_errno() if fd < 0 else 0
        if e not in (errno.EAGAIN, errno.EINTR):  # a rename anywhere meanwhile, for a path with ..
            break
    if fd < 0:
        if e in (errno.ENOENT, errno.ENOTDIR, errno.ENAMETOOLONG):
            return None
        if e in (errno.ELOOP, errno.EXDEV):
            raise Refused("below a symlink or another mount")
        if e in (errno.ENOSYS, errno.EINVAL, errno.E2BIG, errno.EPERM):
            sys.exit(f"openat2: {os.strerror(e)} (a seccomp filter?); the links stay as they were")
        raise OSError(e, os.strerror(e), rel)
    try:
        if not stat.S_ISLNK(os.fstat(fd).st_mode):
            return None
        return os.readlink("", dir_fd=fd)
    finally:
        os.close(fd)


class Container:
    def __init__(self, name, conf, mounted):
        self.name, self.conf = name, conf
        # longest guest prefix first, as mounts cover each other
        self.own = conf.get("own")
        mounts = conf["mounts"] + ([{"guest": OWN, "host": self.own}] if self.own else [])
        self.mounts = sorted(mounts, key=lambda m: -len(m["guest"]))
        self.mounted = mounted  # {host directory: when it was last a mount point}
        self.fds = {}
        self.doubtful = set()  # host directories that say nothing about links that are missing
        self.trouble = False  # something could not be read: a link may be missing

    def locate(self, path):
        for m in self.mounts:
            prefix = m["guest"].rstrip("/") + "/"
            if path.startswith(prefix) and len(path) > len(prefix):
                return m["host"], path[len(prefix):]
        return None, None

    def open(self, host):
        """None if the directory is missing. (The guest's own gcroots is never doubtful: it is this
        host's.) Doubtful if it is empty, or was a mount point within
        the last week and is none now: a dataset that isn't mounted says nothing about its links."""
        try:
            fd = os.open(host, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        except (FileNotFoundError, NotADirectoryError):
            print(f"{self.name}: no directory {host}, its links stay as they are", file=sys.stderr)
            return None
        try:
            usable = host == self.own or self.usable(host, fd)
        except BaseException:
            os.close(fd)
            raise
        if not usable:
            print(f"{self.name}: {host} is empty or not mounted, its links stay as they are", file=sys.stderr)
            self.doubtful.add(host)
        return fd

    def usable(self, host, fd):
        now = time.time()
        if os.fstat(fd).st_dev != os.stat(os.path.dirname(host)).st_dev:
            self.mounted[host] = now
            return True
        with os.scandir(fd) as entries:  # one entry at most: the guest decides how many there are
            empty = next(entries, None) is None
        return not empty and abs(now - self.mounted.get(host, 0)) >= 7 * DAY

    def read(self, path, new=False):
        """`new`: a link just registered, which counts wherever it is found."""
        if not self.mounts:
            raise Unavailable("not in this host's configuration")
        host, rel = self.locate(path)
        if host is None:
            if not self.conf["mounts"]:
                raise Unavailable("not in this host's configuration")
            return None
        if host == self.own and not os.path.isdir(host):
            return None  # removed on this host, with its links
        if host not in self.fds:
            try:
                self.fds[host] = self.open(host)
            except OSError as e:
                print(f"{self.name}: {host}: {e.strerror}", file=sys.stderr)
                self.trouble = True
                self.fds[host] = None
        if self.fds[host] is None or (host in self.doubtful and not new):
            raise Unavailable(host)
        target = read_link(self.fds[host], rel)
        m = OWN_TOP.match(target) if target and host == self.own else None
        return m[0] if m else target

    def close(self):
        for fd in self.fds.values():
            if fd is not None:
                os.close(fd)

    def own_links(self, progress):
        """[(ctime, guest path, store path)] of the links to store paths in the guest's own gcroots; follows nothing."""
        found, seen = [], 0

        def walk(fd, path, depth):
            nonlocal seen
            with os.scandir(fd) as entries:
                names = [e.name for e in itertools.islice(entries, max(0, OWN_ENTRIES - seen))]
            seen += len(names)
            for name in names:
                progress()
                try:
                    st = os.stat(name, dir_fd=fd, follow_symlinks=False)
                    if stat.S_ISLNK(st.st_mode):
                        if m := OWN_TOP.match(os.readlink(name, dir_fd=fd)):
                            found.append((st.st_ctime, f"{path}/{name}", m[0]))
                    elif stat.S_ISDIR(st.st_mode) and depth < OWN_DEPTH:
                        sub = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fd)
                        try:
                            walk(sub, f"{path}/{name}", depth + 1)
                        finally:
                            os.close(sub)
                except (FileNotFoundError, NotADirectoryError):
                    continue  # gone or swapped meanwhile
                except OSError as e:
                    if e.errno not in (errno.ELOOP, errno.EINVAL):  # swapped
                        raise

        try:
            fd = os.open(self.own, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        except FileNotFoundError:
            return []  # never started
        try:
            walk(fd, OWN, 0)
        finally:
            os.close(fd)
        return sorted(found, reverse=True)

    def is_doubtful(self, path):
        return self.locate(path)[0] in self.doubtful

    def kind(self, path, new=False):
        """pin: in a directory called gcroots; profile: the active generation of one; else link."""
        directory, base = os.path.split(path)
        if path.startswith(OWN + "/"):
            return "own"
        if os.path.basename(directory) == "gcroots":
            return "pin"
        m = GENERATION.fullmatch(base)
        if m and m[1] not in (".", ".."):
            try:
                if self.read(os.path.join(directory, m[1]), new) in (base, path):
                    return "profile"
            except Refused:
                pass
        return "link"


class TooBig(Exception):
    pass


class TooManyRows(Exception):
    pass


class Store:
    """Nix's database, read-only. Not the nix commands: those fail as a whole for one odd path."""

    def __init__(self, conf):
        self.edges = ["select v.id, v.narSize from Refs r join ValidPaths v on v.id = r.reference where r.referrer = ?"]
        # What else a live path keeps, as the GC has it (keep-outputs, off everywhere here, without
        # the outputs only a BuildTraceV3 or deriver column names).
        if conf["keepDerivations"]:
            self.edges.append("select d.id, d.narSize from ValidPaths v join ValidPaths d on d.path = v.deriver where v.id = ?")
        if conf["keepOutputs"]:
            self.edges.append("select o.id, o.narSize from DerivationOutputs x join ValidPaths o on o.path = x.path where x.drv = ?")
        try:
            self.connect()
        except sqlite3.OperationalError:
            # A GC removed the WAL files, which a reader can't create; the daemon does.
            subprocess.run(["nix-store", "--check-validity", os.path.realpath("/run/current-system")],
                           env={**os.environ, "NIX_REMOTE": "daemon"}, timeout=60)
            self.connect()

    def connect(self):
        self.db = sqlite3.connect("file:/nix/var/nix/db/db.sqlite?mode=ro", uri=True, timeout=60)
        self.db.execute("select 1 from ValidPaths limit 1").fetchone()

    def find(self, path):
        return self.db.execute("select id, narSize from ValidPaths where path = ?", (path,)).fetchone()

    def closure(self, node, without, limit, budget=None):
        """({ids}, bytes) of what keeping `node` keeps beyond `without`; TooBig past the limit,
        TooManyRows past what the budget allows."""
        if node[0] in without:
            return set(), 0
        cap = budget.cap() if budget else float("inf")
        seen, todo, size, rows, kept = {node[0]}, [node[0]], node[1] or 0, 0, False
        try:
            while todo:
                if size > limit:
                    raise TooBig
                i = todo.pop()
                for sql in self.edges:
                    for child, nar in self.db.execute(sql, (i,)):
                        rows += 1
                        if rows > cap:
                            raise TooManyRows
                        if child not in seen and child not in without:
                            seen.add(child)
                            todo.append(child)
                            size += nar or 0
            if size > limit:
                raise TooBig
            kept = True
            return seen, size
        finally:
            if budget:
                budget.charge(rows, kept)


class Budget:
    """Database rows one container may cost, in each of the two loops (choose(), count()): at most 2.5 * MAX_ROWS.
    Refused links have their own share. Once either is used up, a reserve is left for small links,
    the smaller the less of it is left, so big ones can't push the rest out."""

    def __init__(self):
        self.kept, self.refused, self.small = MAX_ROWS, MAX_ROWS // 2, MAX_ROWS // 2

    def cap(self):
        big = min(self.kept, self.refused)
        return big if big >= SMALL_ROWS else min(SMALL_ROWS, self.small // 16)

    def charge(self, rows, kept):
        if min(self.kept, self.refused) < SMALL_ROWS:
            self.small -= rows
        elif kept:
            self.kept -= rows
        else:
            self.refused -= rows


def write_file(path, data):
    tmp = path + ".new"
    with open(tmp, "w") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def version(directory):
    """Its mtime, to tell whether it changed since; None (never equal) while that is so fresh that
    another change could get the same one: the kernel stamps by its tick, 10 ms at most."""
    t = os.stat(directory).st_mtime_ns
    return None if abs(time.time_ns() - t) < 20_000_000 else t


def link_name(path):
    return hashlib.sha256(os.fsencode(path)).hexdigest()[:32]


def spare_names(n):
    """Of what the root `n` named before, while a run is not through; one for each of four runs in
    a row that were stopped."""
    return [f"{n}-was{i}" for i in range(4)]


def rank(r):
    """What is kept first. By registration too: a running container's profiles all have age 0."""
    # own links by when they were made alone: one whose record was pruned comes back with age 0
    age = 0 if r.get("kind") == "own" else r["age"]
    return ORDER[r.get("kind", "link")], not r.get("used"), age, -r["registered"]


class Roots:
    def __init__(self, conf):
        self.conf = conf
        self.state_file = os.path.join(conf["stateDir"], "state.json")
        self.lock = open(os.path.join(conf["stateDir"], "lock"), "w")
        fcntl.flock(self.lock, fcntl.LOCK_EX)
        # containers: {name: {guest path: record}}, a record being
        #   registered  mtime of the daemon's entry (changes when registered again)
        #   age         seconds since, counted from run to run: a clock that jumps ages nothing
        #   store, kind, status, bytes; forgotten: the `registered` it was forgotten at
        #   second      mtime of the entry its second root is from (take_up_in()); ignore: the
        #               `second` it was forgotten at
        #   kept        account()'s verdict on this `store` and `registered`; missing: not counted
        #               yet, and rooted until it is
        self.state = {}
        try:
            with open(self.state_file) as f:
                self.state = json.load(f)
            try:
                for name, links in self.state.pop("own", {}).items():
                    self.state.setdefault("containers", {}).setdefault(name, {}).update(links)
            except (AttributeError, TypeError, ValueError):
                raise ValueError from None
            if not self.sound():
                raise ValueError
        except FileNotFoundError:
            self.state["lost"] = 0
        except ValueError:
            # Not "no roots": the links it knew count as unknown now and stay a while (unlink()).
            print("state.json is damaged, starting anew", file=sys.stderr)
            os.replace(self.state_file, self.state_file + ".damaged")
            self.state = {}
            self.state["lost"] = 0
        self.records = self.state.setdefault("containers", {})
        self.chosen = {}  # {container: the paths take_up_own() chose}
        self.spares = {}  # {container: number of its spare roots}, once root() needs it
        # {container: records of kind own}, which don't count in take_up_in()
        self.owns = {n: sum(x.get("kind") == "own" for x in r.values()) for n, r in self.records.items()}
        # {container: {name of a root: what it should name, by the records}}; not of a link that could
        # not be read: a root it may have goes like any without a record
        self.known = {n: {link_name(p): x["store"] for p, x in r.items() if x.get("store")}
                      for n, r in self.records.items()}
        fs = os.statvfs("/nix/store")
        self.tight = fs.f_bavail * fs.f_frsize < conf["tightBytes"]

    def sound(self):
        """One odd record would fail every run, and with it hold up the GC."""
        def number(x):
            return type(x) in (int, float)

        s = self.state
        return isinstance(s, dict) and number(s.get("last", 0)) and number(s.get("lost", 0)) \
            and isinstance(s.get("mounted", {}), dict) and all(map(number, s.get("mounted", {}).values())) \
            and isinstance(s.get("containers", {}), dict) \
            and all(isinstance(c, dict) and all(
                isinstance(r, dict) and number(r.get("registered")) and number(r.get("age"))
                and isinstance(r.get("store"), (str, type(None))) and r.get("kind", "link") in list(ORDER)
                for r in c.values()) for c in s.get("containers", {}).values())

    def save(self):
        def part(own):
            return {n: {p: r for p, r in links.items() if (r.get("kind") == "own") == own}
                    for n, links in self.state.get("containers", {}).items()}

        write_file(self.state_file, json.dumps({**self.state, "containers": part(False), "own": part(True)}, indent=1))

    def conf_of(self, name):
        """A container no longer configured has no mounts: its links stay until they expire."""
        c = self.conf["containers"].get(name) or {**self.conf["default"], "mounts": [], "statusFile": None}
        return {**c, "own": os.path.join(self.conf["ownDir"], name)} if self.conf.get("ownDir") else c

    def prune(self, name, keep):
        """Hold a container to `keep` records of registered links, and at once to their roots:
        however many it registers, it only pushes out its own. (Its own gcroots': take_up_own().)"""
        r = self.records[name]
        for p in sorted((p for p in r if r[p].get("kind") != "own"), key=lambda p: rank(r[p]))[keep:]:
            del r[p]
            self.unroot(name, p)

    def unroot(self, name, path):
        for n in (link_name(path), *spare_names(link_name(path)), link_name(path + "\0")):  # the last: take_up_in()
            self.known.get(name, {}).pop(n, None)
            try:
                os.unlink(os.path.join(self.conf["rootsDir"], name, n))
                if "-was" in n and name in self.spares:
                    self.spares[name] -= 1
            except FileNotFoundError:
                pass

    def entries(self, progress):
        """(mtime, guest path) of each of the daemon's indirect roots, in the directory's order. The
        path as bytes: one odd character would make a str of it four times as big."""
        for e in os.scandir(self.conf["autoDir"]):
            progress()
            try:
                path, t = os.readlink(os.fsencode(e.path)), e.stat(follow_symlinks=False).st_mtime
            except OSError:
                continue  # gone meanwhile, or no link
            if len(path) <= MAX_PATH and path.startswith(b"/") and not path.startswith(SYSTEM_DIRS) \
                    and os.path.normpath(path) == path:
                yield t, path

    def registered(self, progress):
        """Each of entries() once, however many there are, so that no flood hides a link. The newest
        first, looking for newer ones meanwhile. What was not reached yet stays when it is gone from
        the list: a GC that did not wait drops the daemon's entries, as their paths don't exist here.
        At most MAX_ENTRIES are held for that, and no new look after as many were read. Where that
        leaves some out they follow in the directory's order, which needs no memory and ends: a new
        entry has its place there by its name's hash, a renewed one keeps its own."""
        done, left, queue, seen, again, rest = set(), {}, [], None, 0, False
        while True:
            now = time.monotonic()
            if now >= again and len(done) < MAX_ENTRIES:
                v = version(self.conf["autoDir"])
                if v is None or v != seen:
                    seen = v
                    # one more than there is room for tells that there are more
                    fresh = heapq.nlargest(MAX_ENTRIES + 1, (e for e in self.entries(progress) if hash(e) not in done))
                    left.update((path, t) for t, path in fresh)  # renewed: in place of the old one
                    queue = heapq.nlargest(MAX_ENTRIES, ((t, path) for path, t in left.items()))
                    rest |= len(left) > len(queue)
                    left = {path: t for t, path in queue}
                    queue.reverse()  # the newest last
                    del fresh
                # reading the list takes a tenth of the time at most
                again = time.monotonic() + max(RESCAN, 10 * (time.monotonic() - now))
            if not queue:
                break  # what came since is for register()'s next round
            t, path = queue.pop()
            del left[path]
            done.add(hash((t, path)))
            yield t, os.fsdecode(path)
        if rest:
            print(f"over {MAX_ENTRIES} registered roots, reading all of them", file=sys.stderr)
            for t, path in self.entries(progress):
                if hash((t, path)) not in done:
                    yield t, os.fsdecode(path)

    def take_up(self, containers, now, failed, progress):
        """Take up the daemon's indirect roots, each with its root at once, the newest first: a GC
        that can't wait for the end finds what is most likely missing. The daemon doesn't say whose
        one is, so every container is asked for each path, and only one that has such a link gets
        a record: what others register costs it nothing. The same goes for links registered while
        this runs, as a GC may have joined a run that began before them: looked for every few
        seconds."""
        refused = {c.name: sum(1 for x in self.records[c.name].values() if not x.get("store")) for c in containers}
        for t, path in self.registered(progress):
            for c in containers:
                if c.name in failed or c.own and path.startswith(OWN + "/"):
                    continue  # the latter is take_up_own()'s: with two times, each run would renew it
                progress()
                try:
                    self.take_up_in(c, path, t, now, refused)
                except Exception:
                    traceback.print_exc()
                    failed.add(c.name)

    def own_dirs(self):
        """The containers with a gcroots directory here, configured or not; only this host makes them."""
        if not self.conf.get("ownDir"):
            return []
        try:
            with os.scandir(self.conf["ownDir"]) as entries:
                return [e.name for e in entries if e.is_dir(follow_symlinks=False)]
        except FileNotFoundError:
            return []

    def take_up_own(self, c, now, progress):
        """Choose among the links of the container's own gcroots, all of them at once: 4 * maxLinks,
        those in use first, then the newest, and one for each path before a second one for any. New
        roots here, a new name's before one that changes; check() drops the records of the others,
        settle() their roots after that. So a path that some link names keeps a root throughout,
        unless runs that were stopped have left more than wait here or in root()."""
        records, used = self.records[c.name], self.own_used(now).get(c.name, {})
        links, barred = [], []
        found = c.own_links(progress)
        there = {path for _, path, _ in found}
        for path, r in records.items():  # past OWN_ENTRIES, or away for a moment
            if r.get("kind") == "own" and path not in there:
                progress()
                try:
                    target = c.read(path)
                except (Refused, Unavailable):
                    continue
                if target and STORE_PATH.fullmatch(target):
                    found.append((r["registered"], path, target))
        for t, path, store in found:
            r = records.get(path)
            if not r or r["registered"] != t:
                r = {"registered": t, "age": 0, "store": store}
            elif r.get("store") != store:
                r = {**r, "store": store}
                r.pop("kept", None)
            r.update(kind="own", used=used.get(path) == store)
            if r["used"]:
                r["age"] = 0
            # a barred one takes no place, but is remembered: else it came back as a new one
            (barred if self.barred(r) else links).append((path, r))
        named, first, again = set(), [], []
        for path, r in sorted(links, key=lambda x: rank(x[1])):
            (again if r["store"] in named else first).append((path, r))
            named.add(r["store"])
        chosen = (first + again)[:4 * c.conf["maxLinks"]]
        self.chosen[c.name] = {path for path, _ in chosen + barred}
        wanted = {r["store"] for _, r in chosen}
        # The others wait for check(), once all links are read: any may name the same path by now. As
        # many as one run leaves; more are what stopped runs have added up. One for each path that is
        # wanted waits before the rest.
        first, rest = [], []
        for path in sorted((p for p, r in records.items() if r.get("kind") == "own" and p not in self.chosen[c.name]),
                           key=lambda p: (bool(self.barred(records[p])), rank(records[p]))):
            (first if records[path].get("store") in wanted else rest).append(path)
            wanted.discard(records[path].get("store"))
        for path in (first + rest)[4 * c.conf["maxLinks"]:]:
            del records[path]
            self.unroot(c.name, path)
        for path in (first + rest)[:4 * c.conf["maxLinks"]]:
            records[path]["gone"] = True  # choose(): if this run is stopped before check()
        for _, r in chosen + barred:
            if r.pop("gone", False):
                r.pop("kept", None)  # back: to be counted again
        for path, r in sorted(chosen, key=lambda x: x[0] in records):
            progress()
            if records.get(path) is not r:
                self.root(c.name, link_name(path), r["store"])
                records[path] = r

    def own_used(self, now):
        """{container: {link: store path}} in use by the last sweep (./sweep.py), if that is recent."""
        try:
            with open(os.path.join(self.conf["stateDir"], "own-used.json")) as f:
                u = json.load(f)
            return u["links"] if abs(now - u["at"]) < DAY else {}
        except (OSError, ValueError, KeyError, TypeError):
            return {}

    def take_up_in(self, c, path, t, now, refused):
        records = self.records[c.name]
        r = records.get(path)
        if r and t in (r["registered"], r.get("ignore")):
            return
        kind, target = r.get("kind", "link") if r else "link", None
        try:
            target = c.read(path, new=True)
            if target and STORE_PATH.fullmatch(target):
                if r and c.is_doubtful(path) and target != r.get("store"):
                    # Perhaps what lies below a dataset that is not mounted. Both count; the record
                    # waits, so this one's root goes like any without a record (unlink()).
                    r["age"], r["second"] = 0, t
                    second = link_name(path + "\0")
                    self.root(c.name, second, target, known=False)
                    os.utime(os.path.join(self.conf["rootsDir"], c.name, second), follow_symlinks=False)
                    return
                # The root first, here and in check(): a record is never ahead of its root (settle()).
                self.root(c.name, link_name(path), target)
                if r:
                    r["store"] = target
                try:
                    kind = c.kind(path, new=True)
                except (Unavailable, OSError):
                    pass
            elif not r:
                return
        except Refused:
            if not r:
                if refused[c.name] >= MAX_REFUSED:
                    return
                refused[c.name] += 1
        except Unavailable:
            if r:  # renewed; what it names is asked again as long as the entry is there
                r["age"] = 0
                r.pop("kept", None)
            return
        except OSError as e:
            print(f"{c.name}: {path!a}: {e.strerror}", file=sys.stderr)
            c.trouble = True
            # A known one stays as it was, so that the next run asks again. So does check() for a new
            # one, as a GC that does not wait may drop the daemon's entry; not for any number, as
            # others' paths fail here too.
            if not r and refused[c.name] < MAX_REFUSED:
                refused[c.name] += 1
                records[path] = {"registered": t, "age": max(0, now - t), "store": None, "status": UNREAD}
            return
        if r:
            # one that is gone or refused now is check()'s
            r.update(registered=t, age=0, kind=kind)
            r.pop("kept", None)
            return
        # a profile's days start when its container stops, not when it was last switched
        records[path] = {"registered": t, "age": 0 if kind == "profile" else max(0, now - t), "kind": kind, "store": target}
        if len(records) - self.owns.get(c.name, 0) > 8 * c.conf["maxLinks"]:
            self.prune(c.name, 4 * c.conf["maxLinks"])

    def age(self, c, step):
        running = os.path.exists(f"/run/systemd/machines/{c.name}")
        for r in self.records[c.name].values():
            # an active profile's days start when its container stops
            r["age"] = 0 if running and r.get("kind") == "profile" else r["age"] + step

    def check(self, c, progress=lambda: None):
        """Read the container's links again; drop what is gone or past its days."""
        records = self.records[c.name]
        for path, r in list(records.items()):
            progress()
            own = r.get("kind") == "own"
            if own and path not in self.chosen.get(c.name, (path,)):
                del records[path]
                continue
            try:
                new = not r.get("store") and r.get("status") == UNREAD  # as in take_up_in()
                target = c.read(path, new)
                if not target and new and c.is_doubtful(path):
                    raise Unavailable
                if not target or not STORE_PATH.fullmatch(target):
                    del records[path]
                    continue
                if r.get("store") != target:
                    if not self.barred(r):
                        self.root(c.name, link_name(path), target)
                    r["store"] = target
                    r.pop("kept", None)
                try:
                    r["kind"] = c.kind(path, new)
                    if new and r["kind"] == "profile":
                        r["age"] = 0  # as in take_up_in()
                except OSError:
                    pass  # as it was; the link itself is known
            except Refused as e:
                if own:  # swapped since take_up_own(), which doesn't go there
                    del records[path]
                    continue
                r.update(store=None, status=f"refused: {e}")
            except Unavailable:
                pass  # as it was
            except OSError as e:
                print(f"{c.name}: {path!a}: {e.strerror}", file=sys.stderr)
                c.trouble = True
            days = self.days(r, c.conf)
            if r["age"] > days * DAY and r.get("kind") != "own":  # barred(): its link is still there
                del records[path]
        self.prune(c.name, 4 * c.conf["maxLinks"])

    def days(self, r, conf):
        return self.conf["linkDays"] if r.get("kind", "link") == "link" else self.conf["pinDays"]

    def barred(self, r):
        """Why a link is not rooted, whatever it holds; None if nothing is against it."""
        if r.get("forgotten") == r["registered"]:
            return "forgotten by this host's admin"
        if self.tight and r.get("kind", "link") == "link" and r["age"] > DAY:
            return "not kept: this host is short on disk space"
        if r.get("kind") == "own" and r["age"] > self.conf["pinDays"] * DAY:
            return f"not kept: over {self.conf['pinDays']} days old"
        return None

    def choose(self, c, store, base):
        """[(path, record, node)] the container may keep by its own limits, and their bytes."""
        records, chosen, have, used, budget = self.records[c.name], [], set(base), 0, Budget()
        pins, pinned, share = 0, 0, self.conf["pinShare"]  # links and bytes of pins and profiles
        # links of its own gcroots, and the paths they name: as many paths again, their bytes are in
        # the pins' share
        own, named, over = 0, set(), {}  # over: {(path, plain link): why it was too big}
        for path in sorted(records, key=lambda p: rank(records[p])):
            r = records[path]
            r["bytes"] = None
            if r.get("gone"):  # as it was, until check(), and no share for it
                r.setdefault("kept", True)
                continue
            r.pop("kept", None)
            if not r.get("store"):
                continue
            node = store.find(r["store"])
            if not node:
                del records[path]
                continue
            if self.barred(r):
                continue
            r["kept"] = False  # unless it gets through both loops
            r.setdefault("kind", "link")  # one that could not be read at first (take_up_in())
            full = len(named) >= c.conf["maxLinks"] and r["store"] not in named if r["kind"] == "own" \
                else len(chosen) - own >= c.conf["maxLinks"]
            if full:
                r["status"] = f"not kept: more than {c.conf['maxLinks']} links"
            elif r["kind"] in ("pin", "profile") and pins >= max(1, c.conf["maxLinks"] * share):
                r["status"] = f"not kept: more than {c.conf['maxLinks'] * share:.0f} pins and profiles"
            elif (r["store"], r["kind"] == "link") in over:  # not walked again for each of its links
                r["status"] = over[r["store"], r["kind"] == "link"]
            else:
                left = c.conf["maxBytes"] - used
                if r["kind"] != "link":
                    left = min(left, c.conf["maxBytes"] * share - pinned)
                try:
                    new, r["bytes"] = store.closure(node, have, left, budget)
                except TooBig:
                    r["status"] = (
                        f"not kept: over this container's {c.conf['maxBytes'] / 2**30:.1f} GiB" if r["kind"] == "link"
                        else f"not kept: over the {c.conf['maxBytes'] * share / 2**30:.1f} GiB for this container's pins and profiles"
                    )
                    over[r["store"], r["kind"] == "link"] = r["status"]
                    continue
                except TooManyRows:
                    r["status"] = "not kept: too many paths to count, with this container's other links"
                    over[r["store"], r["kind"] == "link"] = r["status"]
                    continue
                used += r["bytes"]
                if r["kind"] != "link":
                    pinned += r["bytes"]
                    own, pins = own + (r["kind"] == "own"), pins + (r["kind"] != "own")
                have |= new
                if r["kind"] == "own":
                    named.add(r["store"])
                chosen.append((path, r, node))
        return chosen, used

    def base(self, store):
        """What the host's running system and its own roots (heldRoots) keep anyway, so it counts
        against nobody."""
        cache = os.path.join(self.conf["stateDir"], "base.json")
        tops = {os.path.realpath("/run/current-system")}
        for pattern in self.conf["heldRoots"]:
            for link in glob.glob(pattern):
                try:
                    tops.add(os.readlink(link))
                except OSError:
                    pass  # gone meanwhile, or no link
        # with their ids: one that goes or comes back changes the list
        tops = sorted([t, node[0]] for t in tops if (node := store.find(t)))
        try:
            with open(cache) as f:
                b = json.load(f)
            if b["tops"] == tops:
                return set(b["ids"])
        except (OSError, ValueError, KeyError):
            pass
        ids = set()
        for top, _ in tops:
            node = store.find(top)
            if node:
                ids |= store.closure(node, ids, float("inf"))[0]
        try:
            write_file(cache, json.dumps({"tops": tops, "ids": sorted(ids)}))
        except OSError as e:
            print(f"base.json: {e}", file=sys.stderr)  # only a cache
        return ids

    def each(self, what, containers, failed):
        """One container's trouble is its own: the others go on, its roots stay as they are."""
        for c in containers:
            if c.name not in failed:
                try:
                    yield c, what(c)
                except Exception:
                    traceback.print_exc()
                    failed.add(c.name)

    def register(self, progress):
        """Read the links and root them, without nix's database: whatever is new, or names something
        else than before, counts until account() has its verdict. What is gone or past its days is
        let go. False if a link may be missing."""
        now, failed = time.time(), set()
        # at most a day per run: the daily GC runs this
        step = min(max(0, now - self.state.get("last", now)), DAY)
        self.state["last"] = now
        if "lost" in self.state:
            self.state["lost"] += step
        for name in [*self.conf["containers"], *self.own_dirs()]:
            self.records.setdefault(name, {})
        mounted = self.state.setdefault("mounted", {})
        containers = [Container(n, self.conf_of(n), mounted) for n in self.records]
        try:
            for _ in self.each(lambda c: self.age(c, step), containers, failed):
                pass
            self.take_up([c for c in containers if c.conf["mounts"]], now, failed, progress)
            for _ in self.each(lambda c: self.take_up_own(c, now, progress), [c for c in containers if c.own], failed):
                pass
            # Before anything is let go: account() goes by this if the rest is stopped or fails.
            try:
                self.save()
            except OSError as e:
                print(f"state.json: {e}", file=sys.stderr)  # settle() roots first, then fails
            for _ in self.each(lambda c: self.check(c, progress), containers, failed):
                pass
        except BaseException:
            self.save()  # stopped: account() goes by what was found so far
            raise
        finally:
            for c in containers:
                c.close()
        self.settle(failed)
        complete = not failed and not any(c.trouble for c in containers)
        if complete and self.conf.get("ownDir"):
            write_file(os.path.join(self.conf["stateDir"], "own-copied"), "")  # ../fast-nix-gc/guest-roots.sh
        return complete

    def count(self, failed):
        """The limits, on self.records alone: a slow walk through nix's database, so no lock."""
        containers = [Container(n, self.conf_of(n), {}) for n in self.records]
        store = Store(self.conf)
        base = self.base(store)
        chosen = dict(self.each(lambda c: self.choose(c, store, base), containers, failed))
        # All of them up to the host's limit, the smallest user first, so one can't crowd out the
        # rest. Closures anew: a link refused here leaves its share to the next.
        total, pinned, have = 0, 0, set(base)
        for c in sorted(chosen, key=lambda c: chosen[c][1]):
            budget, over = Budget(), {}  # as in choose()
            for path, r, node in chosen[c][0]:
                if (r["store"], r["kind"] == "link") in over:
                    r["status"] = over[r["store"], r["kind"] == "link"]
                    continue
                left = self.conf["maxTotalBytes"] - total
                if r["kind"] != "link":
                    left = min(left, self.conf["maxTotalBytes"] * self.conf["pinShare"] - pinned)
                try:
                    new, size = store.closure(node, have, left, budget)
                except TooManyRows:
                    r["status"] = "not kept: too many paths to count, with this container's other links"
                    over[r["store"], r["kind"] == "link"] = r["status"]
                    continue
                except TooBig:
                    share, what = (1, "") if r["kind"] == "link" else (self.conf["pinShare"], "' pins and profiles")
                    r["status"] = f"not kept: over the {self.conf['maxTotalBytes'] * share / 2**30:.1f} GiB for all containers{what}"
                    over[r["store"], r["kind"] == "link"] = r["status"]
                    continue
                total += size
                if r["kind"] != "link":
                    pinned += size
                have |= new
                r["kept"] = True
        print(f"{total / 2**30:.1f} GiB beyond the system")

    def adopt(self, counted, before, failed, renewed, last=False):
        """Take over count()'s verdicts, but for links that changed since (`before`: as they were
        when it began); True if any link still waits for one. `renewed` gets those made anew
        meanwhile that name what they named. In the last round one that was in there already gets
        the verdict all the same: else a link renewed during every count never got one."""
        earlier = set(renewed)
        renewed.clear()
        waiting = False
        for name, records in self.records.items():
            if name in failed:
                continue
            if name not in counted.records:  # new since
                waiting |= any(r.get("store") and not self.barred(r) for r in records.values())
                continue
            for path, r in list(records.items()):
                old = before.get(name, {}).get(path)
                same = old and all(old.get(k) == r.get(k) for k in ("store", "forgotten", "gone"))
                if same and old.get("registered") != r.get("registered"):
                    renewed.add((name, path))
                    same = last and (name, path) in earlier
                if same:
                    new = counted.records[name].get(path)
                    if new is None:
                        del records[path]  # not in the store
                        continue
                    r.pop("kept", None)
                    r.update({k: new[k] for k in ("kept", "status", "bytes") if k in new})
                waiting |= bool(r.get("store")) and "kept" not in r and not self.barred(r)
        return waiting

    def settle(self, failed, read=True):
        """Bring the roots in line with the records. Without `read` those may be older than the
        roots (register() could not save them): a root that names something else than its record
        stays as it is, for the next register()."""
        keep = {}
        for name, records in self.records.items():
            if name in failed:
                continue
            keep[name] = {}
            for path, r in records.items():
                if not r.get("store"):
                    continue
                why = self.barred(r)
                if why:
                    r["status"] = why
                elif r.get("kept", True):
                    r["status"] = "kept" if "kept" in r else UNCOUNTED
                    keep[name][link_name(path)] = r["store"]
        # New links first, then the state, then removals: on a full disk nothing is lost.
        self.link(keep, read)
        self.records = self.state["containers"] = {
            n: r for n, r in self.records.items() if r or n in self.conf["containers"]
        }
        self.save()
        self.unlink(keep, time.time(), read)
        for name in self.records:
            if name in self.conf["containers"] and name not in failed:
                try:
                    self.publish(name)
                except OSError as e:
                    print(f"{name}: status file: {e}", file=sys.stderr)  # only a view
        print(f"{sum(len(v) for v in keep.values())} links of {sum(1 for v in keep.values() if v)} containers kept")

    def root(self, name, n, store, known=True):
        if known:
            self.known.setdefault(name, {})[n] = store  # unlink() may drop it again in this very run
        d = os.path.join(self.conf["rootsDir"], name)
        p = os.path.join(d, n)
        if not os.path.islink(p) or os.readlink(p) != store:
            os.makedirs(d, 0o755, exist_ok=True)
            tmp = os.path.join(d, ".new")
            if os.path.lexists(tmp):
                os.unlink(tmp)
            os.symlink(store, tmp)
            if known and os.path.islink(p):
                # Another link may name what this one did, and have no root yet: under a spare name
                # until unlink(). As many as a full run leaves links (4 * maxLinks own ones, as many
                # registered); only stopped runs in a row can need more.
                spares = spare_names(n)
                if name not in self.spares:
                    self.spares[name] = sum("-was" in s for s in os.listdir(d))
                if not any(s in self.known[name] for s in spares):  # the first one of this run
                    free = next((s for s in spares if not os.path.lexists(os.path.join(d, s))), None)
                    if not free or self.spares[name] < 8 * self.conf_of(name)["maxLinks"]:
                        spare, was = free or spares[-1], os.readlink(p)
                        os.utime(p, follow_symlinks=False)  # its days start now: unlink() of account()
                        os.replace(p, os.path.join(d, spare))
                        self.spares[name] += bool(free)
                        self.known[name][spare] = was
            os.replace(tmp, p)

    def link(self, keep, read=True):
        for name, links in keep.items():
            for n, store in links.items():
                if read or not os.path.lexists(os.path.join(self.conf["rootsDir"], name, n)):
                    self.root(name, n, store)

    def unlink(self, keep, now, read=True):
        """Remove what this run or an earlier one decided to drop. A link no record explains stays
        as long as an out-link would, from when it was made (the state could not be saved then) or
        the state was lost (`lost`, counted like an age), whichever is later."""
        days = self.conf["linkDays"] * DAY
        expired = self.state.get("lost", float("inf")) > days
        top = self.conf["rootsDir"]
        for name in os.listdir(top):
            if name in self.records and name not in keep:
                continue  # it failed this time
            d = os.path.join(top, name)
            known = self.known.get(name, {})
            left = 0
            for n in os.listdir(d):
                p = os.path.join(d, n)
                if n in keep.get(name, {}):
                    left += 1
                elif n in known and not read and os.readlink(p) != known[n]:
                    left += 1
                elif n in known or read and "-was" in n or (expired and abs(now - os.lstat(p).st_mtime) > days):
                    os.unlink(p)
                else:
                    left += 1
            if not left:
                os.rmdir(d)

    def publish(self, name):
        """The container's own view, where it has one (made by tmpfiles; owner and mode must stay,
        so it is written in place and a reader may have to try again)."""
        path = self.conf["containers"][name]["statusFile"]
        if path and os.path.exists(path):
            with open(path, "r+") as f:
                # without the refused ones: those can be paths another container registered
                f.write(json.dumps([r for r in self.view(name) if r["store"]]) + "\n")
                f.truncate()

    def view(self, name):
        rows = []
        for path, r in sorted(self.records.get(name, {}).items()):
            days = self.days(r, self.conf_of(name))
            rows.append({
                "path": path, "store": r.get("store"), "kind": r.get("kind"), "status": r.get("status"),
                "bytes": r.get("bytes"), "registered": r["registered"],
                "daysLeft": round(days - r["age"] / DAY, 1),
            })
        return rows


def register(conf):
    # systemd's stop as an exception, so that what was found is saved
    signal.signal(signal.SIGTERM, lambda *_: sys.exit("stopped"))
    # A link registered while this ran: once more, the path unit does not see it. After the last
    # look that is for changed().
    progress, ok = Progress(conf["stallSeconds"]), True
    for _ in range(3):
        before = version(conf["autoDir"])
        roots = Roots(conf)
        roots.state["seen"] = before
        ok = roots.register(progress)
        roots.lock.close()
        if os.stat(conf["autoDir"]).st_mtime_ns == before:
            break
    return ok


def changed(conf):
    """Whether links may have been registered since register() last looked. In doubt yes:
    register() succeeded just now, so it can write a sound state, and this comes to rest."""
    try:
        with open(os.path.join(conf["stateDir"], "state.json")) as f:
            return json.load(f)["seen"] != os.stat(conf["autoDir"]).st_mtime_ns
    except (OSError, ValueError, KeyError, TypeError):
        return True


def account(conf):
    """The lock is free while it counts, so that register() never waits for the database. Again if
    links came in meanwhile (one that comes between the last look and this unit's end is counted
    after the next register(), at the latest the daily GC's)."""
    renewed = set()
    for n in range(5):
        counted, failed = Roots(conf), set()
        counted.lock.close()
        before = copy.deepcopy(counted.records)
        counted.count(failed)
        roots = Roots(conf)
        waiting = roots.adopt(counted, before, failed, renewed, last=n == 4)
        roots.settle(failed, read=False)
        roots.lock.close()
        if not waiting:
            break
    return not failed


def main():
    conf = json.load(open(os.environ["GUEST_GCROOTS_CONFIG"]))
    cmd, args = (sys.argv[1] if len(sys.argv) > 1 else ""), sys.argv[2:]
    if cmd in ("register", "account") and not args:
        sys.exit(0 if {"register": register, "account": account}[cmd](conf) else 1)
    elif cmd == "changed" and not args:
        try:
            sys.exit(0 if changed(conf) else 1)
        except Exception:
            traceback.print_exc()
            sys.exit(255)  # to ExecCondition all others mean "no", this one "failed"
    elif cmd == "list" and len(args) <= 1:
        roots = Roots(conf)
        roots.lock.close()  # a slow reader must not keep the service waiting
        for name in args or sorted(roots.records):
            for r in roots.view(name):
                left = f"{r['daysLeft']:.0f} d left"
                # !a: a guest's file name must not reach the terminal raw
                print(f"{name}\t{r['kind']}\t{r['status']}\t{left}\t{(r['bytes'] or 0) / 2**20:.0f} MiB\t{r['path']!a} -> {r['store']}")
    elif cmd == "forget" and len(args) == 2:
        roots = Roots(conf)
        records = roots.records.get(args[0], {})
        hit = list(records) if args[1] == "--all" else [p for p in records if p == args[1]]
        for p in hit:
            records[p]["forgotten"] = records[p]["registered"]
            if "second" in records[p]:
                records[p]["ignore"] = records[p]["second"]
            roots.unroot(args[0], p)
        roots.settle(set(), read=False)
        roots.lock.close()
        account(conf)  # its share goes to others
        if not hit:
            sys.exit(f"{args[0]} has no link {args[1]!a}")
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
