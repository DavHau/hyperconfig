"""recurring-tasks: the freshness registry's probe, exporter and status
(./default.nix says what and why; tested by ./test_recurring_tasks.py).

    recurring-tasks probe  --config FILE   run the result probes, write their JSON
    recurring-tasks export --config FILE   write the textfile metrics
    recurring-tasks status --registry FILE --url MIMIR   fresh/stale per task as JSON

probe (unprivileged, network): each task's result command prints the unix
time its result was made (e.g. main's nixpkgs lastModified); the times go
to one JSON file, renamed into place.

export (root, every 5 min): per task of this host
  recurring_task_last_success_seconds{task}  unix time of the unit's last
      successful run: the newest of systemd's "Deactivated successfully"
      journal entry (PID 1's own, so no process can forge it) and the
      unit's current Result/ExecMainExitTimestamp. `container` reads the
      guest's units and journal from the host (systemctl/journalctl -M).
      Absent when no success is on record.
  recurring_task_result_age_seconds{task}  now minus the probe's time;
      absent when the probe failed or its file is older than 3 h.
  recurring_task_slo_seconds{task,kind=run|result}  the limits.
  recurring_tasks_exporter_last_run_seconds  the dead man's switch.
  hermes_cron_jobs_{enabled,failing}{agent}  hermes agents' own cron
      jobs (jobs.json of every profile; failing = enabled and the last
      run's status is not ok). Counts only, nothing alerts on them yet.
      Each agent's files are read by a child running as that agent's
      user (read_cron_as), so a path the agent controls can never lead
      root's reads elsewhere, and whatever its files hold can only lose
      that agent's own counts, never the metrics file.

status (edi, for the morning brief): the registry's tasks against
Mimir's current series, judged as the alert rule does (../promql.nix),
plus "not reported at all" (the host or its exporter is down).
"""

import argparse
import contextlib
import json
import os
import pwd
import select
import re
import subprocess
import sys
import time
import urllib.parse
import urllib.request

# systemd's SD_MESSAGE_UNIT_SUCCESS ("<unit>: Deactivated successfully.")
MSG_UNIT_SUCCESS = "7ad2d189f7e94e70a38c781354912448"
PROBE_MAX_AGE = 3 * 3600
JOBS_MAX_BYTES = 1 << 20
CRON_TIMEOUT = 30
TS_RE = re.compile(r"^[0-9]{1,11}(\.[0-9]+)?$")


def log(msg):
    print(f"recurring-tasks: {msg}", file=sys.stderr)


def write_atomic(path, text):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(text)
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


# ---- export -------------------------------------------------------------

def run(cmd, timeout=60):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as e:
        log(f"{cmd[0]}: {e}")
        return None
    if p.returncode != 0:
        # journalctl -M exits 1 with no matches on some versions; not worth a line
        return None
    return p.stdout


def machine_args(machine):
    return ["-M", machine] if machine else []


def journal_last_success(unit, machine):
    out = run(["journalctl", *machine_args(machine), "-q", "--no-pager", "-o", "json", "-r", "-n", "1",
               "_PID=1", f"UNIT={unit}", f"MESSAGE_ID={MSG_UNIT_SUCCESS}"])
    for line in (out or "").splitlines():
        try:
            return int(json.loads(line)["__REALTIME_TIMESTAMP"]) / 1e6
        except (ValueError, KeyError, TypeError):
            continue
    return None


def parse_show(text):
    props = {}
    for line in (text or "").splitlines():
        k, sep, v = line.partition("=")
        if sep:
            props[k] = v
    return props


def show_last_success(unit, machine):
    """The unit's last run, if it is over and succeeded."""
    p = parse_show(run(["systemctl", *machine_args(machine), "show", "--timestamp=unix",
                        "-p", "ActiveState,Result,ExecMainStatus,ExecMainExitTimestamp", unit]))
    ts = p.get("ExecMainExitTimestamp", "")
    if p.get("ActiveState") != "inactive" or p.get("Result") != "success" or p.get("ExecMainStatus") != "0":
        return None
    if not ts.startswith("@") or not TS_RE.match(ts[1:]) or float(ts[1:]) <= 0:
        return None
    return float(ts[1:])


def last_success(unit, machine):
    ts = [t for t in (journal_last_success(unit, machine), show_last_success(unit, machine)) if t]
    return max(ts) if ts else None


def read_probe(path, now):
    try:
        with open(path) as f:
            data = json.load(f)
        at = float(data.get("at", 0))
        results = data.get("results", {})
    except (OSError, ValueError, AttributeError, TypeError):
        return {}
    if not isinstance(results, dict) or now - at > PROBE_MAX_AGE:
        return {}
    return {k: float(v) for k, v in results.items() if isinstance(v, (int, float)) and not isinstance(v, bool)}


def read_jobs(home, rel):
    """jobs.json under an agent's HERMES_HOME, never through a symlink out
    of it, bounded; None when unreadable."""
    path = os.path.join(home, rel)
    real_home = os.path.realpath(home)
    if not os.path.realpath(path).startswith(real_home + os.sep):
        return None
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not (st.st_mode & 0o170000 == 0o100000) or st.st_size > JOBS_MAX_BYTES:
            return None
        with os.fdopen(fd, "rb", closefd=False) as f:
            raw = f.read(JOBS_MAX_BYTES + 1)
    finally:
        os.close(fd)
    try:
        data = json.loads(raw)
    except Exception:  # ValueError, RecursionError (deeply nested), MemoryError
        return None
    jobs = data.get("jobs") if isinstance(data, dict) else data
    return jobs if isinstance(jobs, list) else None


def cron_counts(home):
    rels = ["cron/jobs.json"]
    try:
        for p in sorted(os.listdir(os.path.join(home, "profiles")))[:200]:
            rels.append(os.path.join("profiles", p, "cron", "jobs.json"))
    except OSError:
        pass
    enabled = failing = 0
    seen = False
    for rel in rels:
        jobs = read_jobs(home, rel)
        if jobs is None:
            continue
        seen = True
        for j in jobs:
            if not isinstance(j, dict) or j.get("enabled") is not True:
                continue
            enabled += 1
            if j.get("last_status") not in (None, "ok"):
                failing += 1
    return (enabled, failing) if seen else None


# ---- hermes resume misses ------------------------------------------------
# Work a restart interrupted that was not taken up again (Dave: sessions,
# subagents and jobs must continue by themselves after any restart). Two
# sources per profile home, both read as the agent:
#   - hermes' own record (hyperhermes hermes-resume-long-sessions.patch):
#     logs/resume-misses.jsonl, one line per miss {at, kind, session, why};
#   - an independent check that does not trust hermes to notice (a dropped
#     patch, a dashboard that never started): a turn marker written before
#     the dashboard's current start (or while it is down) and older than
#     RESUME_GRACE; a subagent parked for re-dispatch for over RESUME_GRACE;
#     a subagent whose owner died and that ended "outcome unknown".
# Per (profile, kind) the larger of the two counts (one miss seen by both is
# one miss). RESUME_GRACE is past hermes' last startup retry pass and its
# resume audit (30 min after the start), so work a late pass reopened is no
# miss.
RESUME_WINDOW = 24 * 3600
RESUME_GRACE = 35 * 60
MISSES_MAX_BYTES = 1 << 20
RESUME_KINDS = ("turn", "subagent", "startup")


def read_small(path, limit, tail=False):
    """A regular file's bytes (no symlink, at most `limit`), or None. tail:
    a larger file gives its last `limit` bytes (from a line start) instead."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not (st.st_mode & 0o170000 == 0o100000) or (st.st_size > limit and not tail):
            return None
        with os.fdopen(fd, "rb", closefd=False) as f:
            if st.st_size > limit:
                f.seek(st.st_size - limit)
                data = f.read(limit)
                return data[data.find(b"\n") + 1:]
            return f.read(limit + 1)
    finally:
        os.close(fd)


def pid_alive(pid, start_time):
    """Is the marker's writer (pid + its start time, as hermes records it) still running? None: unknowable.
    Runs as the agent in the host's pid namespace (or the guest's, via systemd-run)."""
    if type(pid) is not int or pid <= 0:
        return None
    try:
        with open(f"/proc/{pid}/stat", "rb") as f:
            fields = f.read().rsplit(b")", 1)[1].split()
        if start_time is None:
            return True
        boot = None
        with open("/proc/stat", "rb") as f:
            for line in f:
                if line.startswith(b"btime "):
                    boot = int(line.split()[1])
        started = boot + int(fields[19]) / os.sysconf("SC_CLK_TCK")
        return abs(started - float(start_time)) < 2.0
    except FileNotFoundError:
        return False
    except Exception:
        return None


def resume_misses(home, now, dashboard_since):
    """{(profile, kind): [total, recent]} for one agent's homes. dashboard_since:
    unix time the agent's dashboard (re)started, None when it is not running."""
    import sqlite3
    homes = [("default", home)]
    try:
        for p in sorted(os.listdir(os.path.join(home, "profiles")))[:200]:
            d = os.path.join(home, "profiles", p)
            if os.path.isdir(d) and not os.path.islink(d):
                homes.append((p, d))
    except OSError:
        pass
    own, ind = {}, {}

    def add(out, profile, kind, at):
        c = out.setdefault((profile, kind), [0, 0])
        c[0] += 1
        if now - at <= RESUME_WINDOW:
            c[1] += 1
    for profile, h in homes:
        for k in RESUME_KINDS:
            own.setdefault((profile, k), [0, 0])
        for name in ("resume-misses.jsonl.1", "resume-misses.jsonl"):
            raw = read_small(os.path.join(h, "logs", name), MISSES_MAX_BYTES, tail=True)
            for line in (raw or b"").splitlines():
                try:
                    m = json.loads(line)
                    kind, at = str(m["kind"]), float(m["at"])
                except Exception:
                    continue
                if kind in RESUME_KINDS:
                    add(own, profile, kind, at)
        raw = read_small(os.path.join(h, "desktop", "interrupted_turns.json"), 8 * MISSES_MAX_BYTES)
        try:
            markers = json.loads(raw) if raw else {}
        except Exception:
            markers = {}
        for entry in (markers.values() if isinstance(markers, dict) else []):
            try:
                started = float(entry.get("started_at") or 0)
            except Exception:
                continue
            if not entry.get("auto_continue", True) or now - started < RESUME_GRACE:
                continue
            # a live writer is a running turn (this dashboard's or a sibling backend's), never a miss
            if pid_alive(entry.get("writer_pid"), entry.get("writer_start_time")) is True:
                continue
            # written by an earlier dashboard process (or none runs) and still there well after the start
            if dashboard_since is None or (started < dashboard_since and now - dashboard_since > RESUME_GRACE):
                add(ind, profile, "turn", started)
        db = os.path.join(h, "state.db")
        if not os.path.isfile(db) or os.path.islink(db):
            continue
        try:
            with contextlib.closing(sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=10)) as conn:
                if not conn.execute("SELECT 1 FROM sqlite_master WHERE name='async_delegations'").fetchone():
                    continue
                for (at,) in conn.execute(
                        "SELECT updated_at FROM async_delegations WHERE state='resuming' AND updated_at < ?",
                        (now - RESUME_GRACE,)).fetchall():
                    add(ind, profile, "subagent", float(at or now))
                # a dashboard chat's subagent (a CLI quitting mid-run is no restart)
                for (at,) in conn.execute(
                        "SELECT completed_at FROM async_delegations WHERE state='unknown' AND completed_at > ? "
                        "AND coalesce(origin_ui_session_id, '') != '' "
                        "AND instr(coalesce(event_json, ''), 'owner exited') > 0", (now - RESUME_WINDOW,)).fetchall():
                    add(ind, profile, "subagent", float(at or now))
        except Exception as e:
            log(f"resume {h}: {type(e).__name__}")
    out = {key: [max(own.get(key, [0, 0])[i], ind.get(key, [0, 0])[i]) for i in (0, 1)] for key in {*own, *ind}}
    return {f"{p}\0{k}": v for (p, k), v in out.items()}


def read_as(user, fn, *args):
    """fn(*args) in a forked child running as `user` (when we are root; the
    unit tests run unprivileged and skip the drop), its JSON result or None."""
    if os.geteuid() == 0:
        try:
            pw = pwd.getpwnam(user)
        except KeyError:
            log(f"{user}: no such user")
            return None
        if pw.pw_uid == 0:
            return None
    r, w = os.pipe()
    pid = os.fork()
    if pid == 0:
        code = 1
        try:
            os.close(r)
            if os.geteuid() == 0:
                os.setgroups([])
                os.setresgid(pw.pw_gid, pw.pw_gid, pw.pw_gid)
                os.setresuid(pw.pw_uid, pw.pw_uid, pw.pw_uid)
            os.write(w, json.dumps(fn(*args)).encode())
            code = 0
        except BaseException:
            pass
        finally:
            os._exit(code)
    os.close(w)
    buf = b""
    deadline = time.monotonic() + CRON_TIMEOUT
    try:
        while len(buf) < (1 << 20):
            left = deadline - time.monotonic()
            if left <= 0 or not select.select([r], [], [], left)[0]:
                log(f"{user}: timed out")
                os.kill(pid, 9)
                break
            chunk = os.read(r, 65536)
            if not chunk:
                break
            buf += chunk
    finally:
        os.close(r)
        _, status = os.waitpid(pid, 0)
    if status != 0:
        return None
    try:
        return json.loads(buf)
    except ValueError:
        return None


def read_resume_as(user, home, now, dashboard_since):
    """resume_misses as `user`: {(profile, kind): (total, recent)}, None on failure."""
    return parse_resume(read_as(user, resume_misses, home, now, dashboard_since))


def read_resume_in_guest(entry, now, since):
    """resume_misses of an agent in an nspawn guest (its own user namespace: the host cannot become its
    user), run there as that user through the guest's manager; the store is shared."""
    out = run(["systemd-run", "-M", entry["machine"], "-q", "--wait", "--pipe", "--collect",
               f"--uid={entry.get('user') or entry['agent']}", "-p", "RuntimeMaxSec=60", "-p", "MemoryMax=256M",
               entry["bin"], "resume-read", "--home", entry["home"], "--now", str(now),
               "--since", "" if since is None else str(since)], timeout=90)
    try:
        return parse_resume(json.loads(out or "null"))
    except ValueError:
        return None


def parse_resume(data):
    if not isinstance(data, dict):
        return None
    out = {}
    for key, v in list(data.items())[:2000]:
        profile, _, kind = str(key).partition("\0")
        counts = isinstance(v, list) and len(v) == 2 and all(type(x) is int and 0 <= x < 10**9 for x in v)
        if kind in RESUME_KINDS and counts and re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", profile):
            out[(profile, kind)] = tuple(v)
    return out


# ---- afk/omp resume misses -------------------------------------------------
# afk sessions in a guest's herdr panes that a restart stopped and that did not
# come back (../herdr-omp-resume: `omp-resume check`, run in the guest as its
# user; the store is shared). Per guest user: (sessions herdr holds, missed,
# unrecoverable), None when the check could not run. Guests machinectl does not
# report running are skipped (stopped on purpose, or mid-restart: nothing to
# check, and not blind). All guests at once, each bounded to OMP_TIMEOUT.

OMP_TIMEOUT = 30


def guest_running(machine):
    out = run(["machinectl", "show", machine, "-p", "State", "--value"], timeout=10)
    return (out or "").strip() == "running"


def read_omp_in_guest(entry):
    out = run(["systemd-run", "-M", entry["machine"], "-q", "--wait", "--pipe", "--collect",
               f"--uid={entry['user']}", "-p", f"RuntimeMaxSec={OMP_TIMEOUT - 5}", "-p", "MemoryMax=256M",
               "--setenv=HOME=" + entry["home"], entry["omp_resume"], "check"], timeout=OMP_TIMEOUT)
    try:
        d = json.loads(out or "null")
        counts = (d["sessions"], d["missed"], d.get("unrecoverable", 0))
    except (ValueError, KeyError, TypeError, AttributeError):
        return None
    if not all(type(x) is int and 0 <= x < 10**6 for x in counts):
        return None
    return counts


def read_omp_all(entries):
    """{(machine, user): counts or None} for the running guests, checked in parallel."""
    from concurrent.futures import ThreadPoolExecutor

    def one(entry):
        key = (entry["machine"], entry["user"])
        try:
            if not guest_running(entry["machine"]):
                return key, "skip"
            return key, read_omp_in_guest(entry)
        except Exception as e:  # one guest never costs the metrics file
            log(f"omp {key}: {e!r}")
            return key, None

    out = {}
    with ThreadPoolExecutor(max_workers=8) as pool:
        for key, r in pool.map(one, entries):
            if r == "skip":
                continue
            if r is None:
                log(f"omp {key}: could not check its afk sessions")
            out[key] = r
    return out


def dashboard_since(agent, machine):
    """Unix time hermes-dashboard-<agent> became active, None when it is not active."""
    p = parse_show(run(["systemctl", *machine_args(machine), "show", "--timestamp=unix",
                        "-p", "ActiveState,ActiveEnterTimestamp", f"hermes-dashboard-{agent}.service"]))
    ts = p.get("ActiveEnterTimestamp", "")
    if p.get("ActiveState") != "active" or not ts.startswith("@") or not TS_RE.match(ts[1:]):
        return None
    return float(ts[1:])


def read_cron_as(user, home):
    """cron_counts(home) in a forked child running as `user` (when we are
    root; the unit tests run unprivileged and skip the drop). The child
    reads only what the agent itself can read, so the path walk needs no
    symlink or ownership checks to be safe. None on any failure."""
    if os.geteuid() == 0:
        try:
            pw = pwd.getpwnam(user)
        except KeyError:
            log(f"cron {user}: no such user")
            return None
        if pw.pw_uid == 0:
            return None
    r, w = os.pipe()
    pid = os.fork()
    if pid == 0:
        code = 1
        try:
            os.close(r)
            if os.geteuid() == 0:
                os.setgroups([])
                os.setresgid(pw.pw_gid, pw.pw_gid, pw.pw_gid)
                os.setresuid(pw.pw_uid, pw.pw_uid, pw.pw_uid)
            os.write(w, json.dumps(cron_counts(home)).encode())
            code = 0
        except BaseException:
            pass
        finally:
            os._exit(code)
    os.close(w)
    buf = b""
    deadline = time.monotonic() + CRON_TIMEOUT
    try:
        while len(buf) < 4096:
            left = deadline - time.monotonic()
            if left <= 0 or not select.select([r], [], [], left)[0]:
                log(f"cron {user}: timed out")
                os.kill(pid, 9)
                break
            chunk = os.read(r, 4096)
            if not chunk:
                break
            buf += chunk
    finally:
        os.close(r)
        _, status = os.waitpid(pid, 0)
    if status != 0:
        return None
    try:
        c = json.loads(buf)
    except ValueError:
        return None
    if isinstance(c, list) and len(c) == 2 and all(type(x) is int for x in c):
        return tuple(c)
    return None


def esc(v):
    return str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def num(v):
    return f"{v:.3f}".rstrip("0").rstrip(".")


def render(cfg, now, last, probe, cron, resume=None, omp=None):
    out = []

    def family(name, help_, samples):
        out.append(f"# HELP {name} {help_}")
        out.append(f"# TYPE {name} gauge")
        for labels, v in samples:
            ls = ",".join(f'{k}="{esc(x)}"' for k, x in labels.items())
            out.append(f"{name}{{{ls}}} {num(v)}")

    tasks = cfg["tasks"]
    family("recurring_task_slo_seconds", "Freshness limit per task: kind=run (last success), kind=result (result age).",
           [({"task": t["name"], "kind": k}, t[f"{k}_slo"]) for t in tasks for k in ("run", "result") if t.get(f"{k}_slo")])
    family("recurring_task_last_success_seconds", "Unix time of the task unit's last successful run.",
           [({"task": t["name"]}, last[t["name"]]) for t in tasks if last.get(t["name"])])
    family("recurring_task_result_age_seconds", "Age of the task's result as its probe measured it.",
           [({"task": t["name"]}, max(0.0, now - probe[t["name"]])) for t in tasks
            if t.get("result_slo") and t["name"] in probe])
    family("hermes_cron_jobs_enabled", "Enabled hermes cron jobs per agent (all profiles).",
           [({"agent": a}, c[0]) for a, c in sorted(cron.items())])
    family("hermes_cron_jobs_failing", "Enabled hermes cron jobs whose last run did not end ok.",
           [({"agent": a}, c[1]) for a, c in sorted(cron.items())])
    resume = resume or {}
    family("hermes_resume_missed_total", "Interrupted hermes work (turn, subagent, startup) not resumed after a restart, on record.",
           [({"agent": a, "profile": p, "kind": k}, v[0]) for a, m in sorted(resume.items()) if m is not None
            for (p, k), v in sorted(m.items())])
    family("hermes_resume_missed_recent", "The same, within the last 24 h (what the alert reads).",
           [({"agent": a, "profile": p, "kind": k}, v[1]) for a, m in sorted(resume.items()) if m is not None
            for (p, k), v in sorted(m.items())])
    family("hermes_resume_read_ok", "1 when this run could read the agent's resume state, 0 when not (blind: alerts).",
           [({"agent": a}, 0 if m is None else 1) for a, m in sorted(resume.items())])
    omp = omp or {}
    family("afk_resume_sessions", "afk/omp sessions a guest user's herdr holds in its panes.",
           [({"machine": k[0], "user": k[1]}, v[0]) for k, v in sorted(omp.items()) if v is not None])
    family("afk_resume_missed", "Of those, sessions no process runs (nor omp-resume's Enter prompt) once herdr is up 10 min (a restart stopped them, none resumed).",
           [({"machine": k[0], "user": k[1]}, v[1]) for k, v in sorted(omp.items()) if v is not None])
    family("afk_resume_unrecoverable", "Of those, sessions whose file or pane directory is gone: nothing can bring them back (not a miss).",
           [({"machine": k[0], "user": k[1]}, v[2]) for k, v in sorted(omp.items()) if v is not None])
    family("afk_resume_read_ok", "1 when this run could check the guest user's afk sessions, 0 when not.",
           [({"machine": k[0], "user": k[1]}, 0 if v is None else 1) for k, v in sorted(omp.items())])
    out.append("# HELP recurring_tasks_exporter_last_run_seconds Unix time this exporter last ran.")
    out.append("# TYPE recurring_tasks_exporter_last_run_seconds gauge")
    out.append(f"recurring_tasks_exporter_last_run_seconds {int(now)}")
    return "\n".join(out) + "\n"


def cmd_export(cfg, now=None):
    now = now or time.time()
    last = {t["name"]: last_success(t["unit"], t.get("machine")) for t in cfg["tasks"] if t.get("unit")}
    probe = read_probe(cfg["probe"], now)
    cron = {}
    for agent, home in cfg.get("hermes_homes", {}).items():
        try:
            c = read_cron_as(agent, home)
        except Exception as e:  # one agent never costs the metrics file
            log(f"cron {agent}: {e!r}")
            c = None
        if c is not None:
            cron[agent] = c
    resume = {}
    for entry in cfg.get("hermes_resume", []):
        agent = entry["agent"]
        try:
            since = dashboard_since(agent, entry.get("machine"))
            if entry.get("machine"):
                r = read_resume_in_guest(entry, now, since)
            else:
                r = read_resume_as(entry.get("user") or agent, entry["home"], now, since)
        except Exception as e:  # one agent never costs the metrics file
            log(f"resume {agent}: {e!r}")
            r = None
        if r is None:
            log(f"resume {agent}: could not read its resume state")
        resume[agent] = r
    omp = read_omp_all(cfg.get("omp_resume", []))
    write_atomic(cfg["out"], render(cfg, now, last, probe, cron, resume, omp))
    if cfg.get("resume_inbox"):
        file_resume_work(cfg, resume, now)
    return 0


def file_resume_work(cfg, resume, now):
    """A work item for an interactive session per agent with a recent miss,
    once per agent and day (the decision registry dedups by title): an inbox
    line {"kind": "work", ...} (../infra-space/decisions). Ids only, never content."""
    state_path = os.path.join(os.path.dirname(cfg["out"]), "resume-filed.json")
    try:
        with open(state_path) as f:
            filed = json.load(f)
    except Exception:
        filed = {}
    day = time.strftime("%Y-%m-%d", time.localtime(now))
    lines = []
    for agent, m in sorted(resume.items()):
        if m is None:
            continue
        hits = sorted(f"{p}/{k}: {v[1]}" for (p, k), v in m.items() if v[1] > 0)
        if not hits or filed.get(agent) == day:
            continue
        lines.append(json.dumps({
            "kind": "work", "source": "hermes-resume-monitor",
            "title": f"Hermes work not resumed after a restart: {agent} ({day})",
            "step": (f"Find why and fix it generically (hyperhermes resume patches): {'; '.join(hits)}. "
                     f"Evidence: {cfg.get('host', 'host')} agent {agent}, "
                     "<home>/logs/resume-misses.jsonl, desktop/interrupted_turns.json, async_delegations; "
                     "skill hermes-restart-forensics."),
            "why": "Dave: every session, subagent and job must continue by itself after any restart.",
        }))
        filed[agent] = day
    if not lines:
        return
    data = ("\n".join(lines) + "\n").encode()
    inbox = cfg["resume_inbox"]
    if inbox.get("machine"):
        # In the guest as the registry's owner (its own user namespace; the store path is the guest's):
        # the guest's own rights, no host bind of a guest-owned file.
        ok = run_input(["systemd-run", "-M", inbox["machine"], "-q", "--wait", "--pipe", "--collect",
                        f"--uid={inbox['user']}", "-p", "RuntimeMaxSec=30", "-p", "MemoryMax=64M",
                        cfg["bin"], "inbox-append", "--path", inbox["path"]], data, timeout=60)
    else:
        ok = inbox_append(inbox["path"], data)
    if ok:
        write_atomic(state_path, json.dumps(filed))


def inbox_append(path, data):
    """Append `data` to an existing regular file in one O_APPEND write (no symlink, no FIFO); True on success."""
    try:
        fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError as e:
        log(f"resume inbox: {e}")
        return False
    try:
        if os.fstat(fd).st_mode & 0o170000 != 0o100000:
            log("resume inbox: not a regular file")
            return False
        return os.write(fd, data) == len(data)
    except OSError as e:
        log(f"resume inbox: {e}")
        return False
    finally:
        os.close(fd)


def run_input(cmd, data, timeout=60):
    try:
        p = subprocess.run(cmd, input=data, capture_output=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as e:
        log(f"{cmd[0]}: {e}")
        return False
    if p.returncode != 0:
        log(f"{cmd[0]}: exit {p.returncode}")
    return p.returncode == 0


# ---- probe --------------------------------------------------------------

def cmd_probe(cfg, now=None):
    results = {}
    for t in cfg["tasks"]:
        try:
            p = subprocess.run(["bash", "-euo", "pipefail", "-c", t["command"]], capture_output=True, text=True,
                               timeout=cfg.get("timeout", 120))
        except (OSError, subprocess.TimeoutExpired) as e:
            log(f"probe {t['name']}: {e}")
            continue
        v = p.stdout.strip()
        if p.returncode != 0 or not TS_RE.match(v):
            log(f"probe {t['name']}: exit {p.returncode}, output {v[:80]!r}, {p.stderr.strip()[:200]}")
            continue
        results[t["name"]] = float(v)
    write_atomic(cfg["out"], json.dumps({"at": now or time.time(), "results": results}, sort_keys=True) + "\n")
    return 0


# ---- status (edi) -------------------------------------------------------

def query(url, expr, opener=urllib.request.urlopen):
    """{(instance, task): value} of an instant query."""
    q = urllib.parse.urlencode({"query": expr})
    with opener(f"{url}/api/v1/query?{q}", timeout=30) as r:
        data = json.load(r)
    if data.get("status") != "success":
        raise ValueError(f"query failed: {data.get('error')}")
    return {(s["metric"].get("instance", ""), s["metric"].get("task", "")): float(s["value"][1])
            for s in data["data"]["result"]}


EXPORTER_SILENT = 3600


def judge(registry, last, age, beat, now):
    """Per registry task: fresh, or the reasons it is not (the alert
    rule's four cases; a host whose exporter is silent says only that)."""
    tasks = []
    for name, t in sorted(registry.items()):
        key = (t["host"], name)
        problems = []
        b = beat.get((t["host"], ""))
        if b is None or now - b > EXPORTER_SILENT:
            problems.append({"kind": "exporter", "why": "host not reporting", "age": None if b is None else now - b})
            tasks.append({"task": name, "host": t["host"], "fresh": False, "problems": problems,
                          "repair": t.get("repair"), "what": t.get("result_what")})
            continue
        if t.get("run_slo"):
            ls = last.get(key)
            if ls is None:
                problems.append({"kind": "run", "why": "no success on record", "slo": t["run_slo"]})
            elif now - ls > t["run_slo"]:
                problems.append({"kind": "run", "why": "late", "age": now - ls, "slo": t["run_slo"]})
        if t.get("result_slo"):
            a = age.get(key)
            if a is None:
                problems.append({"kind": "result", "why": "not measured", "slo": t["result_slo"]})
            elif a > t["result_slo"]:
                problems.append({"kind": "result", "why": "old", "age": a, "slo": t["result_slo"]})
        tasks.append({"task": name, "host": t["host"], "fresh": not problems, "problems": problems,
                      "repair": t.get("repair"), "what": t.get("result_what")})
    return {"total": len(tasks), "fresh": sum(1 for t in tasks if t["fresh"]), "tasks": tasks}


def cmd_status(registry, url, now=None, opener=urllib.request.urlopen):
    now = now or time.time()
    last = query(url, "recurring_task_last_success_seconds", opener)
    age = query(url, "recurring_task_result_age_seconds", opener)
    beat = query(url, "recurring_tasks_exporter_last_run_seconds", opener)
    json.dump(judge(registry, last, age, beat, now), sys.stdout, sort_keys=True)
    sys.stdout.write("\n")
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(prog="recurring-tasks")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for c in ("probe", "export"):
        sub.add_parser(c).add_argument("--config", required=True)
    rr = sub.add_parser("resume-read", help="print one agent's resume misses as JSON (run as the agent)")
    rr.add_argument("--home", required=True)
    rr.add_argument("--now", type=float, required=True)
    rr.add_argument("--since", default="")
    ia = sub.add_parser("inbox-append", help="append stdin to a decision inbox (run as its owner)")
    ia.add_argument("--path", required=True)
    st = sub.add_parser("status")
    st.add_argument("--registry", required=True)
    st.add_argument("--url", required=True, help="Mimir's Prometheus API base, e.g. http://127.0.0.1:3001/mimir/prometheus")
    args = ap.parse_args(argv)
    if args.cmd == "inbox-append":
        return 0 if inbox_append(args.path, sys.stdin.buffer.read(1 << 16)) else 1
    if args.cmd == "resume-read":
        json.dump(resume_misses(args.home, args.now, float(args.since) if args.since else None), sys.stdout)
        return 0
    if args.cmd == "status":
        with open(args.registry) as f:
            registry = json.load(f)
        try:
            return cmd_status(registry, args.url.rstrip("/"))
        except (OSError, ValueError, KeyError, TypeError, IndexError) as e:
            log(f"status: {e}")
            return 1
    with open(args.config) as f:
        cfg = json.load(f)
    return cmd_probe(cfg) if args.cmd == "probe" else cmd_export(cfg)


if __name__ == "__main__":
    sys.exit(main())
