"""One release of the phone app: the root part of ../release.nix, one process per connection.

It has no network and no key. Every other step runs as a unit of its own (the argv come from Nix):
  resolve  is the commit on main (or which one is main)?       own user, network
  build    evaluate and build the fixed attribute              own user, network, nix-daemon
  inspect  what is in this APK?                                own user, no network
  sign     android-apps-sign.service, the only one with the key
What they answer is checked here. Between build and sign this process decides, and links the package as a release.

Protocol: the client sends a line, a full commit id or nothing for main's tip. It gets JSON lines
({"type": "progress"} ..., one {"type": "result"}), then, after a result with ok = true, the signed APK (`size` bytes).
"""

import collections
import contextlib
import fcntl
import filecmp
import hashlib
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

COMMIT = re.compile("[0-9a-f]{40}")
CODE = re.compile("[1-9][0-9]{0,9}")
PACKAGE = re.compile("/nix/store/[0-9a-z]{32}-pebble-link-stamped")
# After the app's name (`name` in the settings). With a digit behind it, no app can take the place of another
# one that android-apps-sign serves, not pebble-link-<person>'s either.
APK = r"-[0-9][A-Za-z0-9._-]{0,99}-unsigned\.apk"


class Refused(Exception):
    pass


def parse_request(data):
    """The commit id, or "" for main's tip."""
    if not data.endswith(b"\n") or not data.isascii():
        raise Refused("send one line: a full commit id, or nothing for main's tip")
    commit = data[:-1].decode()
    if commit and not COMMIT.fullmatch(commit):
        raise Refused("not a full commit id (40 lower-case hex digits)")
    return commit


def read_request(client):
    client.settimeout(10)
    data = b""
    # All of a longer line too: closing with unread data would lose the answer.
    while not data.endswith(b"\n") and len(data) <= 41:
        chunk = client.recv(4096)
        if not chunk:
            break
        data += chunk
    client.settimeout(60)
    return parse_request(data)


def run(name, argv):
    """Runs a step; its stdout. Its stderr goes to the journal, the end of it into the error."""
    tail = collections.deque(maxlen=25)
    with tempfile.TemporaryFile() as out:
        with subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.PIPE) as p:
            while line := p.stderr.readline(4096):
                sys.stderr.buffer.write(line)
                sys.stderr.buffer.flush()
                tail.append(line.decode(errors="replace").rstrip())
        if p.returncode:
            raise Refused(f"{name} failed ({p.returncode}):\n" + "\n".join(tail))
        out.seek(0)
        return out.read(1 << 16).decode(errors="replace").strip()


def check_app(info, app_id, stamp):
    """What inspect found in an APK against what this host may release. Its versionCode."""
    if info.get("package") != app_id:
        raise Refused(f"the app is {info.get('package')!r}, not {app_id}")
    if info.get("stamp") != stamp:
        raise Refused("the app names another server address or certificate than this host's: that takes a deploy")
    code = info.get("versionCode")
    if type(code) is not int or not CODE.fullmatch(str(code)):
        raise Refused(f"bad versionCode {code!r}")
    return code


def unsigned_apk(name, package):
    names = os.listdir(package)
    if len(names) != 1 or not re.fullmatch(re.escape(name) + APK, names[0]):
        raise Refused(f"{package} is not a package of one unsigned APK")
    apk = Path(package) / names[0]
    # Only bytes in the store: what was inspected is what gets signed.
    if not apk.is_file() or os.path.realpath(apk) != os.path.realpath(Path(package).parent) + f"/{Path(package).name}/{apk.name}":
        raise Refused(f"{apk} is not a plain file")
    return apk


def released(directory):
    """{versionCode: package}. Links whose package is gone do not count, as for android-apps-sign."""
    out = {}
    for link in directory.iterdir():
        if CODE.fullmatch(link.name) and link.is_symlink() and link.exists():
            out[int(link.name)] = os.readlink(link)
    return out


def accept(directory, code, package, name):
    """Makes the package the release `code`, never below or instead of an existing one."""
    have = released(directory)
    if have and code < max(have):
        raise Refused(f"versionCode {code} is older than the released {max(have)}")
    if code not in have:
        link = directory / str(code)
        if link.is_symlink():
            link.unlink()
        # Fails if a deploy was faster; asking again then compares with that one.
        link.symlink_to(package)
        if not link.exists():
            link.unlink()
            raise Refused(f"{package} is gone from the store; try again")
    elif not filecmp.cmp(unsigned_apk(name, have[code]), unsigned_apk(name, package), shallow=False):
        raise Refused(f"versionCode {code} is already released with other contents: raise it in android/package.nix")


def release(cfg, commit, say):
    times = {}

    def step(name, *args):
        begin = time.monotonic()
        out = run(name, cfg["steps"][name] + list(args))
        times[name] = round(times.get(name, 0) + time.monotonic() - begin, 1)
        return out

    say("checking that the commit is on main")
    commit = step("resolve", *([commit] if commit else []))
    if not COMMIT.fullmatch(commit):
        raise Refused(f"resolve answered {commit!r}")
    say(f"building the app of {commit}")
    package = step("build", cfg["flake"].replace("@commit@", commit))
    if not PACKAGE.fullmatch(package):
        raise Refused(f"build answered {package!r}")
    apk = unsigned_apk(cfg["name"], package)
    code = check_app(json.loads(step("inspect", str(apk))), cfg["appId"], cfg["stamp"])
    # android-apps-sign knows by the file name whether it has signed a release before.
    if not apk.name.endswith(f"-{code}-unsigned.apk"):
        raise Refused(f"{apk.name} does not end in its versionCode {code}")
    accept(Path(cfg["releases"]), code, package, cfg["name"])
    say(f"signing versionCode {code}")
    step("sign")
    signed = Path(cfg["signed"]) / (apk.name.removesuffix("-unsigned.apk") + ".apk")
    if not signed.exists():
        raise Refused("not signed: android-apps-sign could not sign it (its journal), or a newer release came meanwhile")
    info = json.loads(step("inspect", "--signed", str(signed)))
    if check_app(info, cfg["appId"], cfg["stamp"]) != code:
        raise Refused("the signed app has another versionCode")
    if info["signers"] != [cfg["signer"]]:
        raise Refused(f"signed with {info['signers']}, expected {cfg['signer']}")
    data = signed.read_bytes()
    return {
        "commit": commit,
        "versionCode": code,
        "file": signed.name,
        "size": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
        "seconds": times,
    }, data


def serve(cfg, client):
    gone = False

    def send(data):
        # The release is finished even if the client went away: asking again then only fetches it.
        nonlocal gone
        if not gone:
            try:
                client.sendall(data)
            except OSError:
                gone = True

    def message(**m):
        send(json.dumps(m).encode() + b"\n")

    def say(text):
        print(text, file=sys.stderr, flush=True)
        message(type="progress", text=text)

    try:
        commit = read_request(client)
        with open(cfg["lock"], "w") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                say("waiting for the release that is running")
                fcntl.flock(lock, fcntl.LOCK_EX)
            result, data = release(cfg, commit, say)
    except (Refused, OSError, ValueError) as e:
        print(f"refused: {e}", file=sys.stderr, flush=True)
        message(type="result", ok=False, error=str(e))
        return 1
    print(json.dumps(result), file=sys.stderr, flush=True)
    message(type="result", ok=True, **result)
    send(data)
    with contextlib.suppress(OSError):
        client.shutdown(socket.SHUT_WR)
    return 0


if __name__ == "__main__":
    # Accept=yes with StandardInput=socket: the connection is fd 0.
    sys.exit(serve(json.loads(Path(sys.argv[1]).read_text()), socket.socket(fileno=0)))
