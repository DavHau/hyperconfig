"""Unit tests of tv_play.py (and tv_control.py's volume): a fake TV and fake
search endpoints. Run: python -m pytest test_tv_play.py (./test.nix does)."""

import base64
import fcntl
import json
import os
import re
import subprocess
import sys
import time

import pytest
import tv_control
import tv_play as t

CFG = {"nuvioSources": ["Webtor"], "deny": [], "apps": {}}
FILM = {"id": "tt1160419", "name": "Dune", "releaseInfo": "2021", "imdbRating": "8.0"}
SERIES = {"id": "tt0903747", "name": "Breaking Bad", "releaseInfo": "2008–2013", "imdbRating": "9.5"}


def enc(obj):
    return [base64.b64encode(json.dumps(obj).encode()).decode()]


class Clock:
    now = 1000.0


@pytest.fixture(autouse=True)
def clock(monkeypatch):
    c = Clock()
    monkeypatch.setattr(t, "monotonic", lambda: c.now)
    monkeypatch.setattr(t, "sleep", lambda s: setattr(c, "now", c.now + s))
    return c


@pytest.fixture
def web(monkeypatch):
    seen = []

    def fetch(url, body=None):
        seen.append((url, body))
        if "youtubei" in url:
            return {"contents": [
                {"channelRenderer": {"videoId": "x"}},
                {"videoRenderer": {"videoId": "bad id'; reboot"}},
                {"videoRenderer": {"videoId": "aqz-KE-bpKQ", "title": {"runs": [{"text": "First"}]}}},
                {"videoRenderer": {"videoId": "h6faatE8b9Q", "title": {"runs": [{"text": "Second"}]}}}]}
        if "/movie/" in url:
            return {"metas": [] if "Breaking" in url or "nothing" in url else [{"id": "javascript:1", "name": "x"}, FILM]}
        return {"metas": [] if "nothing" in url else [SERIES]}
    monkeypatch.setattr(t, "fetch", fetch)
    return seen


def card(name, detail, source, y, focused):
    texts = "".join(f'<node text="{x}" package="com.nuvio.tv"/>' for x in (name, detail, source))
    return (f'<node text="" focusable="true" focused="{str(focused).lower()}" package="com.nuvio.tv" '
            f'bounds="[816,{y}][1776,{y + 200}]">{texts}</node>')


class FakeTV:
    """Nuvio and SmartTube as seen through adb. streams: (name, detail,
    add-on, fate) with fate play | dead | hang."""

    def __init__(self, clock, streams=(), **kw):
        self.clock, self.streams = clock, list(streams)
        self.awake, self.is_muted, self.volume = True, False, 4
        self.at, self.player, self.since, self.page = 0, None, 0, None
        self.audio, self.video = True, "play"
        self.jellyfin = ".ui.browsing.MainActivity"
        self.cmds, self.pressed, self.empty = [], [], ""
        self.__dict__.update(kw)

    def muted(self):
        return self.is_muted

    def session(self):
        if self.player is None:
            return ""
        code = "PAUSED(2)" if self.clock.now - self.since < 3 or self.player == "hang" else \
            "ERROR(7)" if self.player == "dead" else "PLAYING(3)"
        return "state=PlaybackState {state=%s, position=0" % code

    def sh(self, cmd, timeout=10):
        self.cmds.append(cmd)
        self.clock.now += 0.2
        if cmd.startswith("dumpsys package"):
            return "userId=10142"
        if "mWakefulness" in cmd:
            return "mWakefulness=" + ("Awake" if self.awake else "Asleep")
        if "media_session" in cmd:
            s = self.session()
            return s + "\n" + ("1" if "PLAYING" in s and self.audio else "0")
        if "topResumedActivity" in cmd:
            return "u0 org.jellyfin.androidtv/" + self.jellyfin
        if "uiautomator" in cmd:
            order = [cmd.index(x) for x in ("touch /data/local/tmp/tv-play.busy", "pkill -f 'PointerServic[e]'", "uiautomator dump")]
            assert order == sorted(order), "the pointer has to go first"
            body = self.empty
            if self.page == "series":
                body = ('<node text="" focused="true" focusable="true" package="com.nuvio.tv" bounds="[1,1][2,2]">'
                        '<node text="Play S1 E4"/></node>')
            elif self.page == "list" and self.streams and self.player is None:
                body = "".join(card(n, d, s, 264 + 260 * i, i == self.at) for i, (n, d, s, _) in enumerate(self.streams))
            return f"<?xml version='1.0' ?><hierarchy>{body}</hierarchy>"
        if "am start" in cmd:
            self.player, self.since = None, self.clock.now
            if t.SMARTTUBE in cmd:
                self.player = self.video
            else:
                self.page = "series" if "nuvio://series" in cmd else "list"
        for key in re.findall(r"KEYCODE_\w+", cmd):
            if key == "KEYCODE_WAKEUP":
                self.awake = True
            elif key == "KEYCODE_VOLUME_MUTE":
                self.is_muted = not self.is_muted
            elif key == "KEYCODE_DPAD_DOWN":
                self.at += 1
            elif key == "KEYCODE_DPAD_UP":
                self.at -= 1
            elif key == "KEYCODE_BACK":
                self.player = None
            elif key == "KEYCODE_DPAD_CENTER":
                if self.page == "series":
                    self.page = "list"
                elif self.streams:
                    self.pressed.append(self.streams[self.at])
                    self.player, self.since = self.streams[self.at][3], self.clock.now
        return ""


def go(tv, **req):
    return t.play(tv, CFG, t.plan(CFG, enc(req)))


GOOD = ("YTS 4K", "release 1 ~65 Mbit/s", "Webtor", "play")
DEAD = ("bitmagnet 4K", "release 2 ~19 Mbit/s", "Webtor", "dead")
TORRENT = ("Local torrent 4K", "release 3 ~10 Mbit/s", "Local torrent", "play")


# ------------------------------------------------------------ arguments
@pytest.mark.parametrize("args", [
    [], ["x", "y"], ["not base64!"], enc([1]), enc({"title": 5}), enc({"title": "x" * 121}), enc({"cmd": "id"}),
    enc({"kind": "game"}), enc({"app": "Netflix", "title": "Dune"}), enc({"kind": "video", "app": "Nuvio"}),
    enc({"app": "Jellyfin"}), enc({"title": "x", "season": 0}), enc({"title": "x", "season": "1; id"}),
    enc({"title": "x", "season": 1.5}), enc({"title": "x", "episode": 1000}), enc({"title": "x", "season": "nan"}),
    enc({"title": "x", "season": "inf"}), enc({"title": "x", "season": 2, "app": "SmartTube"}), enc({"season": 2}), enc({"title": "x", "muted": "maybe"}), enc({"kind": ["film"]}),
])
def test_bad_arguments_are_refused_before_any_lookup(args, web):
    with pytest.raises(t.Refused):
        t.plan(CFG, args)
    assert web == []


def test_defaults():
    p = t.parse(enc({"title": " Dune \n"}))
    assert (p["title"], p["package"], p["muted"]) == ("Dune", t.NUVIO, False)
    assert t.parse(enc({"kind": "video"}))["package"] == t.SMARTTUBE
    assert t.parse(enc({"title": "x", "season": 2}))["episode"] == 1
    assert t.parse(enc({"title": "x", "episode": 3}))["season"] == 1
    assert t.parse(enc({"title": "x", "episode": 3}))["kind"] == "series"
    assert t.parse(enc({"title": "irgendeine Serie"}))["kind"] == "series"
    for word in ("something", "Irgendwas", "etwas", "", "irgendeinen Film", "einen Film", "a show"):
        assert t.parse(enc({"title": word}))["title"] == ""


# ------------------------------------------------------------- lookup
def test_title_lookup(web):
    assert t.plan(CFG, enc({"title": "Dune"}))["id"] == FILM["id"]
    p = t.plan(CFG, enc({"title": "Breaking Bad"}))  # no film of that name: the series
    assert (p["id"], p["kind"]) == (SERIES["id"], "series")
    with pytest.raises(t.Refused, match="no film found"):
        t.plan(CFG, enc({"title": "nothing"}))


def test_title_stays_inside_its_url_part(web):
    t.plan(CFG, enc({"title": "../../x?y=1#z&Ü"}))
    assert web[0][0] == t.CINEMETA + "movie/top/search=..%2F..%2Fx%3Fy%3D1%23z%26%C3%9C.json"


def test_exact_name_and_year_win(monkeypatch):
    metas = [{"id": "tt0000001", "name": "Dune Part Two", "releaseInfo": "2024"},
             {"id": "tt0000002", "name": "Dune", "releaseInfo": "2021"},
             {"id": "tt0000003", "name": "Dune", "releaseInfo": "1984"}]
    monkeypatch.setattr(t, "fetch", lambda url, body=None: {"metas": metas})
    assert t.find_title("dune", "movie")[0]["id"] == "tt0000002"
    assert t.find_title("Dune 1984", "movie")[0]["id"] == "tt0000003"
    assert t.find_title("Dune (1984)", "movie")[0]["id"] == "tt0000003"


def test_a_series_is_not_taken_for_a_film_that_sounds_like_it(monkeypatch):
    """Cinemeta's real answers, 2026-12-28 (names, order)."""
    real = {
        "Dark": (["The Dark Knight", "Thor: The Dark World", "Dark"], ["Dark", "Dark Matter"], "series"),
        "Breaking Bad": (["El Camino", "Ismo: Breaking Bad English"], ["Breaking Bad"], "series"),
        "Fargo": (["Fargo", "Wells Fargo"], ["Fargo"], "movie"),
        "Die Verurteilten": (["The Shawshank Redemption", "Trial by Jury"], [], "movie"),
        "Haus": ([], ["House"], "series"),
    }

    def fetch(url, body=None):
        names = real[t.urllib.parse.unquote(url.split("search=")[1][:-5])]["/series/" in url]
        return {"metas": [{"id": f"tt000000{i}", "name": n} for i, n in enumerate(names)]}
    monkeypatch.setattr(t, "fetch", fetch)
    for title, (_, _, kind) in real.items():
        assert t.find_title(title, "")[1] == kind, title
    assert t.find_title("Die Verurteilten", "")[0]["name"] == "The Shawshank Redemption"


def test_a_year_that_belongs_to_the_name(monkeypatch):
    def fetch(url, body=None):
        if "/movie/" in url:
            return {"metas": [{"id": "tt0000001", "name": "Office Space", "releaseInfo": "1999"}]}
        return {"metas": [{"id": "tt0000002", "name": "Space: 1999", "releaseInfo": "1975-1977"}] if "1999" in url else []}
    monkeypatch.setattr(t, "fetch", fetch)
    assert t.find_title("Space 1999", "")[0]["id"] == "tt0000002"


def test_something_is_well_rated_and_not_brand_new(monkeypatch):
    year = str(t.time.localtime().tm_year)
    metas = [{**FILM, "id": "tt0000001", "imdbRating": ""}, {**FILM, "id": "tt0000002", "releaseInfo": year},
             {**FILM, "id": "tt0000003", "imdbRating": "5.1"}, FILM]
    monkeypatch.setattr(t, "fetch", lambda url, body=None: {"metas": metas})
    assert t.plan(CFG, enc({}))["id"] == FILM["id"]


def test_video_lookup_takes_the_first_valid_id(web):
    p = t.plan(CFG, enc({"title": "bunny", "kind": "video"}))
    assert (p["id"], p["name"]) == ("aqz-KE-bpKQ", "First")
    assert web[0][1]["query"] == "bunny"


@pytest.mark.parametrize("error", [TimeoutError(), t.http.client.IncompleteRead(b"")])
def test_search_down_is_said(monkeypatch, error):
    def down(url, body=None):
        raise error
    monkeypatch.setattr(t, "fetch", down)
    with pytest.raises(t.Refused, match="nothing was started"):
        t.plan(CFG, enc({"title": "Dune"}))


def test_nuvio_starting_by_itself_is_playing(web, clock):
    tv = FakeTV(clock, [])
    old = tv.sh

    def sh(cmd, timeout=10):
        r = old(cmd, timeout)
        if "am start" in cmd:
            tv.player = "play"
        return r
    tv.sh = sh
    assert go(tv, title="Dune")["playing"] is True


# ---------------------------------------------------------------- Nuvio
def test_nuvio_plays_the_first_stream(web, clock):
    tv = FakeTV(clock, [GOOD, DEAD])
    r = go(tv, title="Dune")
    assert r == {"playing": True, "title": "Dune", "app": "Nuvio", "year": 2021}
    start = next(c for c in tv.cmds if "am start" in c)
    assert "-S" in start and "--es videoId tt1160419" in start and "--es name Dune" in start


def test_nuvio_wakes_and_mutes_before_the_stream(web, clock):
    tv = FakeTV(clock, [GOOD], awake=False)
    r = go(tv, title="Dune", muted=True)
    assert r["playing"] and r["muted"] is True and tv.awake
    mute = next(i for i, c in enumerate(tv.cmds) if "VOLUME_MUTE" in c)
    assert mute < next(i for i, c in enumerate(tv.cmds) if "DPAD_CENTER" in c)
    # already muted: the toggle key is not pressed
    tv = FakeTV(clock, [GOOD], is_muted=True)
    assert go(tv, title="Dune", muted=True)["muted"] is True
    assert not any("VOLUME_MUTE" in c for c in tv.cmds)


def test_a_mute_undone_by_the_soundbar_is_repeated_before_the_film_runs(web, clock):
    tv = FakeTV(clock, [GOOD], awake=False)
    old = tv.sh

    def sh(cmd, timeout=10):
        r = old(cmd, timeout)
        if "DPAD_CENTER" in cmd:
            tv.is_muted = False  # the soundbar reports in late
        if "PLAYING" in r:
            loud.append(not tv.is_muted)
        return r
    loud, tv.sh = [], sh
    assert go(tv, title="Dune", muted=True)["playing"] is True
    assert loud and not any(loud)


def test_a_mute_reported_late_is_not_toggled_back(web, clock):
    tv = FakeTV(clock, [GOOD])
    pressed, old = [], tv.sh

    def sh(cmd, timeout=10):
        if "VOLUME_MUTE" in cmd:
            pressed.append(clock.now)
        return old(cmd, timeout)
    tv.sh = sh
    tv.muted = lambda: tv.is_muted if not pressed or clock.now - pressed[-1] > 1.2 else not tv.is_muted
    assert go(tv, title="Dune", muted=True)["muted"] is True and tv.is_muted and len(pressed) == 1


def test_playing_first_seen_at_the_limit_counts(web, clock):
    s = t.Session(FakeTV(clock), CFG, t.plan(CFG, enc({"title": "Dune"})))
    s.state = lambda: "playing"
    assert s.wait_playing(0) == "playing"


def test_dead_stream_moves_on(web, clock):
    tv = FakeTV(clock, [DEAD, GOOD])
    assert go(tv, title="Dune")["playing"] is True
    assert any("KEYCODE_BACK" in c for c in tv.cmds)


def test_torrent_addon_is_never_picked(web, clock):
    tv = FakeTV(clock, [TORRENT, GOOD])
    assert go(tv, title="Dune")["playing"] is True and tv.at == 1
    tv = FakeTV(clock, [TORRENT])
    r = go(tv, title="Dune")
    assert r["playing"] is False and "without a usable stream" in r["tv_shows"] and tv.player is None


def test_a_list_that_changes_before_the_key(web, clock):
    """An add-on's row pushed in above the chosen one: look again, never press it."""
    tv = FakeTV(clock, [DEAD, GOOD])
    old = tv.sh

    def sh(cmd, timeout=10):
        r = old(cmd, timeout)
        if "DPAD_DOWN" in cmd and TORRENT not in tv.streams:
            tv.streams.insert(1, TORRENT)  # the focus is on row 1: now the torrent
        return r
    tv.sh = sh
    assert go(tv, title="Dune")["playing"] is True
    assert TORRENT not in tv.pressed and tv.pressed[-1] == GOOD


def test_a_late_addon_is_waited_for(web, clock):
    tv = FakeTV(clock, [TORRENT])
    old = tv.sh

    def sh(cmd, timeout=10):
        if "uiautomator" in cmd and clock.now - begin > 4 and GOOD not in tv.streams:
            tv.streams.append(GOOD)
        return old(cmd, timeout)
    begin, tv.sh = clock.now, sh
    assert go(tv, title="Dune")["playing"] is True and tv.pressed == [GOOD]

def test_too_big_streams_come_last():
    rows = [{"text": x, "id": x, "source": "Webtor", "mbit": mbit} for x, mbit in (("a", 95.0), ("b", 20.0))]
    assert t.choose(rows, []) == 1 and t.choose(rows, ["b"]) == 0 and t.choose(rows, ["a", "b"]) is None


def test_streams_already_on_the_server_come_first():
    rows = [{"text": x, "id": x, "source": "Webtor", "mbit": 20.0} for x in ("YTS · 4K", "⭐ ⚡ Library · 1080p", "Vault · 4K")]
    assert t.choose(rows, []) == 1 and t.choose(rows, [rows[1]["id"]]) == 2


def test_a_scrolled_card_is_still_the_same_card():
    """Seen live: scrolled, the first line is gone; the dead stream was tried again."""
    full = card("YTS 4K", "release 1 of a film ~65 Mbit/s", "Webtor", 264, True)
    cut = full.replace('<node text="YTS 4K" package="com.nuvio.tv"/>', '<node text="SIZE 4 GB" package="com.nuvio.tv"/>')
    a, b = (t.cards(t.ET.fromstring(f"<h>{x}</h>"), ["Webtor"])[0] for x in (full, cut))
    assert a["text"] != b["text"] and a["id"] == b["id"] and t.choose([b], [a["id"]]) is None


def test_something_moves_on_to_another_title(monkeypatch, clock):
    metas = [{**FILM, "id": f"tt000000{i}", "name": f"Film {i}"} for i in range(1, 6)]
    monkeypatch.setattr(t, "fetch", lambda url, body=None: {"metas": metas})
    monkeypatch.setattr(t.random, "sample", lambda pick, n: list(pick))
    tv = FakeTV(clock, [DEAD])
    old = tv.sh

    def sh(cmd, timeout=10):
        if "contentId tt0000002" in cmd:
            tv.streams = [GOOD]
        return old(cmd, timeout)
    tv.sh = sh
    r = go(tv)
    assert r["playing"] is True and r["title"] == "Film 2"
    begin = clock.now
    r = go(FakeTV(clock, [DEAD]))
    assert r["playing"] is False and clock.now - begin <= t.BUDGET + 5


def test_waiting_for_the_adb_lock_counts(web, clock):
    p = t.plan({**CFG, "started": clock.now - 30}, enc({"title": "Dune"}))
    assert t.Session(FakeTV(clock), CFG, p).left() < t.BUDGET - 29


def test_all_streams_dead_is_said(web, clock):
    others = [(f"r{i}", f"release {i}", "Webtor", "dead") for i in range(4)]
    tv = FakeTV(clock, others)
    r = go(tv, title="Dune")
    assert r["playing"] is False and "3 stream(s) did not start" in r["tv_shows"]


def test_hanging_stream_ends_within_the_budget(web, clock):
    begin = clock.now
    r = go(FakeTV(clock, [(f"r{i}", f"release {i}", "Webtor", "hang") for i in range(4)]), title="Dune")
    assert r["playing"] is False and "loading" in r["tv_shows"]
    assert clock.now - begin <= t.BUDGET + 5


def test_no_list_presses_nothing(web, clock):
    """A sign-in, profile or consent page has no stream cards: no key is sent."""
    tv = FakeTV(clock, [])
    r = go(tv, title="Dune")
    assert r["playing"] is False and "did not appear" in r["tv_shows"]
    assert not any("DPAD" in c for c in tv.cmds)


def test_no_streams_is_said_only_if_nuvio_says_so(web, clock):
    r = go(FakeTV(clock, [], empty='<node text="No streams found" package="com.nuvio.tv"/>'), title="Dune")
    assert "found no streams" in r["tv_shows"]


def test_adb_lost_after_the_start_is_no_playback_claim(web, clock):
    tv = FakeTV(clock, [GOOD])
    old = tv.sh

    def sh(cmd, timeout=10):
        if "media_session" in cmd:
            raise OSError("gone")
        return old(cmd, timeout)
    tv.sh = sh
    r = go(tv, title="Dune")
    assert r["playing"] is False and "stopped answering" in r["tv_shows"]


def test_too_late_starts_nothing(web, clock):
    tv = FakeTV(clock, [GOOD])
    p = t.plan(CFG, enc({"title": "Dune"}))
    clock.now += t.BUDGET - t.NEEDED + 1
    with pytest.raises(t.Refused, match="nothing was started"):
        t.play(tv, CFG, p)
    assert tv.cmds == []


def test_a_name_in_the_answer_is_short_and_plain():
    assert len(t.shown("Black holes " * 20)) <= 60
    assert not set("<>{}\n") & set(t.shown("Black holes\n<b>{x}</b>"))


def test_playing_without_sound_output_is_no_proof(web, clock):
    """The session alone lied before (PLAYING on a profile page)."""
    r = go(FakeTV(clock, [GOOD], audio=False), title="Dune")
    assert r["playing"] is False


def test_series(web, clock):
    tv = FakeTV(clock, [GOOD])
    r = go(tv, title="Breaking Bad", season=2, episode=3)
    assert r["playing"] and (r["season"], r["episode"]) == (2, 3)
    assert any("tt0903747:2:3" in c and "--ei season 2 --ei episode 3" in c for c in tv.cmds)
    tv = FakeTV(clock, [GOOD])  # no episode named: the page's own Play button
    assert go(tv, title="Breaking Bad", kind="series")["playing"] is True
    assert any("nuvio://series/tt0903747" in c for c in tv.cmds)


# ------------------------------------------------- SmartTube, Jellyfin
def test_smarttube(web, clock):
    tv = FakeTV(clock)
    assert go(tv, title="bunny", kind="video") == {"playing": True, "title": "First", "app": "SmartTube"}
    assert any("watch?v=aqz-KE-bpKQ'" in c for c in tv.cmds)
    assert "error" in go(FakeTV(clock, video="dead"), title="bunny", kind="video")["tv_shows"]
    assert "loading" in go(FakeTV(clock, video="hang"), title="bunny", kind="video")["tv_shows"]


def test_jellyfin_never_claims_playback(web, clock):
    r = go(FakeTV(clock), title="Dune", app="Jellyfin")
    assert r["playing"] is False and "search results" in r["tv_shows"]
    r = go(FakeTV(clock, jellyfin=".ui.startup.StartupActivity"), title="Dune", app="Jellyfin")
    assert "sign-in" in r["tv_shows"]


# --------------------------------------------------------------- safety
@pytest.mark.parametrize("app", ["Nuvio", "Jellyfin"])
def test_titles_cannot_leave_their_shell_word(app, monkeypatch, clock):
    evil = "x'; reboot; $(id) `id` \" | & \\ \n -n com.android.vending/.X"
    monkeypatch.setattr(t, "fetch", lambda url, body=None: {"metas": [{"id": "tt0000001", "name": evil}]})
    tv = FakeTV(clock, [GOOD])
    go(tv, title=evil[:100], app=app)
    start = next(c for c in tv.cmds if "am start" in c)
    word = re.search(r"--es (?:name|query) '([^']*)'$", start)
    assert word and re.fullmatch(r"[\w ]+", word.group(1))


def test_denied_app(web, clock):
    with pytest.raises(t.Refused):
        t.play(FakeTV(clock, [GOOD]), {**CFG, "deny": [t.NUVIO]}, t.plan(CFG, enc({"title": "Dune"})))


# --------------------------------------------- tv_control: the wiring
class Dev:
    """tv_control.TV without adb. set_works False: the soundbar, --set does
    nothing. lag: reads that still show the old value. step: per key."""

    def __init__(self, set_works, lag=0, step=1):
        self.vol, self.set_works, self.lag, self.step, self.dev = 4, set_works, lag, step, self
        self.old, self.stale, self.peak, self.is_muted = 4, 0, 4, False

    def close(self):
        pass

    def volume(self):
        return self.vol

    def muted(self):
        return self.is_muted

    def sh(self, cmd, timeout=10):
        if "--get" in cmd and self.is_muted:
            return "volume is 0 in range [0..100]"
        if "input" in cmd:  # the mute key toggles, a volume key unmutes
            self.is_muted = "VOLUME_MUTE" in cmd and not self.is_muted
        if "--get" in cmd:
            self.stale -= 1
            return f"volume is {self.old if self.stale >= 0 else self.vol} in range [0..100]"
        self.old, self.stale = self.vol, self.lag
        if "--set" in cmd and self.set_works:
            self.vol = int(cmd.split()[-1])
        self.vol = max(0, self.vol + self.step * (cmd.count("VOLUME_UP") - cmd.count("VOLUME_DOWN")))
        self.peak = max(self.peak, self.vol)
        return ""


@pytest.fixture
def fast(monkeypatch, clock):
    monkeypatch.setattr(tv_control.time, "monotonic", lambda: clock.now)
    monkeypatch.setattr(tv_control.time, "sleep", lambda x: setattr(clock, "now", clock.now + x))


@pytest.mark.parametrize("lag", [0, 3])
@pytest.mark.parametrize("set_works", [True, False])
@pytest.mark.parametrize("want", [0, 4, 9, 40])
def test_volume_with_and_without_soundbar(monkeypatch, fast, set_works, want, lag):
    dev = Dev(set_works, lag)
    monkeypatch.setattr(tv_control, "TV", lambda cfg, pair=False: dev)
    assert tv_control.run(CFG, "volume", [str(want)]) == {"volume": want}
    assert dev.peak <= max(4, want)


def test_volume_of_a_muted_tv(monkeypatch, fast):
    dev = Dev(False)
    dev.vol, dev.old, dev.is_muted = 35, 35, True
    monkeypatch.setattr(tv_control, "TV", lambda cfg, pair=False: dev)
    assert tv_control.run(CFG, "volume", ["10"]) == {"volume": 10} and not dev.is_muted


def test_volume_never_runs_away(monkeypatch, fast):
    """A read that lags for long, big soundbar steps, a dead volume."""
    for dev, top in ((Dev(True, lag=9), 31), (Dev(False, step=3), 30), (Dev(False, step=0), 4)):
        monkeypatch.setattr(tv_control, "TV", lambda cfg, pair=False, dev=dev: dev)
        tv_control.run(CFG, "volume", ["30"])
        assert dev.peak <= top


@pytest.mark.parametrize("rate", [1.0, 3.0, 5.0])
def test_keys_the_soundbar_works_off_slowly_do_not_pile_up(monkeypatch, fast, clock, rate):
    class Slow(Dev):
        """Applies `rate` steps per second after the keys were sent."""
        todo, at = 0, 0.0

        def sh(self, cmd, timeout=10):
            clock.now += 0.1
            while self.todo and clock.now - self.at >= 1 / rate:
                self.at += 1 / rate
                self.vol += 1 if self.todo > 0 else -1
                self.todo -= 1 if self.todo > 0 else -1
            if "input" in cmd:
                self.at = self.at if self.todo else clock.now
                self.todo += cmd.count("VOLUME_UP") - cmd.count("VOLUME_DOWN")
            return f"volume is {self.vol} in range [0..100]"
    dev = Slow(False)
    monkeypatch.setattr(tv_control, "TV", lambda cfg, pair=False: dev)
    tv_control.run(CFG, "volume", ["12"])
    assert dev.vol + dev.todo == 12


def test_the_process_ends_in_time(monkeypatch, web, tmp_path):
    """An adb call that dribbles on past its own timeout."""
    import time as real

    class Stuck(FakeTV):
        def __init__(self):
            super().__init__(Clock(), [GOOD])
            self.dev = self

        def close(self):
            pass

        def sh(self, cmd, timeout=10):
            if "am start" in cmd:
                real.sleep(5)
            return super().sh(cmd, timeout)
    monkeypatch.setattr(tv_control, "TV", lambda cfg, pair=False: Stuck())
    monkeypatch.setattr(t, "HARD_END", 0.3)
    cfg = tmp_path / "cfg.json"
    cfg.write_text(json.dumps({**CFG, "lock": str(tmp_path / "lock"), "started": 0}))
    monkeypatch.setattr(t, "monotonic", real.monotonic)
    begin = real.monotonic()
    r = tv_control.main(["tv-control", str(cfg), "play", *enc({"title": "Dune"})])
    assert r["playing"] is False and "unknown" in r["tv_shows"] and real.monotonic() - begin < 3


def test_a_silent_command_gets_its_whole_time():
    seen = {}

    class Adb:
        def shell(self, cmd, **kw):
            seen.update(kw)
            return "ok"
    tv = object.__new__(tv_control.TV)
    tv.dev = Adb()
    assert tv.sh("x", timeout=15) == "ok" and seen["transport_timeout_s"] == 15
    tv.deadline = tv_control.time.monotonic() - 1
    with pytest.raises(TimeoutError):
        tv.sh("x")


def test_a_busy_tv_is_said(monkeypatch, fast, web, tmp_path):
    cfg = tmp_path / "cfg.json"
    cfg.write_text(json.dumps({**CFG, "lock": str(tmp_path / "lock")}))
    monkeypatch.setattr(tv_control, "TV", None)  # must not be reached
    with open(tmp_path / "lock", "a") as held:
        tv_control.fcntl.flock(held, tv_control.fcntl.LOCK_EX)
        for args in (["key", "mute"], ["play", *enc({"title": "Dune"})]):
            with pytest.raises(tv_control.Refused, match="busy"):
                tv_control.main(["tv-control", str(cfg), *args])


def test_the_whole_command(monkeypatch, web, clock, tmp_path):
    """main(): config file, lock, plan, TV."""
    class Whole(FakeTV):
        def __init__(self):
            super().__init__(clock, [GOOD])
            self.dev = self

        def close(self):
            pass
    monkeypatch.setattr(tv_control, "TV", lambda cfg, pair=False: Whole())
    monkeypatch.setattr(tv_control.time, "monotonic", lambda: clock.now)
    cfg = tmp_path / "cfg.json"
    cfg.write_text(json.dumps({**CFG, "lock": str(tmp_path / "lock")}))
    r = tv_control.main(["tv-control", str(cfg), "play", *enc({"title": "Dune"})])
    assert r["playing"] is True


@pytest.fixture
def twice(monkeypatch, web, clock, tmp_path):
    """The command as Home Assistant runs it, against one TV that lives on between the calls."""
    class Whole(FakeTV):
        def close(self):
            pass
    tv = Whole(clock, [GOOD])
    tv.dev = tv
    monkeypatch.setattr(tv_control, "TV", lambda cfg, pair=False: tv)
    monkeypatch.setattr(tv_control.time, "monotonic", lambda: clock.now)
    cfg = tmp_path / "cfg.json"
    cfg.write_text(json.dumps({**CFG, "lock": str(tmp_path / "lock")}))
    tv.ask = lambda **req: tv_control.main(["tv-control", str(cfg), "play", *enc(req)])
    tv.cfg = str(cfg)
    tv.starts = lambda: sum("am start" in c for c in tv.cmds)
    return tv


def test_the_same_title_twice_is_started_once(twice, clock, tmp_path):
    first = twice.ask(title="Dune")
    clock.now += 5
    assert twice.ask(title="Dune") == first and twice.starts() == 1
    steps = json.loads((tmp_path / "lock.last").read_text())["steps"]
    assert [n for n, _ in steps] == ["connected", "opened", "list", "pressed", "playing", "done"]
    assert [x for _, x in steps] == sorted(x for _, x in steps)


def test_the_same_title_is_started_again_when_it_no_longer_runs_or_later(twice, clock):
    twice.ask(title="Dune")
    twice.player = None  # switched off meanwhile
    assert twice.ask(title="Dune")["playing"] is True and twice.starts() == 2
    clock.now += t.AGAIN + 1
    twice.ask(title="Dune")
    assert twice.starts() == 3
    twice.ask(title="Breaking Bad", season=1)
    twice.ask(title="Breaking Bad", season=2)
    assert twice.starts() == 5


def test_a_second_request_waits_for_the_first_and_takes_its_result(twice, clock, monkeypatch):
    """It arrives while the first still holds the lock, for longer than another command would wait."""
    first = twice.ask(title="Dune")
    last, since, real = t.last, clock.now, tv_control.fcntl.flock

    def held(f, how):
        if clock.now < since + 40:
            raise BlockingIOError
        return real(f, how)
    monkeypatch.setattr(tv_control.fcntl, "flock", held)
    monkeypatch.setattr(tv_control.time, "sleep", lambda x: setattr(clock, "now", clock.now + x))
    monkeypatch.setattr(t, "last", lambda cfg: {**last(cfg), "ended": clock.now})
    assert twice.ask(title="Dune") == first and twice.starts() == 1


def test_an_old_record_makes_nobody_wait_longer(twice, clock, tmp_path):
    p = {"package": t.NUVIO, "id": "x", "kind": "movie", "season": None, "episode": None, "muted": False, "title": "X"}
    cfg = {"lock": str(tmp_path / "lock")}
    for rec, want in (({"at": clock.now - 30}, True), ({"at": clock.now - 3600}, False), ({"at": clock.now - 30, "ended": clock.now - 30}, False),
                      ({"at": clock.now, "ended": clock.now}, True)):
        t.record(cfg, {"key": t.key(p), **rec})
        assert t.starting(cfg, p) is want, rec


def test_the_same_muted_request_mutes_again(twice, clock):
    twice.ask(title="Dune", muted=True)
    twice.is_muted = False  # unmuted with the remote
    clock.now += 5
    assert twice.ask(title="Dune", muted=True)["muted"] is True and twice.is_muted and twice.starts() == 1


def test_another_command_ends_the_record(twice, monkeypatch):
    twice.ask(title="Dune")
    monkeypatch.setattr(tv_control, "run", lambda *a: {})
    tv_control.main(["tv-control", twice.cfg, "key", "next"])
    monkeypatch.undo()
    assert t.last({"lock": twice.cfg.replace("cfg.json", "lock")}) == {}


def test_a_record_from_before_a_reboot_does_not_count(twice, clock):
    twice.ask(title="Dune")
    clock.now = 10.0
    twice.since = 0
    twice.ask(title="Dune")
    assert twice.starts() == 2


def test_films_and_series_are_searched_at_the_same_time(monkeypatch):
    import threading
    both = threading.Barrier(2, timeout=5)

    def fetch(url, body=None):
        both.wait()
        return {"metas": [FILM] if "/movie/" in url else [SERIES]}
    monkeypatch.setattr(t, "fetch", fetch)
    assert t.find_title("Dune", "")[0]["id"] == FILM["id"]


def test_bad_play_never_connects(monkeypatch):
    def no(*a, **k):
        raise AssertionError("connected")
    monkeypatch.setattr(tv_control, "TV", no)
    with pytest.raises(tv_control.Refused):
        tv_control.run(CFG, "play", ["%%%"])


# ------------------------------------- SmartTube updates (tv-remote-smarttube)
def smarttube_check(monkeypatch, tmp_path, capsys, version=None, error=None, action="smarttube"):
    """The daily unit's call: (exit code, answer, commands sent to the TV)."""
    cmds = []

    class TV:
        def __init__(self, cfg, pair=False):
            if error:
                raise error
            self.dev = type("Dev", (), {"close": lambda self: None})()

        def sh(self, cmd, timeout=10):
            cmds.append(cmd)
            return f"    versionName={version}" if version else ""

    monkeypatch.setattr(tv_control, "TV", TV)
    cfg = tmp_path / "cfg.json"
    cfg.write_text(json.dumps({**CFG, "lock": str(tmp_path / "lock")}))
    code = tv_control.cli(["tv-control", str(cfg), action])
    return code, json.loads(capsys.readouterr().out), cmds


@pytest.mark.parametrize("version", ["32.97", "32.99"])
def test_a_proven_smarttube_version_is_fine(monkeypatch, tmp_path, capsys, version):
    code, answer, cmds = smarttube_check(monkeypatch, tmp_path, capsys, version)
    assert code == 0 and answer == {"smarttube": version}
    assert cmds == ["dumpsys package org.smarttube.stable | grep -m1 versionName"]  # it only reads


@pytest.mark.parametrize("version", ["99.1", None])
def test_an_unproven_smarttube_version_fails_the_unit(monkeypatch, tmp_path, capsys, version):
    code, answer, _ = smarttube_check(monkeypatch, tmp_path, capsys, version)
    assert code == 1 and "incognito-proof.sh" in answer["error"] and (version or "unknown") in answer["error"]


@pytest.mark.parametrize("error", [OSError("no route"), t.Refused("TV does not accept this key yet")])
def test_a_tv_that_does_not_answer_is_no_unproven_version(monkeypatch, tmp_path, capsys, error):
    code, answer, _ = smarttube_check(monkeypatch, tmp_path, capsys, error=error)
    assert code == 0 and "incognito" not in answer["error"]


DAY = 86400


@pytest.mark.parametrize("nights,code", [(1, 0), (13, 0), (15, 1)])
def test_a_check_that_reads_nothing_for_two_weeks_fails(monkeypatch, tmp_path, capsys, nights, code):
    now = time.time()
    assert smarttube_check(monkeypatch, tmp_path, capsys, "32.99")[0] == 0
    monkeypatch.setattr(tv_control.time, "time", lambda: now + nights * DAY)
    got, answer, _ = smarttube_check(monkeypatch, tmp_path, capsys, error=OSError("no route"))
    assert got == code and "no route" in answer["error"] and ("not read for" in answer["error"]) == bool(code)


def test_a_check_that_never_read_anything_fails_after_two_weeks_too(monkeypatch, tmp_path, capsys):
    now = time.time()
    for nights, code in ((0, 0), (1, 0), (15, 1)):
        monkeypatch.setattr(tv_control.time, "time", lambda n=nights: now + n * DAY)
        assert smarttube_check(monkeypatch, tmp_path, capsys, error=t.Refused("no key"))[0] == code


def test_an_unproven_version_stays_a_failure_while_the_tv_is_off(monkeypatch, tmp_path, capsys):
    assert smarttube_check(monkeypatch, tmp_path, capsys, "99.1")[0] == 1
    code, answer, _ = smarttube_check(monkeypatch, tmp_path, capsys, error=OSError("no route"))
    assert code == 1 and "99.1" in answer["error"]
    monkeypatch.setattr(t, "INCOGNITO_KNOWN", {"99.1"})  # proven and deployed meanwhile
    assert smarttube_check(monkeypatch, tmp_path, capsys, error=OSError("no route"))[0] == 0


@pytest.mark.parametrize("error", [OSError("no route"), t.Refused("no key")])
def test_exit_codes_of_the_other_actions(monkeypatch, tmp_path, capsys, error):
    monkeypatch.setenv("TV_CONTROL_PAIR", "1")
    assert smarttube_check(monkeypatch, tmp_path, capsys, error=error, action="pair")[0] == 1
    assert smarttube_check(monkeypatch, tmp_path, capsys, error=error, action="status")[0] == 0
    assert sorted(x.name for x in tmp_path.iterdir()) == ["cfg.json", "lock", "lock.last"]


def test_the_program_ends_with_the_exit_code(tmp_path):
    cfg = tmp_path / "cfg.json"
    cfg.write_text(json.dumps({**CFG, "lock": str(tmp_path / "lock"), "key": "/nonexistent", "host": "127.0.0.1"}))
    (tmp_path / "lock.smarttube").write_text(json.dumps({"version": "99.1", "at": time.time()}))
    r = subprocess.run([sys.executable, "-B", tv_control.__file__, str(cfg), "smarttube"], capture_output=True, text=True,
                       env=dict(os.environ), check=False)
    assert r.returncode == 1 and "99.1" in json.loads(r.stdout)["error"]


@pytest.mark.parametrize("version", ["99.1", "32.99", None])
def test_a_reading_that_cannot_be_stored_fails(monkeypatch, tmp_path, capsys, version):
    (tmp_path / "lock.smarttube.new").mkdir()  # as on a full disk
    code, answer, _ = smarttube_check(monkeypatch, tmp_path, capsys, version)
    assert code == 1 and ("cannot be stored" if version == "32.99" else version or "unknown") in answer["error"]


def test_a_check_that_cannot_open_its_lock_fails(monkeypatch, tmp_path, capsys):
    (tmp_path / "lock").mkdir()  # as on a read-only disk
    code, answer, cmds = smarttube_check(monkeypatch, tmp_path, capsys, "99.1")
    assert code == 1 and "blind" in answer["error"] and cmds == []
    assert smarttube_check(monkeypatch, tmp_path, capsys, "99.1", action="status")[0] == 0


def test_the_smarttube_check_waits_for_the_lock(monkeypatch, tmp_path, capsys):
    with open(tmp_path / "lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        now = [0.0]
        monkeypatch.setattr(tv_control.time, "monotonic", lambda: now[0])
        monkeypatch.setattr(tv_control.time, "sleep", lambda s: now.__setitem__(0, now[0] + s))
        code, answer, cmds = smarttube_check(monkeypatch, tmp_path, capsys, "32.99")
    assert code == 0 and "busy" in answer["error"] and cmds == []


def test_the_smarttube_check_keeps_the_record_of_the_last_start(monkeypatch, tmp_path, capsys):
    (tmp_path / "lock.last").write_text('{"key": 1}')
    smarttube_check(monkeypatch, tmp_path, capsys, "99.1")
    assert (tmp_path / "lock.last").read_text() == '{"key": 1}'


def test_a_request_plays_in_any_smarttube_version_and_without_the_flag(web, clock):
    """Somebody who asks for a video watches it: it belongs in the history."""
    tv = FakeTV(clock)
    assert go(tv, title="bunny", kind="video")["playing"] is True
    assert not any("versionName" in c or "INCOGNITO" in c for c in tv.cmds)
