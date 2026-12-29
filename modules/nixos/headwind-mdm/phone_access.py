"""One phone of this Headwind MDM for one agent (./phone-service.nix): one request per connection on stdin's socket.

    {"command": "start", "package": "org.example.app"}\\n   ->   {"ok": ...}\\n or {"error": "..."}\\n
    {"command": "install", "size": N}\\n   ->   {"send": true}\\n, then N bytes of an APK, then as above

The phone's number comes from the settings, never from the request: a request with a key that its command does not
know is refused. The other side is untrusted. This process parses no APK: ./apk_check.py does, as another user."""

import argparse
import fcntl
import hashlib
import json
import os
import pwd
import re
import signal
import socket
import struct
import sys
import tempfile
import time
from pathlib import Path

import mdmctl

MIB = 1024 * 1024
MAX_APK = 300 * MIB
MAX_ALL = 2048 * MIB
MAX_APPS = 50
MAX_WAITING = 20
LISTENER = mdmctl.PACKAGE
OPTIONAL = {"listener"}
FIELDS = {
    "status": {},
    "sync": {},
    "start": {"package": str},
    "screen": {"package": str, "what": str, "listener": str},
    "install": {"size": int},
    "remove": {"package": str, "personAgreed": bool},
    "uninstall": {"package": str, "personAgreed": bool},
}


class Refused(Exception):
    pass


def parse(line):
    """The request, or Refused: exact keys, exact types, known shapes."""
    try:
        r = json.loads(line)
    except (ValueError, RecursionError):
        raise Refused("malformed request") from None
    if not isinstance(r, dict) or not isinstance(r.get("command"), str) or r["command"] not in FIELDS:
        raise Refused("malformed request: unknown command")
    fields = FIELDS[r["command"]]
    given = set(r) - {"command"}
    if given - set(fields) or set(fields) - given - OPTIONAL:
        raise Refused("malformed request: wrong fields")
    if any(type(r[k]) is not fields[k] for k in given):
        raise Refused("malformed request: wrong type")
    if "package" in r and not (len(r["package"]) <= 100 and re.fullmatch(mdmctl.PACKAGE, r["package"], re.A)):
        raise Refused("that is not an Android package name")
    if "listener" in r and not (len(r["listener"]) <= 200 and re.fullmatch(LISTENER, r["listener"], re.A)):
        raise Refused("that is not a class name")
    if "what" in r and r["what"] not in ("battery", "notifications", "updates"):
        raise Refused("screen: battery, notifications or updates")
    if "size" in r and not 0 < r["size"] <= MAX_APK:
        raise Refused(f"an APK may have up to {MAX_APK // MIB} MiB")
    return r


class Phone:
    def __init__(self, settings):
        self.number = settings["number"]
        self.configuration = settings["configuration"]
        self.managed = set(settings["managed"]) | {mdmctl.AGENT}
        self.reported = set(settings["reported"])
        self.files = Path(settings["files"])
        self.url = settings["url"]
        self.checker = settings["checker"]
        self.reserve = settings["reserveMiB"] * MIB
        # "_" is in no device number, so this is no prefix of another phone's files.
        self.prefix = f"own_{self.number}_"

    def installed(self):
        """package -> what this phone was given through here: version, code, signer, file."""
        rows = json.loads(mdmctl.sql(
            """SELECT coalesce(json_agg(json_build_object('pkg', a.pkg, 'code', v.versionCode, 'version', v.version, 'url', v.url)), '[]')
               FROM configurationApplications ca JOIN configurations c ON c.id = ca.configurationId
               JOIN applications a ON a.id = ca.applicationId JOIN applicationVersions v ON v.id = ca.applicationVersionId
               WHERE c.name = :'configuration' AND starts_with(v.url, :'prefix');""",
            configuration=self.configuration, prefix=f"{self.url}/{self.prefix}"))
        return {r["pkg"]: {"code": r["code"], "version": shown(r["version"]), "file": r["url"].rsplit("/", 1)[1],
                           "signer": r["url"].rsplit("_", 1)[1].removesuffix(".apk")} for r in rows}

    def not_ours(self, package):
        if package == mdmctl.AGENT:
            raise Refused("the agent manages the phone: without it nobody could any more")
        if package in self.managed:
            raise Refused(f"{package} is managed by the server's configuration, not from here")

    def room(self):
        waiting = mdmctl.sql(
            """SELECT count(*) FROM pendingPushes p JOIN pushMessages m ON m.id = p.messageId JOIN devices d ON d.id = m.deviceId
               WHERE d.number = :'number' AND p.status = 0;""", number=self.number)
        if int(waiting) >= MAX_WAITING:
            raise Refused(f"{waiting} messages wait for the phone already: it is off or offline")

    def run(self, r, conn):
        if r["command"] == "status":
            return self.status()
        self.room()
        return getattr(self, r["command"])(r, conn)

    def status(self):
        [p] = mdmctl.status(argparse.Namespace(number=self.number))
        for app in p["managed"].values():
            app["wanted"] = shown(app["wanted"])
        p["installedFromHere"] = sorted(self.installed())
        return p

    def sync(self, r, conn):
        return mdmctl.push(self.number, "configUpdated")

    def start(self, r, conn):
        return mdmctl.show(self.number, "runApp", {"pkg": r["package"]})

    def screen(self, r, conn):
        return mdmctl.screen(argparse.Namespace(number=self.number, package=r["package"], what=r["what"], listener=r.get("listener")))

    def agreed(self, r):
        if not r["personAgreed"]:
            raise Refused("this deletes the app and its data on the phone: ask the person, then add --person-agreed")

    def uninstall(self, r, conn):
        package = r["package"]
        self.not_ours(package)
        self.agreed(r)
        if package in self.installed():
            raise Refused(f"{package} was installed from here: `remove` it, or the phone installs it again")
        return mdmctl.push(self.number, "uninstallApp", {"pkg": package})

    def remove(self, r, conn):
        package = r["package"]
        self.agreed(r)
        with self.lock():
            if package not in self.installed():
                raise Refused(f"{package} was not installed from here")
            done = mdmctl.sql(
                TARGET + """
                   CREATE TEMP TABLE gone ON COMMIT DROP AS
                     SELECT v.id, v.applicationId FROM applicationVersions v JOIN applications a ON a.id = v.applicationId
                     WHERE a.pkg = :'pkg' AND a.customerId = 1 AND starts_with(v.url, :'prefix') AND EXISTS (SELECT 1 FROM target);
                   DELETE FROM configurationApplications ca USING target t, gone g
                     WHERE ca.configurationId = t.cid AND ca.applicationVersionId = g.id;
                   DELETE FROM applicationVersions v USING gone g WHERE v.id = g.id;
                   DELETE FROM applications a USING gone g WHERE a.id = g.applicationId
                     AND NOT EXISTS (SELECT 1 FROM applicationVersions v WHERE v.applicationId = a.id);
                   UPDATE applications a SET latestVersion = (SELECT max(v.id) FROM applicationVersions v WHERE v.applicationId = a.id)
                     FROM gone g WHERE a.id = g.applicationId AND a.latestVersion IS NULL;
                   SELECT count(*) FROM gone;
                   COMMIT;""",
                number=self.number, configuration=self.configuration, pkg=package, prefix=f"{self.url}/{self.prefix}")
            if done == "0":
                raise Refused(ALONE)
            self.sweep()
        mdmctl.push(self.number, "uninstallApp", {"pkg": package})
        mdmctl.push(self.number, "configUpdated")
        return {"sent": "remove", "package": package}

    def lock(self):
        """One change at a time, for the files and the rows."""
        return Locked(self.files)

    def sweep(self):
        """Files of this phone that no version names any more, and uploads that were cut off."""
        keep = {a["file"] for a in self.installed().values()}
        for f in self.files.glob(f"{self.prefix}*.apk"):
            if f.name not in keep:
                f.unlink()
        for f in self.files.glob(f".{self.prefix}*"):
            if time.time() - f.stat().st_mtime > 3600:
                f.unlink()

    def space(self, size):
        """The database is on the same dataset, and its quota counts snapshots: a replaced APK stays in them for weeks,
        so MAX_ALL alone would let updates fill it."""
        v = os.statvfs(self.files)
        if v.f_bavail * v.f_frsize < self.reserve + size:
            raise Refused("the server has no room for another APK at the moment")

    def install(self, r, conn):
        self.space(r["size"])
        conn.sendall(b'{"send": true}\n')
        with tempfile.NamedTemporaryFile(dir=self.files, prefix=f".{self.prefix}", delete=False) as tmp:
            try:
                digest = receive(conn, tmp, r["size"])
                tmp.flush()
                apk = self.check(tmp.name, r["size"], digest)
                with self.lock():
                    return self.hand_over(apk, tmp.name, digest, r["size"])
            finally:
                Path(tmp.name).unlink(missing_ok=True)

    def check(self, path, size, digest):
        with socket.socket(socket.AF_UNIX) as s, open(path, "rb") as f:
            s.settimeout(240)
            s.connect(self.checker)
            s.sendall(struct.pack(">Q", size))
            s.sendfile(f)
            line = s.makefile("rb").readline(65536)
        if not line:
            raise Refused("the APK could not be checked: too big or broken")
        answer = json.loads(line)
        if "error" in answer:
            raise Refused(f"the APK was refused: {answer['error']}")
        if answer["sha256"] != digest:
            raise RuntimeError("the checker saw other bytes")
        package, code, signer = answer["package"], answer["code"], answer["signer"]
        if not (len(package) <= 100 and re.fullmatch(mdmctl.PACKAGE, package, re.A)):
            raise Refused("the APK has no valid package name")
        if not (type(code) is int and 0 < code < 2**31 and re.fullmatch("[0-9a-f]{64}", signer)):
            raise Refused("the APK has no valid version code")
        return {"package": package, "code": code, "signer": signer,
                "version": re.sub(r"[^A-Za-z0-9._+-]", "_", answer["version"])[:20] or "0"}

    def hand_over(self, apk, tmp, digest, size):
        package, code = apk["package"], apk["code"]
        self.not_ours(package)
        if package in self.reported:
            raise Refused(f"{package} is one the server only looks for on phones: whoever runs it decides about that")
        have = self.installed()
        old = have.get(package)
        if old and old["signer"] != apk["signer"]:
            raise Refused(f"{package} is there with another signer: this is not an update of it. Ask the person before `remove`")
        if old and old["code"] >= code:
            raise Refused(f"{package} was handed over with version code {old['code']}, this one has {code}: only a higher one is an update")
        if not old and len(have) >= MAX_APPS:
            raise Refused(f"{MAX_APPS} apps are the limit")
        used = sum(f.stat().st_size for f in self.files.glob(f"{self.prefix}*.apk") if not old or f.name != old["file"])
        if used + size > MAX_ALL:
            raise Refused(f"the apps of this phone may have {MAX_ALL // MIB} MiB together")
        self.space(0)
        name = f"{self.prefix}{package}_{code}_{apk['signer']}.apk"
        os.replace(tmp, self.files / name)
        try:
            done = mdmctl.sql(
                TARGET + """
                   INSERT INTO applications (pkg, name, showIcon, customerId, system, type, runAfterInstall, runAtBoot, useKiosk)
                     SELECT :'pkg', :'title', false, 1, false, 'app', false, false, false FROM target
                     WHERE NOT EXISTS (SELECT 1 FROM applications WHERE pkg = :'pkg' AND customerId = 1);
                   -- an app that is known already keeps its other versions, and other configurations theirs
                   CREATE TEMP TABLE app ON COMMIT DROP AS
                     SELECT a.id, t.cid FROM applications a, target t WHERE a.pkg = :'pkg' AND a.customerId = 1
                       AND NOT EXISTS (SELECT 1 FROM configurationApplications ca JOIN applicationVersions v ON v.id = ca.applicationVersionId
                         WHERE ca.configurationId = t.cid AND ca.applicationId = a.id AND NOT starts_with(coalesce(v.url, ''), :'prefix'))
                     ORDER BY a.id LIMIT 1;
                   CREATE TEMP TABLE old ON COMMIT DROP AS
                     SELECT v.id FROM applicationVersions v JOIN app ON app.id = v.applicationId WHERE starts_with(v.url, :'prefix');
                   INSERT INTO applicationVersions (applicationId, version, versionCode, url, split)
                     SELECT id, :'version', :'code'::integer, :'url', false FROM app;
                   DELETE FROM configurationApplications ca USING app WHERE ca.configurationId = app.cid AND ca.applicationId = app.id;
                   DELETE FROM applicationVersions v USING old WHERE v.id = old.id;
                   UPDATE applications a SET latestVersion = v.id FROM applicationVersions v, app
                     WHERE a.id = app.id AND v.applicationId = a.id AND v.version = :'version' AND a.latestVersion IS NULL;
                   INSERT INTO configurationApplications (configurationId, applicationId, remove, showIcon, applicationVersionId, action)
                     SELECT app.cid, app.id, false, false, v.id, 1 FROM app
                     JOIN applicationVersions v ON v.applicationId = app.id AND v.version = :'version';
                   SELECT count(*) FROM app;
                   COMMIT;""",
                number=self.number, configuration=self.configuration, pkg=package, code=str(code), url=f"{self.url}/{name}",
                prefix=f"{self.url}/{self.prefix}",
                # The admin UI offers every app it knows for every phone.
                title=f"{package} (from {self.number}'s person, for that phone only)",
                # Unique per app on the server, hence the digest; phones compare the code.
                version=f"{apk['version']} own-{hashlib.sha256(f'{self.number} {digest}'.encode()).hexdigest()[:16]}")
            if done != "1":
                raise Refused(ALONE)
        finally:
            self.sweep()
        mdmctl.push(self.number, "configUpdated")
        return {"sent": "install", "package": package, "version": apk["version"], "code": code, "signer": apk["signer"],
                "update": bool(old)}


# The phone's configuration, and only while no other phone is on it.
TARGET = """BEGIN;
                   CREATE TEMP TABLE target ON COMMIT DROP AS
                     SELECT c.id AS cid FROM devices d JOIN configurations c ON c.id = d.configurationId
                     WHERE d.number = :'number' AND c.name = :'configuration'
                       AND (SELECT count(*) FROM devices x WHERE x.configurationId = c.id) = 1;"""
ALONE = "the server's settings for this phone are not its own at the moment: nothing was changed"


class Locked:
    def __init__(self, path):
        self.fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)

    def __enter__(self):
        fcntl.flock(self.fd, fcntl.LOCK_EX)

    def __exit__(self, *_):
        os.close(self.fd)


def shown(version):
    return re.sub(r" own-[0-9a-f]{16}$", "", version)


def read_line(s, limit):
    """Up to the newline and not a byte further: an APK may follow."""
    line = b""
    while not line.endswith(b"\n"):
        c = s.recv(1)
        if not c or len(line) >= limit:
            raise Refused("malformed request")
        line += c
    return line


def receive(s, f, size):
    digest = hashlib.sha256()
    while size:
        data = s.recv(min(size, MIB))
        if not data:
            raise Refused("the APK was cut off")
        digest.update(data)
        f.write(data)
        size -= len(data)
    return digest.hexdigest()


def answer(conn, phone):
    what = "?"
    try:
        r = parse(read_line(conn, 4096))
        what = " ".join([r["command"], *(str(r[k]) for k in ("package", "what") if k in r)])
        result = {"ok": phone.run(r, conn)}
        if r["command"] == "install":
            what += " {package} {code} signer {signer}".format(**result["ok"])
        log(what, "ok")
        return result
    except Refused as e:
        log(what, f"refused: {e}")
        return {"error": str(e)}
    except SystemExit as e:  # how mdmctl refuses
        log(what, f"refused: {e}")
        return {"error": "the MDM server is not answering, try again later" if str(e).startswith("database:") else str(e)}
    except Exception as e:  # a unit that fails would page somebody for what a client sent
        log(what, f"failed: {type(e).__name__}: {e}")
        return {"error": "internal error, see the log on the host"}


def too_long(*_):
    raise Refused("it took too long")


def log(what, result):
    print(f"{what}: {result}", file=sys.stderr, flush=True)


def main():
    settings = json.loads(Path(sys.argv[1]).read_text())
    conn = socket.socket(fileno=os.dup(0))
    _, uid, _ = struct.unpack("3i", conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    if uid not in (0, os.getuid(), pwd.getpwnam(settings["client"]).pw_uid):
        log("?", f"refused: uid {uid}")
        return
    conn.settimeout(60)
    signal.signal(signal.SIGALRM, too_long)
    signal.alarm(280)
    reply = answer(conn, Phone(settings))
    try:
        conn.sendall(json.dumps(reply).encode() + b"\n")
    except OSError:
        pass  # nobody waits for the answer any more


if __name__ == "__main__":
    main()
