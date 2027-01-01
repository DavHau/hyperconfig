#!/usr/bin/env python3
"""Prepares a copy of Kodi's data directory (Kodi 21, closed!) for the living
room: the vault as Movies and TV shows, a short home menu, no pop-ups.

  setup.py <.kodi directory> <https://host/kodi> < the 12-character code
  setup.py <.kodi directory>          without the vault: menu, stick, sound

Changes only what it names and can run again. ./deploy.sh does it for the TV,
with a backup before and the way back. Why each value: docs/nuvio-tv.md,
"Kodi".
"""

import glob
import os
import re
import shutil
import sqlite3
import sys
import time
import xml.etree.ElementTree as ET

SETTINGS = {
    # Kodi must not open films by itself: each would count as watched
    "myvideos.extractflags": "false",
    "myvideos.extractthumb": "false",
    "myvideos.extractchapterthumbs": "false",
    "locale.language": "resource.language.en_gb",
    "locale.audiolanguage": "German",
    # the stream's own "default" mark would win over the language
    "videoplayer.preferdefaultflag": "false",
    # subtitles only where the sound is in another language than they are
    "locale.subtitlelanguage": "forced_only",
    "general.addonupdates": "2",
    "general.addonnotifications": "false",
    "lookandfeel.enablerssfeeds": "false",
    "lookandfeel.startupaction": "0",
    "input.asknewcontrollers": "false",
    "videolibrary.updateonstartup": "false",
    "videolibrary.backgroundupdate": "true",
    # read ahead as fast as the cable allows, 128 MB
    "filecache.buffermode": "1",
    "filecache.memorysize": "128",
    "filecache.readfactor": "0",
}
# the home menu keeps Movies, TV shows and Videos (sources and USB sticks)
VAULT = ["movie", "tvshow"]
HIDDEN = "music musicvideo tv radio games programs pictures fav weather".split()
OFF = ["service.xbmc.versioncheck"]  # "a newer Kodi is available"
SERVICE = "service.vault.refresh"


def write_xml(path, root):
    ET.indent(root, "    ")
    tmp = path + ".new"
    ET.ElementTree(root).write(tmp, encoding="utf-8", xml_declaration=False)
    os.replace(tmp, path)


def settings(path, values, kind=None):
    root = ET.parse(path).getroot() if os.path.exists(path) else ET.Element("settings", version="2")
    have = {s.get("id").lower(): s for s in root.iter("setting")}
    for k, v in values.items():
        s = have.get(k.lower())
        if s is None:
            s = ET.SubElement(root, "setting", id=k)
        s.attrib.pop("default", None)
        if kind:
            s.set("type", kind)
        s.text = v
    write_xml(path, root)


def sources(path, base):
    root = ET.parse(path).getroot() if os.path.exists(path) else ET.Element("sources")
    for kind in ("programs", "video", "music", "pictures", "files", "games"):
        if root.find(kind) is None:
            ET.SubElement(ET.SubElement(root, kind), "default", pathversion="1")
    video = root.find("video")
    for s in video.findall("source"):
        if (s.findtext("path") or "").rstrip("/").endswith(("/kodi/movies", "/kodi/shows")):
            video.remove(s)
    for name, sub in (("Vault films", "movies"), ("Vault series", "shows")):
        s = ET.SubElement(video, "source")
        ET.SubElement(s, "name").text = name
        ET.SubElement(s, "path", pathversion="1").text = f"{base}/{sub}/"
        ET.SubElement(s, "allowsharing").text = "true"
    write_xml(path, root)


def passwords(path, base, code):
    scheme, _, rest = base.partition("://")
    host, _, share = rest.partition("/")
    at = f"{scheme}://{host}/{share.split('/')[0]}"
    root = ET.parse(path).getroot() if os.path.exists(path) else ET.Element("passwords")
    for p in root.findall("path"):
        if (p.findtext("from") or "") == at:
            root.remove(p)
    p = ET.SubElement(root, "path")
    ET.SubElement(p, "from", pathversion="1").text = at
    ET.SubElement(p, "to", pathversion="1").text = f"{scheme}://tv:{code}@{host}/{share}/"
    write_xml(path, root)


def only(pattern):
    found = glob.glob(pattern)
    if len(found) != 1:
        sys.exit(f"setup: {len(found)} files match {os.path.basename(pattern)}, expected one: start Kodi once, or look at its version")
    return found[0]


def database(path, statements):
    db = sqlite3.connect(path)
    with db:
        for sql, args in statements:
            db.execute(sql, args)
    if db.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
        sys.exit("setup: damaged database")
    db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    db.close()


def main():
    home, base = sys.argv[1], (sys.argv[2].rstrip("/") if len(sys.argv) > 2 else None)
    if base:
        code = sys.stdin.read().strip()
        if not re.fullmatch(r"[a-hj-km-np-z2-9]{12}", code):
            sys.exit("setup: no code on stdin")
        if not re.fullmatch(r"https?://[A-Za-z0-9.:-]+/kodi", base):
            sys.exit("setup: the address must be https://<host>/kodi")
    user = os.path.join(home, "userdata")
    settings(os.path.join(user, "guisettings.xml"), SETTINGS)
    skin = os.path.join(user, "addon_data", "skin.estuary")
    os.makedirs(skin, exist_ok=True)
    menu = {f"homemenuno{x}button": "true" for x in HIDDEN} | {f"homemenuno{x}button": "false" if base else "true" for x in VAULT}
    settings(os.path.join(skin, "settings.xml"), menu, "bool")
    if base:
        sources(os.path.join(user, "sources.xml"), base)
        passwords(os.path.join(user, "passwords.xml"), base, code)

    stmts = []
    for sub, content, recurse in (("movies", "movies", 0), ("shows", "tvshows", 0)) if base else ():
        p = f"{base}/{sub}/"
        stmts.append(("INSERT INTO path (strPath) SELECT ? WHERE NOT EXISTS (SELECT 1 FROM path WHERE strPath = ?)", (p, p)))
        stmts.append((
            "UPDATE path SET strContent = ?, strScraper = 'metadata.local', strHash = NULL, scanRecursive = ?, useFolderNames = 0,"
            " strSettings = '', noUpdate = 0, exclude = 0 WHERE strPath = ?", (content, recurse, p)))  # fmt: skip
    database(only(os.path.join(user, "Database", "MyVideos*.db")), stmts)

    target = os.path.join(home, "addons", SERVICE)
    shutil.rmtree(target, ignore_errors=True)
    shutil.copytree(os.path.join(os.path.dirname(os.path.abspath(__file__)), SERVICE), target)
    now = time.strftime("%Y-%m-%d %H:%M:%S")
    add = "INSERT OR IGNORE INTO installed (addonID, enabled, installDate) VALUES (?, 1, ?)"
    stmts = [(add, (x, now)) for x in (SERVICE, *OFF)]
    stmts.append(("UPDATE installed SET enabled = 1, disabledReason = 0 WHERE addonID = ?", (SERVICE,)))
    # 1: switched off by the user
    stmts += [("UPDATE installed SET enabled = 0, disabledReason = 1 WHERE addonID = ?", (x,)) for x in OFF]
    database(only(os.path.join(user, "Database", "Addons*.db")), stmts)


main()
