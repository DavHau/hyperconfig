"""adopt-nix-profile: turns a ~/.nix-profile that is a plain directory (made by hand) into a real profile.

`nix profile add` fails on such a directory. Afterwards every program in it still has its path: the directory
moves to ~/nix-profile.old, and the profile gets an entry with links to what the old one held, plus an entry for
each store path behind them, so the store cleanup leaves those.
"""
import os
import subprocess
import sys
import tempfile

from upkeep import STORE_RE, chain

home = os.path.expanduser("~")
new, old = f"{home}/.nix-profile", f"{home}/nix-profile.old"
profile = f"{home}/.local/state/nix/profiles/profile"


def left_out(path: str) -> bool:
    """What nix's buildenv.cc skips when it makes a profile (path: relative to the profile)."""
    parts = path.split("/")
    return f"/{path}/".find("/info/dir/") >= 0 or any(
        p.startswith(".") or p in ("log", "nix-support", "propagated-build-inputs", "perllocal.pod", "manifest.nix",
                                   "manifest.json") for p in parts)


def nix(*args: str) -> str:
    return subprocess.run(["nix", *args], check=True, stdout=subprocess.PIPE, text=True).stdout.strip()


def replace_link(path: str, target: str) -> None:
    os.symlink(target, f"{path}.tmp-{os.getpid()}")
    os.replace(f"{path}.tmp-{os.getpid()}", path)


def build(tree: str) -> list[str]:
    """Fills tree with links to the directory's programs; returns the store paths behind them."""
    held = set()
    for top, dirs, files in os.walk(new):
        rel = os.path.relpath(top, new)
        os.makedirs(os.path.normpath(f"{tree}/{rel}"), exist_ok=True)
        for n in files + [d for d in dirs if os.path.islink(f"{top}/{d}")]:
            if rel == "." and n in ("manifest.json", "manifest.nix"):
                continue
            c = chain(f"{top}/{n}")
            m = STORE_RE.match(c["end"])
            if not c["exists"]:
                print(f"note: {top}/{n} is broken already (its target is gone)")
            elif m:
                held.add(m[0])
            if left_out(os.path.normpath(f"{rel}/{n}")):
                print(f"note: nix leaves {top}/{n} out of a profile: it is only in {old} afterwards")
            there = os.path.normpath(f"{profile}/{rel}/{n}")
            if os.path.exists(there) and os.path.realpath(there) != os.path.realpath(f"{top}/{n}"):
                print(f"note: {rel}/{n}: your profile has another one already, and that one is used from now on")
            # Through the old directory, not to the store: the agent's own links go on deciding the version.
            os.symlink(os.path.normpath(f"{old}/{rel}/{n}"), os.path.normpath(f"{tree}/{rel}/{n}"))
    return sorted(held)


def main() -> int:
    if os.path.islink(new) or not os.path.isdir(new):
        print("~/.nix-profile is no plain directory: nothing to do")
        return 0
    if os.path.islink(old) and os.readlink(old) in (new, profile):
        os.unlink(old)      # left by a run that was killed
    if os.path.lexists(old):
        print(f"{old} exists already: move it away first", file=sys.stderr)
        return 1
    os.makedirs(os.path.dirname(profile), exist_ok=True)
    # nix leaves links without a target out of a profile: until the swap the new place leads to the old one.
    os.symlink(new, old)
    try:
        with tempfile.TemporaryDirectory() as work:
            held = build(f"{work}/tree")
            tree = nix("store", "add", "--name", "old-nix-profile", f"{work}/tree")
        if os.path.lexists(profile):    # an entry of an earlier run that was undone
            nix("profile", "remove", "--profile", profile, "old-nix-profile")
        # Behind anything installed otherwise (5 is nix's default; the lower number wins).
        nix("profile", "add", "--profile", profile, "--priority", "8", tree)
        for priority, path in enumerate(held, 9):
            try:
                nix("profile", "add", "--profile", profile, "--priority", str(priority), path)
            except subprocess.CalledProcessError:
                print(f"note: {path} is not protected from the store cleanup: add it by hand")
        replace_link(old, profile)
        # Both names at once: a program that starts right now finds its path.
        if subprocess.run(["mv", "--exchange", "-T", new, old]).returncode != 0:
            os.unlink(old)
            os.rename(new, old)
            os.symlink(profile, new)
    except BaseException:
        if os.path.islink(old):
            os.unlink(old)
        raise
    print(f"done: ~/.nix-profile is a profile now. Keep {old}: entries of it point there.\n"
          f"undo: rm ~/.nix-profile && mv {old} ~/.nix-profile")
    return 0


sys.exit(main())
