"""`tv-control play`: start a title on the living-room TV and prove it runs.

plan() checks the request and turns the title into an id, play() starts it:
  - Nuvio (films, series): its launcher intent opens the stream list of a
    title, the first fitting stream of an allowed add-on (nuvioSources) is
    pressed; a dead stream moves on to the next one;
  - SmartTube (YouTube): a watch link plays directly;
  - Jellyfin: only its search page can be opened from outside.

Safety: caller text never reaches the TV's shell. The TV gets ids matched by
IMDB/YOUTUBE below, integers, and the looked-up title reduced to letters,
digits and spaces. OK is pressed only right after the screen showed the
focus on the chosen stream card or on a series' "Play S1 E2" button, so no
dialog, purchase or account page is confirmed (other keys: up/down between
cards, back from a dead stream, wake-up, mute).

Proof of playback (measured on this TV): the app's MediaSession says
PLAYING *and* the app's own uid has a started audio player, twice in a row.
Neither holds on a menu, a profile page or while loading (PAUSED at 0), and
Nuvio's trailers have no session. The app is force-stopped first, so an
older session cannot answer. A muted TV still counts: the player runs.
"""

import base64
import binascii
import http.client
import json
import os
import random
import re
import shlex
import threading
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

NUVIO, SMARTTUBE, JELLYFIN = "com.nuvio.tv", "org.smarttube.stable", "org.jellyfin.androidtv"
APPS = {
    "nuvio": NUVIO, "smarttube": SMARTTUBE, "youtube": SMARTTUBE, "jellyfin": JELLYFIN,
}
NAMES = {NUVIO: "Nuvio", SMARTTUBE: "SmartTube", JELLYFIN: "Jellyfin"}
KINDS = {"film": "movie", "movie": "movie", "series": "series", "video": "video"}
SOMETHING = {"", "something", "anything", "etwas", "irgendwas", "irgendetwas", "irgendeinfilm", "einfilm", "afilm", "amovie",
             "irgendeinenfilm", "einenfilm", "irgendeineserie", "eineserie", "aseries", "ashow", "atvshow"}
# SmartTube versions in which the intent flag INCOGNITO_INTENT was seen to keep a video out of YouTube's history:
# ./incognito-proof.sh <version>, then add it here. Only ./live_test.py sets the flag; what somebody asks for goes into
# the history. SmartTube updates often: tv-remote-smarttube (./home-assistant.nix) fails when the TV has another one.
INCOGNITO_KNOWN = {"32.97", "32.99"}
IMDB = re.compile(r"tt[0-9]{7,10}")
YOUTUBE = re.compile(r"[A-Za-z0-9_-]{11}")
CINEMETA = "https://v3-cinemeta.strem.io/catalog/"
YT_SEARCH = "https://www.youtube.com/youtubei/v1/search?prettyPrint=false"
BUDGET = 48.0  # seconds; HA's shell_command and MCP server give up at 60
HARD_END = 55.0  # no adb call runs past this
NEEDED = 20.0  # with less left nothing is started (the running app stays)
MAX_STREAMS = 3  # streams tried before giving up
STREAM_WAIT = 20.0  # seconds one stream may load
TITLE_WAIT = 12.0  # the same for "something": rather the next title
MAX_MBIT = 80  # the TV's Ethernet port is 100 Mbit/s

sleep, monotonic = time.sleep, time.monotonic  # test hooks


class Refused(Exception):
    pass


class Unproven(Refused):
    """SmartTube was updated to a version that is not in INCOGNITO_KNOWN."""


def smarttube_version(tv):
    m = re.search(r"versionName=(\S+)", tv.sh(f"dumpsys package {SMARTTUBE} | grep -m1 versionName"))
    return m[1] if m else None


def proven(version):
    """The version again, or Unproven."""
    if version not in INCOGNITO_KNOWN:
        raise Unproven(f"SmartTube {version or '(version unknown)'} on the TV: its incognito flag is not proven, so the "
                       "live video test does not run (playing on request does). Run modules/nixos/tv-remote/incognito-proof.sh "
                       "with that version, then add it to INCOGNITO_KNOWN in tv_play.py")
    return version


def norm(text):
    return re.sub(r"[\W_]", "", text.casefold())


def fetch(url, body=None):
    """JSON from one of the two fixed search endpoints."""
    req = urllib.request.Request(
        url, json.dumps(body).encode() if body else None,
        {"User-Agent": "Mozilla/5.0", "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=8) as f:
        return json.loads(f.read(8_000_000))


# ---------------------------------------------------------------- request
def number(value, top, what):
    if value in (None, ""):
        return None
    try:
        n = float(value)
    except (TypeError, ValueError):
        n = 0
    if n != n or n != int(n if abs(n) < 1e6 else 0) or not 1 <= n <= top:
        raise Refused(f"{what} is a number from 1 to {top}")
    return int(n)


def parse(args):
    if len(args) != 1:
        raise Refused("play takes one base64 JSON object")
    try:
        r = json.loads(base64.b64decode(args[0], validate=True))
    except (binascii.Error, ValueError):
        raise Refused("play takes one base64 JSON object") from None
    if not isinstance(r, dict) or set(r) - {"title", "kind", "app", "season", "episode", "muted"}:
        raise Refused("play takes title, kind, app, season, episode, muted")
    title = r.get("title") or ""
    if not isinstance(title, str) or len(title) > 120:
        raise Refused("the title is a text of at most 120 characters")
    title = " ".join(re.sub(r"[\x00-\x1f\x7f]", " ", title).split())
    kind = r.get("kind") or ""
    if norm(title) in SOMETHING:
        if not kind and re.search("serie|show", norm(title)):
            kind = "series"
        title = ""
    app = r.get("app") or ""
    if not isinstance(kind, str) or not isinstance(app, str):
        raise Refused("kind and app are texts")
    if kind and kind not in KINDS:
        raise Refused("kind is film, series or video")
    pkg = APPS.get(norm(app)) if app else None
    if app and not pkg:
        raise Refused("tv_play can start titles only in Nuvio and SmartTube; other apps can only be opened (tv_open_app)")
    kind = KINDS.get(kind, "")
    pkg = pkg or (SMARTTUBE if kind == "video" else NUVIO)
    if pkg == NUVIO and kind == "video":
        raise Refused("videos play in SmartTube, not Nuvio")
    if pkg == JELLYFIN and not title:
        raise Refused("Jellyfin needs a title")
    season, episode = number(r.get("season"), 99, "season"), number(r.get("episode"), 999, "episode")
    if episode and not season:
        season = 1
    if season and not episode:
        episode = 1
    if season and not title:
        raise Refused("say which series")
    if season and pkg != NUVIO:
        raise Refused("season and episode work only in Nuvio")
    if season:
        kind = "series"
    if r.get("muted") not in (None, "", True, False):
        raise Refused("muted is true or false")
    return {"title": title, "kind": kind, "package": pkg, "season": season, "episode": episode,
            "muted": r.get("muted") is True}


# ------------------------------------------------------------- title -> id
def year_of(meta):
    m = re.match(r"[0-9]{4}", str(meta.get("releaseInfo") or ""))
    return int(m.group(0)) if m else None


def usable(metas):
    return [m for m in metas or [] if isinstance(m, dict) and IMDB.fullmatch(str(m.get("id"))) and m.get("name")]


def find_title(title, kind):
    """The best Cinemeta hit: (meta, kind). Its search knows German titles but
    answers in English, so the first hit counts unless one is named exactly
    so; a year at the end of the title picks among remakes. Without a kind
    both are searched: an exact name wins (the higher ranked one, a film on
    a tie: "Dark" is the series, not The Dark Knight), else the first film."""
    kinds, seen = [kind] if kind else ["movie", "series"], {}

    def look(query, k):
        try:
            seen[query, k] = usable(fetch(f"{CINEMETA}{k}/top/search={urllib.parse.quote(query, safe='')}.json").get("metas"))
        except Exception as e:  # raised below, in the caller's thread
            seen[query, k] = e

    def search(query, year, exact):
        found = []
        todo = [threading.Thread(target=look, args=(query, k), daemon=True) for k in kinds if (query, k) not in seen]
        for x in todo:  # films and series at the same time; daemon: main()'s alarm ends a slow one too
            x.start()
        for x in todo:
            x.join()
        for k in kinds:
            if isinstance(seen[query, k], Exception):
                raise seen[query, k]
            hits = [h for h in seen[query, k] if not year or year_of(h) == year]
            found += [(rank, h, k) for rank, h in enumerate(hits) if not exact or norm(h["name"]) == norm(query)][:1]
        if found:
            return (min(found, key=lambda x: x[0]) if exact else found[0])[1:]
        return None

    m = re.fullmatch(r"(.+?)[ ,(]+((?:19|20)[0-9]{2})\)?", title)
    dated = (m.group(1), int(m.group(2))) if m else None  # or part of the name: "Space 1999"
    hit = (dated and search(*dated, True)) or search(title, None, True) \
        or (dated and search(*dated, False)) or search(title, None, False)
    if hit:
        return hit
    raise Refused(f"no {'series' if kind == 'series' else 'film'} found with that title; for a YouTube video use kind video")


def popular(kind):
    """Popular and well rated titles in random order, not brand new (those
    have no good streams yet)."""
    metas = usable(fetch(f"{CINEMETA}{kind}/top.json").get("metas"))
    this_year = time.localtime().tm_year

    def good(m):
        try:
            return float(m.get("imdbRating") or 0) >= 7 and (year_of(m) or this_year) < this_year
        except ValueError:
            return False
    pick = [m for m in metas if good(m)][:15] or metas[:5]
    if not pick:
        raise Refused("no suggestion available right now; name a title")
    return random.sample(pick, len(pick))


def find_video(query):
    body = {"context": {"client": {"clientName": "WEB", "clientVersion": "2.20250101.00.00"}},
            "query": query, "params": "EgIQAQ=="}  # videos only, no channels or playlists
    todo = [fetch(YT_SEARCH, body)]
    while todo:  # depth first, in page order
        x = todo.pop()
        if isinstance(x, dict):
            v = x.get("videoRenderer")
            if isinstance(v, dict) and YOUTUBE.fullmatch(str(v.get("videoId"))):
                name = "".join(str(r.get("text", "")) for r in (v.get("title") or {}).get("runs", []))
                return {"id": v["videoId"], "name": name or query}
            todo += reversed(list(x.values()))
        elif isinstance(x, list):
            todo += reversed(x)
    raise Refused("nothing found on YouTube for that")


def plan(cfg, args):
    """The checked request with the id to start; no TV involved."""
    p = parse(args)
    p["start"] = cfg.get("started") or monotonic()  # waiting for the adb lock counts
    p["others"] = []  # for "something": more titles, if the first has no live stream
    try:
        if p["package"] == SMARTTUBE:
            v = find_video(p["title"] or "documentary full length")
            p.update(id=v["id"], name=v["name"], year=None)
        elif p["package"] == NUVIO:
            if p["title"]:
                meta, p["kind"] = find_title(p["title"], p["kind"])
            else:
                p["kind"] = p["kind"] or "movie"
                meta, *p["others"] = popular(p["kind"])
            p.update(id=meta["id"], name=str(meta["name"]), year=year_of(meta))
        else:
            p.update(id=None, name=p["title"], year=None)
    except (OSError, ValueError, AttributeError, http.client.HTTPException) as e:
        raise Refused(f"the title search does not answer ({type(e).__name__}); nothing was started") from None
    return p


# ------------------------------------------------- the same title twice
AGAIN = 60.0  # seconds after a start in which the same request does not start it again


def key(p):
    """What a request starts; "something" is never the same."""
    return [p["package"], p["id"], p["kind"], p["season"], p["episode"], p["muted"]] if p["title"] else None


def last(cfg):
    """The record of the latest start: {key, at, ended, result, steps}; times are the clock since boot."""
    try:
        with open(cfg["lock"] + ".last") as f:
            r = json.load(f)
        return r if isinstance(r, dict) and r.get("at", 0) <= monotonic() else {}  # later than now: before a reboot
    except (OSError, ValueError, TypeError, KeyError):
        return {}


def record(cfg, r):
    try:
        with open(cfg["lock"] + ".new", "w") as f:
            json.dump(r, f)
        os.replace(cfg["lock"] + ".new", cfg["lock"] + ".last")
    except (OSError, KeyError):  # only a record
        pass


def starting(cfg, p):
    """Is the title of this request being started right now (or did that end this moment)?"""
    r, now = last(cfg), monotonic()
    return bool(key(p)) and r.get("key") == key(p) and now - r["at"] < AGAIN and now - r.get("ended", now) < 5


def already(cfg, p):
    """The answer of a start of the same title that ended while this request waited, or just before; else None.
    Only one that played (after a failure asking again means trying again), and the caller asks the TV whether
    it still does."""
    r = last(cfg)
    if key(p) and r.get("key") == key(p) and (r.get("result") or {}).get("playing") is True \
            and p["start"] - r.get("ended", 0) < AGAIN:
        return r["result"]
    return None


# ------------------------------------------------------------------- TV
def plain(text):
    """Letters, digits, spaces: what may stand inside a quoted shell word."""
    return " ".join(re.sub(r"[^\w ]", " ", text).split())[:80] or "Title"


def shown(text):
    """A looked-up name for the answer the model reads: plain and short."""
    return " ".join(re.sub(r"[^\w .,:'&!?-]", " ", str(text)).split())[:60]


# Android lets only one program read the screen. The watch's pointer (./pointer) gives way: this ends it, and it does
# not start while the marker is fresh. [e]: the pattern must not match this very command.
GIVE_WAY = "touch /data/local/tmp/tv-play.busy; pkill -f 'PointerServic[e]'; "


class Session:
    def __init__(self, tv, cfg, p):
        self.tv, self.cfg, self.p, self.pkg = tv, cfg, p, p["package"]
        self.end = p["start"] + BUDGET
        self.steps = [["connected", round(monotonic() - p["start"], 1)]]
        out = tv.sh(f"dumpsys package {self.pkg} | grep -m1 -E '(userId|appId)='")
        m = re.search(r"(?:userId|appId)=([0-9]+)", out)
        if not m:
            raise Refused(f"{NAMES[self.pkg]} is not installed on the TV")
        self.uid = m.group(1)

    def step(self, name):
        """For the record: when what happened, in seconds since the request."""
        self.steps.append([name, round(monotonic() - self.p["start"], 1)])

    def left(self):
        return self.end - monotonic()

    def wake(self):
        if "Awake" not in self.tv.sh("dumpsys power | grep -m1 mWakefulness="):
            self.tv.sh("input keyevent KEYCODE_WAKEUP")
            sleep(1)

    def mute(self):
        """Mute if asked. The key toggles, so only when the TV says unmuted."""
        if self.p["muted"]:
            for _ in range(3):
                if self.tv.muted() is not False:
                    return
                self.tv.sh("input keyevent KEYCODE_VOLUME_MUTE")
                for _ in range(8):  # reported late: a second press would unmute
                    sleep(0.3)
                    if self.tv.muted() is not False:
                        return

    def state(self):
        """none | loading | error | playing"""
        out = self.tv.sh(
            f"dumpsys media_session | grep -A22 'package={self.pkg}' | grep -m1 'state=PlaybackState'; "
            f"dumpsys audio | grep -E '^ *AudioPlaybackConfiguration.*u/pid:{self.uid}/' | grep -c 'state:started'")
        m = re.search(r"state=PlaybackState \{state=[A-Z_]*\(?([0-9]+)", out)
        if not m:
            return "none"
        if m.group(1) == "7":
            return "error"
        started = out.splitlines()[-1].strip()
        return "playing" if m.group(1) == "3" and started.isdigit() and int(started) > 0 else "loading"

    def wait_playing(self, seconds):
        """playing (seen twice, 1 s apart), error, loading or none."""
        end, before, last = monotonic() + min(seconds, max(self.left(), 0)), False, "none"
        while True:
            was, last = last, self.state()
            if last != was and last != "error":
                self.mute()  # again: the soundbar undoes a mute sent right after switching on
            if last == "error" or (last == "playing" and before):
                return last
            before = last == "playing"
            if monotonic() >= end and not before:  # a first "playing" gets its second look
                return last
            sleep(1.0 if before else 0.4)

    def screen(self):
        out = self.tv.sh(GIVE_WAY + "uiautomator dump /sdcard/tv-play.xml >/dev/null 2>&1; "
                         "cat /sdcard/tv-play.xml; rm -f /sdcard/tv-play.xml", timeout=15)
        i = out.find("<?xml")
        try:
            return ET.fromstring(out[i:].encode()) if i >= 0 else None
        except ET.ParseError:
            return None


def cards(root, sources):
    """Nuvio's visible streams, top to bottom: {text, id, focused, source, mbit}.
    A card is a focusable box with several texts, one of them an add-on's name."""
    found = []
    for node in root.iter("node") if root is not None else []:
        b = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", node.get("bounds") or "")
        if node.get("focusable") != "true" or node.get("package") != NUVIO or not b:
            continue
        texts = [n.get("text") for n in node.iter("node") if n.get("text")]
        if len(texts) < 3:  # filter chips have one
            continue
        m = re.search(r"([0-9]+(?:\.[0-9]+)?) Mbit/s", " ".join(texts))
        found.append((int(b.group(2)), {
            # the release line names a card: its first line is cut off when scrolled
            "text": texts[0], "id": max(texts, key=len), "focused": node.get("focused") == "true",
            "source": next((t for t in texts if t in sources), None),
            "mbit": float(m.group(1)) if m else 0}))
    return [c for _, c in sorted(found, key=lambda x: x[0])]


def choose(rows, tried):
    ok = [i for i, c in enumerate(rows) if c["source"] and c["id"] not in tried]
    fits = [i for i in ok if rows[i]["mbit"] <= MAX_MBIT]
    # Webtor marks what is on the server already: it starts at once
    ready = [i for i in fits if re.match(r"Vault\b|[^\w]*⚡", rows[i]["text"])]
    return (ready or fits or ok or [None])[0]


def stream_list(s):
    """Waits for the list with one card focused: (cards, None), or
    ([], what is there instead). Slow add-ons may come after a first one."""
    seen = None
    while s.left() > 6:
        root = s.screen()
        rows = cards(root, s.cfg.get("nuvioSources", []))
        if sum(c["focused"] for c in rows) == 1:
            seen = seen or monotonic()
            if any(c["source"] for c in rows) or monotonic() - seen > 6:
                return rows, None
        elif not rows and root is not None and any(n.get("text") == "No streams found" for n in root.iter("node")):
            return [], "Nuvio, which found no streams for this title"
        sleep(0.3)
    return [], "Nuvio, but its stream list did not appear"


def play_nuvio(s):
    p = s.p
    base = f"am start -S -n {NUVIO}/.MainActivity -a android.intent.action.VIEW -d "
    if p["kind"] == "series" and not p["season"]:
        # The series' page: Play is focused and means the next unwatched episode.
        s.tv.sh(f"{base}nuvio://series/{p['id']}")
        while s.left() > 10:
            root = s.screen()
            boxes = [n for n in (root.iter("node") if root is not None else [])
                     if n.get("focused") == "true" and n.get("package") == NUVIO]
            if any(re.search(r"\bS[0-9]+ ?E[0-9]+", t.get("text") or "") for b in boxes for t in b.iter("node")):
                break
            sleep(0.3)
        else:
            return "the page of the series, not playing"
        s.tv.sh("input keyevent KEYCODE_DPAD_CENTER")
    else:
        video, extra = p["id"], ""
        if p["kind"] == "series":
            video += f":{p['season']}:{p['episode']}"
            extra = f" --ei season {p['season']} --ei episode {p['episode']}"
        s.tv.sh(f"{base}nuvio://auth --es launchMode stream --es contentId {p['id']} --es contentType {p['kind']} "
                f"--es videoId {video} --es name {shlex.quote(plain(p['name']))}{extra}")
    tried, shows = [], None
    s.step("opened")
    s.mute()
    while len(tried) < (1 if p["others"] else MAX_STREAMS):
        rows, shows = stream_list(s)
        s.step("list")
        i = choose(rows, tried)
        if i is None:
            if not rows and s.wait_playing(0) == "playing":
                return None  # Nuvio's own auto-play skipped the list
            break
        at = next(n for n, c in enumerate(rows) if c["focused"])
        if i != at:  # move and look again: the list may have changed meanwhile
            s.tv.sh("input keyevent " + " ".join(["KEYCODE_DPAD_DOWN" if i > at else "KEYCODE_DPAD_UP"] * abs(i - at)))
            continue
        s.tv.sh("input keyevent KEYCODE_DPAD_CENTER")
        tried.append(rows[i]["id"])
        s.step("pressed")
        state = s.wait_playing(TITLE_WAIT if p["others"] else STREAM_WAIT)
        s.step(state)
        if state == "playing":
            return None
        if s.left() < 10:
            return "a stream that is still loading" if state == "loading" else "a stream that does not start"
        if state != "none":  # the player is up: back to the list
            s.tv.sh("input keyevent KEYCODE_BACK")
            sleep(0.5)
    if tried:
        return f"Nuvio; {len(tried)} stream(s) did not start"
    return shows or "Nuvio's stream list, without a usable stream"


def play_something(s):
    """One stream per title: with no title asked for, another title is as
    good as another stream and more likely to be alive."""
    while True:
        shows = play_nuvio(s)
        if shows is None or not s.p["others"] or s.left() < 12:
            return shows
        meta, *s.p["others"] = s.p["others"]
        s.p.update(id=meta["id"], name=str(meta["name"]), year=year_of(meta))


def play_smarttube(s):
    s.mute()
    s.tv.sh(f"am force-stop {SMARTTUBE}; am start -n {SMARTTUBE}/com.liskovsoft.smartyoutubetv2.tv.ui.main.SplashActivity "
            f"-a android.intent.action.VIEW -d 'https://www.youtube.com/watch?v={s.p['id']}'")
    state = s.wait_playing(30)
    return None if state == "playing" else "SmartTube with the video still loading" if state == "loading" else \
        "SmartTube with an error" if state == "error" else "SmartTube, but no video opened"


def open_jellyfin(s):
    s.tv.sh(f"am force-stop {JELLYFIN}; am start -n {JELLYFIN}/.ui.startup.StartupActivity "
            f"-a android.intent.action.SEARCH --es query {shlex.quote(plain(s.p['name']))}")
    front = ""
    for _ in range(8):
        if s.left() < 5:
            break
        sleep(1)
        front = s.tv.sh("dumpsys activity activities | grep -m1 topResumedActivity")
        if JELLYFIN + "/.ui.browsing" in front:
            return "Jellyfin's search results; pick the title with the remote"
    if JELLYFIN + "/" in front:
        return "Jellyfin, but not its search results; it may need a sign-in with the remote"
    return "something else; Jellyfin did not open" if front else "unknown, the TV answers too slowly"


def play(tv, cfg, p):
    if p["package"] in cfg.get("deny", []):
        raise Refused("that app is not controlled by voice")
    tv.deadline = p["start"] + HARD_END
    before = already(cfg, p)
    if before:
        s = Session(tv, cfg, p)
        s.wake()
        if s.state() == "playing":
            s.mute()
            return {**before, **({"muted": tv.muted()} if p["muted"] else {})}
    if p["start"] + BUDGET - monotonic() < NEEDED:
        raise Refused("the search or another TV command took too long; nothing was started, ask again")
    record(cfg, {"key": key(p), "at": monotonic()})
    s = Session(tv, cfg, p)
    s.wake()
    muted = None
    try:
        shows = {NUVIO: play_something, SMARTTUBE: play_smarttube, JELLYFIN: open_jellyfin}[s.pkg](s)
    except OSError:  # TV.sh's only kind; the start may have been sent already
        shows = "unknown: it stopped answering after the start"
    try:
        s.mute()
        muted = tv.muted() if p["muted"] else None
    except OSError:
        pass  # "muted": null says it is not known
    res = {"playing": shows is None, "title": shown(p["name"]), "app": NAMES[s.pkg]}
    if p["year"]:
        res["year"] = p["year"]
    if p["season"] and p["kind"] == "series":
        res.update(season=p["season"], episode=p["episode"])
    if p["muted"]:
        res["muted"] = muted
    if shows:
        res["tv_shows"] = shows
    s.step("done")
    record(cfg, {"key": key(p), "at": monotonic(), "ended": monotonic(), "result": res, "steps": s.steps})
    return res
