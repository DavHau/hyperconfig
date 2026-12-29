"""patch-watch: is any host we operate running a kernel with a known fix or
a known exploit? Deterministic, no LLM (../patch-watch.nix has the why, the
schedule and the alerts).

  check      read the feeds and every host's running kernel, update the
             findings, start patch-alarm.service for the ones due
  status     the findings and hosts, for people
  task       the findings as JSON, for the patch-alarm run's prompt
  metrics    the findings as JSON, for the host's exporter (export)
  mitigate KEY --days N --what TEXT [--persistent]
             a mitigation is in place on the host: no new runs and no page
             until then, at most MITIGATE_MAX days after the finding was
             first seen. Void once the host rebooted (a live block is gone)
             unless --persistent (it is in the host's config).
  blocked KEY TEXT
             what stands in the way; shown in the page to Dave
  not-affected KEY --why TEXT
             refused while a fixed version exists in any series (then:
             update), unless the record is not the kernel CNA's and names
             none in the host's own; void once another appears, when the
             host runs an older kernel or another series, and after 30 days
  forget HOST
             a host that left its clan's inventory with findings open is
             really gone (checked: off, or no longer ours)
  packages DIR
             <clan>__<host>.pkgs of the spaces' hosts (sec-collect inventory)
  collect    (piped into a space, as its user) the hosts of its clans
  export     (on the host, as root) metrics' JSON on stdin, checked, as a
             Prometheus text file

Findings, by key:
  exploited:<host>:<cve>  critical: the running kernel is in the affected
                          range of a kernel CVE that is in CISA's KEV or has
                          a known public exploit
  behind:<host>           a newer release of the running series has been out
                          for longer than behind_hours (counted from the
                          first newer release: counting from the newest
                          would start again with every release)
  eol:<host>              the running series gets no fixes any more
  unknown:<host>          not reached for unknown_hours (laptops: none, they
                          are only reported as unknown)
  unresolved:<host>:<cve> an exploited kernel CVE whose record does not say
                          whether that kernel is affected: an agent judges;
                          unresolved:<cve> when there is no usable record
  channel:<channel>       no push for channel_hours
  source:<name>           a feed or host list not read for stale_hours
A finding is closed only by a check that shows it false: an unreachable
host keeps its findings, with the last kernel it was seen on. Another
clan's host is `<clan>/<name>`, so it never stands for one of ours.

Everything from outside (feeds, hosts) is reduced to CVE ids, versions,
dates and names of a fixed shape before it is stored; no feed text reaches
the prompt, the metrics or a command.
"""

import argparse
import fcntl
import html
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from email.utils import parsedate_to_datetime

H = 3600
D = 86400
UA = "hyperconfig-patch-watch/1"
MAX_BYTES = 64 << 20
MAX_ANSWER = 16 << 20  # of a host or space
LINUX_CNA = "416baaa9-dc9f-4396-8d5f-8c081fb06d67"

CVE = re.compile(r"CVE-(?:19|20)\d\d-\d{4,7}")
VERSION = re.compile(r"(\d{1,3})\.(\d{1,4})(?:\.(\d{1,5}))?")
UNAME = re.compile(r"\d{1,3}\.\d{1,4}[A-Za-z0-9._+-]{0,50}")
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,62}")
EXPLOIT = re.compile(r"\bPoCs?\b|proof[- ]of[- ]concept|\bexploit(?:s|ed|ation)?\b|\breproducer\b", re.I)

RETRY_FAILED = 30 * 60  # doubled each time, up to RETRY
RETRY = {"critical": 2 * H, "high": 12 * H}
RETRY_BLOCKED = {"critical": 6 * H, "high": 24 * H}  # a run said what stands in the way
MIN_GAP = 10 * 60
MITIGATE_MAX = {"critical": 7, "high": 14}
NOT_AFFECTED_DAYS = 30
MAX_POSTS = 60
MAX_RECORDS = 60
MAX_HOSTS = 100  # per space
MAX_FINDINGS = 500  # exported
FEED_BUDGET = 150  # seconds per feed, so one that hangs costs only itself
FEEDS_BUDGET = 720  # and all together: below the unit's timeout
# known answers, so a feed whose format changed is a stale one, not a quiet one
NVD_CANARY = "CVE-2026-31431"  # in KEV: NVD must show it as exploited
OSS_CANARY = "2026/04/29"  # the day that one was posted
POST = r'<a href="(\d{1,3})">'

DEFAULTS = {
    "behind_hours": 48, "channel_hours": 72, "unknown_hours": 3, "stale_hours": 12,
    "page_critical_hours": 12, "page_hours": 48, "max_starts_per_day": 12,
}


def log(msg):
    print(f"patch-watch: {msg}", file=sys.stderr)


def ver(s):
    """(6, 18, 68) of 6.18.68, 6.18.68-foo, 6.18 (= 6.18.0); None if it is none."""
    m = VERSION.match(s) if isinstance(s, str) else None
    return tuple(int(x or 0) for x in m.groups()) if m else None


def vstr(v):
    return f"{v[0]}.{v[1]}.{v[2]}" if v[2] else f"{v[0]}.{v[1]}"


def iso(t):
    return datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%MZ") if t else "never"


# ---- feeds ------------------------------------------------------------------

class Net:
    """The feeds' only way out; the tests replace it with recorded answers."""

    deadline = None

    def left(self):
        left = 30 if self.deadline is None else self.deadline - time.monotonic()
        if left <= 0:
            raise TimeoutError("this feed's time is up")
        return min(30, left)

    def request(self, url, method="GET"):
        req = urllib.request.Request(url, headers={"User-Agent": UA}, method=method)
        with urllib.request.urlopen(req, timeout=self.left()) as r:
            body = b""
            while method != "HEAD":
                self.left()
                part = r.read1(1 << 20)
                if not part:
                    break
                body += part
                if len(body) > MAX_BYTES:
                    raise ValueError("answer too large")
            size = r.headers.get("Content-Length")
            if method != "HEAD" and size is not None and int(size) != len(body):
                raise ValueError("answer cut short")
            return body, r.headers.get("Last-Modified")

    def json(self, url):
        return json.loads(self.request(url)[0])

    def text(self, url):
        return self.request(url)[0].decode("utf-8", "replace")

    def modified(self, url):
        """Last-Modified as unix time; None when the file does not exist."""
        try:
            lm = self.request(url, "HEAD")[1]
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return None
            raise
        return parsedate_to_datetime(lm).timestamp()

    def pause(self):
        for _ in range(7):  # NVD: 5 requests in 30 s
            time.sleep(1)


def feed_releases(feeds, net, cfg, now):
    out = {}
    for r in net.json("https://www.kernel.org/releases.json")["releases"]:
        s = str(r["version"])
        if not VERSION.fullmatch(s):
            continue  # linux-next, -rc
        v = ver(s)
        out[f"{v[0]}.{v[1]}"] = {"latest": list(v), "eol": r["iseol"] is True}
    if sum(not s["eol"] for s in out.values()) < 3:
        raise ValueError("fewer than 3 live series")
    for name, old in feeds["series"].items():
        s = out.get(name)
        if s is None:
            # left out once: nothing new; for a day: no longer maintained
            gone = old.get("gone") or now
            out[name] = dict(old, gone=gone, eol=old["eol"] or now - gone > D)
        elif old["latest"] > s["latest"]:
            s["latest"] = old["latest"]
    feeds["series"] = out


def feed_kev(feeds, net, cfg, now):
    vs = net.json("https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json")["vulnerabilities"]
    if len(vs) < 1000:
        raise ValueError("KEV is implausibly short")
    hits = 0
    for v in vs:
        what = f"{v.get('vendorProject')} {v.get('product')} {v.get('vulnerabilityName')}"
        if re.search("kernel", what, re.I) and re.search("linux|android", what, re.I) and CVE.fullmatch(str(v.get("cveID"))):
            added = datetime.fromisoformat(v["dateAdded"]).replace(tzinfo=timezone.utc).timestamp()
            exploited(feeds, v["cveID"], "kev", added)
            hits += 1
    if hits < 10:  # 40 in 2026: its fields changed
        raise ValueError("KEV shows no kernel CVEs")


def feed_nvd(feeds, net, cfg, now):
    """Kernel CVEs NVD changed since the last read: CISA's exploitation
    status (SSVC poc/active) and references tagged Exploit."""
    fmt = "%Y-%m-%dT%H:%M:%S.000Z"
    canary = net.json(f"https://services.nvd.nist.gov/rest/json/cves/2.0?cveId={NVD_CANARY}")
    canary = canary["vulnerabilities"][0]["cve"]
    if not (nvd_ssvc(canary) and nvd_tagged(canary)):
        raise ValueError(f"NVD no longer shows {NVD_CANARY} as exploited: its fields changed")
    start = min(feeds["nvd_until"], now) - 2 * H
    while start < now:
        end = min(now, start + 110 * D)  # NVD's limit is 120 days
        index = 0
        while True:
            q = urllib.parse.urlencode({
                "sourceIdentifier": LINUX_CNA, "resultsPerPage": 2000, "startIndex": index,
                "lastModStartDate": datetime.fromtimestamp(start, timezone.utc).strftime(fmt),
                "lastModEndDate": datetime.fromtimestamp(end, timezone.utc).strftime(fmt)})
            page = net.json(f"https://services.nvd.nist.gov/rest/json/cves/2.0?{q}")
            for item in page["vulnerabilities"]:
                if nvd_exploited(item["cve"]):
                    exploited(feeds, item["cve"]["id"], "nvd", now)
            index += len(page["vulnerabilities"])
            if index >= page["totalResults"]:
                break
            if not page["vulnerabilities"]:
                raise ValueError("an empty page before the end")
            net.pause()
        feeds["nvd_until"] = end
        start = end


def nvd_ssvc(c):
    return any(o.get("exploitation") in ("poc", "active")
               for m in (c.get("metrics") or {}).get("ssvcV203") or [] for o in m["ssvcData"]["options"])


def nvd_tagged(c):
    return any("Exploit" in (r.get("tags") or []) and "//git.kernel.org/" not in r.get("url", "")
               for r in c.get("references") or [])


def nvd_exploited(c):
    return nvd_ssvc(c) or nvd_tagged(c) or bool(c.get("cisaExploitAdd"))


def feed_oss(feeds, net, cfg, now):
    """oss-security: a post that names a CVE and speaks of an exploit. A day
    or more ahead of NVD. Coarse on purpose: it only matters for a kernel
    CVE a host is still affected by, where the answer is to update anyway."""
    base = "https://www.openwall.com/lists/oss-security/"
    day = datetime.fromtimestamp(max(min(feeds["oss_until"], now), now - 30 * D) - D, timezone.utc).date()
    today = datetime.fromtimestamp(now, timezone.utc).date()
    if len(re.findall(POST, net.text(f"{base}{OSS_CANARY}/"))) < 5:
        raise ValueError("a day known for its posts shows none: the format changed")
    left, odd = MAX_POSTS, 0
    seen = set(feeds["posts"])
    while day <= today:
        d = day.strftime("%Y/%m/%d")
        day += timedelta(days=1)
        try:
            index = net.text(f"{base}{d}/")
        except urllib.error.HTTPError as e:
            if e.code == 404:
                continue  # no post that day
            raise
        for n in re.findall(POST, index):  # none on a quiet day
            post = f"{d}/{n}"
            if post in seen:
                continue
            if left == 0:
                return False  # the rest in the next check
            left -= 1
            page = net.text(base + post)
            if "<pre" not in page:
                odd += 1  # one withdrawn post; tried again for a day
                if odd >= 3:
                    raise ValueError("posts without text: their format changed")
                continue
            body = html.unescape(re.sub(r"<[^>]+>", "", page.split("<pre", 1)[1].partition(">")[2]))
            body = "\n".join(x for x in body.splitlines() if not x.startswith(">"))
            ids = sorted(set(CVE.findall(body)))
            if len(ids) <= 10 and EXPLOIT.search(body):
                for c in ids:
                    exploited(feeds, c, "oss-security", now)
            seen.add(post)
            feeds["posts"] = sorted(seen)[-3000:]
    feeds["oss_until"] = now
    return True


def exploited(feeds, cve, src, now):
    if not CVE.fullmatch(cve):
        return
    e = feeds["exploited"].setdefault(cve, {"since": now, "src": []})
    if src not in e["src"]:
        e["src"].append(src)


def feed_records(feeds, net, cfg, now):
    """The affected versions of every exploited CVE, from the CVE record
    (its kernel CNA adds a fixed version per stable series as it lands)."""
    def due(c):
        r = feeds["records"].get(c)
        if r is None:
            return 0
        young = now - feeds["exploited"][c]["since"] < 90 * D
        if r["kernel"] is False:
            return r["at"] if young and now - r["at"] > 7 * D else None
        return r["at"] if now - r["at"] > (6 * H if young or c in feeds["hot"] else 30 * D) else None
    todo = sorted((t, c) for c in feeds["exploited"] for t in [due(c)] if t is not None)
    failed = done = 0

    def odd(c):
        # one odd record is that CVE's finding, not the feed's
        feeds["odd"].setdefault(c, now)
    for _, c in todo[:MAX_RECORDS]:
        net.left()
        try:
            rec = parse_record(net.json(f"https://cveawg.mitre.org/api/cve/{c}"))
        except urllib.error.HTTPError as e:
            if e.code != 404:
                failed += 1
                continue
            rec = {"kernel": None, "entries": []}  # reserved, not published
        except OSError:
            failed += 1
            continue
        except Exception:
            odd(c)
            continue
        if not rec["entries"] and not rec.get("rejected") and (feeds["records"].get(c) or {}).get("entries"):
            odd(c)  # it said more before: keep that
            continue
        feeds["records"][c] = dict(rec, at=now)
        feeds["odd"].pop(c, None)
        done += 1
    if len(feeds["odd"]) >= 5 and not done:
        raise ValueError("no usable CVE record: their format changed")
    if failed:
        raise ValueError(f"{failed} CVE records not read")
    return len(todo) <= MAX_RECORDS


def parse_record(d):
    """{kernel: bool, entries: [[status, from, to, how]]}; versions as
    lists, `how`: lt (to excluded), series (rest of from's series), up."""
    if d["cveMetadata"].get("state") == "REJECTED":
        return {"kernel": False, "entries": [], "rejected": True}
    kernel = cna = d["cveMetadata"].get("assignerShortName") == "Linux"
    entries, default, partial = [], "unknown", False
    for a in d["containers"]["cna"].get("affected") or []:
        what = f"{a.get('vendor')} {a.get('product')}"
        package = str(a.get("packageName") or a.get("product")).lower()
        if not (kernel or package in ("kernel", "linux") or re.search(r"linux.*kernel|kernel.*linux", what, re.I)):
            continue
        kernel = True
        vs = [v for v in a.get("versions") or [] if v.get("versionType") != "git"]
        parsed = [e for e in map(parse_entry, vs) if e]
        partial = partial or any(parse_entry(v) is None and v.get("status") != "unaffected" for v in vs)
        if parsed:
            entries += parsed
            if a.get("defaultStatus") in ("affected", "unaffected") and default != "affected":
                default = a["defaultStatus"]
    return {"kernel": kernel, "entries": entries, "default": default, "partial": partial, "cna": cna}


def parse_entry(v):
    status, lo = v.get("status"), v.get("version")
    start = (0, 0, 0) if lo in ("0", "unspecified") else ver(lo)
    if status not in ("affected", "unaffected") or start is None:
        return None
    if v.get("lessThan") == "*":
        return [status, list(start), None, "up"]
    if v.get("lessThan"):
        end = ver(v["lessThan"])
        return [status, list(start), list(end), "lt"] if end else None
    le = v.get("lessThanOrEqual")
    if le == "*":
        return [status, list(start), None, "up"]
    if le and le.endswith(".*"):
        return [status, list(start), None, "series"]
    if le:
        end = ver(le)
        return [status, list(start), list(end), "le"] if end else None
    return [status, list(start), None, "from"]


def affected(rec, v):
    """True/False, None when the record does not say. A bounded affected
    range (a bug backported into an old series) wins over the general
    `unaffected before X`."""
    def hit(e):
        lo, hi, how = tuple(e[1]), e[2], e[3]
        if v < lo:
            return False
        if how in ("lt", "le"):
            return v < tuple(hi) or how == "le" and v == tuple(hi)
        return v[:2] == lo[:2] if how == "series" else how == "up" or v == lo
    es = rec.get("entries") or []
    if any(e[0] == "affected" and e[3] in ("lt", "le") and hit(e) for e in es):
        return True
    if any(e[0] == "unaffected" and hit(e) for e in es):
        return False
    if any(e[0] == "affected" and hit(e) for e in es):
        return True
    if rec.get("default") == "affected" and any(e[3] != "from" for e in es):
        return True
    # an affected entry we could not read, or one that only names where it
    # starts: no word on what comes after
    if rec.get("partial") or any(e[0] == "affected" and e[3] == "from" and v > tuple(e[1]) for e in es):
        return None
    if rec.get("default") == "unaffected" and any(e[3] != "from" for e in es):
        return False
    bad = [e for e in es if e[0] == "affected"]
    past = [e[2] and (v > tuple(e[2]) or e[3] == "lt" and v == tuple(e[2])) for e in bad]
    return False if past and all(past) else None


def fixed_in(rec, v):
    """The first fixed release after v, of its own series if there is one,
    else of the next; None when nothing is fixed yet."""
    cand = [tuple(e[1]) for e in rec["entries"] if e[0] == "unaffected" and e[3] in ("series", "up")]
    cand += [tuple(e[2]) for e in rec["entries"] if e[0] == "affected" and e[3] == "lt"]
    cand = [c for c in cand if c > v and affected(rec, c) is False]
    return min([c for c in cand if c[:2] == v[:2]] or cand, default=None)


def feed_channels(feeds, net, cfg, now):
    for ch in cfg["channels"]:
        t = net.modified(f"https://channels.nixos.org/{ch}/git-revision")
        if t is None:
            raise ValueError(f"no channel {ch}")
        feeds["channels"][ch] = t


def feed_dates(feeds, net, cfg, now):
    """When the release after each running kernel came out."""
    for v in feeds["wanted"]:
        s = feeds["series"].get(f"{v[0]}.{v[1]}")
        for n in range(v[2] + 1, (s["latest"][2] if s else 0) + 1):
            r = vstr((v[0], v[1], n))
            if not feeds["dates"].get(r):
                feeds["dates"][r] = net.modified(f"https://cdn.kernel.org/pub/linux/kernel/v{v[0]}.x/linux-{r}.tar.xz")
            if feeds["dates"][r]:
                break  # a skipped number has no tarball: the next one


FEEDS = [("kernel.org", feed_releases), ("kev", feed_kev), ("nvd", feed_nvd),
         ("oss-security", feed_oss), ("cve-records", feed_records),
         ("channels", feed_channels), ("release-dates", feed_dates)]


def new_feeds(seed):
    f = {"seen": {}, "ok": {}, "series": {}, "exploited": {}, "records": {}, "channels": {}, "dates": {}, "odd": {},
         "posts": [], "hot": [], "wanted": [], "nvd_until": seed["until"], "oss_until": seed["until"]}
    for c in seed["exploited"]:
        exploited(f, c, "seed", 0)
    return f


def update_feeds(feeds, net, cfg, now):
    end = time.monotonic() + FEEDS_BUDGET
    for name, fn in FEEDS:
        feeds["ok"][name] = min(feeds["ok"].get(name, now), now)
        net.deadline = min(end, time.monotonic() + FEED_BUDGET)
        try:
            if fn(feeds, net, cfg, now) is not False:
                feeds["ok"][name] = now
        except Exception as e:  # whatever it answers, the others and the hosts go on
            log(f"feed {name}: {type(e).__name__}: {str(e)[:200]}")


# ---- hosts ------------------------------------------------------------------

PROBE = "uname -r; cat /proc/sys/kernel/random/boot_id; ls /run/current-system/kernel-modules/lib/modules 2>/dev/null || uname -r"
SSH = ["ssh", "-n", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10"]


def run(cmd, timeout, stdin=None):
    """(rc, stdout, stderr); rc None when it did not run, took too long or
    answered more than MAX_ANSWER (never held in memory)."""
    try:
        p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL if stdin is None else subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    except OSError as e:
        return None, "", type(e).__name__
    out, why = [bytearray(), bytearray()], []

    def stop(reason):
        why.append(reason)
        try:
            os.killpg(p.pid, signal.SIGKILL)  # its own session: p.pid is the group
        except ProcessLookupError:
            pass

    def read(f, buf):
        while part := f.read1(1 << 16):
            buf.extend(part)
            if len(buf) > MAX_ANSWER:
                stop("answer too large")
                return

    def write():
        try:
            with p.stdin as f:
                f.write(stdin)
        except OSError:
            pass
    jobs = [threading.Thread(target=read, args=x, daemon=True) for x in ((p.stdout, out[0]), (p.stderr, out[1]))]
    jobs += [threading.Thread(target=write, daemon=True)] if stdin is not None else []
    for t in jobs:
        t.start()
    end = time.monotonic() + timeout
    for t in jobs:
        t.join(max(0, end - time.monotonic()))
    try:
        p.wait(max(0.1, end - time.monotonic()))
    except subprocess.TimeoutExpired:
        stop("timeout")
        p.wait()
    if any(t.is_alive() for t in jobs) and not why:
        stop("timeout")  # something it left behind still holds the pipe
    for t in jobs:
        t.join(5)
    if not any(t.is_alive() for t in jobs):
        p.stdout.close()
        p.stderr.close()
    if why:
        return None, "", why[0]
    return p.returncode, out[0].decode("utf-8", "replace"), out[1].decode("utf-8", "replace")


def probe(target, port=None):
    """[running, boot id, installed] of one host, None when not reached."""
    rc, out, _ = run(SSH + (["-p", port] if port else []) + [target, PROBE], 40)
    lines = out.split()
    if rc != 0 or len(lines) < 3 or not UNAME.fullmatch(lines[0]) or not re.fullmatch(r"[0-9a-f-]{36}", lines[1]):
        return None
    installed = [x for x in lines[2:] if UNAME.fullmatch(x)]
    return [lines[0], lines[1], installed[-1] if installed else lines[0]]


def collect(clans, packages=False):
    """In a space, as its user: the NixOS machines of its clans' main
    branch (<home>/<clan>), each asked with the space's own key; named
    <clan>/<machine>."""
    out = {"hosts": {}, "other": [], "errors": []}
    targets = {}
    for clan in clans:
        d = os.path.join(os.path.expanduser("~"), clan)
        if run(["git", "-C", d, "fetch", "-q", "origin", "main"], 60)[0] != 0:
            out["errors"].append([clan, "fetch"])
        rc, rev, _ = run(["git", "-C", d, "rev-parse", "origin/main"], 20)
        rc2, js, _ = run(["nix", "--extra-experimental-features", "nix-command flakes", "eval", "--json",
                          f"git+file://{d}?rev={rev.strip()}#clan.inventory.machines", "--apply",
                          "ms: builtins.mapAttrs (_: m: { t = m.deploy.targetHost or null; c = m.machineClass or null; }) ms"], 170)
        try:
            ms = json.loads(js) if rc == 0 and rc2 == 0 else {}
        except ValueError:
            ms = {}
        if not ms:
            out["errors"].append([clan, "inventory"])
        for name, m in ms.items():
            if m["c"] != "nixos":
                out["other"].append(f"{clan}/{name}")
            else:
                targets[f"{clan}/{name}"] = m["t"]

    def one(item):
        name, t = item
        if not isinstance(t, str) or t.startswith("-"):
            return name, None
        m = re.fullmatch(r"(?:([a-z_][a-z0-9_-]*)@)?(?:\[([0-9a-fA-F:]+)\]|([A-Za-z0-9.-]+))(?::(\d{1,5}))?", t)
        if not m:
            return name, None
        dest = f"{m[1] or 'root'}@{m[2] or m[3]}"
        if packages:
            rc, txt, _ = run(SSH + (["-p", m[4]] if m[4] else []) + [dest, "nix-store -qR /run/current-system"], 120)
            return name, txt if rc == 0 else None
        return name, probe(dest, m[4])
    with ThreadPoolExecutor(8) as ex:
        out["hosts"] = dict(ex.map(one, targets.items()))
    return out


def space_collect(cfg, space, extra=()):
    """collect's answer: ({name: value}, others, errors), names and errors
    of a fixed shape (the space's user can answer anything)."""
    with open(cfg.get("self", __file__), "rb") as f:
        rc, out, err = run(space["command"] + ["collect", *extra, *space["clans"]], 500, f.read())
    if rc != 0:
        raise ValueError(f"exit {rc}: {err[-200:]}")
    d = json.loads(out)

    def ours(name):
        clan, _, host = name.partition("/")
        return clan in space["clans"] and NAME.fullmatch(host) is not None
    if len(d["hosts"]) > MAX_HOSTS or not all(map(ours, d["hosts"])):
        raise ValueError("host names out of shape")
    errors = [f"{c}: {e}" for c, e in d["errors"] if c in space["clans"] and e in ("fetch", "inventory")]
    if len(errors) != len(d["errors"]):
        errors.append("an error out of shape")
    return d["hosts"], sorted(filter(ours, d["other"]))[:MAX_HOSTS], errors


def observe(cfg):
    """{source: {hosts: {name: [running, boot, installed] | None}, complete,
    other}}; a source that could not be asked at all has no hosts."""
    out = {}
    with ThreadPoolExecutor(8) as ex:
        names = cfg["machines"]
        out["own"] = {"hosts": dict(zip(names, ex.map(lambda m: probe(m + cfg.get("suffix", ".d")), names))), "complete": True, "other": []}
    for name, space in cfg.get("spaces", {}).items():
        try:
            hosts, other, errors = space_collect(cfg, space)
            good = {h: v if isinstance(v, list) and len(v) == 3 and all(isinstance(x, str) for x in v)
                    and UNAME.fullmatch(v[0]) and UNAME.fullmatch(v[2]) else None for h, v in hosts.items()}
            for e in errors:
                log(f"space {name}: {e}")
            out[name] = {"hosts": good, "complete": bool(good) and not errors, "other": other}
        except Exception as e:  # our own hosts are judged all the same
            log(f"space {name}: {type(e).__name__}: {str(e)[:300]}")
            out[name] = {"hosts": {}, "complete": False, "other": []}
    return out


# ---- findings (pure: state, feeds, observations, time) ------------------------

def new_state():
    return {"hosts": {}, "findings": {}, "sources": {}, "runs": [], "closed": [], "other": [], "last_check": 0}


def new_host(src, now):
    return {"src": src, "ok": False, "last_ok": 0, "first": now, "running": None, "installed": None, "boot": None,
            "up": 0, "laptop": False, "gone": False, "lost": False}


def new_finding(now):
    return {"first": now, "up0": 0, "started": None, "tries": 0, "severity": "high", "host": "", "bug": "",
            "running": "", "fixed": "", "note": "", "reboot": False}


def repair(state, now):
    """A state from another version, or from a clock that ran ahead."""
    state["hosts"] = {n: {**new_host("own", now), **h} for n, h in state["hosts"].items() if isinstance(h, dict)}
    state["findings"] = {k: {**new_finding(now), **f} for k, f in state["findings"].items() if isinstance(f, dict)}
    for h in state["hosts"].values():
        h["first"], h["last_ok"] = min(h["first"], now), min(h["last_ok"], now)
    for f in state["findings"].values():
        f["first"] = min(f["first"], now)
        f["started"] = f["started"] and min(f["started"], now)
    state["runs"] = [min(t, now) for t in state["runs"]]
    return state


def update_hosts(state, obs, cfg, now):
    step = max(0, min(now - state["last_check"], H)) if state["last_check"] else 0
    state["other"] = sorted(n for o in obs.values() for n in o["other"])
    for src, o in obs.items():
        state["sources"].setdefault(src, now)
        if o["complete"]:
            state["sources"][src] = now
        for name in [n for n, h in state["hosts"].items() if h["src"] == src and n not in o["hosts"]]:
            state["hosts"][name]["ok"] = False
            if not o["complete"]:
                continue
            if any(f["host"] == name and not k.startswith("unknown:") for k, f in state["findings"].items()):
                state["hosts"][name]["gone"] = True  # its findings stay until `forget`
            else:
                log(f"{name} is no longer in {src}'s inventory: dropped")
                del state["hosts"][name]
        for name, v in o["hosts"].items():
            h = state["hosts"].setdefault(name, dict(new_host(src, now), lost=bool(state.get("lost"))))
            h["gone"] = False
            h["src"], h["laptop"], h["ok"] = src, src == "own" and name in cfg["laptops"], v is not None
            if v:
                h.update(running=v[0], boot=v[1], installed=v[2], last_ok=now)
                h["up"] += step  # time it was reachable, for the laptops' deadlines
    for src in [s for s in state["sources"] if s not in obs]:
        del state["sources"][src]
    for name in [n for n, h in state["hosts"].items() if h["src"] not in obs]:
        del state["hosts"][name]


def wanted(state, feeds, cfg, now):
    """Every finding that is true now: {key: finding}."""
    out = {}

    def add(key, sev, bug, host="", running="", fixed="", note="", reboot=False):
        out[key] = {"severity": sev, "host": host, "bug": bug, "running": running, "fixed": fixed, "note": note, "reboot": reboot}

    for name, h in state["hosts"].items():
        since = h["last_ok"] or h["first"]
        if not h["ok"] and not h["laptop"] and now - since > cfg["unknown_hours"] * H:
            add(f"unknown:{name}", "high", "unreachable", name, h["running"] or "", note=f"kernel unknown since {iso(since)}" + (", no longer in its inventory" if h["gone"] else ""))
        v, inst = ver(h["running"]), ver(h["installed"])
        if not v:
            continue
        for c, rec in feeds["records"].items():
            if c in feeds["exploited"] and rec.get("kernel") and affected(rec, v):
                fix = fixed_in(rec, v)
                add(f"exploited:{name}:{c}", "critical", c, name, h["running"], vstr(fix) if fix else "",
                    "known exploit: " + ", ".join(feeds["exploited"][c]["src"]), affected(rec, inst) is False)
        s = feeds["series"].get(f"{v[0]}.{v[1]}")
        if feeds["series"] and (s is None or s["eol"]):
            t = feeds["seen"].setdefault(f"eol {v[0]}.{v[1]}", now)
            if now - t > cfg["behind_hours"] * H or f"eol:{name}" in state["findings"]:
                add(f"eol:{name}", "high", f"series {v[0]}.{v[1]} is end of life", name, h["running"], reboot=inst[:2] > v[:2])
        if s and tuple(s["latest"]) > v:
            newer = [vstr((v[0], v[1], n)) for n in range(v[2] + 1, s["latest"][2] + 1)]
            dated = [feeds["dates"][r] for r in newer if feeds["dates"].get(r)]
            if not dated:
                # the date is not readable: from when we first saw it
                dated = [feeds["seen"].setdefault(vstr(v), now)]
            if now - dated[0] > cfg["behind_hours"] * H or (
                    f"behind:{name}" in state["findings"] and v <= (ver(state["findings"][f"behind:{name}"]["running"]) or v)):
                add(f"behind:{name}", "high", "behind its series", name, h["running"], vstr(s["latest"]),
                    f"a newer release since {iso(dated[0])}", inst >= tuple(s["latest"]))
    for c, e in feeds["exploited"].items():
        rec = feeds["records"].get(c) or {"kernel": None}
        young = e["since"] > now - 90 * D
        if rec["kernel"]:
            for name, h in state["hosts"].items():
                v, key = ver(h["running"]), f"unresolved:{name}:{c}"
                if v and affected(rec, v) is None and (young or key in state["findings"]):
                    fix = fixed_in(rec, v)
                    add(key, "high", c, name, h["running"], vstr(fix) if fix else "", "exploited; its record does not say whether this kernel is affected")
        # not published, or not the kernel's: ours only if a kernel list says so
        elif (young or f"unresolved:{c}" in state["findings"]) and now - e["since"] > D and not rec.get("rejected") and (
                "kev" in e["src"] or rec["kernel"] is None and "nvd" in e["src"]):
            add(f"unresolved:{c}", "high", c, note="exploited, no affected versions in its CVE record")
    for c, t in feeds["odd"].items():
        if now - t > cfg["stale_hours"] * H:
            add(f"unresolved:{c}", "high", c, note=f"its CVE record is not usable since {iso(t)}")
    for ch in cfg["channels"]:
        t = feeds["channels"].get(ch)
        if t and now - t > cfg["channel_hours"] * H:
            add(f"channel:{ch}", "high", f"{ch} stuck", note=f"no push since {iso(t)}")
    for name, t in [*feeds["ok"].items(), *((f"hosts-{s}", t) for s, t in state["sources"].items())]:
        if now - t > cfg["stale_hours"] * H:
            add(f"source:{name}", "high", f"{name} not read", note=f"last read {iso(t)}")
    return out


def undecided(key, state, feeds):
    """An open finding the feeds at hand say nothing about (a lost cache, a
    record that went away): it stays open."""
    kind, _, rest = key.partition(":")
    host, _, cve = rest.partition(":")
    if kind == "exploited" or kind == "unresolved" and cve:
        rec = feeds["records"].get(cve)
        v = ver((state["hosts"].get(host) or {}).get("running"))
        return v is not None and (rec is None or rec["kernel"] is None or bool(rec["kernel"]) and affected(rec, v) is None)
    if kind in ("behind", "eol"):
        return host in state["hosts"] and not feeds["series"]
    return kind == "channel" and rest not in feeds["channels"]


def update_findings(state, feeds, cfg, now):
    want = wanted(state, feeds, cfg, now)
    fs = state["findings"]
    for key in [k for k in fs if k not in want and not undecided(k, state, feeds)]:
        f = fs.pop(key)
        state["closed"] = (state["closed"] + [{"key": key, "first": f["first"], "closed": now}])[-200:]
        log(f"closed: {key} (open since {iso(f['first'])})")
    for key, w in want.items():
        f = fs.get(key)
        if f is None:
            h = state["hosts"].get(w["host"])
            f = fs[key] = dict(new_finding(now), up0=h["up"] if h else 0)
            if h["lost"] if h else state.get("lost"):
                # the state was lost, so how long this is open is unknown: overdue
                f.update(first=now - cfg["page_hours"] * H, up0=-10 * D)
            log(f"NEW {w['severity']}: {key} {w['running']} -> {w['fixed'] or 'no fix'}; {w['note']}")
        elif key.startswith("behind:") and (ver(w["running"]) or ()) > (ver(f["running"]) or ()):
            f.update(first=now, tries=0)  # it was updated, just not far enough
        if (f.get("running"), f.get("fixed")) != (w["running"], w["fixed"]):
            f.pop("blocked", None)  # said about another situation
        f.update(w)
    # every open one, the undecided too: their clocks run like any other's
    for key, f in fs.items():
        na = f.get("not_affected")
        if na:
            was, runs = ver(na.get("running")), ver(f["running"])
            # judged for that kernel: a later one of its series still counts
            other = f["running"] != na.get("running") and not (was and runs and runs[:2] == was[:2] and runs > was)
            if f["fixed"] != na["fixed"] or other or now >= na["until"]:
                del f["not_affected"]
        m = f.get("mitigated")
        h = state["hosts"].get(f["host"])
        if m and (now >= m["until"] or (m["boot"] and h and h["boot"] != m["boot"])):
            log(f"mitigation of {key} is over ({'expired' if now >= m['until'] else 'the host rebooted'})")
            del f["mitigated"]
        # what the page says is fixed when it goes out: a new text would be
        # a new alert, so a new message, for the same finding
        if overdue(state, f, cfg, now):
            f.setdefault("paged", [f["running"], blocker(state, f)])
        else:
            f.pop("paged", None)
    state.pop("lost", None)
    for h in state["hosts"].values():
        h["lost"] = h["lost"] and not h["ok"]


def quiet(f):
    return bool(f.get("not_affected") or f.get("mitigated"))


def host_of(state, f):
    return state["hosts"].get(f["host"]) or {"laptop": False, "ok": True, "up": 0}


def overdue(state, f, cfg, now):
    """Nobody got it fixed in time: page. A laptop's clock runs only while
    it is reachable (nobody can patch a closed one)."""
    if quiet(f):
        return False
    h = host_of(state, f)
    age = h["up"] - f["up0"] if h["laptop"] else now - f["first"]
    return age >= cfg["page_critical_hours" if f["severity"] == "critical" else "page_hours"] * H


def blocker(state, f):
    h = host_of(state, f)
    if f["reboot"]:
        return "the fixed kernel is installed, " + ("the laptop needs a restart" if h["laptop"] else "the host needs a reboot")
    if f.get("blocked"):
        return f["blocked"]
    return "no fixed release yet" if f["severity"] == "critical" and not f["fixed"] else "not fixed by the automatic runs"


def workable(state, f):
    """Something an agent can do now: not on an offline laptop, nor when
    only its owner's restart is missing."""
    h = host_of(state, f)
    return not quiet(f) and not (h["laptop"] and (f["reboot"] or not h["ok"]))


def decide(state, cfg, now, busy, failed):
    """(start?, why). failed: the last run ended badly."""
    def delay(f):
        sev = f["severity"]
        if f.get("blocked"):
            return RETRY_BLOCKED[sev]
        return min(RETRY_FAILED * 2 ** min(f["tries"] - 1, 10), RETRY[sev]) if failed else RETRY[sev]
    todo = {k: f for k, f in state["findings"].items() if workable(state, f)}
    due = [k for k, f in todo.items() if f["started"] is None or now - f["started"] >= delay(f)]
    if not due:
        return False, f"{len(state['findings'])} findings, none due"
    if busy:
        return False, "a run is going; due after it: " + ", ".join(due[:20])
    state["runs"] = [t for t in state["runs"] if now - t < D]
    if state["runs"] and now - state["runs"][-1] < MIN_GAP:
        return False, "the last start was minutes ago"
    # half the day's starts are kept for critical findings, and new ones
    # get as many again
    critical = [todo[k] for k in due if todo[k]["severity"] == "critical"]
    limit = cfg["max_starts_per_day"] * (2 if any(f["started"] is None for f in critical) else 1 if critical else 0.5)
    if len(state["runs"]) >= limit:
        return False, f"{len(state['runs'])} starts in 24 h"
    return True, ", ".join(due[:20])


def mark_started(state, now):
    state["runs"].append(now)
    for f in state["findings"].values():
        if workable(state, f):
            f["started"] = now
            f["tries"] += 1


# ---- files and commands -------------------------------------------------------

def path(cfg, name):
    return os.path.join(cfg["dir"], name)


def load(p, default):
    """The file, else the copy before it, else `default` (marked `lost` when
    there was one); keys a newer version added are filled in."""
    there = False
    for name in (p, p + ".bak"):
        try:
            with open(name) as f:
                d = json.load(f)
            if isinstance(d, dict) and all(isinstance(d.get(k, v), type(v)) or isinstance(v, (int, float)) for k, v in default.items()):
                return {**default, **d}
            log(f"{name}: not usable")
        except FileNotFoundError:
            continue
        except (ValueError, OSError, RecursionError) as e:
            log(f"{name}: {type(e).__name__}")
        there = True
    return {**default, "lost": True} if there else default


def save(p, d):
    with open(p + ".tmp", "w") as f:
        json.dump(d, f, sort_keys=True)
        f.flush()
        os.fsync(f.fileno())
    if os.path.exists(p):
        os.replace(p, p + ".bak")
    os.replace(p + ".tmp", p)


def locked(cfg, name):
    f = open(path(cfg, name), "w")
    fcntl.flock(f, fcntl.LOCK_EX)
    return f


def cmd_check(cfg, net=None, now=None, obs=None):
    fixed_now = now
    now = now or time.time()
    os.makedirs(cfg["dir"], mode=0o700, exist_ok=True)
    with open(cfg["seed"]) as f:
        seed = json.load(f)
    with locked(cfg, ".check.lock"):
        feeds = load(path(cfg, "feeds.json"), new_feeds(seed))
        feeds.pop("lost", None)
        for r in feeds["records"].values():
            r["at"] = min(r["at"], now)
        feeds["seen"] = {k: min(t, now) for k, t in feeds["seen"].items()}
        obs = obs if obs is not None else observe(cfg)
        known = repair(load(path(cfg, "state.json"), new_state()), now)
        # what the feeds must cover: running kernels, CVEs of open findings
        # (kept even if the cache was lost)
        running = [v[0] for o in obs.values() for v in o["hosts"].values() if v] + [h["running"] for h in known["hosts"].values()]
        feeds["wanted"] = sorted({ver(r) for r in running if ver(r)})
        feeds["hot"] = sorted({f["bug"] for f in known["findings"].values() if CVE.fullmatch(f["bug"])})
        for c in feeds["hot"]:
            exploited(feeds, c, "open finding", now)
        update_feeds(feeds, net or Net(), cfg, now)
        now = fixed_now or time.time()
        with locked(cfg, ".state.lock"):
            state = repair(load(path(cfg, "state.json"), new_state()), now)
            update_hosts(state, obs, cfg, now)
            update_findings(state, feeds, cfg, now)
            state["last_check"] = now
            save(path(cfg, "feeds.json"), feeds)
            save(path(cfg, "state.json"), state)
            rc = start(state, cfg, now)
            save(path(cfg, "state.json"), state)
    return rc


def start(state, cfg, now):
    _, out, _ = run([*cfg["systemctl"], "show", "-p", "ActiveState,Result", cfg["job"]], 30)
    p = dict(x.split("=", 1) for x in out.splitlines() if "=" in x)
    # a job started while the guest boots holds its boot up (../agent-job.nix)
    if run([*cfg["systemctl"], "is-system-running"], 30)[1].strip() in ("initializing", "starting"):
        log("the guest is still booting: no run")
        return 0
    busy = p.get("ActiveState") in ("active", "activating", "deactivating", "reloading")
    go, why = decide(state, cfg, now, busy, p.get("Result", "success") != "success")
    log(("starting a run: " if go else "no run: ") + why)
    if not go:
        return 0
    # First, as mark_started below notes the run as done although a shutdown
    # can still drop its start (../agent-job-lost.nix).
    if cfg.get("requested"):
        try:
            os.makedirs(os.path.dirname(cfg["requested"]), mode=0o700, exist_ok=True)
            with open(cfg["requested"], "a"):
                os.utime(cfg["requested"])
        except OSError as e:
            log(f"{cfg['requested']}: {e}")
    rc, _, err = run([*cfg["systemctl"], "start", "--no-block", cfg["job"]], 30)
    if rc != 0:
        # not marked as started: the next check tries again, and this unit
        # fails (job-doctor); the deadlines run on
        log(f"starting {cfg['job']} failed: {err[-200:]}")
        return 1
    mark_started(state, now)
    return 0


def view(state, cfg, now):
    out = []
    for k, f in sorted(state["findings"].items(), key=lambda x: (x[1]["severity"], x[0])):
        out.append({"key": k, "severity": f["severity"], "host": f["host"], "bug": f["bug"], "running": f["running"],
                    "fixed_in": f["fixed"], "note": f["note"], "first_seen": iso(f["first"]),
                    "last_run": iso(f["started"]), "overdue": "paged" in f,
                    "blocker": blocker(state, f), "laptop": host_of(state, f)["laptop"],
                    "mitigated_until": iso(f["mitigated"]["until"]) if f.get("mitigated") else None,
                    "not_affected": bool(f.get("not_affected"))})
    return out


def hosts_view(state):
    return {n: {"running": h["running"] or "?", "installed": h["installed"] or "?", "via": h["src"],
                **({} if h["ok"] else {"unknown_since": iso(h["last_ok"] or h["first"])})}
            for n, h in sorted(state["hosts"].items())}


def cmd_status(cfg, state, now):
    print(f"last check {iso(state['last_check'])}")
    for f in view(state, cfg, now):
        flags = [x for x, on in (("OVERDUE", f["overdue"]), (f"mitigated until {f['mitigated_until']}", f["mitigated_until"]),
                                 ("not affected", f["not_affected"])) if on]
        print(f"{f['severity']:8} {f['key']}  {f['running']} -> {f['fixed_in'] or '-'}  since {f['first_seen']}  {f['note']}  {' '.join(flags)}")
    for n, h in hosts_view(state).items():
        print(f"host     {n}  {h['running']}  via {h['via']}" + (f"  UNKNOWN since {h['unknown_since']}" if "unknown_since" in h else ""))
    if state["other"]:
        print("not checked (no Linux): " + ", ".join(state["other"]))


def cmd_metrics(cfg, state, now):
    every = view(state, cfg, now)
    fs = sorted((f for f in every if not f["not_affected"]), key=lambda f: (not f["overdue"], f["severity"]))
    for f in fs:
        f["page"] = state["findings"][f["key"]].get("paged") or [f["running"], f["blocker"]]
    return {"last_check": state["last_check"],
            "counts": {"open": len(fs), "not-affected": len(every) - len(fs)},
            "hosts": [[n, h["ok"], h["last_ok"] or h["first"]] for n, h in sorted(state["hosts"].items())],
            "findings": [[f["host"], f["bug"], f["severity"], f["page"][0], f["overdue"], bool(f["mitigated_until"]), f["page"][1]] for f in fs[:MAX_FINDINGS]]}


def label(s, n=120):
    return re.sub(r"[^A-Za-z0-9 ._:/+-]", " ", str(s))[:n]


def export(raw, now):
    """The host's half: metrics' JSON (written by the guest's agent user) as
    Prometheus text. Raises on anything malformed: the exporter then fails
    and keeps its last file, whose check time ages into the blind alert."""
    d = json.loads(raw)
    last = int(d["last_check"])
    out = ["# TYPE patch_watch_last_check_timestamp_seconds gauge",
           # one from the future says nothing: as if never checked
           f"patch_watch_last_check_timestamp_seconds {last if last <= now + 300 else 0}",
           "# TYPE patch_watch_hosts gauge"]
    out += [f'patch_watch_hosts{{state="{s}"}} {sum(bool(ok) is want for _, ok, _ in d["hosts"])}' for s, want in (("ok", True), ("unknown", False))]
    out.append("# TYPE patch_watch_host_unknown_since_timestamp_seconds gauge")
    out += [f'patch_watch_host_unknown_since_timestamp_seconds{{host="{label(n)}"}} {int(t)}' for n, ok, t in d["hosts"][:1000] if not ok]
    out.append("# TYPE patch_watch_findings gauge")
    out += [f'patch_watch_findings{{state="{s}"}} {int(d["counts"][s])}' for s in ("open", "not-affected")]
    rows = {}
    for host, bug, sev, running, late, mitigated, why in d["findings"][:MAX_FINDINGS]:
        # sorted overdue and critical first (cmd_metrics): a second finding
        # about the same bug never hides it
        rows.setdefault((label(host) or "fleet", label(bug)),
                        (label(sev), label(running), "yes" if mitigated else "no", label(why), int(bool(late))))
    out.append("# TYPE patch_watch_finding_overdue gauge")
    out += [f'patch_watch_finding_overdue{{host="{h}",bug="{b}",severity="{s}",running="{r}",mitigated="{m}",blocked="{w}"}} {v}'
            for (h, b), (s, r, m, w, v) in sorted(rows.items())]
    return "\n".join(out) + "\n"


def edit(cfg, a, now):
    with locked(cfg, ".state.lock"):
        state = repair(load(path(cfg, "state.json"), new_state()), now)
        if a.cmd == "forget":
            if not state["hosts"].get(a.host, {}).get("gone"):
                log(f"refused: {a.host} is no host that left its inventory")
                return 1
            del state["hosts"][a.host]
            state["findings"] = {k: f for k, f in state["findings"].items() if f["host"] != a.host}
            save(path(cfg, "state.json"), state)
            return 0
        f = state["findings"].get(a.key)
        if f is None:
            log(f"no open finding {a.key}")
            return 1
        if a.cmd == "mitigate":
            end = f["first"] + MITIGATE_MAX[f["severity"]] * D
            until = min(now + a.days * D, end)
            if a.days <= 0 or until <= now:
                log(f"refused: {a.key} was first seen {iso(f['first'])}; the {MITIGATE_MAX[f['severity']]} days a mitigation may last are over. Fix it.")
                return 1
            h = state["hosts"].get(f["host"])
            f["mitigated"] = {"until": until, "what": label(a.what, 300), "boot": h["boot"] if h and not a.persistent else None}
            print(f"{a.key}: mitigated until {iso(until)}; then it alarms again")
        elif a.cmd == "blocked":
            f["blocked"] = label(a.text)
        else:
            # a record not from the kernel's own CNA often knows only the
            # mainline fix, not the backport into the host's series
            rec = (load(path(cfg, "feeds.json"), {"records": {}})["records"].get(f["bug"]) or {})
            foreign = rec.get("cna") is False and (ver(f["fixed"]) or ())[:2] != (ver(f["running"]) or ())[:2]
            if f["fixed"] and not foreign or not a.key.startswith(("exploited:", "unresolved:")):
                log(f"refused: {a.key} " + (f"is fixed in {f['fixed']}: update the host" if f["fixed"] else "is no question of being affected"))
                return 1
            f["not_affected"] = {"why": label(a.why, 300), "fixed": f["fixed"], "running": f["running"],
                                 "until": now + NOT_AFFECTED_DAYS * D}
        save(path(cfg, "state.json"), state)
    return 0


def cmd_packages(cfg, out):
    """For sec-collect: the spaces' hosts' package names and versions."""
    rc = 0
    for name, space in cfg.get("spaces", {}).items():
        try:
            hosts, _, errors = space_collect(cfg, space, ["--packages"])
        except Exception as e:
            print(f"{name}: FAIL {type(e).__name__}")
            rc = 1
            continue
        for e in errors:
            print(f"{name}: FAIL {e}")
            rc = 1
        for h, txt in sorted(hosts.items()):
            if not isinstance(txt, str):
                print(f"{h}: FAIL not reached")
                rc = 1
                continue
            pk = set()
            for line in txt.splitlines():
                m = re.fullmatch(r"/nix/store/[a-z0-9]{32}-([A-Za-z0-9+._?=-]+?)-(\d[A-Za-z0-9+._?=-]*)", line)
                if m and not re.search(r"\.(drv|patch|sh|zip)$|\.tar\.|-(source|doc|man|dev|info|completions)$", line):
                    pk.add(f"{m[1]}\t{m[2]}")
            with open(os.path.join(out, h.replace("/", "__") + ".pkgs"), "w") as f:
                f.write("\n".join(sorted(pk)) + "\n")
            print(f"{h}: live via {name}, {len(pk)} packages, no vulnix")
    return rc


def main(argv=None):
    ap = argparse.ArgumentParser(prog="patch-watch")
    ap.add_argument("--config", default=os.environ.get("PATCH_WATCH_CONFIG"))
    sub = ap.add_subparsers(dest="cmd", required=True)
    for c in ("check", "status", "task", "metrics", "export"):
        sub.add_parser(c)
    p = sub.add_parser("mitigate")
    p.add_argument("key")
    p.add_argument("--days", type=float, required=True)
    p.add_argument("--what", required=True)
    p.add_argument("--persistent", action="store_true")
    p = sub.add_parser("blocked")
    p.add_argument("key")
    p.add_argument("text")
    p = sub.add_parser("not-affected")
    p.add_argument("key")
    p.add_argument("--why", required=True)
    sub.add_parser("forget").add_argument("host")
    sub.add_parser("packages").add_argument("dir")
    p = sub.add_parser("collect")
    p.add_argument("--packages", action="store_true")
    p.add_argument("clans", nargs="+")
    a = ap.parse_args(argv)
    now = time.time()
    if a.cmd == "collect":
        json.dump(collect(a.clans, a.packages), sys.stdout)
        return 0
    if a.cmd == "export":
        try:
            sys.stdout.write(export(sys.stdin.read(4 << 20), now))
        except (ValueError, KeyError, TypeError, AttributeError, OverflowError, RecursionError) as e:
            log(f"the guest's answer is unusable: {type(e).__name__}")
            return 1
        return 0
    if not a.config:
        ap.error("--config or PATCH_WATCH_CONFIG")
    with open(a.config) as f:
        cfg = {**DEFAULTS, **json.load(f)}
    if a.cmd == "check":
        return cmd_check(cfg)
    if a.cmd == "packages":
        return cmd_packages(cfg, a.dir)
    if a.cmd in ("mitigate", "blocked", "not-affected", "forget"):
        return edit(cfg, a, now)
    state = repair(load(path(cfg, "state.json"), new_state()), now)
    if a.cmd == "status":
        cmd_status(cfg, state, now)
    elif a.cmd == "metrics":
        json.dump(cmd_metrics(cfg, state, now), sys.stdout)
    else:
        json.dump({"findings": [f for f in view(state, cfg, now) if not f["not_affected"]], "hosts": hosts_view(state)}, sys.stdout, indent=1)
        sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
