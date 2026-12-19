"""The Voice PE's address and API key for the tools in /root/vpe-build (vit).

usage: vpe.py addr    print the address the device answers on (port 6053)

Address, first that answers on the ESPHome API port:
  1. $VPE_HOST (explicit override);
  2. the DHCP reservation, ./device.json (written by ./sync-to-vit.sh from
     home-networks/sites.nix `voice-pe`, the same entry som's allowlist is
     derived from);
  3. vit's neighbour table, by the reservation's MAC (a device that came
     up on another lease anyway).
The API key is secrets.yaml's `key` in ./esphome.
"""

import json
import os
import re
import socket
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
SECRETS = HERE / "esphome" / "secrets.yaml"
PORT = 6053


def device() -> dict:
    return json.loads((HERE / "device.json").read_text())


def answers(addr: str, timeout: float = 3.0) -> bool:
    try:
        with socket.create_connection((addr, PORT), timeout=timeout):
            return True
    except OSError:
        return False


def by_mac(mac: str) -> list[str]:
    out = subprocess.run(["ip", "neigh", "show"], capture_output=True, text=True).stdout
    return [l.split()[0] for l in out.splitlines() if f" lladdr {mac.lower()} " in f" {l.lower()} "]


def addr() -> str:
    env = os.environ.get("VPE_HOST")
    if env:
        return env
    d = device()
    tried = [d["ipv4"]] + [a for a in by_mac(d["mac"]) if a != d["ipv4"]]
    for a in tried:
        if answers(a):
            if a != d["ipv4"]:
                print(f"vpe.py: the device answers on {a}, not its reservation {d['ipv4']}", file=sys.stderr)
            return a
    sys.exit(f"vpe.py: no answer on :{PORT} from {', '.join(tried)} (MAC {d['mac']}); set VPE_HOST")


def key() -> str:
    m = re.search(r'^key:\s*"?([^"\s]+)"?', SECRETS.read_text(), re.M)
    if not m:
        sys.exit(f"vpe.py: no `key:` in {SECRETS}")
    return m.group(1)


if __name__ == "__main__":
    if sys.argv[1:] != ["addr"]:
        sys.exit(__doc__)
    print(addr())
