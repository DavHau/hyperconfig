"""Static DHCP leases on the Beryl: uci `dhcp.@host[]` sections (name/mac/ip).

Pure logic, no ssh: parse `uci -X show dhcp` and /tmp/dhcp.leases, check a
declared set of reservations, and plan the uci commands that turn the
router's host sections into it. ./client.py runs the plan on the router;
tests/test_dhcp.py runs it against a real `uci` on a scratch config dir.

Matching is by MAC (case-insensitive). Per host section only `mac`, `ip`
and `name` are managed; other options (GL's `tag`, a lease time) are left
alone. A host section whose MAC no reservation declares is deleted
(converge), and so is a second section for an already matched MAC.
"""

import ipaddress
import re
import shlex
from dataclasses import dataclass

MAC = re.compile(r"^[0-9a-f]{2}(:[0-9a-f]{2}){5}$")
# dnsmasq host names: a DNS label
NAME = re.compile(r"^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$")
DNSMASQ_RELOAD = "/etc/init.d/dnsmasq reload"


class DhcpError(Exception):
    pass


@dataclass(frozen=True)
class Host:
    section: str  # cfgXXXXXX (anonymous) or a named section
    macs: tuple[str, ...]  # lowercased
    ip: str
    name: str
    other: tuple[tuple[str, str], ...]  # unmanaged options, for display


@dataclass(frozen=True)
class Lease:
    mac: str
    ip: str
    hostname: str
    expires: int


@dataclass(frozen=True)
class Want:
    key: str  # the reservation's key in sites.nix
    mac: str
    ip: str
    name: str | None


def parse_show(text: str) -> dict[str, dict]:
    """`uci -X show <config>` -> {section: {".type": type, option: [values]}}, in file order."""
    sections: dict[str, dict] = {}
    for line in text.splitlines():
        key, sep, raw = line.partition("=")
        if not sep:
            continue
        parts = key.split(".")
        values = shlex.split(raw)
        if len(parts) == 2:
            sections.setdefault(parts[1], {})[".type"] = values[0] if values else ""
        elif len(parts) == 3:
            sections.setdefault(parts[1], {})[parts[2]] = values
    return sections


def hosts(sections: dict[str, dict]) -> list[Host]:
    out = []
    for sec, opts in sections.items():
        if opts.get(".type") != "host":
            continue
        # `mac` may be a list or one space-separated string of several MACs
        macs = tuple(m.lower() for v in opts.get("mac", []) for m in v.split())
        out.append(
            Host(
                section=sec,
                macs=macs,
                ip=" ".join(opts.get("ip", [])),
                name=" ".join(opts.get("name", [])),
                other=tuple((k, " ".join(v)) for k, v in opts.items() if k not in (".type", "mac", "ip", "name")),
            )
        )
    return out


def parse_leases(text: str) -> list[Lease]:
    """dnsmasq's lease file: `<expiry> <mac> <ip> <hostname|*> <client-id|*>`."""
    out = []
    for line in text.splitlines():
        f = line.split()
        if len(f) < 4 or not f[0].isdigit():
            continue
        out.append(Lease(mac=f[1].lower(), ip=f[2], hostname="" if f[3] == "*" else f[3], expires=int(f[0])))
    return out


def wanted(reservations: dict, lan: str, router_ip: str) -> list[Want]:
    """Check the declared reservations ({key: {mac, ip, name?}}) and normalise them."""
    net = ipaddress.IPv4Network(lan)
    gw = ipaddress.IPv4Address(router_ip)
    out, macs, ips, names = [], {}, {}, {}
    for key, r in sorted(reservations.items()):
        mac = str(r.get("mac", "")).lower()
        if not MAC.match(mac):
            raise DhcpError(f"reservation {key}: bad MAC {r.get('mac')!r}")
        try:
            ip = ipaddress.IPv4Address(r.get("ip", ""))
        except ValueError:
            raise DhcpError(f"reservation {key}: bad IPv4 {r.get('ip')!r}") from None
        if ip not in net or ip in (net.network_address, net.broadcast_address, gw):
            raise DhcpError(f"reservation {key}: {ip} is not a host address of {net} other than the router's")
        name = r.get("name")
        if name is not None and not NAME.match(name):
            raise DhcpError(f"reservation {key}: bad host name {name!r} (one DNS label)")
        for seen, value, what in ((macs, mac, "MAC"), (ips, str(ip), "IP"), (names, name, "name")):
            if value is None:
                continue
            if value in seen:
                raise DhcpError(f"reservations {seen[value]} and {key}: same {what} {value}")
            seen[value] = key
        out.append(Want(key=key, mac=mac, ip=str(ip), name=name))
    return out


def check_leases(want: list[Want], leases: list[Lease]) -> list[str]:
    """Refuse an address another device holds a lease on (two devices, one IP);
    return notes for devices that move at their next renewal."""
    notes = []
    for w in want:
        for l in leases:
            if l.ip == w.ip and l.mac != w.mac:
                raise DhcpError(
                    f"reservation {w.key}: {w.ip} is leased to another device ({l.mac} {l.hostname or '-'}); "
                    "pick a free address"
                )
            if l.mac == w.mac and l.ip != w.ip:
                notes.append(f"{w.key} holds a lease on {l.ip}; it moves to {w.ip} when it next renews")
    return notes


def plan(have: list[Host], want: list[Want], delete_undeclared: bool = True) -> list[tuple[str, list[str]]]:
    """[(description, uci commands)] turning the host sections `have` into `want`.

    Commands only; ./client.py wraps them (revert on failure, commit,
    dnsmasq reload). `id` is a shell variable set by `uci add`.
    """
    q = shlex.quote
    by_mac: dict[str, list[Host]] = {}
    for h in have:
        for m in h.macs:
            by_mac.setdefault(m, []).append(h)
    for h in have:
        if len(h.macs) > 1 and any(m in {w.mac for w in want} for m in h.macs):
            raise DhcpError(f"host section {h.section} lists several MACs ({' '.join(h.macs)}); fix it by hand first")
    steps: list[tuple[str, list[str]]] = []
    kept: set[str] = set()
    for w in want:
        hits = by_mac.get(w.mac, [])
        if not hits:
            cmds = ["id=$(uci add dhcp host)", f"uci set dhcp.$id.mac={q(w.mac)}", f"uci set dhcp.$id.ip={q(w.ip)}"]
            if w.name is not None:
                cmds.append(f"uci set dhcp.$id.name={q(w.name)}")
            steps.append((f"add {w.key}: {w.mac} -> {w.ip}" + (f" name {w.name}" if w.name else ""), cmds))
            continue
        h, extra = hits[0], hits[1:]
        kept.add(h.section)
        cmds, what = [], []
        if h.ip != w.ip:
            cmds.append(f"uci set dhcp.{h.section}.ip={q(w.ip)}")
            what.append(f"ip {h.ip or '-'} -> {w.ip}")
        if w.name is None and h.name:
            cmds.append(f"uci delete dhcp.{h.section}.name")
            what.append(f"name {h.name} -> (none)")
        elif w.name is not None and h.name != w.name:
            cmds.append(f"uci set dhcp.{h.section}.name={q(w.name)}")
            what.append(f"name {h.name or '-'} -> {w.name}")
        if cmds:
            steps.append((f"change {w.key} ({h.section}, {w.mac}): " + ", ".join(what), cmds))
        for x in extra:
            kept.add(x.section)
            steps.append((f"delete {x.section}: a second host section for {w.mac}", [f"uci delete dhcp.{x.section}"]))
    if delete_undeclared:
        for h in have:
            if h.section not in kept:
                steps.append(
                    (
                        f"delete {h.section}: {' '.join(h.macs) or '(no mac)'} -> {h.ip or '-'}"
                        + (f" name {h.name}" if h.name else "")
                        + " (not declared)",
                        [f"uci delete dhcp.{h.section}"],
                    )
                )
    return steps


# --- local DNS records (uci `dhcp` sections of type `domain`) ---------------
#
# A LAN-only A record: dnsmasq answers it from its hosts file (/tmp/hosts),
# so an IPv4-only LAN client reaches a LAN server by its LAN address instead
# of the name's public IPv4 (som's, borrowed from sgp: a 4K stream to the TV
# went out the home uplink and back through that tunnel at ~30 Mbit/s).
# Only A: the name's AAAA is still asked upstream (dnsmasq forwards a type
# its hosts file lacks), so dual-stack clients keep the public v6 they use.
# Ours are the named sections `lan_dns_<name>`; GL's own anonymous ones
# (console.gl-inet.com) are never touched.

LOCAL_PREFIX = "lan_dns_"
FQDN = re.compile(r"^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")


@dataclass(frozen=True)
class Record:
    section: str
    name: str
    ip: str


def local_section(name: str) -> str:
    return LOCAL_PREFIX + re.sub(r"[^a-z0-9]", "_", name)


def wanted_local(records: dict, lan: str) -> list[Record]:
    """Check the declared {name: ipv4} records: FQDNs, addresses on the LAN, one section each."""
    net = ipaddress.IPv4Network(lan)
    out, seen = [], {}
    for name, ip in sorted(records.items()):
        name = str(name).lower()
        if not FQDN.match(name):
            raise DhcpError(f"local DNS {name!r}: not a host name")
        try:
            addr = ipaddress.IPv4Address(ip)
        except ValueError:
            raise DhcpError(f"local DNS {name}: bad IPv4 {ip!r}") from None
        if addr not in net or addr in (net.network_address, net.broadcast_address):
            raise DhcpError(f"local DNS {name}: {addr} is not a host address of {net}")
        sec = local_section(name)
        if sec in seen:
            raise DhcpError(f"local DNS {seen[sec]} and {name}: same uci section {sec}")
        seen[sec] = name
        out.append(Record(section=sec, name=name, ip=str(addr)))
    return out


def plan_local(sections: dict[str, dict], want: list[Record]) -> list[tuple[str, list[str]]]:
    """[(description, uci commands)] turning our `lan_dns_*` sections into `want` (others deleted)."""
    q = shlex.quote
    have = {s: o for s, o in sections.items() if s.startswith(LOCAL_PREFIX)}
    steps = []
    for w in want:
        o = have.pop(w.section, None)
        if o is not None and o.get(".type") == "domain" and o.get("name") == [w.name] and o.get("ip") == [w.ip] \
                and set(o) == {".type", "name", "ip"}:
            continue
        cmds = [f"uci delete dhcp.{w.section}"] if o is not None else []
        cmds += [f"uci set dhcp.{w.section}=domain", f"uci set dhcp.{w.section}.name={q(w.name)}",
                 f"uci set dhcp.{w.section}.ip={q(w.ip)}"]
        steps.append((f"local DNS {w.name} -> {w.ip}" + (" (replace)" if o is not None else ""), cmds))
    for sec, o in have.items():
        steps.append((f"delete {sec}: local DNS {' '.join(o.get('name', [])) or '-'} (not declared)", [f"uci delete dhcp.{sec}"]))
    return steps


def script(steps: list[tuple[str, list[str]]], reload: str = DNSMASQ_RELOAD) -> str:
    """One shell script: all commands or none (uci revert), then commit + reload.

    Exit codes stay clear of ssh's 255 and sshpass's 1-6 (5 = wrong
    password); each failure says what state it left on stderr:
    12 other staged changes (nothing done), 13 a command failed (reverted),
    14 commit failed, 15 committed but the dnsmasq reload failed (not live).
    Changes someone else staged (GL's web UI) would be committed with ours
    or thrown away by the revert, hence 12.
    """
    cmds = [c for _, cs in steps for c in cs]
    return (
        '[ -z "$(uci changes dhcp)" ] || { echo "uci has staged dhcp changes from elsewhere; nothing done" >&2; exit 12; }; '
        f"{{ {' && '.join(cmds)}; }} || {{ uci revert dhcp; echo 'a uci command failed; reverted, nothing changed' >&2; exit 13; }}; "
        "uci commit dhcp || { echo 'uci commit dhcp failed; our changes are left staged (uci revert dhcp drops them)' >&2; exit 14; }; "
        f"{reload} >/dev/null 2>&1 || {{ echo 'committed, but the dnsmasq reload failed: not live until /etc/init.d/dnsmasq reload' >&2; exit 15; }}"
    )
