"""dhcp-reservations' converge logic against a real `uci` on a scratch config dir.

`uci` on PATH is a wrapper adding `-c <dir>`, so the generated script runs
unchanged, as it would on the router; the dnsmasq reload is `true`.
"""

import os
import shlex
import stat
import subprocess
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from router_cm_beryl import dhcp  # noqa: E402

# The Beryl's dhcp config as read on 2026-12-19 (hosts and the lan pool; the rest trimmed).
BERYL = """
config dnsmasq
\toption domain 'lan'
\toption leasefile '/tmp/dhcp.leases'

config dhcp 'lan'
\toption interface 'lan'
\toption start '100'
\toption limit '150'

config host
\toption mac 'D8:BC:38:58:E7:C0'
\toption ip '192.168.8.10'
\toption tag 'esp32-58E7C0'

config dhcp 'wan6'
\toption interface 'wan6'

config host
\toption name 'tv'
\toption mac '38:26:56:72:7a:9a'
\toption ip '192.168.8.204'
"""

LEASES = """172800 20:f8:3b:09:fc:ea 192.168.8.248 home-assistant-voice-09fcea 01:20:f8:3b:09:fc:ea
172800 38:26:56:72:7a:9a 192.168.8.204 tv 01:38:26:56:72:7a:9a
172800 6c:cf:39:00:3c:a9 192.168.8.219 cm-pi 01:6c:cf:39:00:3c:a9
172800 02:43:51:07:00:01 192.168.8.158 nixos *
"""

WANT = {
    "tv": {"mac": "38:26:56:72:7a:9a", "ip": "192.168.8.204", "name": "tv"},
    "esp32-58e7c0": {"mac": "d8:bc:38:58:e7:c0", "ip": "192.168.8.10"},
    "voice-pe": {"mac": "20:f8:3b:09:fc:ea", "ip": "192.168.8.248", "name": "home-assistant-voice-09fcea"},
}


class FakeRouter:
    def __init__(self, tmp: Path, config: str = BERYL):
        self.conf = tmp / "config"
        self.conf.mkdir()
        (self.conf / "dhcp").write_text(config)
        bindir = tmp / "bin"
        bindir.mkdir()
        real = subprocess.run(["sh", "-c", "command -v uci"], capture_output=True, text=True, check=True).stdout.strip()
        wrapper = bindir / "uci"
        # its own save dir for staged changes (uci's default /tmp/.uci is shared)
        save = tmp / "save"
        save.mkdir()
        wrapper.write_text(
            f"#!/bin/sh\nexec {shlex.quote(real)} -c {shlex.quote(str(self.conf))} -t {shlex.quote(str(save))} \"$@\"\n"
        )
        wrapper.chmod(wrapper.stat().st_mode | stat.S_IEXEC)
        self.env = dict(os.environ, PATH=f"{bindir}:{os.environ['PATH']}")

    def sh(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(["sh", "-c", script], capture_output=True, text=True, env=self.env)

    def show(self) -> str:
        r = self.sh("uci -X show dhcp")
        assert r.returncode == 0, r.stderr
        return r.stdout

    def hosts(self):
        return dhcp.hosts(dhcp.parse_show(self.show()))

    def converge(self, want, **kw):
        steps = dhcp.plan(self.hosts(), dhcp.wanted(want, "192.168.8.0/24", "192.168.8.1"), **kw)
        if steps:
            r = self.sh(dhcp.script(steps, reload="true"))
            assert r.returncode == 0, r.stderr
        return steps


def by_mac(hosts):
    return {m: h for h in hosts for m in h.macs}


def test_converge_adds_only_the_missing_reservation(tmp_path):
    r = FakeRouter(tmp_path)
    steps = r.converge(WANT)
    assert [s[0].split(":")[0] for s in steps] == ["add voice-pe"]
    h = by_mac(r.hosts())
    assert h["20:f8:3b:09:fc:ea"].ip == "192.168.8.248"
    assert h["20:f8:3b:09:fc:ea"].name == "home-assistant-voice-09fcea"
    # untouched: the ESP's GL tag, the tv's section id, the non-host sections
    assert dict(h["d8:bc:38:58:e7:c0"].other) == {"tag": "esp32-58E7C0"}
    sections = dhcp.parse_show(r.show())
    assert sections["lan"]["start"] == ["100"] and "wan6" in sections
    # idempotent
    assert r.converge(WANT) == []


def test_converge_changes_ip_and_name_in_place(tmp_path):
    r = FakeRouter(tmp_path)
    r.converge(WANT)
    before = by_mac(r.hosts())["38:26:56:72:7a:9a"].section
    want = dict(WANT, tv={"mac": "38:26:56:72:7A:9A", "ip": "192.168.8.205"})
    steps = r.converge(want)
    assert len(steps) == 1 and "ip 192.168.8.204 -> 192.168.8.205" in steps[0][0] and "name tv -> (none)" in steps[0][0]
    tv = by_mac(r.hosts())["38:26:56:72:7a:9a"]
    assert (tv.section, tv.ip, tv.name) == (before, "192.168.8.205", "")
    assert r.converge(want) == []


def test_converge_deletes_undeclared_and_duplicates(tmp_path):
    extra = BERYL + "\nconfig host\n\toption mac 'aa:bb:cc:dd:ee:ff'\n\toption ip '192.168.8.50'\n" \
        "\nconfig host\n\toption mac '38:26:56:72:7a:9a'\n\toption ip '192.168.8.60'\n"
    r = FakeRouter(tmp_path, extra)
    keep = r.converge(WANT, delete_undeclared=False)
    assert any("second host section" in s[0] for s in keep)
    assert "aa:bb:cc:dd:ee:ff" in by_mac(r.hosts())
    r.converge(WANT)
    hs = r.hosts()
    assert sorted(m for h in hs for m in h.macs) == sorted(w["mac"] for w in WANT.values())
    assert len(hs) == 3


def test_a_failing_command_changes_nothing(tmp_path):
    r = FakeRouter(tmp_path)
    before = (r.conf / "dhcp").read_text()
    steps = dhcp.plan(r.hosts(), dhcp.wanted(WANT, "192.168.8.0/24", "192.168.8.1"))
    steps.append(("boom", ["uci set dhcp.nosuchsection.ip=1"]))
    res = r.sh(dhcp.script(steps, reload="true"))
    assert res.returncode == 13
    assert (r.conf / "dhcp").read_text() == before
    assert r.sh("uci changes dhcp").stdout == ""


def test_foreign_staged_changes_refused(tmp_path):
    r = FakeRouter(tmp_path)
    before = (r.conf / "dhcp").read_text()
    assert r.sh("uci set dhcp.lan.limit=10").returncode == 0
    steps = dhcp.plan(r.hosts(), dhcp.wanted(WANT, "192.168.8.0/24", "192.168.8.1"))
    res = r.sh(dhcp.script(steps, reload="true"))
    assert res.returncode == 12
    assert (r.conf / "dhcp").read_text() == before
    assert "dhcp.lan.limit" in r.sh("uci changes dhcp").stdout  # theirs, untouched


def test_reload_failure_is_reported(tmp_path):
    r = FakeRouter(tmp_path)
    steps = dhcp.plan(r.hosts(), dhcp.wanted(WANT, "192.168.8.0/24", "192.168.8.1"))
    assert r.sh(dhcp.script(steps, reload="false")).returncode == 15


@pytest.mark.parametrize(
    "want, msg",
    [
        ({"a": {"mac": "zz", "ip": "192.168.8.5"}}, "bad MAC"),
        ({"a": {"mac": "aa:bb:cc:dd:ee:01", "ip": "192.168.9.5"}}, "not a host address"),
        ({"a": {"mac": "aa:bb:cc:dd:ee:01", "ip": "192.168.8.1"}}, "not a host address"),
        ({"a": {"mac": "aa:bb:cc:dd:ee:01", "ip": "192.168.8.5"}, "b": {"mac": "AA:BB:CC:DD:EE:01", "ip": "192.168.8.6"}}, "same MAC"),
        ({"a": {"mac": "aa:bb:cc:dd:ee:01", "ip": "192.168.8.5"}, "b": {"mac": "aa:bb:cc:dd:ee:02", "ip": "192.168.8.5"}}, "same IP"),
        ({"a": {"mac": "aa:bb:cc:dd:ee:01", "ip": "192.168.8.5", "name": "x'; reboot"}}, "bad host name"),
    ],
)
def test_wanted_rejects(want, msg):
    with pytest.raises(dhcp.DhcpError, match=msg):
        dhcp.wanted(want, "192.168.8.0/24", "192.168.8.1")


def test_lease_conflict_refused_and_move_noted():
    leases = dhcp.parse_leases(LEASES)
    want = dhcp.wanted(WANT, "192.168.8.0/24", "192.168.8.1")
    assert dhcp.check_leases(want, leases) == []
    clash = dhcp.wanted({"voice-pe": {"mac": "20:f8:3b:09:fc:ea", "ip": "192.168.8.219"}}, "192.168.8.0/24", "192.168.8.1")
    with pytest.raises(dhcp.DhcpError, match="leased to another device"):
        dhcp.check_leases(clash, leases)
    move = dhcp.wanted({"voice-pe": {"mac": "20:f8:3b:09:fc:ea", "ip": "192.168.8.30"}}, "192.168.8.0/24", "192.168.8.1")
    assert dhcp.check_leases(move, leases) == ["voice-pe holds a lease on 192.168.8.248; it moves to 192.168.8.30 when it next renews"]


def test_multi_mac_section_refused():
    hs = dhcp.hosts(dhcp.parse_show("dhcp.cfg1=host\ndhcp.cfg1.mac='20:f8:3b:09:fc:ea aa:bb:cc:dd:ee:ff'\ndhcp.cfg1.ip='192.168.8.9'\n"))
    with pytest.raises(dhcp.DhcpError, match="several MACs"):
        dhcp.plan(hs, dhcp.wanted(WANT, "192.168.8.0/24", "192.168.8.1"))


# --- local DNS records (lan_dns_* domain sections) ---------------------------

GL_DOMAIN = "\nconfig domain\n\toption name 'console.gl-inet.com'\n\toption ip '192.168.8.1'\n"
DNS = {"webtor.davhau.com": "192.168.8.20", "tv.davhau.com": "192.168.8.20"}


def converge_local(r, records):
    steps = dhcp.plan_local(dhcp.parse_show(r.show()), dhcp.wanted_local(records, "192.168.8.0/24"))
    if steps:
        res = r.sh(dhcp.script(steps, reload="true"))
        assert res.returncode == 0, res.stderr
    return steps


def test_local_dns_added_idempotent_and_gl_untouched(tmp_path):
    r = FakeRouter(tmp_path, BERYL + GL_DOMAIN)
    steps = converge_local(r, DNS)
    assert sorted(s[0] for s in steps) == ["local DNS tv.davhau.com -> 192.168.8.20", "local DNS webtor.davhau.com -> 192.168.8.20"]
    secs = dhcp.parse_show(r.show())
    assert secs["lan_dns_webtor_davhau_com"] == {".type": "domain", "name": ["webtor.davhau.com"], "ip": ["192.168.8.20"]}
    gl = [o for s, o in secs.items() if o.get(".type") == "domain" and not s.startswith("lan_dns_")]
    assert gl == [{".type": "domain", "name": ["console.gl-inet.com"], "ip": ["192.168.8.1"]}]
    assert converge_local(r, DNS) == []
    # the reservations' converge leaves them alone (they are not host sections)
    r.converge(WANT)
    assert "lan_dns_tv_davhau_com" in dhcp.parse_show(r.show())


def test_local_dns_changed_and_undeclared_deleted(tmp_path):
    r = FakeRouter(tmp_path, BERYL + GL_DOMAIN)
    converge_local(r, DNS)
    steps = converge_local(r, {"webtor.davhau.com": "192.168.8.21"})
    assert sorted(s[0].split(":")[0] for s in steps) == ["delete lan_dns_tv_davhau_com", "local DNS webtor.davhau.com -> 192.168.8.21 (replace)"]
    secs = dhcp.parse_show(r.show())
    assert secs["lan_dns_webtor_davhau_com"]["ip"] == ["192.168.8.21"]
    assert "lan_dns_tv_davhau_com" not in secs
    assert any(o.get("name") == ["console.gl-inet.com"] for o in secs.values())


@pytest.mark.parametrize(
    "records, msg",
    [
        ({"not a name": "192.168.8.20"}, "not a host name"),
        ({"x.davhau.com; reboot": "192.168.8.20"}, "not a host name"),
        ({"x.davhau.com": "10.0.0.1"}, "not a host address"),
        ({"x.davhau.com": "192.168.8.255"}, "not a host address"),
        ({"x.davhau.com": "nope"}, "bad IPv4"),
    ],
)
def test_local_dns_rejects(records, msg):
    with pytest.raises(dhcp.DhcpError, match=msg):
        dhcp.wanted_local(records, "192.168.8.0/24")


def test_nslookup_answer_parsing():
    from router_cm_beryl import cli

    # busybox nslookup on the Beryl, as read 2026-12-20
    hit = "Server:\t\t127.0.0.1\nAddress:\t127.0.0.1#53\n\nName:      tv.davhau.com\nAddress 1: 192.168.8.20\n"
    miss = "Server:\t\t127.0.0.1\nAddress:\t127.0.0.1#53\n"
    other = "Server:\t\t127.0.0.1\nAddress:\t127.0.0.1#53\n\nName:      tv.davhau.com\nAddress 1: 38.89.142.76\nAddress 2: 2405:9800:b901:94e3::c0de:ba5e\n"
    assert cli.answers(hit, "192.168.8.20")
    assert not cli.answers(miss, "192.168.8.20")
    assert not cli.answers(other, "192.168.8.20")
    assert not cli.answers(miss, "127.0.0.1")  # the server header is no answer
