"""herdr-pin-config: pin herdr's [session] agent-resume keys in config.toml.

  herdr-pin-config --resume-agents true|false [--startup-delay-ms N]

herdr's agent resume re-launches agent panes after a server restart (a
container restart, a reboot). On the spaces' guests it is on: for omp the
command is our `omp-resume` (./herdr-package.nix, ./herdr-omp-resume), which
goes through afk, starts idle sessions only on Enter and busy ones without
re-running what changes things; `startup_per_agent_delay_ms` staggers them
(a guest's ~30 sessions must not all start at once on a memory-tight host).
On Dave's desktops it stays off: there herdr would type the bare
`<agent> --resume=<session>` for every other agent (claude, codex, ...),
dropping their wrappers (sbox, distro config, rules). The values are options
(./herdr-omp-resume: `hyper.ompResume.resumeAgents`, `startupDelayMs`).

config.toml stays user-owned, so only these keys are rewritten, comments and
layout preserved via tomlkit, and only when they differ.
"""
import argparse
import os
import tempfile
from pathlib import Path

import tomlkit


def config_path():
    explicit = os.environ.get("HERDR_CONFIG_PATH")
    if explicit:
        return Path(explicit)
    base = os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")
    return Path(base) / "herdr" / "config.toml"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--resume-agents", choices=["true", "false"], required=True)
    ap.add_argument("--startup-delay-ms", type=int)
    args = ap.parse_args()
    want = {"resume_agents_on_restore": args.resume_agents == "true"}
    if args.startup_delay_ms is not None:
        want["startup_per_agent_delay_ms"] = args.startup_delay_ms
    path = config_path()
    try:
        doc = tomlkit.parse(path.read_text())
    except FileNotFoundError:
        doc = tomlkit.document()
    session = doc.setdefault("session", tomlkit.table())
    # tomlkit's Integer is an int subclass, not an int (a `type() is` test never matches it); a bool
    # is an int too, so compare bool-ness first: `true` must not pass for 1
    if all(isinstance(session.get(k), bool) == isinstance(v, bool) and session.get(k) == v for k, v in want.items()):
        return
    for k, v in want.items():
        session[k] = v
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".config.toml.")
    with os.fdopen(fd, "w") as f:
        f.write(tomlkit.dumps(doc))
    if path.exists():
        os.chmod(tmp, path.stat().st_mode & 0o7777)
    os.replace(tmp, path)


if __name__ == "__main__":
    main()
