"""Live test of tv_play on the sleeping TV that changes nothing in its apps.

  live_test.py <tv-remote.json> start film --autoplay-off <title>
  live_test.py <tv-remote.json> start video      (as root: runs it as a unit)

  film   Nuvio, only up to the start: tv_play's own code opens the stream list
         and picks a stream; where it would press OK the test stops. Whether
         the film would play is NOT tested: playing writes into the user's
         Continue watching, also on the sync server.
  video  SmartTube really plays one fixed, free video, in its incognito mode.
         YouTube's history is read before and after. SmartTube may keep the
         position of that video on the TV itself.

--autoplay-off is the caller's word that Nuvio's three settings that start a
film by themselves are off (AUTOPLAY names them). The test cannot read them:
they are in the app's private files, and on its settings page they show only
after an OK ("reuse ..." only in its Advanced mode). Without that word no film check starts. Should a film start all
the same it is closed, but that may change its resume point.

It never presses OK and never removes anything (Hands.sh lets nothing else
through). The TV must be asleep, on its home screen; it is silenced, and silence is read back,
before an app opens. Afterwards volume, mute and sleep are as before, and
"yes" is said only after the TV stayed that way for a while (WATCH, LATE).

Someone at the TV: before and after every own command the TV's list of recent
input events is compared. More events than the test sent, another app in
front, a TV switched off or restarted: hands off, no key, no closing, no
switching off. A TV that answers too slowly to compare is reported as slow.
Limits: while the test only reads or waits (up to about 45 s) it sends nothing
and notices nobody; a key pressed in the moment between check and own key is
not seen before that own key; and if the connection breaks in the middle of
an own key, one key of a person can pass for it.

A command cut off by a broken connection may still be carried out by the TV:
the test waits LATE seconds for it, silenced, before it goes on. One that
lands even later can be heard for some seconds or switch the TV on; the answer
is then not "yes" if it lands before the last look.

If it dies: what to restore is in a file (<lock>.live-test, no titles) before
anything is touched. SIGTERM, SIGHUP, errors and a lost connection restore at
once; after kill -9 the unit's ExecStopPost runs `restore`; after a power cut
the next start does.
"""

import fcntl
import json
import os
import re
import signal
import subprocess
import sys
import time
import traceback

import tv_control
import tv_play as t

UNIT = "tv-live-test"
VIDEO = ("aqz-KE-bpKQ", "Big Buck Bunny 60fps 4K - Official Blender Foundation Short Film")
INCOGNITO_KNOWN = {"32.97"}  # SmartTube versions whose incognito flag was seen to work
SPLASH = f"{t.SMARTTUBE}/com.liskovsoft.smartyoutubetv2.tv.ui.main.SplashActivity"
HISTORY = f"am start -S -n {SPLASH} -a android.intent.action.VIEW -d 'https://www.youtube.com/tv#/zylon-surface?c=FEmy_youtube'"
DUMP = "/sdcard/tv-play.xml"  # tv_play's screen dump
LOOK = ("dumpsys power | grep -m1 mWakefulness=; dumpsys activity activities | grep -m1 topResumedActivity; "
        "echo pointer=$(pgrep -f 'PointerServic[e]'); "
        "echo up=$(cut -d' ' -f1 /proc/uptime); dumpsys input | grep -A12 'RecentQueue:'; "
        "echo upto=$(cut -d' ' -f1 /proc/uptime)")
AUDIO = "dumpsys audio | grep -A8 -e '- STREAM_MUSIC:'"
GREP = r"(?: \| grep(?: (?:'[^']*'|[\w.=-]+))+)+"
READ = (rf"(?:dumpsys (?:power|audio|media_session|activity activities|package [\w.]+){GREP}|"
        rf"cmd media_session volume --stream 3 --get|uiautomator dump {DUMP} >/dev/null 2>&1|cat {DUMP}|rm -f {DUMP})")
STARTS = {  # exactly what tv_play and history() send
    t.NUVIO: re.compile(rf"am start -S -n {re.escape(t.NUVIO)}/\.MainActivity -a android\.intent\.action\.VIEW -d nuvio://auth "
                        r"--es launchMode stream --es contentId tt[0-9]+ --es contentType movie --es videoId tt[0-9]+ "
                        r"--es name (?:'[\w ]+'|\w+)"),
    t.SMARTTUBE: re.compile(re.escape(HISTORY) + "|" + re.escape(
        f"am start -n {SPLASH} -a android.intent.action.VIEW -d 'https://www.youtube.com/watch?v={VIDEO[0]}'")),
}
READS = re.compile(rf"{READ}(?:; {READ})*")
KEYS = {"KEYCODE_" + k for k in ("HOME", "BACK", "DPAD_UP", "DPAD_DOWN", "VOLUME_UP", "VOLUME_DOWN", "VOLUME_MUTE")}
LIMIT = 300  # seconds for the test, then it stops and restores
RESTORE_LIMIT = 150  # no new attempt after that but a last one
LOCK_WAIT = 10
RESTORE_LOCK_WAIT = 90  # longer than a voice command waits for the lock and holds it
LATE = 30  # seconds in which the TV may still carry out a command of a broken connection
WATCH = 8  # seconds the TV must stay as it was before the answer is "yes" (LATE after a broken connection)
SLOW = 0.5  # a look at the input events that takes longer cannot tell a person's key from an own one
MAX_LEVEL = 30  # volume steps the test lowers and raises again, two keys at a time
LEVEL_LIMIT = 150  # seconds for putting the volume where it should be
AUTOPLAY = "Nuvio's settings for automatic stream selection, 'reuse last link' and 'reuse binge group'"
LEFT = "the TV is left as it is: it may be on, and muted at volume 0"
LEFT_BACK = "volume and mute were back already; the TV is left as it is: it may be on"
HEARD = "the app came up again while or after the sound was put back and was closed; it may have been heard"

sleep, monotonic = time.sleep, time.monotonic  # test hooks
Refused = t.Refused


class Takeover(Exception):
    """Somebody uses the TV."""


class Slow(Refused):
    """The TV answers too slowly to tell whether somebody uses it."""


class Reached(Exception):
    """tv_play is about to press OK."""


class Stopped(BaseException):
    """A signal, or out of time."""


# ------------------------------------------------- the state from before
class State:
    """What to put back, on disk before the TV is touched."""

    def __init__(self, path):
        self.path = path
        self.data = {}

    def load(self):
        try:
            with open(self.path) as f:
                self.data = json.load(f)
        except FileNotFoundError:
            self.data = {}
        s = self.data
        if isinstance(s.get("up"), (int, float)):  # written by the version before
            s.update(up=[s["up"], s["up"] + SLOW], sent=bool(s.get("pending") or s.get("starting")),
                     woken=bool(s.get("awake") or s.get("level") is not None))
        return bool(s)

    def save(self, **new):
        self.data.update(new)
        tmp = self.path + ".new"
        with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
            json.dump(self.data, f)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, self.path)

    def forget(self):
        self.data = {}
        if os.path.exists(self.path):
            os.unlink(self.path)


# ------------------------------------------------------------- the TV
def new_inputs(old, new, low, high=None):
    """Keys and pointer moves in `new` that `old` did not have; None = cannot
    tell. Both are the TV's recent input events, oldest first, as [kind, age
    in ms], read `low` to `high` seconds apart. Every event ages by the same
    time, so the newest old one is found by its age and the gaps before it
    (of two alike, key down and up, the later one)."""
    def count(events):
        return sum(kind in ("KeyEvent", "MotionEvent") for kind, _ in events)

    if not old:
        return count(new)
    fits = []
    for i, (kind, age) in enumerate(new):
        shift = age - old[-1][1]
        n = min(i + 1, len(old))
        if kind == old[-1][0] and low * 1000 - 50 <= shift <= (high or low) * 1000 + 50 and all(
                a[0] == b[0] and abs(b[1] - a[1] - shift) <= 2 for a, b in zip(old[-n:], new[i + 1 - n:i + 1])):
            fits.append(i)
    return count(new[max(fits) + 1:]) if fits else None


class Hands:
    """tv_control.TV as tv_play sees it. Reads pass; of the rest only the
    commands the test needs, each between two checks that nobody else is
    using the TV."""

    def __init__(self, connect, state):
        self.connect, self.state, self.tv, self.deadline = connect, state, None, None
        self.raising = False  # the sound is being put back: only while the app is closed

    def raw(self, cmd, timeout=10):
        if self.deadline is not None:  # tv_play's own limit
            timeout = min(timeout, self.deadline - monotonic())
            if timeout <= 0:
                raise TimeoutError("out of time")
        try:
            if self.tv is None:
                self.tv = self.connect()
            return self.tv.sh(cmd, timeout)
        except Refused:
            raise
        except Exception as e:  # adb_shell has many; the next command connects anew
            self.close()
            raise ConnectionError(f"{type(e).__name__}: {e}") from e

    def close(self):
        tv, self.tv = self.tv, None
        try:
            if tv is not None:
                tv.dev.close()
        except Exception:  # noqa: BLE001 (it is gone anyway)
            pass

    def look(self):
        """(awake, app in front, (uptime before, after), input events)."""
        for _ in range(5):
            out = self.raw(LOOK)
            awake = re.search(r"mWakefulness=(\w+)", out)
            up, upto = re.search(r"^up=([0-9.]+)", out, re.M), re.search(r"^upto=([0-9.]+)", out, re.M)
            if not awake or not up or not upto or "RecentQueue" not in out:
                raise Refused("the TV's state cannot be read")
            if float(upto[1]) - float(up[1]) <= SLOW:
                break
            sleep(0.5)
        else:
            raise Slow("the TV answers too slowly to tell whether somebody is using it")
        front = re.search(r" ([A-Za-z0-9_.]+)/[A-Za-z0-9_.$]+", out)
        # only the first list: after an ANR the dump ends with an old copy of it
        queue = re.split(r"PendingEvent:|InboundQueue:|^--$", out.partition("RecentQueue:")[2], maxsplit=1, flags=re.M)[0]
        events = [[k, int(a)] for k, a in re.findall(r"^\s+(\w+Event)\b.*?age=(\d+)ms", queue, re.M)]
        self.pointing = re.search(r"^pointer=[0-9]", out, re.M) is not None  # its moves and clicks are no input events
        return awake[1], front[1] if front else None, (float(up[1]), float(upto[1])), events

    def inputs(self, up, events):
        """new_inputs() since the last check()."""
        s = self.state.data
        return new_inputs(s["events"], events, up[0] - s["up"][1], up[1] - s["up"][0])

    def check(self, keys=0):
        """Raises Takeover unless the TV is as the test left it, `keys` own
        key presses later."""
        s = self.state.data
        awake, front, up, events = self.look()
        if self.pointing:
            raise Takeover("somebody is pointing with the watch")
        if up[1] < s["up"][0]:
            raise Takeover("the TV was restarted")
        n = self.inputs(up, events)
        if n is None:
            raise Takeover("cannot tell whether somebody is using the remote")
        if n > 2 * keys:  # down and up
            raise Takeover("somebody is using the remote")
        if awake != "Awake" and s["awake"]:
            raise Takeover("somebody switched the TV off")
        # whenever it is on, also after a WAKEUP or SLEEP whose answer was lost
        if awake == "Awake" and front and front not in s["fronts"]:
            raise Takeover("another app was opened")
        self.state.save(up=up, events=events, pending=0, sleeping=False, starting=False, sent=False,
                        woken=bool(s.get("woken")) or awake == "Awake")

    def send(self, cmd, keys=0, timeout=10, **state):
        """One command; on disk before it goes out, until check() has seen
        its end."""
        self.state.save(pending=keys, sent=True, **state)
        return self.raw(cmd, timeout)

    def own(self):
        """check(), also when the last own command was cut off."""
        s = self.state.data
        if s.get("sent"):
            self.state.save(cut=True)
            self.landed()
            awake, _, up, events = self.look()
            if awake == "Awake" and not s.get("woken") and self.inputs(up, events) == 0:
                raise Takeover("somebody switched the TV on")  # the test's WAKEUP never arrived
        self.check(s.get("pending", 0))

    def landed(self):
        """After a broken connection: waits for the command that was under
        way, LATE seconds if nothing shows that it arrived. If keys came but
        the TV did not go to sleep, they were not the test's SLEEP."""
        s, end = self.state.data, monotonic() + LATE
        while True:
            awake, _, up, events = self.look()
            n = self.inputs(up, events)
            waiting = s.get("sleeping") and n and awake != "Asleep"
            if n is None or (s["pending"] and n >= 2 * s["pending"] and not waiting):
                return
            if s.get("starting") and s["app"] == t.NUVIO and self.player(t.NUVIO):
                return  # to be closed at once
            if monotonic() > end:
                if waiting:
                    raise Takeover("somebody is using the remote")
                return
            sleep(0.5)

    def sh(self, cmd, timeout=10):
        if "KEYCODE_DPAD_CENTER" in cmd or "KEYCODE_ENTER" in cmd:
            raise Reached
        cmd = cmd.removeprefix(t.GIVE_WAY)  # whoever points with the watch is using the TV: never end that
        if READS.fullmatch(cmd):
            nuvio = cmd.startswith("uiautomator") and self.state.data.get("app") == t.NUVIO
            if nuvio:
                self.no_film()
            out = self.raw(cmd, timeout)
            if nuvio:
                self.no_film()
            return out
        out = ""
        for part in cmd.split("; "):
            for one in self.allowed(part):
                keys = one.count("KEYCODE_")
                self.own()
                if self.raising and self.player(self.state.data["app"]):
                    raise Refused("the app came up again")
                starting = one.startswith("am start")
                out = self.send(one, keys, timeout, starting=starting)
                self.check(keys)
                if starting and self.state.data["app"] == t.NUVIO:
                    for _ in range(10):  # "reuse last link" plays at once
                        self.no_film()
                        sleep(0.5)
        return out

    def no_film(self):
        if self.player(t.NUVIO):
            raise Refused(f"Nuvio started a film by itself: one of {AUTOPLAY} is on; closed, its resume point may have changed")

    def allowed(self, cmd):
        """The command, split so that no part sends more than two keys (the
        TV remembers ten events); anything unexpected is refused."""
        if cmd.startswith("input keyevent "):
            keys = cmd.split()[2:]
            if keys and set(keys) <= KEYS:
                return ["input keyevent " + " ".join(keys[i:i + 2]) for i in range(0, len(keys), 2)]
        app = self.state.data.get("app")
        if app and cmd == f"am force-stop {app}":
            return [cmd]
        if app in STARTS and STARTS[app].fullmatch(cmd):
            if "watch?v=" in cmd:
                cmd += " --ez INCOGNITO_INTENT true"
            return [cmd]
        if re.fullmatch(r"cmd media_session volume --stream 3 --set [0-9]+", cmd):
            return [cmd]
        raise Refused("the live test does not send this command")

    def audio(self):
        """(volume index, muted). Unlike `volume --get` this shows the volume
        of a muted TV too."""
        out = self.raw(AUDIO)
        m, v = re.search(r"Muted: (true|false)", out), re.search(r"streamVolume:\s*(\d+)", out)
        if not m or not v:
            raise Refused("the volume cannot be read")
        return int(v[1]), m[1] == "true"

    def settled(self):
        """audio(), once it reads the same for 1.5 s."""
        same, last = 0, None
        for _ in range(60):
            now = self.audio()
            same, last = same + 1 if now == last else 0, now
            if same >= 5:
                return now
            sleep(0.3)
        raise Refused("the volume does not settle")

    def muted(self):
        return self.audio()[1]

    def screen(self):
        return t.Session.screen(type("S", (), {"tv": self})())

    def focused(self):
        """The app in front, also of a sleeping TV (look() has none then)."""
        m = re.search(r" ([A-Za-z0-9_.]+)/", self.raw("dumpsys activity activities | grep -m1 mFocusedApp="))
        return m[1] if m else None

    def player(self, app):
        """Has the app a film or video open (loading, paused, playing)?"""
        out = self.raw(f"dumpsys media_session | grep -A22 'package={app}' | grep -m1 'state=PlaybackState'")
        m = re.search(r"state=PlaybackState \{state=[A-Z_]*\(?([0-9]+)", out)
        return bool(m) and m[1] not in ("0", "1", "7")

    def mute(self, want):
        """The key toggles and the TV reports late: a value counts only once
        it has stood still for 1.5 s."""
        for _ in range(3):
            if self.settled()[1] is want:
                return
            self.sh("input keyevent KEYCODE_VOLUME_MUTE")


# ------------------------------------------------------ before and after
def home_package(tv):
    out = tv.raw("cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME | tail -1")
    return out.split("/")[0] if tv_control.COMPONENT.match(out) else None


def wake(tv, app):
    """Wakes the sleeping TV and notes its volume and mute."""
    awake, _, up, events = tv.look()
    if awake != "Asleep":
        raise Refused("the TV is in use")
    if any(tv.player(a) for a in (t.NUVIO, t.SMARTTUBE)):
        raise Refused("somebody has paused something in Nuvio or SmartTube")
    home = home_package(tv)
    if not home or tv.focused() != home:
        raise Refused("the TV was not switched off on its home screen; press Home on it and switch it off again")
    tv.send("input keyevent KEYCODE_WAKEUP", 1, up=up, events=events, awake=False, woken=False, fronts=[home, app], app=app,
            level=None, muted=None, opened=False, sound=None, starting=False, cut=False, heard=False)
    for _ in range(10):
        sleep(1)
        awake, front, _, _ = tv.look()
        if awake == "Awake" and front:
            break
    tv.check(1)
    if awake != "Awake" or not front:
        raise Refused("the TV does not wake up")
    tv.state.save(awake=True)
    # the soundbar reports its volume and mute up to 7 s late
    sleep(8)
    last = tv.settled()
    if last == (0, True):
        raise Refused("the TV is muted and shows no volume to put back")
    if last[0] > MAX_LEVEL:
        raise Refused(f"the TV's volume is {last[0]}; the test lowers at most {MAX_LEVEL} steps (two keys at a time) "
                      "and puts them back. Lower it first; no app was opened")
    tv.state.save(level=last[0], muted=last[1])


def to_level(tv, want):
    """set_level() gives up after 25 s, too early for many steps two keys at a
    time: again as long as it gets nearer than ever before. True: there;
    False: the volume does not follow; None: out of time."""
    best, idle, end = None, 0, monotonic() + LEVEL_LIMIT
    while idle < 2 and monotonic() < end:
        now = abs(tv.settled()[0] - want)
        if now == 0:
            return True
        idle = idle + 1 if best is not None and now >= best else 0
        best = now if best is None else min(best, now)
        tv_control.set_level(tv, want)
    return False if idle >= 2 else None


def silence(tv):
    if to_level(tv, 0) is None:
        raise Refused(f"the TV is too slow to lower volume {tv.state.data['level']} within {LEVEL_LIMIT} s; "
                      "lower it first; no app was opened")
    tv.mute(True)
    if tv.settled() != (0, True):
        raise Refused("the TV cannot be silenced (its volume or mute does not follow the keys); no app was opened")


def sound_back(tv, s):
    """Volume and mute as before; never turns up something that plays (`raising`:
    sh() looks at the player before every command)."""
    tv.raising = True
    try:
        to_level(tv, s["level"])
        tv.mute(s["muted"])
    finally:
        tv.raising = False
    return tv.settled() == (s["level"], s["muted"])


def put_back(tv, last):
    """One attempt; every step can be repeated. False: volume or mute are not
    as before (the TV is then switched off only in the last attempt)."""
    s = tv.state.data
    tv.own()
    tv.sh(f"rm -f {DUMP}")
    if s["opened"]:
        tv.sh(f"am force-stop {s['app']}")
        tv.sh("input keyevent KEYCODE_HOME")
        tv.state.save(opened=False)
    # only once: after SLEEP the TV always reads as muted
    if s["level"] is not None and s["sound"] is None:
        try:
            ok = sound_back(tv, s)
        except Refused:  # cannot be read or does not settle: sleep all the same
            ok = False
        if tv.player(s["app"]):  # it was closed above: it came up again
            tv.state.save(heard=True)
            ok = False
        if not ok and not last:
            tv.state.save(opened=True)  # close the app again
            return False
        tv.state.save(sound="back" if ok else "differs")
    awake, front, _, _ = tv.look()
    if awake == "Awake":
        if front == s["app"] and not last:  # it came up late
            tv.state.save(opened=True, sound=None, heard=True)
            return False
        tv.check()
        tv.send("input keyevent KEYCODE_SLEEP", 1, awake=False, sleeping=True)
        for _ in range(10):
            sleep(0.5)
            if tv.look()[0] == "Asleep":
                break
        else:
            tv.check(1)
            raise Refused("the TV does not go to sleep")
    return s["sound"] != "differs"


def watch(tv):
    """The end state once more, for a while: what the TV carried out late, or
    None. Nothing is sent but a closing of the test's own app."""
    s = tv.state.data
    end = monotonic() + (LATE if s.get("cut") else WATCH)
    while True:
        awake, _, up, events = tv.look()
        n = tv.inputs(up, events)
        if awake == "Asleep" and (tv.player(s["app"]) or tv.focused() == s["app"]):
            tv.state.save(heard=True)
            tv.send(f"am force-stop {s['app']}")
            return
        if awake != "Asleep" or n is None or n > 2 * s["pending"]:
            raise Takeover("the TV came on or got a key after everything was put back (somebody, or a very late command)")
        # measured: asleep the TV shows the volume it had, only "muted" is always true
        if s["sound"] == "back" and tv.audio()[0] != s["level"]:
            return "the volume changed again after it was put back"
        if monotonic() > end:
            return None
        sleep(1)


def restore(tv):
    """Puts everything back, over new connections if need be. Says what
    happened; the state file stays if there is something left to do."""
    tv.deadline, end = None, monotonic() + RESTORE_LIMIT
    while True:
        last = monotonic() > end
        try:
            ok = put_back(tv, last)
            if ok or last or tv.state.data["sound"]:
                wrong = [x for x in ("" if ok else "volume or mute differ from before", watch(tv)) if x]
                if tv.state.data.get("heard"):
                    wrong.append(HEARD)
                tv.state.forget()
                return "no: " + "; ".join(wrong) if wrong else "yes"
        except Takeover as e:
            s = dict(tv.state.data)
            tv.state.forget()  # nor later
            return f"hands off: {e}; {LEFT_BACK if s.get('sound') == 'back' else LEFT}" + (f"; {HEARD}" if s.get("heard") else "")
        except Exception as e:  # noqa: BLE001 (whatever it is, try again)
            if last:
                sound = "; volume or mute differ from before" if tv.state.data.get("sound") == "differs" else ""
                return (f"no: {type(e).__name__}: {e}{sound}; the TV may still be on, muted at volume 0, with the app running. "
                        "The next start, or `restore`, tries again")
        tv.close()
        sleep(2)


# ------------------------------------------------------------ the tests
def film_plan(cfg, title):
    request = [encode(title=title, kind="film", muted=True)]
    if not t.parse(request)["title"]:
        raise Refused("name a film")
    return t.plan(cfg, request)


def video_plan(cfg):
    p = t.plan(cfg, [encode(title=VIDEO[1], kind="video", muted=True)])
    if p["id"] != VIDEO[0]:
        raise Refused("the search does not find the test video; no other one is played")
    return p


def known_version(tv):
    m = re.search(r"versionName=(\S+)", tv.sh(f"dumpsys package {t.SMARTTUBE} | grep -m1 versionName"))
    if not m or m[1] not in INCOGNITO_KNOWN:
        raise Refused("this SmartTube version's incognito flag is not known to work (INCOGNITO_KNOWN)")


def film(tv, cfg, p):
    """tv_play's own way to the stream, stopped where it presses OK."""
    p["start"] = monotonic()
    try:
        shows = t.play_nuvio(t.Session(tv, cfg, p)) or "a film that Nuvio started by itself"
    except Reached:
        shows = None
        focus = [c for c in t.cards(tv.screen(), cfg.get("nuvioSources", [])) if c["focused"]]
        if len(focus) != 1 or not focus[0]["source"]:
            shows = "no stream of an allowed add-on in focus"
    return {"stream_in_focus": shows is None, "played": "not tested", **({"tv_shows": shows} if shows else {})}


def history(tv):
    """The titles on the first screen of SmartTube's history."""
    tv.sh(HISTORY)
    sleep(12)  # by then its update offer has come up: closed with BACK
    for _ in range(4):
        root = tv.screen()
        nodes = list(root.iter("node")) if root is not None else []
        if not any(n.get("text") == "Install update" for n in nodes):
            found = [n.get("text") for n in nodes if (n.get("resource-id") or "").endswith("title_text")]
            if found:
                return found
            sleep(2)
            continue
        tv.sh("input keyevent KEYCODE_BACK")
        sleep(2)
    raise Refused("SmartTube's history cannot be read; without it a trace would go unnoticed")


def video(tv, cfg, p):
    before = history(tv)
    if any(t.norm("Big Buck Bunny") in t.norm(x) for x in before):
        raise Refused("the test video is in the history already, so a new trace could not be told; not played")
    p["start"] = monotonic()
    try:
        result = t.play(tv, cfg, p)
    finally:
        tv.deadline = None
    return {"played": result["playing"], "history_unchanged": history(tv) == before,
            **({"tv_shows": result["tv_shows"]} if "tv_shows" in result else {})}


def encode(**request):
    return t.base64.b64encode(json.dumps(request).encode()).decode()


def run(tv, cfg, what, title):
    """The whole test; always ends with restore()."""
    result = {}
    try:
        if tv.state.load():
            result["left_from_last_time"] = restore(tv)
            if tv.state.data:
                raise Refused("the TV could not be put back after the last test")
        p = film_plan(cfg, title) if what == "film" else video_plan(cfg)
        if what == "video":
            known_version(tv)
        wake(tv, p["package"])
        silence(tv)
        tv.state.save(opened=True)
        result.update(film(tv, cfg, p) if what == "film" else video(tv, cfg, p))
    except Takeover as e:
        tv.state.forget()
        result["error"] = "stopped"
        result["restored"] = f"hands off: {e}; {LEFT}"
    except (Exception, Stopped) as e:  # noqa: BLE001 (the answer must say how the TV was left)
        if not isinstance(e, (Refused, Stopped, OSError)):
            traceback.print_exc()
        result["error"] = f"{type(e).__name__}: {e}"
    finally:
        for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT, signal.SIGALRM):
            signal.signal(s, signal.SIG_IGN)
        tv.close()  # a signal may have cut a command short
        if tv.state.data:
            result["restored"] = restore(tv)
    return result


# --------------------------------------------------------------- command
def stop(signum, _):
    raise Stopped(signal.Signals(signum).name)


def locked(cfg, wait):
    """The helper's lock, or Refused: a test must not start much later."""
    lock, end = open(cfg["lock"], "a"), monotonic() + wait  # noqa: SIM115 (held until the end)
    while True:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return lock
        except BlockingIOError:
            if monotonic() > end:
                lock.close()
                raise Refused("the TV is busy with another command") from None
            sleep(0.2)


def unit(cfg_path, args):
    """The test as a unit of its own: it outlives the ssh session, and
    systemd runs `restore` after it whatever ended it."""
    me = [sys.executable, "-B", os.path.abspath(__file__), os.path.abspath(cfg_path)]
    if not all(re.fullmatch(r"[\w./+-]+", x) for x in me):
        raise SystemExit("a path has a character that systemd would read differently in ExecStopPost")
    return ["systemd-run", f"--unit={UNIT}", "--collect", "--wait", "--pipe", "--expand-environment=no",
            "-p", "User=hass", "-p", "KillMode=mixed", "-p", "TimeoutStopSec=600", "-p", "RuntimeMaxSec=800",
            "-E", "TV_LIVE_TEST_UNIT=1", "-p", "ExecStopPost=" + " ".join([*me, "restore"]), *me, *args]


def good(result):
    return (result.get("restored") in (None, "yes") and result.get("left_from_last_time") in (None, "yes")
            and "error" not in result and result.get("stream_in_focus", True)
            and result.get("played", True) and result.get("history_unchanged", True))


def main(argv):
    what, rest = (argv + [None, None])[2], argv[3:]
    if what == "start":
        return subprocess.call(unit(argv[1], rest))
    if what == "film":
        if rest[:1] != ["--autoplay-off"]:
            print(json.dumps({"error": f"no film check: the test cannot read {AUTOPLAY}. With one of them on, a film starts by "
                                       "itself. Look on the TV that all three are off (the last two show only in Nuvio's Advanced mode, 'reuse "
                                       "binge group' only while 'prefer binge group' is on), then add --autoplay-off"}))
            return 1
        rest = rest[1:]
    if (what, len(rest)) not in (("film", 1), ("video", 0), ("restore", 0)):
        sys.exit(__doc__)
    with open(argv[1]) as f:
        cfg = json.load(f)
    tv = Hands(lambda: tv_control.TV(cfg), State(cfg["lock"] + ".live-test"))
    try:
        if what != "restore" and os.environ.get("TV_LIVE_TEST_UNIT") != "1":
            raise Refused("use `start`: only as a unit the TV is put back whatever happens")
        lock = locked(cfg, RESTORE_LOCK_WAIT if what == "restore" else LOCK_WAIT)
        try:
            if what == "restore":
                if not tv.state.load():
                    return 0
                result = {"restored": restore(tv)}
            else:
                for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT, signal.SIGALRM):
                    signal.signal(s, stop)
                signal.setitimer(signal.ITIMER_REAL, LIMIT)
                result = run(tv, cfg, what, rest[0] if rest else None)
        finally:
            tv.close()
            lock.close()
    except (Refused, Stopped) as e:
        result = {"error": str(e)}
    print(json.dumps(result))
    return 0 if good(result) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
