"""remote-checks: evaluations and checks of pushed commits (./default.nix).

  serve   the service: starts queued jobs when the machine has room
  usage   writes what each running build has on disk to USAGE, for `serve`; the
          only part that may read build directories (./default.nix)
  alive   fails when the service has not worked for SILENT seconds (a timer's)
  ssh     the forced command of the callers' key ($SSH_ORIGINAL_COMMAND):
            git-receive-pack ...            push commits into our repo
            start REV REPAIR RETRY OWNER ITEM...
                                            queue a job, prints its id. RETRY: s or
                                            r (run a finished one again) and 12
                                            hex digits of the caller's: the same
                                            start sent twice is one. Or 0 / 1
            status ID CALLER                waiting WHY | running ITEM | exit=...
            log ID                          its output so far
            cancel ID CALLER                CALLER no longer wants it; cancelled
                                            if it waits and nobody else does
            ping                            ok, and what is free
          Nothing else: no shell, no file, no other command.

A job is a directory jobs/ID with job.json, log and a file per caller. It is
only ever changed under the lock file, so what is queued or done survives
any restart. A job that was running when the machine went down starts again
at the item it was at, MAX_TRIES times at most; one that the service's own
stop ended (a deploy) is not counted. Each item is started when, beside
what is reserved for those that run, enough memory and disk are free; no
fixed number. A build also waits while one of the services in PROTECT waits
for the disk itself (its own io.pressure). How busy the disk is says little:
one VM test keeps it at 50 % and more, which those services did not notice.
An idle service shows nothing; the brake comes once it is used and slow. Repairs look at the disk space
only. The oldest job goes first, always: none but a repair passes it, also when
it needs more room than a younger one (its caller takes it back after a while,
./client.py). Builds leave EVALS_DISK to evaluations, so one whose turn it is
does not wait for what running builds have reserved. A job keeps its age between its items and through restarts.
The service touches the file `alive` after each round that went well, or while
something runs. Is that
older than SILENT seconds (and the machine up for as long), nothing runs or will:
whoever asks for a job then ends it as no-service, for good, and none is taken.
A waiting job that nobody has asked for in ABANDONED seconds goes, and so does
any job, running or not, once its OWNER (an agent) starts one for a newer
version of the same commit (same jj change id).

The disk a check takes is learned: what its build directories held at most and
what it fetched, in PEAKS. It reserves the most of its runs of LEARN_DAYS and a
quarter more (3 GiB at most); before it has LEARN_RUNS of them no less than
BUILD_DISK, and never less than DISK_GIB names. What a failed run took beyond that
counts until midnight UTC. What it has on disk already is missing from the free space, so
that no longer counts as reserved. Without
a fresh USAGE all of it does. KEEP_DISK is the line for starting, not enforced
against what evaluations leave behind; STOP_DISK is. Should the disk still fall below STOP_DISK, the
build started last is stopped, without a result. A job whose item finds no room
although nothing else runs is handed back after NO_ROOM seconds, and those
behind it that find none either at once, so that they do not hold up the line. ITEM_SECONDS, the time limit, counts from an
item's start; waiting costs nothing.
"""
import contextlib
import fcntl
import glob
import hashlib
import json
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import time

E = os.environ.get
STATE = E("REMOTE_CHECKS_STATE", "/var/lib/remote-checks")
REPO, JOBS = f"{STATE}/repo.git", f"{STATE}/jobs"
NIX = E("REMOTE_CHECKS_NIX", "nix")
PROC = E("REMOTE_CHECKS_PROC", "/proc")
STORE = E("REMOTE_CHECKS_STORE", "/nix/store")
KEEP_MEM = int(E("KEEP_MEM_GIB", "12"))  # GiB left to the machine's own work
KEEP_DISK = int(E("KEEP_DISK_GIB", "50"))
EVAL_MEM, EVAL_DISK = int(E("EVAL_MEM_GIB", "10")), int(E("EVAL_DISK_GIB", "2"))
BUILD_MEM, BUILD_DISK = int(E("BUILD_MEM_GIB", "8")), int(E("BUILD_DISK_GIB", "15"))
DISK = json.loads(E("DISK_GIB", "{}"))  # check -> GiB
EVALS_DISK = int(E("EVALS_DISK_GIB", "6"))  # as many as MEM_MAX lets run at once
USAGE = E("REMOTE_CHECKS_USAGE", "/run/remote-checks-usage/usage.json")
BUILDS = E("REMOTE_CHECKS_BUILDS", "/nix/var/nix/builds")
PEAKS, LEARN_RUNS, LEARN_DAYS = f"{STATE}/peaks.json", 3, 30
STOP_DISK = int(E("STOP_DISK_GIB", "30"))
NO_ROOM = int(E("NO_ROOM_SECONDS", "120"))
MEM_MAX = int(E("MEMORY_MAX_GIB", "36"))  # of all evaluations, and of all builds
DAEMON = E("REMOTE_CHECKS_DAEMON", "/sys/fs/cgroup/system.slice/nix-daemon.service/memory.events")
CGROUPS = E("REMOTE_CHECKS_CGROUPS", "/sys/fs/cgroup")
PROTECT = E("PROTECT", "").split()  # units whose waits for the disk hold back builds
MAX_FELT = float(E("MAX_FELT", "10"))  # % of the last minute
SETTLE = float(E("SETTLE_SECONDS", "30"))  # between two starts: see the last one's use
MAX_TRIES = int(E("MAX_TRIES", "3"))
ITEM_SECONDS = int(E("ITEM_SECONDS", str(3 * 3600)))
ABANDONED = int(E("ABANDONED_SECONDS", "900"))
SILENT = int(E("SILENT_SECONDS", "900"))  # longer than a deploy stops us, or a slow round
GRACE = float(E("GRACE_SECONDS", "3"))  # over the 1 s of a round; dead() takes 4 of it, a ping may take 15 s
MAX_CRASHES = 10  # of the service alone, for one job
KEEP_DAYS = 14
ITEM = re.compile(r"(eval:|hh:)?[A-Za-z0-9][A-Za-z0-9._-]*")


def locked():
    f = open(f"{STATE}/lock", "w")
    fcntl.flock(f, fcntl.LOCK_EX)
    return f


def silent():
    """Seconds since the service last worked, if that is too long; else 0."""
    try:
        age = abs(time.time() - os.path.getmtime(f"{STATE}/alive"))  # the clock may have been set back
    except FileNotFoundError:
        # counts from now: a service from before this file
        open(f"{STATE}/alive", "a").close()
        return 0
    # it gets as long to come up after a boot
    with contextlib.suppress(OSError), open(f"{PROC}/uptime") as f:
        age = min(age, float(f.read().split()[0]))
    return age if age > SILENT else 0


def dead(jid):
    """Why the service counts as gone, or None. Ends the job then, so that it
    does not run after all should the service come back."""
    if not silent():
        return None
    time.sleep(GRACE)  # it may be coming up, or the clock was set
    end = time.time() + 3 * GRACE
    while time.time() < end:
        with open(f"{STATE}/lock", "w") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                age = silent()
                if not age:
                    return None
                why = f"the service there has not worked for {age / 60:.0f} min"
                job = load(jid, strict=True) if jid else None
                if job and job["state"] != "done":
                    job.update(state="done", exit="no-service", ended=time.time())
                    say(job, f"{why}\nexit=no-service")
                    save(job)
                return why
        time.sleep(GRACE / 10)
    sys.exit("remote-checks: the service there hangs, holding its lock")


def load(jid, strict=False):
    """None: no such job; or it can't be read, unless STRICT."""
    try:
        with open(f"{JOBS}/{jid}/job.json") as f:
            return json.load(f)
    except (FileNotFoundError, ValueError):
        return None
    except OSError:
        if strict:
            raise
        return None


def save(job):
    path = f"{JOBS}/{job['id']}/job.json"
    with open(path + ".new", "w") as f:
        json.dump(job, f)
        f.flush()
        os.fsync(f.fileno())
    os.replace(path + ".new", path)


def say(job, line):
    try:
        with open(f"{JOBS}/{job['id']}/log", "a") as f:
            f.write(line + "\n")
    except OSError as e:
        print(f"{job['id']}: {line} ({e})", flush=True)


def boot():
    with open(f"{PROC}/sys/kernel/random/boot_id") as f:
        return f.read().strip()


def version(rev):
    """(jj change id, committer date) of a commit; ("", 0) without one."""
    head = subprocess.run(["git", "-C", REPO, "cat-file", "commit", rev], capture_output=True, text=True, errors="replace").stdout.split("\n\n")[0]
    change = re.search(r"^change-id (\S+)$", head, re.M)
    date = re.search(r"^committer .* (\d+) \S+$", head, re.M)
    return (change[1], int(date[1])) if change and date else ("", 0)


def replace(owner, rev):
    """OWNER has a newer version: its jobs for older ones go."""
    change, date = version(rev)
    if owner == "-" or not change:
        return
    for job in jobs():
        if job["state"] == "done" or owner not in job["owners"] or job["rev"] == rev:
            continue
        other = version(job["rev"])
        if other[0] != change or other[1] >= date:
            continue
        job["owners"].remove(owner)
        if not job["owners"]:
            job.update(state="done", exit="replaced", ended=time.time())
            say(job, f"replaced by {rev}\nexit=replaced")
        save(job)


def daemon_kills():
    """Processes of the builds that the kernel killed for want of memory; None: not known."""
    try:
        with open(DAEMON) as f:
            return int(re.search(r"^oom_kill (\d+)$", f.read(), re.M)[1])
    except (OSError, TypeError):
        return None


def asked(jid, since):
    """Somebody has asked for the job after SINCE."""
    d = f"{JOBS}/{jid}"
    try:
        return any(os.path.getmtime(f"{d}/{n}") > since for n in os.listdir(d) if n.startswith("caller-"))
    except OSError:
        return True


def jobs():
    try:
        found = [load(d) for d in os.listdir(JOBS)]
    except FileNotFoundError:
        return []
    return sorted((j for j in found if j), key=lambda j: j["created"])


def read_json(path):
    try:
        with open(path) as f:
            d = json.load(f)
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def write_json(path, d):
    with open(path + ".new", "w") as f:
        json.dump(d, f)
    os.replace(path + ".new", path)


def build_disk(item):
    check = item.split(".only.")[0]  # some sections of it: the same machines
    known = DISK.get(check, BUILD_DISK)
    try:
        # day -> [the most GiB, runs that ended well]
        days = [v for d, v in read_json(PEAKS).get(item, {}).items() if int(d) > time.time() / 86400 - LEARN_DAYS]
        most, runs = max((v[0] for v in days), default=0), sum(v[1] for v in days)
        if not most:
            return known
        learned = max(2, math.ceil(most + min(3, most / 4)))
    except (ValueError, TypeError, AttributeError, LookupError, ArithmeticError):
        return known  # damaged
    return learned if runs >= LEARN_RUNS and check not in DISK else max(known, learned)


def learn(item, gib, well):
    peaks = read_json(PEAKS)
    today = int(time.time() / 86400)
    days = peaks.get(item)
    days = {d: v for d, v in days.items() if int(d) > today - LEARN_DAYS} if isinstance(days, dict) else {}
    # one that failed: on the oldest day, which is gone tomorrow
    day = str(today if well else today - LEARN_DAYS + 1)
    most, runs = days.get(day, [0, 0])
    days[day] = [max(most, round(gib, 2)), runs + well]
    write_json(PEAKS, {**peaks, item: days})


def fetched(text):
    """GiB that nix said it would unpack."""
    unit = {"KiB": 2**-20, "MiB": 2**-10, "GiB": 1}
    return sum(float(n) * unit[u] for n, u in re.findall(r"^th(?:is|ese) .*fetched \(.* ([0-9]{1,6}(?:[.][0-9]+)?) ([KMG]iB) unpacked\)", text, re.M))


def at(job):
    return job["items"][min(len(job["results"]), len(job["items"]) - 1)]


def is_eval(job):
    return at(job).startswith("eval:")


def needs(job):
    """What the item it is at takes."""
    return (EVAL_MEM, EVAL_DISK) if is_eval(job) else (BUILD_MEM, build_disk(at(job)))


def measure():
    """GiB in the build directories, per client of nix-daemon: its child for
    one is `nix-daemon CLIENT`, whose directories are nix-CHILD-*."""
    clients = {}
    for p in filter(str.isdigit, os.listdir(PROC)):
        with contextlib.suppress(OSError), open(f"{PROC}/{p}/cmdline", "rb") as f:
            words = f.read().replace(b"\0", b" ").split()
            if len(words) == 2 and words[0].endswith(b"nix-daemon") and words[1].isdigit():
                clients[p] = words[1].decode()
    used, linked = {}, set()
    for d in os.scandir(BUILDS):
        client = clients.get((d.name.split("-") + [""])[1])
        if not client:
            continue
        # (fwalk: a directory swapped for a symlink meanwhile is not followed)
        with contextlib.suppress(OSError):  # it may be gone by now
            for _, _, files, fd in os.fwalk(d.path):
                for f in files:
                    with contextlib.suppress(OSError):
                        s = os.stat(f, dir_fd=fd, follow_symlinks=False)
                        if s.st_nlink > 1:
                            if (s.st_dev, s.st_ino) in linked:
                                continue
                            linked.add((s.st_dev, s.st_ino))
                        used[client] = used.get(client, 0) + s.st_blocks / 2**21
    return used


def usage():
    while True:
        t = time.time()
        with contextlib.suppress(OSError):
            disk = free()[1]
            write_json(USAGE, {"free": disk, "used": measure()})
        # a tenth of the time at most
        time.sleep(max(float(E("USAGE_SECONDS", "15")), 9 * (time.time() - t)))


def free():
    """GiB of memory and disk."""
    mem = 0.0
    with open(f"{PROC}/meminfo") as f:
        for line in f:
            if line.startswith("MemAvailable:"):
                mem = int(line.split()[1]) / 2**20
    s = os.statvfs(STORE)
    disk = s.f_bavail * s.f_frsize / 2**30
    if "REMOTE_CHECKS_DISK" in os.environ:  # the test's
        with open(os.environ["REMOTE_CHECKS_DISK"]) as f:
            disk = float(f.read())
    return mem, disk


def felt():
    """{unit: % of the last minute it waited for the disk}, of PROTECT, as far as they run"""
    waits = {}
    for unit in PROTECT:
        for path in glob.glob(f"{CGROUPS}/*.slice/{glob.escape(unit)}/io.pressure"):
            with contextlib.suppress(OSError):  # stopped by now
                with open(path) as f:
                    found = re.search(r"^some .*avg60=([0-9.]+)", f.read(), re.M)
                if found:
                    waits[unit] = float(found[1])
    return waits


def why_not(job, running, last_start, left, then):
    """None: start it. Else what it waits for. LEFT: GiB the running builds
    may still write, as of when THEN GiB were free."""
    mem, disk = free()
    if not is_eval(job):
        # what a build has deleted since was not reserved any more
        disk = min(disk, then)
    m, d = needs(job)
    evals = EVAL_DISK * sum(map(is_eval, running))
    # builds leave room for evaluations, which so need not wait for theirs
    held_disk = evals if is_eval(job) or not left else left + max(evals, EVALS_DISK)
    if disk < KEEP_DISK + d + held_disk:
        return f"disk: {disk:.0f} GiB free, {KEEP_DISK} stay free, {held_disk} reserved, {d} needed"
    if job["repair"]:
        return None
    # an evaluation takes its memory at once; a build may start its VMs late
    fresh = sum(needs(j)[0] for j in running if needs(j)[0] == BUILD_MEM or time.time() - j["started"] < 120)
    if mem < KEEP_MEM + m + fresh:
        return f"memory: {mem:.0f} GiB available, {KEEP_MEM} stay free, {fresh} reserved, {m} needed"
    # evaluations and builds each have one limit together (./default.nix)
    same = sum(needs(j)[0] for j in running if (needs(j)[0] == BUILD_MEM) == (m == BUILD_MEM))
    if same + m > MEM_MAX:
        return f"memory: {same} of {MEM_MAX} GiB reserved, {m} needed"
    if not is_eval(job):
        unit, wait = max(felt().items(), key=lambda x: x[1], default=("", 0))
        if wait > MAX_FELT:
            return f"disk too slow for {unit}: it waited {wait:.0f} % of the last minute"
    if running and time.time() - last_start < SETTLE:
        return "the last start to settle"
    return None


def command(job, item):
    src = f"git+file://{REPO}?rev={job['rev']}"
    build = [NIX, "build", "-L", "--max-jobs", "2", "--cores", "4", "--no-link"]
    if item.startswith("eval:"):
        attr = f"nixosConfigurations.{item[5:]}.config.system.build.toplevel.drvPath"
        return [NIX, "eval", "--raw", f"{src}#{attr}"]
    if item.startswith("hh:"):
        return build + [f"git+file://{REPO}?dir=hyperhermes&rev={job['rev']}#checks.x86_64-linux.{item[3:]}"]
    return build + [f"{src}#checks.x86_64-linux.{item}"]


def expendable():
    # the kernel takes the evaluation, not the service, when memory runs out
    try:
        with open("/proc/self/oom_score_adj", "w") as f:
            f.write("800")
    except OSError:
        pass


class Service:
    def __init__(self):
        self.children = {}  # id -> (Popen, deadline)
        self.last_start = 0.0
        self.stopping = False
        self.pruned = 0.0
        self.began = time.time()
        self.last_stop = 0.0
        self.log_at = {}  # id -> where its item's log begins
        self.peak = {}  # id -> the most GiB seen in its build directories
        self.no_room = {}  # GiB an item needs -> since when the disk lacks them, no build running

    def start_item(self, job):
        kills = daemon_kills()  # before the build can lose anything
        with open(f"{JOBS}/{job['id']}/log", "a") as log:
            self.log_at[job["id"]], self.peak[job["id"]] = log.tell(), 0.0
            p = subprocess.Popen(command(job, job["items"][len(job["results"])]), stdin=subprocess.DEVNULL,
                                 stdout=log, stderr=log, start_new_session=True, preexec_fn=expendable)
        self.children[job["id"]] = (p, time.time() + ITEM_SECONDS, kills)

    def used(self):
        """GiB in the build directories of each job, {} when not known; and
        what was free then."""
        try:
            if time.time() - os.path.getmtime(USAGE) > 300:
                return {}, math.inf
            now = read_json(USAGE)
            used = {jid: float(now["used"].get(str(p.pid), 0)) for jid, (p, *_) in self.children.items()}
            then = float(now["free"]) if any(used.values()) else math.inf
        except (OSError, ValueError, TypeError, AttributeError, LookupError):
            return {}, math.inf
        for jid, gib in used.items():
            self.peak[jid] = max(self.peak.get(jid, 0.0), gib)
        return used, then

    def left(self, running):
        """GiB the running builds may still write, and what was free then."""
        used, then = self.used()
        return math.ceil(sum(max(1, needs(j)[1] - used.get(j["id"], 0)) for j in running if not is_eval(j))), then

    def note(self, job, item, rc):
        """What a build took, for the next one of its name."""
        with open(f"{JOBS}/{job['id']}/log", errors="replace") as f:
            f.seek(self.log_at.get(job["id"], 0))
            text = f.read()
        peak = self.peak.get(job["id"], 0.0)
        # nothing measured: all was built already, or USAGE is missing
        if peak and re.search(r"^building '", text, re.M):
            gib = peak + fetched(text)
            # one that failed may have stopped early
            if rc == 0 or gib > build_disk(item):
                learn(item, gib, rc == 0)

    def end(self, job, how, text=""):
        job.update(state="done", exit=how, ended=time.time())
        say(job, f"{text}exit={how}")
        save(job)

    def recover(self):
        """What ran when we went down goes back to the queue, or is given up."""
        for job in jobs():
            if job["state"] != "running":
                continue
            down = job["boot"] != boot()
            what, n, most = ("machine", "tries", MAX_TRIES) if down else ("service", "crashes", MAX_CRASHES)
            job[n] += 1
            if job[n] >= most:
                self.end(job, "gave-up", f"the {what} went down {job[n]} times while this ran (last at {job['items'][len(job['results'])]})\n")
                continue
            job["state"] = "waiting"
            say(job, f"the {what} went down while this ran; it goes on by itself ({job[n] + 1} of {most} tries)")
            save(job)

    def reap(self):
        self.used()  # keeps the peaks, also while nobody waits
        for jid, (p, deadline, kills) in list(self.children.items()):
            rc = p.poll()
            job = load(jid)
            if not job or job["state"] != "running":
                # its directory was deleted; or replaced meanwhile, and perhaps queued again since
                if job and job["state"] == "done":
                    with contextlib.suppress(OSError, ValueError, TypeError):
                        self.note(job, at(job), 1)
                kill(p)
                del self.children[jid]
                continue
            if rc is None and time.time() > deadline:
                kill(p)
                rc = 124
            if rc is None:
                continue
            del self.children[jid]
            item = job["items"][len(job["results"])]
            if rc < 0:
                say(job, f"{item} was killed by signal {-rc}" + (", most likely out of memory" if rc == -9 else ""))
                rc = 128 - rc
            if not item.startswith("eval:"):
                with contextlib.suppress(OSError, ValueError, TypeError):
                    self.note(job, item, rc)
            job["results"].append([item, rc])
            # on a line of its own: eval --raw ends without a newline
            say(job, f"\n{item} rc={rc} {time.strftime('%T')}")
            codes = [c for _, c in job["results"]]
            # fewer than before: nix-daemon itself is a new one; None before:
            # it was not running yet
            now = daemon_kills()
            short = rc not in (0, 124) and not item.startswith("eval:") and now != kills and (kills is not None or bool(now))
            if short:
                say(job, "the kernel killed a build here for want of memory meanwhile, or nix-daemon was restarted")
            if rc == 137 or short:
                # says nothing about the commit
                self.end(job, "no-result")
            elif len(codes) == len(job["items"]):
                self.end(job, str(int(any(codes))))
            else:
                # the next item needs its own room
                job.update(state="waiting", why="room for its next item")
                save(job)

    def relieve(self):
        """Stops the build started last before the disk is full."""
        disk = free()[1]
        if disk >= STOP_DISK or time.time() - self.last_stop < 15:
            return
        builds = [j for j in jobs() if j["id"] in self.children and j["state"] == "running" and not j["items"][len(j["results"])].startswith("eval:")]
        if not builds:
            return
        for job in builds:
            # whichever took more than it had reserved: more the next time
            with contextlib.suppress(OSError, ValueError, TypeError):
                self.note(job, at(job), 1)
        job = max(builds, key=lambda j: j["started"])
        self.last_stop = time.time()
        # nix-daemon ends the build and removes its directory with the client
        kill(self.children.pop(job["id"])[0])
        self.end(job, "no-room", f"stopped: only {disk:.0f} GiB of disk were left\n")

    def admit(self):
        queue = jobs()
        for job in queue:
            if job["state"] == "running" and job["id"] not in self.children:
                # its end or its start could not be written (disk full)
                job["state"] = "waiting"
                save(job)
        running = [j for j in queue if j["state"] == "running"]
        waiting = sorted((j for j in queue if j["state"] == "waiting"), key=lambda j: (not j["repair"], j["created"]))
        blocked = None
        room = free()[1] - KEEP_DISK
        building = not all(map(is_eval, running))
        # all who lack it wait together; lacking a smaller amount is lacking a larger one
        lacking = [] if building else [d for d in {needs(j)[1] for j in waiting} | set(self.no_room) if d > room]
        self.no_room = {d: min([t for n, t in self.no_room.items() if room < n <= d], default=time.time()) for d in lacking}
        for job in waiting:
            # callers get that long to come back after a restart of ours, too
            now = time.time()
            if now - self.began > ABANDONED and not asked(job["id"], now - ABANDONED):
                self.end(job, "cancelled", "nobody asks for this any more\n")
                continue
            why = why_not(job, running, self.last_start, *self.left(running)) if job["repair"] or not blocked else f"{blocked} for the one before it"
            if why:
                # the first in line; the others wait for that one
                first = not blocked
                blocked = blocked or why
                if first and not running and why.startswith("disk: "):
                    if now - self.no_room.get(needs(job)[1], now) >= NO_ROOM:
                        self.end(job, "no-room", why + "\n")
                        blocked = None
                        continue
                if job.get("why") != why:
                    job["why"] = why
                    save(job)
                continue
            job.update(state="running", started=time.time(), why="", boot=boot())
            save(job)
            running.append(job)
            self.last_start = time.time()
            try:
                self.start_item(job)
            except OSError as e:
                # not a reason to hold up the others
                running.remove(job)
                with contextlib.suppress(OSError):
                    self.end(job, "no-result", f"could not be started: {e}\n")

    def prune(self):
        """Old jobs and pushed commits go."""
        if time.time() - self.pruned < 3600:
            return
        self.pruned = time.time()
        old = time.time() - KEEP_DAYS * 86400
        busy = set()
        for d in os.listdir(JOBS):
            if not load(d) and os.path.getmtime(f"{JOBS}/{d}") < old:
                shutil.rmtree(f"{JOBS}/{d}", ignore_errors=True)
        for job in jobs():
            if job["state"] == "done" and job["ended"] < old:
                shutil.rmtree(f"{JOBS}/{job['id']}", ignore_errors=True)
            else:
                busy.add(job["rev"])
        refs = subprocess.run(["git", "-C", REPO, "for-each-ref", "--format=%(refname)"], capture_output=True, text=True).stdout.split()
        for ref in refs:
            path = f"{REPO}/{ref}"
            rev = ref.rsplit("/", 1)[-1]
            if rev not in busy and (not os.path.exists(path) or os.path.getmtime(path) < old):
                subprocess.run(["git", "-C", REPO, "update-ref", "-d", ref])
        subprocess.run(["git", "-C", REPO, "gc", "-q", "--auto"])

    def stop(self, *_):
        self.stopping = True

    def run(self):
        signal.signal(signal.SIGTERM, self.stop)
        signal.signal(signal.SIGINT, self.stop)
        os.makedirs(JOBS, exist_ok=True)
        if not os.path.isdir(REPO):
            subprocess.run(["git", "init", "-q", "--bare", REPO], check=True)
        with locked():
            self.recover()
        while not self.stopping:
            with locked():
                try:
                    self.reap()
                    self.relieve()
                    self.admit()
                    self.prune()
                    with open(f"{STATE}/alive", "a"):
                        os.utime(f"{STATE}/alive")
                except OSError as e:
                    # a full disk: the next round tries again
                    print(f"remote-checks: {e}", flush=True)
                    if self.children:
                        # these do run, ITEM_SECONDS at most: not to be cut off
                        with contextlib.suppress(OSError):
                            os.utime(f"{STATE}/alive")
            time.sleep(1)
        with locked():
            for jid, (p, *_) in self.children.items():
                kill(p)
                job = load(jid)
                if not job or job["state"] != "running":
                    continue
                job["state"] = "waiting"
                say(job, "the service stopped while this ran; it goes on by itself")
                save(job)


def kill(p):
    for sig, wait in ((signal.SIGTERM, 10), (signal.SIGKILL, 10)):
        try:
            os.killpg(p.pid, sig)
            p.wait(wait)
            return
        except ProcessLookupError:
            return
        except subprocess.TimeoutExpired:
            continue


def refuse(text):
    print(f"remote-checks: {text}", file=sys.stderr)
    sys.exit(2)


def front(line):
    if re.fullmatch(r"git-receive-pack '[^']*'", line):
        # whatever path it names: ours
        os.execvp("git", ["git", "-c", "receive.denyDeletes=true", "-c", "gc.auto=0", "receive-pack", REPO])
    words = line.split()
    verb, args = (words[0], words[1:]) if words else ("", [])
    if verb == "ping" and not args:
        why = dead(None)
        if why:
            refuse(why)
        mem, disk = free()
        waits = felt()
        states = [j["state"] for j in jobs()]
        print(f"ok memory={mem:.0f} disk={disk:.0f} protected={len(waits)} felt={max(waits.values(), default=0):.0f} running={states.count('running')} waiting={states.count('waiting')}")
        return
    if verb == "start" and len(args) >= 5:
        rev, repair, retry, owner, items = args[0], args[1], args[2], args[3], args[4:]
        if not re.fullmatch(r"[0-9a-f]{40}", rev) or repair not in ("0", "1") or not re.fullmatch(r"[01]|[rs][0-9a-f]{12}", retry) or len(items) > 60 or not re.fullmatch(r"[A-Za-z0-9_-]{1,80}", owner):
            refuse("bad start")
        if not all(ITEM.fullmatch(i) for i in items):
            refuse("bad item")
        jid = hashlib.sha256(" ".join([rev, *items]).encode()).hexdigest()[:12]
        known = load(jid, strict=True) or {}
        if retry in known.get("starts", []) and (known["state"] == "done" or owner in known["owners"] and (known["repair"] or repair == "0")):
            # sent again, with nothing new: needs neither the commit nor a disk to write to
            print(jid)
            return
        if subprocess.run(["git", "-C", REPO, "cat-file", "-e", f"{rev}^{{commit}}"], stderr=subprocess.DEVNULL).returncode:
            refuse(f"{rev} is not here: push it first")
        why = dead(jid)
        if why:
            refuse(why)
        with locked():
            job = load(jid, strict=True)
            # an end that says nothing about the commit, or a time limit, is not kept
            same = job and retry in job.get("starts", [])
            again = job and job["state"] == "done" and not same and (
                retry[0] in "1r" or job["exit"] in ("cancelled", "no-result", "no-room", "no-service", "replaced") or any(rc == 124 for _, rc in job["results"]))
            # (also those that earlier runs have served)
            starts = [*(job or {}).get("starts", []), *([retry] if len(retry) > 1 else [])][-200:]
            if not job or again:
                os.makedirs(f"{JOBS}/{jid}", exist_ok=True)
                open(f"{JOBS}/{jid}/log", "w").close()
                job = {"id": jid, "rev": rev, "items": items, "results": [], "state": "waiting", "tries": 0, "crashes": 0, "owners": [owner],
                       "created": time.time(), "repair": repair == "1", "starts": starts, "why": "its turn"}
                save(job)
            elif job["state"] != "done":
                job["repair"] = job["repair"] or repair == "1"
                job["owners"] = sorted({*job["owners"], owner})
                job["starts"] = starts
                save(job)
            replace(owner, rev)
            open(f"{JOBS}/{jid}/caller-start", "w").close()
        print(jid)
        return
    if verb in ("status", "log", "cancel") and len(args) == 1 + (verb != "log") and all(re.fullmatch(r"[0-9a-f]{12}", a) for a in args):
        # (a caller told "no such job" runs it itself)
        job = load(args[0], strict=True)
        if not job:
            refuse("no such job")
        if verb == "log":
            with open(f"{JOBS}/{job['id']}/log", "rb") as f:
                shutil.copyfileobj(f, sys.stdout.buffer)
            return
        if verb == "cancel":
            with locked():
                job = load(args[0], strict=True)
                if not job:
                    refuse("no such job")
                for name in (f"caller-{args[1]}", "caller-start"):
                    if os.path.exists(f"{JOBS}/{job['id']}/{name}"):
                        os.remove(f"{JOBS}/{job['id']}/{name}")
                if job["state"] == "waiting" and not asked(job["id"], time.time() - 60):
                    job.update(state="done", exit="cancelled", ended=time.time())
                    say(job, "exit=cancelled")
                    save(job)
        if verb == "status":
            with contextlib.suppress(OSError):
                open(f"{JOBS}/{job['id']}/caller-{args[1]}", "w").close()
            if job["state"] != "done" and dead(job["id"]):
                job = load(args[0], strict=True)
                if not job:
                    refuse("no such job")
        if job["state"] == "done":
            print(f"exit={job['exit']}")
        elif job["state"] == "running":
            print("running " + job["items"][min(len(job["results"]), len(job["items"]) - 1)])
        else:
            print("waiting " + job["why"])
        return
    refuse("commands: git push, ping, start, status, log, cancel")


if __name__ == "__main__":
    if sys.argv[1:] == ["serve"]:
        Service().run()
    elif sys.argv[1:] == ["usage"]:
        usage()
    elif sys.argv[1:] == ["alive"]:
        sys.exit(dead(None))
    elif sys.argv[1:] == ["ssh"]:
        front(E("SSH_ORIGINAL_COMMAND", ""))
    else:
        sys.exit(__doc__)
