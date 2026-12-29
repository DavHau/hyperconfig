"""What an APK from a stranger is: 8 bytes length and the file on stdin's socket, one line of JSON back.

Runs in a unit of its own with a throwaway user, no network and no files (./phone-access.nix), because aapt2 and
apksigner parse whatever they are given."""

import hashlib
import json
import os
import re
import socket
import struct
import subprocess
import tempfile


class Bad(Exception):
    pass


def out(*argv):
    r = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace", timeout=200)
    if r.returncode:
        raise Bad("no valid signature" if argv[0] == "apksigner" else "not an APK")
    return r.stdout


def look(path):
    badging = out("aapt2", "dump", "badging", path)
    first = badging.split("\n", 1)[0]
    m = re.match(r"package: name='([^']*)' versionCode='([0-9]{1,12})' versionName='([^']*)'", first)
    if not m:
        raise Bad("no package, version code and version name in the manifest")
    if re.search(r" split='", first):
        raise Bad("only a part of an app (split APK): get the complete one")
    signers = set()
    for line in out("apksigner", "verify", "--print-certs", path).split("\n"):
        # Google's source stamp is a second signature about where the file was made, not whose it is.
        s = re.fullmatch(r"(?!Source Stamp).*[Ss]igner.* certificate SHA-256 digest: ([0-9a-f]{64})", line)
        if s:
            signers.add(s[1])
    if not signers:
        raise Bad("no valid signature")
    signer = min(signers) if len(signers) == 1 else hashlib.sha256(" ".join(sorted(signers)).encode()).hexdigest()
    return {"package": m[1], "code": int(m[2]), "version": m[3], "signer": signer}


def main():
    conn = socket.socket(fileno=os.dup(0))
    conn.settimeout(60)
    stream = conn.makefile("rb")
    [size] = struct.unpack(">Q", stream.read(8))
    digest = hashlib.sha256()
    with tempfile.NamedTemporaryFile(suffix=".apk") as f:
        while size:
            data = stream.read(min(size, 1 << 20))
            if not data:
                return
            digest.update(data)
            f.write(data)
            size -= len(data)
        f.flush()
        try:
            result = {**look(f.name), "sha256": digest.hexdigest()}
        except (Bad, subprocess.TimeoutExpired) as e:
            result = {"error": str(e) if isinstance(e, Bad) else "checking it took too long"}
    conn.sendall(json.dumps(result).encode() + b"\n")


if __name__ == "__main__":
    main()
