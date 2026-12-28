#!/usr/bin/env python3
"""Do the scripts and small packages that a landing changes build?

    land-build.py --repo DIR BASE COMMIT

An evaluation does not run writeShellApplication's shellcheck or a writer's
flake8: on 2026-12-28 a commit with green evaluations broke every build of som.
When BASE..COMMIT touches the deploy path or infra-space (WATCH), this evaluates
what holds them and builds, of all that is not in the store yet, the cheap
derivations: those made by a plain buildCommand (runCommand, writeText,
writeShellApplication, writers, agent skills) that need nothing else that is
not there. The rest stays with the checks and the deploy. What fails on BASE
in the same way is told, and no reason to refuse: a repair must get through.

Exit 0: they build, or nothing watched changed. 1: one fails, or it could not
be told (evaluation, time limit); the last line says why.
"""

import argparse
import json
import re
import subprocess
import sys
import time

DEPLOY_PATH = (
    r"modules/nixos/(infra-space|remote-checks|restart-needed|self-heal|fleet-deploy-guard|guest-gcroots|fast-nix-gc"
    r"|nix-daemon-reaper|clan-vars-restart-units|networkmanager-restart-late|common\.nix"
    # what infra-space is made of
    r"|spaces|herdr|recurring-tasks|telegram-send)|hyperhermes/(modules|lib|pkgs)/|machines/som/|tools/land-build"
)
# paths -> (attribute, build the thing itself too or only what it is made of)
WATCH = [
    (DEPLOY_PATH, "nixosConfigurations.som.config.system.build.toplevel", True),
    # its server runs on vit alone; the test itself takes minutes
    (r"modules/nixos/remote-checks/", "checks.x86_64-linux.remote-checks", False),
]
EVAL_SECONDS, BUILD_SECONDS = 600, 300
END = time.monotonic() + 900  # for all of it; callers allow more (rebase-land.sh)


def run(cmd, seconds):
    """(exit code, stdout, stderr); 124 when the time is over."""
    seconds = max(1, min(seconds, END - time.monotonic()))
    try:
        p = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=seconds)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired as e:
        err = e.stderr or b""
        return 124, "", err.decode(errors="replace") if isinstance(err, bytes) else err


def attributes(files):
    return [(attr, whole) for rx, attr, whole in WATCH if any(re.match(rx, f) for f in files)]


def name(drv):
    return drv.rsplit("/", 1)[-1][33:].removesuffix(".drv")


def cheap(show):
    """Of `nix derivation show`'s derivations, all of them still to be built:
    those with a plain buildCommand whose inputs among them are such too."""
    base = lambda p: p.rsplit("/", 1)[-1]
    drvs = {base(k): v for k, v in show.get("derivations", show).items()}

    def plain(v):
        env = v.get("env", {})
        attrs = v.get("structuredAttrs") or (json.loads(env["__json"]) if "__json" in env else env)
        return bool(attrs.get("buildCommand")) and "outputHash" not in attrs

    def inputs(v):
        found = v["inputs"]["drvs"] if "inputs" in v else v.get("inputDrvs", {})
        return {base(p) for p in found} & drvs.keys()

    good = {k for k, v in drvs.items() if plain(v)}
    while True:
        bad = {k for k in good if inputs(drvs[k]) - good}
        if not bad:
            return sorted(good)
        good -= bad


def culprits(err):
    """The derivations that failed themselves, not those that needed them."""
    found = re.findall(r"Cannot build '(/nix/store/[^']+\.drv)'\.\s+Reason: (?!\d+ dependenc)", err)
    found += re.findall(r"builder for '(/nix/store/[^']+\.drv)' failed", err)
    return sorted(set(found))


def evaluate(repo, commit, attr):
    """(derivation, why not)"""
    rc, drv, err = run(["nix", "eval", "--raw", f"git+file://{repo}?rev={commit}#{attr}.drvPath"], EVAL_SECONDS)
    if rc == 0:
        return drv.strip(), None
    print(err[-1500:])
    if rc == 124:
        return None, f"{attr}: no evaluation in time; run it again"
    if rc in (137, -9):
        return None, f"{attr}: the evaluation was killed (memory?); run it again"
    return None, f"{attr} does not evaluate"


def check(repo, base, commit, attr, whole):
    """None, or why the landing must not happen."""
    drv, why = evaluate(repo, commit, attr)
    if why:
        return why
    rc, out, err = run(["nix", "build", "--dry-run", "--no-link", f"{drv}^*"], 60)
    if rc:
        print(err[-1500:])
        return f"nix can't say what {attr} needs built"
    todo = sorted(set(re.findall(r"/nix/store/\S+\.drv", out + err)))
    if not todo:
        print(f"  {attr}: all built already")
        return None
    rc, out, err = run(["nix", "derivation", "show", *todo], 60)
    if rc:
        print(err[-1500:])
        return "nix derivation show failed"
    try:
        found = cheap(json.loads(out))
    except (ValueError, KeyError, TypeError, AttributeError) as e:
        return f"nix derivation show: not understood ({e!r})"
    small = [f"/nix/store/{d}" for d in found if whole or f"/nix/store/{d}" != drv]
    print(f"  {attr}: {len(todo)} to build, {len(small)} small ones now")
    if not small:
        return None
    rc, _, err = run(["nix", "build", "-L", "--keep-going", "--no-link", "--max-jobs", "4", "--cores", "2", *(f"{d}^*" for d in small)], BUILD_SECONDS)
    if rc == 0:
        return None
    if rc == 124:
        print(err[-1500:])
        return "the small builds took too long; run it again (what is built stays)"
    failed = culprits(err)
    # their own output, as -L prints it
    logs = [line[:240] for line in err.splitlines() if line.startswith(tuple(f"{n}> " for n in map(name, failed)))]
    print("\n".join(logs[-40:]) or err[-1500:])
    old = already_broken(repo, base, attr, failed)
    if old:
        print(f"land-build: broken on main already: {', '.join(map(name, old))}")
    new = [d for d in failed if d not in old]
    if old and not new:
        return None
    return f"does not build: {', '.join(map(name, new)) or 'see above'}"


def already_broken(repo, base, attr, failed):
    """Of the failed derivations, those BASE needs just the same."""
    drv, why = evaluate(repo, base, attr) if failed else (None, "")
    if why is not None:
        return []
    rc, out, _ = run(["nix-store", "-qR", drv], 60)
    return [] if rc else sorted(set(failed) & set(out.split()))


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--repo", required=True)
    p.add_argument("base")
    p.add_argument("commit")
    a = p.parse_args()
    rc, out, err = run(["git", "-C", a.repo, "diff", "--name-only", "--no-renames", a.base, a.commit], 60)
    if rc:
        sys.exit(f"land-build: git diff: {err.strip()}")
    todo = attributes(out.splitlines())
    if not todo:
        print("land-build: nothing of the deploy path or infra-space changed")
    for attr, whole in todo:
        why = check(a.repo, a.base, a.commit, attr, whole)
        if why:
            print(f"land-build: {why}")
            sys.exit(1)
    if todo:
        print("land-build: ok")


if __name__ == "__main__":
    main()
