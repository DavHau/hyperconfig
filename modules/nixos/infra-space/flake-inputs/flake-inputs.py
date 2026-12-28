"""flake-inputs: every input locked on main, kept in this host's store (../flake-inputs.nix).

usage: flake-inputs REPO DIR [LINKS]

DIR/gcroots/<store path's name>   the GC roots
DIR/state.json                    when each was needed, registered or missed
LINKS                             what the host made of our links (../gcroots.nix, links.json)
"""
import base64
import json
import os
import subprocess
import sys
import time

DAY = 86400
KEEP_DAYS = 7  # an input main no longer locks: older branches, a revert
MISSING_HOURS = 12  # then the unit fails, once a day
FETCH = "(builtins.fetchTree (builtins.fromJSON (builtins.getEnv \"LOCKED\"))).outPath"


def run(*cmd, timeout=600, **env):
    """(ok, stdout, the error's last line)"""
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout,
                           stdin=subprocess.DEVNULL, env={**os.environ, **env})
    except subprocess.TimeoutExpired:
        return False, "", f"no answer within {timeout} s"
    return p.returncode == 0, p.stdout.strip(), (p.stderr.strip().splitlines() or [""])[-1]


def store_path(nar_hash):
    """Where nix looks for a locked input before it asks its source."""
    algo, value = nar_hash.split("-", 1)
    ok, out, err = run("nix-store", "--print-fixed-path", "--recursive", algo,
                       base64.b64decode(value).hex(), "source")
    if not ok:
        raise SystemExit(f"flake-inputs: no store path for {nar_hash}: {err}")
    return out


def locked_inputs(repo):
    """{store path: (name, locked)} of every flake.lock on main."""
    ok, _, err = run("git", "-c", "maintenance.auto=false", "-C", repo, "fetch", "-q", "origin",
                     "+refs/heads/main:refs/remotes/origin/main")
    if not ok:
        print(f"main not fetched, going by the last one known: {err}")
    main = "refs/remotes/origin/main"
    ok, out, err = run("git", "-C", repo, "ls-tree", "-r", "--name-only", main)
    files = [f for f in out.splitlines() if os.path.basename(f) == "flake.lock"]
    if not files:
        raise SystemExit(f"flake-inputs: no flake.lock on main: {err}")
    inputs = {}
    for file in files:
        ok, out, err = run("git", "-C", repo, "show", f"{main}:{file}")
        if not ok:
            raise SystemExit(f"flake-inputs: {file}: {err}")
        for name, node in json.loads(out)["nodes"].items():
            locked = node.get("locked", {})
            if "narHash" in locked:  # not the root, nor a path within this repo
                inputs[store_path(locked["narHash"])] = (name, locked)
    return inputs


def root(path, link):
    """Valid here, from a cache if need be, and a (new) GC root for it."""
    return run("nix-store", "--add-root", link, "--realise", path)


def keep(path, name, locked, link):
    """'' or why it can't be had."""
    if root(path, link)[0]:
        return ""
    ok, out, err = run("nix", "--extra-experimental-features", "nix-command flakes",
                       "eval", "--raw", "--impure", "--expr", FETCH, LOCKED=json.dumps(locked))
    if not ok:
        return err or "fetching it failed"
    if out != path:
        return f"its source gives {out} instead of {path}"
    ok, _, err = root(path, link)
    return "" if ok else err or "no GC root"


def save(file, state):
    with open(file + ".new", "w") as f:
        json.dump(state, f, indent=1)
    os.replace(file + ".new", file)


def refused(links, roots):
    """Of our links, those the host does not keep: [(name, why)]"""
    try:
        with open(links) as f:
            return [(os.path.basename(x["path"]), x["status"]) for x in json.load(f)
                    if os.path.dirname(x["path"]) == roots and not x["status"].startswith("kept")]  # "kept, not counted yet"
    except (OSError, ValueError, KeyError, TypeError) as e:
        print(f"{links}: {e}")
        return []


def main(repo, base, links=None):
    roots, file = os.path.join(base, "gcroots"), os.path.join(base, "state.json")
    os.makedirs(roots, exist_ok=True)
    try:
        with open(file) as f:
            state = json.load(f)
        if not all(isinstance(s, dict) for s in state.values()):
            raise ValueError
    except (OSError, ValueError, AttributeError):
        state = {}
    now = time.time()
    # roots from before a lost state count from now
    for name in os.listdir(roots):
        state.setdefault(name, {"needed": now})
    late, missing = [], 0
    inputs = locked_inputs(repo)
    # the longest missing last: a source that hangs must not cost the others
    order = sorted(inputs.items(), key=lambda i: -state.get(os.path.basename(i[0]), {}).get("missing", now + 1))
    for path, (name, locked) in order:
        s = state.setdefault(os.path.basename(path), {})
        s["needed"] = now
        link = os.path.join(roots, os.path.basename(path))
        # a guest's root counts for 90 days from its registration
        if os.path.exists(link) and now - s.get("registered", 0) < DAY:
            continue
        why = keep(path, name, locked, link)
        if not why:
            s["registered"] = now
            s.pop("missing", None)
            s.pop("told", None)
            save(file, state)
            continue
        missing += 1
        since = now - s.setdefault("missing", now)
        print(f"{name} ({path}): not here, for {since / 3600:.1f} h: {why}", flush=True)
        save(file, state)
        if since > MISSING_HOURS * 3600 and now - s.get("told", 0) > DAY:
            s["told"] = now
            late.append(name)
    for name, s in list(state.items()):
        if now - s.get("needed", now) > KEEP_DAYS * DAY:
            if os.path.lexists(os.path.join(roots, name)):
                os.unlink(os.path.join(roots, name))
            del state[name]
    save(file, state)
    for name, why in refused(links, os.path.abspath(roots)) if links else []:
        s = state.get(name, {})
        print(f"{name}: a GC may take it: {why}")
        if s.get("needed") == now and now - s.get("told_refused", 0) > DAY:
            s["told_refused"] = now
            late.append(name)
    save(file, state)
    print(f"{len(inputs) - missing} of {len(inputs)} inputs of main kept, {len(state) - len(inputs)} older ones")
    if late:
        raise SystemExit(f"flake-inputs: missing for more than {MISSING_HOURS} h, or not kept by the host: "
                         f"{', '.join(late)}; an evaluation may need their sources")


if __name__ == "__main__":
    if len(sys.argv) not in (3, 4):
        raise SystemExit(__doc__)
    main(*sys.argv[1:])
