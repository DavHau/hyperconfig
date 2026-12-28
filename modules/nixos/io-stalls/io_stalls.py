"""Records who used the disks while an fsync hung (header of ./default.nix).

One thread writes 4 KiB and fsyncs it, like any service with a database. The
main thread never touches the disk: it reads /proc, keeps the last figures in
memory and writes to a tmpfs, so it still sees what happens while every
write to the disk waits.
"""
import argparse
import collections
import glob
import heapq  # noqa: F401  Counter.most_common loads it, else during the first hang
import json
import os
import re
import threading
import time

# Kernel functions that say what a blocked task waits for.
GENERIC = re.compile(r"^(__|io_schedule|schedule|cv_|.*wait_common|0x)")


def read(path):
    try:
        # Process names are any bytes.
        with open(path, errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def owner(cgroup):
    """The unit a process belongs to; a container or a user as a whole."""
    path = cgroup.strip().split("::")[-1]
    m = re.search(r"/(container@[^/]+)\.service|/(user-\d+)\.slice", path)
    if m:
        return m[1] or m[2]
    units = [p for p in path.split("/") if p.endswith((".service", ".scope"))]
    return units[0] if units else (path if path != "/" else "kernel")


def process_io(proc, owners):
    """pid -> (owner, bytes read, bytes written, parent). /proc/<pid>/io counts
    ZFS writes; the cgroups' io.stat does not name their writer."""
    out = {}
    for path in glob.glob(f"{proc}/[0-9]*/io"):
        base = os.path.dirname(path)
        fields = dict(re.findall(r"^(\w+): (\d+)$", read(path), re.M))
        if "read_bytes" not in fields:
            continue
        pid = os.path.basename(base)
        if pid not in owners:
            owners[pid] = owner(read(f"{base}/cgroup"))
        stat = read(f"{base}/stat")
        parent = stat[stat.rfind(")") + 2:].split()[1:2]
        out[pid] = (owners[pid], int(fields["read_bytes"]), int(fields["write_bytes"]), parent[0] if parent else "0")
    for pid in [p for p in owners if p not in out]:
        del owners[pid]
    return out


def used(before, after):
    """owner -> [bytes read, bytes written] between two process_io()."""
    total = collections.defaultdict(lambda: [0, 0])
    # The kernel adds an ended child's lifetime figures to whoever reaps it:
    # what it had before the window is no news.
    reaped = collections.defaultdict(lambda: [0, 0])
    for pid, (_, r, w, parent) in before.items():
        if pid in after:
            continue
        while parent not in after and parent in before:
            parent = before[parent][3]
        reaped[parent][0] += r
        reaped[parent][1] += w
    for pid, (who, r, w, _) in after.items():
        # A process that started in between counts from 0.
        r0, w0 = before[pid][1:3] if pid in before else (0, 0)
        if r < r0 or w < w0:
            r0 = w0 = 0  # the pid was used again
        total[who][0] += max(r - r0 - reaped[pid][0], 0)
        total[who][1] += max(w - w0 - reaped[pid][1], 0)
    return total


def disks(proc):
    out = {}
    for line in read(f"{proc}/diskstats").splitlines():
        f = line.split()
        if re.fullmatch(r"nvme\d+n\d+|sd[a-z]+|vd[a-z]+|mmcblk\d+", f[2]):
            n = [int(x) for x in f[3:]] + [0] * 17
            # reads, ms reading, writes, ms writing, flushes, ms flushing
            out[f[2]] = (n[0], n[3], n[4], n[7], n[15], n[16])
    return out


def disk_figures(before, after, seconds):
    out = {}
    for name, now in after.items():
        d = [a - b for a, b in zip(now, before.get(name, now))]
        if d[0] + d[2] + d[4] == 0:
            continue
        per = lambda ms, n: round(ms / n, 2) if n > 0 else 0
        out[name] = {
            "reads_per_s": round(d[0] / seconds), "ms_per_read": per(d[1], d[0]),
            "writes_per_s": round(d[2] / seconds), "ms_per_write": per(d[3], d[2]),
            "ms_per_flush": per(d[5], d[4]),
        }
    return out


def pressure(proc):
    out = {}
    for what in ("cpu", "io", "memory"):
        for kind, avg in re.findall(r"^(some|full) avg10=([\d.]+)", read(f"{proc}/pressure/{what}"), re.M):
            out[f"{what}_{kind}"] = float(avg)
    return out


def blocked(proc, limit=6):
    """What tasks in uninterruptible sleep wait for, most frequent first."""
    seen = collections.Counter()
    for path in glob.glob(f"{proc}/[0-9]*/task/[0-9]*/stat"):
        stat = read(path)
        end = stat.rfind(")")
        if stat[end + 2:end + 3] != "D":
            continue
        frames = [x.split("+")[0].split()[-1] for x in read(path[:-4] + "stack").splitlines() if x.strip()]
        frames = [x for x in frames if not GENERIC.match(x)][:3]
        seen[f"{stat[stat.find('(') + 1:end]}: {' < '.join(frames) or '?'}"] += 1
    return dict(seen.most_common(limit))


def top(total, index, seconds, limit=5):
    best = sorted(((v[index] / seconds / 1e6, k) for k, v in total.items()), reverse=True)
    return {k: round(v, 1) for v, k in best[:limit] if v >= 0.1}


class Probe(threading.Thread):
    """Writes and fsyncs every `interval` s. `since` is when the running
    attempt began, None between two."""

    def __init__(self, path, interval):
        super().__init__(daemon=True)
        self.path, self.interval = path, interval
        self.since = None
        self.done = collections.deque()  # (start, seconds)
        self.error = None

    def run(self):
        try:
            self.since = start = time.monotonic()
            fd = os.open(self.path, os.O_WRONLY | os.O_CREAT, 0o600)
            while True:
                os.pwrite(fd, os.urandom(4096), 0)
                os.fsync(fd)
                seconds = time.monotonic() - start
                # In this order: else a tick in between sees the same wait
                # both ended and running.
                self.since = None
                self.done.append((start, seconds))
                time.sleep(self.interval)
                self.since = start = time.monotonic()
        except OSError as e:
            self.error = e


class Recorder:
    def __init__(self, proc, threshold, out):
        self.proc, self.threshold, self.out = proc, threshold, out
        self.owners = {}
        # The last two samples: a record starts at the older one, so it always
        # covers some seconds from before the hang, where its cause may lie.
        self.bases = collections.deque([self.sample()], maxlen=2)
        self.stall = None
        self.count = self.probes = 0
        self.seconds = self.probe_seconds = 0.0
        self.last = None

    def sample(self):
        return time.monotonic(), process_io(self.proc, self.owners), disks(self.proc)

    def tick(self, since, done):
        """`since`: start of the fsync still running. `done`: finished ones."""
        now = time.monotonic()
        hung = False
        for start, seconds in done:
            self.probes += 1
            self.probe_seconds += seconds
            if seconds >= self.threshold:
                self.finish(start, seconds)
                hung = True
        if hung:
            # Only a new one: the next hang may come before the next sample,
            # and must not be blamed on who wrote during this one. After the
            # loop: all waits that ended in it share the window.
            self.bases.clear()
            self.bases.append(self.sample())
        if since is not None and now - since >= self.threshold and self.stall is None:
            self.stall = self.evidence()
            # Now, not only at the end: a hang may end in a reset.
            self.log("fsync hangs", now - since, self.stall)
        elif since is None and now - self.bases[-1][0] >= 10:
            self.bases.append(self.sample())

    def evidence(self):
        return {"pressure": pressure(self.proc), "blocked": blocked(self.proc)}

    def finish(self, start, seconds):
        # A wait that ended between two ticks has no evidence from its middle.
        found = self.stall or self.evidence()
        self.count += 1
        self.seconds += seconds
        self.last = self.log("fsync hung", seconds, found)
        self.stall = None

    def log(self, event, seconds, found):
        t0, before, disks0 = self.bases[0]
        t1, after, disks1 = self.sample()
        span = max(t1 - t0, 0.001)
        total = used(before, after)
        record = {
            "event": event, "seconds": round(seconds, 1),
            "at": time.strftime("%H:%M:%S"), "over_s": round(span, 1),
            "writers_mb_s": top(total, 1, span), "readers_mb_s": top(total, 0, span),
            "disks": disk_figures(disks0, disks1, span), **found,
        }
        print(json.dumps(record), flush=True)
        return record

    def write(self, since):
        """Metrics; a wait still running counts, so a hang that never ends shows."""
        lines = []

        def add(name, kind, value, labels=""):
            lines.append(f"# TYPE {name} {kind}\n{name}{labels} {value}")

        add("io_stall_probes_total", "counter", self.probes)
        add("io_stall_probe_seconds_total", "counter", round(self.probe_seconds, 3))
        add("io_stalls_total", "counter", self.count)
        add("io_stall_seconds_total", "counter", round(self.seconds, 3))
        add("io_stall_running_seconds", "gauge", round(time.monotonic() - since, 1) if since is not None else 0)
        if self.last:
            first = lambda d: re.sub(r'["\\\n]', "_", next(iter(d), "nobody"))
            add("io_stall_last_seconds", "gauge", self.last["seconds"],
                '{writer="%s",reader="%s"}' % (first(self.last["writers_mb_s"]), first(self.last["readers_mb_s"])))
        with open(self.out + ".tmp", "w") as f:
            f.write("\n".join(lines) + "\n")
        os.rename(self.out + ".tmp", self.out)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--probe", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--threshold", type=float, default=5)
    p.add_argument("--interval", type=float, default=5)
    a = p.parse_args()
    probe = Probe(a.probe, a.interval)
    recorder = Recorder("/proc", a.threshold, a.out)
    probe.start()
    written = 0
    while probe.error is None:
        time.sleep(1)
        done = []
        while probe.done:
            done.append(probe.done.popleft())
        since = probe.since
        recorder.tick(since, done)
        if done or time.monotonic() - written >= 15:
            recorder.write(since)
            written = time.monotonic()
    raise SystemExit(f"probe: {probe.error}")


if __name__ == "__main__":
    main()
