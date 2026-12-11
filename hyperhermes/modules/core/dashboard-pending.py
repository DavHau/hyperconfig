"""Exit 0 when an on-demand dashboard's last run left work for the next one, else 1.

hermes-dashboard-pending-<agent> (./agents.nix) runs this as the agent at boot and starts the
dashboard only on 0. The next start finishes that work by itself
(patches/hermes-dashboard-resume-after-restart.patch, hermes-restart-durability-v1.patch,
hermes-subagents-resume-after-restart.patch: the dashboard's own delegation.auto_resume scheduler);
a dashboard nobody connects to would otherwise leave it waiting
until a client comes. For the home and every profile under it:

  - desktop/interrupted_turns.json has an entry (a turn a restart or a crash interrupted);
  - processes-dashboard.json lists a job (a background job to re-adopt or report);
  - state.db has a delegation still running (the process died with it), a finished one whose
    result was never delivered, or a stopped subagent whose resume the dashboard promised
    (resumable_subagents, hermes 1.0: auto_promised, not given up, scheduler dashboard).

Entries older than two days are not counted (hermes resumes none that old: freshness_minutes,
./options.nix), so a stale entry cannot start the dashboard at every boot. Any error reading counts
as pending: starting a dashboard that then idles out is cheap, a lost
turn is not.

argv: HERMES_HOME
"""

import json
import sqlite3
import sys
import time
from pathlib import Path

MAX_AGE_S = 2 * 86400


def pending(home: Path) -> str | None:
    markers = home / "desktop" / "interrupted_turns.json"
    since = time.time() - MAX_AGE_S
    if markers.exists() and any(
        float(entry.get("started_at") or 0) > since for entry in json.loads(markers.read_text() or "{}").values()
    ):
        return f"{markers}: interrupted turns"
    # The dashboard's own background-job checkpoint (hermes-restart-durability-v1.patch, dashboard host). Its next
    # start rewrites it; one left unchanged longer than MAX_AGE_S (a 0.23 leftover, a dashboard no longer a host)
    # does not start the dashboard at every boot.
    jobs = home / "processes-dashboard.json"
    if jobs.exists() and jobs.stat().st_mtime > since and json.loads(jobs.read_text() or "[]"):
        return f"{jobs}: background jobs"
    db = home / "state.db"
    if db.exists():
        with sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=10) as conn:
            def table(name: str) -> bool:
                return conn.execute("SELECT 1 FROM sqlite_master WHERE name=?", (name,)).fetchone() is not None

            if table("async_delegations") and conn.execute(
                "SELECT 1 FROM async_delegations WHERE (state IN ('running','finalizing') "
                "AND updated_at > ?) OR (delivery_state='pending' AND event_json IS NOT NULL AND completed_at > ?) LIMIT 1",
                (since, since),
            ).fetchone():
                return f"{db}: subagents"
            if table("resumable_subagents") and conn.execute(
                "SELECT 1 FROM resumable_subagents WHERE state IN ('resumable','expired') "
                "AND json_extract(record_json, '$.auto_promised') AND json_extract(record_json, '$.auto_gave_up') IS NULL "
                "AND json_extract(record_json, '$.scheduler') = 'dashboard' AND updated_at > ? LIMIT 1",
                (since,),
            ).fetchone():
                return f"{db}: subagents to resume"
    return None


def main() -> int:
    root = Path(sys.argv[1])
    try:
        homes = [root] + sorted(p for p in (root / "profiles").glob("*") if p.is_dir() and not p.is_symlink())
    except Exception as exc:
        print(f"pending work, starting the dashboard: {root}/profiles unreadable ({exc})")
        return 0
    for home in homes:
        try:
            reason = pending(home)
        except Exception as exc:  # unreadable: start rather than risk the work
            reason = f"{home}: unreadable ({exc})"
        if reason:
            print(f"pending work, starting the dashboard: {reason}")
            return 0
    print("no pending work; the dashboard starts on its first connection")
    return 1


if __name__ == "__main__":
    sys.exit(main())
