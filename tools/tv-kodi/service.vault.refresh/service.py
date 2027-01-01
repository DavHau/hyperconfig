"""Keeps Kodi's library equal to the vault (../setup.py, docs/nuvio-tv.md
"Kodi"): when <vault>/version has changed and nothing plays, a scan and then a
clean-up, both without a dialog. Kodi by itself scans at its start at most and
never removes anything.

And a USB stick plugged in while Kodi shows its home screen opens by itself."""

import json
import re
import time

import xbmc
import xbmcaddon
import xbmcvfs

EVERY = 300
RETRY = 30
TICK = 3
# where Android mounts a stick: by its volume id
STICK = re.compile(r"/storage/[0-9A-Fa-f-]{9,16}/?")


def rpc(method, **params):
    return json.loads(xbmc.executeJSONRPC(json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params})))


def vault():
    """The folder both sources lie in (sources.xml)."""
    for s in rpc("Files.GetSources", media="video").get("result", {}).get("sources", []):
        if s["file"].rstrip("/").endswith("/kodi/movies"):
            return s["file"].rstrip("/")[: -len("movies")]
    return None


def version(base):
    """What the server says, or None when it does not answer."""
    f = xbmcvfs.File(base + "version")
    try:
        v = f.read().strip()
    finally:
        f.close()
    return v if len(v) == 32 and all(c in "0123456789abcdef" for c in v) else None


def wait_library(monitor, busy):
    """Until Kodi's scan or clean-up is over; False when Kodi ends first."""
    if monitor.waitForAbort(2):
        return False
    while xbmc.getCondVisibility(busy):
        if monitor.waitForAbort(1):
            return False
    return True


def drop_empty_shows(base):
    """Kodi's clean-up leaves a series without its episodes in the library."""
    shows = rpc("VideoLibrary.GetTVShows", properties=["episode", "file"]).get("result", {}).get("tvshows", [])
    for s in shows:
        if s["episode"] == 0 and s["file"].startswith(base):
            rpc("VideoLibrary.RemoveTVShow", tvshowid=s["tvshowid"])


def refresh(monitor, base, now):
    had = has_content()
    rpc("VideoLibrary.Scan", showdialogs=False)
    if not wait_library(monitor, "Library.IsScanningVideo"):
        return
    # an unreachable server must not look like an empty vault
    if version(base) != now:
        return
    rpc("VideoLibrary.Clean", showdialogs=False)
    if wait_library(monitor, "Library.IsScanningVideo") and version(base) == now:
        drop_empty_shows(base)
        if has_content() != had and xbmc.getCondVisibility("Window.IsActive(home)") and not xbmc.Player().isPlaying():
            # home decides only when it loads whether it says "library empty"
            xbmc.executebuiltin("ReloadSkin()")
        done = xbmcvfs.translatePath(xbmcaddon.Addon().getAddonInfo("profile"))
        xbmcvfs.mkdirs(done)
        with open(done + "version", "w") as f:
            f.write(now)


def has_content():
    return [xbmc.getCondVisibility(f"Library.HasContent({x})") for x in ("movies", "tvshows")]


def read_done():
    try:
        with open(xbmcvfs.translatePath(xbmcaddon.Addon().getAddonInfo("profile")) + "version") as f:
            return f.read()
    except OSError:
        return ""


def sticks():
    files = rpc("Files.GetDirectory", directory="sources://video/").get("result", {}).get("files") or []
    return {f["file"] for f in files if STICK.fullmatch(f["file"])}


def main():
    monitor, player = xbmc.Monitor(), xbmc.Player()
    known, due = sticks(), 0
    while not monitor.waitForAbort(TICK):
        if player.isPlaying():
            continue
        there = sticks()
        if there - known and xbmc.getCondVisibility("Window.IsActive(home) + !System.HasActiveModalDialog"):
            xbmc.executebuiltin(f'ActivateWindow(Videos,"{min(there - known)}",return)')
        known = there
        if time.monotonic() < due:
            continue
        base = vault()
        now = version(base) if base else None
        if now is not None and now != read_done():
            refresh(monitor, base, now)
        due = time.monotonic() + (RETRY if now is None else EVERY)


main()
