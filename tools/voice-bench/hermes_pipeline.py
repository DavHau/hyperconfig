"""The voice bench's `hermes` pipeline and its speed table (run.py imports it).

    hermes   Sophon's ask_hermes straight to the lean hermes `voice` agent
             (modules/nixos/voice-gateway/voice_agent.py + the voice-guard
             plugin), the real hermes code (AIAgent) in worker processes
             (./hermes_worker.py, under hermes' Python: VB_HERMES_PYTHON),
             Home Assistant / the gateway's MCP / SearXNG mocked
             (./mock_mcp.py). Several model configurations (--configs) run
             INTERLEAVED (case by case, all configurations at once), so load
             on p0 hits them equally.
    brain    (in run.py) gets its ask_agent from a worker of this module in
             the `agent-web` configuration: the voice agent as it is behind
             the brain (web + gateway, no HA), so web cases measure the
             real second hop.
"""
from __future__ import annotations

import asyncio
import json
import os
import statistics
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent


def hermes_python() -> str:
    p = os.environ.get("VB_HERMES_PYTHON", "")
    if not p:
        raise SystemExit("VB_HERMES_PYTHON: hermes' Python (the agent's hermes-agent-env/bin/python3) is needed "
                         "for --pipeline hermes and for the brain's ask_agent")
    return p


class Worker:
    """One hermes_worker.py process: one job at a time."""

    def __init__(self, config: str, env: dict, log_dir: Path):
        self.config, self.env, self.log_dir = config, env, log_dir
        self.proc = None
        self.lock = asyncio.Lock()

    async def start(self, n: int):
        err = open(self.log_dir / f"worker-{self.config}-{n}.log", "w")
        self.proc = await asyncio.create_subprocess_exec(
            hermes_python(), str(HERE / "hermes_worker.py"), self.config,
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=err,
            env=self.env, limit=16 * 1024 * 1024)
        while True:
            line = await asyncio.wait_for(self.proc.stdout.readline(), 300)
            if not line:
                raise RuntimeError(f"worker {self.config} died at start (see {err.name})")
            try:
                if json.loads(line).get("ready"):
                    return
            except ValueError:
                continue

    async def ask(self, job: dict, timeout: float = 300) -> dict:
        async with self.lock:
            self.proc.stdin.write((json.dumps(job, ensure_ascii=False) + "\n").encode())
            await self.proc.stdin.drain()
            while True:
                line = await asyncio.wait_for(self.proc.stdout.readline(), timeout)
                if not line:
                    raise RuntimeError(f"worker {self.config} died")
                try:
                    return json.loads(line)
                except ValueError:
                    continue

    async def stop(self):
        if self.proc and self.proc.returncode is None:
            self.proc.stdin.close()
            try:
                await asyncio.wait_for(self.proc.wait(), 10)
            except asyncio.TimeoutError:
                self.proc.kill()


class Pool:
    def __init__(self, config: str, n: int, env: dict, log_dir: Path):
        self.workers = [Worker(config, env, log_dir) for _ in range(n)]
        self.free: asyncio.Queue = asyncio.Queue()

    async def start(self):
        await asyncio.gather(*[w.start(i) for i, w in enumerate(self.workers)])
        for w in self.workers:
            self.free.put_nowait(w)

    async def ask(self, job: dict) -> dict:
        w = await self.free.get()
        try:
            return await w.ask(job)
        finally:
            self.free.put_nowait(w)

    async def stop(self):
        await asyncio.gather(*[w.stop() for w in self.workers])


def worker_env(key: str) -> dict:
    env = {k: v for k, v in os.environ.items() if k in ("PATH", "LANG", "TZ", "TMPDIR")}
    env["HOME"] = os.environ.get("TMPDIR", "/tmp")
    env["VB_P0_KEY"] = key
    for k in ("VB_BASE", "VB_MODEL", "ANTHROPIC_TOKEN", "ANTHROPIC_BASE_URL"):
        if os.environ.get(k):
            env[k] = os.environ[k]
    return env


def as_result(run_mod, case: dict, out: dict, pipeline: str) -> dict:
    """A worker's answer -> run.py's result record (same verdict rules)."""
    from mock_ha import MockHA
    st = out.get("state") or {}
    ha = MockHA()
    if st.get("home"):
        ha.home = st["home"]
    ha.calls = [tuple(c) for c in st.get("raw_calls") or []]
    ha.attempts = list(st.get("attempts") or [])
    start = {}
    probe = MockHA()
    run_mod.setup_home(probe, case.get("start"))
    for d in run_mod.DEVICES:
        start[d] = run_mod.dev_view(probe, d)
    traces = {d: (st.get("trace") or {}).get(d) or [start[d]["state"]] for d in run_mod.DEVICES}
    err = out.get("error")
    all_turns = out.get("turns") or []
    turns = [t for t in all_turns if not t.get("cron")]  # cron fires are not spoken turns
    if not err:
        bad = [t.get("error") for t in all_turns if t.get("cron") and t.get("failed")]
        err = bad[0] if bad else None
    if not err:
        bad = [t.get("error") for t in turns if t.get("failed")]
        err = bad[0] if bad else None
    fails = run_mod.verdict(case, ha, start, traces, out.get("replies") or [], err,
                            {"pushes": st.get("pushes"), "memory": st.get("memory")})
    return {"case": case["id"], "file": case.get("file", "speed"), "class": case.get("class", case.get("file", "")),
            "lang": case["lang"], "must": bool(case.get("must")), "pipeline": pipeline, "model": out.get("config"),
            "config": out.get("config"), "pass": not fails, "fails": fails, "replies": out.get("replies") or [],
            "calls": st.get("calls") or [], "secs": out.get("secs"),
            "llm_calls": sum(int(t.get("api_calls") or 0) for t in turns),
            "llm_secs": round(sum(float(t.get("secs") or 0) for t in turns), 3),
            "turn_secs": [t.get("secs") for t in turns], "ttft": [t.get("ttft") for t in turns],
            "prompt_chars": max([t.get("prompt_chars") or 0 for t in turns] or [0]),
            "tools_bytes": max([t.get("tools_bytes") or 0 for t in turns] or [0]),
            "prompt_shas": [t.get("prompt_sha") for t in turns], "usage": [t.get("usage") for t in turns],
            "tools_used": [x for t in turns for x in (t.get("tools") or [])],
            "pushes": st.get("pushes") or [], "memory": st.get("memory"),
            "log": (st.get("log") or []) + [{"search": q} for q in st.get("searches") or []]}


async def run_hermes(run_mod, cases: list, configs: list, repeat: int, parallel: int, key: str, log_dir: Path) -> list:
    env = worker_env(key)
    pools = {c: Pool(c, parallel, env, log_dir) for c in configs}
    await asyncio.gather(*[p.start() for p in pools.values()])
    try:
        # interleaved: every case runs on all configurations at the same time
        jobs = [(c, cfg) for _ in range(repeat) for c in cases for cfg in configs
                if not (c.get("full_only") and not cfg.startswith("full"))]

        async def one(case, cfg):
            try:
                out = await pools[cfg].ask({"case": case})
            except Exception as e:
                out = {"config": cfg, "error": f"{type(e).__name__}: {e}", "replies": [], "turns": []}
            r = as_result(run_mod, case, out, "hermes")
            print(f"  {cfg:9} {case['id']:28} {'ok  ' if r['pass'] else 'FAIL'} {r['llm_secs']:6.2f}s "
                  f"{r['llm_calls']} calls {'; '.join(r['fails'])[:100]}", flush=True)
            return r
        return await asyncio.gather(*[one(c, cfg) for c, cfg in jobs])
    finally:
        await asyncio.gather(*[p.stop() for p in pools.values()])


def pct(xs: list, q: float) -> float:
    xs = sorted(x for x in xs if x is not None)
    if not xs:
        return 0.0
    return round(xs[min(len(xs) - 1, int(round(q * (len(xs) - 1))))], 2)


def speed_table(res: list) -> str:
    """Per configuration x request class: pass, TTFT p50/p90, final answer
    p50/p90, model calls median."""
    cfgs = list(dict.fromkeys(r["config"] for r in res))
    classes = list(dict.fromkeys(r["class"] for r in res))
    L = ["| config | class | pass | TTFT p50 / p90 s | answer p50 / p90 s | model calls (median) |", "|---|---|---|---|---|---|"]
    for cfg in cfgs:
        for cl in classes + ["ALL"]:
            rs = [r for r in res if r["config"] == cfg and (cl == "ALL" or r["class"] == cl)]
            if not rs:
                continue
            tt = [t for r in rs for t in r["ttft"]]
            fin = [t for r in rs for t in r["turn_secs"]]
            L.append(f"| {cfg} | {'**all**' if cl == 'ALL' else cl} | {sum(r['pass'] for r in rs)}/{len(rs)} | "
                     f"{pct(tt, .5)} / {pct(tt, .9)} | {pct(fin, .5)} / {pct(fin, .9)} | "
                     f"{statistics.median([r['llm_calls'] for r in rs])} |")
    return "\n".join(L) + "\n"


def must_line(res: list) -> str:
    out = []
    for cfg in dict.fromkeys(r["config"] for r in res):
        rs = [r for r in res if r["config"] == cfg]
        m = [r for r in rs if r["must"]]
        heat = sum(1 for r in rs if any("passed through heat" in f for f in r["fails"]))
        out.append(f"- {cfg}: must-never-fail {sum(r['pass'] for r in m)}/{len(m)}, overall "
                   f"{sum(r['pass'] for r in rs)}/{len(rs)}, through heat {heat}")
    return "\n".join(out) + "\n"
