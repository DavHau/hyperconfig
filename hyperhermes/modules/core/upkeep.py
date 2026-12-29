"""hermes-upkeep: tells an agent about its own broken jobs and store links (./upkeep.nix).

usage: hermes-upkeep run      root, the timer's pass: message each agent its new faults, once per fault
       hermes-upkeep list     root: every agent's faults as they are now; sends and records nothing
       hermes-upkeep scan     what `run` starts as each agent's own uid: its raw facts as JSON

The facts come from the agent's side and are only ever told to that same agent.
"""
from __future__ import annotations

import hashlib
import json
import os
import pwd
import re
import resource
import select
import signal
import subprocess
import sys
import time

STORE = "/nix/store/"
STORE_RE = re.compile(r"/nix/store/[0-9a-z]{32}-[A-Za-z0-9+._?=-]+")
GENERATION_RE = re.compile(r"(.+)-\d+-link")
HOST_ROOTS = ("/run/current-system", "/run/booted-system", "/etc/", "/nix/var/")
SYSTEMCTL = os.environ.get("HERMES_UPKEEP_SYSTEMCTL", "systemctl")
NIX_STORE = os.environ.get("HERMES_UPKEEP_NIX_STORE", "nix-store")
NOTIFY = os.environ.get("HERMES_UPKEEP_NOTIFY", "/run/current-system/sw/bin/hermes-notify")
STATE_DIR = os.environ.get("STATE_DIRECTORY", "/var/lib/hermes-upkeep")

HOLD = int(os.environ.get("HERMES_UPKEEP_HOLD", 2 * 3600))   # a unit is bad this long before it is told
MIN_SEEN = 3             # ... and in this many passes
FORGET = 2 * 3600        # a fault not seen for this long is over (rare restarts never add up)
AGAIN = 24 * 3600        # one that came back is told again, but at most this often
RETRY = 6 * 3600         # after a message that could not be delivered
MAYBE = 5                # hermes-notify's exit code when the message may have arrived
OUT_LINK_AGE = 3 * 86400  # out-links count for 7 days at the GC: say so before
MAX_LISTED = 25
FULL = 80                # percent of a storage limit
STORAGE = json.loads(os.environ.get("HERMES_UPKEEP_STORAGE", "{}"))   # "" (here) or an ssh host: [directories]
SSH = os.environ.get("HERMES_UPKEEP_SSH", "ssh")
STORAGE_TIMEOUT = 10     # seconds per host
MAX_LINKS = 500          # per directory
MAX_FAULTS = 200
MAX_PATHS = 3000
MAX_OUTPUT = 4 << 20
SCAN_TIMEOUT = 120
MAX_STATE = 20 << 20
MAX_MEMORY = 512 << 20   # of the scan, which counts in root's service


# -- the agent's side: facts, read as its own uid ---------------------------

def chain(path: str) -> dict:
    """Follows path link by link. {"links": [[link, text, mtime]...], "end": path, "exists": bool}"""
    links = []
    for _ in range(40):
        parts, cur, hop = path.split("/")[1:], "", None
        for i, part in enumerate(parts):
            cur = f"{cur}/{part}"
            if os.path.islink(cur):
                text = os.readlink(cur)
                rest = "/".join(parts[i + 1:])
                hop = os.path.normpath(os.path.join(os.path.dirname(cur), text)) + (f"/{rest}" if rest else "")
                links.append([cur, text, os.lstat(cur).st_mtime])
                break
            if cur.startswith(STORE) and cur.count("/") >= 3:
                break   # inside the store nothing changes any more
        if hop is None:
            return {"links": links, "end": path, "exists": os.path.exists(path)}
        path = hop
    return {"links": links, "end": path, "exists": False}


def show_units() -> list[dict]:
    out = subprocess.run(
        [SYSTEMCTL, "--user", "show", "--type=service", "*", "-p", "Id", "-p", "ActiveState", "-p", "SubState",
         "-p", "NRestarts", "-p", "FragmentPath", "-p", "DropInPaths", "-p", "ExecStart"],
        capture_output=True, text=True, timeout=60, check=True).stdout
    units = []
    for block in out.split("\n\n"):
        unit: dict = {"commands": []}
        for line in block.splitlines():
            key, _, value = line.partition("=")
            if key == "ExecStart":
                m = re.search(r"\bpath=(/\S+) ;", value)
                if m:
                    unit["commands"].append(m[1])
            elif key:
                unit[key] = value
        if unit.get("Id"):
            units.append(unit)
    return units


def unit_links(directory: str) -> list[str]:
    """The links among the agent's unit files; enabling one (a link to another file there) is none."""
    found = []
    for top, dirs, files in os.walk(directory):
        if top != directory:
            dirs.clear()
        for n in dirs + files:
            f = f"{top}/{n}"
            if os.path.islink(f) and not os.path.normpath(os.path.join(top, os.readlink(f))).startswith(f"{directory}/"):
                found.append(f)
    return sorted(found)[:MAX_LINKS]


def limits_in(out: str, dirs: list[str]) -> list[dict]:
    """df's lines for /home and then `dirs` ("-" for one that is missing). A directory without a limit of its own
    shows the whole disk, the same size as /home: not the agent's to clean up, left out."""
    lines = out.splitlines()
    if len(lines) != len(dirs) + 1:
        return []
    whole = lines[0].split()[1]
    found = []
    for d, line in zip(dirs, lines[1:]):
        cols = line.split()
        if line == "-" or cols[1] == whole:
            continue
        size, used, avail = (int(x) for x in cols[1:4])
        if used + avail > 0:
            found.append({"dir": d, "size": size, "percent": round(100 * used / (used + avail))})
    return found


def storage() -> list[dict]:
    """How full the agent's own limits are, here and on the machines where it has an account."""
    found = []
    for host, dirs in STORAGE.items():
        script = "for d in /home " + " ".join(dirs) + "; do LC_ALL=C df -Pk \"$d\" 2>/dev/null | sed -n 2p | grep . || echo -; done"
        argv = ["sh", "-c", script]
        if host:
            argv = [SSH, "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ControlPath=none", host, script]
        try:
            # A session of its own: the agent's ssh config may start helpers, which end with it.
            with subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
                                  stdin=subprocess.DEVNULL, start_new_session=True) as p:
                try:
                    out = p.communicate(timeout=STORAGE_TIMEOUT)[0]
                finally:
                    try:
                        os.killpg(p.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
            found += [{"host": host, **x} for x in limits_in(out, dirs)]
        except (OSError, ValueError, IndexError, subprocess.SubprocessError):
            pass    # a machine that is off: its own alerts say so
    return found


def scan() -> dict:
    home = os.path.expanduser("~")
    unit_dirs = [f"{home}/.config/systemd/user", f"{home}/.local/share/systemd/user"]
    units, paths, inside, error = [], [], [], None

    def look(where: str, path: str) -> dict:
        c = chain(path)
        if len(paths) < MAX_PATHS:
            paths.append({"where": where, "path": path, **c})
        return c

    try:
        shown = show_units()
    except (OSError, subprocess.SubprocessError) as exc:
        shown, error = [], f"no answer from the user manager: {type(exc).__name__}"
    for u in shown:
        fragment = u.get("FragmentPath", "")
        names = {u["Id"], re.sub(r"@.*(\.\w+)$", r"@\1", u["Id"])}   # foo@1.service comes from foo@.service
        if not fragment.startswith((f"{home}/", "/run/user/")) \
                and not any(os.path.lexists(f"{d}/{n}") for d in unit_dirs for n in names):
            continue    # the host's own units are the host's
        transient = "/transient/" in fragment
        units.append({"name": u["Id"], "active": u.get("ActiveState"), "restarts": int(u.get("NRestarts") or 0),
                      "transient": transient})
        if transient:
            continue
        hard = set()
        for f in [fragment, *u.get("DropInPaths", "").split()]:
            real = os.path.realpath(f)
            if real.startswith(f"{home}/") and os.path.isfile(real):
                try:
                    with open(real, errors="replace") as fh:
                        lines = [x for x in fh.read(1 << 20).splitlines() if not x.lstrip().startswith(("#", ";"))]
                    hard.update(STORE_RE.findall("\n".join(lines)))
                except OSError:
                    pass
        inside += [(f"unit {u['Id']}", p) for p in
                   [*sorted(hard), *(c for c in u["commands"] if not c.startswith(STORE))][:MAX_LINKS]]
    for f in [f for d in unit_dirs for f in unit_links(d)]:
        look(f"unit file ~{f.removeprefix(home)}", f)
    for d in (".local/bin", "bin", ".nix-profile/bin"):
        directory = f"{home}/{d}"
        if any(os.path.islink(f"{home}/{p}") for p in (d, d.split("/")[0])):
            continue    # a real profile (or a link elsewhere)
        try:
            names = sorted(os.listdir(directory))
        except OSError:
            continue
        for n in [n for n in names if os.path.islink(f"{directory}/{n}")][:MAX_LINKS]:
            look(f"link ~/{d}/{n}", f"{directory}/{n}")
    # What the agent's profiles hold: their active generations.
    profiles, tops = f"{home}/.local/state/nix/profiles", []
    try:
        names = [n for n in sorted(os.listdir(profiles)) if not GENERATION_RE.fullmatch(n)]
    except OSError:
        names = []
    for link in [f"{home}/.nix-profile", *(f"{profiles}/{n}" for n in names[:20])]:
        if os.path.islink(link):
            c = look(f"link ~{link.removeprefix(home)}", link)
            if c["exists"] and through_profile(c["links"]):
                tops.append(c["end"])
    # Last, as they can be many: the cap must not hide the links above.
    for where, p in inside:
        look(where, p)
    blocked = os.path.isdir(f"{home}/.nix-profile") and not os.path.islink(f"{home}/.nix-profile")
    return {"units": units, "paths": paths, "profiles": tops, "profile_blocked": blocked, "error": error,
            "storage": storage()}


def through_profile(links: list) -> bool:
    """Whether the way leads through a profile's active generation, the one root in a home that does not end."""
    for (profile, _, _), (generation, _, _) in zip(links, links[1:]):
        m = GENERATION_RE.fullmatch(generation)
        if m and m[1] == profile and "/.direnv/" not in generation:
            return True
    return False


# -- root's side ------------------------------------------------------------

def path_fault(p: dict, kept: set[str], now: float) -> str | None:
    """Why this command or link will not last, or None."""
    end, links = str(p["end"]), p["links"]
    if not end.startswith(STORE):
        return None
    if not p["exists"]:
        return "its target in /nix/store is gone"
    if through_profile(links) or any(link.startswith(HOST_ROOTS) for link, _, _ in links):
        return None
    m = STORE_RE.match(end)
    if not m or m[0] in kept:
        return None
    if links and STORE_RE.fullmatch(str(links[-1][1]).rstrip("/")):
        # the shape `nix build -o` leaves: a root, but one that ends
        if now - float(links[-1][2]) < OUT_LINK_AGE:
            return None
        return "it goes through a build result link, which protects its target for some days only"
    return "no profile of yours holds its target in /nix/store, so the cleanup will remove it"


def bad_units(units: list[dict], last: dict) -> dict[str, str]:
    """Units failing in this pass, against the restart counts of the last one."""
    bad = {}
    for u in units:
        name = str(u["name"])
        if name.startswith("expect-fail-"):
            continue
        if u["active"] == "failed":
            # a one-off job (systemd-run) that failed was watched by whoever started it
            if not u["transient"]:
                bad[name] = "has failed"
        elif int(u["restarts"]) > 0 and int(u["restarts"]) != last.get(short(name), 0):
            bad[name] = "keeps dying and being restarted"
    return bad


def short(name: str) -> str:
    """A name as a key of the state file: the agent decides how long it is."""
    return name if len(name) <= 500 else f"{name[:400]} {hashlib.sha256(name.encode(errors='replace')).hexdigest()}"


def update(state: dict, facts: dict, kept: set[str] | None, now: float) -> list[tuple[str, str, str]]:
    """One pass over an agent's facts (kept None: unknown). Returns the faults to tell now, [(key, what, why)]."""
    seen = {}
    if not facts["error"]:
        for n, why in bad_units(facts["units"], state.get("restarts", {})).items():
            seen[f"unit {short(n)}"] = (f"unit {n}", why)
        state["restarts"] = {short(str(u["name"])): int(u["restarts"]) for u in facts["units"] if int(u["restarts"]) > 0}
    for p in facts["paths"] if kept is not None else []:
        why = path_fault(p, kept, now)
        if why:
            # A target that was at risk and is gone now is a fault of its own.
            seen["path " + short(f"{p['where']} {p['path']}") + ("" if p["exists"] else " gone")] = (str(p["where"]), why)
    faults = state.setdefault("faults", {})
    for s in facts.get("storage", []):
        where = f"{s['dir']} on {s['host'] or 'this machine'}"
        key = f"storage {where}"
        # Once told, it is over below 70 %: a value around 80 % is one fault, not one a day.
        if s["percent"] >= (FULL if faults.get(key, {}).get("open", True) else FULL - 10):
            seen[key] = (key, f"{s['percent']} % of your limit of {s['size'] / 2**20:.0f} GiB is used")
    for key in list(faults):
        if now - faults[key]["last"] > AGAIN:
            del faults[key]
    due = []
    # So many untold links at a time; units and known faults are always taken.
    room = max(0, MAX_FAULTS - sum(faults[k]["open"] for k in seen if k in faults))
    later = set([k for k in seen if k not in faults and k.startswith("path ")][room:])
    for key, (what, why) in seen.items():
        if key in later:
            continue
        f = faults.setdefault(key, {"since": now, "last": now, "seen": 0, "told": None, "open": True})
        if now - f["last"] > FORGET:
            f.update(since=now, seen=0, open=True)
        f.update(last=now, seen=f["seen"] + 1)
        hold = HOLD if key.startswith("unit ") else 0
        if f["open"] and f["seen"] >= MIN_SEEN and now - f["since"] >= hold \
                and (f["told"] is None or now - f["told"] >= AGAIN):
            due.append((key, what, why))
    # New store paths in a unit the agent keeps rewriting: one message a day.
    if not any(k.startswith("unit ") for k, _, _ in due) and now < state.get("paths_told", -AGAIN) + AGAIN:
        return []
    return due


def told(state: dict, keys: list[str], now: float) -> None:
    for key in keys:
        state["faults"][key].update(told=now, open=False)
        if key.startswith("path "):
            state["paths_told"] = now


def clean(text: str) -> str:
    return "".join(ch if ch.isprintable() else "?" for ch in text)[:300]


def grouped(due: list[tuple[str, str, str]]) -> list[tuple[str, list[str]]]:
    """[(line, keys)]: a unit's many store paths are one line."""
    groups: dict = {}
    for key, what, why in due:
        groups.setdefault((what, why), []).append(key)
    return [(clean(f"{what}: {why}") + (f" ({len(keys)} paths)" if len(keys) > 1 else ""), keys)
            for (what, why), keys in groups.items()]


def message(due: list[tuple[str, str, str]], blocked: bool) -> tuple[str, list[str]]:
    """The text, and the keys of the faults it names (the others wait for a later one)."""
    groups = grouped(due)[:MAX_LISTED]
    keys = [k for _, ks in groups for k in ks]
    lines = ["This host's check found faults in your own account:", ""]
    lines += [f"- {line}" for line, _ in groups]
    lines.append("")
    if any(k.startswith("unit ") for k in keys):
        lines.append("Units: find the cause (systemctl --user status <unit>, journalctl --user -u <unit>) and fix it. "
                     "Stop and disable a unit nobody needs any more; a failure that is dealt with is cleared by "
                     "systemctl --user reset-failed <unit>.")
    if any(k.startswith("path ") for k in keys):
        lines.append("Links and commands: the store cleanup removes what no profile holds. Install what must stay with "
                     "`nix profile add nixpkgs#<pkg>` and use ~/.nix-profile/bin/<cmd>, in units "
                     "%h/.nix-profile/bin/<cmd>; delete the links you no longer need (skill getting-software, "
                     "\"Keep it around\").")
        if blocked:
            lines.append("Your ~/.nix-profile is a plain directory, so `nix profile add` fails: run "
                         "`adopt-nix-profile` first. It makes a real profile of it; its programs keep their paths.")
    if any(k.startswith("storage ") for k in keys):
        lines.append("Storage: clean up now, before writes fail with \"Disk quota exceeded\" (skill storage). The home is "
                     "only for code, configuration and results that matter: move what can be rebuilt or downloaded "
                     "again to ~/scratch. In scratch delete finished runs, old build trees and models. This is yours "
                     "to do, your owner need not decide it.")
    lines.append("Change only what is yours, and tell your owner if something they rely on was down.")
    return "\n".join(lines), keys


def requisites(paths: list[str]) -> set[str]:
    if not paths:
        return set()
    out = subprocess.run([NIX_STORE, "--query", "--requisites", *paths], capture_output=True, text=True,
                         timeout=300, check=True).stdout
    return set(out.split())


def facts_of(user: str) -> dict:
    """`scan` as the agent: root opens nothing in its home."""
    pw = pwd.getpwnam(user)
    p = subprocess.Popen(
        [sys.executable, "-I", os.path.abspath(__file__), "scan"],
        user=pw.pw_uid, group=pw.pw_gid, extra_groups=[], cwd="/", stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        env={"HOME": pw.pw_dir, "XDG_RUNTIME_DIR": f"/run/user/{pw.pw_uid}", "HERMES_UPKEEP_SYSTEMCTL": SYSTEMCTL,
             "HERMES_UPKEEP_SSH": SSH, "HERMES_UPKEEP_STORAGE": json.dumps(STORAGE), "PATH": os.environ.get("PATH", "")})
    out, deadline = b"", time.monotonic() + SCAN_TIMEOUT
    try:
        while len(out) <= MAX_OUTPUT:
            if not select.select([p.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
                raise TimeoutError("the scan did not end")
            chunk = os.read(p.stdout.fileno(), 1 << 16)
            if not chunk:
                break
            out += chunk
        else:
            raise ValueError("too much output")
        if p.wait(timeout=5) != 0:
            raise RuntimeError(f"the scan ended with {p.returncode}")
    finally:
        p.kill()    # may not take effect at once (a hung mount): never wait for it without a limit
        p.stdout.close()
    return json.loads(out)


def kept_by(facts: dict, system: set[str]) -> set[str]:
    return system | requisites([t for t in facts["profiles"][:21] if STORE_RE.fullmatch(t)])


def load(path: str) -> dict:
    try:
        if os.path.getsize(path) > MAX_STATE:
            return {}
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save(path: str, data: dict) -> None:
    with open(f"{path}.tmp", "w") as f:
        json.dump(data, f)
    os.replace(f"{path}.tmp", path)


def tell(user: str, text: str) -> int:
    """hermes-notify's exit code."""
    try:
        p = subprocess.run([NOTIFY, user, "--new", "--title", "Faults in your jobs or programs", "--from",
                            "host-upkeep", "-"], input=text, capture_output=True, text=True, timeout=600)
    except (OSError, subprocess.TimeoutExpired) as exc:
        print(f"{user}: not delivered: {exc}", file=sys.stderr)
        return MAYBE if isinstance(exc, subprocess.TimeoutExpired) else 1
    if p.returncode != 0:
        print(f"{user}: not delivered: {clean(p.stderr.strip())}", file=sys.stderr)
    return p.returncode


def run(agents: list[str]) -> int:
    system = requisites(["/run/current-system"])
    broken = 0
    for user in agents:
        path = os.path.join(STATE_DIR, f"{user}.json")
        state, now, trouble = load(path), time.time(), []
        try:
            facts, kept = facts_of(user), None
            if facts["error"]:
                trouble.append(clean(str(facts["error"])))
            try:
                kept = kept_by(facts, system)
            except Exception as exc:  # its units are still worth telling
                trouble.append(f"store paths: {type(exc).__name__}")
            due = update(state, facts, kept, now)
            if now < state.get("retry_at", 0):   # also with nothing due: a slow loop is due every other pass only
                trouble.append("a message waits for its next try")
            elif due:
                text, keys = message(due, bool(facts["profile_blocked"]))
                rc = tell(user, text)
                if rc == 0:
                    told(state, keys, now)
                    state.pop("retry_at", None)
                    print(f"{user}: told {len(keys)} fault(s)")
                else:
                    state["retry_at"] = now + (AGAIN if rc == MAYBE else RETRY)
                    trouble.append("message not delivered")
        except Exception as exc:  # one agent's trouble must not hide the others'
            trouble.append(f"{type(exc).__name__}: {clean(str(exc))}")
        for t in trouble:
            print(f"{user}: {t}", file=sys.stderr)
        state["errors"] = state.get("errors", 0) + 1 if trouble else 0
        save(path, state)
        broken += state["errors"] >= 3
    return 1 if broken else 0   # a failed unit: the host's own alert


def list_faults(agents: list[str]) -> int:
    system, now = requisites(["/run/current-system"]), time.time()
    for user in agents:
        try:
            facts = facts_of(user)
            kept = kept_by(facts, system)
            last = load(os.path.join(STATE_DIR, f"{user}.json")).get("restarts", {})
            due = [("", f"unit {n}", why) for n, why in bad_units(facts["units"], last).items()]
            due += [("", str(p["where"]), why) for p in facts["paths"] if (why := path_fault(p, kept, now))]
            due += [("", f"storage {s['dir']} on {s['host'] or 'this machine'}", f"{s['percent']} % of the limit is used")
                    for s in facts["storage"] if s["percent"] >= FULL]
            if facts["error"]:
                print(f"{user}: {clean(str(facts['error']))}")
            for line, _ in grouped(due):
                print(f"{user}: {line}")
        except Exception as exc:
            print(f"{user}: not checked: {type(exc).__name__}: {clean(str(exc))}")
    return 0


def main() -> int:
    cmd = sys.argv[1] if len(sys.argv) == 2 else ""
    if cmd == "scan":
        resource.setrlimit(resource.RLIMIT_AS, (MAX_MEMORY, MAX_MEMORY))
        json.dump(scan(), sys.stdout)
        return 0
    if cmd not in ("run", "list"):
        print(__doc__, file=sys.stderr)
        return 2
    if os.geteuid() != 0:
        print("hermes-upkeep: root only", file=sys.stderr)
        return 77
    agents = os.environ["HERMES_UPKEEP_AGENTS"].split()
    return run(agents) if cmd == "run" else list_faults(agents)


if __name__ == "__main__":
    sys.exit(main())
