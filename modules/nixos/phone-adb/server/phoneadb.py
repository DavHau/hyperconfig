"""phoneadb: adb on a phone that keeps its own way to this server (modules/nixos/phone-adb/README.md).

  phoneadb status              JSON: is the phone connected, is adb open on it, does somebody have to do something there
  phoneadb connect             adb connect through the tunnel, with your own adb key; prints the serial for `adb -s`
  phoneadb disconnect
  phoneadb adb ARGS...         adb with that serial, for example: phoneadb adb shell
  phoneadb approve KEY [NAME]  let a phone in that `status` lists as pending; KEY as its app shows it
  phoneadb revoke KEY
"""

import json
import os
import socket
import subprocess
import sys

CONTROL = os.environ.get("PHONE_ADB_CONTROL", "/run/phone-adb/control/control.sock")
ADB = os.environ.get("PHONE_ADB_SOCKET", "/run/phone-adb/adb/adb.sock")
QUESTION = """The phone asks whether to allow USB debugging from here: somebody has to answer there (Always allow).
To have it ask again: phoneadb disconnect, then connect."""


def ask(**request):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(30)
        try:
            s.connect(CONTROL)
            s.sendall(json.dumps(request).encode() + b"\n")
            answer = s.makefile().readline()
        except OSError as e:
            sys.exit(f"phoneadb: no answer from the service at {CONTROL}: {e}")
    if not answer:
        sys.exit("phoneadb: the service ended the connection; it may be restarting")
    return json.loads(answer)


def show(answer):
    print(json.dumps(answer, indent=2))
    return 1 if "error" in answer else 0


def adb(*args):
    return subprocess.run(["adb", *args], capture_output=True, text=True)


def connect():
    status = ask(command="status")
    if not status["adb"]:
        return show(status) or 1
    serial = f"localfilesystem:{ADB}"
    state = adb("-s", serial, "get-state")
    if state.stdout.strip() == "device":
        print(serial)
        return 0
    if "unauthorized" in state.stderr:
        # Connecting again would make the phone ask again, over the question that is open there.
        print(QUESTION, file=sys.stderr)
        return 1
    # adb keeps a connection that failed and answers "already connected" for it.
    adb("disconnect", serial)
    r = adb("connect", serial)
    # adb exits with 0 when it could not connect.
    if not r.stdout.startswith("connected to"):
        print((r.stdout + r.stderr).strip(), file=sys.stderr)
        if "authenticate" in r.stdout:
            print(QUESTION, file=sys.stderr)
        return 1
    print(serial)
    return 0


def main(args):
    match args:
        case ["status"]:
            return show(ask(command="status"))
        case ["connect"]:
            return connect()
        case ["disconnect"]:
            return adb("disconnect", f"localfilesystem:{ADB}").returncode
        case ["adb", *more]:
            return subprocess.run(["adb", "-s", f"localfilesystem:{ADB}", *more]).returncode
        case ["approve", key, *name] if len(name) < 2:
            return show(ask(command="approve", key=key, name=name[0] if name else "phone"))
        case ["revoke", key]:
            return show(ask(command="revoke", key=key))
    print(__doc__.strip())
    return 0 if args in (["--help"], ["-h"], ["help"]) else 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
