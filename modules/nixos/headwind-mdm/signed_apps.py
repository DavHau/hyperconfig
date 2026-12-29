"""signed_apps SETTINGS: for each app that this host signs itself (./server.nix, `signedApps`), checks the
newest APK, copies it to Headwind's files/ and tells the phones. Nothing new: changes nothing.

An app whose file is missing or wrong keeps what the phones were told before; the others go on."""

import json
import os
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path


class Wrong(Exception):
    pass


def out(*argv):
    return subprocess.run(argv, check=True, stdout=subprocess.PIPE, text=True).stdout


def inspect(apk):
    m = re.match(r"package: name='([^']*)' versionCode='([0-9]+)' versionName='([^']*)'", out("aapt2", "dump", "badging", str(apk)))
    if not m:
        raise Wrong("no package line in the manifest")
    certs = re.findall(r"^.*[Ss]igner.* certificate SHA-256 digest: ([0-9a-f]{64})$", out("apksigner", "verify", "--print-certs", str(apk)), re.M)
    return m[1], int(m[2]), m[3], set(certs)


def assets(apk, names):
    with zipfile.ZipFile(apk) as z:
        have = [i.filename for i in z.infolist()]
        for name in names:
            if have.count(name) != 1:
                raise Wrong(f"not exactly one {name}")
        return {name: json.loads(z.read(name)) for name in names}


def holds(want, have):
    return isinstance(have, dict) and all(have.get(k) == v for k, v in want.items())


def newest(package, app):
    """The highest versionCode among the files; one that is not this app is an error, not a lower choice."""
    found = []
    for apk in Path(app["directory"]).glob(f"{app['prefix']}-[0-9]*.apk"):
        name, code, version, certs = inspect(apk)
        if name != package:
            raise Wrong(f"{apk.name} is {name}")
        if certs != {app["certSha256"]}:
            raise Wrong(f"{apk.name} has another signer")
        have = assets(apk, app["assets"])
        if not all(holds(want, have[n]) for n, want in app["assets"].items()):
            raise Wrong(f"{apk.name} belongs to somebody else")
        if not re.fullmatch(r"[A-Za-z0-9._+-]+", version):
            raise Wrong(f"{apk.name} has an odd version name")
        found.append((code, version, apk))
    if not found:
        raise Wrong(f"no {app['prefix']}-*.apk in {app['directory']}")
    return max(found)


def hand_over(package, app, settings):
    code, version, apk = newest(package, app)
    target = Path(settings["files"]) / f"{package}_{code}.apk"
    if not (target.exists() and target.read_bytes() == apk.read_bytes()):
        tmp = target.with_name(f".{target.name}.new")
        shutil.copyfile(apk, tmp)
        os.replace(tmp, target)
    subprocess.run(
        [*settings["psql"], "-v", f"version={version}", "-v", f"code={code}", "-v", f"url={settings['url']}/{target.name}", "-f", app["sql"]],
        check=True, stdout=subprocess.DEVNULL,
    )
    # Only now: the phones no longer ask for them.
    for old in target.parent.glob(f"{package}_[0-9]*.apk"):
        if old != target:
            old.unlink()
    print(f"{package}: version {version} ({code})")


def main():
    settings = json.loads(Path(sys.argv[1]).read_text())
    failed = False
    for package, app in settings["apps"].items():
        try:
            hand_over(package, app, settings)
        except (Wrong, OSError, ValueError, zipfile.BadZipFile, subprocess.CalledProcessError) as e:
            failed = True
            print(f"{package}: not handed over: {e}", file=sys.stderr)
    sys.exit(failed)


if __name__ == "__main__":
    main()
