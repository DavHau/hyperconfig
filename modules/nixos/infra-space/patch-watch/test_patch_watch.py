"""patch_watch.py replayed over December 2026 with recorded feeds
(./replay.json: excerpts, each with its source's own time: tarball dates,
NVD's change history, the posts' Date headers, the CVE record as first
published, GitHub's push log of the channels; CISA's KEV as of 12-26):
a kernel bug with a public exploit from 12-16, fixed in 6.18.68, while some
hosts stayed on 6.18.67 and nixpkgs-unstable stood still from 12-17."""

import http.server
import io
import json
import os
import re
import stat
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.parse
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timezone

import patch_watch as pw

HERE = os.path.dirname(os.path.abspath(__file__))
with open(os.path.join(HERE, "replay.json")) as _f:
    REPLAY = json.load(_f)
CVE = "CVE-2026-145930"
H, D = pw.H, pw.D
# the shape of the real one: all three signals
NVD_CANARY = {"id": pw.NVD_CANARY, "cisaExploitAdd": "2026-05-01",
              "metrics": {"ssvcV203": [{"ssvcData": {"options": [{"exploitation": "active"}]}}]},
              "references": [{"url": "https://example.org/x", "tags": ["Exploit"]}]}


def at(s):
    return datetime.fromisoformat("2026-" + s + "+00:00").timestamp()


def http_date(t):
    return datetime.fromtimestamp(t, timezone.utc).strftime("%a, %d %b %Y %H:%M:%S GMT")


class Recorded(pw.Net):
    """The feeds as they answered at `now`."""

    def __init__(self, now):
        self.now, self.down, self.answers = now, set(), {}

    def past(self, rows):
        return [r for r in rows if at(r["at"]) <= self.now]

    def request(self, url, method="GET"):
        host = urllib.parse.urlsplit(url).netloc
        if host in self.down:
            raise urllib.error.URLError("down")
        for part, answer in self.answers.items():
            if part in url:
                if isinstance(answer, Exception):
                    raise answer
                return answer.encode(), None
        body, modified = b"", None
        gone = urllib.error.HTTPError(url, 404, "Not Found", None, io.BytesIO())
        if host == "www.kernel.org":
            latest = {}
            for r in self.past(REPLAY["releases"]):
                latest[pw.ver(r["version"])[:2]] = r["version"]
            rows = [{"version": v, "iseol": False} for v in latest.values()]
            body = json.dumps({"releases": rows + [{"version": "next-20261221", "iseol": False}]})
        elif host == "cdn.kernel.org":
            v = re.search(r"linux-([\d.]+)\.tar", url)[1]
            hit = [r for r in self.past(REPLAY["releases"]) if r["version"] == v]
            if not hit:
                raise gone
            modified = http_date(at(hit[0]["at"]))
        elif host == "www.cisa.gov":
            filler = {"cveID": "CVE-2020-0001", "vendorProject": "Acme", "product": "Mail",
                      "vulnerabilityName": "x", "dateAdded": "2021-11-03"}
            body = json.dumps({"vulnerabilities": [filler] * 1000 + REPLAY["kev"]})
        elif host == "services.nvd.nist.gov":
            q = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)
            if "cveId" in q:
                return json.dumps({"totalResults": 1, "vulnerabilities": [{"cve": NVD_CANARY}]}).encode(), None
            lo, hi = (datetime.fromisoformat(q[k][0].replace("Z", "+00:00")).timestamp()
                      for k in ("lastModStartDate", "lastModEndDate"))
            rows = [r["cve"] for r in self.past(REPLAY["nvd"]) if lo <= at(r["at"]) <= hi]
            body = json.dumps({"totalResults": len(rows), "vulnerabilities": [{"cve": c} for c in rows]})
        elif host == "www.openwall.com":
            m = re.search(r"oss-security/2026/(\d\d/\d\d)/(\d*)$", url)
            posts = [p for p in self.past(REPLAY["oss"]) if p["day"] == m[1]]
            if m[2]:
                body = next(p["html"] for p in posts if p["n"] == int(m[2]))
            elif m[1] == "04/29":
                body = "".join(f'<a href="{n}">x</a>\n' for n in range(1, 30))
            else:
                body = "<title>oss-security</title>" + "".join(f'<a href="{p["n"]}">x</a>\n' for p in posts)
        elif host == "cveawg.mitre.org":
            c = url.rsplit("/", 1)[1]
            hit = [r for r in self.past(REPLAY["records"]) if r["record"]["cveMetadata"]["cveId"] == c]
            if not hit:
                raise gone
            body = json.dumps(hit[-1]["record"])
        elif host == "channels.nixos.org":
            pushes = [at(x) for x in REPLAY["channels"][url.split("/")[3]]]
            modified = http_date(max(t for t in pushes if t <= self.now))
        else:
            raise AssertionError(url)
        return body.encode() if isinstance(body, str) else body, modified

    def pause(self):
        pass


def host(running, installed=None, boot="b1"):
    return [running, boot, installed or running]


STUB = """#!/bin/sh
case "$1" in
  show) cat @T@/unit ;;
  is-system-running) cat @T@/system 2>/dev/null || echo running ;;
  start) [ ! -e @T@/refuse ] || exit 1; echo "$*" >> @T@/calls ;;
esac
"""


class Fleet:
    """cmd_check, over time, with a recording systemctl."""

    def __init__(self, tmp):
        self.tmp = tmp
        stub = os.path.join(tmp, "systemctl")
        self.put("systemctl", STUB.replace("@T@", tmp))
        os.chmod(stub, os.stat(stub).st_mode | stat.S_IXUSR)
        self.unit()
        self.put("seed.json", json.dumps({"until": at("12-10T00:00"), "exploited": ["CVE-2026-31431"]}))
        self.cfg = {**pw.DEFAULTS, "dir": os.path.join(tmp, "state"), "seed": os.path.join(tmp, "seed.json"),
                    "systemctl": [stub], "job": "patch-alarm.service", "machines": [], "laptops": ["lap"],
                    "channels": ["nixpkgs-unstable", "nixos-unstable-small"]}
        self.down, self.answers = set(), {}

    def put(self, name, text):
        with open(os.path.join(self.tmp, name), "w") as f:
            f.write(text)

    def unit(self, active="inactive", result="success"):
        self.put("unit", f"ActiveState={active}\nResult={result}\n")

    def check(self, t, own=None, space=None, complete=True):
        self.now = at(t) if isinstance(t, str) else t
        obs = {"own": {"hosts": own or {}, "complete": True, "other": []}}
        if space is not None:
            obs["space"] = {"hosts": space, "complete": complete, "other": ["mac"]}
        net = Recorded(self.now)
        net.down, net.answers = self.down, self.answers
        with redirect_stderr(io.StringIO()):
            self.rc = pw.cmd_check(self.cfg, net, self.now, obs)
        return self.view()

    def state(self):
        return pw.load(os.path.join(self.cfg["dir"], "state.json"), pw.new_state())

    def view(self):
        return {f["key"]: f for f in pw.view(self.state(), self.cfg, self.now)}

    def starts(self):
        try:
            with open(os.path.join(self.tmp, "calls")) as f:
                return len(f.read().splitlines())
        except FileNotFoundError:
            return 0

    def edit(self, cmd, **kw):
        a = type("A", (), dict(kw, cmd=cmd))
        with redirect_stderr(io.StringIO()), redirect_stdout(io.StringIO()):
            return pw.edit(self.cfg, a, self.now)

    def prom(self):
        return pw.export(json.dumps(pw.cmd_metrics(self.cfg, self.state(), self.now)), self.now)


class Base(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.f = Fleet(t.name)


OLD, FIXED = {"srv": host("6.18.67")}, {"srv": host("6.18.68")}
KEY = f"exploited:srv:{CVE}"


class Incident(Base):
    def test_exploited_kernel_is_critical_the_same_day(self):
        f = self.f
        self.assertEqual(f.check("12-15T12:00", space=OLD), {})
        self.assertEqual(f.starts(), 0)
        self.assertNotIn(KEY, f.check("12-16T10:00", space=OLD), "nothing published yet")
        # the post with the exploit is out, NVD has no exploitation status yet
        x = f.check("12-16T21:30", space=OLD)[KEY]
        self.assertEqual((x["severity"], x["running"], x["fixed_in"]), ("critical", "6.18.67", "6.18.68"))
        self.assertIn("oss-security", x["note"])
        self.assertEqual(f.starts(), 1)
        # paged after 12 h, when nobody fixed it
        self.assertFalse(x["overdue"])
        self.assertFalse(f.check("12-17T09:00", space=OLD)[KEY]["overdue"])
        self.assertTrue(f.check("12-17T09:31", space=OLD)[KEY]["overdue"])
        self.assertIn(f'bug="{CVE}",severity="critical",running="6.18.67",mitigated="no",'
                      'blocked="not fixed by the automatic runs"} 1', f.prom())

    def test_nvd_alone_is_enough(self):
        self.f.down = {"www.openwall.com"}
        self.assertNotIn(KEY, self.f.check("12-17T12:00", space=OLD))
        self.assertIn("nvd", self.f.check("12-17T16:30", space=OLD)[KEY]["note"])

    def test_behind_its_series(self):
        # 6.18.68 came out 12-14 10:32
        self.assertNotIn("behind:srv", self.f.check("12-16T10:00", space=OLD))
        self.assertEqual(self.f.check("12-16T11:00", space=OLD)["behind:srv"]["severity"], "high")
        self.assertEqual(self.f.starts(), 1)
        self.assertEqual(self.f.check("12-16T11:30", space=FIXED), {})

    def test_frequent_releases_do_not_reset_the_clock(self):
        # .69 12-19, .70 12-20, .71 12-23: on .68 the first newer one counts
        self.assertIn("behind:srv", self.f.check("12-21T13:30", space=FIXED))
        self.assertIn("behind:srv", self.f.check("12-23T10:00", space={"srv": host("6.18.69")}))

    def test_stuck_channel(self):
        self.assertNotIn("channel:nixpkgs-unstable", self.f.check("12-20T15:00"))
        v = self.f.check("12-20T16:00")
        self.assertEqual(list(v), ["channel:nixpkgs-unstable"])
        self.assertEqual(self.f.starts(), 1)
        self.assertTrue(self.f.check("12-22T17:00")["channel:nixpkgs-unstable"]["overdue"])
        self.assertEqual(self.f.check("12-25T08:00"), {})

    def test_patched_fleet_stays_silent(self):
        t = at("12-14T00:00")
        while t < at("12-17T12:00"):
            v = "6.18.68" if t > at("12-15T04:30") else "6.18.67"
            self.assertEqual(self.f.check(t, own={"srv": host(v), "lap": None}), {}, pw.iso(t))
            t += 4 * H
        self.assertEqual(self.f.starts(), 0)
        self.assertNotIn("overdue{", self.f.prom())


class Unknown(Base):
    def test_unreachable_is_unknown_never_fine(self):
        f = self.f
        f.check("12-17T00:00", space=FIXED)
        f.check("12-17T01:00", space={"srv": None})
        self.assertEqual(pw.hosts_view(f.state())["srv"]["unknown_since"], "2026-12-17T00:00Z")
        self.assertIn('patch_watch_host_unknown_since_timestamp_seconds{host="srv"}', f.prom())
        self.assertIn("unknown:srv", f.check("12-17T03:01", space={"srv": None}))
        self.assertEqual(f.starts(), 1)
        self.assertEqual(f.check("12-17T04:00", space=FIXED), {})

    def test_never_reached(self):
        self.f.check("12-15T00:00", own={"new": None})
        self.assertIn("unknown:new", self.f.check("12-15T03:30", own={"new": None}))

    def test_an_update_restarts_the_behind_clock(self):
        # .67 -> .70 on 12-22, .71 since 12-23 09:49: within its 48 h again
        f = self.f
        f.check("12-16T11:00", space=OLD)
        self.assertTrue(f.check("12-19T00:00", space=OLD)["behind:srv"]["overdue"])
        new = {"srv": host("6.18.70")}
        self.assertNotIn("behind:srv", f.check("12-23T10:00", space=new))
        self.assertFalse(f.check("12-25T10:00", space=new)["behind:srv"]["overdue"])

    def test_a_downgrade_does_not_restart_it(self):
        f = self.f
        f.check("12-16T11:00", space=OLD)
        f.edit("blocked", key="behind:srv", text="old news")
        x = f.check("12-19T00:00", space={"srv": host("6.18.66")})["behind:srv"]
        self.assertTrue(x["overdue"])
        self.assertNotIn("old news", x["blocker"])

    def test_the_page_keeps_its_text(self):
        f = self.f
        f.check("12-16T21:30", space=OLD)
        f.check("12-17T10:00", space=OLD)
        first = [x for x in f.prom().splitlines() if CVE in x]
        f.edit("blocked", key=KEY, text="something new")
        self.assertIn("something new", f.check("12-17T10:30", space=OLD)[KEY]["blocker"])
        f.check("12-17T11:00", space={"srv": host("6.18.66")})
        self.assertEqual([x for x in f.prom().splitlines() if CVE in x], first)

    def test_unreachable_host_keeps_and_gains_findings(self):
        f = self.f
        f.check("12-15T00:00", space=OLD)
        self.assertIn(KEY, f.check("12-16T21:30", space={"srv": None}))
        self.assertTrue(f.check("12-17T10:00", space={"srv": None})[KEY]["overdue"])

    def test_host_list_unreadable_keeps_hosts(self):
        f = self.f
        f.check("12-16T21:30", space=OLD)
        v = f.check("12-17T10:00", space={}, complete=False)
        self.assertIn(KEY, v)
        self.assertIn("source:hosts-space", v)
        # an inventory that was read and lacks the host: its findings stay
        # until someone looked
        v = f.check("12-17T10:30", space={"b": host("6.18.68")})
        self.assertIn(KEY, v)
        self.assertIn("no longer in its inventory", v["unknown:srv"]["note"])
        self.assertEqual(f.edit("forget", host="b"), 1)
        self.assertEqual(f.edit("forget", host="srv"), 0)
        v = f.check("12-17T11:00", space={"b": host("6.18.68")})
        self.assertEqual([k for k in v if ":srv" in k], [])
        # nothing open: just dropped
        self.assertEqual(list(f.check("12-17T11:30", space={"c": host("6.18.68")})), [])
        self.assertEqual(list(f.state()["hosts"]), ["c"])

    def test_laptop_clock_runs_only_while_reachable(self):
        f = self.f
        t = at("12-16T21:30")
        old, key = {"lap": host("6.18.67")}, f"exploited:lap:{CVE}"
        f.check(t, own=old)
        self.assertEqual(f.starts(), 1)
        off = f.check(t + 4 * D, own={"lap": None})
        self.assertFalse(off[key]["overdue"])
        self.assertNotIn("unknown:lap", off)
        n = f.starts()
        t += 5 * D
        for i in range(40):  # online, flapping
            v = f.check(t + i * H / 2, own=old if i % 3 else {"lap": None})
        self.assertTrue(v[key]["overdue"])
        self.assertGreater(f.starts(), n)

    def test_installed_but_not_booted(self):
        f = self.f
        v = f.check("12-16T21:30", own={"lap": host("6.18.67", "6.18.68")})
        self.assertIn("needs a restart", v[f"exploited:lap:{CVE}"]["blocker"])
        self.assertEqual(f.starts(), 0, "a laptop's restart is its owner's")
        v = f.check("12-16T22:00", own={"srv": host("6.18.67", "6.18.68")})
        self.assertIn("needs a reboot", v[KEY]["blocker"])
        self.assertEqual(f.starts(), 1, "a server's is the run's")


class Feeds(Base):
    def test_stale_feed_is_a_finding(self):
        f = self.f
        f.check("12-16T00:00", own=FIXED)
        f.down = {"services.nvd.nist.gov"}
        self.assertEqual(f.check("12-16T06:00", own=FIXED), {})
        self.assertEqual(list(f.check("12-16T12:30", own=FIXED)), ["source:nvd"])
        f.down = set()
        # and what it missed meanwhile is read then
        v = f.check("12-17T16:30", own=OLD)
        self.assertNotIn("source:nvd", v)
        self.assertIn("nvd", v[KEY]["note"])

    def test_everything_down_from_the_start(self):
        self.f.down = {"www.kernel.org", "www.cisa.gov", "services.nvd.nist.gov", "www.openwall.com", "channels.nixos.org"}
        self.f.check("12-16T00:00", own=OLD)
        v = self.f.check("12-16T13:00", own=OLD)
        self.assertEqual(sorted(v), ["source:channels", "source:kernel.org", "source:kev", "source:nvd", "source:oss-security"])

    def test_lost_cache_closes_nothing(self):
        f = self.f
        first = f.check("12-16T21:30", space=OLD)[KEY]["first_seen"]
        f.put("state/feeds.json", "{broken")
        f.down = {"cveawg.mitre.org", "www.kernel.org"}
        v = f.check("12-17T00:00", space=OLD)
        self.assertEqual(v[KEY]["first_seen"], first)
        self.assertIn("behind:srv", v)

    def test_lost_state_pages_instead_of_starting_over(self):
        f = self.f
        f.check("12-16T21:30", space=OLD)
        f.check("12-17T10:00", space=OLD)
        f.put("state/state.json", "")
        self.assertTrue(f.check("12-17T10:30", space=OLD)[KEY]["overdue"], "from the copy")
        f.put("state/state.json", "{")
        f.put("state/state.json.bak", "[]")
        self.assertTrue(f.check("12-17T11:00", space=OLD)[KEY]["overdue"], "nothing left: overdue")
        self.assertEqual(f.check("12-17T11:30", space=FIXED), {})

    def test_lost_state_while_a_host_is_away(self):
        f = self.f
        f.check("12-16T21:30", space=OLD)
        for n in ("state.json", "state.json.bak"):
            f.put("state/" + n, "{")
        f.check("12-17T00:00", space={"srv": None})
        self.assertTrue(f.check("12-17T00:30", space=OLD)[KEY]["overdue"])

    def test_a_state_from_another_version(self):
        f = self.f
        f.check("12-16T21:30", space=OLD)
        d = f.state()
        del d["hosts"]["srv"]["up"], d["findings"][KEY]["tries"]
        d["hosts"]["x"] = 3
        f.put("state/state.json", json.dumps(d))
        self.assertIn(KEY, f.check("12-16T22:00", space=OLD))

    def test_a_clock_that_ran_ahead(self):
        f = self.f
        f.check("12-20T00:00", space=OLD)
        f.now = at("12-18T00:00")
        self.assertIn("last_check_timestamp_seconds 0\n", f.prom(), "as if never checked: the blind alert")
        self.assertFalse(f.check("12-16T21:30", space=OLD)[KEY]["overdue"])
        self.assertTrue(f.check("12-17T09:30", space=OLD)[KEY]["overdue"])

    def test_a_rejected_cve(self):
        f = self.f
        f.check("12-16T21:30", space=OLD)
        f.answers = {f"/{CVE}": json.dumps({"cveMetadata": {"cveId": CVE, "state": "REJECTED"}, "containers": {"cna": {}}})}
        self.assertEqual([k for k in f.check("12-17T04:00", space=OLD) if CVE in k], [])
        self.assertNotIn("source:cve-records", f.check("12-17T18:00", space=OLD))

    def overdue_row(self):
        rows = [x for x in self.f.prom().splitlines() if f'bug="{CVE}"' in x]
        self.assertEqual(len(rows), 1, rows)
        self.assertIn('severity="critical"', rows[0])
        return rows[0].endswith(" 1")

    def test_an_undecided_critical_still_pages(self):
        f = self.f
        vague = json.dumps({"cveMetadata": {"cveId": CVE, "assignerShortName": "Linux", "state": "PUBLISHED"}, "containers": {"cna": {"affected": [
            {"vendor": "Linux", "product": "Linux", "defaultStatus": "unknown",
             "versions": [{"version": "7.3.9", "lessThanOrEqual": "7.3.*", "status": "unaffected"}]}]}}})
        # the record stops deciding before it is overdue
        f.check("12-16T21:30", space=OLD)
        f.answers = {f"/{CVE}": vague}
        f.check("12-17T04:00", space=OLD)
        self.assertFalse(self.overdue_row())
        f.check("12-17T09:31", space=OLD)
        self.assertTrue(self.overdue_row())
        # and while it pages, also from a series the record is silent about
        for t, h in (("12-17T16:00", OLD), ("12-17T23:00", {"srv": host("6.17.9")})):
            f.check(t, space=h)
            self.assertTrue(self.overdue_row(), t)

    def test_a_lost_cache_does_not_stop_the_clock(self):
        f = self.f
        f.check("12-16T21:30", space=OLD)
        for n in ("feeds.json", "feeds.json.bak"):
            f.put("state/" + n, "{")
        f.down = {"cveawg.mitre.org"}
        f.check("12-17T09:31", space=OLD)
        self.assertTrue(self.overdue_row())

    def test_a_backport_the_record_does_not_know(self):
        f = self.f
        f.answers = {f"/{CVE}": json.dumps({"cveMetadata": {"cveId": CVE, "assignerShortName": "x", "state": "PUBLISHED"}, "containers": {"cna": {"affected": [
            {"vendor": "Linux", "product": "Linux Kernel", "versions": [{"version": "6.1", "lessThan": "7.4", "status": "affected"}]}]}}})}
        self.assertEqual(f.check("12-16T21:30", space=FIXED)[KEY]["fixed_in"], "7.4")
        self.assertEqual(f.edit("not-affected", key=KEY, why="backported to 6.18.68"), 0)
        self.assertTrue(f.check("12-18T00:00", space=FIXED)[KEY]["not_affected"])
        self.assertFalse(f.view()[KEY]["overdue"])
        # a later one of the series has the backport too, another series or
        # an older kernel was never judged
        self.assertTrue(f.check("12-18T01:00", space={"srv": host("6.18.69")})[KEY]["not_affected"])
        self.assertFalse(f.check("12-18T02:00", space={"srv": host("6.12.122")})[KEY]["not_affected"])
        f.check("12-18T03:00", space=FIXED)
        self.assertEqual(f.edit("not-affected", key=KEY, why="backported"), 0)
        self.assertFalse(f.check("12-18T04:00", space=OLD)[KEY]["not_affected"])

    def test_a_dismissal_ends_while_undecided(self):
        f = self.f
        def rec(*versions):
            return {f"/{CVE}": json.dumps({"cveMetadata": {"cveId": CVE, "assignerShortName": "Linux", "state": "PUBLISHED"}, "containers": {"cna": {
                "affected": [{"vendor": "Linux", "product": "Linux", "versions": list(versions)}]}}})}
        f.answers = rec({"version": "4.20", "lessThan": "*", "status": "affected"})
        self.assertEqual(f.check("12-16T21:30", space=OLD)[KEY]["fixed_in"], "")
        self.assertEqual(f.edit("not-affected", key=KEY, why="module not built"), 0)
        f.answers = rec({"version": "7.3.9", "lessThanOrEqual": "7.3.*", "status": "unaffected"})
        self.assertTrue(f.check("12-17T04:00", space=OLD)[KEY]["not_affected"])
        self.assertFalse(f.check(at("12-16T21:30") + 30 * D, space=OLD)[KEY]["not_affected"])

    def test_one_odd_record_is_not_the_feed(self):
        f = self.f
        f.answers = {f"/{CVE}": "[]"}
        f.check("12-16T21:30", own=FIXED)
        v = f.check("12-17T10:00", own=FIXED)
        self.assertEqual(list(v), [f"unresolved:{CVE}"])
        f.answers = {}
        self.assertEqual(f.check("12-17T10:30", own=FIXED), {})

    def test_undecided_kernels(self):
        def rec(default, *versions):
            return json.dumps({"cveMetadata": {"cveId": CVE, "assignerShortName": "Linux", "state": "PUBLISHED"}, "containers": {"cna": {"affected": [
                {"vendor": "Linux", "product": "Linux Kernel", "defaultStatus": default, "versions": list(versions)}]}}})
        f = self.f
        old = {"srv": host("6.17.9"), "new": host("6.18.68")}
        fixes = [{"version": x, "lessThanOrEqual": x.rsplit(".", 1)[0] + ".*", "status": "unaffected"} for x in ("6.12.120", "6.18.68", "7.3.9")]
        f.answers = {f"/{CVE}": rec("unknown", *fixes)}
        x = f.check("12-16T21:30", space=old)
        key = f"unresolved:srv:{CVE}"
        self.assertEqual([k for k in x if CVE in k], [key])
        self.assertEqual(x[key]["fixed_in"], "6.18.68")
        self.assertEqual(f.edit("not-affected", key=key, why="x"), 1, "there is a fix")
        pr = pw.parse_record
        bounded = {"version": "6.1", "lessThan": "6.12.120", "status": "affected"}
        for want, versions in ((True, [{"version": "6.13", "lessThan": "*", "status": "affected"}, bounded]),
                               (None, [{"version": "6.18", "status": "affected"}, bounded]),
                               (None, [{"version": "before the fix", "status": "affected"}, bounded]),
                               (False, [bounded])):
            self.assertEqual(pw.affected(pr(json.loads(rec("unaffected", *versions))), (6, 18, 67)), want, versions)

    def test_a_record_that_disappears_closes_nothing(self):
        f = self.f
        first = f.check("12-16T21:30", space=OLD)[KEY]["first_seen"]
        gone = urllib.error.HTTPError("x", 404, "Not Found", None, io.BytesIO())
        empty = json.dumps({"cveMetadata": {"assignerShortName": "Linux", "state": "PUBLISHED"}, "containers": {"cna": {}}})
        for t, answer in (("12-17T04:00", gone), ("12-17T11:00", empty), ("12-17T18:00", "{}")):
            f.answers = {f"/{CVE}": answer}
            self.assertEqual(f.check(t, space=OLD)[KEY]["first_seen"], first)

    def test_a_series_left_out_once(self):
        f = self.f
        first = f.check("12-16T11:00", space=OLD)["behind:srv"]["first_seen"]
        rest = [{"version": v, "iseol": False} for v in ("7.3.9", "6.12.121", "6.6.164", "6.1.194")]
        f.answers = {"releases.json": json.dumps({"releases": rest})}
        self.assertEqual(f.check("12-16T12:00", space=OLD)["behind:srv"]["first_seen"], first)
        # for good: end of life
        for t in ("12-17T13:00", "12-19T13:30"):
            v = f.check(t, space=OLD)
        self.assertIn("eol:srv", v)

    def test_changed_formats_are_stale_not_quiet(self):
        cases = {
            "kev": ("known_exploited", json.dumps({"vulnerabilities": [{"cve": "CVE-2026-31431"}] * 1500})),
            "nvd": ("cveId=", json.dumps({"vulnerabilities": [{"cve": dict(NVD_CANARY, metrics={"ssvcV999": []})}]})),
            "oss-security": ("openwall.com", '<a class="x" href="3">x</a>'),
            "kernel.org": ("releases.json", '{"releases": []}'),
            "channels": ("channels.nixos.org", ""),
        }
        for name, (part, answer) in cases.items():
            with self.subTest(name), tempfile.TemporaryDirectory() as t:
                f = Fleet(t)
                f.check("12-16T00:00", own=FIXED)
                f.answers = {part: answer}
                self.assertEqual(list(f.check("12-16T12:30", own=FIXED)), [f"source:{name}"])

    def test_nvd_pages(self):
        items = [{"cve": {"id": f"CVE-2026-5{n:04}", "cisaExploitAdd": "x"}} for n in range(1500)]

        class Paged(pw.Net):
            def json(self, url):
                if "cveId=" in url:
                    return {"totalResults": 1, "vulnerabilities": [{"cve": NVD_CANARY}]}
                i = int(re.search(r"startIndex=(\d+)", url)[1])
                return {"totalResults": 1500, "vulnerabilities": items[i:i + 1000]}

            def pause(self):
                pass
        feeds = {"nvd_until": 9e9, "exploited": {}}  # a clock that once ran ahead
        pw.feed_nvd(feeds, Paged(), {}, at("12-16T00:00"))
        self.assertEqual(len(feeds["exploited"]), 1500)
        self.assertEqual(feeds["nvd_until"], at("12-16T00:00"))

    def test_a_feed_that_blows_up_costs_only_itself(self):
        f = self.f
        f.answers = {"openwall": RecursionError(), "nvd.nist": http.client.IncompleteRead(b"")}
        self.assertEqual(list(f.check("12-16T11:00", own=OLD)), ["behind:srv"])

    def test_cut_answers_and_time_budget(self):
        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.send_header("Content-Length", "10")
                self.end_headers()
                self.wfile.write(b"123" if self.path == "/cut" else b"1234567890")

            def log_message(self, *a):
                pass
        srv = http.server.HTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        self.addCleanup(srv.server_close)
        self.addCleanup(srv.shutdown)
        base = f"http://127.0.0.1:{srv.server_port}"
        net = pw.Net()
        self.assertEqual(net.text(base + "/ok"), "1234567890")
        with self.assertRaises(Exception):
            net.text(base + "/cut")
        net.deadline = 0
        with self.assertRaises(TimeoutError):
            net.text(base + "/ok")

    def test_one_withdrawn_post(self):
        self.f.answers = {"12/16/4": "gone"}
        v = self.f.check("12-16T21:30", space=OLD)
        self.assertIn(KEY, v)

    def test_a_post_on_the_line_of_its_tag(self):
        f = self.f
        f.answers = {"12/16/3": f"<pre style='x'>{CVE}: exploit attached\n&gt; quoted</pre>"}
        self.assertIn(KEY, f.check("12-16T21:30", space=OLD))
        f = Fleet(tempfile.mkdtemp(dir=self.f.tmp))
        f.answers = {"12/16/3": f"<pre>\n{CVE}\n&gt; is there an exploit?\nNo.</pre>"}
        self.assertNotIn(KEY, f.check("12-16T21:30", space=OLD))

    def test_hostile_text(self):
        rec = {"cveMetadata": {"assignerShortName": "Linux", "state": "PUBLISHED"},
               "containers": {"cna": {"affected": [{"vendor": "Linux", "product": "Linux", "versions": [
                   {"version": "$(id)", "status": "affected"},
                   {"version": "6.18", "lessThan": "; id", "status": "affected"},
                   {"version": "6.18.68", "lessThanOrEqual": "6.18.*", "status": "unaffected", "versionType": "semver"}]}]}}}
        self.assertEqual(pw.parse_record(rec)["entries"], [["unaffected", [6, 18, 68], None, "series"]])
        feeds = {"exploited": {}}
        pw.exploited(feeds, "CVE-2026-1; id", "kev", 0)
        self.assertEqual(feeds["exploited"], {})

    def test_record_versions(self):
        rec = pw.parse_record(REPLAY["records"][-1]["record"])
        for v, want in (("6.18.67", True), ("6.18.68", False), ("6.18.71", False), ("7.3.8", True), ("7.3.9", False),
                        ("7.4", False), ("4.19.3", False), ("5.15.200", True), ("6.17.9", True)):
            self.assertEqual(pw.affected(rec, pw.ver(v)), want, v)
        self.assertIsNone(pw.affected({"entries": [["affected", [5, 0, 0], None, "from"]]}, (6, 1, 0)))
        self.assertEqual(pw.fixed_in(rec, pw.ver("6.18.67")), (6, 18, 68))
        self.assertEqual(pw.fixed_in(rec, pw.ver("6.17.9")), (6, 18, 68), "none in 6.17: the next series")
        # other CNAs' ways to write it
        upto = {"entries": [["affected", [6, 1, 0], [6, 18, 67], "le"]]}
        self.assertEqual([pw.affected(upto, pw.ver(v)) for v in ("6.18.67", "6.18.68", "5.10.1")], [True, False, None])
        # a bug backported into an old series, before the general range
        back = {"entries": [["affected", [5, 10, 150], [5, 10, 231], "lt"], ["unaffected", [0, 0, 0], [6, 1, 0], "lt"],
                            ["unaffected", [5, 10, 231], None, "series"], ["unaffected", [6, 12, 0], None, "up"]]}
        self.assertTrue(pw.affected(back, (5, 10, 200)))
        self.assertFalse(pw.affected(back, (5, 10, 231)))


class Runs(Base):
    def test_the_request_is_noted_before_the_start_and_only_for_a_start(self):
        f = self.f
        asked = f.cfg["requested"] = os.path.join(f.tmp, "patch-alarm", ".requested")
        f.unit("activating")
        f.check("12-16T21:30", space=OLD)
        self.assertFalse(os.path.exists(asked), "busy: no start, no request")
        f.unit()
        f.put("refuse", "")
        f.check("12-16T21:50", space=OLD)
        self.assertEqual((f.rc, f.starts()), (1, 0))
        self.assertTrue(os.path.exists(asked), "noted before the start is tried")

    def test_busy_booting_refused_failed(self):
        f = self.f
        f.unit("activating")
        f.check("12-16T21:30", space=OLD)
        self.assertEqual(f.starts(), 0)
        f.unit()
        f.put("system", "starting")
        f.check("12-16T21:40", space=OLD)
        self.assertEqual(f.starts(), 0)
        f.put("system", "degraded")
        f.put("refuse", "")
        f.check("12-16T21:50", space=OLD)
        self.assertEqual((f.rc, f.starts()), (1, 0))
        os.remove(os.path.join(f.tmp, "refuse"))
        f.check("12-16T22:00", space=OLD)
        self.assertEqual((f.rc, f.starts()), (0, 1), "the refused start is tried again")
        f.check("12-16T22:31", space=OLD)
        self.assertEqual(f.starts(), 1, "a run that ended well is not repeated within 2 h")
        f.unit(result="exit-code")
        f.check("12-16T22:32", space=OLD)
        self.assertEqual(f.starts(), 2, "a failed one is, after 30 min")
        f.unit()
        f.check("12-17T00:33", space=OLD)
        self.assertEqual(f.starts(), 3, "still true after 2 h: again")

    def test_failing_runs_back_off_and_leave_room_for_a_critical(self):
        f = self.f
        f.unit(result="exit-code")
        t = at("12-16T11:00")
        for i in range(12):
            f.check(t + i * H / 2, space=OLD)
        self.assertEqual(f.starts(), 4, "after 0, 0.5, 1.5 and 3.5 h")
        n = f.starts()
        f.check("12-16T21:30", space=OLD)
        self.assertEqual(f.starts(), n + 1)
        f.check("12-16T22:00", space=OLD)
        self.assertEqual(f.starts(), n + 2)
        for i in range(48):
            f.check(at("12-16T22:30") + i * H / 2, space=OLD)
        self.assertLessEqual(f.starts(), 2 * 12 + 6)

    def test_blocked_is_not_hammered(self):
        f = self.f
        f.unit(result="exit-code")
        f.check("12-16T11:00", space=OLD)
        f.edit("blocked", key="behind:srv", text="x")
        for i in range(40):
            f.check(at("12-16T11:30") + i * H / 8, space=OLD)
        self.assertEqual(f.starts(), 1)

    def test_mitigation(self):
        f = self.f
        f.check("12-16T21:30", space=OLD)
        self.assertEqual(f.edit("mitigate", key=KEY, days=30, what="module blocked", persistent=False), 0)
        v = f.check("12-19T00:00", space=OLD)
        self.assertFalse(v[KEY]["overdue"])
        self.assertIn('mitigated="yes"', f.prom())
        self.assertEqual(v[KEY]["mitigated_until"], "2026-12-23T21:30Z", "at most 7 days")
        # a live block is gone after a restart into the same kernel
        self.assertTrue(f.check("12-19T01:00", space={"srv": host("6.18.67", boot="b2")})[KEY]["overdue"])
        self.assertEqual(f.edit("mitigate", key=KEY, days=30, what="sysctl in the config", persistent=True), 0)
        self.assertFalse(f.check("12-19T02:00", space={"srv": host("6.18.67", boot="b3")})[KEY]["overdue"])
        self.assertTrue(f.check("12-23T22:00", space={"srv": host("6.18.67", boot="b3")})[KEY]["overdue"])
        self.assertEqual(f.edit("mitigate", key=KEY, days=1, what="again", persistent=True), 1, "no extension past the limit")

    def test_not_affected_is_no_way_around_an_update(self):
        f = self.f
        f.check("12-16T21:30", space=OLD)
        self.assertEqual(f.edit("not-affected", key=KEY, why="no kTLS"), 1)
        self.assertEqual(f.edit("not-affected", key="behind:srv", why="x"), 1)
        # fixed only in another series: still an update
        f.check("12-16T22:00", space={"srv": host("6.17.9")})
        self.assertEqual(f.edit("not-affected", key=KEY, why="x"), 1)
        self.assertEqual(f.edit("blocked", key=KEY, text='the "build" fails\n{x}'), 0)
        self.assertRegex(f.prom(), r'blocked="the +build +fails +x "')


class Hosts(unittest.TestCase):
    """observe() with ./patch_watch.py really piped into a "space" (a shell
    with stubs for git, nix and ssh)."""

    def setUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.t = t.name
        self.home = os.path.join(self.t, "home")
        self.inv = {"one": {"web": {"t": "root@192.0.2.1", "c": "nixos"}, "mac": {"t": "root@192.0.2.9", "c": "darwin"}},
                    "two": {"web": {"t": "root@[2001:db8::1]:22022", "c": "nixos"}, "bad": {"t": "-oProxyCommand=id", "c": "nixos"}}}
        for clan, ms in self.inv.items():
            os.makedirs(os.path.join(self.home, clan))
            self.put(f"home/{clan}/inv", json.dumps(ms))
        self.stub("git", 'case "$*" in *rev-parse*) echo 1234 ;; esac')
        self.stub("nix", 'for a; do case $a in git+file://*) d=${a#git+file://}; cat "${d%%\\?*}/inv" ;; esac; done')
        self.stub("ssh", f"""echo "$*" >> {self.t}/ssh.log
case "$*" in
  *root@192.0.2.1*) v=6.18.67 ;; *"-p 22022 root@2001:db8::1"*) v=6.18.71 ;; *" ours "*) v=6.18.70 ;; *) exit 255 ;;
esac
printf '%s\\n0123abcd-0000-0000-0000-000000000000\\n%s\\n' $v $v""")
        os.environ["PATH"], old = f"{self.t}:{os.environ['PATH']}", os.environ["PATH"]
        self.addCleanup(os.environ.__setitem__, "PATH", old)
        self.cfg = {"self": pw.__file__, "suffix": "", "machines": ["ours", "off"], "laptops": [], "spaces": {
            "sp": {"clans": ["one", "two"], "command": ["env", f"HOME={self.home}", sys.executable, "-"]}}}

    def put(self, name, text):
        with open(os.path.join(self.t, name), "w") as f:
            f.write(text)

    def stub(self, name, text):
        self.put(name, "#!/bin/sh\n" + text + "\n")
        os.chmod(os.path.join(self.t, name), 0o755)

    def observe(self):
        with redirect_stderr(io.StringIO()):
            return pw.observe(self.cfg)

    def test_every_host_of_every_clan(self):
        o = self.observe()
        self.assertEqual({n: v and v[0] for n, v in o["own"]["hosts"].items()}, {"ours": "6.18.70", "off": None})
        self.assertEqual({n: v and v[0] for n, v in o["sp"]["hosts"].items()},
                         {"one/web": "6.18.67", "two/web": "6.18.71", "two/bad": None})
        self.assertEqual((o["sp"]["complete"], o["sp"]["other"]), (True, ["one/mac"]))
        with open(os.path.join(self.t, "ssh.log")) as f:
            self.assertNotIn("ProxyCommand", f.read())

    def test_an_unreadable_inventory_is_incomplete(self):
        self.put("home/two/inv", "error")
        o = self.observe()["sp"]
        self.assertEqual((o["complete"], list(o["hosts"])), (False, ["one/web"]))

    def test_an_endless_answer(self):
        self.cfg["spaces"]["sp"]["command"] = ["sh", "-c", "yes; exit 0", "sh"]
        self.assertEqual(self.observe()["sp"]["hosts"], {})
        self.assertEqual(pw.run(["sh", "-c", "yes >&2"], 30), (None, "", "answer too large"))
        self.assertEqual(pw.run(["sleep", "30"], 0.2), (None, "", "timeout"))
        self.assertEqual(pw.run(["cat"], 10, b"x" * 300000)[1], "x" * 300000)
        self.assertEqual(pw.run(["/nonexistent"], 1)[0], None)

    def test_packages(self):
        p = "/nix/store/" + "a" * 32
        self.stub("ssh", f"printf '%s\\n' '{p}-foo-1.2' '{p}-bar-3 do $(id)' '{p}-src-1.tar.gz'")
        with redirect_stdout(io.StringIO()):
            self.assertEqual(pw.cmd_packages(self.cfg, self.t), 1)  # two/bad is no address
        with open(os.path.join(self.t, "one__web.pkgs")) as f:
            self.assertEqual(f.read(), "foo\t1.2\n")

    def test_a_hostile_space(self):
        v = ["6.18.71", "b", "6.18.71"]
        for answer in ({"hosts": {"ours": v}, "other": [], "errors": []}, {"hosts": {"three/x": v}, "other": [], "errors": []},
                       {"hosts": {"one/../x": v}, "other": [], "errors": []}, {"hosts": {f"one/{i}": v for i in range(200)}, "other": [], "errors": []},
                       "[" * 200000, "", {"hosts": {}}):
            self.put("answer", answer if isinstance(answer, str) else json.dumps(answer))
            self.cfg["spaces"]["sp"]["command"] = ["sh", "-c", f"cat {self.t}/answer", "sh"]
            o = self.observe()
            self.assertEqual((o["sp"]["hosts"], o["sp"]["complete"]), ({}, False))
            self.assertEqual(o["own"]["hosts"]["ours"][0], "6.18.70")
        self.put("answer", json.dumps({"hosts": {"one/a": ["6.18.71; id", "b", "x"], "one/b": 3}, "other": ["$(id)"], "errors": [["one", "do this"]]}))
        o = self.observe()["sp"]
        self.assertEqual(o, {"hosts": {"one/a": None, "one/b": None}, "complete": False, "other": []})


class Export(unittest.TestCase):
    def test_bad_input(self):
        for raw in ("", "[]", "{}", '{"last_check": "x"}', '{"last_check": 1, "hosts": [1], "findings": []}', "[" * 100000):
            with self.assertRaises((ValueError, KeyError, TypeError, AttributeError, OverflowError, RecursionError)):
                pw.export(raw, 0)

    def test_a_future_check_time_cannot_hide_a_dead_check(self):
        self.assertIn("timestamp_seconds 0\n", pw.export('{"last_check": 9e12, "hosts": [], "findings": [], "counts": {"open": 0, "not-affected": 0}}', 5))


if __name__ == "__main__":
    unittest.main()
