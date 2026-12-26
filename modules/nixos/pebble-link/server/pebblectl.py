"""pebblectl: control the Pebble watch through the phone app that holds its Bluetooth connection.

Prints JSON on stdout, progress on stderr; exit 1 with a message when something failed.
"""

import argparse
import datetime
import http.client
import json
import os
import socket
import sys
from pathlib import Path

SOCKET = os.environ.get("PEBBLE_LINK_SOCKET", "/run/pebble-link/control/control.sock")


class Connection(http.client.HTTPConnection):
    def __init__(self):
        super().__init__("pebble-link")

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.connect(SOCKET)


def request(method, path, body=None):
    c = Connection()
    try:
        c.request(method, path, body=body)
        r = c.getresponse()
    except OSError as e:
        sys.exit(f"pebble-link is not reachable at {SOCKET}: {e}")
    if r.status != 200:
        sys.exit(f"{path}: {r.read().decode()}")
    return r


def api(method, path, body=None):
    return json.load(request(method, path, None if body is None else json.dumps(body)))


def call(cmd, timeout=120, wait=60, **args):
    r = request("POST", "/call", json.dumps({"cmd": cmd, "args": args, "timeout": timeout, "wait": wait}))
    for line in r:
        event = json.loads(line)
        if event["type"] == "progress":
            print(event["text"], file=sys.stderr, flush=True)
        elif event["ok"]:
            return event["result"]
        else:
            sys.exit(f"{cmd}: {event['error']}")
    sys.exit(f"{cmd}: the server closed the connection")


def upload(path):
    with open(path, "rb") as f:
        return json.load(request("POST", "/blob", f))


def fetch(result, path):
    """Stores the file a command returned and puts its path into the result."""
    blob = result.pop("blob")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with open(fd, "wb") as f:
        r = request("GET", f"/blob/{blob['id']}")
        while chunk := r.read(1 << 16):
            f.write(chunk)
    return {**result, "file": str(Path(path).resolve())}


def when(text):
    if text.isdigit():
        return int(text)
    if text[-1] in "hd" and text[:-1].isdigit():
        hours = int(text[:-1]) * (24 if text[-1] == "d" else 1)
        return int(datetime.datetime.now().timestamp()) - hours * 3600
    return int(datetime.datetime.fromisoformat(text).timestamp())


def pairs(items):
    out = {}
    for item in items:
        key, sep, value = item.partition("=")
        if not sep:
            sys.exit(f"{item}: expected name=value")
        out[key] = value
    return out


def permissions(a):
    return {k: v == "allow" for k, v in (("network", a.network), ("location", a.location)) if v}


def find(name):
    """A uuid, or the exact name of an installed app."""
    apps = call("apps")
    hits = [x for x in apps if name.lower() in (x["uuid"].lower(), x["name"].lower())]
    if len(hits) != 1:
        sys.exit(f"{name}: {len(hits)} installed apps match")
    return hits[0]["uuid"]


def main():
    p = argparse.ArgumentParser(prog="pebblectl", description=__doc__)
    sub = p.add_subparsers(dest="command", required=True, metavar="command")

    def cmd(name, help_, run, *arguments):
        s = sub.add_parser(name, help=help_)
        for flags, options in arguments:
            s.add_argument(*flags, **options)
        s.set_defaults(run=run)

    def arg(*flags, **options):
        return flags, options

    perms = [arg(f"--{x}", choices=["allow", "deny"], help=f"{x} access of the app's JavaScript") for x in ("network", "location")]

    cmd("status", "phone, watch, firmware, battery, active face", lambda a: call("status"))
    cmd("devices", "phone keys, approved and pending", lambda a: api("GET", "/devices"))
    cmd("approve", "let a phone key in", lambda a: api("POST", "/approve", {"key": a.key, "name": a.name}),
        arg("key", help="16 or more digits; compare with the phone's notification or its service dump"),
        arg("--name", default="phone"))
    cmd("revoke", "shut a phone key out", lambda a: api("POST", "/revoke", {"key": a.key}), arg("key"))
    cmd("connect", "connect the paired watch and keep it connected", lambda a: call("connect", watch=a.watch),
        arg("watch", nargs="?", default=""))
    cmd("disconnect", "disconnect the watch until the next connect", lambda a: call("disconnect"))
    cmd("add-emulator", "use a PebbleOS emulator at host:port as the watch",
        lambda a: call("watch.add-socket", address=a.address), arg("address"))
    cmd("apps", "installed apps and faces", lambda a: call("apps"))
    cmd("install", "install a .pbw and start it (a watchface becomes the active one)",
        lambda a: call("app.install", timeout=300, blob=upload(a.pbw), **permissions(a)), arg("pbw"), *perms)
    cmd("remove", "remove an app", lambda a: call("app.remove", uuid=find(a.app)), arg("app"))
    cmd("start", "start an app on the watch", lambda a: call("app.start", uuid=find(a.app)), arg("app"))
    cmd("stop", "stop an app on the watch", lambda a: call("app.stop", uuid=find(a.app)), arg("app"))
    cmd("permissions", "show or set what an app's JavaScript may do",
        lambda a: call("app.permissions", uuid=find(a.app), **permissions(a)), arg("app"), *perms)
    cmd("face", "set the active watchface", lambda a: call("face.set", uuid=find(a.app)), arg("app"))
    cmd("settings", "watch settings: list, or set name=value ...",
        lambda a: call("settings.set", values=pairs(a.values)) if a.values else call("settings.get"),
        arg("values", nargs="*", metavar="name=value"))
    cmd("health-settings", "body data and heart rate monitoring: show, or set name=value ...",
        lambda a: call("health.settings", values=pairs(a.values)), arg("values", nargs="*", metavar="name=value"))
    cmd("config", "settings of the phone app: show, or merge JSON {\"watch\": {...}, \"app\": {...}}",
        lambda a: call("config", **({"values": json.loads(a.json)} if a.json else {})), arg("json", nargs="?"))
    cmd("health", "export health data as JSON lines (minutes, sleep, activities, SpO2)",
        lambda a: fetch(call("health.export", timeout=300, start=when(a.start), end=when(a.end), full=a.full, sync=not a.cached), a.output),
        arg("output"), arg("--start", default="7d", help="epoch, ISO time, or 12h / 7d ago"), arg("--end", default="0h"),
        arg("--full", action="store_true", help="ask the watch for everything it still has"),
        arg("--cached", action="store_true", help="only what the phone already has"))
    cmd("health-connect", "export into the phone's Health Connect: show, on, off, resend everything",
        lambda a: call("health.connect", timeout=600, **({"resend": True} if a.state == "resend" else {"enabled": a.state == "on"} if a.state else {})),
        arg("state", nargs="?", choices=["on", "off", "resend"]))
    cmd("screenshot", "save a PNG of the watch's screen", lambda a: fetch(call("screenshot"), a.output), arg("output"))
    cmd("logs", "save the watch's log", lambda a: fetch(call("logs", timeout=300), a.output), arg("output"))
    cmd("coredump", "save the watch's last core dump",
        lambda a: fetch(call("coredump", timeout=600, unread=not a.again), a.output), arg("output"),
        arg("--again", action="store_true", help="also one already fetched"))
    cmd("flash", "flash a .pbz; the phone refuses recovery images, a wrong board, no recovery firmware or a low battery",
        lambda a: call("firmware.flash", timeout=3000, blob=upload(a.pbz)), arg("pbz"))
    cmd("notify", "show a notification on the watch", lambda a: call("notify", title=a.title, body=a.body),
        arg("title"), arg("body", nargs="?", default=""))
    cmd("notifications", "recent phone notifications the app handled", lambda a: call("notifications", limit=a.limit),
        arg("--limit", type=int, default=50))
    cmd("notification-apps", "phone apps and whether they reach the watch, or set one",
        lambda a: call("notification.apps", **({"package": a.package, "mute": a.mute or "never"} if a.package else {})),
        arg("package", nargs="?"), arg("mute", nargs="?", help="never, always, weekdays, weekends"))
    cmd("protocol", "send raw Pebble Protocol frames (hex) and print the replies",
        lambda a: call("protocol", timeout=a.seconds + 60, send=a.frames, seconds=a.seconds),
        arg("frames", nargs="+"), arg("--seconds", type=int, default=3))
    cmd("update-app", "update the phone app itself from an APK signed with its key",
        lambda a: call("app.update", timeout=600, blob=upload(a.apk)), arg("apk"))

    a = p.parse_args()
    json.dump(a.run(a), sys.stdout, indent=2, ensure_ascii=False)
    print()


if __name__ == "__main__":
    main()
