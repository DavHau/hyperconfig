"""pebblectl: control the Pebble watch through the phone app that holds its Bluetooth connection.

Prints JSON on stdout, progress on stderr; exit 1 with a message when something failed.
`plan` and `apply` also exit with 3 (changed by hand and left alone) and `plan` with 4 (something to apply).
"""

import argparse
import contextlib
import datetime
import functools
import hashlib
import http.client
import json
import os
import socket
import struct
import sys
import tempfile
import time
from pathlib import Path

import declared

SOCKET = os.environ.get("PEBBLE_LINK_SOCKET", "/run/pebble-link/control/control.sock")
# Seconds a command waits for a phone that is away; --wait changes it. With the start of Python under 5.
REACH_SECONDS = 4
# In the middle of something, a lost link is worth waiting for.
RETURN_SECONDS = 60
RELEASE_SOCKET = os.environ.get("PEBBLE_RELEASE_SOCKET", "/run/pebble-release/release.sock")


class Connection(http.client.HTTPConnection):
    def __init__(self):
        super().__init__("pebble-link")

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.connect(SOCKET)


def plain(text):
    """What the phone and the daemon say may come from another person's space: no control characters for this terminal."""
    return "".join(c if c.isprintable() or c in "\n\t" else ascii(c)[1:-1] for c in str(text))


def plain_json(value):
    """Readable, and still the same JSON: what `plain` would change stands as \\uXXXX."""
    text = json.dumps(value, indent=2, ensure_ascii=False)
    return "".join(c if c.isprintable() or c == "\n" else json.dumps(c)[1:-1] for c in text)


def request(method, path, body=None):
    c = Connection()
    try:
        c.request(method, path, body=body)
        r = c.getresponse()
    except OSError as e:
        sys.exit(f"pebble-link is not reachable at {SOCKET}: {e}")
    if r.status != 200:
        sys.exit(plain(f"{path}: {r.read().decode(errors='replace')}"))
    return r


def api(method, path, body=None):
    return json.load(request(method, path, body if body is None or isinstance(body, bytes) else json.dumps(body)))


def call(cmd, timeout=120, wait=0, answer=None, **args):
    """answer: seconds for a connected phone to react, if not the daemon's own."""
    body = {"cmd": cmd, "args": args, "timeout": timeout, "wait": max(wait, REACH_SECONDS)}
    r = request("POST", "/call", json.dumps(body if answer is None else {**body, "answer": answer}))
    for line in r:
        event = json.loads(line)
        if event["type"] == "progress":
            say(event["text"])
        elif event["ok"]:
            return event["result"]
        else:
            sys.exit(plain(f"{cmd}: {event['error']}"))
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


def say(text):
    print(plain(text), file=sys.stderr, flush=True)


@contextlib.contextmanager
def lock(what, wait):
    """The daemon's lock, for as long as this connection lives. Yields what else is running, or None."""
    end = time.monotonic() + wait
    while True:
        c = Connection()
        try:
            c.request("POST", f"/lock?what={what}")
            r = c.getresponse()
        except OSError as e:
            sys.exit(f"pebble-link is not reachable at {SOCKET}: {e}")
        if r.status == 200:
            r.readline()
            try:
                yield None
            finally:
                r.close()
                c.close()
            return
        other = r.read().decode()
        c.close()
        if r.status != 409 or time.monotonic() >= end:
            yield other
            return
        time.sleep(0.5)


def status(a):
    """What the phone says now; without it at once what is known, under names that nobody takes for the present."""
    link = api("GET", "/devices")
    if link["connected"] or a.reach is not None or not link["approved"]:
        try:
            return {"connected": True, **call("status", answer=REACH_SECONDS)}
        except SystemExit as e:
            if not declared.out_of_reach(e):
                raise
            say(e)
    else:
        say("status: the phone is not connected")
    a.code = 1
    seen = max((d.get("lastSeen", 0) for d in link["approved"].values()), default=0)
    ago = {"lastSeen": seen, "lastSeenSecondsAgo": int(time.time()) - seen} if seen else {"lastSeen": None}
    # linkOpen: a link is there, but the phone does not react: asleep, or gone without a word
    return {"connected": False, "linkOpen": link["connected"], **ago, "lastStatus": link.get("lastStatus")}


def watch():
    w = declared.Watch(call, upload, api, say)  # asks the phone first: one that is away ends it here
    w.call = functools.partial(call, wait=RETURN_SECONDS)
    return w


def on_declared(run, a, **options):
    """Runs plan or apply and ends with its exit code."""
    if not a.file:
        sys.exit("which declaration? give the file (nix build .#pebble-watch)")
    doc = declared.load(a.file)
    with lock("apply", 600) if run is declared.apply else contextlib.nullcontext() as other:
        if other:
            raise declared.Wrong(other)
        result, a.code = run(watch(), doc, a.overwrite, **options)
    return result


def reapply(a):
    with lock("reapply", 0) as other:
        if other:
            return {"skipped": other}
        result, a.code = declared.reapply(watch, api)
    return result


BUTTONS = ("back", "up", "select", "down")
SWIPES = ("up", "down", "left", "right")
# Back+Select held 5 s restart the watch, with Up into recovery; Back alone switches it off after 8 s. Far below
# that, so that not even a finger on another button completes a combination. 2 s still quits any app (Back, 1.5 s).
MAX_HOLD_MS = 2000
GAP_MS = 100


def number(low, high):
    def parse(text):
        n = int(text)
        if not low <= n <= high:
            raise argparse.ArgumentTypeError(f"{n} is not in {low}..{high}")
        return n
    return parse


def remote_input(what, payload, ms):
    """Injected input (PebbleOS 4.48, endpoint 0xf00d): what was sent, the watch's answer and the app that runs now."""
    with lock(what, 10) as other:
        if other:
            sys.exit(plain(f"{what}: {other}"))
        # Waiting out the whole sequence: a second one meanwhile would be refused.
        sent = declared.frame(0xF00D, payload)
        replies = call("protocol", timeout=120, send=[sent.hex()], seconds=ms // 1000 + 1)["replies"]
        head = f"0002f00d{payload[0]:02x}"
        ack = next((r[len(head):] for r in replies if r.startswith(head)), None)
        if ack is not None and ack != "00":
            reasons = {"01": "the watch is busy with other injected input", "02": "refused as invalid (touch switched off?)"}
            sys.exit(plain(f"{what}: {reasons.get(ack, f'answer {ack}')}"))
        status = call("status", wait=RETURN_SECONDS)
        running = next((w.get("runningApp") for w in status["watches"] if w["state"] == "connected"), None)
        out = {"sent": what, "confirmed": ack == "00", "runningApp": running}
    if ack is None:
        out["note"] = "sent, but whether the watch did it is unknown: this phone app does not pass its answer on. Take a screenshot."
    return out


def press(a):
    ms = a.times * (a.hold + GAP_MS)
    return remote_input(f"press-{a.button}", struct.pack(">BBBHH", 0, BUTTONS.index(a.button), a.times, a.hold, GAP_MS), ms)


def swipe(a):
    return remote_input(f"swipe-{a.direction}", struct.pack(">BBH", 1, SWIPES.index(a.direction), 150), 150)


def touch(a):
    return remote_input("touch", struct.pack(">BhhhhH", 3, a.x, a.y, a.x, a.y, a.hold), a.hold)


def signed_app(commit, out):
    """Has the app of a commit on main (default: its tip) built and signed (../release.nix); writes it to `out`."""
    if commit and not (len(commit) == 40 and set(commit) <= set("0123456789abcdef")):
        sys.exit(f"{commit}: give the full commit id")
    with socket.socket(socket.AF_UNIX) as s:
        try:
            s.connect(RELEASE_SOCKET)
            s.sendall(commit.encode() + b"\n")
            with s.makefile("rb") as f:
                for line in f:
                    event = json.loads(line)
                    if event.pop("type") == "progress":
                        say(event["text"])
                        continue
                    if not event.pop("ok"):
                        sys.exit(plain(f"not released: {event['error']}"))
                    data = f.read(event["size"])
                    if hashlib.sha256(data).hexdigest() != event["sha256"]:
                        sys.exit("the signed app did not arrive whole; ask again")
                    out.write(data)
                    out.flush()
                    return event
        except OSError as e:
            sys.exit(f"the release service at {RELEASE_SOCKET}: {e}")
    sys.exit("the release service closed the connection; it may still be working: ask again, a finished build is reused")


def release_app(a):
    with open(a.output, "wb") if a.output else tempfile.NamedTemporaryFile(suffix=".apk") as f:
        result = signed_app(a.commit, f)
        if a.sign_only:
            return result
        code = result["versionCode"]
        before = call("status", wait=180)["phone"]["versionCode"]
        if before > code:
            sys.exit(plain(f"the phone already has versionCode {before}, newer than {code}"))
        if before < code:
            say(f"updating the phone from versionCode {before} to {code}")
            call("app.update", timeout=600, wait=180, blob=upload(f.name))
    # The new app connects to us first and then to the watch.
    end = time.monotonic() + 180
    while True:
        status = call("status", wait=180)
        now = status["phone"]["versionCode"]
        connected = any(w["state"] == "connected" for w in status["watches"])
        if now == code and connected or time.monotonic() > end:
            break
        time.sleep(1)
    if now != code:
        sys.exit(plain(f"the phone still runs versionCode {now}, not {code}"))
    if not connected:
        a.code = 1
        say("the phone app is updated, but the watch is not connected")
    return {**result, "before": before, "phone": now, "watchConnected": connected}


def private(a):
    if not a.file:
        return api("GET", "/private")
    doc = json.loads(sys.stdin.read() if a.file == "-" else Path(a.file).read_text())
    declared.check_private(doc)
    api("PUT", "/private", doc)
    return {k: len(v) for k, v in doc.items()}


def adb_recovery(state):
    args = {"on": {"enabled": True}, "off": {"enabled": False}, "now": {"now": True}}.get(state, {})
    phone = "not connected"
    if args or api("GET", "/devices")["connected"]:
        phone = call("adb.recovery", timeout=300, **args)
    return {"phone": phone, "server": api("GET", "/adb")}


def minute_of_day(text):
    try:
        t = datetime.time.fromisoformat(text)
    except ValueError:
        raise argparse.ArgumentTypeError(f"{text} is not a time like 23:00") from None
    return t.hour * 60 + t.minute


def hrv_schedule(a):
    """Shows or sets when the watch records beat intervals by itself."""
    if a.mode is None:
        s = call("hrv.schedule")
    elif a.mode == "off":
        s = call("hrv.schedule", mode="off", startMinute=a.start, endMinute=a.end, windowMinutes=5, periodMinutes=15, minBattery=a.min_battery)
    else:
        window, period = a.window, a.every
        if a.mode == "continuous":
            # One window as long as the range; the phone cuts it up
            window = period = (a.end - a.start) % 1440 or 1440
        s = call("hrv.schedule", mode="asleep" if a.asleep else "on", startMinute=a.start, endMinute=a.end,
                 windowMinutes=window, periodMinutes=period, minBattery=a.min_battery)
    for key in ("start", "end"):
        if (m := s.pop(f"{key}Minute", None)) is not None:
            s[key] = f"{m // 60:02}:{m % 60:02}"
    return s


# Ends of a window that never began: no samples will follow
HRV_REFUSALS = "battery or charger", "too much unsent data", "heart rate monitoring off", "tracking stopped"


def hrv_measure(a):
    """One window now. With --wait: until its last record is on the phone."""
    if a.raw and a.minutes > 10:
        sys.exit("samples are recorded for at most 10 minutes")
    sent = call("hrv.measure", minutes=a.minutes, raw=a.raw)
    if not a.wait or not a.minutes:
        return sent
    say(f"measuring for {a.minutes} min and 20 s of warm-up: watch on, arm still")
    end = time.monotonic() + a.minutes * 60 + 20 + (600 if a.raw else 180)
    seconds, polls, last = 0, 0, None
    while time.monotonic() < end:
        # The window carries the watch's clock, which may be a little off
        for m in call("hrv.show", wait=RETURN_SECONDS, start=sent["requested"] - 60)["measurements"]:
            if not (m["requested"] and m["start"] >= sent["requested"] - 5 and m["ended"] != "running"):
                continue
            if not a.raw:
                return m
            # The samples follow in their own time: all there, none to come, or a minute without any more
            last = {**m, "rawComplete": m["rawSeconds"] >= a.minutes * 60 + 15}
            polls = polls + 1 if m["rawSeconds"] == seconds else 0
            seconds = m["rawSeconds"]
            if last["rawComplete"] or polls >= 6 or (m["ended"] in HRV_REFUSALS and not m["beats"]):
                return last
        time.sleep(10)
    if last:
        return last
    sys.exit("no result: is the watch worn, connected and not charging? `pebblectl hrv show` has what arrived")


def workout_correct(a):
    change = {}
    if a.end:
        change["end"] = when(a.end)
    if a.end or a.pause:
        change["pauses"] = [{"start": when(s), "end": when(e)} for s, e in a.pause]
    if a.active_kcal is not None:
        change["activeKcal"] = a.active_kcal
    if a.estimate_calories:
        change["estimateCalories"] = True
    if a.active_kcal is not None and a.estimate_calories:
        print("either --active-kcal or --estimate-calories", file=sys.stderr)
        sys.exit(2)
    if not change:
        sys.exit("nothing to change: give --end, --pause, --active-kcal or --estimate-calories")
    return call("workout.correct", start=when(a.start), apply=a.apply, **change)


def main():
    global REACH_SECONDS
    p = argparse.ArgumentParser(prog="pebblectl", description=__doc__)
    p.add_argument("--wait", dest="reach", type=number(1, 86400), metavar="SECONDS",
                   help=f"before the command: how long to wait for a phone that is away (default: {REACH_SECONDS}; `status` answers at once)")
    sub = p.add_subparsers(dest="command", required=True, metavar="command")

    def cmd(name, help_, run, *arguments):
        s = sub.add_parser(name, help=help_)
        for flags, options in arguments:
            s.add_argument(*flags, **options)
        s.set_defaults(run=run)

    def arg(*flags, **options):
        return flags, options

    perms = [arg(f"--{x}", choices=["allow", "deny"], help=f"{x} access of the app's JavaScript") for x in ("network", "location")]

    cmd("status", "phone, watch, firmware, battery, active face", status)
    cmd("devices", "phone keys, approved and pending", lambda a: api("GET", "/devices"))
    cmd("expect", "the phone that has the token with this SHA-256 shows up in `devices` as proven",
        lambda a: api("POST", "/expect", {"sha256": a.sha256}), arg("sha256", help="from `mdmctl expect`"))
    cmd("approve", "let a phone key in", lambda a: api("POST", "/approve", {"key": a.key, "name": a.name}),
        arg("key", help="16 or more digits; one that `devices` calls proven, or compared with the phone's notification or its service dump"),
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
    cmd("workout-correct", "give a stored workout another end, pauses or calories, on the phone and in Health Connect; shows the change unless --apply",
        workout_correct, arg("start", help="when it started, to the minute: ISO time or epoch"), arg("--end", help="without --pause it removes the pauses"),
        arg("--pause", nargs=2, action="append", default=[], metavar=("FROM", "TO"), help="replaces all stored pauses; may be repeated"),
        arg("--active-kcal", type=int, metavar="N", help="active calories as the watch showed them"),
        arg("--estimate-calories", action="store_true", help="from the stored heart rate per minute with the watch's formula, marked as an estimate"),
        arg("--apply", action="store_true"))
    hrv = sub.add_parser("hrv", help="heart rate variability: schedule, spot measurement, results, raw beat intervals")
    kinds = hrv.add_subparsers(dest="kind", required=True, metavar="kind")

    def hrv_cmd(name, help_, run, *arguments):
        s = kinds.add_parser(name, help=help_)
        for flags, options in arguments:
            s.add_argument(*flags, **options)
        s.set_defaults(run=run)

    hrv_cmd("schedule", "when the watch records: show, off, continuous (whole range) or windows (5 of every 15 min)", hrv_schedule,
            arg("mode", nargs="?", choices=["off", "continuous", "windows"]),
            arg("--start", type=minute_of_day, default="23:00"), arg("--end", type=minute_of_day, default="07:00"),
            arg("--window", type=number(1, 1440), default=5, metavar="MIN"), arg("--every", type=number(1, 1440), default=15, metavar="MIN"),
            arg("--min-battery", type=number(0, 100), default=20, metavar="PERCENT"),
            arg("--asleep", action="store_true", help="only while the watch thinks its wearer sleeps; it notices about an hour late"))
    hrv_cmd("measure", "one window now; 0 stops it", hrv_measure, arg("minutes", type=number(0, 60)),
            arg("--raw", action="store_true", help="record the sensor's samples too, at most 10 minutes"),
            arg("--wait", action="store_true", help="until the result is there"))
    hrv_cmd("show", "windows with quality and RMSSD, nights, trend", lambda a: call("hrv.show", start=when(a.start), end=when(a.end)),
            arg("--start", default="24h", help="epoch, ISO time, or 12h / 7d ago"), arg("--end", default="0h"))
    hrv_cmd("export", "every beat as recorded, or with --raw the sensor's samples, JSON lines",
            lambda a: fetch(call("hrv.export", timeout=300, start=when(a.start), end=when(a.end), raw=a.raw), a.output),
            arg("output"), arg("--raw", action="store_true", help="the samples of `hrv measure --raw`"), arg("--start", default="7d"), arg("--end", default="0h"))
    hrv_cmd("rules", "how the phone computes: show, or set name=value ... (default resets); applies to all stored nights",
            lambda a: call("hrv.rules", timeout=600, values=pairs(a.values)), arg("values", nargs="*", metavar="name=value"))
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
    cmd("adb-recovery", "adb on port 5555 back after a phone restart: show state and last result, on, off, try now",
        lambda a: adb_recovery(a.state), arg("state", nargs="?", choices=["on", "off", "now"]))
    cmd("update-app", "update the phone app itself from an APK signed with its key",
        lambda a: call("app.update", timeout=600, blob=upload(a.apk)), arg("apk"))

    cmd("release-app", "build, sign and install the phone app of a commit on main, without a deploy", release_app,
        arg("commit", nargs="?", default="", help="full commit id; default: main's tip"),
        arg("--sign-only", action="store_true", help="leave the phone alone"),
        arg("--output", metavar="FILE", help="keep the signed APK"))

    file = arg("file", nargs="?", default=os.environ.get("PEBBLE_WATCH"), help="default: the deployed one")
    overwrite = arg("--overwrite", action="append", default=[], metavar="ITEM",
                    help="take back a change made by hand; `all` for every one")
    cmd("plan", "compare the declared watch with the real one, change nothing", lambda a: on_declared(declared.plan, a), file, overwrite)
    cmd("apply", "apply the declared watch and read it back",
        lambda a: on_declared(declared.apply, a, remove_undeclared=a.remove_undeclared, was_reset=a.watch_was_reset), file, overwrite,
        arg("--watch-was-reset", choices=("yes", "no"), help="only when asked for it: what a look at the watch says"),
        arg("--remove-undeclared", action="store_true", help="also remove every app the file does not name"))
    cmd("reapply", "after a reset of the watch: put the last apply back (for the timer)", reapply)
    cmd("press", "press a button on the watch", press, arg("button", choices=BUTTONS),
        arg("--times", type=number(1, 20), default=1, metavar="N"),
        arg("--hold", type=number(20, MAX_HOLD_MS), default=80, metavar="MS", help=f"at most {MAX_HOLD_MS}; 500 is a long press"))
    cmd("swipe", "swipe across the watch's screen", swipe, arg("direction", choices=SWIPES))
    cmd("touch", "tap the watch's screen", touch, arg("x", type=number(0, 199)), arg("y", type=number(0, 227)),
        arg("--hold", type=number(20, MAX_HOLD_MS), default=100, metavar="MS"))
    cmd("private", "body data, notification apps and first rows of apps with a preset: show, or replace from a JSON file",
        private, arg("file", nargs="?", help="{\"health\": {...}, \"notifications\": {\"package\": \"always\"}}, - for stdin"))

    a = p.parse_args()
    a.code = 0
    REACH_SECONDS = a.reach or REACH_SECONDS
    try:
        result = a.run(a)
    except declared.Wrong as e:
        sys.exit(plain(f"{a.command}: {e}"))
    print(plain_json(result))
    sys.exit(a.code)


if __name__ == "__main__":
    main()
