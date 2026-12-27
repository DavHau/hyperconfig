"""Every GC root of this machine that ./guest-gcroots.py does not make: who it belongs to, how long it
still counts, and letting go of what nobody has a claim to any more.

  guest-gcroots all      every root: owner, size, days left
  guest-gcroots plan     what `sweep` would remove now, and what has less than a day (changes nothing)
  guest-gcroots sweep    remove it, write the metrics (gcroots-sweep.service)
  guest-gcroots check    fail if a root has no owner, no end, or can't be dealt with

What and why: ./sweep.nix. A container's root writes per-container/<name> as it likes, so nothing here
follows a link in there: directories are opened one by one, and only links and files are unlinked,
through the directory they are in.
"""

import ctypes
import errno
import fcntl
import fnmatch
import heapq
import importlib.util
import itertools
import json
import os
import pwd
import re
import stat
import subprocess
import sys
import time
import traceback

DAY = 86400
INF = float("inf")
HERE = os.path.dirname(os.path.abspath(__file__))
STORE_TOP = re.compile(rb"/nix/store/([0-9a-df-np-sv-z]{32}-[0-9A-Za-z+._?=-]{1,211})")
GENERATION = re.compile(r"(.+)-([0-9]+)-link", re.S)
# (directories deep, entries) read per tree. A container's tree past it is cut back to it (trim()),
# as the GC itself reads any size; one of the host's is reported.
GUEST_TREE, HOST_TREE = (20, 10_000), (200, 1_000_000)
MAX_AUTO, AUTO_SECONDS = 100_000, 300  # entries of gcroots/auto per run; time to look them up
MAX_OWNED = 2000  # entries one owner keeps in gcroots/auto when there are too many for one run
FOREIGN_SECONDS = 10  # to look whose names one owner's entries are, then
ALREADY = "a root already"
DIRENV_SECONDS = 10  # to read the .direnv directories of one owner
MAX_MISSES = 1_000_000  # names of paths that don't exist, per container or host user, in its processes
PROC_SECONDS, PROC_TOTAL = 30, 1200  # to read the processes of one container or host user, of all
HOME_PROFILES = "/.local/state/nix/profiles"
OTHERS = "uids without a user"
RECOUNTS = 10  # Budgets an owner gets per run
MAX_AHEAD = 1000  # times of .rc files that are to come, remembered per owner
PATIENCE = 24  # runs in a row that something may stand in the way of a removal
LIBC = ctypes.CDLL(None, use_errno=True)
SYSTEM_LINKS = ("/run/booted-system", "/run/current-system")


def guest_module():
    spec = importlib.util.spec_from_file_location("guest_gcroots", os.path.join(HERE, "guest-gcroots.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def store_top(text):
    m = STORE_TOP.match(os.fsencode(text))
    return os.fsdecode(m[0]) if m else None


def active_generation(profile):
    """The path of the generation that the profile's link names; None without such a link."""
    try:
        target = os.readlink(profile)
    except OSError:
        return None
    directory = os.path.dirname(profile)
    if "/per-container/" in directory and target.startswith("/nix/var/nix/profiles/"):
        target = os.path.basename(target)  # as the container sees it
    return os.path.normpath(os.path.join(directory, target))


def on_proc(fd):
    """Any procfs: services with ProtectProc= have one of their own, with another st_dev."""
    buf = (ctypes.c_long * 64)()
    return LIBC.fstatfs(fd, buf) == 0 and buf[0] == 0x9FA0  # f_type, PROC_SUPER_MAGIC


def per_process(path):
    """Whether the way to `path` goes through a link that is another one in each process: /proc/<pid>/fd/<n>,
    cwd, exe, or what isn't there now. The GC reads something else there than a sweep does, so such a
    name roots without being seen."""
    flags = os.O_PATH | os.O_DIRECTORY | os.O_CLOEXEC
    fd, above, hops, todo = os.open("/", flags), "", 0, [p for p in reversed(path.split("/")) if p not in ("", ".")]
    try:
        while todo:
            part = todo.pop()
            try:
                st = os.stat(part, dir_fd=fd, follow_symlinks=False)
            except FileNotFoundError:
                return on_proc(fd)
            link, follow = stat.S_ISLNK(st.st_mode), os.O_NOFOLLOW
            if link:
                if on_proc(fd) and (above in ("fd", "map_files") or part in ("cwd", "exe")):
                    return True
                hops += 1
                if not todo or hops > 40:
                    return False  # the last one is only read
                if on_proc(fd) and part == "root":
                    follow = 0  # its text says nothing about where it leads
                else:
                    text = os.readlink(part, dir_fd=fd)
                    todo += [p for p in reversed(text.split("/")) if p not in ("", ".")]
                    if text.startswith("/"):
                        os.close(fd)
                        fd, above = os.open("/", flags), ""
                    continue
            elif not todo:
                return False
            below = os.open(part, flags | follow, dir_fd=fd)
            os.close(fd)
            fd, above = below, part
    except OSError:
        return False  # whoever reads it gets the same error
    finally:
        os.close(fd)
    return False


def beneath(path, directory):
    return path.startswith(directory.rstrip("/") + "/")


class Root:
    """One root, as the GC sees it: a link to a store path, or to a link to one, or a file named like
    one. `links` are the names to remove together (a profile's active generation and the profile)."""

    def __init__(self, path, store, ctime):
        self.path, self.store, self.ctime = path, store, ctime
        self.links, self.shown = [path], path
        self.owner = None  # None: nobody's
        self.group = "?"  # what shares a limit
        self.days = None  # None: no end
        self.limit = None
        self.why = ""
        self.ours = True  # False: never removed here
        self.by_gc = False  # its days end in fast-nix-gc, only the limit is ours
        self.used = False  # in use: its days start later
        self.pinned = False  # never removed for its size
        self.unsure = False  # its profile can't be read: stays
        self.active = False  # goes last: a profile's active generation
        self.previous = self.system = self.guest = False
        self.counted = None  # its age, where something else counts it
        self.devshell = None  # its .direnv
        self.uid = None  # whose that link is
        self.link_made = None  # when that link was made, which only its owner can do anew
        self.odd = False  # per_process(): what it keeps isn't known, so it goes at once
        self.real = None  # where the link of an entry of gcroots/auto really is
        self.unread = False  # its .direnv wasn't read, so its last use isn't known
        self.made = None  # when its owner made the link, if it was registered by whoever
        self.age, self.bytes, self.verdict = 0, 0, None

    def left(self):
        return None if self.days is None else self.days - self.age / DAY

    def exempt(self):
        """What the machine runs."""
        return not self.ours and self.days is None


class Tree:
    """The roots below the directory `top`, following nothing."""

    def __init__(self, top, bounds, prune=(), of=None):
        self.of = of  # a container's: "profiles", or "copied" for its gcroots where the GCs go by copies
        self.top, self.prune, (self.max_depth, self.max_entries) = top, prune, bounds
        self.roots, self.deep, self.errors = [], [], []
        self.seen, self.full = 0, False
        try:
            fd = os.open(top, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        except (FileNotFoundError, NotADirectoryError):
            return
        try:
            self.walk(fd, top, 0)
        finally:
            os.close(fd)

    def walk(self, fd, path, depth):
        names = []
        with os.scandir(fd) as entries:
            for e in entries:
                if self.seen >= self.max_entries:
                    self.full = True
                    break
                self.seen += 1
                names.append(e.name)
        for name in names:
            p = os.path.join(path, name)
            if p in self.prune:
                continue
            try:
                st = os.stat(name, dir_fd=fd, follow_symlinks=False)
                if stat.S_ISDIR(st.st_mode):
                    if depth >= self.max_depth:
                        self.deep.append(p)
                        continue
                    sub = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fd)
                    try:
                        self.walk(sub, p, depth + 1)
                    finally:
                        os.close(sub)
                    continue
                self.entry(fd, name, p, st)
            except OSError as e:
                if e.errno not in (errno.ENOENT, errno.ELOOP, errno.ENOTDIR):  # gone or swapped meanwhile
                    self.errors.append(f"{p!a}: {e.strerror}")

    def entry(self, fd, name, path, st):
        target = None
        if stat.S_ISLNK(st.st_mode):
            target = os.readlink(name, dir_fd=fd)
            store = store_top(target)
            if not store:
                full = os.path.join(os.path.dirname(path), target)
                if self.of == "copied":
                    return  # holds nothing: ./guest-gcroots.py copies links to store paths only
                # A container's profiles name what is beside them, or this host's; any other way leads
                # through directories it can change between our look and the GC's.
                if self.of == "profiles" and self.leads_away(target) or per_process(full):
                    r = Root(path, "", st.st_ctime)
                    r.odd = True
                    self.roots.append(r)
                    return
                try:  # the GC's second hop, on this host, by the kernel as fast-nix-gc has it (roots.rs)
                    store = store_top(os.readlink(full))
                except (OSError, ValueError):
                    return
        elif stat.S_ISREG(st.st_mode) and self.of != "copied":
            store = store_top("/nix/store/" + name)
        else:
            return
        if store:
            r = Root(path, store, st.st_ctime)
            r.system = target in SYSTEM_LINKS
            self.roots.append(r)

    def leads_away(self, target):
        beside = re.sub(r"^(\./+)+", "", target).removeprefix(f"/nix/var/nix/profiles/per-container/{os.path.basename(self.top)}/")
        if "/" not in beside:
            return False
        rest = target.removeprefix("/nix/var/nix/profiles/")
        return rest == target or rest.startswith("per-container") or not {"", ".", ".."}.isdisjoint(rest.split("/"))


class Processes:
    """What running processes keep from the GC (open, mapped, in their environment: `held`), and what
    they name at all, their command line included, which the GC ignores (`named`: by which containers,
    "" being the host). Only paths that exist: anyone can name any number of others."""

    def __init__(self, store):
        self.held, self.named, self.uids, self.containers = {}, {}, set(), set()
        self.store, self.exists, self.misses = store, set(), {}
        self.seconds, self.slow, self.users = {}, set(), {}  # slow: owners whose processes weren't all read
        for pid in filter(str.isdigit, os.listdir("/proc")):
            try:
                self.read(f"/proc/{pid}")
            except Exception:  # gone, or odd: it is only one
                continue

    def read(self, d):
        uid = os.stat(d).st_uid
        with open(f"{d}/cgroup", "rb") as f:
            unit = os.fsdecode(f.read()).strip().split("::", 1)[-1]
        # by the host's own part of the path; what is below is the container's to name
        # (agent slots are not in machine.slice)
        m = re.match(r"(?:/[^/]+\.slice)+/(?:container|systemd-nspawn)@([^/]+)\.service(?:/|$)", unit)
        container = m[1] if m else ""
        if m:
            unit = m[0].rstrip("/")  # a container makes as many below as it likes
        if container:
            self.containers.add(container)
        else:  # a container's uids are not this host's users
            self.uids.add(uid)
        who = f"container {container}" if container else self.host_owner(uid, unit)
        if self.seconds.get(who, 0) > PROC_SECONDS or sum(self.seconds.values()) > PROC_TOTAL:
            self.slow.add(who)
            return
        start = time.monotonic()
        try:
            self.read_paths(d, who, container, unit)
        finally:
            self.seconds[who] = self.seconds.get(who, 0) + time.monotonic() - start

    def host_owner(self, uid, unit):
        """Whose time a process of the host costs: a build and a user's subuids can have any number of
        uids, so those share one."""
        if "/nix-daemon.service" in unit:
            return "builds"
        if uid not in self.users:
            try:
                self.users[uid] = f"user {pwd.getpwuid(uid).pw_name}"
            except KeyError:
                return OTHERS
        return self.users[uid]

    def read_paths(self, d, who, container, unit):
        names, found = set(), set()
        for name in ("cmdline", "environ", "maps"):
            try:
                with open(f"{d}/{name}", "rb") as f:
                    hits = {p for m in STORE_TOP.finditer(f.read(16 << 20)) if (p := self.known(m[0], who))}
            except OSError:
                continue  # a kernel thread
            names |= hits
            if name != "cmdline":
                found |= hits
        links = [f"{d}/exe", f"{d}/cwd"]
        try:
            links += [f"{d}/fd/{n}" for n in os.listdir(f"{d}/fd")]
        except OSError:
            pass
        for link in links:
            try:
                m = STORE_TOP.match(os.fsencode(os.readlink(link)))
            except OSError:
                continue
            store = m and self.known(m[0], who)
            if store:
                found.add(store)
        for p in found:
            self.held[p] = min(unit, self.held.get(p, unit))
        for p in names | found:
            self.named.setdefault(p, set()).add(container)

    def known(self, name, who):
        path = os.fsdecode(name)
        if path in self.exists:
            return path
        if self.misses.get(who, 0) < MAX_MISSES:
            if self.store.find(path):
                self.exists.add(path)
                return path
            self.misses[who] = self.misses.get(who, 0) + 1
        return None

    def names(self, store, container=""):
        return container in self.named.get(store, ())


def unchanged(path, ctime):
    try:
        return os.lstat(path).st_ctime == ctime
    except OSError:
        return False


def lives(home):
    """Something in the user's home changed within a week (a shell's history, a cache): it may have no
    process when we look."""
    if home in ("/", "/var/empty") or not home.startswith("/"):
        return False
    for d in (home, os.path.join(home, ".cache"), os.path.join(home, ".local/state")):
        try:
            with os.scandir(d) as entries:
                for e in itertools.islice(entries, 2000):
                    if time.time() - e.stat(follow_symlinks=False).st_ctime < 7 * DAY:
                        return True
        except OSError:
            continue
    return False


class Machine:
    def __init__(self, conf, guest):
        self.conf, self.guest = conf, guest
        self.gcroots, self.profiles = conf["gcrootsDir"], conf["profilesDir"]
        self.state_file = os.path.join(conf["stateDir"], "sweep.json")
        self.problems, self.roots, self.cut = [], [], []
        self.litter = []  # [(path, ctime, target, why)] in gcroots/auto: names of nothing in the store, and crowd()
        self.reread = {}  # {.direnv: last use}, read again before a removal
        self.partly, self.reached = False, set()  # whether not all of gcroots/auto was read, and what was
        self.direnvs, self.direnv_seconds = {}, {}  # {(owner, .direnv): last use}, {owner: time spent}
        self.homes = {}  # {home: lives()}
        self.foreign_seconds = {}  # {group: time spent}
        self.now = time.time()
        self.load()
        self.store = guest.Store(conf)
        self.processes = Processes(self.store)
        for who, n in self.processes.misses.items():
            if n >= MAX_MISSES:
                self.problems.append(f"processes of {who}: over {MAX_MISSES} names of paths that don't exist, not all read")
        # {owner: runs in a row that not all its processes were read}
        self.slow = {c: self.slow.get(c, 0) + 1 for c in self.processes.slow}
        for c in sorted(self.slow):
            self.problems.append(f"processes of {c}: not all read, it took too long")
        self.collect()
        self.ages()
        self.limits()
        self.held()

    def load(self):
        # actives: {profile: [store path of the active generation, of the one active before it, ...]}
        # stuck: {path: runs in a row that its removal failed}; uncounted: the same for {group: }
        self.step, self.known, self.watched, self.actives, self.stuck, self.uncounted = 0, {}, 0, {}, {}, {}
        # ahead: {owner: {hash of an .rc file's path: its atime (ns), seen before that time had come}}
        self.slow, self.ahead, self.ahead_now = {}, {}, {}
        self.turns = {}  # {.direnv: when loaded() last read it}
        self.blocked = {}  # {entry of gcroots/auto: [ctime, seconds it couldn't be read]}
        try:
            with open(self.state_file) as f:
                old = json.load(f)
            # at most a day per run, so that a clock that jumps ends nothing
            step = min(max(0, self.now - old["last"]), DAY)
            known, actives, watched = dict(old["ages"]), dict(old["actives"]), old["watched"] + step
            stuck, uncounted = dict(old["stuck"]), dict(old["uncounted"])
            slow, ahead = dict(old["slow"]), dict(old["ahead"])
            self.turns, self.blocked = dict(old.get("turns", {})), dict(old.get("blocked", {}))
            self.step, self.known, self.actives, self.watched = step, known, actives, watched
            self.stuck, self.uncounted, self.slow, self.ahead = stuck, uncounted, slow, ahead
        except FileNotFoundError:
            pass
        except (ValueError, KeyError, TypeError):
            print("sweep.json is damaged, starting anew", file=sys.stderr)

    # --- whose is it, how long does it count

    def collect(self):
        c, g, p = self.conf, self.gcroots, self.profiles
        for r in self.host_tree(g, {os.path.join(g, d) for d in ("auto", "per-container", "guest-links")}):
            self.host_root(r, os.path.relpath(r.path, g))
        skip = {os.path.join(p, "per-container")}
        for r in self.grouped(lambda: self.host_tree(p, skip), True):
            self.host_profile(r)
        known = set(c["containers"])
        # made by hand (nixos-container create, systemd-nspawn)
        for d, suffix in (("/etc/nixos-containers", ".conf"), ("/etc/containers", ".conf"), ("/run/systemd/machines", "")):
            try:
                known |= {n.removesuffix(suffix) for n in os.listdir(d)}
            except OSError:
                pass
        self.running = {
            n for n in known
            if n in self.processes.containers or os.path.exists(f"/run/systemd/machines/{n}")
        }
        # as ../fast-nix-gc/guest-roots.sh decides it
        self.copied = c.get("guests", False) and os.path.exists(os.path.join(c["stateDir"], "own-copied"))
        for base in (g, p):
            top = os.path.join(base, "per-container")
            try:
                names = sorted(os.listdir(top))
            except (FileNotFoundError, NotADirectoryError):
                continue
            for name in names:
                before = len(self.roots)
                try:
                    self.container(base, os.path.join(top, name), name, name in known)
                except Exception as e:
                    traceback.print_exc()
                    del self.roots[before:]
                    self.problems.append(f"{top}/{name}: {type(e).__name__}, left alone")
        for r in self.roots:
            if r.odd:
                r.days, r.ours, r.why = -1, True, "a name the GC may read otherwise"
                r.used = r.pinned = r.active = r.unsure = False
                if os.path.dirname(os.path.dirname(r.path)) == self.profiles + "/per-container" and os.path.basename(r.path) == "system":
                    if os.path.basename(os.path.dirname(r.path)) in self.running:
                        r.ours, r.used = False, True  # what it boots from: for a person to look at
                    else:
                        r.days = self.conf["pinDays" if r.owner else "directDays"]
                    self.problems.append(f"{r.path!a}: a container's system profile that leads out of its directory")
        self.auto()
        self.guest_links()

    def host_tree(self, top, prune=()):
        t = Tree(top, HOST_TREE, prune)
        self.problems += t.errors + [f"{d!a}: too deep, not read" for d in t.deep]
        if t.full:
            self.problems.append(f"{top}: over {HOST_TREE[1]} entries, the rest not read")
        self.roots += t.roots
        return t.roots

    def grouped(self, read, host):
        """The roots of read(), a profile's own link and its active generation as one, the previous
        generation marked."""
        for attempt in range(3):  # again if a profile was switched meanwhile
            before = len(self.roots)
            found = read()
            by_path, gens = {r.path: r for r in found}, {}
            for r in found:
                m = GENERATION.fullmatch(r.path)
                # x-1-link-2-link is none of a profile x-1-link: that name is a generation itself
                if m and not GENERATION.fullmatch(m[1]):
                    gens.setdefault(m[1], []).append((int(m[2]), r))
            # only its own: another's (maybe another user's) would count as active and have no end
            now = {profile: active_generation(profile) for profile in gens}
            now = {p: a if a and (m := GENERATION.fullmatch(a)) and m[1] == p else None for p, a in now.items()}
            lost = {
                profile for profile, a in now.items()
                if (a and a not in by_path) or (not a and profile == os.path.join(self.profiles, "system"))
            }
            if not lost or attempt == 2:
                break
            del self.roots[before:]
        gone = set()
        for profile, numbered in gens.items():
            if profile in lost and profile == os.path.join(self.profiles, "system"):
                # as fast-nix-gc: not knowing which one is active, none goes
                self.problems.append(f"{profile!a}: names no generation that is there")
                for _, r in numbered:
                    r.unsure = True
                continue
            head, current = by_path.get(profile), by_path.get(now[profile])
            if head and (not current or head.store != current.store):
                # it holds something else than the generation it seems to name
                head.active = True
                if not current:
                    current, head = head, None
            if not current and (profile in lost or not host and os.path.basename(profile) == "system"):
                # an odd link: the last one, which also is what a container boots
                current = max(numbered, key=lambda x: x[0])[1]
            if not current:
                continue
            current.active = True
            if current.path != profile:
                current.links = [current.path, profile]
            if head and not head.active:
                gone.add(head)
            was = self.actives.get(profile, [])
            if was[:1] != [current.store]:
                was = [current.store] + [s for s in was if s != current.store][:5]
            self.actives[profile] = was
            others = [r for _, r in sorted(numbered, key=lambda x: -x[0]) if r.store != current.store]
            before = [r for s in was[1:] for r in others if r.store == s]
            previous = (before or others or [None])[0]
            if previous:
                previous.previous = True
        self.roots = [r for r in self.roots if r not in gone]
        return [r for r in found if r not in gone]

    def nobodys(self, r, why):
        r.owner, r.days, r.why = None, self.conf["directDays"], why

    def host_root(self, r, rel):
        c = self.conf
        if rel in ("booted-system", "current-system"):
            r.owner, r.why, r.ours = "system", "running", False
            return
        for h in c["hostRoots"]:
            if any(fnmatch.fnmatchcase(rel, p) for p in h["paths"]):
                r.owner = r.group = h["owner"]
                r.days, r.limit = h["days"], h["maxBytes"]
                r.used = r.pinned = bool(h["inUseWhile"] and os.path.lexists(h["inUseWhile"]))
                r.why = "made by a module of this host"
                r.active = any(fnmatch.fnmatchcase(rel, p) for p in h["last"])
                return
        parts = rel.split("/")
        r.group = "nobody " + "/".join(parts[: 2 if parts[0] == "per-user" and len(parts) > 2 else 1])
        r.limit = c["defaultMaxBytes"]
        self.nobodys(r, "no module claims it (hyper.guestGcroots.hostRoots)")

    def host_profile(self, r):
        rel = os.path.relpath(r.path, self.profiles)
        parts = rel.split("/")
        user = parts[1] if parts[0] == "per-user" and len(parts) > 2 else "root"
        r.owner = r.group = f"user {user}"
        r.limit = self.conf["userMaxBytes"]
        system = re.fullmatch(r"(system|system-profiles/[^/]+)-[0-9]+-link", rel)
        if system:
            r.owner, r.group, r.limit = "system", "system", self.conf["systemMaxBytes"]
        if rel == "system" or system and r.active and system[1] == "system":
            r.owner, r.ours, r.why = "system", False, "the machine's system"
        elif system and r.previous and system[1] == "system":
            r.ours, r.why = False, "previous generation, for a rollback"
        elif GENERATION.fullmatch(r.path) and not r.active:
            self.old_generation(r)
        elif system:
            r.days, r.why = self.conf["pinDays"], "a system profile of its own name"
        elif r.active:
            self.by_user(r, user, len(parts) == (3 if parts[0] == "per-user" else 1))
        else:
            self.nobodys(r, "a link in profiles/ that is no profile")

    def old_generation(self, r):
        # fast-nix-gc has let go of it by then; it goes by the mtime, which a guest can set
        r.days, r.why = self.conf["generationDays"] + 1, "old generation"

    def by_user(self, r, user, standard):
        """An active profile counts for pinDays; one that the user's sessions have in their PATH while
        the user exists here and does something, and pinDays more. So does one of another home of his (a
        sandbox's) while something changes in that home, but it isn't spared for its size: he can have
        any number of those."""
        try:
            pw = pwd.getpwnam(user)
        except KeyError:
            self.nobodys(r, f"no user {user} here")
            return
        name = re.fullmatch(r"(default|profile|home-manager|channels)(-[0-9]+-link)?", os.path.basename(r.shown))
        r.days, r.why = self.conf["pinDays"], "active profile"
        r.pinned = self.processes.names(r.store)
        if standard and name:
            r.pinned = r.pinned or pw.pw_uid in self.processes.uids or lives(pw.pw_dir)
        r.used = r.pinned
        directory = os.path.dirname(r.shown)
        if not r.used and name and directory.endswith(HOME_PROFILES):
            home = directory.removesuffix(HOME_PROFILES)
            if home not in self.homes:
                self.homes[home] = lives(home)
            r.used = self.homes[home]

    def container(self, base, top, name, known):
        limit = self.conf["containerMaxBytes"].get(name, self.conf["defaultMaxBytes"])
        trees = []

        def read():
            of = "profiles" if base == self.profiles else "copied" if self.copied else None
            trees.append(Tree(top, GUEST_TREE, of=of))
            self.roots += trees[-1].roots
            return trees[-1].roots

        found = self.grouped(read, False) if base == self.profiles else read()
        self.problems += trees[-1].errors[:10]
        if trees[-1].full or trees[-1].deep:
            self.cut.append((top, trees[-1].full, trees[-1].deep))
        for r in found:
            r.guest = True
            r.owner = r.group = f"container {name}"
            r.limit = limit
            if r.system:
                r.ours, r.why = False, "this host's own system"
                continue
            if base == self.profiles:
                self.container_profile(r, name, os.path.relpath(r.path, top))
            else:
                r.days, r.why = self.conf["directDays"], "link in the container's own gcroots"
                r.group += " (own gcroots)"  # the copies count, not these
                r.used = r.pinned = self.processes.names(r.store, name)
            if not known:
                self.nobodys(r, f"container {name} is not configured here")

    def container_profile(self, r, name, rel):
        # what it boots; anything else under that name is a profile like others
        system = re.fullmatch(r"system(-[0-9]+-link)?", rel) and "-nixos-system-" in r.store
        r.active = r.active or rel == "system"  # a path itself, without generations
        if system:
            # apart from its other roots: one system can be larger than their limit
            r.group, r.limit = f"container {name} (systems)", self.conf["systemMaxBytes"]
        if system and r.active and name in self.running:
            r.ours, r.why, r.used = False, "the running container's system", True
        elif system and r.active:
            r.days, r.why, r.pinned = self.conf["pinDays"], "a stopped container's system", True
        elif system and r.previous:
            r.days, r.why = self.conf["pinDays"], "previous generation, for a rollback"
        elif GENERATION.fullmatch(r.path) and not r.active:
            self.old_generation(r)
        else:
            r.days, r.why = self.conf["pinDays"], "active profile" if r.active else "link in the container's own profiles"
            r.used = r.active and name in self.running

    def auto(self):
        """Indirect roots whose link is on this host. fast-nix-gc drops them after generationDays (a
        devshell: since it was last loaded), all but the active generation of a profile. Any user of
        any container can have the daemon register any path here."""
        auto, others = os.path.join(self.gcroots, "auto"), []

        def entries():
            for e in os.scandir(auto):
                try:
                    if e.is_symlink():
                        yield e.stat(follow_symlinks=False).st_ctime, e.path, os.path.join(auto, os.readlink(e.path))
                    else:
                        others.append(e.name)
                except OSError:
                    continue

        # The oldest first: with too many for one run the rest stays for now, is reported, and has its
        # turn when those before it have ended; making one anew puts it last. Nothing is removed or
        # counted for what wasn't read. So that all do end, names of nothing in the store go after
        # generationDays (./guest-gcroots.py, whose links look like that here, has them in its own state
        # by then), and see crowd().
        try:
            oldest = heapq.nsmallest(MAX_AUTO + 1, entries())
        except FileNotFoundError:
            return
        if others:  # made by hand; roots all the same
            for r in self.host_tree(auto, {p for _, p, _ in oldest}):
                if os.path.dirname(r.path) != auto or not os.path.islink(r.path):
                    self.reached.add(r.path)
                    self.nobodys(r, "made by hand in gcroots/auto")
                    r.group, r.limit = "nobody auto", self.conf["defaultMaxBytes"]
                else:
                    self.roots.remove(r)
        known = {r.path: r.store for r in self.roots}
        old = self.now - self.conf["generationDays"] * DAY
        unread, blocked = [], {}
        deadline = time.monotonic() + AUTO_SECONDS
        for i, (ctime, path, target) in enumerate(oldest):
            if i == MAX_AUTO or i and time.monotonic() > deadline:
                self.partly = True
                self.problems.append(f"gcroots/auto: too many entries, only the oldest {i} read")
                break
            self.reached.add(path)
            uid, real, made = None, None, ctime
            store = store_top(target)
            if not store:
                try:
                    if per_process(target):
                        self.litter.append((path, ctime, target, "a name that is another one in each process"))
                        continue
                    store, uid, real, made = self.resolve(target)
                except (OSError, ValueError) as e:
                    code = getattr(e, "errno", None)
                    # Dangling here is ./guest-gcroots.py's (in its own state by then), nothing, or
                    # hidden while we read. It goes once it couldn't be read for generationDays on end, not for one bad run. What
                    # stops ../fast-nix-gc goes after a day: a guest's path can look so here, and
                    # ./guest-gcroots.py has read it by then.
                    was = self.blocked.get(path, [None, 0])
                    seconds = was[1] + self.step if was[0] == ctime else 0
                    blocked[path] = [ctime, seconds]
                    stops_gc = code in (errno.ENOTDIR, errno.ELOOP, errno.ENAMETOOLONG)
                    if seconds >= (1 if stops_gc else self.conf["generationDays"]) * DAY:
                        self.litter.append((path, ctime, target, "can't be read as a link"))
                    elif not stops_gc and code not in (errno.ENOENT, errno.EINVAL, errno.EACCES):
                        unread.append(f"{path}: {e}")
                    continue
                if not store or real and known.get(real) == store:
                    if ctime < old:
                        self.litter.append((path, ctime, target, ALREADY if store else "names nothing in the store"))
                    continue
            r = Root(path, store, ctime)
            r.shown = target
            r.days, r.why, r.by_gc = self.conf["generationDays"], "link", True
            m = GENERATION.fullmatch(target)
            r.active = self.names_active(target)
            if real and ("/.direnv/" in real or "/.direnv/" in target):
                # .direnv may be a link itself
                if "/.direnv/" in real:
                    r.devshell = real.split("/.direnv/")[0] + "/.direnv"
                else:  # nix-direnv has roots in flake-inputs/ too
                    rest = "/" + target.split("/.direnv/", 1)[1]
                    r.devshell = real.removesuffix(rest) if real.endswith(rest) else os.path.dirname(real)
                r.why = "devshell, from its last use"
            elif not m:
                r.counted = max(0, self.now - ctime)
            self.whose(r, uid, real, target)
            if r.devshell:
                used = self.direnv(r)
                r.counted, r.unread = max(0, self.now - (used or ctime)), used is None
            if r.owner and not r.guest and not r.devshell:
                r.made = made
            r.real, r.uid, r.link_made = real, uid, made if real else ctime
            self.roots.append(r)
        # those not reached keep their time; one made anew is last in the order, and starts anew
        blocked.update({p: x for p, x in self.blocked.items() if self.partly and p not in self.reached and unchanged(p, x[0])})
        self.blocked = blocked
        if unread:
            self.problems.append(f"gcroots/auto: {len(unread)} entries can't be read, e.g. {unread[0]!a}")
        if self.partly:
            self.crowd()
        else:  # second names of a root in profiles/ or per-container/ do no harm then
            self.litter = [x for x in self.litter if x[3] != ALREADY]

    def crowd(self):
        """Too many for one run: each owner keeps MAX_OWNED, so that those after them have their turn and
        the limits see them. Others can register any number of names for someone's links: his own name of
        each counts first, then active profiles, then what was loaded or made last. As many again stay
        that a process uses, one per store path."""
        auto = os.path.join(self.gcroots, "auto")
        rows = [r for r in self.roots if beneath(r.path, auto) and r.link_made is not None]
        # the shortest first: others can make any number of long names, and the time is limited
        foreign_names = {r.path for r in sorted(rows, key=lambda r: r.shown.count("/")) if self.foreign(r)}
        named, order = set(), []
        for r in sorted(rows, key=lambda r: (r.path in foreign_names, "/.direnv/" not in r.shown and not r.active)):
            foreign = r.path in foreign_names
            last = r.counted if r.devshell and r.counted is not None else 0 if r.active else self.now - r.link_made
            order.append(((r.group, r.real) in named, foreign, last, len(order), r))
            named.add((r.group, r.real or r.path))
        have, spared, stores = {}, {}, set()
        for _, _, _, _, r in sorted(order, key=lambda x: x[:4]):
            have[r.group] = have.get(r.group, 0) + 1
            used = (r.pinned or r.used) and (r.group, r.store) not in stores
            stores.add((r.group, r.store))
            if have[r.group] <= MAX_OWNED or r.unsure or self.unknown(r):
                continue
            if used and spared.get(r.group, 0) < MAX_OWNED:
                spared[r.group] = spared.get(r.group, 0) + 1
                continue
            self.litter.append((r.path, r.ctime, r.shown, f"over {MAX_OWNED} entries of {r.owner or 'nobody'}"))

    def foreign(self, r):
        """Whether the name goes through a link that someone else than the owner of its last one made, who
        can take it away: such a name isn't his. /proc/<pid>/root is one, and so is a link in
        gcroots, which is root's but made for anyone. Past the time for this only the link's real path
        counts as his."""
        if r.shown == r.real:
            return False
        if beneath(r.shown, "/proc") or beneath(r.shown, self.gcroots) or self.foreign_seconds.get(r.group, 0) > FOREIGN_SECONDS:
            return True
        start, flags = time.monotonic(), os.O_PATH | os.O_DIRECTORY | os.O_CLOEXEC
        fd = os.open("/", flags)
        try:
            for part in r.shown.split("/")[1:-1]:
                st = os.stat(part, dir_fd=fd, follow_symlinks=False)
                if stat.S_ISLNK(st.st_mode) and st.st_uid not in (0, r.uid):
                    return True
                below = os.open(part + "/.", flags, dir_fd=fd)  # as in resolve()
                os.close(fd)
                fd = below
        except OSError:
            return True
        finally:
            os.close(fd)
            self.foreign_seconds[r.group] = self.foreign_seconds.get(r.group, 0) + time.monotonic() - start
        return False

    def names_active(self, target):
        """Whether the link `target` is the active generation of its profile."""
        m = GENERATION.fullmatch(target)
        return bool(m) and os.path.basename(active_generation(m[1]) or "") == os.path.basename(target)

    def resolve(self, target):
        """(store path, uid, real path, ctime) of the link `target`; no real path where this host's differs
        from what the kernel opened (/proc/<pid>/root)."""
        directory, name = os.path.split(target)
        # "/.": as the last part, a link in a sticky directory is refused to others than its maker, root
        # included (fs.protected_symlinks); the GC reads through it
        fd = os.open(directory + "/.", os.O_PATH | os.O_DIRECTORY | os.O_CLOEXEC)
        try:
            store = store_top(os.readlink(name, dir_fd=fd))
            st = os.stat(name, dir_fd=fd, follow_symlinks=False)
            uid, made = st.st_uid, st.st_ctime
            real, mine = os.readlink(f"/proc/self/fd/{fd}"), os.fstat(fd)
            try:
                there = os.lstat(real)
            except OSError:
                return store, uid, None, made
            same = (mine.st_dev, mine.st_ino) == (there.st_dev, there.st_ino)
            return store, uid, os.path.join(real, name) if same else None, made
        finally:
            os.close(fd)

    def container_at(self, path):
        """(length of its directory, the container that writes there); (0, None) if none does."""
        places = [(len(d), name) for name, dirs in self.conf["containerDirs"].items() for d in dirs if beneath(path, d)]
        for d in (self.conf["containersDir"], self.gcroots + "/per-container", self.profiles + "/per-container"):
            if beneath(path, d):
                name = path[len(d) + 1 :].split("/")[0]
                places.append((len(d) + 1 + len(name), name))
        return max(places, default=(0, None))

    def whose(self, r, uid, real, target):
        """By where the link really is: the uid on disk is a container's to choose in its own tree."""
        depth, container = self.container_at(real) if real else (0, None)
        via = self.container_at(target)[1]
        try:
            pw = pwd.getpwuid(uid) if real else None
        except KeyError:
            pw = None
        if container and pw and beneath(real, pw.pw_dir) and len(pw.pw_dir) >= depth:
            container = None  # a user's home inside a directory a container has
            if beneath(target, pw.pw_dir):
                via = None
        if not real or beneath(real, "/nix/store") or via and via != container:
            # a path itself, or a container's way to a link of someone else
            why = "registered with the daemon by nobody known"
            r.group, r.limit, r.guest = "nobody auto", self.conf["defaultMaxBytes"], True
        elif container:
            r.owner = r.group = f"container {container}"
            r.limit = self.conf["containerMaxBytes"].get(container, self.conf["defaultMaxBytes"])
            r.guest = True
            r.pinned = self.processes.names(r.store, container)
            if r.active:
                r.days, r.by_gc = self.conf["directDays"], False
            return
        elif pw:
            r.owner = r.group = f"user {pw.pw_name}"
            r.limit = self.conf["userMaxBytes"]
            r.pinned = self.processes.names(r.store)
            if r.active:
                r.by_gc = False
                self.by_user(r, pw.pw_name, os.path.dirname(real) == os.path.realpath(os.path.join(pw.pw_dir, ".local/state/nix/profiles")))
            return
        else:
            why = f"no user {uid} here"
            r.group, r.limit = "nobody (uids without a user)", self.conf["defaultMaxBytes"]
        if r.active:
            r.by_gc = False
            self.nobodys(r, why)
        else:
            r.why = why

    def direnv(self, r):
        """devshell_used(), once per directory, and not for ever: any number of large ones can be
        registered. Past the time, a shell counts from its registration."""
        owner, key = r.owner or "nobody", (r.owner, r.devshell)
        if key not in self.direnvs:
            if self.direnv_seconds.get(owner, 0) > DIRENV_SECONDS:
                if self.direnv_seconds.get(owner) != INF:
                    self.direnv_seconds[owner] = INF
                    self.problems.append(f"{owner}: its .direnv directories take over {DIRENV_SECONDS} s to read, not all read")
                return None
            start = time.monotonic()
            self.direnvs[key] = self.devshell_used(r)
            self.direnv_seconds[owner] = self.direnv_seconds.get(owner, 0) + time.monotonic() - start
        return self.direnvs[key]

    def devshell_used(self, r):
        """When nix-direnv last loaded the shell in this .direnv: the times fast-nix-gc goes by, but only
        as far as they can be true. Anyone can set an mtime and an atime: an mtime counts no further than
        the ctime, and an atime that was seen before its time never counts, else a row of them would keep
        the shell for years. Compared with the clock as it is now: a shell may be loaded meanwhile."""
        changed, read = [], []
        owner = r.owner or "nobody"
        before, seen = self.ahead.get(owner, {}), self.ahead_now.setdefault(owner, {})
        try:
            with os.scandir(r.devshell) as entries:
                for e in itertools.islice(entries, 2000):
                    if not e.name.endswith(".rc"):
                        continue
                    st, now = e.stat(follow_symlinks=False), time.time()
                    changed.append(min(st.st_mtime, st.st_ctime, now))
                    key = self.guest.link_name(e.path)
                    if before.get(key) == st.st_atime_ns or st.st_atime > now:
                        if key not in seen and len(seen) >= MAX_AHEAD:
                            return max(changed)  # can't be remembered: no atime counts
                        seen[key] = st.st_atime_ns
                    else:
                        read.append(st.st_atime)
        except OSError:
            pass
        return max(changed + read, default=None)

    def guest_links(self):
        """./guest-gcroots.py's own, only shown."""
        records = {}
        try:
            with open(os.path.join(self.conf["stateDir"], "state.json")) as f:
                state = json.load(f)
            for part in ("containers", "own"):
                for name, links in state.get(part, {}).items():
                    records.update({(name, self.guest.link_name(p)): (p, x) for p, x in links.items()})
        except (OSError, ValueError, KeyError, AttributeError):
            pass
        for r in self.host_tree(os.path.join(self.gcroots, "guest-links")):
            name, link = r.path.split("/")[-2:]
            r.shown, x = records.get((name, link), (r.path, {}))
            kind = x.get("kind", "link")
            r.owner, r.group = f"container {name}", f"container {name} (links)"
            r.days, r.why, r.ours = self.conf["linkDays" if kind == "link" else "pinDays"], kind, False
            r.counted = x.get("age", 0)

    # --- age and size

    def ages(self):
        """Counted from run to run, from when it was first seen here, was made anew (its ctime, which
        unlike the mtime its owner can't set), changed its owner or stopped being the active generation."""
        ages = {}
        for r in self.roots:
            k = self.known.get(r.path)
            mark = {"ctime": r.ctime, "store": r.store, "owner": r.owner, "active": r.active}
            if r.counted is not None:
                r.age = r.counted
            elif not r.used and k and all(k.get(x) == v for x, v in mark.items()):
                r.age = k["age"] + self.step
            ages[r.path] = {**mark, "age": r.age}
        for path in self.unreached():
            ages[path] = self.known[path]  # no older: nobody looked whether it is in use
        actives = {p: was for p, was in self.actives.items() if os.path.lexists(p)}
        # watched: seconds since the first sweep here
        self.state = {"last": self.now, "watched": self.watched, "actives": actives, "ages": ages,
                      "stuck": self.stuck, "uncounted": {}, "slow": self.slow,
                      "ahead": self.remembered(), "turns": self.turns, "blocked": self.blocked}

    def unreached(self):
        """The entries of gcroots/auto that an earlier run read and this one didn't, being cut short: what
        is known of them stays, unless they were made anew (they are last in the order then)."""
        auto = os.path.join(self.gcroots, "auto")
        return [p for p in self.known if self.partly and beneath(p, auto) and p not in self.reached and unchanged(p, self.known[p]["ctime"])]

    def remembered(self):
        """The times to come, for the next run; with entries left for it, those known before as well."""
        if not self.partly:
            return {o: seen for o, seen in self.ahead_now.items() if seen}
        merged = {}
        for o in {*self.ahead, *self.ahead_now}:
            now = self.ahead_now.get(o, {})
            old = {k: v for k, v in self.ahead.get(o, {}).items() if k not in now}
            merged[o] = dict(itertools.islice({**now, **old}.items(), MAX_AHEAD))
        return {o: seen for o, seen in merged.items() if seen}

    def limits(self):
        store = self.store
        self.base = base = set()
        # What this machine and its containers run costs nobody.
        for r in sorted(self.roots, key=lambda r: r.path):
            node = store.find(r.store) if r.exempt() else None
            if node:
                ids, r.bytes = store.closure(node, base, INF)
                base |= ids
                # its root chooses what it boots; without that it can't start again, so only reported
                if r.guest and r.bytes > self.conf["systemMaxBytes"]:
                    self.problems.append(f"{r.owner}: its system keeps {r.bytes / 2**30:.0f} GiB of its own")
        groups = {}
        for r in self.roots:
            if not r.exempt():
                groups.setdefault(r.group, []).append(r)
        self.sizes = {}
        for group, roots in groups.items():
            try:
                self.sizes[group] = self.count(group, roots)
            except Exception as e:
                traceback.print_exc()
                self.problems.append(f"{group}: {type(e).__name__}, left alone")
                for r in roots:
                    r.verdict = None
        self.live = set(base)
        for r in self.roots:
            node = store.find(r.store)
            if node and not r.verdict:
                self.live |= store.closure(node, self.live, INF)[0]

    def count(self, group, roots):
        """The group's bytes; a verdict on what is past its days or over the limit. What stays longest
        first: in use, active profiles, then the newest."""
        have, used, over = set(self.base), 0, {}
        # its owner decides how much there is to count
        budget, recounts, uncounted = self.guest.Budget(), RECOUNTS, 0
        for r in sorted(roots, key=lambda r: (not r.pinned, not r.active, r.age if r.made is None else max(r.age, self.now - r.made), -r.ctime)):
            # two days more for what fast-nix-gc should have dropped
            if r.ours and not r.used and r.left() is not None and r.left() < (-2 if r.by_gc else 0):
                r.verdict = "expired"
                if not r.unread:  # else it may turn out to be used, and stay
                    continue
            node = self.store.find(r.store)
            if not node or node[0] in have:
                continue
            if r.store in over:
                r.verdict = over[r.store]
                continue
            free = r.pinned or r.limit is None or not r.ours
            new, fresh = None, False
            while new is None:
                try:
                    new, r.bytes = self.store.closure(node, have, INF if free else r.limit - used, None if free else budget)
                except self.guest.TooBig:
                    r.verdict = over[r.store] = f"over {r.limit / 2**30:.1f} GiB"
                    break
                except self.guest.TooManyRows:
                    # what bigger ones used up says nothing about this one
                    if fresh:
                        r.verdict = over[r.store] = "too much to count"
                        break
                    if not recounts:
                        uncounted += 1
                        if self.uncounted.get(group, 0) >= PATIENCE:
                            r.verdict = "too much to count"
                        break
                    budget, recounts, fresh = self.guest.Budget(), recounts - 1, True
            if new is not None:
                used += r.bytes
                have |= new
        if uncounted:
            if self.watched >= DAY:  # before, nothing large goes that is in the way
                self.state["uncounted"][group] = self.uncounted.get(group, 0) + 1
            self.problems.append(f"{group}: {uncounted} roots not counted, too many large ones before them")
        limit = max((r.limit or 0 for r in roots if r.ours), default=0)
        if limit and used > limit:
            self.problems.append(f"{group}: {used / 2**30:.1f} GiB in use, over its {limit / 2**30:.1f} GiB")
        return used

    def held(self):
        """What is in the store only because a process runs, by its unit: it ends with the process, and
        nothing here can end it earlier, so it is measured (alert: ../monitoring-alerts.nix)."""
        self.held_bytes, have = {}, set(self.live)
        for path, unit in self.processes.held.items():
            node = self.store.find(path)
            if node and node[0] not in have:
                new, size = self.store.closure(node, have, INF)
                have |= new
                self.held_bytes[unit] = self.held_bytes.get(unit, 0) + size

    # --- what to do about it

    def unknown(self, r):
        """Whether it isn't known what its owner uses; for a day, or it could keep all that way."""
        owners = [r.owner, OTHERS] if (r.owner or "").startswith("user ") else [r.owner]
        return any(0 < self.slow.get(o, 0) < PATIENCE for o in owners)

    def spared(self, r):
        """Over a limit on this machine's first day of sweeps, or on its own first day without an
        owner (not where a container can make it anew): time to see it in `plan` and the alert."""
        if self.unknown(r):
            return True
        return r.verdict != "expired" and (self.watched < DAY or not r.owner and not r.guest and r.age < DAY)

    def doomed(self):
        return [r for r in self.roots if r.ours and r.verdict and not r.unsure and not self.spared(r)]

    def own_used(self):
        """The links of the containers' own gcroots whose path a process of theirs names, as the guest
        calls them: their copies (./guest-gcroots.py) don't age."""
        top, used = self.gcroots + "/per-container/", {}
        for r in self.roots:
            if r.used and r.path.startswith(top):
                name, _, rel = r.path[len(top):].partition("/")
                used.setdefault(name, {})[f"/nix/var/nix/gcroots/{rel}"] = r.store
        return {"at": self.now, "links": used}

    def sweep(self):
        self.guest.write_file(os.path.join(self.conf["stateDir"], "own-used.json"), json.dumps(self.own_used()))
        self.guest.write_file(self.state_file, json.dumps(self.state))
        stuck = {p: self.stuck[p] for p in self.unreached() if p in self.stuck}
        # of the devshells the one first that loaded() hasn't read for the longest time
        for r in sorted(self.doomed(), key=lambda r: self.turns.get(r.devshell, 0) if r.devshell else 0):
            why = "changed meanwhile or in use"
            try:
                if self.remove(r):
                    print(f"released ({r.verdict}): {show(r)}")
            except OSError as e:
                why = e.strerror
            if os.path.lexists(r.path):
                stuck[r.path] = self.stuck.get(r.path, 0) + 1
                self.problems.append(f"{r.path!a}: {r.verdict}, but still there ({why})")
        self.tidy()
        shells = {r.devshell for r in self.roots}
        turns = {d: at for d, at in self.turns.items() if d in shells}
        self.guest.write_file(self.state_file, json.dumps({**self.state, "stuck": stuck, "ahead": self.remembered(), "turns": turns}))
        for top, _, _ in self.cut:
            self.problems.append(f"{top}: too many entries or too deep, cut back")
        self.metrics()
        for top, full, deep in self.cut if self.watched >= DAY else []:
            try:
                self.trim(top, full, deep)
            except (OSError, subprocess.SubprocessError) as e:
                self.problems.append(f"{top}: {type(e).__name__}, not cut back")
        self.metrics()

    def remove(self, r):
        """What was read above, unless it was made anew or became active meanwhile. For its size a
        container's link goes whatever it is now, a host user's after a day of trying: else its owner
        could keep all by changing them."""
        fd = self.open_beneath(os.path.dirname(r.path))
        if fd is None:
            return False
        lock = None
        try:
            name = os.path.basename(r.path)
            generation = GENERATION.fullmatch(name)
            if generation and not r.guest:
                lock = self.lock(fd, generation[1] + ".lock")
                # nix has it for seconds; for a day, it is there to keep this
                if lock is None and self.stuck.get(r.path, 0) < PATIENCE:
                    print(f"being switched, stays: {r.path!a}")
                    return False
            try:
                st = os.stat(name, dir_fd=fd, follow_symlinks=False)
            except FileNotFoundError:
                return False
            # really switched, the next run reads it so; a day later it only looks so for us
            patient = self.stuck.get(r.path, 0) < PATIENCE
            if (patient or r.unread) and r.devshell and r.verdict == "expired" and self.loaded(r):
                print(f"loaded meanwhile, stays: {r.shown!a}")
                return False
            if self.boots(r):
                print(f"its container runs now, stays: {r.path!a}")
                return False
            m = GENERATION.fullmatch(r.path)
            if (
                stat.S_ISDIR(st.st_mode)
                or st.st_ctime != r.ctime and not (r.verdict != "expired" and (r.guest or not patient))
                or patient and m and not r.active and active_generation(m[1]) == r.path
                or patient and r.shown != r.path and not r.active and self.names_active(r.shown)
            ):
                print(f"changed meanwhile, stays: {r.path!a}")
                return False
            for path in r.links[1:]:  # the profile, unless it was switched meanwhile
                if active_generation(path) == r.path and os.path.dirname(path) == os.path.dirname(r.path):
                    os.unlink(os.path.basename(path), dir_fd=fd)
            os.unlink(name, dir_fd=fd)
            return True
        finally:
            if lock is not None:
                try:
                    os.unlink(generation[1] + ".lock", dir_fd=fd)
                    os.write(lock, b"d")
                except OSError as e:
                    print(f"{generation[1]!a}.lock: {e.strerror}", file=sys.stderr)
                os.close(lock)
            os.close(fd)

    def tidy(self):
        if not self.litter or self.watched < DAY:
            return
        gone, fd = 0, self.open_beneath(os.path.join(self.gcroots, "auto"))
        if fd is None:
            return
        try:
            for path, ctime, target, why in self.litter:
                name = os.path.basename(path)
                try:
                    if os.stat(name, dir_fd=fd, follow_symlinks=False).st_ctime == ctime:
                        os.unlink(name, dir_fd=fd)
                        gone += 1
                        if gone <= 200:
                            print(f"released ({why}): {path!a} -> {target!a}")
                except OSError:
                    continue
        finally:
            os.close(fd)
        if gone > 200:
            print(f"gcroots/auto: {gone - 200} more like these released")

    def loaded(self, r):
        """Whether the devshell was loaded within its days, read again: once per directory, and no longer
        than DIRENV_SECONDS per owner. Past that it stays for this run and is read before the
        others in a later one."""
        if r.devshell not in self.reread:
            key = ("again", r.owner)
            if self.direnv_seconds.get(key, 0) > max(DIRENV_SECONDS, 0):
                return True
            start = time.monotonic()
            self.reread[r.devshell] = self.devshell_used(r)
            self.turns[r.devshell] = self.now
            self.direnv_seconds[key] = self.direnv_seconds.get(key, 0) + time.monotonic() - start
        return (self.reread[r.devshell] or 0) > self.now - r.days * DAY

    def boots(self, r):
        """Whether this is an active profile of a container that was started after the reading."""
        top = self.profiles + "/per-container/"
        if r.verdict != "expired" or not r.path.startswith(top):
            return False
        name, _, rel = r.path[len(top):].partition("/")
        return (r.active or rel == "system") and os.path.exists(f"/run/systemd/machines/{name}")

    def lock(self, fd, name):
        """A profile's lock as nix takes it (pathlocks.cc: a file that isn't empty is a dead one, which
        whoever gets its lock removes); None if someone has it."""
        for _ in range(3):
            try:
                lock = os.open(name, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, 0o600, dir_fd=fd)
            except OSError:
                return None  # a link or a directory
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                mine, there = os.fstat(lock), os.stat(name, dir_fd=fd, follow_symlinks=False)
                if (mine.st_dev, mine.st_ino) == (there.st_dev, there.st_ino):
                    if mine.st_size == 0:
                        return lock
                    os.unlink(name, dir_fd=fd)
            except BlockingIOError:
                os.close(lock)
                return None
            except FileNotFoundError:
                pass
            os.close(lock)
        return None

    def trim(self, top, full, deep):
        """A container's directory that is no longer one for GC roots: what lies too deep goes, and with
        too many entries all of it, but for the system it boots."""
        if full:
            active = active_generation(os.path.join(top, "system"))
            keep = set()
            if beneath(top, self.profiles) and active and store_top(active):
                keep = {"system"}  # a path itself
            elif active and beneath(top, self.profiles) and os.path.dirname(active) == top and os.path.islink(active) \
                    and re.fullmatch(r"system-[0-9]+-link", os.path.basename(active)):
                keep = {"system", os.path.basename(active)}
            with os.scandir(top) as entries:
                doomed = [(top, e.name) for e in itertools.islice(entries, 100 * GUEST_TREE[1]) if e.name not in keep]
            print(f"{top}: over {GUEST_TREE[1]} entries, emptied")
        else:
            doomed = [os.path.split(d) for d in deep]
            print(f"{top}: directories over {GUEST_TREE[0]} deep, removed")
        for directory, group in itertools.groupby(doomed, key=lambda x: x[0]):
            fd = self.open_beneath(directory)
            if fd is None:
                continue
            try:
                names = ["./" + n for _, n in group]
                for i in range(0, len(names), 200):
                    # rm follows no link and takes any depth; `.` is the directory opened above
                    subprocess.run(["rm", "-rf", "--one-file-system", "--", *names[i : i + 200]],
                                   cwd=f"/proc/self/fd/{fd}", pass_fds=[fd], check=False, timeout=600)
            finally:
                os.close(fd)

    def open_beneath(self, directory):
        inside = directory == self.gcroots or directory.startswith(self.gcroots + "/")
        top = self.gcroots if inside else self.profiles
        fd = os.open(top, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        for part in os.path.relpath(directory, top).split("/"):
            if part == ".":
                continue
            try:
                sub = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fd)
            except OSError:
                return None
            finally:
                os.close(fd)
            fd = sub
        return fd

    def ownerless(self):
        return [r for r in self.roots if not r.owner]

    def endless(self):
        return [r for r in self.roots if r.days is None and r.ours]

    def metrics(self):
        path = self.conf["metricsFile"]
        if not path or not os.path.isdir(os.path.dirname(path)):
            return
        lines = [
            f"gcroots_ownerless {len(self.ownerless())}",
            f"gcroots_endless {len(self.endless())}",
            f"gcroots_problems {len(self.problems)}",
            f"gcroots_process_only_bytes {sum(self.held_bytes.values())}",
        ]
        for group, size in sorted(self.sizes.items()):
            owner = re.sub("[^A-Za-z0-9 ._()/-]", "_", group)
            lines.append(f'gcroots_bytes{{owner="{owner}"}} {size}')
        self.guest.write_file(path, "\n".join(lines) + "\n")


def show(r):
    left = r.left()
    end = "in use" if r.used else "no end" if left is None else f"{left:.0f} d left"
    # !a: a guest's file name must not reach the terminal raw
    return f"{r.owner or 'NOBODY'}\t{r.bytes / 2**20:.0f} MiB\t{end}\t{r.age / DAY:.0f} d old\t{r.why}\t{r.shown!a} -> {r.store}"


def main():
    with open(os.environ["GUEST_GCROOTS_SWEEP"]) as f:
        conf = json.load(f)
    cmd = sys.argv[1] if len(sys.argv) == 2 else ""
    if cmd not in ("all", "plan", "sweep", "check"):
        sys.exit(__doc__)
    if cmd == "sweep":
        lock = open(os.path.join(conf["stateDir"], "sweep.lock"), "w")
        fcntl.flock(lock, fcntl.LOCK_EX)
    m = Machine(conf, guest_module())
    order = sorted(m.roots, key=lambda r: (r.group, -r.bytes, r.path))
    if cmd == "all":
        for r in order:
            print(show(r))
        for unit, size in sorted(m.held_bytes.items(), key=lambda x: -x[1]):
            print(f"process\t{size / 2**20:.0f} MiB\tuntil it ends\t\tonly held by running\t{unit!a}")
    elif cmd == "plan":
        for r in order:
            soon = r.left() is not None and r.left() <= 1 and not r.used and not r.by_gc
            if r.ours and not r.unsure and (r.verdict or soon):
                grace = " (after a day of grace)" if r.verdict and m.spared(r) else ""
                print(f"{r.verdict or 'within a day'}{grace}\t{show(r)}")
        for path, _, target, why in m.litter:
            grace = " (after a day of grace)" if m.watched < DAY else ""
            print(f"{why}{grace}\t{path!a} -> {target!a}")
        for top, _, _ in m.cut:
            print(f"too many entries or too deep, cut back\t{top}")
    elif cmd == "sweep":
        m.sweep()
    if cmd in ("plan", "check"):
        m.problems += [f"{p!a}: to be removed, but still there after {n} sweeps" for p, n in m.stuck.items() if os.path.lexists(p)]
        m.problems += [f"{top}: too many entries or too deep" for top, _, _ in m.cut]
    for p in m.problems:
        print(f"PROBLEM {p}", file=sys.stderr)
    if cmd == "check":
        bad = [("no owner", r) for r in m.ownerless()] + [("no end", r) for r in m.endless()]
        for what, r in bad:
            print(f"{what}: {show(r)}")
        sys.exit(1 if bad or m.problems else 0)


if __name__ == "__main__":
    main()
