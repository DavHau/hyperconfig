"""mdmctl: your person's phone, through the MDM server that manages it.

One phone, fixed on the server's side. The phone gets a message within about a minute while it is online, otherwise when
it is back: `sent` means that it waits for the phone, only `status` shows what happened. Nothing here locks, resets or
wipes the phone."""

import argparse
import json
import os
import socket
import sys


def main():
    p = argparse.ArgumentParser(prog="mdmctl", description=__doc__)
    sub = p.add_subparsers(dest="command", required=True, metavar="command")

    def cmd(name, text, package=True):
        s = sub.add_parser(name, help=text, description=text)
        if package:
            s.add_argument("package", help="as org.example.app")
        return s

    cmd("status", "what the phone reported last, its apps, and how many messages wait for it", package=False)
    cmd("sync", "the phone fetches its settings now, installs what is missing and reports", package=False)
    cmd("start", "open an app on the phone's screen")
    s = cmd("screen", "open a settings screen of an app; the person decides there")
    s.add_argument("what", choices=("battery", "notifications", "updates"))
    s.add_argument("--listener", help="notifications: class of the app's listener service")
    s = cmd("install", "install or update an app from an APK file you have, without a question on the phone", package=False)
    s.add_argument("apk", type=argparse.FileType("rb"))
    for name, text in (("remove", "remove an app that `install` brought, and its data"), ("uninstall", "remove any other app, and its data")):
        cmd(name, text).add_argument("--person-agreed", action="store_true", dest="personAgreed", help="the person said yes to exactly this")
    request = {k: v for k, v in vars(p.parse_args()).items() if v is not None}
    apk = request.pop("apk", None)
    if apk:
        request["size"] = os.fstat(apk.fileno()).st_size
    try:
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(330)
            s.connect(os.environ.get("MDMCTL_SOCKET", "/run/headwind-mdm-phone.sock"))
            answers = s.makefile("rb")
            read = lambda: json.loads(answers.readline() or b'{"error": "the server ended the connection"}')
            s.sendall(json.dumps(request).encode() + b"\n")
            answer = read()
            if "send" in answer:
                s.sendfile(apk)
                answer = read()
    except OSError as e:
        sys.exit(f"mdmctl: the MDM server's socket: {e}")
    if "error" in answer:
        sys.exit(f"mdmctl: {answer['error']}")
    json.dump(answer["ok"], sys.stdout, indent=2)
    print()


if __name__ == "__main__":
    main()
