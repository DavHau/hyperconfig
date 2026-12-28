"""pebble-workshop: build faces and apps for a Pebble Time 2, try them on an emulated watch, put them on the real one.

The project is a directory (default ~/fleet/pebble, else $PEBBLE_PROJECT):
  watch.nix       what is on the watch
  faces/<name>/   one directory per face or app with its source
  shots/          pictures of the emulated watch

  init                 make the project with an example face
  new NAME             another face, a copy of the example (--from ahead: the one with weather)
  build [NAME ...]     compile (default: all)
  try NAME             compile, run on the emulated watch, picture in shots/NAME.png
  plan                 what `apply` would change on the real watch
  apply                put watch.nix on the real watch
  shot [FILE]          picture of the real watch
  undo                 the real watch back to the state before the last apply
  history              the applied states
  emu ...              drive the emulated watch: start, stop, or any command of pebble-emu
  firmware ...         PebbleOS itself: status, official, patches, tree, build, try, gate, flash

Everything compiles in the caller's own session, so its memory and CPU limits hold.
"""

import argparse
import contextlib
import fcntl
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
import uuid
import zipfile
from pathlib import Path

import gate

E = os.environ
if "WORKSHOP_TEST_PATH" in E:  # ./test_workshop.py: a scripted emulator
    E["PATH"] = f"{E['WORKSHOP_TEST_PATH']}:{E['PATH']}"
SHARE = Path(E["WORKSHOP_SHARE"])
PROJECT = Path(E.get("PEBBLE_PROJECT") or Path.home() / "fleet/pebble")
STATE = Path(E.get("PEBBLE_WORKSHOP_STATE") or Path.home() / ".local/state/pebble-workshop")
FIRMWARE = Path(E.get("PEBBLE_FIRMWARE_DIR") or "/var/lib/pebble-firmware")
EMU_STATE = Path(E.get("PEBBLE_EMU_STATE") or f"/dev/shm/pebble-workshop-{os.getuid()}")
KEEP = 20  # applied states
EMU_HOURS = 2
MIN_BATTERY = 40
WORKOUT = "fef82c82-7176-4e22-88de-35a3fc18d43f"  # PebbleOS' own Workout app
CRASH = re.compile(rb"App fault|Lockup|HARD FAULT|crashed|ASSERT", re.I)
NAME = re.compile(r"[a-z][a-z0-9-]{0,30}")
TAG = re.compile(r"v\d+\.\d+(\.\d+)?")
RELEASES = "https://api.github.com/repos/coredevices/PebbleOS/releases/tags/"


def say(text):
    print(text, file=sys.stderr, flush=True)


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def load(path, default):
    return json.loads(path.read_text()) if path.exists() else default


def store(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(f".{os.getpid()}.tmp")
    tmp.write_text(json.dumps(value, indent=1) + "\n")
    tmp.replace(path)


@contextlib.contextmanager
def lock(name):
    """Two agents at once: the second one waits."""
    STATE.mkdir(parents=True, exist_ok=True)
    with open(STATE / f"{name}.lock", "w") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            say(f"waiting: another {name} is running")
            fcntl.flock(f, fcntl.LOCK_EX)
        yield


# --- project and builds


def faces():
    return sorted(d.name for d in (PROJECT / "faces").glob("*/") if (d / "package.json").exists())


def init(a):
    # `shot` may have made shots/ before
    if PROJECT.exists() and {p.name for p in PROJECT.iterdir()} - {"shots", "result"}:
        sys.exit(f"{PROJECT} has files already; nothing changed. The template to copy from: {SHARE}/template")
    PROJECT.mkdir(parents=True, exist_ok=True)
    for p in (SHARE / "template").iterdir():
        if p.is_dir():
            shutil.copytree(p, PROJECT / p.name, copy_function=shutil.copyfile)
            writable(PROJECT / p.name)
        else:
            shutil.copyfile(p, PROJECT / p.name)
    fresh_uuid(PROJECT / "faces/example")
    print(f"made {PROJECT}; next: pebble-workshop try example")


def writable(top):
    for p in [top, *top.rglob("*")]:
        p.chmod(0o755 if p.is_dir() else 0o644)


def fresh_uuid(face, name=None):
    p = face / "package.json"
    doc = json.loads(p.read_text())
    doc["pebble"]["uuid"] = str(uuid.uuid4())
    if name:
        doc["name"] = name
        doc["pebble"]["displayName"] = name.replace("-", " ").title()
    p.write_text(json.dumps(doc, indent=2) + "\n")


def new(a):
    if not NAME.fullmatch(a.name):
        sys.exit("a name is lower case letters, digits and dashes")
    target = PROJECT / "faces" / a.name
    if target.exists():
        sys.exit(f"{target} is there already")
    shutil.copytree(SHARE / ("template/faces/example" if a.source == "example" else f"sources/{a.source}"), target, copy_function=shutil.copyfile)
    writable(target)
    fresh_uuid(target, a.name)
    print(f"made {target}; next: change it, then pebble-workshop try {a.name}")


def digest(top):
    h = hashlib.sha256(E["WORKSHOP_SDK"].encode())
    for p in sorted(top.rglob("*")):
        if p.is_file() and "build" not in p.relative_to(top).parts:
            h.update(f"{p.relative_to(top)}\0{sha256(p)}\n".encode())
    return h.hexdigest()


def build(name):
    """The .pbw of a face; the same source gives the same bytes, here and in hyperconfig's buildPebbleApp."""
    source = PROJECT / "faces" / name
    if name not in faces():
        sys.exit(f"no face {name} in {PROJECT}/faces; there are: {', '.join(faces()) or 'none'}")
    if json.loads((source / "package.json").read_text())["pebble"].get("enableMultiJS"):
        sys.exit(f"{name}: enableMultiJS is not supported here: one script, src/js/pebble-js-app.js")
    done = load(STATE / "builds.json", {})
    key = digest(source)
    if (known := done.get(name)) and known["source"] == key and (out := STATE / "pbw" / known["sha256"] / f"{name}.pbw").exists():
        return out
    t = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="pebble-") as tmp:
        work = Path(tmp) / name
        shutil.copytree(source, work, ignore=shutil.ignore_patterns("build"))
        writable(work)
        env = {
            "PATH": E["WORKSHOP_PATH"], "HOME": tmp, "TMPDIR": tmp, "LANG": "C.UTF-8", "CC": f"arm-none-eabi-gcc -ffile-prefix-map={work}=/app", "AR": "arm-none-eabi-ar",
            "NOCLIMB": "1", "PYTHONHASHSEED": "0", "PYTHONDONTWRITEBYTECODE": "1", "SOURCE_DATE_EPOCH": "315619200",
        }
        r = subprocess.run([E["WORKSHOP_PYTHON"], f"{E['WORKSHOP_SDK']}/waf", "configure", "build"], cwd=work, env=env, capture_output=True, text=True)
        made = list((work / "build").glob("*.pbw"))
        if r.returncode or len(made) != 1:
            text = r.stdout + r.stderr
            # waf runs the compiler in build/
            say(text[-6000:].replace(str(work), str(source)).replace("../src/", f"{source}/src/"))
            sys.exit(f"{name}: does not compile")
        normal = Path(tmp) / "out.pbw"
        subprocess.run([sys.executable, SHARE / "normalize.py", made[0], normal], check=True)
        sha = sha256(normal)
        out = STATE / "pbw" / sha / f"{name}.pbw"
        out.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(normal, out)
    with lock("record"):
        done = load(STATE / "builds.json", {})
        done[name] = {"source": key, "sha256": sha}
        store(STATE / "builds.json", done)
    say(f"{name}: built in {time.monotonic() - t:.1f} s, {out.stat().st_size} bytes")
    return out


# --- emulated watch


def emu_env():
    port = load(EMU_STATE / "port.json", None) or int(E.get("PEBBLE_EMU_PORT_BASE", 14344))
    return {**E, "PEBBLE_EMU_STATE": str(EMU_STATE), "PEBBLE_EMU_PORT_BASE": str(port)}


def emu(*args, check=True, **kw):
    return subprocess.run(["pebble-emu", *map(str, args)], env=emu_env(), check=check, **kw)


def emu_running():
    return EMU_STATE.exists() and emu("status", check=False, capture_output=True).returncode == 0


def free_port():
    import socket

    for base in range(int(E.get("PEBBLE_EMU_PORT_BASE", 14344)), 65000, 10):
        with contextlib.suppress(OSError), socket.socket() as a, socket.socket() as b:
            a.bind(("127.0.0.1", base))
            b.bind(("127.0.0.1", base + 1))
            return base
    sys.exit("no free port for the emulated watch")


def emu_start(images=None):
    emu_stop()
    EMU_STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    store(EMU_STATE / "port.json", free_port())
    with open(EMU_STATE / "run.log", "wb") as log:
        # Its own session: it outlives this command, but not the caller's unit, nor EMU_HOURS.
        subprocess.Popen(["timeout", f"{EMU_HOURS}h", "pebble-emu", "run", "--fresh", *(["--images", str(images)] if images else [])],
                         env=emu_env(), stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
    if emu("wait", "--timeout", "90", check=False).returncode:
        sys.exit(f"the emulated watch did not start: {(EMU_STATE / 'run.log').read_text()[-1500:]}")
    subprocess.run(["pebble-phone", "health-on"], env=emu_env(), check=True, stdout=subprocess.DEVNULL, timeout=60)


def emu_stop():
    if emu_running():
        emu("stop", check=False, capture_output=True)
        end = time.monotonic() + 10
        while emu_running() and time.monotonic() < end:
            time.sleep(0.1)


def crashes():
    log = EMU_STATE / "console.log"
    return len(CRASH.findall(log.read_bytes())) if log.exists() else 0


def picture(pbw, out, extra=(), start=True):
    """Runs the app with a sample phone: clock 10:08, battery, heart rate, weather for its own script."""
    if not emu_running():
        if not start:
            sys.exit("the emulated watch ended")
        say("starting the emulated watch")
        emu_start()
    before = crashes()
    out.parent.mkdir(parents=True, exist_ok=True)
    out.unlink(missing_ok=True)
    r = subprocess.run(["pebble-face-shot", str(pbw), str(out), *extra], env=emu_env(), capture_output=True, text=True, timeout=400)
    if r.returncode or not out.exists():
        console = (EMU_STATE / "console.log").read_text(errors="replace")[-2500:]
        sys.exit(f"it did not run on the emulated watch:\n{(r.stdout + r.stderr)[-3000:]}\n--- its log ({EMU_STATE}/console.log):\n{console}\n"
                 "start afresh with: pebble-workshop emu start")
    if crashes() != before:
        sys.exit(f"it CRASHED on the emulated watch; see {EMU_STATE}/console.log")
    return r.stdout


def try_(a):
    pbw = Path(a.name).resolve() if a.name.endswith(".pbw") else build(a.name)
    out = Path(a.output).resolve() if a.output else PROJECT / "shots" / f"{pbw.stem}.png"
    if not pbw.is_file():
        sys.exit(f"no file {pbw}")
    sha = sha256(pbw)
    with lock("emulator"):
        t = time.monotonic()
        log = picture(pbw, out, a.extra)
    if a.verbose:
        say(log)
    with lock("record"):
        store(STATE / "tried.json", ([sha] + load(STATE / "tried.json", []))[:200])
    print(f"{out}\nran {time.monotonic() - t:.1f} s without a crash. Look at the picture: only that shows whether it is right.")


def emu_command(a):
    if a.args[:1] == ["start"]:
        with lock("emulator"):
            emu_start(*a.args[1:2])
        print(json.dumps({"state": str(EMU_STATE), "port_base": load(EMU_STATE / "port.json", None), "ends_after_hours": EMU_HOURS}))
    elif a.args == ["stop"]:
        with lock("emulator"):
            emu_stop()
    elif not emu_running():
        sys.exit("no emulated watch is running: pebble-workshop emu start")
    else:
        sys.exit(emu(*a.args, check=False).returncode)


# --- the real watch


def ctl(*args, quiet=False):
    """pebblectl: its exit code and its answer."""
    r = subprocess.run(["pebblectl", *map(str, args)], stdout=subprocess.PIPE, stderr=subprocess.PIPE if quiet else None, text=True)
    try:
        return r.returncode, json.loads(r.stdout)
    except ValueError:
        return r.returncode or 1, None


def status():
    code, s = ctl("status")
    if code or not s:
        sys.exit("no answer from the phone (above: why); nothing was changed")
    return s


def connected(s):
    w = [x for x in s["watches"] if x["state"] == "connected"]
    if len(w) != 1:
        sys.exit("the watch is not connected to the phone; nothing was changed")
    return w[0]


def declared():
    """watch.nix as the JSON pebblectl takes. `apps`: the project's faces, compiled, and the ready-made ones."""
    file = PROJECT / "watch.nix"
    if not file.exists():
        sys.exit(f"no {file}: pebble-workshop init")
    apps = {p.name: str(p) for p in sorted((SHARE / "apps").iterdir())}
    text = file.read_text()
    for name in faces():
        # only what it names: a half-finished face must not stop the others
        if re.search(rf"(?<![\w-]){re.escape(name)}(?![\w-])", text):
            apps[name] = str(build(name).parent)
    expr = "{ file, apps }: import (/. + file) { apps = builtins.fromJSON apps; }"
    r = subprocess.run(["nix-instantiate", "--eval", "--strict", "--json", "--store", "dummy://", "-E", expr,
                        "--argstr", "file", str(file), "--argstr", "apps", json.dumps(apps)], capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"{file}: {r.stderr.strip()[-3000:]}")
    doc = json.loads(r.stdout)
    for name, app in doc.get("apps", {}).items():
        app["pbw"] = str(keep(name, app["pbw"]))
    return doc


def keep(name, pbw):
    """Our own copy: a ready-made app leaves the store with the next system, and `undo` still needs it then."""
    if not Path(pbw).is_file():
        sys.exit(f"apps.{name}: no file {pbw}")
    if Path(pbw).is_relative_to(STATE):
        return pbw
    out = STATE / "pbw" / sha256(pbw) / Path(pbw).name
    if not out.exists():
        out.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(pbw, out)
    return out


def write_result(doc):
    """A file named after its content, so that nobody changes it under a running `apply`.
    pebblectl's default file links to a copy of the latest: plain `pebblectl plan` means the same."""
    latest = STATE / "result.json"
    link = PROJECT / "result"
    with lock("record"):
        store(latest, doc)
        if link.is_symlink() or not link.exists():
            link.unlink(missing_ok=True)
            link.symlink_to(latest)
        out = STATE / "docs" / f"{sha256(latest)}.json"
        store(out, doc)
    return out


def plan(a):
    code, report = ctl("plan", write_result(declared()), *overwrite(a))
    print(json.dumps(report, indent=2, ensure_ascii=False))
    if code == 0:
        say("the watch is as declared")
    sys.exit(code)


def overwrite(a):
    return [x for item in a.overwrite for x in ("--overwrite", item)]


def untried(doc):
    """What `try` takes for each app that did not run on the emulated watch in this version; the ready-made ones did."""
    known = set(load(STATE / "tried.json", [])) | {sha256(p) for p in (SHARE / "apps").glob("*/*.pbw")}
    ours = {b["sha256"]: name for name, b in load(STATE / "builds.json", {}).items()}
    return [ours.get(sha, app["pbw"]) for app in doc.get("apps", {}).values() if (sha := sha256(app["pbw"])) not in known]


def ready():
    """The phone's status, if the watch may be changed now."""
    s = status()
    if connected(s).get("runningApp") == WORKOUT:
        sys.exit("a workout is running on the watch, and a change would close its app; nothing was changed. Try again after it.")
    return s


def send(file, *extra):
    s = ready()
    code, report = ctl("apply", file, *extra)
    print(json.dumps(report, indent=2, ensure_ascii=False))
    return code, s


def apply(a):
    with lock("apply"):
        doc = declared()
        if (missing := untried(doc)) and not a.untested:
            sys.exit(f"not yet run on the emulated watch in this version: {', '.join(missing)}. First: pebble-workshop try {missing[0]}")
        index = load(STATE / "history.json", {"states": [], "current": None})
        extra = [*overwrite(a), *(["--watch-was-reset", a.watch_was_reset] if a.watch_was_reset else [])]
        code, before = send(write_result(doc), *extra)
        if index["current"] is None and not index.get("failed"):
            index["faceBefore"] = (before.get("activeFace") or {}).get("uuid")
        now = next((s for s in index["states"] if s["id"] == index["current"]), None)
        if code in (0, 3):
            index["failed"] = False
            if not now or now["doc"] != doc:
                n = max([s["id"] for s in index["states"]], default=0) + 1
                index["states"] = [*index["states"], {"id": n, "time": time.strftime("%F %T"), "doc": doc, "previous": index["current"] or 0}][-KEEP:]
                index["current"] = n
        else:
            index["failed"] = True
        store(STATE / "history.json", index)
        prune(index)
    if code == 0:
        say("on the watch. Now look at it: pebble-workshop shot. Back: pebble-workshop undo")
    elif code == 3:
        say("on the watch, but `by hand` above was changed on the watch or phone and left alone: ask, then put it into watch.nix or --overwrite it")
    else:
        say("FAILED, see above. Back to the state before: pebble-workshop undo")
    sys.exit(code)


def undo(a):
    with lock("apply"):
        index = load(STATE / "history.json", {"states": [], "current": None})
        states = {s["id"]: s for s in index["states"]}
        now = states.get(index["current"])
        # A failed apply is no state of its own: back to the last good one.
        target = (index["current"] or 0) if index.get("failed") else now and now["previous"]
        if target is None:
            sys.exit("nothing was applied from here yet, so there is nothing to go back to")
        if target:
            if target not in states:
                sys.exit("the state before that is no longer kept (see: pebble-workshop history)")
            code, _ = send(write_result(states[target]["doc"]))
        elif index.get("faceBefore"):
            ready()
            code, _ = ctl("face", index["faceBefore"])
        else:
            sys.exit("the state before the first apply is not known")
        if code in (0, 3):
            index |= {"current": target or None, "failed": False}
            store(STATE / "history.json", index)
            print(f"the watch is back at {'state %d of %s' % (target, states[target]['time']) if target else 'the face it had before the first apply'}. "
                  "A setting or app that only the newer state had stays on the watch. "
                  "watch.nix and the sources still hold the newer version: take it back with git, or the next apply brings it again.")
    sys.exit(code)


def history(a):
    index = load(STATE / "history.json", {"states": [], "current": None})
    for s in index["states"]:
        apps = ", ".join(sorted(s["doc"].get("apps", {})))
        print(f"{'*' if s['id'] == index['current'] else ' '} {s['id']}  {s['time']}  face {s['doc'].get('face', '-')}; apps: {apps}")
    if not index["states"]:
        print("nothing applied yet")


def prune(index):
    """Builds that no kept state and no latest build needs."""
    used = {b["sha256"] for b in load(STATE / "builds.json", {}).values()}
    used |= {Path(app["pbw"]).parent.name for s in index["states"] for app in s["doc"].get("apps", {}).values()}
    for d in (STATE / "pbw").glob("*/"):
        if d.name not in used and time.time() - d.stat().st_mtime > 86400:
            shutil.rmtree(d)
    for f in (STATE / "docs").glob("*"):
        if time.time() - f.stat().st_mtime > 86400:
            f.unlink()


def shot(a):
    out = Path(a.file).resolve() if a.file else PROJECT / "shots/watch.png"
    out.parent.mkdir(parents=True, exist_ok=True)
    code, _ = ctl("screenshot", out)
    print(out if code == 0 else "no picture")
    sys.exit(code)


# --- firmware


def pinned():
    return json.loads((SHARE / "firmware.json").read_text())


def release(tag):
    if not TAG.fullmatch(tag):
        sys.exit(f"{tag}: a release looks like v4.48.4")
    with urllib.request.urlopen(RELEASES + tag, timeout=30) as r:
        return {x["name"]: x for x in json.load(r)["assets"]}


def official(tag, board):
    """The maker's own bundle, checked against the digest of its release."""
    p = pinned()
    name = f"normal_{board}_{tag}.pbz"
    if (tag, board) == (p["tag"], p["board"]):
        return Path(p["bundle"])
    asset = release(tag).get(name)
    if not asset:
        sys.exit(f"release {tag} has no {name}")
    out = FIRMWARE / "official" / name
    out.parent.mkdir(parents=True, exist_ok=True)
    if not out.exists():
        with urllib.request.urlopen(asset["browser_download_url"], timeout=60) as r:
            out.write_bytes(r.read(32 << 20))
    if f"sha256:{sha256(out)}" != asset["digest"]:
        out.unlink()
        sys.exit(f"{name} does not have the digest of its release; deleted")
    return out


def check_bundle(bundle, tested, board):
    bad, tag = gate.check(bundle, board, tested)
    if not tested and not bad and sha256(bundle) != sha256(official(tag, board)):
        bad.append("this is not the maker's file of that release")
    for b in bad:
        print("REFUSED:", b)
    print("gate failed" if bad else f"gate passed: {tag} for {board}")
    if bad:
        sys.exit(1)
    return tag


def fw_status(a):
    w, p = connected(status()), pinned()
    print(json.dumps({k: w.get(k) for k in ("firmware", "board", "battery", "recoveryFirmware")} | {"officialHere": p["tag"]}, indent=2))


def fw_official(a):
    print(official(a.tag or pinned()["tag"], a.board))


def fw_gate(a):
    check_bundle(a.bundle, a.tested, a.board)


def fw_flash(a):
    # Checked and sent is our own copy, whatever happens to the file meanwhile.
    with lock("apply"), tempfile.TemporaryDirectory(prefix="pebble-") as tmp:
        bundle = Path(tmp) / "firmware.pbz"
        try:
            shutil.copyfile(a.bundle, bundle)
        except OSError as e:
            sys.exit(f"no bundle: {e}")
        flash(bundle, a.tested, a.owner_told)


def flash(bundle, tested, owner_told):
    def look():
        code, s = ctl("status", quiet=True)
        return next((w for w in (s or {}).get("watches", []) if w["state"] == "connected"), {}) if code == 0 else {}

    w = connected(status())
    if (w.get("battery") or 0) < MIN_BATTERY:
        sys.exit(f"battery at {w.get('battery')} %, at least {MIN_BATTERY} % needed; nothing was sent")
    if not w.get("recoveryFirmware"):
        sys.exit("the watch reports no recovery firmware, so there would be no way back; nothing was sent")
    if w.get("runningApp") == WORKOUT:
        sys.exit("a workout is running on the watch; nothing was sent")
    tag = check_bundle(bundle, tested, w["board"])
    if not owner_told:
        sys.exit(f"ready: {w['firmware']} -> {tag}, about 3 minutes, the watch restarts by itself and must stay near the phone.\n"
                 "Nothing was sent. Tell its owner, then repeat with --owner-told")
    say(f"sending {tag}")
    code, _ = ctl("flash", bundle)
    if code and w["firmware"] == tag:
        sys.exit(f"FAILED (pebblectl exit {code}): it runs {tag} as before")
    end = time.monotonic() + 300
    while time.monotonic() < end:
        if (now := look()) and now.get("firmware") == tag:
            print(f"the watch runs {tag}, battery {now.get('battery')} %. Next: pebble-workshop plan, and look at it again in 20 minutes.")
            return
        time.sleep(1)
    sys.exit(f"FAILED: wanted {tag}, the watch says {look().get('firmware', 'nothing')} (pebblectl exit {code}). It keeps its old firmware or starts recovery by itself.")


def fw_patches(a):
    print((SHARE / "firmware-patches/README.md").read_text())


def fw_tree(a):
    tag, tree = a.tag or pinned()["tag"], FIRMWARE / a.name
    if tree.exists():
        sys.exit(f"{tree} is there already: work in it, or delete it")
    patches = sorted((SHARE / "firmware-patches").glob("*.patch"))[: a.patches]
    git = ["git", "-c", "user.name=pebble-workshop", "-c", "user.email=pebble-workshop@localhost"]
    subprocess.run([*git, "clone", "--depth", "1", "--branch", tag, "https://github.com/coredevices/PebbleOS", str(tree)], check=True)
    subprocess.run([*git, "submodule", "update", "--init", "--recursive", "--depth", "1", "--jobs", "4"], cwd=tree, check=True)
    if patches:
        subprocess.run([*git, "am", *map(str, patches)], cwd=tree, check=True)
    print(f"{tree}: {tag} with {len(patches)} patches. Commit every change there: the version comes from git.")


def fw_build(a):
    out = FIRMWARE / "out" / f"{a.name}-{a.what}"
    sys.exit(subprocess.run(["bash", str(SHARE / "firmware-build.sh"), a.what, str(FIRMWARE / a.name), str(out)],
                            env={**E, "FIRMWARE_DIR": str(FIRMWARE), "GCROOTS": str(STATE / "gcroots"), "BOARD": a.board}).returncode)


def fw_try(a):
    """Boots the images, runs a face, presses buttons. Without a crash they get the stamp the gate asks for."""
    images = Path(a.images).resolve()
    out = PROJECT / "shots/firmware.png"
    # Our own copy: the stamp is for what ran, also when a build replaces the images meanwhile.
    with lock("emulator"), tempfile.TemporaryDirectory(prefix="pebble-") as tmp:
        ran = Path(tmp) / "images"
        ran.mkdir()
        for name in ("qemu_micro_flash.bin", "qemu_spi_flash.bin"):
            shutil.copyfile(images / name, ran / name)
        (images / "TESTED").unlink(missing_ok=True)  # of an earlier run
        try:
            emu_start(ran)
            picture(SHARE / "apps/ahead/ahead.pbw", out, start=False)
            for step in (["button", "back"], ["button", "select"], ["button", "back"], ["button", "down"]):
                emu(*step)
                time.sleep(1)
            end = time.monotonic() + a.minutes * 60
            while time.monotonic() < end:
                time.sleep(1)
            if crashes() or not emu_running():
                sys.exit(f"CRASHED, see {EMU_STATE}/console.log")
        finally:
            emu_stop()
            if (EMU_STATE / "console.log").exists():
                shutil.copyfile(EMU_STATE / "console.log", images / "console.log")
        gate.stamp(images, ran, a.minutes)
    print(f"no crash; {out}. " + ("Stamped for the gate." if a.minutes >= gate.MINUTES else f"The gate asks for a run with --minutes {gate.MINUTES}."))


def main():
    p = argparse.ArgumentParser(prog="pebble-workshop", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="command", required=True, metavar="command")

    def cmd(name, run, parent=sub):
        c = parent.add_parser(name)
        c.set_defaults(run=run)
        return c

    cmd("init", init)
    c = cmd("new", new)
    c.add_argument("name")
    c.add_argument("--from", dest="source", default="example", choices=["example", *sorted(x.name for x in (SHARE / "sources").iterdir())])
    c = cmd("build", lambda a: [print(build(n)) for n in a.names or faces()])
    c.add_argument("names", nargs="*")
    c = cmd("try", try_)
    c.add_argument("name", help="a face or app in faces/, or a .pbw file")
    c.add_argument("-o", "--output")
    c.add_argument("-v", "--verbose", action="store_true", help="what the app and its phone script said")
    c.add_argument("--history", dest="extra", action="append_const", const="--history", default=[], help="an hour of heart rate before the picture")
    c.add_argument("--offline", dest="extra", action="append_const", const="--offline", help="also a picture without the phone")
    for name, run in (("plan", plan), ("apply", apply)):
        c = cmd(name, run)
        c.add_argument("--overwrite", action="append", default=[], metavar="ITEM", help="take back a change made by hand; `all` for every one")
    c.add_argument("--watch-was-reset", choices=("yes", "no"), help="only when asked for it: what a look at the watch says")
    c.add_argument("--untested", action="store_true", help="also faces that did not run on the emulated watch")
    cmd("shot", shot).add_argument("file", nargs="?")
    cmd("undo", undo)
    cmd("history", history)
    cmd("emu", emu_command).add_argument("args", nargs=argparse.REMAINDER)

    f = sub.add_parser("firmware").add_subparsers(dest="kind", required=True, metavar="kind")
    board = pinned()["board"]
    cmd("status", fw_status, f)
    c = cmd("official", fw_official, f)
    c.add_argument("tag", nargs="?")
    c.add_argument("--board", default=board)
    cmd("patches", fw_patches, f)
    c = cmd("tree", fw_tree, f)
    c.add_argument("name")
    c.add_argument("--tag")
    c.add_argument("--patches", type=int, default=0, metavar="N", help="the first N of `firmware patches`")
    c = cmd("build", fw_build, f)
    c.add_argument("what", choices=["emulator", "watch"])
    c.add_argument("name")
    c.add_argument("--board", default=board)
    c = cmd("try", fw_try, f)
    c.add_argument("images")
    c.add_argument("--minutes", type=float, default=0, help=f"keep it running that long; the gate asks for {gate.MINUTES}")
    for name, run in (("gate", fw_gate), ("flash", fw_flash)):
        c = cmd(name, run, f)
        c.add_argument("bundle")
        c.add_argument("--tested", metavar="IMAGES", help="emulator images of the same commit; without it only the maker's own file passes")
        if name == "gate":
            c.add_argument("--board", default=board, help="what the watch reports")
        else:
            c.add_argument("--owner-told", action="store_true")
    a = p.parse_args()
    a.run(a)


if __name__ == "__main__":
    main()
