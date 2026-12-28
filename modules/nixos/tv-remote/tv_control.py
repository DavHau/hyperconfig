"""Fixed remote-control actions for the living-room TV over adb (./default.nix).

Usage:
  tv-control <config.json> status      (foreground app, input, volume, apps)
  tv-control <config.json> open <app name or package>
  tv-control <config.json> close [app name]   (default: the foreground app)
  tv-control <config.json> input <hdmi1|hdmi2|hdmi3|hdmi4|tv|av>
  tv-control <config.json> key <key> [times]
  tv-control <config.json> volume <0-100>
  tv-control <config.json> play <base64 of a JSON object>   (./tv_play.py:
      {"title", "kind", "app", "season", "episode", "muted"}, all optional)
  tv-control <config.json> smarttube   (exit 1 if SmartTube's version is not
      in tv_play.INCOGNITO_KNOWN, or could not be read for two weeks)
  tv-control <config.json> pair        (only with TV_CONTROL_PAIR=1)

Home Assistant's shell_command runs this for its TV scripts; the untrusted
voice agent reaches it only through them (and, with its HA token, through
shell_command.tv_control itself). So every argument is checked here against
fixed tables (a title for `play` is free text, see ./tv_play.py for how it
stays data): no action runs a command built from caller text. Package
names must match an installed launcher app; keys and inputs come from the
tables below. Prints one JSON object, {"error": ...} on a refused request
or an unreachable TV (exit 0, so HA logs no traceback; `pair` exits 1, and
`smarttube` as above).

Authentication: HA's own key (clan var tv-remote-adbkey, see default.nix).
Every normal run only signs the TV's AUTH token and never offers the public
key, so an unauthorized key fails quietly instead of popping "Allow USB
debugging?" on the screen. Only `pair` (the tv-remote-pair unit, run when
Dave is at the TV) sends the public key and waits for him to press Allow.
"""

import base64
import fcntl
import json
import os
import re
import signal
import struct
import sys
import time

from adb_shell.adb_device import AdbDeviceTcp
from adb_shell.auth import keygen
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, utils

import tv_play
from tv_play import Refused

TCL_PLAYER = "com.tcl.tv/com.tcl.player.TVActivity"
PASSTHROUGH = "com.tcl.tvinput/.TvPassThroughService/"
INPUTS = {
    "hdmi1": PASSTHROUGH + "HW15",
    "hdmi2": PASSTHROUGH + "HW16",
    "hdmi3": PASSTHROUGH + "HW17",
    "hdmi4": PASSTHROUGH + "HW18",
    "tv": "com.tcl.tvinput/.TunerInputService/HW2",
    "av": PASSTHROUGH + "HW3",
}
KEYS = {
    "up": "DPAD_UP",
    "down": "DPAD_DOWN",
    "left": "DPAD_LEFT",
    "right": "DPAD_RIGHT",
    "ok": "DPAD_CENTER",
    "back": "BACK",
    "home": "HOME",
    "menu": "MENU",
    "settings": "SETTINGS",
    "info": "INFO",
    "play_pause": "MEDIA_PLAY_PAUSE",
    "play": "MEDIA_PLAY",
    "pause": "MEDIA_PAUSE",
    "stop": "MEDIA_STOP",
    "next": "MEDIA_NEXT",
    "previous": "MEDIA_PREVIOUS",
    "rewind": "MEDIA_REWIND",
    "fast_forward": "MEDIA_FAST_FORWARD",
    "volume_up": "VOLUME_UP",
    "volume_down": "VOLUME_DOWN",
    "mute": "VOLUME_MUTE",
    "channel_up": "CHANNEL_UP",
    "channel_down": "CHANNEL_DOWN",
}
ACTIONS = {"status", "open", "close", "input", "key", "volume", "play", "smarttube", "pair"}
# Never force-stopped: closing these means going to the home screen.
KEEP_RUNNING = {"android", "com.android.systemui", "com.tcl.tv"}
# No shell metacharacters: these go into `am start -n` on the TV's shell.
COMPONENT = re.compile(r"^[A-Za-z0-9_.]+/[A-Za-z0-9_.]+$")


class Signer:
    """adb_shell's signer interface from the private key file alone (the
    public half is derived, in Android's format, only when pairing)."""

    def __init__(self, path):
        with open(path, "rb") as f:
            self.key = serialization.load_pem_private_key(f.read(), None)

    def Sign(self, data):  # noqa: N802 (adb_shell's interface)
        return self.key.sign(data, padding.PKCS1v15(), utils.Prehashed(hashes.SHA1()))

    def GetPublicKey(self):  # noqa: N802
        nums = self.key.private_numbers().public_numbers
        n0inv = (1 << 32) - pow(nums.n % (1 << 32), -1, 1 << 32)
        size = keygen.ANDROID_PUBKEY_MODULUS_SIZE
        rr = pow(1 << (size * 8), 2, nums.n)
        raw = struct.pack(
            keygen.ANDROID_RSAPUBLICKEY_STRUCT,
            keygen.ANDROID_PUBKEY_MODULUS_SIZE_WORDS,
            n0inv,
            nums.n.to_bytes(size, "little"),
            rr.to_bytes(size, "little"),
            nums.e,
        )
        return base64.b64encode(raw) + b" home-assistant@cm-pi"


def norm(text):
    return re.sub(r"[^a-z0-9]", "", text.lower())


class TV:
    def __init__(self, cfg, pair=False):
        self.cfg = cfg
        signer = Signer(cfg["key"])
        host, port = cfg["host"], int(cfg.get("port", 5555))
        self.dev = AdbDeviceTcp(host, port, default_transport_timeout_s=5)

        def refuse_pubkey(_):
            # adb_shell calls this right before it would send the public
            # key (the on-screen dialog): only `pair` may go on.
            if not pair:
                raise Refused("TV does not accept this key yet (run tv-remote-pair with Dave at the TV)")

        self.dev.connect(
            rsa_keys=[signer],
            auth_timeout_s=90 if pair else 5,
            auth_callback=refuse_pubkey,
        )

    deadline = None  # time.monotonic() no call may pass (`play`)

    def sh(self, cmd, timeout=10):
        if self.deadline is not None:
            timeout = min(timeout, self.deadline - time.monotonic())
            if timeout <= 0:
                raise TimeoutError("out of time")
        # transport_timeout_s too: a command silent for longer than the
        # connection's 5 s default would end as "not reachable"
        try:
            out = self.dev.shell(cmd, transport_timeout_s=timeout, read_timeout_s=timeout, timeout_s=timeout)
        except Exception as e:  # adb_shell's many: one kind for the callers
            raise ConnectionError(f"{type(e).__name__}: {e}") from e
        return (out or "").strip()

    def launcher_apps(self):
        out = self.sh(
            "cmd package query-activities --brief -a android.intent.action.MAIN "
            "-c android.intent.category.LEANBACK_LAUNCHER"
        )
        comps = [l.strip() for l in out.splitlines() if COMPONENT.match(l.strip())]
        return {c.split("/")[0]: c for c in comps}

    def foreground(self):
        out = self.sh("dumpsys activity activities | grep -m1 topResumedActivity")
        m = re.search(r" ([A-Za-z0-9_.]+)/([A-Za-z0-9_.$]+)", out)
        return m.group(1) if m else None

    def home_package(self):
        out = self.sh(
            "cmd package resolve-activity --brief -a android.intent.action.MAIN "
            "-c android.intent.category.HOME | tail -1"
        )
        return out.split("/")[0] if COMPONENT.match(out) else None

    def current_input(self):
        out = self.sh("dumpsys tv_input | grep -m1 'inputId:'")
        m = re.search(r"inputId: (\S+)", out)
        ids = {v: k for k, v in INPUTS.items()}
        return ids.get(m.group(1)) if m else None

    def muted(self):
        out = self.sh("dumpsys audio | grep -A2 -e '- STREAM_MUSIC:'")
        m = re.search(r"Muted: (true|false)", out)
        return m.group(1) == "true" if m else None

    def volume(self):
        out = self.sh("cmd media_session volume --stream 3 --get")
        m = re.search(r"volume is (\d+) in range \[0\.\.(\d+)\]", out)
        return round(int(m.group(1)) * 100 / int(m.group(2))) if m else None


def app_names(cfg):
    """Friendly name (normalised) -> package, from the declared table."""
    table = {}
    for pkg, names in cfg["apps"].items():
        for n in names:
            table[norm(n)] = pkg
    return table


def label(cfg, pkg):
    names = cfg["apps"].get(pkg)
    return names[0] if names else pkg


def resolve_app(cfg, installed, name):
    installed = {p: c for p, c in installed.items() if p not in cfg.get("deny", [])}
    if not name or len(name) > 80:
        raise Refused("say which app")
    key = norm(name)
    table = app_names(cfg)
    if key in table and table[key] in installed:
        return table[key]
    if name in installed:
        return name
    # Unlisted apps: a unique installed package whose name contains it.
    hits = [p for p in installed if key and key in norm(p)]
    hits += [p for n, p in table.items() if key and key in n and p in installed]
    hits = sorted(set(hits))
    if len(hits) == 1:
        return hits[0]
    known = sorted({label(cfg, p) for p in installed})
    raise Refused(
        ("ambiguous: " + ", ".join(label(cfg, p) for p in hits)) if hits
        else "no such app on the TV; installed: " + ", ".join(known)
    )


def set_level(tv, want):
    """Volume index `want`. With the sound on the HDMI-ARC soundbar --set
    does nothing, the volume keys work: one key first to learn the step,
    then batches of at most 5. The next keys are sent only once the value
    stands still, so slow keys never pile up; it stops if it does not, and
    after 25 s in any case."""
    end = time.monotonic() + 25

    def level():
        m = re.search(r"volume is (\d+)", tv.sh("cmd media_session volume --stream 3 --get"))
        return int(m.group(1)) if m else None

    def settled(expect):
        """The value at `expect`, or unchanged for 1.5 s; None if neither."""
        last, same = level(), 0
        for _ in range(32):
            if last is None or last == expect or same >= 6:
                return last
            if time.monotonic() > end:
                return None
            time.sleep(0.25)
            now = level()
            same, last = same + 1 if now == last else 0, now
        return None

    if tv.muted():  # it reads as 0 then, and a volume key would unmute it
        tv.sh("input keyevent KEYCODE_VOLUME_MUTE")
        settled(None)
    was = level()
    if was is None or was == want:
        return
    tv.sh(f"cmd media_session volume --stream 3 --set {want}")
    now, step, up = settled(want), None, want > was
    while now is not None and now != want and (want > now) == up and time.monotonic() < end:
        if step and abs(want - now) < step:
            return  # as near as its steps allow
        n = min(5, abs(want - now) // step) if step else 1
        tv.sh("input keyevent " + " ".join(["KEYCODE_VOLUME_UP" if up else "KEYCODE_VOLUME_DOWN"] * n))
        new = settled(now + n * step * (1 if up else -1) if step else None)
        if new is None or new == now:
            return
        step, now = step or abs(new - now), new


BLIND = 14 * 86400  # seconds without a look at SmartTube's version after which its daily check fails


def smarttube_record(cfg, version):
    """The version last read, and when (wall clock: it must outlast reboots)."""
    path = cfg["lock"] + ".smarttube"
    try:
        with open(path + ".new", "w") as f:
            json.dump({"version": version, "at": time.time()}, f)
        os.replace(path + ".new", path)
    except OSError as e:
        raise tv_play.Unproven(f"SmartTube's version cannot be stored, so its daily check is blind: {e}") from e


def smarttube_unread(cfg, why):
    """The check could not read the version now: Unproven if the one read last
    is, or if the last reading is long ago; otherwise a TV that is off is fine."""
    try:
        with open(cfg["lock"] + ".smarttube") as f:
            seen = json.load(f)
        version, at = seen["version"], float(seen["at"])
    except (OSError, ValueError, TypeError, KeyError):  # never read: count from now
        smarttube_record(cfg, "never read")
        return
    if version != "never read":
        tv_play.proven(version)
    days = (time.time() - at) / 86400
    if days * 86400 > BLIND:
        raise tv_play.Unproven(f"SmartTube's version was not read for {days:.0f} days, so an update would go unnoticed: {why}")


def run(cfg, action, args, plan=None):
    pair = action == "pair"
    if pair and os.environ.get("TV_CONTROL_PAIR") != "1":
        raise Refused("pair runs only from the tv-remote-pair unit")
    if action == "play" and plan is None:
        plan = tv_play.plan(cfg, args)  # refuse and look up before touching the TV
    tv = TV(cfg, pair=pair)
    try:
        if action == "play":
            return tv_play.play(tv, cfg, plan)
        if action == "pair":
            return {"paired": True, "app": tv.foreground()}
        if action == "smarttube":
            version = tv_play.smarttube_version(tv)
            try:
                smarttube_record(cfg, version)
            finally:
                tv_play.proven(version)  # says more than a failed record
            return {"smarttube": version}
        if action == "status":
            pkg = tv.foreground()
            res = {
                "app": label(cfg, pkg) if pkg else None,
                "package": pkg,
                "volume": tv.volume(),
                "apps": sorted({label(cfg, p) for p in tv.launcher_apps()}),
            }
            res["apps"] = [a for a in res["apps"] if a not in {label(cfg, d) for d in cfg.get("deny", [])}]
            if pkg == "com.tcl.tv":
                res["input"] = tv.current_input()
            return res
        if action == "open":
            installed = tv.launcher_apps()
            pkg = resolve_app(cfg, installed, " ".join(args))
            tv.sh("am start -n " + installed[pkg])
            return {"opened": label(cfg, pkg), "package": pkg}
        if action == "close":
            # A named app: that one (running or not); else the foreground app.
            pkg = resolve_app(cfg, tv.launcher_apps(), " ".join(args)) if args else tv.foreground()
            home = tv.home_package()
            if pkg and pkg not in KEEP_RUNNING and pkg not in cfg.get("deny", []) and pkg != home:
                was_front = tv.foreground() == pkg
                tv.sh("am force-stop " + pkg)
                if was_front:
                    tv.sh("input keyevent KEYCODE_HOME")
                return {"closed": label(cfg, pkg), "package": pkg}
            tv.sh("input keyevent KEYCODE_HOME")
            return {"closed": None, "home": True, "was": pkg}
        if action == "input":
            name = norm(" ".join(args))
            name = {"hdmi": "hdmi1", "tuner": "tv", "antenna": "tv", "live": "tv"}.get(name, name)
            if name not in INPUTS:
                raise Refused("inputs: " + ", ".join(INPUTS))
            # Android TV's passthrough URI, typed so it resolves to TCL's
            # player (untyped it opens TCL's browser); the tuner has no
            # passthrough URI: its channel list (none scanned yet) instead.
            if name == "tv":
                uri, mime = "content://android.media.tv/channel", "vnd.android.cursor.dir/channel"
            else:
                uri = "content://android.media.tv/passthrough/" + INPUTS[name].replace("/", "%2F")
                mime = "vnd.android.cursor.item/channel"
            tv.sh(f"am start -n {TCL_PLAYER} -a android.intent.action.VIEW -d '{uri}' -t {mime}")
            return {"input": name}
        if action == "key":
            if not args or args[0] not in KEYS:
                raise Refused("keys: " + ", ".join(KEYS))
            times = int(args[1]) if len(args) > 1 and re.fullmatch(r"[0-9]{1,2}", args[1]) else 1
            times = max(1, min(times, 20))
            # one `input` run for all presses (each run starts a JVM on the TV)
            tv.sh("input keyevent " + " ".join(["KEYCODE_" + KEYS[args[0]]] * times), timeout=10 + times)
            return {"key": args[0], "times": times}
        if action == "volume":
            if len(args) != 1 or not re.fullmatch(r"[0-9]{1,3}", args[0]) or int(args[0]) > 100:
                raise Refused("volume is 0-100")
            out = tv.sh("cmd media_session volume --stream 3 --get")
            m = re.search(r"in range \[0\.\.(\d+)\]", out)
            top = int(m.group(1)) if m else 100
            want = round(int(args[0]) * top / 100)
            set_level(tv, want)
            return {"volume": tv.volume()}
        raise Refused("unknown action")
    finally:
        tv.dev.close()


def out_of_time(*_):
    raise TimeoutError("out of time")


def main(argv):
    if len(argv) < 3:
        raise Refused(__doc__.split("\n\n")[1])
    with open(argv[1]) as f:
        cfg = json.load(f)
    action, args = argv[2], [a for a in argv[3:] if a != ""]
    if action not in ACTIONS or len(args) > 8:
        raise Refused("actions: " + ", ".join(sorted(ACTIONS - {"pair"})))
    cfg["started"] = time.monotonic()
    if action == "play":  # adb's timeouts are per read: this one is for everything
        signal.signal(signal.SIGALRM, out_of_time)
        signal.setitimer(signal.ITIMER_REAL, tv_play.HARD_END)
    plan = tv_play.plan(cfg, args) if action == "play" else None
    # One adb session at a time (HA's sensor and a script may overlap). `play`
    # holds it for up to a minute: "stop" said meanwhile is refused after a
    # few seconds instead of hitting whatever is on screen much later.
    wait = {"play": tv_play.BUDGET - tv_play.NEEDED, "pair": 60}.get(action, 8)
    try:
        lock = open(cfg["lock"], "a")  # noqa: SIM115 (closed below)
    except OSError as e:
        if action == "smarttube":
            raise tv_play.Unproven(f"the daily check of SmartTube's version is blind, its lock cannot be opened: {e}") from e
        raise
    with lock:
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                # the same title is being started right now: its result is this one's too
                same = action == "play" and tv_play.starting(cfg, plan)
                if not same and time.monotonic() - cfg["started"] > wait:
                    raise Refused("the TV is busy with another command (starting a title takes up to a "
                                  "minute); nothing was done, ask again in a moment") from None
                time.sleep(0.2)
        if action not in ("play", "status", "volume", "smarttube"):
            tv_play.record(cfg, {})  # it may change what plays: the next request starts it again
        try:
            return run(cfg, action, args, plan)
        finally:
            signal.setitimer(signal.ITIMER_REAL, 0)


def cli(argv):
    """Prints the answer; the exit code."""
    what = argv[2:3]
    try:
        print(json.dumps(main(argv)))
        return 0
    except tv_play.Unproven as e:
        error, code = str(e), 1
    except Refused as e:
        error, code = str(e), int(what == ["pair"])
    except Exception as e:  # unreachable TV, timeouts: one line, no trace
        error, code = f"TV not reachable ({type(e).__name__}: {e})", int(what == ["pair"])
    if what == ["smarttube"] and not code:
        try:
            with open(argv[1]) as f:
                smarttube_unread(json.load(f), error)
        except tv_play.Unproven as e:
            error, code = str(e), 1
    print(json.dumps({"error": error}))
    return code


if __name__ == "__main__":
    sys.exit(cli(sys.argv))
