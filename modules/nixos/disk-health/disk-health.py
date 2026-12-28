"""disk-health: disk and ZFS vdev metrics, and the SMART self-test scheduler.

  disk-health fast      presence of every known disk, ZFS vdevs and scrubs
  disk-health smart     SMART values (sleeping disks are not woken)
  disk-health selftest  one scheduler tick: note results, start one test
  disk-health forget S  a disk taken out for good: stop expecting serial S

`fast` and `smart` print Prometheus text. State (/var/lib/disk-health), one
writer per file: disks.json (smart, forget; under a lock), scrubs.json
(fast), selftests.json (selftest). Why and how: ./default.nix.
"""

import collections
import contextlib
import fcntl
import json
import os
import re
import subprocess
import sys
import time

STATE = os.environ.get("DISK_HEALTH_STATE", "/var/lib/disk-health")
DISKSTATS = "/proc/diskstats"
DAY = 86400

# Vdev states as numbers: one series per disk whose value changes, instead of
# a new series (and a new alert) per state. ./rules.nix spells them out.
VDEV_CODES = {"ONLINE": 0, "AVAIL": 0, "INUSE": 0, "DEGRADED": 1, "FAULTED": 2,
              "OFFLINE": 3, "REMOVED": 4, "UNAVAIL": 5}

# The usual operating maximum of an HDD: nas' WD Reds report 60 or 65, the
# manual of bam's Ultrastar 7K4000 says 60 at the casting. SAS disks only
# report the temperature at which they trip (65-85 C).
HDD_MAX_C = 60

# New errors are reported for this long after the last increase, counted in
# time the exporter ran: errors noted before a week off still alert after it.
NEW_ERRORS_FOR = 3 * DAY

# What the kernel's NVMe driver logs when it resets a disk. One it gives up on
# has size 0 from then on and counts as gone (disk_present).
NVME_RESET = re.compile(r"nvme (nvme\d+): .*(will reset|reset controller|disable controller)")

NOT_A_DISK = re.compile(r"^(zram|zd|loop|ram|md|dm-|mtdblock|nbd|sr|fd|mmcblk)")


# --- helpers ---------------------------------------------------------------

def run(cmd, timeout=60):
    """(exit code, stdout); (None, "") if it cannot run or does not end.

    A process stuck in the kernel on a dead disk ignores SIGKILL, so it is
    left behind instead of waited for: the other disks still get reported.
    """
    try:
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, text=True)
    except OSError:
        return None, ""
    try:
        out, _ = proc.communicate(timeout=timeout)
        return proc.returncode, out
    except subprocess.TimeoutExpired:
        proc.kill()
        print(f"timeout: {' '.join(cmd)}", file=sys.stderr)
        return None, ""


def load(name):
    try:
        with open(f"{STATE}/{name}") as f:
            return json.load(f)
    except FileNotFoundError:
        return {}
    # A damaged file fails the unit: starting over would forget lost disks.


def save(name, data):
    tmp = f"{STATE}/{name}.tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, indent=1, sort_keys=True)
        f.flush()
        os.fsync(f.fileno())
    os.rename(tmp, f"{STATE}/{name}")


@contextlib.contextmanager
def disks_locked():
    with open(f"{STATE}/lock", "w") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        disks = load("disks.json")
        yield disks
        save("disks.json", disks)


class Metrics:
    def __init__(self):
        self.families = {}

    def add(self, name, value, **labels):
        if value is None:
            return
        text = ",".join(
            '%s="%s"' % (k, str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", " "))
            for k, v in labels.items())
        self.families.setdefault(name, []).append(
            f"{name}{{{text}}} {value}" if text else f"{name} {value}")

    def text(self):
        return "".join(f"# TYPE {name} gauge\n" + "\n".join(lines) + "\n"
                       for name, lines in self.families.items())


# --- disks and pools -------------------------------------------------------

def read_pools():
    rc, out = run(["zpool", "status", "-jpP"])
    if not out.strip():
        if rc == 0 or not os.environ.get("DISK_HEALTH_ZFS"):
            return {}
        # Never mistake "cannot ask" for "no pools": the last good file stays
        # and goes stale, which alerts.
        raise SystemExit("zpool status gave no answer")
    return json.loads(out).get("pools", {})


def leaves(node):
    """Leaf vdevs of a pool, whatever section (vdevs, spares, logs, ...)."""
    if not isinstance(node, dict):
        return
    if "vdev_type" in node and not node.get("vdevs"):
        node.setdefault("guid", node["name"])
        yield node
        return
    for value in node.values():
        if isinstance(value, dict):
            yield from leaves(value)


def disk_type(dev):
    if dev["name"].startswith("vd"):
        return "virtual"  # virtio: smartctl cannot open it
    if dev["name"].startswith("nvme"):
        return "nvme"
    return "hdd" if dev.get("rota") else "ssd"


def scan_disks(lsblk, pool_paths, known={}):
    """({serial: disk}, {device path: serial}) from lsblk's JSON tree.

    Removable and USB disks come and go, so they only count once they are pool members.
    """
    disks, by_path = {}, {}
    real = [d for d in lsblk.get("blockdevices", [])
            if d["type"] == "disk" and not NOT_A_DISK.match(d["name"]) and d.get("size")]

    def name(dev):
        return " ".join((dev.get("serial") or dev.get("wwn") or dev["name"]).split())

    def remembered(dev):
        """The name a disk already has here; it keeps that whatever else is
        plugged in."""
        long = f"{name(dev)} {dev.get('wwn') or dev['name']}"
        if long in known:
            return long
        same = known.get(name(dev), {"wwn": None})["wwn"] == (dev.get("wwn") or "")
        return name(dev) if same else None

    def paths(node):
        yield node["path"]
        for child in node.get("children", []):
            yield from paths(child)

    def ignored(dev):
        removable = dev.get("tran") == "usb" or dev.get("rm")
        return removable and not remembered(dev) and not pool_paths & {
            p for path in paths(dev) for p in (path, os.path.realpath(path))}

    real = [d for d in real if not ignored(d)]
    names = [name(d) for d in real]
    for dev in real:
        members = list(paths(dev))
        # /dev/mapper/x is /dev/dm-N to ZFS.
        members += [os.path.realpath(p) for p in members]
        serial = remembered(dev) or name(dev)
        # Cheap adapters give every disk the same serial.
        if serial in disks or not remembered(dev) and names.count(serial) > 1:
            serial += " " + (dev.get("wwn") or dev["name"])
        removable = bool(dev.get("tran") == "usb" or dev.get("rm"))
        for path in members:
            by_path[path] = serial
        disks.setdefault(serial, {
            "path": dev["path"],
            "model": " ".join((dev.get("model") or "unknown").split()),
            "wwn": dev.get("wwn") or "",
            "removable": removable,
            "type": disk_type(dev),
        })
    return disks, by_path


def survey():
    """Present disks, with `pool` and `guid` where they are pool members."""
    pools = read_pools()
    # A spare in use is listed in its raidz, with its real state, and again
    # as INUSE under spares.
    by_guid = {}
    for name, pool in pools.items():
        for leaf in leaves(pool):
            if leaf["state"] != "INUSE" or (name, leaf["guid"]) not in by_guid:
                by_guid[name, leaf["guid"]] = (name, leaf)
    members = list(by_guid.values())
    real = {leaf["guid"]: os.path.realpath(leaf["path"])
            for _, leaf in members if leaf.get("path")}
    _, out = run(["lsblk", "-J", "-b", "-o", "NAME,PATH,TYPE,TRAN,RM,ROTA,SIZE,MODEL,SERIAL,WWN"])
    if not out:
        raise SystemExit("lsblk gave no answer")
    disks, by_path = scan_disks(json.loads(out), set(real.values()), load("disks.json"))
    for disk in disks.values():
        disk.update(pool="", guids=[], scrubbed=False)
    for name, leaf in members:
        serial = by_path.get(real.get(leaf["guid"]))
        # A path can be taken over by another disk (sdX names); only a vdev
        # that ZFS has open proves which disk it is.
        if serial and VDEV_CODES.get(leaf["state"], 5) <= 1:
            disk = disks[serial]
            disk["pool"] = ",".join(sorted(set(filter(None, disk["pool"].split(","))) | {name}))
            disk["guids"].append(leaf["guid"])
            if disk["type"] == "hdd" and leaf["state"] != "AVAIL":
                disk["scrubbed"] = True
    return disks, members, pools, by_path, real


def read_times():
    """{kernel name: {read, write, flush: (completed, seconds spent)}} since boot."""
    with open(DISKSTATS) as f:
        rows = [line.split() for line in f]
    columns = {"read": (3, 6), "write": (7, 10), "flush": (18, 19)}
    return {r[2]: {kind: (int(r[n]), int(r[ms]) / 1000) for kind, (n, ms) in columns.items() if len(r) > ms}
            for r in rows}


def nvme_resets():
    """{controller: log lines about a reset in the last 24 h}, None if the
    journal gives no answer. One reset can write several lines. This boot
    only: the next one may number the disks differently."""
    rc, out = run(["journalctl", "-b", "--since=-24h", "-o", "cat", "--no-pager", "_KERNEL_SUBSYSTEM=nvme"])
    if rc != 0:
        print("no answer from the journal: resets unknown", file=sys.stderr)
        return None
    return collections.Counter(m[1] for m in map(NVME_RESET.match, out.splitlines()) if m)


def left_pool(known, imported, guids):
    """True if the disk's pools are all here and none has it any more
    (replaced or detached): pulling it then is no fault."""
    pools = set(filter(None, known.get("pool", "").split(",")))
    if known.get("removable") and not pools & imported:
        return True  # a USB pool that was exported
    return bool(pools) and pools <= imported and not guids & set(known.get("guids", []))


# --- fast ------------------------------------------------------------------

def fast(now):
    present, members, pools, by_path, real = survey()
    imported = set(pools)
    known = load("disks.json")
    guids = {leaf["guid"] for _, leaf in members}
    m = Metrics()
    owner = {g: s for s, d in known.items() for g in d.get("guids", [])}
    times = read_times()
    resets = nvme_resets() if any(d["type"] == "nvme" for d in present.values()) else None

    for serial in sorted(set(present) | set(known)):
        here = present.get(serial)
        disk = here or known[serial]
        if not here and (disk.get("retired") or left_pool(disk, imported, guids)):
            continue
        # An offlined or faulted member still belongs to its pool.
        pool = disk["pool"] or known.get(serial, {}).get("pool", "")
        if left_pool(known.get(serial, {}), imported, guids):
            pool = disk["pool"]
        m.add("disk_info", 1, serial=serial, model=disk["model"], wwn=disk["wwn"],
              type=disk["type"], pool=pool)
        m.add("disk_present", int(bool(here)), serial=serial)
        if here and here["type"] == "nvme" and resets is not None:
            # /dev/nvme0n1 is on the controller nvme0
            controller = re.match(r"nvme\d+", os.path.basename(here["path"]))[0]
            m.add("disk_resets_24h", resets[controller], serial=serial)
        # Only pool members have siblings to compare with (disk-slow).
        if here and here["pool"]:
            for kind, (done, seconds) in times.get(os.path.basename(here["path"]), {}).items():
                plural = "flushes" if kind == "flush" else f"{kind}s"
                m.add(f"disk_io_{plural}_total", done, serial=serial, pool=pool, type=here["type"])
                m.add(f"disk_io_{kind}_seconds_total", seconds, serial=serial, pool=pool, type=here["type"])

    for pool, leaf in members:
        vdev = os.path.basename(leaf.get("path") or leaf["name"])
        serial = owner.get(leaf["guid"]) or by_path.get(real.get(leaf["guid"])) or vdev
        model = (present.get(serial) or known.get(serial) or {}).get("model", "unknown")
        labels = {"pool": pool, "serial": serial, "vdev": vdev, "model": model}
        m.add("zfs_vdev_state_code", VDEV_CODES.get(leaf["state"], 5), **labels)
        for kind in ("read", "write", "checksum"):
            m.add("zfs_vdev_errors", leaf.get(f"{kind}_errors"), **labels, type=kind)

    scrubs = load("scrubs.json")
    before = json.dumps(scrubs, sort_keys=True)
    for name, pool in pools.items():
        scan = pool.get("scan_stats", {})
        entry = scrubs.setdefault(name, {"seen": now})
        if entry.get("guid", pool["pool_guid"]) != pool["pool_guid"]:
            entry = scrubs[name] = {"seen": now}  # a new pool of the same name
        entry["guid"] = pool["pool_guid"]
        # A running scan or a resilver replaces the last scrub's numbers.
        if scan.get("function") == "SCRUB" and scan.get("state") == "FINISHED":
            entry.update(end=int(scan["end_time"]), errors=int(scan["errors"]),
                         repaired=int(scan["processed"]))
        # Never scrubbed: counted from when the pool was first seen.
        m.add("zfs_scrub_last_end_timestamp_seconds", entry.get("end", entry["seen"]), pool=name)
        m.add("zfs_scrub_errors", entry.get("errors"), pool=name)
        m.add("zfs_scrub_repaired_bytes", entry.get("repaired"), pool=name)
        m.add("zfs_pool_data_errors", pool.get("error_count", 0), pool=name)
    if json.dumps(scrubs, sort_keys=True) != before:
        save("scrubs.json", scrubs)

    m.add("disk_health_last_run_timestamp_seconds", now, part="fast")
    return m.text()


# --- smart -----------------------------------------------------------------

def parse_smart(j):
    """The few values we keep, from smartctl's JSON of a SAS, SATA or NVMe disk.

    `uncorrected` and `delayed` are dicts of counters: one that is missing
    from a single reading keeps its old value (see merge), or its return
    would look like new errors.
    """
    r = {"uncorrected": {}, "delayed": {}}
    if "passed" in j.get("smart_status", {}):
        r["passed"] = int(j["smart_status"]["passed"])
    temp = j.get("temperature", {})
    if temp.get("current"):
        r["temperature"] = temp["current"]
    hdd = bool(j.get("rotation_rate"))
    limit = temp.get("op_limit_max") or temp.get("drive_trip")
    if hdd:
        limit = min(limit or HDD_MAX_C, HDD_MAX_C)
    r["temperature_limit"] = limit
    r["power_on_hours"] = j.get("power_on_time", {}).get("hours")
    r["wear"] = j.get("endurance_used", {}).get("current_percent")

    # SAS
    r["defects"] = j.get("scsi_grown_defect_list")
    r["pending"] = j.get("scsi_pending_defects", {}).get("count")
    for kind, log in j.get("scsi_error_counter_log", {}).items():
        r["uncorrected"][kind] = log["total_uncorrected_errors"]
        r["delayed"][kind] = (log["errors_corrected_by_eccdelayed"]
                              + log["errors_corrected_by_rereads_rewrites"])

    # SATA
    attrs = {a["id"]: a["raw"]["value"] for a in j.get("ata_smart_attributes", {}).get("table", [])}
    r["defects"] = attrs.get(5, r["defects"])
    r["pending"] = attrs.get(197, r["pending"])
    if 198 in attrs:
        r["uncorrected"]["offline"] = attrs[198]
    reported = attrs.get(187)
    for page in j.get("ata_device_statistics", {}).get("pages", []):
        for stat in page.get("table", []):
            if reported is None and stat["name"] == "Number of Reported Uncorrectable Errors":
                reported = stat.get("value")
    if reported is not None:
        r["uncorrected"]["reported"] = reported

    # NVMe
    health = j.get("nvme_smart_health_information_log", {})
    if "media_errors" in health:
        r["uncorrected"]["media"] = health["media_errors"]
    r["wear"] = health.get("percentage_used", r["wear"])

    # The newest result of each kind counts: a short test that passes says
    # nothing about the surface a long one could not read.
    newest = {}
    for kind, result in test_log(j):
        if kind != "other" and result in ("ok", "failed"):
            newest.setdefault(kind, result)
    if newest:
        r["selftest_failed"] = int("failed" in newest.values())
    return {k: v for k, v in r.items() if v is not None}


def test_entries(j):
    """The disk's own self-test log, newest first."""
    if "nvme_self_test_log" in j:
        return j["nvme_self_test_log"].get("table", [])
    if "ata_smart_self_test_log" in j:
        log = j["ata_smart_self_test_log"]
        return (log.get("extended") or log.get("standard") or {}).get("table", [])
    return [j[f"scsi_self_test_{i}"] for i in range(20) if f"scsi_self_test_{i}" in j]


def number(entry, key):
    value = entry.get(key)
    return value.get("value", -1) if isinstance(value, dict) else -1


def test_log(j):
    """(kind, result) pairs, newest first: short, long or other; ok, failed,
    aborted or running."""
    out = []
    for e in test_entries(j):
        if "self_test_result" in e:  # NVMe base spec, figure "Self-test Result"
            code, failed, running = number(e, "self_test_result"), (5, 6, 7), None
            kind = number(e, "self_test_code")
        elif "status" in e:  # ATA: the high nibble; the low one is progress
            code, failed, running = number(e, "status") >> 4, range(3, 9), 15
            kind = number(e, "type") & 127  # 128 = captive
        else:  # SCSI SPC, "self-test results" log page
            code, failed, running = number(e, "result"), range(3, 8), 15
            kind = {5: 1, 6: 2}.get(number(e, "code"), number(e, "code"))  # foreground
        out.append(({1: "short", 2: "long"}.get(kind, "other"),
                    "ok" if code == 0 else "failed" if code in failed
                    else "running" if code == running else "aborted"))
    return out


def test_running(j):
    """None, or the kind of the running test ("unknown": SATA does not tell)."""
    operation = j.get("nvme_self_test_log", {}).get("current_self_test_operation", {}).get("value")
    if operation:
        return {1: "short", 2: "long"}.get(operation, "other")
    if j.get("ata_smart_data", {}).get("self_test", {}).get("status", {}).get("value", 0) >> 4 == 15:
        return "unknown"
    return next((kind for kind, result in test_log(j)[:1] if result == "running"), None)


def merge(old, new):
    out = {**old, **new}
    for key in ("uncorrected", "delayed"):
        out[key] = {**old.get(key, {}), **new.get(key, {})}
    return out


def counters(values):
    """The counts whose growth means lost sectors."""
    out = {f"uncorrected {k}": n for k, n in values.get("uncorrected", {}).items()}
    return out | {k: values[k] for k in ("defects", "pending") if k in values}


def track_growth(disk, old, new):
    """Remember where a counter stood before it last started to grow.

    Kept here and not computed by the alert rule, so that errors from a time
    without samples (a laptop, a server in repair) are seen too, and a
    counter that shows up for the first time is not taken for new errors.
    """
    growth = disk.setdefault("growth", {})
    before = counters(old)
    for key, value in counters(new).items():
        if key in before and value > before[key]:
            growth.setdefault(key, {"from": before[key]})["shown"] = 0
        if key in growth:
            growth[key]["from"] = min(growth[key]["from"], value)


def expire_growth(disk, now):
    ran = max(0, min(now - disk.get("last_run", now), 3600))  # the timer's 30 min and some slack
    disk["last_run"] = now
    for key, g in list(disk.get("growth", {}).items()):
        g["shown"] += ran
        if g["shown"] > NEW_ERRORS_FOR:
            del disk["growth"][key]


def smartctl(path, *args):
    """("ok"|"asleep"|"error", JSON). 3 is our own exit code for standby."""
    rc, out = run(["smartctl", "-n", "standby,3", "-j", *args, path], timeout=60)
    if rc == 3:
        return "asleep", {}
    try:
        return "ok", json.loads(out)
    except ValueError:
        return "error", {}


READ = ("-i", "-H", "-A", "-c", "-l", "error", "-l", "selftest", "-l", "devstat",
        "-l", "scttemp")


def smart(now):
    present, members, pools, _, _ = survey()
    imported = set(pools)
    readings = {s: smartctl(d["path"], *READ) for s, d in present.items()
                if d["type"] != "virtual"}
    guids = {leaf["guid"] for _, leaf in members}
    m = Metrics()
    with disks_locked() as known:
        for serial, disk in present.items():
            old = known.setdefault(serial, {"contact": now})
            left = left_pool(old, imported, guids)
            if disk["pool"]:
                old.pop("retired", None)
            elif left:
                old["retired"] = True
            if disk["pool"] or left or "pool" not in old:
                old.update(pool=disk["pool"], guids=disk["guids"])
            old.update({k: disk[k] for k in ("model", "wwn", "type", "removable")})

            if disk["type"] == "virtual":
                continue
            expire_growth(old, now)
            how, j = readings[serial]
            if how == "ok" and j.get("smart_support", {}).get("available") is False \
                    and "values" not in old:
                old["virtual"] = True
                continue
            try:
                new = parse_smart(j) if how == "ok" else {}
            except (KeyError, TypeError, AttributeError) as e:
                # Only this disk goes stale, not all of them.
                print(f"{serial}: unexpected smartctl output: {e!r}", file=sys.stderr)
                new = {}
            if "passed" in new:
                values = merge(old.get("values", {}), new)
                track_growth(old, old.get("values", {}), values)
                old["values"] = values
                if test_supported(j):
                    old.setdefault("testable_since", now)
                old.pop("virtual", None)
            if how == "asleep" or "passed" in new:
                old["contact"] = now
            elif old.get("virtual"):
                continue
            emit_smart(m, serial, old)
        for serial in [s for s, d in known.items()
                       if s not in present and (d.get("retired") or left_pool(d, imported, guids))]:
            del known[serial]
    tests = load("selftests.json")
    scrubbed = scrubbed_disks(present)
    for serial in present:
        for kind in ("short",) if serial in scrubbed else ("short", "long"):
            # None passed yet: counted from when we first saw the disk.
            m.add("disk_selftest_ok_timestamp_seconds",
                  tests.get(serial, {}).get("ok", {}).get(kind, known.get(serial, {}).get("testable_since")),
                  serial=serial, kind=kind)
    m.add("disk_health_last_run_timestamp_seconds", now, part="smart")
    return m.text()


def emit_smart(m, serial, disk):
    v = disk.get("values", {})
    m.add("disk_smart_last_contact_timestamp_seconds", disk["contact"], serial=serial)
    m.add("disk_smart_passed", v.get("passed"), serial=serial)
    m.add("disk_selftest_failed", v.get("selftest_failed"), serial=serial)
    m.add("disk_temperature_celsius", v.get("temperature"), serial=serial)
    m.add("disk_temperature_limit_celsius", v.get("temperature_limit"), serial=serial)
    m.add("disk_power_on_hours", v.get("power_on_hours"), serial=serial)
    m.add("disk_wear_percent", v.get("wear"), serial=serial)
    m.add("disk_defect_sectors", v.get("defects"), serial=serial)
    m.add("disk_pending_sectors", v.get("pending"), serial=serial)
    for key in ("uncorrected", "delayed"):
        if v.get(key):
            name = "disk_uncorrected_errors" if key == "uncorrected" else "disk_delayed_corrected_errors"
            m.add(name, sum(v[key].values()), serial=serial)
    new = dict.fromkeys((k.split()[0] for k in counters(v)), 0)
    for key, g in disk.get("growth", {}).items():
        new[key.split()[0]] += counters(v)[key] - g["from"]
    for kind, n in new.items():
        m.add("disk_new_errors", n, serial=serial, kind=kind)


# --- self-tests ------------------------------------------------------------

DUE = {"short": 7 * DAY, "long": 30 * DAY}
RETRY = DAY  # after a test that was refused or never finished
GIVE_UP = 3 * DAY  # the slowest disk here estimates 23 h


def test_supported(j):
    if "nvme_optional_admin_commands" in j:
        return bool(j["nvme_optional_admin_commands"].get("self_test"))
    if "ata_smart_data" in j:
        return bool(j["ata_smart_data"].get("capabilities", {}).get("self_tests_supported"))
    return j.get("smart_support", {}).get("available", False)


def long_seconds(j):
    """The disk's own estimate for a long test, None if it gives none."""
    minutes = j.get("ata_smart_data", {}).get("self_test", {}).get("polling_minutes", {}).get("extended")
    return minutes * 60 if minutes else j.get("scsi_extended_self_test_seconds")


def fits(seconds, now, next_backup):
    """Long tests end before the next backup where that is possible at all
    (an 8 TB disk can need 23 h)."""
    if next_backup is None or seconds is None or seconds > 20 * 3600:
        return True
    return now + seconds < next_backup


def scrubbed_disks(present):
    """Pool HDDs get no long test: the monthly scrub reads all their data, and
    checks it. On a busy pool a long test runs for days, and raidz waits for
    its slowest disk: bam's disk under test needed 144 ms a read, the others
    50 to 58 (2026-12). Spares, and disks of a pool that is not imported, are
    not scrubbed and keep it."""
    return {s for s, d in present.items() if d["scrubbed"]}


def next_due(tests, serials, now, scrubbed=frozenset()):
    """The most overdue (serial, kind); short tests go first."""
    for kind in ("short", "long"):
        due = [(t.get("ok", {}).get(kind, 0), s) for s in serials
               for t in [tests.get(s, {})]
               if not (kind == "long" and s in scrubbed)
               and now - t.get("ok", {}).get(kind, 0) >= DUE[kind]
               and now >= t.get("retry", {}).get(kind, 0)]
        for _, serial in sorted(due):
            yield serial, kind


def scanning(pools):
    return any(p.get("scan_stats", {}).get("state") == "SCANNING"
               and p["scan_stats"].get("scrub_pause", "0") == "0" for p in pools.values())


BORG_SERVE = r"[.]borg-wrapped( .*)? serve"


def backup_running():
    _, units = run(["systemctl", "list-units", "--plain", "--no-legend",
                    "--state=active,activating", "borgbackup-job-*.service"])
    # Other machines' backups to here. Nix wraps borg, so its process is
    # `python .../.borg-wrapped serve` (as in ../borgbackup-resume).
    rc, _ = run(["pgrep", "-f", BORG_SERVE])
    return bool(units.strip()) or rc == 0


def next_backup_start():
    _, out = run(["systemctl", "list-timers", "-o", "json", "borgbackup-job-*.timer"])
    try:
        times = [t["next"] / 1e6 for t in json.loads(out) if t.get("next")]
    except ValueError:
        return None
    return min(times, default=None)


def on_battery():
    return run(["systemd-ac-power"])[0] == 1


def selftest(now):
    present, _, pools, _, _ = survey()
    tests = load("selftests.json")
    try:
        tick(now, present, tests, scanning(pools))
    finally:
        save("selftests.json", tests)


def tick(now, present, tests, scan):
    running = tests.get("running")
    battery = on_battery()
    scrubbed = scrubbed_disks(present)
    if running:
        serial, kind = running["serial"], running["kind"]
        entry = tests.setdefault(serial, {})
        retry = entry.setdefault("retry", {})
        disk = present.get(serial)
        how, j = smartctl(disk["path"], *READ) if disk else ("error", {})
        now_running = test_running(j)
        logged, result = (test_log(j) or [(kind, "aborted")])[0]
        finished = (test_entries(j)[:1] not in ([], [running["before"]])
                    and result != "running")
        ours = not finished and now_running in (kind, "unknown") and now - running["started"] < GIVE_UP
        if how == "ok" and ours:
            unwanted = kind == "long" and serial in scrubbed
            if battery or scan or unwanted:
                why = "on battery" if battery else "scrub" if scan else "its pool is scrubbed"
                print(f"{serial}: stopping the {kind} test ({why})")
                rc, _ = run(["smartctl", "-X", disk["path"]])
                if rc is None or rc & 0b111:
                    print(f"{serial}: not stopped (smartctl exit {rc}), trying again")
                    return
                del tests["running"]  # due again as soon as that is over
            return
        if how != "ok" and now - running["started"] < GIVE_UP:
            return  # asleep, unreadable or unplugged for now
        # Someone else's test, or one that never ends, is left alone.
        if not finished or logged != kind:
            result = "not logged"
        print(f"{serial}: {kind} test: {result}")
        if result in ("ok", "failed"):
            # A failed one is reported from the disk's log (disk_selftest_failed)
            # and is not repeated before its time.
            entry.setdefault("ok" if result == "ok" else "bad", {})[kind] = now
            retry[kind] = now + (0 if result == "ok" else DUE[kind])
        else:
            retry[kind] = now + RETRY
        del tests["running"]

    if battery or scan or backup_running():
        return
    backup = next_backup_start()
    for serial, kind in next_due(tests, present, now, scrubbed):
        path = present[serial]["path"]
        how, j = smartctl(path, *READ)
        entry = tests.setdefault(serial, {})
        if how == "asleep":
            continue
        if how != "ok" or not test_supported(j):
            entry.setdefault("retry", {})[kind] = now + RETRY
            continue
        if test_running(j):  # started by hand, or stuck
            entry.setdefault("retry", {})[kind] = now + RETRY
            continue
        if kind == "long" and not fits(long_seconds(j), now, backup):
            continue
        rc, _ = run(["smartctl", "-t", kind, path])
        if rc is None or rc & 0b111:  # bad call, no device, command refused
            print(f"{serial}: {kind} test refused (smartctl exit {rc})")
            entry.setdefault("retry", {})[kind] = now + RETRY
            continue
        print(f"{serial}: {kind} test started")
        tests["running"] = {"serial": serial, "kind": kind, "started": now,
                            "before": (test_entries(j) or [None])[0]}
        return


def forget(serial):
    with disks_locked() as known:
        if known.pop(serial, None) is None:
            raise SystemExit(f"unknown serial {serial!r}; known: {', '.join(sorted(known))}")
    print(f"{serial} is no longer expected (it comes back if it is still plugged in)")


def main(argv):
    now = int(time.time())
    if argv[:1] == ["fast"]:
        sys.stdout.write(fast(now))
    elif argv[:1] == ["smart"]:
        sys.stdout.write(smart(now))
    elif argv[:1] == ["selftest"]:
        selftest(now)
    elif argv[:1] == ["forget"] and len(argv) == 2:
        forget(argv[1])
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
