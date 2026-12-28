"""Unit tests of live_test.py against a fake TV that behaves like the real one:
an input-event list, a volume that reads 0 while muted, a mute that reads true
while asleep, lost connections, unreadable screens, and somebody at the remote."""

import json
import os
import signal
import subprocess
import sys
import textwrap
import types

import live_test as l
import pytest
import tv_play as t

HOMEPKG = "com.example.launcher"
CARD = ('<node text="" focusable="true" focused="{f}" package="com.nuvio.tv" bounds="[816,{y}][1776,{y2}]">'
        '<node text="{a}"/><node text="{a} release name ~20 Mbit/s"/><node text="{s}"/></node>')


START = (f"am start -S -n {t.NUVIO}/.MainActivity -a android.intent.action.VIEW -d nuvio://auth --es launchMode stream "
         "--es contentId tt0000001 --es contentType movie --es videoId tt0000001 --es name 'Long Voyage'")


class Clock:
    now = 1000.0

    def sleep(self, s):
        self.now += s
        if hook := getattr(self, "hook", None):
            hook()


class FakeTV:
    def __init__(self, clock, vol=4, muted=False, asleep=True):
        self.clock, self.vol, self.is_muted, self.asleep = clock, vol, muted, asleep
        self.front, self.version, self.streams = HOMEPKG, "32.97", ["Local torrent", "Webtor"]
        self.events, self.cmds, self.players = [["FocusEvent", 990.0], ["KeyEvent", 991.0], ["KeyEvent", 991.1]], [], {}
        self.at, self.videos, self.offer, self.leaks = 0, ["Clip A", "Clip B"], 0, False
        self.autoplay = self.dead = self.stuck = self.mute_dead = self.unreadable = self.plays_on = False
        self.lose_after, self.insomnia = [], False  # lost after the command took effect
        self.lose, self.boot, self.lag, self.connects = [], 0.0, 0, 0
        self.late, self.under_way, self.anr = [], [], ""  # lost, and carried out `delay` later
        self.delay, self.deaf, self.loud = 0.5, False, False
        self.step = 1
        self.read_time, self.key_time, self.slow = 0.05, 0.05, 0  # slow: seconds `dumpsys input` takes longer
        self.hooks = []  # (substring, action): runs after a command

    # -- what a person does
    def press(self, key):
        self.key(key)

    def connect(self):
        self.connects += 1
        if self.dead:
            raise RuntimeError("no route")
        lost = []

        def sh(cmd, timeout=10):  # a lost connection stays lost
            if lost:
                raise ConnectionError("lost")
            try:
                return self.sh(cmd, timeout)
            except ConnectionError:
                lost.append(1)
                raise
        return types.SimpleNamespace(sh=sh, dev=types.SimpleNamespace(close=lambda: None))

    def key(self, key):
        self.events += [["KeyEvent", self.clock.now], ["KeyEvent", self.clock.now]]
        self.events = self.events[-10:]
        if key == "WAKEUP":
            self.asleep = False
        elif key == "SLEEP":
            self.asleep = not self.insomnia
        elif key == "HOME":
            self.front = HOMEPKG
        elif key == "VOLUME_MUTE" and not self.mute_dead:
            self.is_muted, self.lag = not self.is_muted, 2
        elif key in ("VOLUME_UP", "VOLUME_DOWN"):
            self.is_muted = False
            if not self.stuck:
                self.vol = max(0, self.vol + (self.step if key == "VOLUME_UP" else -self.step))
        elif key == "DPAD_DOWN":
            self.at += 1
        elif key == "DPAD_UP":
            self.at -= 1
        elif key == "BACK":
            self.offer = max(0, self.offer - 1)

    def dump(self):
        body = ""
        if self.front == t.NUVIO:
            body = "".join(CARD.format(f=str(i == self.at).lower(), y=264 + 260 * i, y2=464 + 260 * i, a=f"R{i}", s=s)
                           for i, s in enumerate(self.streams))
        elif self.front == t.SMARTTUBE:
            body = '<node text="Install update"/>' if self.offer else "".join(
                f'<node text="{v}" resource-id="x:id/title_text"/>' for v in self.videos)
        return "" if self.unreadable else f"<?xml version='1.0' ?><hierarchy>{body}</hierarchy>"

    def deliver(self):
        for at, cmd in [x for x in self.under_way if x[0] <= self.clock.now]:
            self.under_way.remove((at, cmd))
            self.answer(cmd)

    def sh(self, cmd, timeout=10):
        self.deliver()
        self.cmds.append(cmd)
        self.clock.now += self.key_time if "keyevent" in cmd else self.read_time
        for sub in [x for x in self.late if x in cmd]:
            self.late.remove(sub)
            self.under_way.append((self.clock.now + self.delay, cmd))
            raise ConnectionError("lost")
        for i, sub in enumerate(self.lose):
            if sub in cmd:
                del self.lose[i]
                raise ConnectionError("lost")
        out = self.answer(cmd)
        for sub in [x for x in self.lose_after if x in cmd]:
            self.lose_after.remove(sub)
            raise ConnectionError("lost")
        for sub, act in list(self.hooks):
            if sub in cmd:
                self.hooks.remove((sub, act))
                act()
        return out

    pointer = False  # the watch's pointer runs

    def answer(self, cmd):
        if cmd == l.LOOK:
            top = "" if self.asleep else f"  topResumedActivity=ActivityRecord{{1 u0 {self.front}/.Main t1}}\n"
            up = self.clock.now - self.boot
            self.clock.now += self.slow() if callable(self.slow) else self.slow
            ev = "".join(f"    {k}, age={round((self.clock.now - at) * 1000)}ms\n" for k, at in self.events)
            return (f"mWakefulness={'Asleep' if self.asleep else 'Awake'}\n{top}pointer={'4711' if self.pointer else ''}\nup={up:.2f}\n"
                    f"  RecentQueue: length={len(self.events)}\n{ev}  PendingEvent: <none>\n{self.anr}upto={self.clock.now - self.boot:.2f}")
        if "mFocusedApp" in cmd:
            return f"  mFocusedApp=ActivityRecord{{1 u0 {self.front}/.Main t1}}"
        if cmd.startswith("dumpsys audio | grep -A") and self.deaf:
            return ""
        if cmd.startswith("dumpsys audio | grep -A"):
            shown = self.is_muted or self.asleep
            if self.lag > 0:
                self.lag, shown = self.lag - 1, not self.is_muted
            return f"- STREAM_MUSIC:\n   Muted: {str(shown).lower()}\n   streamVolume:{self.vol}"
        if "--get" in cmd:
            return f"volume is {0 if self.is_muted else self.vol} in range [0..100]"
        if "resolve-activity" in cmd:
            return HOMEPKG + "/.Main"
        if "versionName" in cmd:
            return "versionName=" + self.version
        if cmd.startswith("dumpsys package"):
            return "userId=10142"
        if "mWakefulness" in cmd:
            return "mWakefulness=" + ("Asleep" if self.asleep else "Awake")
        if "media_session |" in cmd:
            app = next(a for a in (t.NUVIO, t.SMARTTUBE) if a in cmd)
            if app not in self.players:
                return "0"
            return f"state=PlaybackState {{state={self.players[app]}, position=0\n1"
        if cmd.startswith("uiautomator"):
            return self.dump()
        if cmd.startswith("am force-stop "):
            app = cmd.split()[-1]
            if not self.plays_on:
                self.players.pop(app, None)
            if self.front == app:
                self.front = HOMEPKG
        if cmd.startswith("am start"):
            self.front, self.at = cmd.split("-n ")[1].split("/")[0], 0
            self.loud |= (self.vol, self.is_muted) != (0, True)
            if "watch?v=" in cmd:
                self.players[t.SMARTTUBE] = "PLAYING(3)"
                if self.leaks or "INCOGNITO_INTENT true" not in cmd:
                    self.videos.insert(0, "test video")
            elif self.autoplay:
                self.players[t.NUVIO] = "PAUSED(2)"
        for key in cmd.split("KEYCODE_")[1:]:
            self.key(key.strip())
        self.loud |= bool(self.players) and self.vol > 0 and not self.is_muted
        return ""

    def sent(self, since=0):
        return [c for c in self.cmds[since:] if c.startswith(("input", "am ", "cmd media_session volume --stream 3 --set"))]


@pytest.fixture
def clock(monkeypatch):
    c = Clock()
    ns = types.SimpleNamespace(sleep=c.sleep, monotonic=lambda: c.now)
    monkeypatch.setattr(l, "sleep", c.sleep)
    monkeypatch.setattr(l.os, "fsync", lambda fd: None)  # slow on a busy disk
    monkeypatch.setattr(l, "monotonic", ns.monotonic)
    monkeypatch.setattr(t, "sleep", c.sleep)
    monkeypatch.setattr(t, "monotonic", ns.monotonic)
    monkeypatch.setattr(l.tv_control, "time", ns)
    monkeypatch.setattr(t, "find_title", lambda title, kind: ({"id": "tt0000001", "name": title, "releaseInfo": "2000"}, "movie"))
    monkeypatch.setattr(t, "find_video", lambda q: {"id": l.VIDEO[0], "name": q})
    old = {s: signal.getsignal(s) for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT, signal.SIGALRM)}
    yield c
    signal.setitimer(signal.ITIMER_REAL, 0)
    for s, h in old.items():
        signal.signal(s, h)


@pytest.fixture
def cfg(tmp_path):
    return {"nuvioSources": ["Webtor"], "deny": [], "apps": {}, "lock": str(tmp_path / "lock")}


def go(tv, cfg, what="film", title="Long Voyage"):
    hands = l.Hands(tv.connect, l.State(cfg["lock"] + ".live-test"))
    return l.run(hands, cfg, what, title)


def left(cfg):
    return os.path.exists(cfg["lock"] + ".live-test")


def as_before(tv, vol=4, muted=False):
    return (tv.vol, tv.is_muted, tv.asleep, tv.front, tv.loud) == (vol, muted, True, HOMEPKG, False)


# ------------------------------------------------------------- the tests
def test_film_stops_with_the_right_stream_in_focus(clock, cfg):
    tv = FakeTV(clock)
    r = go(tv, cfg)
    assert r == {"stream_in_focus": True, "played": "not tested", "restored": "yes"} and l.good(r)
    assert tv.at == 1 and as_before(tv) and not left(cfg)  # the torrent add-on's card is above it
    assert not any("CENTER" in c or "ENTER" in c for c in tv.cmds)


@pytest.mark.parametrize("when", ["am start", "uiautomator", "KEYCODE_DPAD_DOWN"])
def test_somebody_pointing_keeps_the_tv(clock, cfg, when):
    tv = FakeTV(clock)
    since = []
    tv.hooks.append((when, lambda: (setattr(tv, "pointer", True), since.append(len(tv.cmds)))))
    try:
        r = go(tv, cfg)
        assert not l.good(r)
    except l.Takeover:
        pass
    assert since and not tv.asleep
    assert not any("SLEEP" in c or "HOME" in c or "force-stop" in c for c in tv.cmds[since[0]:])


def test_the_watch_pointer_is_never_ended(clock, cfg):
    tv = FakeTV(clock)
    go(tv, cfg)
    assert any("uiautomator" in c for c in tv.cmds)
    assert not any("pkill" in c or "tv-play.busy" in c for c in tv.cmds)


def test_no_allowed_stream_is_said(clock, cfg):
    tv = FakeTV(clock)
    tv.streams = ["Local torrent"]
    r = go(tv, cfg)
    assert r["stream_in_focus"] is False and not l.good(r) and as_before(tv)


def test_focus_that_moved_at_the_end_is_said(clock, cfg, monkeypatch):
    tv = FakeTV(clock)

    def play(s):
        s.tv.sh(START)
        raise l.Reached
    monkeypatch.setattr(t, "play_nuvio", play)  # focus still on the torrent add-on
    assert go(tv, cfg)["stream_in_focus"] is False


def test_video_plays_incognito_and_history_is_compared(clock, cfg):
    tv = FakeTV(clock)
    tv.offer = 1  # its update offer is closed with BACK
    r = go(tv, cfg, "video", None)
    assert r == {"played": True, "history_unchanged": True, "restored": "yes"} and l.good(r) and as_before(tv)
    start = [c for c in tv.cmds if "watch?v=" in c]
    assert len(start) == 1 and l.VIDEO[0] in start[0] and start[0].endswith("--ez INCOGNITO_INTENT true")
    assert tv.videos == ["Clip A", "Clip B"] and tv.players == {}


def test_a_video_that_got_into_the_history_is_said(clock, cfg):
    tv = FakeTV(clock)
    tv.leaks = True
    r = go(tv, cfg, "video", None)
    assert r["history_unchanged"] is False and not l.good(r) and as_before(tv)


def test_history_that_cannot_be_read_plays_nothing(clock, cfg):
    tv = FakeTV(clock)
    tv.unreadable = True
    r = go(tv, cfg, "video", None)
    assert "history cannot be read" in r["error"] and not any("watch?v=" in c for c in tv.cmds) and as_before(tv)


@pytest.mark.parametrize("version", ["99.1", "32.9", "32.990", "32.99-beta", ""])
def test_unknown_smarttube_version_plays_nothing(clock, cfg, version):
    tv = FakeTV(clock)
    tv.version = version
    r = go(tv, cfg, "video", None)
    assert "incognito-proof.sh" in r["error"] and tv.sent() == []
    if version:
        assert f"SmartTube {version} " in r["error"]


@pytest.mark.parametrize("version", ["32.97", "32.99"])
def test_proven_smarttube_versions_play(clock, cfg, version):
    tv = FakeTV(clock)
    tv.version = version
    assert l.good(go(tv, cfg, "video", None)) and tv.videos == ["Clip A", "Clip B"]


def test_only_the_fixed_video(clock, cfg, monkeypatch):
    monkeypatch.setattr(t, "find_video", lambda q: {"id": "xxxxxxxxxxx", "name": q})
    tv = FakeTV(clock)
    assert "test video" in go(tv, cfg, "video", None)["error"] and tv.cmds == []


@pytest.mark.parametrize("title", ["something", "", "irgendeinen Film"])
def test_a_film_must_be_named(clock, cfg, title):
    tv = FakeTV(clock)
    assert "name a film" in go(tv, cfg, title=title)["error"] and tv.cmds == []


# ------------------------------------------------- what may be sent at all
@pytest.mark.parametrize("cmd", [
    "input keyevent KEYCODE_DPAD_CENTER", "input keyevent --longpress KEYCODE_DPAD_CENTER", "input keyevent KEYCODE_ENTER",
    "input keyevent KEYCODE_DPAD_DOWN KEYCODE_DPAD_CENTER"])
def test_ok_is_never_pressed(clock, cfg, cmd):
    tv = FakeTV(clock)
    with pytest.raises(l.Reached):
        l.Hands(tv.connect, l.State("/nonexistent")).sh(cmd)
    assert tv.cmds == []


@pytest.mark.parametrize("cmd", [
    "input tap 1 1", "input text x", "input keyevent", "input keyevent KEYCODE_DPAD_RIGHT", "input keyevent --longpress KEYCODE_HOME",
    "pm clear com.nuvio.tv", "am force-stop com.netflix.ninja", "am start -n com.android.vending/.X",
    START + " && input keyevent 23", START + " | pm clear com.nuvio.tv", START.replace("Long", "$(pm)"),
    START.replace("contentType movie", "contentType series"), START.replace("nuvio://auth", "nuvio://series/tt1"),
    "am start -S -n com.nuvio.tv/.MainActivity", l.HISTORY, "rm -rf /sdcard", "reboot"])
def test_anything_unexpected_is_refused(clock, cfg, cmd):
    tv = FakeTV(clock)
    hands = l.Hands(tv.connect, l.State("/nonexistent"))
    hands.state.data = {"app": t.NUVIO}
    with pytest.raises(l.Refused):
        hands.sh(cmd)
    assert tv.cmds == []


# ------------------------------------------------- before: refusals, state
def test_a_tv_in_use_is_left_alone(clock, cfg):
    tv = FakeTV(clock, asleep=False)
    assert "in use" in go(tv, cfg)["error"] and tv.sent() == [] and not left(cfg)


@pytest.mark.parametrize("app", [t.NUVIO, t.SMARTTUBE])
def test_something_paused_is_left_alone(clock, cfg, app):
    tv = FakeTV(clock)
    tv.players[app] = "PAUSED(2)"
    assert "paused" in go(tv, cfg)["error"] and tv.sent() == []


@pytest.mark.parametrize("what", ["film", "video"])
@pytest.mark.parametrize("app", ["com.netflix.ninja", t.NUVIO, t.SMARTTUBE])
def test_a_tv_switched_off_in_an_app_is_not_touched(clock, cfg, app, what):
    tv = FakeTV(clock)
    tv.front = app
    r = go(tv, cfg, what)
    assert "home screen" in r["error"] and "restored" not in r and tv.sent() == [] and tv.asleep and tv.front == app


def test_a_tv_that_does_not_wake_up_is_said(clock, cfg):
    tv = FakeTV(clock)
    old = tv.key
    tv.key = lambda key: (old(key), setattr(tv, "asleep", True))
    r = go(tv, cfg)
    assert "does not wake up" in r["error"] and not any("VOLUME" in c for c in tv.cmds) and r["restored"] == "yes"


@pytest.mark.parametrize("vol,muted", [(4, True), (0, False), (23, False), (23, True)])
def test_volume_and_mute_come_back_exactly(clock, cfg, vol, muted):
    tv = FakeTV(clock, vol, muted)
    r = go(tv, cfg)
    assert r["stream_in_focus"] and r["restored"] == "yes" and as_before(tv, vol, muted)


def test_a_late_soundbar_is_waited_for(clock, cfg):
    tv = FakeTV(clock, vol=0)
    woke = []

    def late():
        if not tv.asleep:
            woke.append(clock.now)
        if woke and clock.now - woke[0] > 9 and len(woke) < 999:
            tv.vol = 4
            woke.extend([0] * 999)
    clock.hook = late
    assert go(tv, cfg)["restored"] == "yes" and tv.vol == 4


def test_a_volume_that_never_settles_is_refused(clock, cfg):
    tv = FakeTV(clock)

    def wobble():
        if not tv.asleep and not any("--set" in c for c in tv.cmds):
            tv.vol = 4 + int(clock.now) % 2
    clock.hook = wobble
    assert "settle" in go(tv, cfg)["error"] and not any("am start" in c for c in tv.cmds)


def test_muted_without_a_volume_is_refused(clock, cfg):
    tv = FakeTV(clock, vol=0, muted=True)
    assert "no volume to put back" in go(tv, cfg)["error"] and as_before(tv, 0, True)


@pytest.mark.parametrize("fault", ["stuck", "mute_dead"])
def test_no_app_opens_with_sound(clock, cfg, fault):
    tv = FakeTV(clock)
    setattr(tv, fault, True)
    r = go(tv, cfg)
    assert "silenced" in r["error"] and not any("am start" in c for c in tv.cmds) and tv.asleep


def test_a_mute_that_does_not_last_opens_nothing(clock, cfg):
    tv = FakeTV(clock)

    pressed = []

    def undo():
        if tv.is_muted and not pressed:
            pressed.append(clock.now)
        if pressed and tv.is_muted and clock.now - pressed[-1] > 1:
            tv.is_muted = False
            pressed.clear()
    clock.hook = undo
    assert "silenced" in go(tv, cfg)["error"] and not any("am start" in c for c in tv.cmds)


def test_nuvio_starting_a_film_by_itself_is_stopped_at_once(clock, cfg):
    tv = FakeTV(clock)
    tv.autoplay = True
    r = go(tv, cfg)
    assert "by itself" in r["error"] and tv.players == {} and as_before(tv)
    start = next(i for i, c in enumerate(tv.cmds) if "am start" in c)
    assert not any("uiautomator" in c for c in tv.cmds[start:])  # not even one more screen read


# ------------------------------------------------------ somebody at the TV
def test_new_inputs():
    old = [["FocusEvent", 9000], ["KeyEvent", 5000], ["KeyEvent", 4900]]
    aged = [[k, a + 3000] for k, a in old]
    assert l.new_inputs(old, aged, 3) == 0
    assert l.new_inputs(old, aged[1:] + [["FocusEvent", 500], ["KeyEvent", 200], ["KeyEvent", 100]], 3) == 2
    assert l.new_inputs(old, aged + [["MotionEvent", 10]], 3) == 1
    assert l.new_inputs(old, [["KeyEvent", 10 * i] for i in range(10, 0, -1)], 3) is None  # all pushed out
    assert l.new_inputs(old, [], 3) is None
    assert l.new_inputs([], [["KeyEvent", 5]], 3) == 1 and l.new_inputs([], [], 3) == 0
    # the same rhythm a little later is not the old key
    assert l.new_inputs([["KeyEvent", 100], ["KeyEvent", 50]], [["KeyEvent", 100], ["KeyEvent", 50]], 5) is None


PERSON = {
    "a key": lambda tv: tv.press("DPAD_LEFT"),
    "many keys": lambda tv: [tv.press("DPAD_LEFT") for _ in range(9)],
    "the pointer": lambda tv: tv.events.append(["MotionEvent", tv.clock.now]),
    "another app": lambda tv: setattr(tv, "front", "com.netflix.ninja"),
    "power off": lambda tv: setattr(tv, "asleep", True),
    "a restart": lambda tv: (setattr(tv, "boot", tv.clock.now), setattr(tv, "events", [])),
}


@pytest.mark.parametrize("when", ["KEYCODE_VOLUME_MUTE", "am start", "uiautomator", "KEYCODE_DPAD_DOWN", "KEYCODE_HOME"])
@pytest.mark.parametrize("what", list(PERSON))
def test_hands_off_as_soon_as_somebody_uses_the_tv(clock, cfg, what, when):
    tv = FakeTV(clock)
    at = []
    tv.hooks.append((when, lambda: (PERSON[what](tv), at.append(len(tv.cmds)))))
    r = go(tv, cfg)
    assert at and r["restored"].startswith("hands off") and not l.good(r)
    assert tv.sent(at[0]) == []  # no key, no closing, no switching off
    assert not left(cfg)  # nor by a later restore


def test_a_restart_alone_is_noticed(clock, cfg):
    tv = FakeTV(clock)
    tv.events, tv.boot = [], clock.now - 5
    hands = l.Hands(tv.connect, l.State(cfg["lock"] + ".live-test"))
    hands.state.data = {"up": [500.0, 500.0], "events": [], "awake": False, "fronts": []}
    with pytest.raises(l.Takeover, match="restarted"):
        hands.check()


def test_somebody_just_before_the_switch_off(clock, cfg):
    tv, at = FakeTV(clock), []

    def act():  # everything is back and only being read once more
        if not at and tv.vol == 4 and not tv.is_muted and any("KEYCODE_HOME" in c for c in tv.cmds):
            tv.press("DPAD_LEFT")
            at.append(len(tv.cmds))
    clock.hook = act
    r = go(tv, cfg)
    assert at and r["restored"].startswith("hands off") and tv.sent(at[0]) == [] and not tv.asleep


def test_hands_stay_off_when_the_other_app_is_closed_again(clock, cfg):
    tv, at = FakeTV(clock), []

    def start():
        tv.front = "com.netflix.ninja"
        at.append(len(tv.cmds))
        old = tv.connect

        def connect():
            tv.front = HOMEPKG
            return old()
        tv.connect = connect
    tv.hooks.append(("am start", start))
    hands = l.Hands(lambda: tv.connect(), l.State(cfg["lock"] + ".live-test"))
    r = l.run(hands, cfg, "film", "Long Voyage")
    assert "hands off" in r["restored"] and tv.sent(at[0]) == []


def test_somebody_during_the_video(clock, cfg):
    tv = FakeTV(clock)
    at = []
    tv.hooks.append(("watch?v=", lambda: (tv.press("DPAD_LEFT"), at.append(len(tv.cmds)))))
    r = go(tv, cfg, "video", None)
    assert "hands off" in r["restored"] and tv.sent(at[0]) == [] and tv.players


# ------------------------------------------------------ connection, signals
@pytest.mark.parametrize("where", ["am start", "KEYCODE_VOLUME_MUTE", "uiautomator", "am force-stop", "KEYCODE_HOME", "KEYCODE_SLEEP",
                                   "KEYCODE_VOLUME_UP", "rm -f"])
def test_a_lost_connection_is_restored_over_a_new_one(clock, cfg, where):
    tv = FakeTV(clock)
    tv.lose = [where]
    r = go(tv, cfg)
    assert tv.connects > 1 and as_before(tv) and not left(cfg) and r.get("restored", "yes") == "yes"


@pytest.mark.parametrize("where", ["KEYCODE_WAKEUP", "KEYCODE_VOLUME_MUTE", "KEYCODE_VOLUME_DOWN", "KEYCODE_HOME", "KEYCODE_SLEEP"])
def test_an_own_key_before_the_loss_is_not_somebody_else(clock, cfg, where):
    tv = FakeTV(clock)
    tv.lose_after = [where]
    assert go(tv, cfg)["restored"] == "yes" and as_before(tv) and not left(cfg)
    if where == "KEYCODE_SLEEP":  # a sleeping TV reads as muted: no mute key into it
        assert "SLEEP" in tv.sent()[-1]


def test_the_state_is_on_disk_before_the_tv_is_touched(clock, cfg):
    tv, seen = FakeTV(clock), []
    tv.hooks.append(("KEYCODE_WAKEUP", lambda: seen.append(left(cfg))))
    go(tv, cfg)
    assert seen == [True]


def test_no_command_after_the_deadline_but_the_restore(clock, cfg):
    tv = FakeTV(clock)
    hands = l.Hands(tv.connect, l.State(cfg["lock"] + ".live-test"))
    hands.deadline = clock.now - 1
    with pytest.raises(TimeoutError):
        hands.raw(l.LOOK)
    assert tv.cmds == []
    hands.deadline = None
    l.wake(hands, t.NUVIO)
    hands.deadline = clock.now - 1
    assert l.restore(hands) == "yes" and as_before(tv)


def test_history_is_read_after_plays_deadline(clock, cfg, monkeypatch):
    def play(tv, cfg, p):
        tv.deadline = clock.now + 1
        clock.sleep(2)
        return {"playing": True}
    monkeypatch.setattr(t, "play", play)
    assert go(FakeTV(clock), cfg, "video", None) == {"played": True, "history_unchanged": True, "restored": "yes"}


def test_a_tv_that_stays_awake_is_said(clock, cfg):
    tv = FakeTV(clock)
    tv.insomnia = True
    r = go(tv, cfg)
    assert r["restored"].startswith("no") and "sleep" in r["restored"] and left(cfg)
    r = go(tv, cfg)
    assert "after the last test" in r["error"] and not l.good(r)


def test_a_connection_lost_before_the_wake_touches_nothing(clock, cfg):
    tv = FakeTV(clock)
    tv.lose = ["resolve-activity"]
    r = go(tv, cfg)
    assert "ConnectionError" in r["error"] and tv.sent() == [] and as_before(tv) and not left(cfg)


def test_the_command_after_a_loss_connects_anew(clock, cfg):
    tv = FakeTV(clock)
    tv.lose = ["dumpsys power"]
    hands = l.Hands(tv.connect, l.State(cfg["lock"] + ".live-test"))
    with pytest.raises(ConnectionError):
        hands.look()
    assert hands.look()[0] == "Asleep" and tv.connects == 2


def test_a_connection_cut_by_a_signal_is_not_used_again(clock, cfg):
    tv = FakeTV(clock)

    def cut():
        raise l.Stopped("SIGTERM")
    tv.hooks.append(("am start", cut))
    r = go(tv, cfg)
    assert "SIGTERM" in r["error"] and r["restored"] == "yes" and tv.connects == 2 and as_before(tv)


def test_a_tv_out_of_reach_keeps_the_state_for_later(clock, cfg):
    tv = FakeTV(clock)
    tv.hooks.append(("am start", lambda: (setattr(tv, "dead", True), tv.lose.extend([""] * 1))))
    r = go(tv, cfg)
    assert r["restored"].startswith("no") and left(cfg) and not l.good(r)
    tv.dead = False
    hands = l.Hands(tv.connect, l.State(cfg["lock"] + ".live-test"))
    assert hands.state.load() and l.restore(hands) == "yes" and as_before(tv) and not left(cfg)


def test_the_next_run_first_puts_back_what_the_last_left(clock, cfg):
    tv = FakeTV(clock)
    tv.hooks.append(("am start", lambda: (setattr(tv, "dead", True), tv.lose.append(""))))
    go(tv, cfg)
    tv.dead = False
    r = go(tv, cfg)
    assert r["left_from_last_time"] == "yes" and r["stream_in_focus"] and as_before(tv)


def test_a_sound_that_cannot_be_put_back_is_said(clock, cfg):
    tv = FakeTV(clock)
    tv.hooks.append(("KEYCODE_HOME", lambda: setattr(tv, "stuck", True)))
    old = tv.answer
    tv.answer = lambda cmd: "" if "--set" in cmd else old(cmd)
    r = go(tv, cfg)
    assert r["restored"].startswith("no") and tv.asleep and not l.good(r)


def test_volume_stays_down_while_something_plays(clock, cfg):
    tv = FakeTV(clock)
    tv.plays_on = True  # cannot be stopped
    r = go(tv, cfg, "video", None)
    assert tv.vol == 0 and tv.asleep and r["restored"].startswith("no")


def test_the_screen_dump_is_removed(clock, cfg):
    tv = FakeTV(clock)
    tv.lose = ["uiautomator"]
    go(tv, cfg)
    assert "rm -f " + l.DUMP in tv.cmds


CHILD = '''
import json, os, signal, sys
sys.path.insert(0, {src!r})
import live_test as l, test_live_test as x, tv_play as t, types
clock = x.Clock()
l.sleep = t.sleep = clock.sleep
l.monotonic = t.monotonic = lambda: clock.now
l.tv_control.time = types.SimpleNamespace(sleep=clock.sleep, monotonic=lambda: clock.now)
t.find_title = lambda title, kind: ({{"id": "tt0000001", "name": title, "releaseInfo": "2000"}}, "movie")
tv = x.FakeTV(clock)
def ended():
    print(json.dumps([tv.vol, tv.is_muted, tv.asleep]), flush=True)
real = l.restore
def restore(h):
    os.kill(os.getpid(), signal.SIGTERM)  # a second one must not cut the restore short
    r = real(h); ended(); return r
l.restore = restore
tv.hooks.append(("am start", lambda: {act}))
l.tv_control.TV = lambda cfg: tv.connect()
sys.exit(l.main(["x", {cfg!r}, "film", "--autoplay-off", "Long Voyage"]))
'''


def child(tmp_path, cfg, act):
    path, conf = tmp_path / "child.py", tmp_path / "cfg.json"
    conf.write_text(json.dumps(cfg))
    path.write_text(textwrap.dedent(CHILD).format(src=os.path.dirname(os.path.abspath(l.__file__)), cfg=str(conf), act=act))
    return subprocess.run([sys.executable, "-B", str(path)], capture_output=True, text=True, timeout=60,
                          env={**os.environ, "TV_LIVE_TEST_UNIT": "1"})


@pytest.mark.parametrize("sig", ["SIGTERM", "SIGHUP", "SIGINT", "SIGALRM"])
def test_a_signal_puts_everything_back(tmp_path, cfg, sig):
    r = child(tmp_path, cfg, f"os.kill(os.getpid(), signal.{sig})")
    lines = r.stdout.splitlines()
    assert json.loads(lines[0]) == [4, False, True], r.stderr
    assert sig in json.loads(lines[1])["error"] and r.returncode == 1 and not left(cfg)


def test_kill_9_leaves_the_state_for_exec_stop_post(tmp_path, cfg):
    r = child(tmp_path, cfg, "os.kill(os.getpid(), signal.SIGKILL)")
    assert r.returncode == -signal.SIGKILL
    s = json.loads(open(cfg["lock"] + ".live-test").read())
    assert (s["level"], s["muted"], s["opened"]) == (4, False, True) and os.stat(cfg["lock"] + ".live-test").st_mode & 0o77 == 0


def test_an_unexpected_error_puts_everything_back(clock, cfg, monkeypatch):
    tv = FakeTV(clock)

    def broken(s):
        s.tv.sh(START)
        raise KeyError("bug")
    monkeypatch.setattr(t, "play_nuvio", broken)
    r = go(tv, cfg)
    assert "KeyError" in r["error"] and r["restored"] == "yes" and not l.good(r) and as_before(tv) and not left(cfg)


# --------------------------------------------------------------- main()
def command(monkeypatch, tmp_path, cfg, tv, *args, unit="1"):
    conf = tmp_path / "cfg.json"
    conf.write_text(json.dumps(cfg))
    monkeypatch.setattr(l.tv_control, "TV", lambda c: tv.connect())
    monkeypatch.setenv("TV_LIVE_TEST_UNIT", unit)
    return l.main(["live_test.py", str(conf), *args])


def test_main(clock, cfg, monkeypatch, tmp_path, capsys):
    tv = FakeTV(clock)
    assert command(monkeypatch, tmp_path, cfg, tv, "film", "--autoplay-off", "Long Voyage") == 0
    assert json.loads(capsys.readouterr().out)["restored"] == "yes" and as_before(tv)
    assert signal.getitimer(signal.ITIMER_REAL)[0] > 0 or signal.getsignal(signal.SIGALRM) == signal.SIG_IGN
    tv.streams = []
    assert command(monkeypatch, tmp_path, cfg, tv, "film", "--autoplay-off", "Long Voyage") == 1


def test_main_has_a_time_limit(clock, cfg, monkeypatch, tmp_path):
    seen = []
    monkeypatch.setattr(l, "run", lambda *a: seen.append(signal.getitimer(signal.ITIMER_REAL)[0]) or {})
    command(monkeypatch, tmp_path, cfg, FakeTV(clock), "video")
    assert 0 < seen[0] <= l.LIMIT


def test_main_runs_only_as_a_unit(clock, cfg, monkeypatch, tmp_path, capsys):
    tv = FakeTV(clock)
    assert command(monkeypatch, tmp_path, cfg, tv, "film", "--autoplay-off", "Long Voyage", unit="") == 1
    assert "start" in capsys.readouterr().out and tv.cmds == []


def test_main_does_not_wait_long_for_the_lock(clock, cfg, monkeypatch, tmp_path, capsys):
    tv, begin = FakeTV(clock), clock.now
    with open(cfg["lock"], "a") as held:
        l.fcntl.flock(held, l.fcntl.LOCK_EX)
        assert command(monkeypatch, tmp_path, cfg, tv, "film", "--autoplay-off", "Long Voyage") == 1
    assert "busy" in capsys.readouterr().out and tv.cmds == [] and clock.now - begin <= l.LOCK_WAIT + 1


def test_main_restore(clock, cfg, monkeypatch, tmp_path, capsys):
    tv = FakeTV(clock)
    assert command(monkeypatch, tmp_path, cfg, tv, "restore", unit="") == 0 and tv.cmds == [] and capsys.readouterr().out == ""
    tv.hooks.append(("am start", lambda: (setattr(tv, "dead", True), tv.lose.append(""))))
    go(tv, cfg)
    tv.dead = False
    assert command(monkeypatch, tmp_path, cfg, tv, "restore", unit="") == 0 and as_before(tv)


def test_the_unit_restores_whatever_ends_it():
    c = l.unit("cfg.json", ["film", "Long $HOME Voyage"])
    post = next(x for x in c if x.startswith("ExecStopPost="))
    assert post.endswith("cfg.json restore") and "User=hass" in c and "TV_LIVE_TEST_UNIT=1" in c
    assert c[-2:] == ["film", "Long $HOME Voyage"] and "--expand-environment=no" in c


def test_paths_systemd_would_misread_are_refused():
    for path in ("/tmp/my dir/c.json", "/tmp/50%/c.json", "/tmp/$x/c.json"):
        with pytest.raises(SystemExit):
            l.unit(path, ["video"])


# ------------------------------------------------ late keys, odd input lists
@pytest.mark.parametrize("key", ["WAKEUP", "VOLUME_DOWN", "VOLUME_MUTE", "HOME", "VOLUME_UP", "SLEEP"])
def test_an_own_key_that_lands_late_is_not_somebody_else(clock, cfg, key):
    tv = FakeTV(clock)
    tv.late = ["KEYCODE_" + key]
    r = go(tv, cfg)
    clock.now += 60
    tv.deliver()
    assert tv.late == [] and r["restored"] == "yes" and as_before(tv) and not left(cfg)


@pytest.mark.parametrize("delay", [0.3, 4.5, 8, 25])
@pytest.mark.parametrize("what,cmd", [("film", "nuvio://auth"), ("video", "watch?v="), ("video", "zylon")])
def test_an_app_that_starts_late_is_closed_before_the_sound_is_back(clock, cfg, what, cmd, delay):
    tv = FakeTV(clock)
    tv.late, tv.delay = [cmd], delay
    r = go(tv, cfg, what)
    clock.now += 60
    tv.deliver()
    assert tv.late == [] and r["restored"] == "yes" and tv.players == {} and as_before(tv) and not left(cfg)


@pytest.mark.parametrize("before", ["KEYCODE_VOLUME_UP", "KEYCODE_VOLUME_MUTE"])
def test_an_app_that_comes_up_during_the_restore_is_closed_again(clock, cfg, before):
    tv = FakeTV(clock)

    def up():  # later than LATE
        tv.front, tv.players[t.SMARTTUBE] = t.SMARTTUBE, "PLAYING(3)"
    tv.hooks.append(("KEYCODE_HOME", lambda: tv.hooks.append((before, up))))
    r = go(tv, cfg, "video", None)
    assert "may have been heard" in r["restored"] and not l.good(r)
    assert tv.players == {} and (tv.vol, tv.is_muted, tv.asleep, tv.front) == (4, False, True, HOMEPKG)
    assert "SLEEP" in tv.sent()[-1]  # closed before the TV is switched off, not after


def test_an_app_without_a_player_that_comes_up_during_the_restore_is_closed(clock, cfg):
    tv = FakeTV(clock)
    tv.hooks.append(("KEYCODE_HOME", lambda: tv.hooks.append(("KEYCODE_VOLUME_UP", lambda: setattr(tv, "front", t.NUVIO)))))
    r = go(tv, cfg)
    assert "came up again" in r["restored"] and not l.good(r) and as_before(tv)
    assert "SLEEP" in tv.sent()[-1]  # closed before the TV is switched off, not after


def test_a_player_behind_another_screen_is_closed_too(clock, cfg):
    tv = FakeTV(clock)
    tv.hooks.append(("KEYCODE_HOME", lambda: tv.hooks.append(
        ("KEYCODE_VOLUME_UP", lambda: tv.players.update({t.SMARTTUBE: "PLAYING(3)"})))))
    assert "came up again" in go(tv, cfg, "video", None)["restored"] and tv.players == {} and tv.asleep


def test_somebody_right_after_the_wake_is_noticed_before_anything_else(clock, cfg):
    tv = FakeTV(clock)
    tv.hooks.append(("KEYCODE_WAKEUP", lambda: tv.press("DPAD_LEFT")))
    r = go(tv, cfg)
    assert r["restored"].startswith("hands off") and tv.sent() == ["input keyevent KEYCODE_WAKEUP"]
    assert not any("dumpsys audio" in c for c in tv.cmds)


def test_a_lost_mute_key_during_the_playback_is_not_somebody_else(clock, cfg, monkeypatch):
    def play(tv, cfg, p):
        fake.is_muted = False  # undone by the soundbar
        try:
            tv.sh("input keyevent KEYCODE_VOLUME_MUTE")
        except OSError:
            pass
        return {"playing": True}
    monkeypatch.setattr(t, "play", play)
    for lost in ("lose_after", "late"):
        tv = fake = FakeTV(clock)
        tv.hooks.append(("zylon", lambda tv=tv, lost=lost: getattr(tv, lost).append("KEYCODE_VOLUME_MUTE")))
        r = go(tv, cfg, "video", None)
        assert r["played"] and r["restored"] == "yes" and as_before(tv)


@pytest.mark.parametrize("fault", ["unreadable", "restless"])
def test_a_volume_nobody_can_read_does_not_keep_the_tv_on(clock, cfg, fault):
    tv = FakeTV(clock)

    def begin():
        if fault == "unreadable":
            tv.deaf = True
        else:
            clock.hook = lambda: setattr(tv, "vol", int(clock.now * 3) % 3)
    tv.hooks.append(("KEYCODE_HOME", begin))
    r = go(tv, cfg)
    assert r["restored"].startswith("no: volume or mute") and tv.asleep and not l.good(r)


def test_new_inputs_with_little_left_of_the_old_list():
    focus = [["FocusEvent", 100 - i] for i in range(8)]
    pair = [["KeyEvent", 100]] * 2
    assert l.new_inputs(pair, [["KeyEvent", 3100]] * 2 + focus, 3) == 0
    assert l.new_inputs(pair, [["KeyEvent", 2600]] * 2 + focus, 3) is None  # a person, half a second later
    assert l.new_inputs(pair, [["KeyEvent", 2900]] * 2 + focus, 3) is None
    assert l.new_inputs([["FocusEvent", 100]], [["FocusEvent", 2500 - i] for i in range(10)], 3) is None
    assert l.new_inputs([["FocusEvent", 900]] + pair, [["FocusEvent", 3500]] + [["KeyEvent", 3100]] * 2, 3) is None  # other gaps
    # how long the reading took counts, not a guess
    slow = [["FocusEvent", 4200]] + [["KeyEvent", 3400]] * 2
    assert l.new_inputs([["FocusEvent", 900]] + pair, slow, 3, 3.4) == 0
    assert l.new_inputs([["FocusEvent", 900]] + pair, slow, 3, 3.1) is None


def test_a_persons_key_is_not_taken_for_a_lost_sleep(clock, cfg):
    tv, at = FakeTV(clock), []
    real = tv.sh

    def sh(cmd, timeout=10):
        if "KEYCODE_SLEEP" in cmd and not at:
            tv.press("DPAD_LEFT")
            at.append(len(tv.cmds))
            raise ConnectionError("lost")
        return real(cmd, timeout)
    tv.sh = sh
    r = go(tv, cfg)
    assert r["restored"].startswith("hands off") and tv.sent(at[0]) == [] and not tv.asleep


def test_a_wrong_volume_is_never_reported_as_back(clock, cfg):
    tv = FakeTV(clock)
    tv.insomnia = True
    tv.hooks.append(("KEYCODE_HOME", lambda: setattr(tv, "stuck", True)))
    r = go(tv, cfg)
    assert "sleep" in r["restored"] and "volume or mute differ" in r["restored"] and "may still be on" in r["restored"] and left(cfg)
    tv.insomnia = False
    hands = l.Hands(tv.connect, l.State(cfg["lock"] + ".live-test"))
    assert hands.state.load() and l.restore(hands).startswith("no: volume or mute") and tv.asleep and tv.vol != 4


def test_a_volume_that_comes_back_only_later_is_tried_again(clock, cfg):
    tv = FakeTV(clock)
    tv.hooks.append(("KEYCODE_HOME", lambda: (setattr(tv, "stuck", True), stuck.append(clock.now))))
    stuck = []

    def loosen():
        if stuck and clock.now - stuck[0] > 20:
            tv.stuck = False
    clock.hook = loosen
    assert go(tv, cfg)["restored"] == "yes" and stuck and as_before(tv)


def test_adb_errors_of_any_kind_are_a_lost_connection(clock, cfg):
    tv = FakeTV(clock)
    tv.dead = True  # connect() raises a RuntimeError
    with pytest.raises(ConnectionError):
        l.Hands(tv.connect, l.State(cfg["lock"] + ".live-test")).look()


def test_new_inputs_of_two_alike_takes_the_later():
    focus = [["FocusEvent", 100 - i] for i in range(8)]
    assert l.new_inputs([["FocusEvent", 6000 - i] for i in range(8)] + [["KeyEvent", 5000]] * 2,
                        [["KeyEvent", 8000]] * 2 + focus, 3) == 0


def test_a_burst_of_focus_events_is_nobody(clock, cfg):
    tv = FakeTV(clock)

    def burst():
        tv.events = (tv.events + [["FocusEvent", clock.now]] * 6)[-10:]
    tv.hooks.append(("am start", burst))
    r = go(tv, cfg)
    assert r["stream_in_focus"] and r["restored"] == "yes" and as_before(tv)


def test_the_old_list_after_an_anr_is_not_read(clock, cfg):
    tv = FakeTV(clock)
    tv.anr = "--\n  RecentQueue: length=2\n    KeyEvent, age=70ms\n    KeyEvent, age=70ms\n"
    assert go(tv, cfg)["restored"] == "yes" and as_before(tv)


# ------------------------------------------------------- reads, auto-play
@pytest.mark.parametrize("cmd", [
    "dumpsys power; input keyevent KEYCODE_HOME", "dumpsys power | grep -m1 x; pm clear x", "dumpsys battery reset",
    "dumpsys audio | sh", "dumpsys power | grep $(pm)", "dumpsys power | grep x > /sdcard/y",
    "rm -f /sdcard/tv-play.xml /sdcard/x", "cat /sdcard/x"])
def test_a_read_followed_by_something_else_is_refused(clock, cfg, cmd):
    tv = FakeTV(clock)
    hands = l.Hands(tv.connect, l.State(cfg["lock"] + ".live-test"))
    hands.state.data = {"app": t.NUVIO, "up": [0.0, 0.0], "events": [], "awake": False, "fronts": []}
    with pytest.raises(l.Refused):
        hands.sh(cmd)
    assert tv.cmds == []


def test_ok_behind_a_read_is_not_pressed(clock, cfg):
    tv = FakeTV(clock)
    with pytest.raises(l.Reached):
        l.Hands(tv.connect, l.State("/nonexistent")).sh("dumpsys power; input keyevent KEYCODE_DPAD_CENTER")
    assert tv.cmds == []


def test_a_film_that_starts_during_a_screen_read_is_closed_next(clock, cfg):
    tv, at = FakeTV(clock), []
    tv.hooks.append(("uiautomator", lambda: (tv.players.update({t.NUVIO: "PLAYING(3)"}), at.append(len(tv.cmds)))))
    r = go(tv, cfg)
    assert "by itself" in r["error"] and tv.sent(at[0])[0] == f"am force-stop {t.NUVIO}" and as_before(tv)


def test_the_test_video_in_the_history_plays_nothing(clock, cfg):
    tv = FakeTV(clock)
    tv.videos = [l.VIDEO[1], "Clip B"]
    r = go(tv, cfg, "video", None)
    assert "already" in r["error"] and not any("watch?v=" in c for c in tv.cmds) and as_before(tv)


def test_a_failed_earlier_restore_is_no_success():
    assert not l.good({"stream_in_focus": True, "restored": "yes", "left_from_last_time": "no: volume or mute differ from before"})
    assert l.good({"stream_in_focus": True, "restored": "yes", "left_from_last_time": "yes"})


def test_restore_waits_longer_for_the_lock(clock, cfg, monkeypatch, tmp_path):
    tv, begin = FakeTV(clock), clock.now
    with open(cfg["lock"], "a") as held:
        l.fcntl.flock(held, l.fcntl.LOCK_EX)
        assert command(monkeypatch, tmp_path, cfg, tv, "restore", unit="") == 1
    assert 85 < clock.now - begin < 95 and "TimeoutStopSec=600" in l.unit("cfg.json", [])


# ------------------------------------------------ late commands, end state
@pytest.mark.parametrize("delay", [7, 25])
@pytest.mark.parametrize("key", ["WAKEUP", "VOLUME_DOWN", "VOLUME_MUTE", "HOME", "VOLUME_UP", "SLEEP", "--set 0"])
def test_a_very_late_command_is_waited_for(clock, cfg, key, delay):
    tv = FakeTV(clock)
    if key == "--set 0":
        old = tv.answer
        tv.answer = lambda cmd: (setattr(tv, "vol", int(cmd.split()[-1])), "")[1] if "--set" in cmd else old(cmd)
    tv.late, tv.delay = [key if key == "--set 0" else "KEYCODE_" + key], delay
    r = go(tv, cfg)
    clock.now += 60
    tv.deliver()
    assert tv.late == [] and r["restored"] == "yes" and as_before(tv) and not left(cfg)


def after_sleep(tv, clock, seconds, act):
    """`act` that many seconds after the test's SLEEP."""
    def begin():
        at = clock.now + seconds

        def tick():
            if clock.now >= at:
                clock.hook = None
                act()
        clock.hook = tick
    tv.hooks.append(("KEYCODE_SLEEP", begin))


def test_a_tv_that_comes_on_after_the_end_is_no_yes(clock, cfg):
    for act in (lambda tv: tv.key("WAKEUP"), lambda tv: setattr(tv, "asleep", False), lambda tv: tv.key("VOLUME_MUTE")):
        tv = FakeTV(clock)
        after_sleep(tv, clock, 5, lambda tv=tv, act=act: act(tv))
        r = go(tv, cfg)
        assert r["restored"].startswith("hands off") and "after everything was put back" in r["restored"] and not l.good(r)
        assert "SLEEP" in tv.sent()[-1] and not left(cfg)


def test_an_app_that_comes_up_after_the_end_is_closed_and_no_yes(clock, cfg):
    tv = FakeTV(clock)
    after_sleep(tv, clock, 5, lambda: tv.players.update({t.SMARTTUBE: "PLAYING(3)"}))
    r = go(tv, cfg, "video", None)
    assert r["restored"].startswith("no: the app came up again") and tv.players == {} and tv.asleep and not l.good(r)
    assert "KEYCODE" not in tv.sent()[-1]  # HOME would wake it


def test_a_volume_that_changes_after_the_end_is_no_yes(clock, cfg):
    tv = FakeTV(clock)
    after_sleep(tv, clock, 5, lambda: setattr(tv, "vol", 0))
    assert go(tv, cfg)["restored"].startswith("no: the volume changed again")


def test_after_a_lost_connection_the_end_is_watched_longer(clock, cfg):
    for lost in ([], ["am force-stop"]):
        tv = FakeTV(clock)
        tv.lose = list(lost)
        after_sleep(tv, clock, 20, lambda tv=tv: tv.key("WAKEUP"))
        r = go(tv, cfg)
        clock.hook = None
        assert (r["restored"] == "yes") is (not lost)


@pytest.mark.parametrize("app", ["com.netflix.ninja", "com.tcl.tv"])
def test_another_app_after_a_lost_sleep_is_left_alone(clock, cfg, app):
    tv, at = FakeTV(clock), []
    real = tv.sh

    def sh(cmd, timeout=10):
        if "KEYCODE_SLEEP" in cmd and not at:
            tv.front = app  # cast or HDMI: no key event
            at.append(len(tv.cmds))
            raise ConnectionError("lost")
        return real(cmd, timeout)
    tv.sh = sh
    r = go(tv, cfg)
    assert "another app" in r["restored"] and tv.sent(at[0]) == [] and not tv.asleep and tv.front == app


# --------------------------------------------- slow TV, high volume, settings
@pytest.mark.parametrize("what", ["film", "video"])
def test_a_slow_answer_now_and_then_is_nobody(clock, cfg, what):
    tv, n = FakeTV(clock), []

    def slow():
        n.append(1)
        return (0.05, 0.45, 1.5, 0.3)[len(n) % 4]
    tv.slow = slow
    r = go(tv, cfg, what)
    assert "error" not in r and r["restored"] == "yes" and as_before(tv)


def test_a_tv_that_stays_slow_is_called_slow(clock, cfg):
    tv = FakeTV(clock)
    tv.hooks.append(("am start", lambda: setattr(tv, "slow", 1.5)))
    r = go(tv, cfg)
    assert "too slowly" in r["error"] and "too slowly" in r["restored"] and "hands off" not in r["restored"]
    assert "may still be on" in r["restored"] and left(cfg) and not l.good(r)
    tv.slow = 0
    hands = l.Hands(tv.connect, l.State(cfg["lock"] + ".live-test"))
    assert hands.state.load() and l.restore(hands) == "yes" and as_before(tv)


@pytest.mark.parametrize("vol,read,key", [(15, 0.6, 1.2), (23, 0.3, 0.8), (30, 0.3, 0.8), (30, 0.6, 1.2)])
def test_a_higher_volume_on_a_tv_with_real_delays(clock, cfg, vol, read, key):
    tv, begin = FakeTV(clock, vol), clock.now
    tv.read_time, tv.key_time = read, key
    lowered = []
    tv.hooks.append(("am start", lambda: lowered.append(clock.now - begin)))
    r = go(tv, cfg)
    assert r["stream_in_focus"] and r["restored"] == "yes" and as_before(tv, vol)
    assert lowered[0] < l.LIMIT - 120  # time for the test itself


def test_too_high_a_volume_is_explained_and_not_touched(clock, cfg):
    tv = FakeTV(clock, 45)
    r = go(tv, cfg)
    assert "volume is 45" in r["error"] and "at most 30" in r["error"] and r["restored"] == "yes" and as_before(tv, 45)
    assert tv.sent() == ["input keyevent KEYCODE_WAKEUP", "input keyevent KEYCODE_SLEEP"]


def test_no_film_check_without_the_word_on_autoplay(clock, cfg, monkeypatch, tmp_path, capsys):
    for args in (["film", "Long Voyage"], ["film"], ["film", "Long Voyage", "--autoplay-off"]):
        tv = FakeTV(clock)
        assert command(monkeypatch, tmp_path, cfg, tv, *args) == 1 and tv.connects == 0
        said = json.loads(capsys.readouterr().out)["error"]
        assert "reuse last link" in said and "reuse binge group" in said and "automatic stream selection" in said


def test_a_film_that_reuses_the_last_link_is_closed_within_a_second(clock, cfg):
    tv, at = FakeTV(clock), []

    def begin():
        start = clock.now + 2

        def tick():
            if clock.now >= start:
                clock.hook = None
                tv.players[t.NUVIO] = "PLAYING(3)"
                at.append(clock.now)
        clock.hook = tick
    old = tv.answer

    def answer(cmd):
        if at and cmd == f"am force-stop {t.NUVIO}" and len(at) == 1:
            at.append(clock.now)
        return old(cmd)
    tv.answer = answer
    tv.hooks.append(("am start", begin))
    r = go(tv, cfg)
    assert "resume point" in r["error"] and at[1] - at[0] < 3 and as_before(tv)


def test_a_film_that_starts_between_two_screen_reads_stops_the_reading(clock, cfg):
    tv, at = FakeTV(clock), []
    tv.streams = []  # the list never comes: it reads again and again

    def begin():
        def tick():
            clock.hook = None
            tv.players[t.NUVIO] = "PLAYING(3)"
            at.append(len(tv.cmds))
        clock.hook = tick
    tv.hooks.append(("uiautomator", begin))
    r = go(tv, cfg)
    assert at and "by itself" in r["error"] and not any("uiautomator" in c for c in tv.cmds[at[0]:]) and as_before(tv)


@pytest.mark.parametrize("step,vol", [(3, 4), (5, 7), (3, 6), (5, 20)])
def test_a_soundbar_with_big_steps_comes_to_an_end(clock, cfg, step, vol):
    tv, begin = FakeTV(clock, vol), clock.now
    tv.step = step
    r = go(tv, cfg)
    assert clock.now - begin < 400 and tv.asleep and not left(cfg)
    assert (r["restored"] == "yes") is (tv.vol == vol) and (vol % step or tv.vol == vol)


def test_putting_the_volume_back_has_a_time_limit(clock, cfg):
    tv = FakeTV(clock)
    hands, begin = l.Hands(tv.connect, l.State(cfg["lock"] + ".live-test")), clock.now
    hands.settled = lambda: (int(10**6 - clock.now), False)  # a little nearer each time, for ever
    old, l.tv_control.set_level = l.tv_control.set_level, lambda tv, want: clock.sleep(5)
    try:
        l.to_level(hands, 0)
    finally:
        l.tv_control.set_level = old
    assert l.LEVEL_LIMIT <= clock.now - begin < l.LEVEL_LIMIT + 10


@pytest.mark.parametrize("delay", range(31, 61, 2))
@pytest.mark.parametrize("vol", [4, 20])
def test_an_app_that_was_heard_is_never_a_yes(clock, cfg, vol, delay):
    tv = FakeTV(clock, vol)
    tv.late, tv.delay, tv.read_time, tv.key_time = ["watch?v="], delay, 0.2, 0.4
    r = go(tv, cfg, "video", None)
    assert not tv.under_way or r["restored"] == "yes"
    if tv.loud:
        assert r["restored"] != "yes" and not l.good(r)
    if not tv.under_way:
        assert tv.players == {}


def test_the_sound_is_not_raised_further_while_the_app_plays(clock, cfg):
    tv, at = FakeTV(clock, 20), []
    tv.hooks.append(("KEYCODE_HOME", lambda: tv.hooks.append(
        ("KEYCODE_VOLUME_UP", lambda: (tv.players.update({t.SMARTTUBE: "PLAYING(3)"}), at.append((len(tv.cmds), tv.vol)))))))
    r = go(tv, cfg, "video", None)
    closed = next(i for i, c in enumerate(tv.cmds[at[0][0]:]) if "force-stop" in c)
    assert not any("VOLUME" in c for c in tv.cmds[at[0][0]:][:closed]) and at[0][1] < 5
    assert tv.vol == 20 and "may have been heard" in r["restored"]


@pytest.mark.parametrize("wait", [1, 15, 28])
def test_a_tv_switched_on_by_a_device_after_a_lost_wakeup_is_left_on(clock, cfg, wait):
    tv = FakeTV(clock)
    tv.lose = ["KEYCODE_WAKEUP"]
    start = clock.now

    def on():  # HDMI: no key event
        if clock.now >= start + wait:
            clock.hook, tv.asleep = None, False
    clock.hook = on
    r = go(tv, cfg)
    assert "switched the TV on" in r["restored"] and tv.sent() == ["input keyevent KEYCODE_WAKEUP"] and not tv.asleep


def test_an_app_in_front_of_the_sleeping_tv_is_closed_and_said(clock, cfg):
    tv = FakeTV(clock)
    after_sleep(tv, clock, 3, lambda: setattr(tv, "front", t.NUVIO))
    r = go(tv, cfg)
    assert r["restored"].startswith("no: the app came up again") and tv.front == HOMEPKG and tv.asleep


@pytest.mark.parametrize("dump", [0, 0.3, 0.45])
@pytest.mark.parametrize("at", ["am start", "KEYCODE_WAKEUP", "KEYCODE_HOME"])
def test_a_state_file_of_the_version_before_is_restored(clock, cfg, at, dump):
    tv = FakeTV(clock)
    tv.slow = dump
    tv.hooks.append((at, lambda: (setattr(tv, "dead", True), tv.lose.append(""))))
    go(tv, cfg)
    path = cfg["lock"] + ".live-test"
    s = json.loads(open(path).read())
    s["up"] = s["up"][0]
    for k in ("sent", "woken", "cut", "heard"):
        s.pop(k, None)
    open(path, "w").write(json.dumps(s))
    tv.dead, tv.slow = False, 0
    hands = l.Hands(tv.connect, l.State(path))
    assert hands.state.load() and l.restore(hands) == "yes" and as_before(tv) and not left(cfg)


def test_a_failed_restore_says_what_may_still_run(clock, cfg):
    tv = FakeTV(clock)
    tv.hooks.append(("watch?v=", lambda: setattr(tv, "slow", 1.5)))
    r = go(tv, cfg, "video", None)
    assert "app running" in r["restored"] and "`restore`" in r["restored"] and left(cfg)


def test_the_refusal_says_where_the_settings_show(clock, cfg, monkeypatch, tmp_path, capsys):
    command(monkeypatch, tmp_path, cfg, FakeTV(clock), "film", "Long Voyage")
    said = capsys.readouterr().out
    assert "Advanced mode" in said and "prefer binge group" in said


@pytest.mark.parametrize("levels", [[4], [3, 6]])
def test_a_volume_that_gets_no_nearer_is_given_up_early(clock, cfg, monkeypatch, levels):
    hands, begin, n = l.Hands(None, l.State(cfg["lock"] + ".live-test")), clock.now, []
    hands.settled = lambda: (n.append(1), (levels[len(n) % len(levels)], False))[1]
    monkeypatch.setattr(l.tv_control, "set_level", lambda tv, want: clock.sleep(5))
    l.to_level(hands, 0)
    assert clock.now - begin <= 20


def test_a_late_key_after_a_state_file_of_the_version_before(clock, cfg):
    tv = FakeTV(clock)
    tv.late = ["KEYCODE_HOME"]
    real = tv.sh

    def sh(cmd, timeout=10):
        try:
            return real(cmd, timeout)
        except ConnectionError:
            tv.dead = True
            raise
    tv.sh = sh
    go(tv, cfg)
    path = cfg["lock"] + ".live-test"
    s = json.loads(open(path).read())
    assert s["pending"] == 1
    s["up"] = s["up"][0]
    for k in ("sent", "woken", "cut", "heard"):
        s.pop(k, None)
    open(path, "w").write(json.dumps(s))
    tv.dead, tv.under_way = False, [(clock.now + 3, "input keyevent KEYCODE_HOME")]
    hands = l.Hands(tv.connect, l.State(path))
    assert hands.state.load() and l.restore(hands) == "yes" and as_before(tv)


def test_a_player_without_a_screen_is_closed_before_the_tv_is_switched_off(clock, cfg):
    tv = FakeTV(clock)
    came = []

    def tick():  # the sound is back, no volume key follows
        if not came and not tv.asleep and (tv.vol, tv.is_muted) == (4, False) and "input keyevent KEYCODE_HOME" in tv.cmds:
            came.append(1)
            tv.players[t.SMARTTUBE] = "PLAYING(3)"
    clock.hook = tick
    r = go(tv, cfg, "video", None)
    assert came and "may have been heard" in r["restored"] and tv.players == {} and "SLEEP" in tv.sent()[-1]


@pytest.mark.parametrize("outage", [0, 5, 60])
@pytest.mark.parametrize("lost", ["the answer to the wakeup", "a look after it"])
def test_another_app_right_after_the_wakeup_is_left_alone(clock, cfg, lost, outage):
    tv, at = FakeTV(clock), []

    def cast():  # HDMI or cast: no key event; the connection is gone meanwhile
        tv.front = "com.tcl.tv"
        clock.now += outage
        at.append(len(tv.cmds))
        raise ConnectionError("lost")

    def later():
        tv.hooks.append(("dumpsys power", cast))
    tv.hooks.append(("KEYCODE_WAKEUP", cast if lost == "the answer to the wakeup" else later))
    r = go(tv, cfg)
    assert "another app" in r["restored"] and tv.sent(at[0]) == [] and not tv.asleep and tv.front == "com.tcl.tv"


def test_the_own_wakeup_is_not_somebody_else(clock, cfg):
    tv = FakeTV(clock)
    tv.lose_after, tv.lose = ["KEYCODE_WAKEUP"], ["KEYCODE_SLEEP"]
    assert go(tv, cfg)["restored"] == "yes" and as_before(tv) and tv.lose == []


@pytest.mark.parametrize("focus", [0, 10])
@pytest.mark.parametrize("lost", [False, True])
def test_an_app_that_came_up_at_the_end_is_not_forgotten(clock, cfg, lost, focus):
    tv = FakeTV(clock)

    def up():
        tv.players[t.SMARTTUBE], tv.front = "PLAYING(3)", t.SMARTTUBE
        tv.events = (tv.events + [["FocusEvent", clock.now]] * focus)[-10:]
        if lost:
            tv.lose_after.append("am force-stop")
    after_sleep(tv, clock, 3, up)
    r = go(tv, cfg, "video", None)
    assert "may have been heard" in r["restored"] and not l.good(r) and tv.players == {} and tv.asleep
    assert "muted at volume 0" not in r["restored"]


def test_hands_off_after_the_end_does_not_claim_a_muted_tv(clock, cfg):
    tv = FakeTV(clock)
    after_sleep(tv, clock, 3, lambda: tv.key("WAKEUP"))
    r = go(tv, cfg)
    assert r["restored"].startswith("hands off") and "were back already" in r["restored"] and "volume 0" not in r["restored"]


def test_a_tv_too_slow_for_its_volume_is_called_slow(clock, cfg):
    tv = FakeTV(clock, 30)
    tv.read_time, tv.key_time = 1.2, 2.5
    r = go(tv, cfg)
    assert "too slow to lower volume 30" in r["error"] and not any("am start" in c for c in tv.cmds)
    assert r["restored"] == "yes" and as_before(tv, 30)


def test_a_volume_that_does_not_follow_is_not_called_slow(clock, cfg):
    tv = FakeTV(clock)
    tv.stuck = True
    assert "does not follow the keys" in go(tv, cfg)["error"]
