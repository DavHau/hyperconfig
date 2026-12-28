"""Opens port 5555 on Dave's phone again, once per report of the phone app (AdbRecovery.kt).

One request per process: a JSON line {"addresses", "port", "nonce"} on stdin, one
{"ok", "text", "time"} on stdout. The report is untrusted input: only literal addresses inside the
configured networks are dialled, and nothing is done there until the other end has shown the nonce
the app sent over its authenticated link. The nonce is readable for the phone's adb shell only, and
adb's TLS login cannot be passed on to another device, so the other end is that phone. adb itself
would also accept the old login without TLS, whose signature can be passed on: TlsOnly forbids it.

With --pair (root's `pebble-link-adb-pair`): pairs the key with a phone that shows a pairing code, read from stdin.
"""

import argparse
import getpass
import ipaddress
import json
import os
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ADB_PORT = 5555
# On a busy host adb can lose a login that the phone accepted (see TlsOnly): "offline" for good, or gone a moment
# after it was fine. Or it says nothing in time. A refused key is not tried again.
LOGINS = 10
LOGIN_SECONDS = 20
# Less than the unit's RuntimeMaxSec, or the phone would not hear the result.
ADB_SECONDS = 60
# adb's "start TLS": version 1.0, no payload.
STLS = struct.pack("<6I", 0x534C5453, 0x01000000, 0, 0, 0, 0x534C5453 ^ 0xFFFFFFFF)
DUMP = ("dumpsys", "activity", "service", "com.davhau.pebblelink/com.davhau.pebblelink.LinkService")
WHOLE = "end of the dump"
# What adb's log says when the phone's end of the TLS login turned the certificate down, so the key.
REFUSED = re.compile(r"\[client\]: [^\[]*failed[^\[]*\[[A-Z0-9_]*(CERTIFICATE|UNKNOWN_CA|ACCESS_DENIED)")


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

    After STLS adb ignores a demand for the old signature. On a busy host adb itself loses a race: its own STLS
    is still queued when the TLS handshake begins, and adbd hangs up. `ask` puts one in front. The queued one can
    still follow inside TLS, and adbd hangs up then: such a login has to be tried again.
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
                    threading.Thread(target=self.ask, args=(near, far), daemon=True).start()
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
    def ask(near, far):
        """adb's side: its greeting, STLS, then TLS."""
        try:
            head = read(near, 24)
            size = struct.unpack("<6I", head)[3] if len(head) == 24 else 0
            far.sendall(head + read(near, min(size, 1 << 20)))
            following = read(near, 4)
            # A TLS handshake record.
            far.sendall((STLS if following[:2] == b"\x16\x03" else b"") + following)
        except OSError:
            pass
        TlsOnly.pump(near, far)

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

    def __init__(self, adb, key, mdns=False):
        self.adb = adb
        self.end = time.monotonic() + ADB_SECONDS
        self.key = key
        self.server = None
        self.home = Path(tempfile.mkdtemp())
        self.env = {
            "HOME": str(self.home), "TMPDIR": str(self.home), "ADB_MDNS": str(int(mdns)), "ADB_MDNS_AUTO_CONNECT": "0",
            "ADB_LOCAL_TRANSPORT_MAX_PORT": "5554",  # no search for emulators on this host
            "ADB_SERVER_SOCKET": f"localfilesystem:{self.home}/adb.sock",
        }

    def __enter__(self):
        try:
            (self.home / ".android").mkdir(mode=0o700)
            shutil.copyfile(self.key, self.home / ".android/adbkey")
            (self.home / ".android/adbkey").chmod(0o600)
            with open(self.home / "log", "wb") as log:
                self.server = subprocess.Popen(
                    [self.adb, "server", "nodaemon"], env=self.env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=log
                )
            until(5, lambda: (self.home / "adb.sock").exists())
        except BaseException:  # a signal too: no __exit__ then
            self.__exit__()
            raise
        return self

    def __exit__(self, *_):
        if self.server:
            self.server.terminate()
            try:
                self.server.wait(5)
            except subprocess.TimeoutExpired:
                self.server.kill()
        shutil.rmtree(self.home, ignore_errors=True)

    def key_refused(self):
        with open(self.home / "log", "rb") as log:
            return REFUSED.search(log.read(200_000).decode("utf-8", "replace")) is not None

    def __call__(self, *args, seconds=12, text=""):  # adb itself waits 10 s for a login
        seconds = max(1, min(seconds, self.end - time.monotonic()))
        try:
            r = subprocess.run([self.adb, *args], env=self.env, input=text.encode(), capture_output=True, timeout=seconds)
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
    end = time.monotonic() + LOGIN_SECONDS
    links = []  # all kept: their ports stay taken as long as adb may know them
    for _ in range(LOGINS):
        links.append(TlsOnly(address, port))
        serial = links[-1].serial
        said = adb("connect", serial)
        dump = ""
        if adb("-s", serial, "get-state").strip() == "device":
            dump = adb("-s", serial, "shell", *DUMP, ";", "echo", WHOLE)
            if WHOLE not in dump.splitlines():  # the login died on the way
                dump = ""
        if dump or adb.key_refused() or time.monotonic() > end:
            break
        adb("disconnect", serial)
    if not dump:
        if not any(link.tls for link in links):
            raise Refused(f"{address} port {port} does not speak adb's TLS")
        if adb.key_refused():
            raise Refused(f"{address} port {port} does not know this server's adb key: pair it again (README.md, adb after a restart)")
        said = re.sub("[^ -~]+", " ", said).strip()[:120]
        raise Refused(f"no lasting login at {address} port {port}, the connection broke {len(links)} times ({said})")
    # Android indents the dump. It came through this login, so what follows does as well.
    if f"adb nonce: {nonce}" not in map(str.strip, dump.splitlines()):
        raise Refused(f"{address} port {port} is not the phone that sent the report")
    # Android forgets a key after 7 days without a login on port 5555; one like this does not count.
    kept = adb("-s", serial, "shell", "settings put global adb_allowed_connection_time 0; settings get global adb_allowed_connection_time")
    adb("-s", serial, "tcpip", str(ADB_PORT))
    adb("disconnect", serial)
    answer = until(15, lambda: classic_adb(address))
    if answer == "CNXN":
        raise Refused(f"{address}:{ADB_PORT} is open WITHOUT asking for a key")
    if answer != "AUTH":
        raise Refused(f"{address}:{ADB_PORT} did not open")
    note = "" if kept.strip() == "0" else "; the key will expire, adb_allowed_connection_time could not be set"
    return f"{address}:{ADB_PORT} is open{note}"


def target(text, networks):
    """"address:port" as adb takes it, or None unless it is a literal address in the networks."""
    host, _, port = text.strip().rpartition(":")
    try:
        a = ipaddress.ip_address(host.strip("[]"))
    except ValueError:
        return None
    if not any(a.version == n.version and a in n for n in networks) or not re.fullmatch("[0-9]{4,5}", port) or int(port) > 65535:
        return None
    return f"[{a}]:{port}" if a.version == 6 else f"{a}:{port}"


def offers(adb, networks):
    """Where phones on the LAN say that they can be paired right now. Anybody there can say so."""
    found = set()
    for line in adb("mdns", "services").splitlines():
        name, _, rest = line.partition("\t")
        service, _, where = rest.strip().partition("\t")
        if service.startswith("_adb-tls-pairing.") and (at := target(where, networks)):
            found.add(at)
    return found


def find(adb, networks):
    """The one phone that offers it. Each try lets the other end test one code, so never try several."""
    if until(20, lambda: offers(adb, networks)):
        time.sleep(2)  # for others
    found = offers(adb, networks)
    if len(found) == 1:
        return found.pop()
    what = f"{len(found)} devices here offer" if found else "no phone here offers"
    raise Refused(f"{what} to be paired; is the window with the code open? Give the address:port that it shows")


def pair(adb, at, code):
    """`adb` must not know mDNS: it would look `at` up there first, and log in afterwards to whoever has the phone's name, without TlsOnly."""
    if "Successfully paired" not in adb("pair", at, text=code + "\n", seconds=30):
        raise Refused(f"not paired with {at}: wrong code, its window was closed, or not reachable")
    return f"paired with {at}"


def pair_main(a):
    # Also when ssh hangs up: `with` then ends the adb server and removes the copy of the key.
    for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(s, lambda *_: sys.exit(1))
    try:
        if not os.access(a.key, os.R_OK):
            raise Refused("cannot read the key; run this as root")
        code = getpass.getpass("Pairing code: ") if sys.stdin.isatty() else sys.stdin.readline(64)
        code = code.strip()
        if not re.fullmatch("[0-9]{6}", code):
            raise Refused("the pairing code has 6 digits")
        if a.pair:
            at = target(a.pair, a.network) or sys.exit("not an address:port in the networks of hyper.pebbleLink.adb")
        else:
            with Adb(a.adb, a.key, mdns=True) as adb:
                at = find(adb, a.network)
        with Adb(a.adb, a.key) as adb:
            print(pair(adb, at, code))
    except Refused as e:
        sys.exit(str(e))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--pair", nargs="?", const="", metavar="ADDRESS:PORT")
    p.add_argument("--adb", required=True)
    p.add_argument("--key", required=True)
    p.add_argument("--network", action="append", type=ipaddress.ip_network, required=True)
    a = p.parse_args()
    if a.pair is not None:
        pair_main(a)
        return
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
