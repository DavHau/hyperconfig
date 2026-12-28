"""Puts address, token and first rows into the phone script of a watch app that has the mark below.

The daemon does it for a declared app with `preset` (pebble_linkd.py); pebblectl does not show the result.
By hand, for a trial before a deploy:

  preset.py IN.pbw OUT.pbw URL FAVOURITES.json < token

The result holds the token: a private place, deleted after the installation, never the Nix store or the repository.
"""

import json
import os
import re
import sys
import zipfile

MARK = b'"@WATCH_PRESET@"'
SCRIPT = "pebble-js-app.js"


def check_favourites(rows):
    if not isinstance(rows, list) or not all(
        isinstance(r, dict) and set(r) == {"entity_id", "name"} and all(isinstance(v, str) for v in r.values())
        and re.fullmatch(r"[a-z_]+\.[a-z0-9_]+", r["entity_id"]) for r in rows
    ):
        raise ValueError('favourites: a list of {"entity_id": "light.x", "name": "X"}')


def stamp(source, target, url, token, favourites):
    """Same input, same bytes: the declared watch compares hashes. `target` must not exist."""
    if not re.fullmatch(r"https://[a-z0-9.-]+(:\d+)?", url):
        raise ValueError("the address must be https://host")
    if not re.fullmatch(r"[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+", token):
        raise ValueError("that is no long-lived access token")
    check_favourites(favourites)
    # ASCII only, so it is valid JavaScript as well
    value = json.dumps({"url": url, "token": token, "favourites": favourites}, sort_keys=True).encode()
    with zipfile.ZipFile(source) as src:
        files = [(info, src.read(info)) for info in src.infolist()]
    if [data.count(MARK) for info, data in files if info.filename == SCRIPT] != [1]:
        raise ValueError("the app has no place for a preset")
    fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as f, zipfile.ZipFile(f, "w") as dst:
        for info, data in files:
            dst.writestr(info, data.replace(MARK, value) if info.filename == SCRIPT else data)


if __name__ == "__main__":
    if len(sys.argv) != 5:
        sys.exit(__doc__)
    with open(sys.argv[4]) as rows:
        stamp(sys.argv[1], sys.argv[2], sys.argv[3], sys.stdin.read().strip(), json.load(rows))
