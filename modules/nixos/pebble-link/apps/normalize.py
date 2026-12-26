"""normalize.py IN.pbw OUT.pbw: the same archive without build times, files in a fixed order.

Stored, not compressed: another zlib would change the hash and with it reinstall the app.
"""

import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as src, zipfile.ZipFile(sys.argv[2], "w") as dst:
    for name in sorted(src.namelist()):
        info = zipfile.ZipInfo(name, (1980, 1, 1, 0, 0, 0))
        info.external_attr = 0o644 << 16
        dst.writestr(info, src.read(name))
