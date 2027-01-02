"""agent-run: a long job as a user unit that does not vanish without a word when the host or container restarts.

usage: agent-run --name NAME [--at TIME | --in SPAN] [--no-later-than TIME|SPAN] [--repeat] [--memory SIZE] [--log FILE] [--cwd DIR] [-E NAME=VALUE]... [-p PROPERTY=VALUE]... -- COMMAND [ARG]...
       agent-run --list
       agent-run --cancel NAME

Starts COMMAND as the systemd user unit NAME.service and returns. All its output goes to the log (default
~/.local/state/agent-run/NAME.log, begun anew by every agent-run), whose last line tells how it ended:

  agent-run: ended, exit 0                     (or: exit N, killed by SIGNAL, stopped, timeout)
  agent-run: ended, oom-kill: out of memory ...  (whose limit it was, and the job's peak)
  agent-run: cut off by a restart ...          (then "not repeated", or "started again")
  agent-run: ended, not started: ...           (a planned job: cancelled, too late, or it could not start)

--at      start then, not now: '2027-01-02 10:30', in this shell's time zone unless one follows ('... +07:00', '... UTC',
          '... Asia/Bangkok'). --in 3h (90s, 45m, 1h30m, 2d) counts from now. The plan is kept on disk: when everything was
          down at that time, the job starts as soon as it is up again. Once, like any job; --list shows the plan.
--no-later-than  a planned job that could not start by then is dropped, and its log says so: a time as for --at, or
          a span after the planned start (30m). With --repeat it is not started again after it either.
--cancel  drops a planned job that has not started yet.
--repeat  the job may run twice: after a restart that cut it off it starts again from its beginning, at most
          3 times and only within 2 days. Never for deploys, sends, or anything else that must happen once.
--memory  the most memory the job may use, e.g. 20G. Without it the default below holds: a job that needs more is
          ended, alone, before it takes the memory of everybody else's. Raise it only for a measured need.
-E        environment, besides PATH, TMPDIR, HERMES_SESSION_ID (whose job it is) and what a hermes started in the job
          finds its home and configuration by (HERMES_HOME, ...), which are taken over. Kept in a file: no secrets.
-p        as systemd-run's, e.g. CPUQuota=400% (not those that change when the unit counts as ended;
          the unit must be able to write its log and ~/.local/state/agent-run).
Stop it with `systemctl --user stop NAME`; it is not started again then.
When all jobs together run out of memory, those named *-ship, *-land or *-deploy are spared as long as others hold much.
"""
from __future__ import annotations

import argparse
import datetime
import fcntl
import json
import math
import os
import pwd
import re
import subprocess
import sys
import time
import zoneinfo

SYSTEMCTL = os.environ.get("AGENT_RUN_SYSTEMCTL", "systemctl")
SYSTEMD_RUN = os.environ.get("AGENT_RUN_SYSTEMD_RUN", "systemd-run")
SELF = os.environ.get("AGENT_RUN_SELF", "agent-run")
# For a timer that may wait for weeks: nothing keeps SELF's store path from the cleanup until then.
LASTING = os.environ.get("AGENT_RUN_LASTING", SELF)
STATE = os.path.expanduser("~/.local/state/agent-run")
MAX_REPEATS = 3
REPEAT_WITHIN = 2 * 86400
KEEP_RECORDS = 14 * 86400
# (./package.nix; the machine's values: services.hyperhermes.longJobs.memory)
MEMORY_MAX = os.environ.get("AGENT_RUN_MEMORY_MAX", "24G")
SWAP_MAX = os.environ.get("AGENT_RUN_SWAP_MAX", "4G")
MEMORY_MOST = os.environ.get("AGENT_RUN_MEMORY_MOST", "")      # no job may ask for more; "": no such bound
# Which hermes home this is, and the mark of a subagent's processes, which must go wherever HERMES_HOME goes
# (hermes' tools/code_execution_env.py). Names and paths, no secrets.
TAKEN_OVER = ("PATH", "TMPDIR", "HERMES_SESSION_ID", "HERMES_HOME", "HERMES_PROFILE", "HERMES_CONFIG", "HERMES_ENV",
              "HERMES_DELEGATED_CHILD_CONTEXT")
# What else this user's hermes runs with (../agents.nix): execute_code's python doesn't have it to pass on, and it
# names store paths, so it is read when the job starts, also when that is a repeat after an update.
AGENT_ENV = "/etc/hyperhermes/agent-env"
# Ended last when the jobs' common memory runs out.
LAST = re.compile(r"-(ship|land|deploy)[0-9]*$")
# With these the unit's end is no longer the job's end.
REFUSED = ("remainafterexit", "restart", "restartforceexitstatus", "killmode", "type", "execstoppost", "execstart", "sendsigkill")
KEYS = {"name", "argv", "cwd", "env", "properties", "repeat", "repeats", "state", "log", "started"}


def stamp(at: float | None = None) -> str:
    """Local time with its offset from UTC: who reads it may live in another zone."""
    return datetime.datetime.fromtimestamp(time.time() if at is None else at).astimezone().isoformat(" ", "seconds")


def span(text: str) -> int | None:
    """Seconds of 90s, 45m, 1h30m, 2d; None for anything else."""
    m = re.fullmatch(r"(?:(\d+)d)?(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?", text.strip())
    return sum(int(n or 0) * unit for n, unit in zip(m.groups(), (86400, 3600, 60, 1))) if m and text.strip() else None


def moment(text: str) -> int:
    """'2027-01-02 10:30', perhaps with an offset or a zone's name behind it, else in this process's zone."""
    words, zone = text.split(), None
    if ":" not in text:
        raise ValueError("date and time of day, please")
    if len(words) > 1 and words[-1][0].isalpha():
        zone = zoneinfo.ZoneInfo(words.pop())
    if len(words) > 1 and words[-1][0] in "+-":
        words[-2:] = [words[-2] + words[-1]]
    when = datetime.datetime.fromisoformat(" ".join(words))
    if zone and when.tzinfo:
        raise ValueError("two time zones")
    return math.ceil((when.replace(tzinfo=zone) if zone else when).timestamp())


def record_path(name: str) -> str:
    return f"{STATE}/{name}.json"


def load(name: str) -> dict:
    with open(record_path(name)) as f:
        return json.load(f)


def save(rec: dict) -> None:
    path = record_path(rec["name"])
    with open(f"{path}.tmp", "w") as f:
        json.dump(rec, f, indent=1)
        if "at" in rec:     # a power cut must neither lose the plan nor bring back one that was carried out
            f.flush()
            os.fsync(f.fileno())
    os.replace(f"{path}.tmp", path)
    if "at" in rec:
        d = os.open(STATE, os.O_RDONLY)
        try:
            os.fsync(d)
        finally:
            os.close(d)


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


def alive(name: str, kind: str = "service") -> bool:
    state = subprocess.run([SYSTEMCTL, "--user", "show", "-P", "ActiveState", f"{name}.{kind}"],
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


def stopping() -> bool:
    """The system counts too: it stops other services, which a job may need, before this user's manager."""
    return "stopping" in (manager_state("--user"), manager_state("--system"))


def size(text: str) -> int | None:
    """Bytes of a systemd size such as 16G; None for what is none (infinity, a percentage)."""
    m = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?)([KMGT]?)", text.strip())
    return int(float(m[1]) * 1024 ** " KMGT".index(m[2] or " ")) if m else None


def limits(rec: dict) -> list[str]:
    """The properties every job gets, unless its own say otherwise. Not kept in the record: a job that starts again
    after an update gets the limits of then."""
    own = {p.partition("=")[0].strip().lower() for p in rec["properties"]}
    # 300 as an agent's other commands (the default of hyperhermes' oom.toolScoreAdjust), so among them the size decides; its big nix
    # runs are at 700 (infra-space). A value below what the user manager may set is ignored by systemd.
    given = (("MemoryMax", MEMORY_MAX), ("MemorySwapMax", SWAP_MAX),
             ("OOMScoreAdjust", "0" if LAST.search(rec["name"]) else "300"))
    return [f"{k}={v}" for k, v in given if v and k.lower() not in own]


def launch(rec: dict) -> None:
    subprocess.run(
        [SYSTEMD_RUN, "--user", "--quiet", "--collect", f"--unit={rec['name']}", "--description=agent-run job",
         *(f"--property={p}" for p in (*limits(rec), *rec["properties"])), f"--property=ExecStopPost={SELF} _end {rec['name']}",
         SELF, "_exec", rec["name"]],
        check=True, timeout=90, stdin=subprocess.DEVNULL)


def plan_text(rec: dict) -> str:
    return f"planned for {stamp(rec['at'])}" + (f", no later than {stamp(rec['latest'])}" if rec["latest"] else "")


def too_late(rec: dict) -> bool:
    return bool(rec.get("latest")) and time.time() > rec["latest"]


def drop(rec: dict, why: str) -> None:
    """A planned job that will not run. The line reads as an end, for whoever waits for one."""
    rec.update(state=f"ended, not started: {why}", started=time.time())
    save(rec)
    say(rec, rec["state"])


def arm(rec: dict) -> None:
    """The timer of a planned job. It goes with the user manager; `resume` sets it again from the record."""
    subprocess.run(
        [SYSTEMD_RUN, "--user", "--quiet", "--collect", f"--unit=agent-run-at-{rec['name']}",
         "--description=agent-run's planned start", f"--on-calendar=@{rec['at']}",
         # a calendar time that passes before the timer is up never comes: then this one; else it finds nothing to do
         f"--on-active={max(0, math.ceil(rec['at'] - time.time())) + 5}", "--timer-property=AccuracySec=1s",
         "--property=Type=oneshot", "--property=Restart=on-failure", "--property=RestartSec=1min",
         LASTING, "_due", rec["name"]],
        check=True, timeout=90, stdin=subprocess.DEVNULL)


def due(rec: dict, by_timer: bool) -> int:
    """A planned job (the lock is held): set its timer, start it, or drop it. 1: try again in a minute."""
    now = time.time()
    if now < rec["at"]:
        if by_timer:
            return 1    # the clock was set back, and this timer may not come again
        if not any(alive(f"agent-run-at-{rec['name']}", kind) for kind in ("timer", "service")):
            arm(rec)
        return 0
    if stopping():
        return 0    # still planned: `resume` starts it after the restart
    if too_late(rec):
        drop(rec, f"too late at {stamp()}, was {plan_text(rec)}")
        return 0
    # First the record: whatever happens from here on, it is not started a second time.
    rec.update(state="running", started=now)
    save(rec)
    say(rec, f"start {stamp()}" + (f", late: was {plan_text(rec)}" if now - rec["at"] > 60 else ""))
    try:
        launch(rec)
    except (OSError, subprocess.SubprocessError) as exc:
        if isinstance(exc, subprocess.CalledProcessError) and stopping():
            rec["state"] = "planned"    # refused by a manager on its way down
            save(rec)
        elif isinstance(exc, subprocess.CalledProcessError) or not alive(rec["name"]):
            drop(rec, str(exc))     # (no answer in time: it may run all the same)
    return 0


def unarm(name: str) -> None:
    """Takes a planned start back. Its service may be waiting for the lock or for its next try: no timer of that name
    could be set then."""
    subprocess.run([SYSTEMCTL, "--user", "stop", f"agent-run-at-{name}.timer", f"agent-run-at-{name}.service"],
                   timeout=60, check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def cancel(name: str) -> int:
    with lock():
        rec = next((r for r in records() if r["name"] == name), None)
        if not rec or rec["state"] != "planned":
            sys.exit(f"agent-run: {name} is no planned job"
                     + (f" ({rec['state']}); a running one: systemctl --user stop {name}" if rec else ""))
        drop(rec, f"cancelled {stamp()}, was {plan_text(rec)}")
        unarm(name)
    return 0


def times(args) -> dict:
    """What --at, --in and --no-later-than add to the record."""
    now = time.time()
    if args.at is None and args.in_ is None:
        if args.latest is not None:
            sys.exit("agent-run: --no-later-than needs --at or --in")
        return {}
    if args.at is not None and args.in_ is not None:
        sys.exit("agent-run: --at or --in, not both")
    flag, text = ("--in", args.in_) if args.at is None else ("--at", args.at)
    try:
        if args.at is None:
            if not span(text):
                raise ValueError("a span such as 45m, 3h or 1h30m")
            at = math.ceil(now + span(text))
        else:
            at = moment(text)
            if at <= now:
                raise ValueError(f"{stamp(at)} is past, it is {stamp()}")
        latest = None
        if args.latest is not None:
            flag, text = "--no-later-than", args.latest
            after = span(text)
            latest = moment(text) if after is None else at + after
            if latest < at + 60:
                raise ValueError(f"leave it a minute at least after the start, {stamp(at)}")
        stamp(latest or at)     # a year that can't be shown
    except (ValueError, KeyError, OSError, OverflowError) as exc:
        sys.exit(f"agent-run: {flag} {text}: {exc}")
    return {"at": at, "latest": latest, "state": "planned"}


def start(args) -> int:
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,99}", args.name or ""):
        sys.exit("agent-run: --name: letters, digits, - and _ (it becomes the unit's name)")
    for p in args.property:
        if p.partition("=")[0].strip().lower() in REFUSED:
            sys.exit(f"agent-run: -p {p}: not possible, agent-run needs the unit to end with the job")
    if args.memory and not size(args.memory):
        sys.exit(f"agent-run: --memory {args.memory}: a size such as 20G (K, M, G or T)")
    properties = [*args.property, *([f"MemoryMax={args.memory}"] if args.memory else [])]
    for p in properties:
        key, _, value = p.partition("=")
        if key.strip().lower() != "memorymax":
            continue
        if MEMORY_MOST and not 0 < (size(value) or 0) <= size(MEMORY_MOST):
            sys.exit(f"agent-run: {p}: at most {MEMORY_MOST} for one job here, the others need the rest. Split the "
                     "work, e.g. one nix process per attribute instead of one for all.")
    env = {k: os.environ[k] for k in TAKEN_OVER if k in os.environ}
    for e in args.env:
        key, eq, value = e.partition("=")
        if not key or not eq:
            sys.exit(f"agent-run: -E {e}: NAME=VALUE")
        env[key] = value
    rec = {"name": args.name, "argv": args.command, "cwd": os.path.abspath(args.cwd), "env": env,
           "properties": properties, "repeat": args.repeat, "repeats": 0, "state": "running",
           "log": os.path.abspath(args.log or f"{STATE}/{args.name}.log"), "started": time.time(),
           **times(args)}
    try:
        alive(args.name)
    except (OSError, subprocess.SubprocessError) as exc:
        sys.exit(f"agent-run: no user manager to run jobs here (a confined shell?): {exc}")
    with lock():
        if alive(args.name):
            sys.exit(f"agent-run: {args.name}.service is running already")
        for old in records():
            if old["name"] == args.name and old["state"] == "planned":
                sys.exit(f"agent-run: {args.name} is {plan_text(old)} already (agent-run --cancel {args.name})")
            if old["state"] not in ("running", "planned") and time.time() - old["started"] > KEEP_RECORDS:
                os.remove(record_path(old["name"]))
        os.makedirs(os.path.dirname(rec["log"]), exist_ok=True)
        with open(rec["log"], "w"):
            pass
        say(rec, plan_text(rec) if "at" in rec else f"start {stamp()}")
        save(rec)
        try:
            if "at" in rec:
                unarm(args.name)    # an earlier plan's, which stays for some seconds after its start
                arm(rec)
            else:
                launch(rec)
        except (OSError, subprocess.SubprocessError) as exc:
            rec["state"] = f"not started: {exc}"
            save(rec)
            say(rec, rec["state"])
            return 1
    print(f"log: {rec['log']}")
    return 0


def agent_env() -> dict:
    try:
        with open(f"{AGENT_ENV}/{pwd.getpwuid(os.getuid()).pw_name}.json") as f:
            return json.load(f)
    except FileNotFoundError:
        return {}       # no agent's account
    except (OSError, ValueError, KeyError) as exc:
        print(f"agent-run: {AGENT_ENV}: {exc}", file=sys.stderr)
        return {}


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
        now = agent_env()
        env = {**os.environ, **now, **rec["env"]}
        if "at" in rec and now.get("PATH"):     # the cleanup may have taken programs of the day it was planned
            env["PATH"] = ":".join(p for p in (rec["env"].get("PATH"), now["PATH"]) if p)
        if LAST.search(name):
            env["AGENT_RUN_LAST"] = "1"     # the agents' bash and nix then don't raise their OOM score
        os.execvpe(rec["argv"][0], rec["argv"], env)
    except OSError as exc:
        print(f"agent-run: {exc}", file=sys.stderr)
        return 127


def out_of_memory(name: str) -> str:
    """Whose limit ended processes of this unit, from its cgroup (ExecStopPost runs in it); "" if none did."""
    try:
        with open("/proc/self/cgroup") as f:
            path = next(line[3:].strip() for line in f if line.startswith("0::"))
        # systemd may run this in a sub-cgroup of the unit's; above it is the user manager's, user@<uid>.service
        above, own, _ = f"{path}/".rpartition(f"/{name}.service/")
        if not own:
            return ""
        unit = f"/sys/fs/cgroup{above}/{name}.service"
        with open(f"{unit}/memory.events") as f:
            events = {k: int(v) for k, v in (line.split() for line in f)}
        if not events.get("oom_kill"):
            return ""
        figures = []
        for name in ("memory.peak", "memory.max"):
            with open(f"{unit}/{name}") as f:
                text = f.read().strip()
            figures.append(f"{int(text) / 2**30:.1f}G" if text.isdigit() else "none")
    except (OSError, ValueError, StopIteration) as exc:
        print(f"agent-run: memory figures: {exc}", file=sys.stderr)
        return ""
    peak, most = figures
    # "oom" counts where the limit was reached: here, or only further up
    if events.get("oom"):
        return f"out of memory: the job reached its own limit of {most} (split the work, or --memory for more)"
    return (f"out of memory: not by its own limit of {most} (it had used up to {peak}): all jobs together reached "
            "theirs, or the machine ran out")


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
        memory = out_of_memory(name)
        if memory:
            rec["state"] += f": {memory}"
        if not manager:
            rec["state"] += " (perhaps by a restart: the user manager did not answer)"
        say(rec, rec["state"])      # first: a full disk may fail the record, which then only repeats the job
        save(rec)
    return 0


def resume(planned: str | None = None) -> int:
    """When the user manager comes up: what still counts as running was cut off, and planned jobs need their timers.
    With a name: that planned job's timer went off."""
    failed = 0
    for name in [planned] if planned else [r["name"] for r in records()]:
        with lock():    # for each anew: a job that ends meanwhile waits for it
            try:
                rec = load(name)
                if rec["state"] == "planned":
                    failed |= due(rec, bool(planned))
                    continue
                if planned or rec["state"] != "running" or alive(rec["name"]):
                    continue
                if not rec["repeat"]:
                    why = "not repeated: not marked --repeat"
                elif rec["repeats"] >= MAX_REPEATS:
                    why = f"not repeated: started again {MAX_REPEATS} times already"
                elif time.time() - rec["started"] > REPEAT_WITHIN:
                    why = "not repeated: older than 2 days"
                elif too_late(rec):
                    why = f"not repeated: was {plan_text(rec)}"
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
    if len(sys.argv) == 3 and sys.argv[1] == "_due":
        return resume(sys.argv[2])
    here = f"Default limit here: {MEMORY_MAX} and {SWAP_MAX} of swap" + (f"; --memory up to {MEMORY_MOST}." if MEMORY_MOST else ".")
    ap = argparse.ArgumentParser(prog="agent-run", usage="see below", description=f"{__doc__}{here}\n",
                                 formatter_class=argparse.RawDescriptionHelpFormatter, allow_abbrev=False)
    ap.add_argument("--name")
    ap.add_argument("--at")
    ap.add_argument("--in", dest="in_")
    ap.add_argument("--no-later-than", dest="latest")
    ap.add_argument("--cancel")
    ap.add_argument("--repeat", action="store_true")
    ap.add_argument("--log")
    ap.add_argument("--memory")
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
            state = plan_text(rec) if rec["state"] == "planned" else rec["state"]
            print(f"{rec['name']}  {state}  repeats={rec['repeats']}  {rec['log']}")
        return 0
    if args.cancel is not None:
        return cancel(args.cancel)
    if not dashes or not command:
        ap.error("the command goes after --")
    return start(args)


if __name__ == "__main__":
    os.environ.setdefault("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
    sys.exit(main())
