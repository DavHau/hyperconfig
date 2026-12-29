"""job-doctor-scan: one place that knows "a scheduled job failed"
(../job-doctor.nix), and the debounced trigger of the job-doctor agent job.

  scan      print {"failures": [...], "errors": [...]} as JSON: the guest's
            failed units (every agent job's, the decision units', any
            other), the jobs whose start was asked for but whose run never
            began (../agent-job-lost.nix), the stale recurring tasks
            (`recurring-json`, Mimir's view of ../../recurring-tasks) and
            the failing or overdue
            hermes cron jobs of Dave's own agents on som (read-only, by
            running this file there as `cron-read`). A source that cannot
            be read is an entry in "errors", never a failure.
  trigger   scan, and start job-doctor.service when a failure is new
            (its key not handled in the last HANDLED_FOR), no run is
            going, the last trigger was MIN_GAP ago or more and fewer than
            MAX_PER_DAY triggers happened in 24 h. job-doctor's own units
            are never failures (no loops), only a dropped start of it is.
  mark      scan, print it, and record all failures as handled and this
            as a start (job-doctor's own run, its prompt hook: the
            daily sweep then counts as a start too)
  cron-read <home>...  (on som, as root) the cron jobs of those
            HERMES_HOMEs, all profiles, as JSON on stdout.

Every failure: {key, source, name, why, ...}. The key changes with each
new failure of the same job (a new failed run, a new last_run_at), so a
job that fails again is new again.
"""

import argparse
import fcntl
import json
import os
import pwd
import signal
import subprocess
import sys
import time
from datetime import datetime, timezone

MIN_GAP = 30 * 60
MAX_PER_DAY = 4
HANDLED_FOR = 7 * 86400  # past that only the daily sweep (mark) revisits it
CRON_OVERDUE = 2 * 3600
LOST_AFTER = 30 * 60  # a boot or switch catches a lost run up before that
CRON_TIMEOUT = 60
JUST_DONE = 20 * 60  # a success this fresh may not be in Mimir yet (export 5 min, scrape)
JOBS_MAX_BYTES = 1 << 20
ERR_MAX = 300
SELF = ("job-doctor.service", "job-doctor-trigger.service", "job-doctor-failed-notice.service")


def log(msg):
    print(f"job-doctor-scan: {msg}", file=sys.stderr)


def run(cmd, timeout=120, stdin=None):
    """(rc, stdout); rc None when it could not run or timed out."""
    try:
        p = subprocess.run(cmd, input=stdin, capture_output=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as e:
        return None, str(e)
    return p.returncode, p.stdout.decode("utf-8", "replace")


# ---- (a) the guest's failed units -----------------------------------------

def failed_units(list_failed, show):
    """list_failed() -> text of `systemctl list-units --state=failed
    --plain --no-legend`; show(unit) -> {prop: value}."""
    out = []
    for line in list_failed().splitlines():
        parts = line.split()
        if not parts:
            continue
        unit = parts[0].lstrip("●").strip() or (parts[1] if len(parts) > 1 else "")
        if not unit or unit in SELF:
            continue
        p = show(unit)
        at = p.get("StateChangeTimestamp", "")
        out.append({"key": f"unit:{unit}:{at}", "source": "unit", "name": unit,
                    "why": f"failed ({p.get('Result', '?')}) since {at or '?'}"})
    return out


def systemctl_list_failed():
    rc, out = run(["systemctl", "list-units", "--state=failed", "--plain", "--no-legend", "--no-pager"])
    if rc is None:
        raise OSError(out)
    return out


def systemctl_show(unit):
    _, out = run(["systemctl", "show", "-p", "Result,StateChangeTimestamp,ActiveState", unit])
    props = {}
    for line in (out or "").splitlines():
        k, _, v = line.partition("=")
        props[k] = v
    return props


def lost_runs(commands, runner, now, errors):
    """{job: its <job>-lost command} -> failures: a start was asked for, the
    run never started, no unit failed."""
    out = []
    for job, cmd in sorted((commands or {}).items()):
        # job-doctor's own counts, too: it never ran, so this is no loop
        rc, text = runner([cmd], timeout=60)
        if rc is None:
            errors.append(f"lost runs of {job}: not run: {text}"[:ERR_MAX])
            continue
        if rc != 0 or not text.strip().isdigit() or now - int(text) < LOST_AFTER:
            continue
        due = datetime.fromtimestamp(int(text), timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
        out.append({"key": f"lost:{job}:{text.strip()}", "source": "lost", "name": f"{job}.service",
                    "why": f"its start was due {due}, the run never started"})
    return out


# ---- (b) the fleet's recurring tasks ---------------------------------------

def stale_tasks(status, guest_units=(), now=None, running=lambda unit: False):
    """recurring-json's {tasks: [{task, fresh, host, problems}]} -> failures.
    A task whose unit already shows as a failed guest unit is left out
    (one failure, one entry). A late task whose guest unit runs right now
    (running(unit)) is listed, but starts no run: its repair is under way,
    and if that fails, the unit's own failure is new."""
    out = []
    if not isinstance(status, dict) or not isinstance(status.get("tasks"), list):
        raise ValueError("recurring status without tasks")
    for t in status["tasks"]:
        if not isinstance(t, dict) or t.get("fresh") is True:
            continue
        name = str(t.get("task") or "?")[:100]
        if f"{name}.service" in guest_units or f"{name}.service" in SELF:
            continue
        probs = [p for p in t.get("problems") or [] if isinstance(p, dict)]
        kinds = sorted({str(p.get("kind")) for p in probs})
        whys = "; ".join(f"{p.get('kind')}: {p.get('why')}{span(p)}" for p in probs)
        # never succeeded yet (a new weekly job whose day has not come):
        # the daily sweep looks, the trigger does not start a run for it
        new = bool(probs) and all(p.get("why") == "no success on record" for p in probs)
        going = bool(probs) and kinds == ["run"] and running(f"{name}.service")
        if going:
            whys += "; its unit is running now or has just succeeded"
        # when it last succeeded (now - age: constant while it stays
        # stale), so a task that recovers and goes stale again is new
        since = ",".join(str(round(((now or time.time()) - p["age"]) / 3600)) if isinstance(p.get("age"), (int, float)) else "-"
                         for p in probs)
        out.append({"key": f"recurring:{name}:{','.join(kinds)}:{since}", "source": "recurring", "name": name,
                    "host": str(t.get("host") or "?")[:60], "repair": t.get("repair"),
                    "why": (whys or "stale")[:ERR_MAX], "trigger": not new and not going})
    return out


def hours(v):
    return round(v / 3600, 1) if isinstance(v, (int, float)) else "?"


def span(p):
    return f" ({hours(p.get('age'))} h, SLO {hours(p.get('slo'))} h)" if p.get("age") is not None else ""


# ---- (c) Dave's hermes cron jobs -------------------------------------------

def parse_time(s):
    if not isinstance(s, str) or not s:
        return None
    try:
        t = datetime.fromisoformat(s)
    except ValueError:
        return None
    if t.tzinfo is None:
        t = t.replace(tzinfo=timezone.utc)
    return t.timestamp()


def read_jobs(path):
    """A jobs.json, bounded, never through a symlink; None when unreadable."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if st.st_mode & 0o170000 != 0o100000 or st.st_size > JOBS_MAX_BYTES:
            return None
        with os.fdopen(fd, "rb", closefd=False) as f:
            raw = f.read(JOBS_MAX_BYTES + 1)
    finally:
        os.close(fd)
    try:
        data = json.loads(raw)
    except Exception:
        return None
    jobs = data.get("jobs") if isinstance(data, dict) else data
    return jobs if isinstance(jobs, list) else None


def cron_read(homes):
    """{agent: {profile: [job, ...] | None} | None} for agent=home pairs,
    each read by a child running as the agent (when we are root), as
    ../../recurring-tasks reads them; only the fields job-doctor needs.
    No error text: agents write it from outside input, so the run reads
    it itself (`hermes cron runs`) while diagnosing, as data."""
    out = {}
    for pair in homes:
        agent, _, home = pair.partition("=")
        out[agent] = read_as(agent, home)
    return out


def read_as(agent, home):
    if os.geteuid() != 0:
        return read_home(home)
    try:
        pw = pwd.getpwnam(agent)
    except KeyError:
        return {"_unreadable": None}
    if pw.pw_uid == 0:
        return {"_unreadable": None}
    r, w = os.pipe()
    pid = os.fork()
    if pid == 0:
        code = 1
        try:
            os.close(r)
            signal.alarm(CRON_TIMEOUT)  # a hung filesystem: give up
            os.setgroups([])
            os.setresgid(pw.pw_gid, pw.pw_gid, pw.pw_gid)
            os.setresuid(pw.pw_uid, pw.pw_uid, pw.pw_uid)
            data = json.dumps(read_home(home)).encode()
            while data:
                data = data[os.write(w, data):]
            code = 0
        except BaseException:
            pass
        finally:
            os._exit(code)
    os.close(w)
    buf = b""
    with os.fdopen(r, "rb") as f:
        buf = f.read(8 * JOBS_MAX_BYTES)
    _, status = os.waitpid(pid, 0)
    try:
        if status == 0:
            return json.loads(buf)
    except ValueError:
        pass
    return {"_unreadable": None}


def read_home(home):
    keep = ("id", "name", "enabled", "state", "last_status", "last_run_at", "next_run_at")
    if not os.path.isdir(home):
        return None
    profiles = {"default": os.path.join(home, "cron", "jobs.json")}
    try:
        for p in sorted(os.listdir(os.path.join(home, "profiles")))[:200]:
            profiles[p] = os.path.join(home, "profiles", p, "cron", "jobs.json")
    except OSError:
        pass
    per = {}
    for prof, path in profiles.items():
        if not os.path.exists(path):
            continue
        jobs = read_jobs(path)
        per[prof] = None if jobs is None else [
            {k: (str(j.get(k))[:100] if k == "name" and j.get(k) is not None else j.get(k)) for k in keep}
            for j in jobs if isinstance(j, dict)]
    return per


def cron_failures(data, now):
    """cron_read's output -> failures: enabled jobs whose last run did not
    end ok, or that are overdue by CRON_OVERDUE (the scheduler stopped)."""
    out = []
    for agent, per in sorted((data or {}).items()):
        if isinstance(per, dict) and "_unreadable" in per:
            out.append({"key": f"cron:{agent}:unreadable", "source": "cron", "name": agent, "agent": agent,
                        "why": "its cron state could not be read as the agent (timeout, permissions, size)"})
            continue
        if per is None:
            out.append({"key": f"cron:{agent}:home-missing", "source": "cron", "name": agent, "agent": agent,
                        "why": "its HERMES_HOME is gone (moved? job-doctor's list of homes is stale)"})
            continue
        for prof, jobs in sorted((per or {}).items()):
            if jobs is None:
                out.append({"key": f"cron:{agent}:{prof}:unreadable", "source": "cron", "name": f"{agent}/{prof}",
                            "agent": agent, "profile": prof, "why": "jobs.json unreadable"})
                continue
            for j in jobs:
                if not isinstance(j, dict) or j.get("enabled") is not True:
                    continue
                jid = str(j.get("id") or "?")[:40]
                # agents write jobs.json: only well-formed times reach the prompt
                last = j.get("last_run_at") if parse_time(j.get("last_run_at")) else None
                due = j.get("next_run_at") if parse_time(j.get("next_run_at")) else None
                last, due = (str(x)[:40] if x else x for x in (last, due))
                base = {"source": "cron", "agent": agent, "profile": prof, "job_id": jid,
                        "name": f"{agent}/{prof}: {str(j.get('name') or jid)[:100]}"}
                if j.get("last_status") not in (None, "ok"):
                    out.append(dict(base, key=f"cron:{agent}:{prof}:{jid}:{last}",
                                    why=f"last run {last} ended {str(j.get('last_status'))[:40]}"))
                    continue
                nxt = parse_time(due)
                if j.get("state") == "scheduled" and nxt is not None and now - nxt > CRON_OVERDUE:
                    out.append(dict(base, key=f"cron:{agent}:{prof}:{jid}:overdue:{due}",
                                    why=f"overdue: due {due}, not run"))
    return out


# ---- scan and trigger ------------------------------------------------------

def scan(cfg, now=None, list_failed=None, show=None, runner=None, running=None):
    fixed_now = now is not None
    now = now or time.time()
    list_failed = list_failed or systemctl_list_failed
    show = show or systemctl_show
    runner = runner or run
    running = running or unit_going
    failures, errors = [], []
    units = []
    try:
        units = failed_units(list_failed, show)
    except OSError as e:
        errors.append(f"failed units: {e}"[:ERR_MAX])
    failures += units
    failures += lost_runs(cfg.get("lost"), runner, now, errors)
    if cfg.get("recurring_command"):
        rc, out = runner(["bash", "-c", cfg["recurring_command"]], timeout=180)
        now = now if fixed_now else time.time()
        try:
            if rc != 0:
                # rc None: it could not run at all (out: the OSError)
                raise ValueError(f"exit {rc}" if rc is not None else f"not run: {out}")
            failures += stale_tasks(json.loads(out), {u["name"] for u in units}, now, running)
        except ValueError as e:
            errors.append(f"recurring tasks: {e}"[:ERR_MAX])
    if cfg.get("cron_homes"):
        cmd = cfg["cron_ssh"] + ["python3", "-", "cron-read"] + [f"{a}={h}" for a, h in sorted(cfg["cron_homes"].items())]
        with open(cfg.get("self", __file__), "rb") as f:
            rc, out = runner(cmd, timeout=120, stdin=f.read())
        try:
            if rc != 0:
                # rc None: it could not run at all (out: the OSError)
                raise ValueError(f"exit {rc}" if rc is not None else f"not run: {out}")
            failures += cron_failures(json.loads(out), now)
        except ValueError as e:
            errors.append(f"hermes cron: {e}"[:ERR_MAX])
    return {"failures": failures, "errors": errors, "at": int(now)}


def load_state(path):
    try:
        with open(path) as f:
            s = json.load(f)
        if isinstance(s, dict):
            return {"handled": dict(s.get("handled") or {}), "runs": list(s.get("runs") or [])}
    except (OSError, ValueError, TypeError):
        pass
    return {"handled": {}, "runs": []}


def save_state(path, s):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(s, f, sort_keys=True)
    os.replace(tmp, path)


def decide(state, failures, now, busy, max_per_day=MAX_PER_DAY):
    """(start?, why, new state). Pure: the debounce and the limits."""
    handled = {k: t for k, t in state["handled"].items() if isinstance(t, (int, float)) and now - t < HANDLED_FOR}
    runs = [t for t in state["runs"] if isinstance(t, (int, float)) and now - t < 86400]
    new = [f["key"] for f in failures if f["key"] not in handled and f.get("trigger", True)]
    s = {"handled": handled, "runs": runs}
    if not new:
        return False, "nothing new", s
    if busy:
        return False, "job-doctor is running; the new failures wait for the next check", s
    if runs and now - max(runs) < MIN_GAP:
        return False, f"last start {int(now - max(runs))}s ago (< {MIN_GAP}s)", s
    if len(runs) >= max_per_day:
        return False, f"{len(runs)} starts in 24 h: the daily sweep takes the rest", s
    for k in new:
        handled[k] = now
    runs.append(now)
    return True, f"{len(new)} new: {', '.join(new)[:500]}", s


def unit_busy(unit):
    _, out = run(["systemctl", "show", "-p", "ActiveState", "--value", unit])
    return (out or "").strip() in ("active", "activating", "deactivating", "reloading")


def unit_going(unit, now=None, runner=None):
    """Running, or ended well within JUST_DONE: a late task needs no repair."""
    _, out = (runner or run)(["systemctl", "show", "--timestamp=unix", "-p", "ActiveState,Result,ExecMainStatus,ExecMainExitTimestamp", unit])
    p = dict(line.partition("=")[::2] for line in (out or "").splitlines())
    if p.get("ActiveState") in ("active", "activating", "deactivating", "reloading"):
        return True
    at = p.get("ExecMainExitTimestamp", "").lstrip("@")
    ok = [p.get(k) for k in ("ActiveState", "Result", "ExecMainStatus")] == ["inactive", "success", "0"]
    return ok and at.isdigit() and 0 <= (now or time.time()) - int(at) < JUST_DONE


def note_request(path):
    """Before the start, which is noted as done although a shutdown can still
    drop it: a request newer than the run's own mark is a lost run
    (../agent-job-lost.nix)."""
    if not path:
        return
    try:
        os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
        with open(path, "a"):
            os.utime(path)
    except OSError as e:
        log(f"{path}: {e}")


def locked(path):
    """An exclusive flock beside the state file (trigger and mark both write it)."""
    fd = os.open(path + ".lock", os.O_RDWR | os.O_CREAT | os.O_CLOEXEC, 0o600)
    fcntl.flock(fd, fcntl.LOCK_EX)
    return os.fdopen(fd)


def cmd_mark(cfg, now=None):
    """The run itself (job-doctor's prompt hook): scan, print the result,
    and record every failure as handled and the run as a start, so the
    trigger does not start a second run for what this one sees."""
    now = now or time.time()
    result = scan(cfg, now)
    with locked(cfg["state"]):
        st = load_state(cfg["state"])
        for f in result["failures"]:
            # (a running task's: not yet, its run may still get lost)
            if f.get("trigger", True):
                st["handled"][f["key"]] = now
        st["runs"] = [t for t in st["runs"] if isinstance(t, (int, float)) and now - t < 86400] + [now]
        st["handled"] = {k: t for k, t in st["handled"].items() if isinstance(t, (int, float)) and now - t < HANDLED_FOR}
        save_state(cfg["state"], st)
    json.dump(result, sys.stdout, indent=1)
    sys.stdout.write("\n")
    return 0


def cmd_trigger(cfg, now=None, busy=None, start=None):
    now = now or time.time()
    result = scan(cfg, now)
    for e in result["errors"]:
        log(e)
    with locked(cfg["state"]):
        return _trigger(cfg, result, now, busy, start)


def _trigger(cfg, result, now, busy, start):
    state_path = cfg["state"]
    st = load_state(state_path)
    is_busy = busy() if busy else unit_busy("job-doctor.service")
    go, why, st = decide(st, result["failures"], now, is_busy, cfg.get("max_per_day", MAX_PER_DAY))
    log(why)
    if go:
        note_request(cfg.get("requested"))
        if start:
            ok = start()
        else:
            rc, out = run(["systemctl", "start", "--no-block", "job-doctor.service"])
            ok = rc == 0
            if not ok:
                log(f"starting job-doctor.service failed: {out}")
        if not ok:
            return 1
    save_state(state_path, st)
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(prog="job-doctor-scan")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for c in ("scan", "trigger", "mark"):
        sub.add_parser(c).add_argument("--config", required=True)
    cr = sub.add_parser("cron-read")
    cr.add_argument("homes", nargs="*", help="agent=HERMES_HOME")
    args = ap.parse_args(argv)
    if args.cmd == "cron-read":
        json.dump(cron_read(args.homes), sys.stdout)
        return 0
    with open(args.config) as f:
        cfg = json.load(f)
    if args.cmd == "scan":
        json.dump(scan(cfg), sys.stdout, indent=1)
        sys.stdout.write("\n")
        return 0
    if args.cmd == "mark":
        return cmd_mark(cfg)
    return cmd_trigger(cfg)


if __name__ == "__main__":
    sys.exit(main())
