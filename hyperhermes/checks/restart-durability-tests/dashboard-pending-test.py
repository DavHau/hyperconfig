"""../../modules/core/dashboard-pending.py: a dashboard host's background-job checkpoint starts the on-demand
dashboard at boot only while it is fresh (written within MAX_AGE_S); a stale one (a 0.23 leftover, a dashboard no
longer a host) must not start it at every boot. argv: the script path."""

import importlib.util
import json
import os
import sys
import tempfile
import time
from pathlib import Path

spec = importlib.util.spec_from_file_location("dashboard_pending", sys.argv[1])
dp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dp)

with tempfile.TemporaryDirectory() as tmp:
    home = Path(tmp)
    assert dp.pending(home) is None
    jobs = home / "processes-dashboard.json"
    jobs.write_text(json.dumps([{"session_id": "proc_1", "pid": 1}]))
    assert dp.pending(home) == f"{jobs}: background jobs", dp.pending(home)
    stale = time.time() - dp.MAX_AGE_S - 60
    os.utime(jobs, (stale, stale))
    assert dp.pending(home) is None, "a stale checkpoint must not start the dashboard"
    jobs.write_text("[]")
    assert dp.pending(home) is None, "an empty checkpoint is no work"
    # A profile's fresh checkpoint counts through main() (exit 0 = start the dashboard).
    prof = home / "profiles" / "b"
    prof.mkdir(parents=True)
    (prof / "processes-dashboard.json").write_text(json.dumps([{"session_id": "proc_2"}]))
    sys.argv = ["dashboard-pending.py", str(home)]
    assert dp.main() == 0
    os.utime(prof / "processes-dashboard.json", (stale, stale))
    assert dp.main() == 1
print("dashboard-pending: stale-mtime guard ok")
