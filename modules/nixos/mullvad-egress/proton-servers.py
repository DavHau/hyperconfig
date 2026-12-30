#!/usr/bin/env python3
"""ProtonVPN WireGuard servers for som's torrent tunnel (./default.nix).

Proton's own server API (api.protonvpn.ch/vpn/v1/logicals) needs a signed-in
session with the "vpn" scope since 2026 (an anonymous session gets 403
"MissingScopes: vpn"), so the list comes from gluetun's community-maintained
server data (github.com/qdm12/gluetun-servers, MIT, refreshed from Proton's
API by its maintainer): per server its name, entry IP, WireGuard public key
and feature flags (port_forward = P2P with NAT-PMP). It has no IPv6 flag,
but lists an IPv6 entry address exactly for the servers that pass IPv6
through the tunnel (measured from som 2026-12-20, 7 of 7): that is
`ipv6` here (false: the failover tries the server only after the others,
./egress.nix relays' v4Only).

    proton-servers.py refresh   # update ./proton-servers.json in place
    proton-servers.py check     # exit 1 if a pinned server changed or is gone
    proton-servers.py candidates [--countries Singapore,Malaysia]

`refresh` keeps the pinned servers and their order (the order is the
failover order, chosen by measurements from som: ./proton-servers.json
`_doc`) and rewrites only their endpoint, public key and `ipv6`; a pinned server
that vanished or lost port forwarding is dropped with a warning (the list
must keep at least two). New servers are only listed (`candidates`): adding
one is a measured choice (handshake, NAT-PMP, throughput from som), not a
mechanical one. Run by the weekly inputs bump (its SKILL.md).
"""
import ipaddress
import json
import os
import re
import sys
import urllib.request

URL = "https://raw.githubusercontent.com/qdm12/gluetun-servers/main/pkg/servers/protonvpn.json"
HERE = os.path.dirname(os.path.abspath(__file__))
PINNED = os.path.join(HERE, "proton-servers.json")
KEY = re.compile(r"[A-Za-z0-9+/]{43}=")


def public_ip4(ip):
    """A dotted-quad public IPv4 address (no leading zeros, no private range)."""
    try:
        a = ipaddress.IPv4Address(ip)
    except ValueError:
        return False
    return str(a) == ip and a.is_global


def fetch():
    req = urllib.request.Request(URL, headers={"User-Agent": "hyperconfig-proton-servers"})
    with urllib.request.urlopen(req, timeout=60) as r:
        data = json.load(r)
    # P2P WireGuard servers with port forwarding, by name
    out = {}
    for s in data["servers"]:
        if s.get("vpn") != "wireguard" or not s.get("port_forward"):
            continue
        ips = [ip for ip in s.get("ips", []) if isinstance(ip, str) and public_ip4(ip)]
        key = s.get("wgpubkey", "")
        if not ips or not isinstance(key, str) or not KEY.fullmatch(key):
            continue
        out[s["server_name"]] = {
            "endpoint": f"{ips[0]}:51820",
            "publicKey": key,
            "ipv6": any(isinstance(ip, str) and ":" in ip for ip in s.get("ips", [])),
            "country": s.get("country", ""),
            "city": s.get("city", ""),
        }
    return data.get("timestamp"), out


def load():
    with open(PINNED) as f:
        return json.load(f)


def render(pinned):
    """The file as it is kept: one server per line, so a diff shows what moved."""
    fields = []
    for k, v in pinned.items():
        if k == "servers":
            rows = ",\n".join("    { " + json.dumps(s, ensure_ascii=False)[1:-1] + " }" for s in v)
            fields.append(f'  "servers": [\n{rows}\n  ]')
        else:
            fields.append(f"  {json.dumps(k)}: {json.dumps(v, ensure_ascii=False)}")
    return "{\n" + ",\n".join(fields) + "\n}\n"


def save(pinned):
    with open(PINNED + ".tmp", "w") as f:
        f.write(render(pinned))
    os.replace(PINNED + ".tmp", PINNED)


def diff(pinned, upstream):
    """(changed, gone): pinned servers whose endpoint/key moved, and gone ones."""
    changed, gone = [], []
    for s in pinned["servers"]:
        u = upstream.get(s["name"])
        if u is None:
            gone.append(s["name"])
        elif (u["endpoint"], u["publicKey"], u["ipv6"]) != (s["endpoint"], s["publicKey"], s.get("ipv6", True)):
            changed.append((s["name"], u))
    return changed, gone


def main(argv):
    cmd = argv[1] if len(argv) > 1 else "check"
    stamp, upstream = fetch()
    pinned = load()
    changed, gone = diff(pinned, upstream)
    if cmd == "check":
        for n, u in changed:
            print(f"changed: {n} -> {u['endpoint']} {u['publicKey']} ipv6={u['ipv6']}")
        for n in gone:
            print(f"gone (or no port forwarding): {n}")
        return 1 if changed or gone else 0
    if cmd == "refresh":
        keep = []
        for s in pinned["servers"]:
            u = upstream.get(s["name"])
            if u is None:
                print(f"warning: dropping {s['name']}: no longer a P2P WireGuard server upstream", file=sys.stderr)
                continue
            # both shown: the data comes from a third party, a swapped key
            # is a different exit; the bump's reviewers must see it
            if u["endpoint"] != s["endpoint"]:
                print(f"{s['name']}: endpoint {s['endpoint']} -> {u['endpoint']}")
            if u["publicKey"] != s["publicKey"]:
                print(f"{s['name']}: public key {s['publicKey']} -> {u['publicKey']}")
            # IPv6 changes the failover order's tiers (./egress.nix v4Only)
            if u["ipv6"] != s.get("ipv6", True):
                print(f"{s['name']}: ipv6 {s.get('ipv6', True)} -> {u['ipv6']} (re-measure from som; a server with ipv6 belongs before those without)")
            keep.append({**s, "endpoint": u["endpoint"], "publicKey": u["publicKey"], "ipv6": u["ipv6"]})
        if len(keep) < 2:
            print("refusing: fewer than two pinned servers left; pick new ones (`candidates`, measure from som)", file=sys.stderr)
            return 1
        pinned["servers"] = keep
        pinned["upstreamTimestamp"] = stamp
        save(pinned)
        print(f"{len(keep)} servers, upstream timestamp {stamp}")
        return 0
    if cmd == "candidates":
        countries = {"Singapore", "Malaysia"}
        if "--countries" in argv:
            countries = set(argv[argv.index("--countries") + 1].split(","))
        names = {s["name"] for s in pinned["servers"]}
        for n, u in sorted(upstream.items()):
            if u["country"] in countries:
                print(f"{'pinned ' if n in names else '       '}{n:10} {u['endpoint']:22} {'ipv6' if u['ipv6'] else 'v4  '} {u['city']}")
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
