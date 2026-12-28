"""Opens port 5555 on Dave's phone again, once per report of the phone app (AdbRecovery.kt).

One request per process: a JSON line {"addresses", "port", "nonce"} on stdin, one
{"ok", "text", "time"} on stdout. The report is untrusted input: only literal addresses inside the
configured networks are dialled, and nothing is done there until the other end has shown the nonce
the app sent over its authenticated link. The nonce is readable for the phone's adb shell only, and
adb's TLS login cannot be passed on to another device, so the other end is that phone. adb itself
would also accept the old login without TLS, whose signature can be passed on: TlsOnly forbids it.
"""

import argparse
import ipaddress
import json
import os
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ADB_PORT = 5555
DUMP = ("dumpsys", "activity", "service", "com.davhau.pebblelink/com.davhau.pebblelink.LinkService")


class Refused(Exception):
    pass


def parse(line, networks):
    """-> (addresses worth dialling, port, nonce)"""
    try:
        o = json.loads(line)
        addresses, port, nonce = o["addresses"], o["port"], o["nonce"]
    except (ValueError, TypeError, KeyError):
        raise Refused("malformed report")
    if type(port) is not int or not 1024 <= port <= 65535 or port == ADB_PORT:
        raise Refused("bad port")
    if type(nonce) is not str or not re.fullmatch("[0-9a-f]{32}", nonce):
        raise Refused("bad nonce")
    if type(addresses) is not list or len(addresses) > 8 or not all(type(a) is str for a in addresses):
        raise Refused("bad addresses")
    good = []
    for text in addresses:
        try:
            a = ipaddress.ip_address(text)
        except ValueError:
            raise Refused("bad addresses")
        if getattr(a, "scope_id", None) is None and any(a.version == n.version and a in n for n in networks):
            good.append(str(a))
    if not good:
        raise Refused("the phone has no address in a network this server reaches")
    return good, port, nonce


def reachable(address, port, seconds=4):
    try:
        socket.create_connection((address, port), seconds).close()
        return True
    except OSError:
        return False


def read(s, size):
    """MSG_WAITALL does not wait on a socket with a timeout."""
    data = b""
    while len(data) < size and (more := s.recv(size - len(data))):
        data += more
    return data


def classic_adb(address, port=ADB_PORT, seconds=4):
    """The first answer of an adb daemon: AUTH = it wants a key, CNXN = it lets anybody in.

    Asks without signing anything: on this port a signature could be passed on to another device.
    """
    banner = b"host::\0"
    head = struct.pack("<6I", 0x4E584E43, 0x01000001, 1 << 20, len(banner), sum(banner), 0x4E584E43 ^ 0xFFFFFFFF)
    try:
        with socket.create_connection((address, port), seconds) as s:
            s.settimeout(seconds)
            s.sendall(head + banner)
            return read(s, 4).decode("ascii", "replace")
    except OSError:
        return ""


class TlsOnly:
    """A loopback port for one adb connection, which reaches `address` only if that end starts with STLS.

    After STLS adb ignores a demand for the old signature.
    """

    SECONDS = 4  # for the far end to connect and to speak

    def __init__(self, address, port):
        self.target = (address, port)
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.listener.settimeout(5 * self.SECONDS)
        self.serial = f"127.0.0.1:{self.listener.getsockname()[1]}"
        self.tls = False
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        # The listener stays open, unanswered: a freed port could be taken by another process here.
        try:
            near = self.listener.accept()[0]
            with near, socket.create_connection(self.target, self.SECONDS) as far:
                try:
                    threading.Thread(target=self.pump, args=(near, far), daemon=True).start()
                    first = read(far, 24)
                    self.tls = first[:4] == b"STLS"
                    if self.tls:
                        far.settimeout(None)
                        near.sendall(first)
                        self.pump(far, near)
                finally:
                    self.end(near, far)
        except OSError:
            pass

    @staticmethod
    def pump(a, b):
        try:
            while data := a.recv(1 << 16):
                b.sendall(data)
        except OSError:
            pass
        TlsOnly.end(a, b)

    @staticmethod
    def end(*sockets):
        """Closing alone would wait for the other thread's recv."""
        for s in sockets:
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


class Adb:
    """A private adb server: root's own one, and what it is connected to, stays out of this."""

    def __init__(self, adb, key):
        self.adb = adb
        self.home = Path(tempfile.mkdtemp())
        (self.home / ".android").mkdir(mode=0o700)
        shutil.copyfile(key, self.home / ".android/adbkey")
        (self.home / ".android/adbkey").chmod(0o600)
        self.env = {
            "HOME": str(self.home), "TMPDIR": str(self.home), "ADB_MDNS": "0", "ADB_MDNS_AUTO_CONNECT": "0",
            "ADB_LOCAL_TRANSPORT_MAX_PORT": "5554",  # no search for emulators on this host
            "ADB_SERVER_SOCKET": f"localfilesystem:{self.home}/adb.sock",
        }

    def __enter__(self):
        self.server = subprocess.Popen(
            [self.adb, "server", "nodaemon"], env=self.env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
        )
        until(5, lambda: (self.home / "adb.sock").exists())
        return self

    def __exit__(self, *_):
        self.server.terminate()
        try:
            self.server.wait(5)
        except subprocess.TimeoutExpired:
            self.server.kill()
        shutil.rmtree(self.home, ignore_errors=True)

    def __call__(self, *args, seconds=10):
        try:
            r = subprocess.run([self.adb, *args], env=self.env, stdin=subprocess.DEVNULL, capture_output=True, timeout=seconds)
        except subprocess.TimeoutExpired:
            return ""
        return (r.stdout + r.stderr)[:200_000].decode("utf-8", "replace")


def until(seconds, probe):
    end = time.monotonic() + seconds
    while not (value := probe()) and time.monotonic() < end:
        time.sleep(0.2)
    return value


def recover(adb, addresses, port, nonce):
    address = next((a for a in addresses if reachable(a, port)), None)
    if address is None:
        raise Refused(f"no answer on port {port} at {', '.join(addresses)}")
    link = TlsOnly(address, port)
    serial = link.serial
    said = adb("connect", serial)
    if adb("-s", serial, "get-state").strip() != "device":
        if not link.tls:
            raise Refused(f"{address} port {port} does not speak adb's TLS")
        said = re.sub("[^ -~]+", " ", said).strip()[:120]
        raise Refused(f"{address} port {port} does not accept this server's adb key ({said})")
    # Android indents the dump.
    if f"adb nonce: {nonce}" not in map(str.strip, adb("-s", serial, "shell", *DUMP).splitlines()):
        raise Refused(f"{address} port {port} is not the phone that sent the report")
    adb("-s", serial, "tcpip", str(ADB_PORT))
    adb("disconnect", serial)
    answer = until(15, lambda: classic_adb(address))
    if answer == "CNXN":
        raise Refused(f"{address}:{ADB_PORT} is open WITHOUT asking for a key")
    if answer != "AUTH":
        raise Refused(f"{address}:{ADB_PORT} did not open")
    return f"{address}:{ADB_PORT} is open"


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--adb", required=True)
    p.add_argument("--key", required=True)
    p.add_argument("--network", action="append", type=ipaddress.ip_network, required=True)
    a = p.parse_args()
    try:
        report = parse(sys.stdin.readline(4096), a.network)
        with Adb(a.adb, a.key) as adb:
            ok, text = True, recover(adb, *report)
    except Refused as e:
        ok, text = False, str(e)
    except Exception as e:
        ok, text = False, f"internal error: {type(e).__name__}"
        print(repr(e), file=sys.stderr)
    print(text, file=sys.stderr)
    print(json.dumps({"ok": ok, "text": text, "time": int(time.time())}), flush=True)


if __name__ == "__main__":
    main()
