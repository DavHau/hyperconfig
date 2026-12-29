"""Does this kernel drop TCP segments from a v4-mapped IPv6 source?

The part of the fix for CVE-2026-157839 that shows from outside. Run as root
in a network namespace of its own (`unshare -n python3 -P v4mapped.py`): sends
harmless segments to a closed port, over a veth pair. Prints `dropped`
(fixed) or `accepted` (not fixed).
"""

import socket
import struct
import subprocess


def ip(*args):
    subprocess.run(["ip", *args], check=True)


def header_errors():
    with open("/proc/net/snmp6") as f:
        return next(int(line.split()[1]) for line in f if line.startswith("Ip6InHdrErrors"))


def checksum(data):
    total = sum(struct.unpack(f"!{len(data) // 2}H", data))
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return ~total & 0xFFFF


ip("link", "set", "lo", "up")
# A fixed address: /sys still shows the devices of the namespace it was
# mounted in, so vb's cannot be read there.
MAC = "02:00:00:00:00:02"
ip("link", "add", "va", "type", "veth", "peer", "name", "vb", "address", MAC)
ip("link", "set", "va", "up")
ip("link", "set", "vb", "up")
ip("-6", "route", "add", "local", "::ffff:0:0/96", "dev", "lo")

src = socket.inet_pton(socket.AF_INET6, "::ffff:192.0.2.1")
dst = socket.inet_pton(socket.AF_INET6, "::ffff:192.0.2.2")
tcp = struct.pack("!HHIIBBHHH", 40000, 9, 1, 0, 5 << 4, 0x10, 1024, 0, 0)
pseudo = src + dst + struct.pack("!II", len(tcp), socket.IPPROTO_TCP)
tcp = tcp[:16] + struct.pack("!H", checksum(pseudo + tcp)) + tcp[18:]
packet = struct.pack("!IHBB", 6 << 28, len(tcp), socket.IPPROTO_TCP, 64) + src + dst + tcp
mac = bytes.fromhex(MAC.replace(":", ""))

with open("/proc/net/snmp6") as f:
    received = next(int(line.split()[1]) for line in f if line.startswith("Ip6InDelivers"))
before = header_errors()
raw = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
raw.bind(("va", 0))
for _ in range(5):
    raw.send(mac + bytes(6) + b"\x86\xdd" + packet)
# give the softirq time to take them in
subprocess.run(["sleep", "0.5"], check=True)
with open("/proc/net/snmp6") as f:
    delivered = next(int(line.split()[1]) for line in f if line.startswith("Ip6InDelivers")) - received
assert delivered >= 5, f"the segments did not reach TCP ({delivered} delivered)"
print("dropped" if header_errors() - before >= 5 else "accepted")
