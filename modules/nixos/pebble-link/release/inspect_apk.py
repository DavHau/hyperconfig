"""inspect_apk [--signed] APK: what the APK is, as JSON. Runs without any rights; ./release.py judges."""

import json
import re
import subprocess
import sys
import zipfile

STAMP = "assets/pebble-link.json"


def badging(text):
    m = re.match(r"package: name='([^']*)' versionCode='([0-9]+)' ", text)
    if not m:
        sys.exit("no package line in the manifest")
    return {"package": m[1], "versionCode": int(m[2])}


def signers(text):
    return sorted(set(re.findall(r"^.*[Ss]igner.* certificate SHA-256 digest: ([0-9a-f]{64})$", text, re.M)))


def stamp(apk):
    with zipfile.ZipFile(apk) as z:
        if [i.filename for i in z.infolist()].count(STAMP) != 1:
            sys.exit(f"not exactly one {STAMP}")
        with z.open(STAMP) as f:
            return json.loads(f.read(1 << 16))


def out(*argv):
    return subprocess.run(argv, check=True, stdout=subprocess.PIPE, text=True).stdout


def main():
    *flags, apk = sys.argv[1:]
    info = {**badging(out("aapt2", "dump", "badging", apk)), "stamp": stamp(apk)}
    if flags == ["--signed"]:
        info["signers"] = signers(out("apksigner", "verify", "--print-certs", apk))
    json.dump(info, sys.stdout)


if __name__ == "__main__":
    main()
