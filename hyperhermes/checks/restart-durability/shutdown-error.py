"""Test plugin of subtest (j): makes two subagents' runs end as an ERROR, as an exception inside the agent does.

WORKER-4: the run the shutdown interrupts raises instead of returning (an executor or a store went away under it).
WORKER-5: raises at once, with the same text: a failure of its own.

On a busy machine the gateway is gone before the interrupted run returns: then no error ever happens, and the child is
resumed as after a crash. This test is about the error, so the exit waits (at most 60 s) until the runs are recorded.
"""

import time

import gateway.run
from agent.subagents import background
from run_agent import AIAgent

EFFECTS = "/var/lib/hermes-v2-effects"
TEXT = "cannot schedule new futures after shutdown"


def register(ctx):
    real = AIAgent.run_conversation

    def run_conversation(self, user_message, *args, **kwargs):
        if getattr(self, "_delegate_depth", 0) < 1:  # the parent: its notices name the children's goals
            return real(self, user_message, *args, **kwargs)
        if "WORKER-5: fail at once" in str(user_message):
            with open(f"{EFFECTS}/runs-5", "a", encoding="utf-8") as f:
                f.write("run\n")
            raise RuntimeError(f"{TEXT} (WORKER-5)")
        result = real(self, user_message, *args, **kwargs)
        if isinstance(result, dict) and result.get("interrupted") and "WORKER-4: run" in str(user_message):
            with open(f"{EFFECTS}/raised-4", "a", encoding="utf-8") as f:
                f.write("raised\n")
            raise RuntimeError(f"{TEXT} (WORKER-4)")
        return result

    AIAgent.run_conversation = run_conversation
    real_exit = gateway.run._exit_after_graceful_shutdown

    def exit_after_the_runs(code):
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            with background._records_lock:
                if not any(r.get("status") in ("running", "stalling", "finalizing") for r in background._records.values()):
                    break
            time.sleep(0.05)
        real_exit(code)

    gateway.run._exit_after_graceful_shutdown = exit_after_the_runs
