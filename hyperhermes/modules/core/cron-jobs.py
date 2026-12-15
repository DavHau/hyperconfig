"""Declared cron jobs of an agent (services.hyperhermes.agents.<name>.cronJobs,
./cron-jobs.nix): before every gateway start, as the agent, each declared job
is created or brought back to its declaration (prompt, schedule, model and
provider pin, reasoning effort, skills, toolsets, delivery). A declared job is
found by the id this script recorded (cron/.managed-jobs.json: {name: id}),
so another job of the same name (made in a conversation) is never mistaken
for it; a job declared before and no longer is removed. Jobs the agent or
its owner made are never touched. Plugins read the ledger to tell a declared
job's runs apart (e.g. the voice agent's curator).

    cron-jobs.py <spec.json>
"""
import json
import os
import sys
from pathlib import Path

from cron.jobs import create_job, list_jobs, remove_job, update_job

FIELDS = ("prompt", "schedule", "model", "provider", "reasoning_effort", "skills", "deliver", "enabled_toolsets")


def main() -> int:
    spec = json.loads(Path(sys.argv[1]).read_text())
    home = Path(os.environ["HERMES_HOME"])
    ledger = home / "cron" / ".managed-jobs.json"
    try:
        before = json.loads(ledger.read_text())
    except (OSError, ValueError):
        before = {}
    if isinstance(before, list):  # the first format: names only
        before = {n: None for n in before}
    jobs = {j["id"]: j for j in list_jobs(include_disabled=True)}
    by_name = {}  # only to adopt a job of the first ledger format (names only): the oldest of a name
    for j in sorted(jobs.values(), key=lambda j: str(j.get("created_at") or "\uffff")):
        by_name.setdefault(j.get("name"), j)
    after = {}
    for name, want in spec.items():
        want = {k: want.get(k) for k in FIELDS}
        jid = before.get(name)
        job = jobs.get(jid) if jid else (by_name.get(name) if name in before else None)
        if job is None:
            created = create_job(name=name, **want)
            after[name] = created["id"]
            print(f"cron job {name}: created")
            continue
        after[name] = job["id"]
        sched = job.get("schedule")
        sched = (sched.get("display") if isinstance(sched, dict) else sched) or job.get("schedule_display")
        diff = {k: v for k, v in want.items()
                if (k == "schedule" and v != sched) or (k != "schedule" and job.get(k) != v)}
        if diff:
            update_job(job["id"], diff)
            print(f"cron job {name}: updated {sorted(diff)}")
    for name, jid in sorted(before.items()):
        if name not in spec and jid in jobs:
            remove_job(jid)
            print(f"cron job {name}: removed (no longer declared)")
    ledger.parent.mkdir(parents=True, exist_ok=True)
    tmp = ledger.with_suffix(".tmp")
    tmp.write_text(json.dumps(after, sort_keys=True))
    tmp.replace(ledger)
    return 0


if __name__ == "__main__":
    sys.exit(main())
