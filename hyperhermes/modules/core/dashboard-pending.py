"""Exit 0 when an on-demand dashboard's last run left work for the next one, else 1.

hermes-dashboard-pending-<agent> (./agents.nix) runs this as the agent at boot and starts the
dashboard only on 0. The next start finishes that work by itself
(patches/hermes-dashboard-resume-after-restart.patch, hermes-background-jobs-survive-restart.patch,
hermes-subagents-resume-*.patch); a dashboard nobody connects to would otherwise leave it waiting
until a client comes. For the home and every profile under it:

  - desktop/interrupted_turns.json has an entry (a turn a restart or a crash interrupted);
  - processes-dashboard.json lists a job (a background job to re-adopt or report);
  - state.db has a delegation still running or resuming (the process died with it), or a finished
    one whose result was never delivered.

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
    jobs = home / "processes-dashboard.json"
    if jobs.exists() and json.loads(jobs.read_text() or "[]"):
        return f"{jobs}: background jobs"
    db = home / "state.db"
    if db.exists():
        with sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=10) as conn:
            if conn.execute("SELECT 1 FROM sqlite_master WHERE name='async_delegations'").fetchone() and conn.execute(
                "SELECT 1 FROM async_delegations WHERE (state IN ('running','finalizing','resuming','resume_claimed') "
                "AND updated_at > ?) OR (delivery_state='pending' AND event_json IS NOT NULL AND completed_at > ?) LIMIT 1",
                (since, since),
            ).fetchone():
                return f"{db}: subagents"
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
