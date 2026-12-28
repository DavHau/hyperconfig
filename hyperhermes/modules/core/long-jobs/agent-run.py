"""agent-run: a long job as a user unit that does not vanish without a word when the host or container restarts.

usage: agent-run --name NAME [--repeat] [--log FILE] [--cwd DIR] [-E NAME=VALUE]... [-p PROPERTY=VALUE]... -- COMMAND [ARG]...
       agent-run --list

Starts COMMAND as the systemd user unit NAME.service and returns. All its output goes to the log (default
~/.local/state/agent-run/NAME.log, begun anew by every agent-run), whose last line tells how it ended:

  agent-run: ended, exit 0                     (or: exit N, killed by SIGNAL, oom-kill, stopped, timeout)
  agent-run: cut off by a restart ...          (then "not repeated", or "started again")

--repeat  the job may run twice: after a restart that cut it off it starts again from its beginning, at most
          3 times and only within 2 days. Never for deploys, sends, or anything else that must happen once.
-E        environment, besides PATH, TMPDIR and HERMES_SESSION_ID (whose job it is), which are taken over. Kept in a file: no secrets.
-p        as systemd-run's, e.g. MemoryMax=8G (not those that change when the unit counts as ended;
          the unit must be able to write its log and ~/.local/state/agent-run).
Stop it with `systemctl --user stop NAME`; it is not started again then.
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import subprocess
import sys
import time

SYSTEMCTL = os.environ.get("AGENT_RUN_SYSTEMCTL", "systemctl")
SYSTEMD_RUN = os.environ.get("AGENT_RUN_SYSTEMD_RUN", "systemd-run")
SELF = os.environ.get("AGENT_RUN_SELF", "agent-run")
STATE = os.path.expanduser("~/.local/state/agent-run")
MAX_REPEATS = 3
REPEAT_WITHIN = 2 * 86400
KEEP_RECORDS = 14 * 86400
# With these the unit's end is no longer the job's end.
REFUSED = ("remainafterexit", "restart", "restartforceexitstatus", "killmode", "type", "execstoppost", "execstart", "sendsigkill")
KEYS = {"name", "argv", "cwd", "env", "properties", "repeat", "repeats", "state", "log", "started"}


def stamp() -> str:
    return time.strftime("%F %T")


def record_path(name: str) -> str:
    return f"{STATE}/{name}.json"


def load(name: str) -> dict:
    with open(record_path(name)) as f:
        return json.load(f)


def save(rec: dict) -> None:
    path = record_path(rec["name"])
    with open(f"{path}.tmp", "w") as f:
        json.dump(rec, f, indent=1)
    os.replace(f"{path}.tmp", path)


def records() -> list[dict]:
    found = []
    for n in sorted(os.listdir(STATE)) if os.path.isdir(STATE) else []:
        if n.endswith(".json"):
            try:
                rec = load(n[:-5])
                if not isinstance(rec, dict) or not KEYS <= rec.keys():
                    raise ValueError("not a complete record")
                found.append(rec)
            except (OSError, ValueError) as exc:
                print(f"agent-run: {n}: {exc}", file=sys.stderr)
    return found


def lock():
    os.makedirs(STATE, mode=0o700, exist_ok=True)
    f = open(f"{STATE}/.lock", "w")
    fcntl.flock(f, fcntl.LOCK_EX)
    return f


def say(rec: dict, text: str) -> None:
    """A line of its own in the job's log, whatever the job wrote last. Never raises: the job matters more."""
    print(f"{rec['name']}: {text}", flush=True)
    for log in (rec["log"], f"{STATE}/{rec['name']}.log"):
        try:
            os.makedirs(os.path.dirname(log), exist_ok=True)    # a scratch directory may be gone by now
            with open(log, "ab+") as f:
                if f.tell():
                    f.seek(-1, os.SEEK_END)
                    if f.read(1) != b"\n":
                        f.write(b"\n")
                f.write(f"agent-run: {text}\n".encode())
            return
        except OSError as exc:
            print(f"agent-run: {log}: {exc}", file=sys.stderr)


def alive(name: str) -> bool:
    state = subprocess.run([SYSTEMCTL, "--user", "show", "-P", "ActiveState", f"{name}.service"],
                           capture_output=True, text=True, timeout=60, check=True).stdout.strip()
    return state not in ("inactive", "failed")


def manager_state(which: str) -> str:
    for _ in range(3):
        try:
            state = subprocess.run([SYSTEMCTL, which, "is-system-running"], capture_output=True, text=True,
                                   timeout=10).stdout.strip()
        except (OSError, subprocess.SubprocessError):
            state = ""
        if state not in ("", "unknown", "offline"):
            return state
    return ""


def launch(rec: dict) -> None:
    subprocess.run(
        [SYSTEMD_RUN, "--user", "--quiet", "--collect", f"--unit={rec['name']}", "--description=agent-run job",
         *(f"--property={p}" for p in rec["properties"]), f"--property=ExecStopPost={SELF} _end {rec['name']}",
         SELF, "_exec", rec["name"]],
        check=True, timeout=90, stdin=subprocess.DEVNULL)


def start(args) -> int:
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,99}", args.name or ""):
        sys.exit("agent-run: --name: letters, digits, - and _ (it becomes the unit's name)")
    for p in args.property:
        if p.partition("=")[0].strip().lower() in REFUSED:
            sys.exit(f"agent-run: -p {p}: not possible, agent-run needs the unit to end with the job")
    env = {k: os.environ[k] for k in ("PATH", "TMPDIR", "HERMES_SESSION_ID") if k in os.environ}
    for e in args.env:
        key, eq, value = e.partition("=")
        if not key or not eq:
            sys.exit(f"agent-run: -E {e}: NAME=VALUE")
        env[key] = value
    rec = {"name": args.name, "argv": args.command, "cwd": os.path.abspath(args.cwd), "env": env,
           "properties": args.property, "repeat": args.repeat, "repeats": 0, "state": "running",
           "log": os.path.abspath(args.log or f"{STATE}/{args.name}.log"), "started": time.time()}
    try:
        alive(args.name)
    except (OSError, subprocess.SubprocessError) as exc:
        sys.exit(f"agent-run: no user manager to run jobs here (a confined shell?): {exc}")
    with lock():
        if alive(args.name):
            sys.exit(f"agent-run: {args.name}.service is running already")
        for old in records():
            if old["state"] != "running" and time.time() - old["started"] > KEEP_RECORDS:
                os.remove(record_path(old["name"]))
        os.makedirs(os.path.dirname(rec["log"]), exist_ok=True)
        with open(rec["log"], "w"):
            pass
        say(rec, f"start {stamp()}")
        save(rec)
        try:
            launch(rec)
        except (OSError, subprocess.SubprocessError) as exc:
            rec["state"] = f"not started: {exc}"
            save(rec)
            say(rec, rec["state"])
            return 1
    print(f"log: {rec['log']}")
    return 0


def run_job(name: str) -> int:
    """The unit's process: becomes the job."""
    rec = load(name)
    os.makedirs(os.path.dirname(rec["log"]), exist_ok=True)
    out = os.open(rec["log"], os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    os.dup2(out, 1)
    os.dup2(out, 2)
    try:
        os.chdir(rec["cwd"])
        # AGENT_RUN_SELF stays in the job's environment: the store cleanup then keeps this program for _end.
        env = {**os.environ, **rec["env"]}
        os.execvpe(rec["argv"][0], rec["argv"], env)
    except OSError as exc:
        print(f"agent-run: {exc}", file=sys.stderr)
        return 127


def end(name: str) -> int:
    """ExecStopPost: the job is over, unless everything is being stopped around it."""
    how, status = os.environ.get("EXIT_CODE", ""), os.environ.get("EXIT_STATUS", "")
    result = os.environ.get("SERVICE_RESULT", "")
    manager = manager_state("--user")
    # The system's too: it stops other services, which a job may need, before this user's manager.
    if manager == "stopping" or manager_state("--system") == "stopping":
        # Also with exit 0: many programs end cleanly on SIGTERM, half way through.
        return 0    # the record stays "running": `resume` finds it after the restart
    with lock():
        rec = load(name)
        if result in ("oom-kill", "timeout", "watchdog", "resources"):
            rec["state"] = f"ended, {result}"
        elif how == "exited":
            rec["state"] = f"ended, exit {status}"
        else:
            rec["state"] = "ended, stopped" if result == "success" else f"ended, killed by {status or 'a signal'}"
        if not manager:
            rec["state"] += " (perhaps by a restart: the user manager did not answer)"
        say(rec, rec["state"])      # first: a full disk may fail the record, which then only repeats the job
        save(rec)
    return 0


def resume() -> int:
    """When the user manager comes up: what still counts as running was cut off."""
    failed = 0
    for name in [r["name"] for r in records()]:
        with lock():    # for each anew: a job that ends meanwhile waits for it
            try:
                rec = load(name)
                if rec["state"] != "running" or alive(rec["name"]):
                    continue
                if not rec["repeat"]:
                    why = "not repeated: not marked --repeat"
                elif rec["repeats"] >= MAX_REPEATS:
                    why = f"not repeated: started again {MAX_REPEATS} times already"
                elif time.time() - rec["started"] > REPEAT_WITHIN:
                    why = "not repeated: older than 2 days"
                else:
                    rec["repeats"] += 1
                    save(rec)
                    say(rec, f"cut off by a restart; started again {stamp()} ({rec['repeats']} of {MAX_REPEATS})")
                    try:
                        launch(rec)
                        continue
                    except (OSError, subprocess.SubprocessError) as exc:
                        why = f"starting it again failed: {exc}"
                rec["state"] = "cut off by a restart"
                say(rec, f"cut off by a restart (noticed {stamp()}); {why}")
                save(rec)
            except Exception as exc:  # one broken record must not keep the others down
                print(f"agent-run: {name}: {type(exc).__name__}: {exc}", file=sys.stderr)
                failed = 1
    return failed   # the unit tries again; what is settled or running is skipped then


def main() -> int:
    if len(sys.argv) == 3 and sys.argv[1] in ("_exec", "_end"):
        return run_job(sys.argv[2]) if sys.argv[1] == "_exec" else end(sys.argv[2])
    if sys.argv[1:] == ["_resume"]:
        return resume()
    ap = argparse.ArgumentParser(prog="agent-run", usage="see below", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter, allow_abbrev=False)
    ap.add_argument("--name")
    ap.add_argument("--repeat", action="store_true")
    ap.add_argument("--log")
    ap.add_argument("--cwd", default=".")
    ap.add_argument("-E", dest="env", action="append", default=[])
    ap.add_argument("-p", dest="property", action="append", default=[])
    ap.add_argument("--list", action="store_true")
    # Only what stands before -- is agent-run's: a --repeat of the command must not mark the job.
    own, dashes, command = sys.argv[1:], False, []
    if "--" in own:
        i = own.index("--")
        own, dashes, command = own[:i], True, own[i + 1:]
    args = ap.parse_args(own)
    args.command = command
    if args.list:
        for rec in records():
            print(f"{rec['name']}  {rec['state']}  repeats={rec['repeats']}  {rec['log']}")
        return 0
    if not dashes or not command:
        ap.error("the command goes after --")
    return start(args)


if __name__ == "__main__":
    os.environ.setdefault("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
    sys.exit(main())
