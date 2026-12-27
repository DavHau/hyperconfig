"""Puts the relay's address and token into the built watch app (./mouse.nix).

Usage: stamp-mouse.py <tv-mouse.pbw> <out.pbw> [url] < token

The result holds a secret: write it to a private place, delete it after the
installation, never into the Nix store or the repository.
"""

import os
import re
import sys
import zipfile

token = sys.stdin.read().strip()
url = sys.argv[3] if len(sys.argv) > 3 else "wss://tv-mouse.davhau.fyi/"
if not re.fullmatch(r"[0-9a-f]{64}", token) or not re.fullmatch(r"wss://[a-z0-9.:-]+/", url):
    sys.exit("no usable token or address")
fd = os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
with zipfile.ZipFile(sys.argv[1]) as src, os.fdopen(fd, "wb") as f, zipfile.ZipFile(f, "w") as dst:
    for info in src.infolist():
        data = src.read(info)
        if info.filename == "pebble-js-app.js":
            for mark, value in ((b"@TV_RELAY_URL@", url), (b"@TV_RELAY_TOKEN@", token)):
                assert data.count(mark) == 1, mark
                data = data.replace(mark, value.encode())
        dst.writestr(info, data)
