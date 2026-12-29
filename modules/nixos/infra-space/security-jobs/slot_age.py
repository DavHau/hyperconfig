"""slot-age: which container slots run an old nixpkgs, one line for the brief.

  slot-age            look at every machine, file what is new as a notice for
                      the morning brief, remember what was filed
  slot-age --dry-run  print it, file and remember nothing

A slot with a system of its own is updated by its owner. The date of its
nixpkgs is in the name of that system (nixos-system-<name>-<release>.<yyyymmdd>.<rev>),
and the host has the name in the slot's profile link: nothing inside a slot is
read. The slot's root can write that link, so its text is never followed on
the host, only matched, and an owner who wants to can lie about the date.

A slot is told of once per nixpkgs: again only when it moved to another one
that is too old as well. A name without a date (a dirty tree) is told as such.
Only slots that run count.

Last line on stdout: `ok`, or `not read: <machine>...` for machines that have
slots (SLOT_AGE_CONFIG: owners) and did not answer. Exit 1: a line could not be
filed; its slots come again at the next run.
Run by cve-watch before its prompt goes out (../security-jobs.nix).
"""

import argparse
import concurrent.futures
import datetime
import json
import os
import re
import subprocess
import sys
import time

MAX_DAYS = 30
TRIES = 6
# a notice is cut at 600 characters (../decisions/decision.py, CAP)
MAX_TEXT = 580
# slots named together, so that no single group is longer than a notice
MAX_NAMES = 8
HEAD = "Slots with software older than 30 days, or of unknown age: "
TAIL = ". To get the security fixes since then, the owner updates nixpkgs in the slot's configuration and rebuilds it."

# Prints `<slot> <name of its system>`, then `end`.
REMOTE = r"""
for l in /nix/var/nix/profiles/per-container/*/system; do
  [ -L "$l" ] || continue
  d=${l%/system}
  n=${d##*/}
  systemctl is-active -q "container@$n" || continue
  t=$(readlink "$l")
  [[ $t =~ ^system-[0-9]+-link$ ]] && t=$(readlink "$d/$t")
  t=${t//[^A-Za-z0-9.\/+_-]/_}
  printf '%s %s\n' "$n" "${t##*/}"
done
echo end
"""


def ask(machine, run=subprocess.run, sleep=time.sleep):
    """REMOTE's output there, None: no answer in a few tries (nas' link is slow at times)."""
    ssh = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", f"{machine}.d", "timeout 20 bash -s"]
    for n in range(TRIES):
        sleep(1 if n else 0)
        try:
            p = run(ssh, input=REMOTE, capture_output=True, text=True, timeout=50)
        except subprocess.TimeoutExpired:
            continue
        if p.returncode == 0:
            return p.stdout
    return None


def file_notice(text):
    cmd = ["/run/current-system/sw/bin/decision", "--by", "cve-watch", "notice", "--source", "slot-age", text]
    try:
        return subprocess.run(cmd, stdout=subprocess.DEVNULL, timeout=60).returncode == 0
    except subprocess.TimeoutExpired:
        return False


def slots(out):
    """{slot: name of its system}; None when the listing is not complete."""
    lines = (out or "").splitlines()
    if not lines or lines[-1] != "end":
        return None
    return dict(line.split(" ", 1) for line in lines[:-1] if " " in line)


def nixpkgs(system):
    """(date or None, what identifies this nixpkgs)"""
    m = re.fullmatch(r"[0-9a-z]{32}-nixos-system-.+-\d\d\.\d\d\.(\d{8})\.(\w{1,40})", system)
    if m:
        try:
            date = datetime.datetime.strptime(m[1], "%Y%m%d").date()
        except ValueError:
            date = None
        if date and date.year >= 2020:
            return date, f"{m[1]}.{m[2]}"
    return None, "no date"


def texts(found):
    """found: [(owner, key, date)] -> [(notice, its keys)], oldest nixpkgs first."""
    by = {}
    for owner, key, date in sorted(found, key=lambda f: (f[2] or datetime.date.max, f[1])):
        groups = by.setdefault((owner, date), [[]])
        if len(groups[-1]) == MAX_NAMES:
            groups.append([])
        groups[-1].append(key)
    out = []
    for (owner, date), groups in by.items():
        age = f"nixpkgs of {date.day} {date:%b %Y}" if date else "age of its nixpkgs unknown"
        for keys in groups:
            part = f"{', '.join(k.split('/')[1] for k in keys)} ({owner}, {age})"
            if out and len(HEAD + out[-1][0] + "; " + part + TAIL) <= MAX_TEXT:
                out[-1] = (out[-1][0] + "; " + part, out[-1][1] + keys)
            else:
                out.append((part, keys))
    return [(HEAD + part + TAIL, keys) for part, keys in out]


def run(config, state, today, ask=ask, file=file_notice):
    """(state to keep, lines told, lines that could not be filed, machines not read)"""
    owners = config["owners"]
    with concurrent.futures.ThreadPoolExecutor(len(config["machines"])) as pool:
        answers = dict(zip(config["machines"], pool.map(ask, config["machines"])))
    keep, found, unread, versions = dict(state), [], [], {}
    for machine, out in answers.items():
        listed = slots(out)
        if listed is None:
            if machine in owners:
                unread.append(machine)
            continue
        for slot, system in listed.items():
            key = f"{machine}/{slot}"
            date, version = nixpkgs(system)
            if date and (today - date).days <= MAX_DAYS:
                keep.pop(key, None)
            elif keep.get(key) != version:
                found.append((owners.get(machine, {}).get(slot, "owner not noted"), key, date))
                versions[key] = version
    told, failed = [], []
    for line, keys in texts(found):
        if file(line):
            told.append(line)
            keep.update({k: versions[k] for k in keys})
        else:
            failed.append(line)
    return keep, told, failed, unread


def main():
    ap = argparse.ArgumentParser(prog="slot-age", description="slots with an old nixpkgs, for the morning brief")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()
    with open(os.environ["SLOT_AGE_CONFIG"]) as f:
        config = json.load(f)
    path = os.path.expanduser("~/cve-watch/slot-age.json")
    try:
        with open(path) as f:
            state = json.load(f)
    except (OSError, ValueError):
        state = {}
    today = datetime.datetime.now(datetime.timezone.utc).date()
    keep, told, failed, unread = run(config, state, today, file=(lambda _: True) if args.dry_run else file_notice)
    if not args.dry_run:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path + ".tmp", "w") as f:
            json.dump(keep, f, indent=1, sort_keys=True)
        os.replace(path + ".tmp", path)
    if failed:
        print(f"slot-age: not read: {' '.join(unread) or 'none'}", file=sys.stderr)
        sys.exit("slot-age: not filed, again at the next run: " + " / ".join(failed))
    print(*told, f"not read: {' '.join(unread)}" if unread else "ok", sep="\n")


if __name__ == "__main__":
    main()
