"""dub-worker: the GPU side on vit. Leases tasks from dubd over the mesh
(bearer token), downloads the inputs into a task directory, runs the stage
program for the task's kind, uploads the outputs, reports done.

Stage API (docs/ai-dubbing.md): `<stage-cmd> <kind> <taskdir>`, with
taskdir/task.json (the task) and the inputs; it writes the outputs into
taskdir and may print `progress <0..1> [message]` lines on stdout. Exit 0 =
done; exit 75 (EX_TEMPFAIL) = give the task back without spending an
attempt; anything else = failed (dubd retries up to 3 attempts). An
optional taskdir/result.json {pipeline, recipe} goes back with `done`
(what the task was made with; the dashboard shows it per chunk).

GPU politeness (before every lease and every 5 s while a stage runs): the
worker yields while any of these holds
  - a GPU compute process that is not ours (nvidia-smi), e.g. llama-swap,
    the voice assistant, an agent's job;
  - one of DUB_YIELD_UNITS is active (systemctl is-active);
  - DUB_YIELD_URL answers with a non-empty `running` list (llama-swap's
    /running).
Yielding mid-stage: SIGTERM to the stage (DUB_PREEMPT=1, the default) and
the task goes back to dubd's queue unspent; it resumes from scratch for
that task (chunks are 2-6 min, so little is lost). Between tasks the
worker waits DUB_PAUSE_SECONDS, so a waiting request gets the GPU.
"""
import json
import logging
import os
import shutil
import signal
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

log = logging.getLogger("dub-worker")


class Worker:
    def __init__(self):
        self.url = os.environ["DUB_SERVER_URL"].rstrip("/")
        cred = os.environ.get("CREDENTIALS_DIRECTORY", "")
        with open(os.path.join(cred, "worker-token")) as f:
            self.token = f.read().strip()
        self.work = os.environ["DUB_WORK_DIR"]
        self.stage = os.environ["DUB_STAGE_CMD"].split()
        self.kinds = os.environ.get("DUB_KINDS", "separate,transcribe,translate,voice").split(",")
        self.yield_units = [u for u in os.environ.get("DUB_YIELD_UNITS", "").split() if u]
        self.yield_url = os.environ.get("DUB_YIELD_URL", "")
        self.pause = float(os.environ.get("DUB_PAUSE_SECONDS", "3"))
        self.preempt = os.environ.get("DUB_PREEMPT", "1") == "1"
        self.nvidia_smi = os.environ.get("DUB_NVIDIA_SMI", "nvidia-smi")

    # -- http
    def req(self, method, path, body=None, data=None, timeout=60, raw=False):
        h = {"Authorization": "Bearer " + self.token}
        if body is not None:
            data = json.dumps(body).encode()
            h["Content-Type"] = "application/json"
        r = urllib.request.Request(self.url + path, data=data, method=method, headers=h)
        resp = urllib.request.urlopen(r, timeout=timeout)
        if raw:
            return resp
        with resp:
            b = resp.read()
            return resp.status, (json.loads(b) if b and resp.headers.get("Content-Type", "").startswith("application/json") else None)

    # -- politeness
    def gpu_state(self):
        reasons = []
        if self.nvidia_smi not in ("false", ""):
            try:
                r = subprocess.run([self.nvidia_smi, "--query-compute-apps=pid,process_name,used_memory", "--format=csv,noheader"],
                                   capture_output=True, text=True, timeout=20)
                if r.returncode != 0:
                    raise RuntimeError(f"exit {r.returncode}: {r.stderr.strip()[:200]}")
                mine = set(self.my_pids())
                for line in r.stdout.splitlines():
                    parts = [x.strip() for x in line.split(",")]
                    if parts and parts[0].isdigit() and int(parts[0]) not in mine:
                        reasons.append(f"gpu process {os.path.basename(parts[1]) if len(parts) > 1 else parts[0]}")
            except Exception as e:
                reasons.append("nvidia-smi failed")   # fail closed: the GPU's state is unknown
                log.warning("nvidia-smi: %s", e)
        for u in self.yield_units:
            if subprocess.run(["systemctl", "is-active", "--quiet", u]).returncode == 0:
                reasons.append(u)
        if self.yield_url:
            try:
                with urllib.request.urlopen(self.yield_url, timeout=5) as r:
                    d = json.load(r)
                if d.get("running"):
                    reasons.append("llama-swap busy")
            except Exception:
                pass
        return {"yielding": bool(reasons), "reason": ", ".join(reasons)[:200]}

    def my_pids(self):
        """This service's processes (its cgroup), the stage included."""
        try:
            with open("/proc/self/cgroup") as f:
                cg = f.read().strip().split("::", 1)[-1]
            with open(f"/sys/fs/cgroup{cg}/cgroup.procs") as f:
                return [int(x) for x in f.read().split()]
        except Exception:
            return [os.getpid()]

    # -- main loop
    def run(self):
        while True:
            try:
                g = self.gpu_state()
                st, d = self.req("POST", "/worker/v1/lease", {"kinds": self.kinds, "gpu": g, "worker": {"stage": self.stage[0]}})
                if st == 204 or not d:
                    time.sleep(10 if g["yielding"] else 5)
                    continue
                self.do(d["task"])
                time.sleep(self.pause)
            except urllib.error.HTTPError as e:
                log.warning("server: %s %s", e.code, e.reason)
                time.sleep(15)
            except Exception as e:
                log.warning("loop: %s", e)
                time.sleep(15)

    def do(self, t):
        """One task: inputs down, stage, outputs up. A heartbeat thread
        renews the lease for the whole task (transfers of multi-GB stems
        included) and notices when dubd withdrew it (paused, cancelled,
        deleted) or the GPU must be yielded."""
        tid = t["id"]
        base = f"/worker/v1/tasks/{tid}"
        d = os.path.join(self.work, f"task-{tid}")
        shutil.rmtree(d, ignore_errors=True)
        os.makedirs(d)
        hb = {"p": None, "m": None, "withdrawn": False, "gpu": {"yielding": False, "reason": ""}, "stop": threading.Event()}

        def beat():
            while not hb["stop"].wait(5):
                g = self.gpu_state()
                hb["gpu"] = g
                try:
                    self.req("POST", f"{base}/heartbeat", {"progress": hb["p"], "message": hb["m"], "gpu": dict(g, busy=t["kind"])})
                except urllib.error.HTTPError as e:
                    if e.code in (404, 410):
                        hb["withdrawn"] = True
                except Exception as e:
                    log.warning("heartbeat: %s", e)
        threading.Thread(target=beat, daemon=True).start()
        try:
            with open(os.path.join(d, "task.json"), "w") as f:
                json.dump(t, f)
            for name in t["inputs"]:
                with self.req("GET", f"{base}/input/{name}", raw=True, timeout=600) as r, open(os.path.join(d, name), "wb") as f:
                    shutil.copyfileobj(r, f, 1 << 20)
            log.info("task %s: %s job %s chunk %s", tid, t["kind"], t["job"], t["chunk"])
            rc = self.run_stage(t, d, hb)
            if hb["withdrawn"]:
                log.info("task %s: withdrawn by dubd", tid)
                return
            if rc == "yield":
                self.req("POST", f"{base}/yield", {})
                return
            if rc != 0:
                err = ""
                try:
                    with open(os.path.join(d, "stage.log")) as f:
                        err = f.read()[-1500:]
                except FileNotFoundError:
                    pass
                self.req("POST", f"{base}/fail", {"error": f"stage exited {rc}: {err}"})
                return
            for name in t["outputs"]:
                p = os.path.join(d, name)
                if not os.path.exists(p):
                    self.req("POST", f"{base}/fail", {"error": f"stage wrote no {name}"})
                    return
                with open(p, "rb") as f:
                    r = urllib.request.Request(self.url + f"{base}/output/{name}", data=f, method="PUT",
                                               headers={"Authorization": "Bearer " + self.token,
                                                        "Content-Length": str(os.path.getsize(p)),
                                                        "Content-Type": "application/octet-stream"})
                    urllib.request.urlopen(r, timeout=1800).close()
            # what the stage made it with (result.json: {pipeline, recipe}),
            # shown per chunk on the dashboard; dubd may hold the answer while
            # it mixes a chunk (its scheduler lock): a generous timeout
            self.req("POST", f"{base}/done", {"result": self.result(d)}, timeout=600)
        except urllib.error.HTTPError as e:
            if e.code in (404, 410):
                log.info("task %s: withdrawn by dubd (paused/cancelled/deleted)", tid)
            else:
                raise
        except (urllib.error.URLError, OSError):
            # dubd answers a withdrawn task's upload at once and closes:
            # a broken pipe; ask whether the task is still ours
            try:
                self.req("POST", f"{base}/heartbeat", {})
            except urllib.error.HTTPError as e2:
                if e2.code in (404, 410):
                    log.info("task %s: withdrawn by dubd (paused/cancelled/deleted)", tid)
                    return
            raise
        finally:
            hb["stop"].set()
            shutil.rmtree(d, ignore_errors=True)

    def result(self, d):
        """The stage's result.json ({pipeline, recipe}), small strings only."""
        try:
            with open(os.path.join(d, "result.json")) as f:
                r = json.loads(f.read(4096))
        except (OSError, ValueError):
            return None
        if not isinstance(r, dict):
            return None
        return {k: str(r[k])[:80] for k in ("pipeline", "recipe") if r.get(k)} or None

    def run_stage(self, t, d, hb):
        logf = open(os.path.join(d, "stage.log"), "w")
        p = subprocess.Popen(self.stage + [t["kind"], d], stdout=subprocess.PIPE, stderr=logf, text=True,
                             start_new_session=True)

        def reader():
            for line in p.stdout:
                parts = line.split(None, 2)
                if len(parts) >= 2 and parts[0] == "progress":
                    try:
                        hb["p"] = max(0.0, min(1.0, float(parts[1])))
                        hb["m"] = parts[2].strip()[:200] if len(parts) > 2 else None
                    except ValueError:
                        pass
        threading.Thread(target=reader, daemon=True).start()
        while p.poll() is None:
            time.sleep(1)
            g = hb["gpu"]
            if hb["withdrawn"] or (self.preempt and g["yielding"]):
                log.info("task %s: %s", t["id"], "withdrawn" if hb["withdrawn"] else "yielding: " + g["reason"])
                os.killpg(p.pid, signal.SIGTERM)
                try:
                    p.wait(30)
                except subprocess.TimeoutExpired:
                    os.killpg(p.pid, signal.SIGKILL)
                    p.wait()
                return "yield"
        return "yield" if p.returncode == 75 else p.returncode


def main():
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    Worker().run()


if __name__ == "__main__":
    main()
