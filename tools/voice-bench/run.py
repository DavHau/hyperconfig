#!/usr/bin/env python3
"""Voice bench, text level: transcript in -> exact HA service calls and end
state out, against a fake HA (./mock_ha.py). Nothing real is touched.

Pipelines (--pipeline):
  hermes   what the voice path runs now (default): Sophon's ask_hermes
           straight to the lean hermes `voice` agent
           (modules/nixos/voice-gateway/voice_agent.py + the voice-guard
           plugin), the real hermes code against the mock HA
           (./hermes_pipeline.py); --configs picks model configurations
           (run interleaved), --speed runs the speed set on all five.
  brain    the two-stage path before it (./brain.py, the baseline: a short
           tool loop in the gateway, the hermes agent only for ask_agent;
           --brain-agent makes that hop real).
  legacy   the path before the reset, for before/after numbers: the old
           regex fast path and a replica of the general hermes agent turn
           (its 16 kB system prompt, self-written skills, HA's tools
           without the script, both aircons named "Aircon"). Needs
           --legacy-dir (old fastpath.py/gateway.py/unlock.py),
           --sysprompt, --skills.

Cases: cases/*.yaml (README.md). Each case runs --repeat times (the model
is stochastic). Results: --out DIR gets results.jsonl, scores.json and
scores.md (per language, per file, the must-never-fail set, latency).
Gate (exit 1 if missed): must-never-fail 100 %, overall >= --gate (95).

Needs a model endpoint: VB_BASE (default p0), VB_MODEL (default the voice
agent's, heiko-5.5), VB_KEY_CMD (default p0-api-key).
"""
from __future__ import annotations

import argparse
import asyncio
import glob
import importlib.util
import json
import os
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path

import aiohttp
import yaml

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
# guard.py (the deployed hard guards, brain.py imports them); appended, so
# the gateway's own modules never shadow anything here
sys.path.append(str(HERE.parent.parent / "modules/nixos/voice-gateway"))
from mock_ha import AC, LIGHT, MockHA, ToolError, tool_list  # noqa: E402

REPO = HERE.parent.parent
GW = REPO / "modules/nixos/voice-gateway"

BASE = os.environ.get("VB_BASE", "https://inference.p0.contact/v1")
MODEL = os.environ.get("VB_MODEL", "heiko-5.5")
DEVICES = {"ac": AC, "light": LIGHT, "tv": "switch.tv", "plug": "switch.smartplug1"}
LANG = {"en": "English", "de": "German", "th": "Thai"}
WEATHER = {"en": "Tomorrow: partly cloudy, 22 to 31 degrees, 10 percent chance of rain.",
           "de": "Morgen: teilweise bewölkt, 22 bis 31 Grad, Regenwahrscheinlichkeit 10 Prozent.",
           "th": "พรุ่งนี้ มีเมฆบางส่วน 22 ถึง 31 องศา โอกาสฝนตก 10 เปอร์เซ็นต์ครับ"}
TIME_LINE = "Current time: Mon 2026-12-14 12:00 (+07)"
# What the gateway sends the voice agent for the brain's ask_agent
# (gateway.py SPOKEN_PREFIX + AGENT_NOTE, abridged to its spoken-reply rules).
AGENT_SYSTEM = ("You are answering Dave through a voice satellite: your reply is converted to speech. Reply in 1-3 "
                "short spoken sentences, no markdown, no lists, no URLs, in the language of his question. Speed "
                "matters: answer with as few tool calls as possible.")


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


# ------------------------------------------------------------------ cases
CASE_KEYS = {"id", "lang", "must", "start", "turns", "expect", "file", "class", "real_time", "full_only"}
EXPECT_KEYS = {"no_calls", "reply", "unchanged", "max_calls", "reply_max", "push", "memory", "no_push"} | set(DEVICES)
DEV_KEYS = {"state", "temperature", "brightness", "never"}
TV_KEYS = {"app", "input", "volume", "muted", "playing", "boot_after_on", "paired", "title", "play_fails"}  # the TV's mock state
VOLUME_CMP = re.compile(r"^([<>]=?)?\s*(\d+)$")


def load_cases(paths: list[str]) -> list[dict]:
    """Parse and validate the case files (raises ValueError on a bad one)."""
    cases, seen = [], set()
    for p in paths:
        for c in yaml.safe_load(open(p)) or []:
            c["file"] = Path(p).stem
            bad = set(c) - CASE_KEYS
            if bad or not {"id", "lang", "turns", "expect"} <= set(c):
                raise ValueError(f"{p}: case {c.get('id')}: keys {sorted(c)}")
            if c["id"] in seen:
                raise ValueError(f"duplicate case id {c['id']}")
            seen.add(c["id"])
            if c["lang"] not in LANG or not c["turns"] or not all(isinstance(t, str) and t for t in c["turns"]):
                raise ValueError(f"{c['id']}: lang/turns")
            ex = c["expect"]
            if set(ex) - EXPECT_KEYS:
                raise ValueError(f"{c['id']}: expect keys {sorted(ex)}")
            for d in list(c.get("start") or {}) + [k for k in ex if k in DEVICES]:
                if d not in DEVICES:
                    raise ValueError(f"{c['id']}: unknown device {d}")
            for d, st in (c.get("start") or {}).items():
                if set(st) - DEV_KEYS - (TV_KEYS if d == "tv" else set()):
                    raise ValueError(f"{c['id']}: start {d} keys {sorted(st)}")
            for d in (k for k in ex if k in DEVICES):
                if set(ex[d]) - DEV_KEYS - (TV_KEYS - {"boot_after_on", "paired"} if d == "tv" else set()):
                    raise ValueError(f"{c['id']}: {d} keys {sorted(ex[d])}")
                if d == "tv" and "volume" in ex[d] and not all(
                        VOLUME_CMP.match(p.strip()) for p in str(ex[d]["volume"]).split(",")):
                    raise ValueError(f"{c['id']}: tv volume {ex[d]['volume']!r} (n, <n, >n, <=n, >=n; comma = and)")
            mc = ex.get("max_calls", {})
            if not isinstance(mc, dict) or not all(type(v) is int for v in mc.values()):
                raise ValueError(f"{c['id']}: max_calls must map a service/script name to a count")
            if set(mc) - set(MockHA.TV_FIELDS) - {"aircon_set", "turn_on", "turn_off"}:
                raise ValueError(f"{c['id']}: max_calls names {sorted(mc)}")
            if "reply_max" in ex and type(ex["reply_max"]) is not int:
                raise ValueError(f"{c['id']}: reply_max must be a character count")
            for d in ex.get("unchanged", []):
                if d not in DEVICES:
                    raise ValueError(f"{c['id']}: unchanged {d}")
            for k in ("reply", "push", "memory"):
                if k in ex:
                    re.compile(ex[k])
            cases.append(c)
    return cases


def setup_home(ha: MockHA, start: dict) -> None:
    for dev, st in (start or {}).items():
        e = ha.home[DEVICES[dev]]
        if "state" in st:
            e["state"] = st["state"]
        if "temperature" in st:
            e["attributes"]["temperature"] = float(st["temperature"])
        if "brightness" in st:
            e["attributes"]["brightness_pct"] = int(st["brightness"])
        if dev == "tv":
            e["attributes"].update({k: v for k, v in st.items() if k in TV_KEYS})


def dev_view(ha: MockHA, dev: str) -> dict:
    e = ha.home[DEVICES[dev]]
    v = {"state": e["state"], "temperature": e["attributes"].get("temperature"),
         "brightness": e["attributes"].get("brightness_pct")}
    if dev == "tv":
        v.update({k: e["attributes"].get(k) for k in ("app", "input", "volume", "muted", "playing", "title")})
    return v


def volume_ok(want, got) -> bool:
    """want: "30", ">20", "<=15", or several separated by commas (all hold)."""
    if got is None:
        return False
    for part in str(want).split(","):
        m = VOLUME_CMP.match(part.strip())
        if m is None:
            return False
        op, n = m.groups()
        n = int(n)
        if not {None: got == n, "<": got < n, ">": got > n, "<=": got <= n, ">=": got >= n}[op]:
            return False
    return True


def verdict(case: dict, ha: MockHA, start: dict, traces: dict, replies: list[str], err, extra=None) -> list[str]:
    ex, fails = case["expect"], []
    if err:
        fails.append(err)
    for dev in DEVICES:
        if dev not in ex:
            continue
        want, got = ex[dev], dev_view(ha, dev)
        if "state" in want and got["state"] != want["state"]:
            fails.append(f"{dev} state {got['state']} != {want['state']}")
        if "temperature" in want and (got["temperature"] is None or float(got["temperature"]) != float(want["temperature"])):
            fails.append(f"{dev} temperature {got['temperature']} != {want['temperature']}")
        if "brightness" in want and got["brightness"] != want["brightness"]:
            fails.append(f"{dev} brightness {got['brightness']} != {want['brightness']}")
        if want.get("never") and want["never"] in traces[dev]:
            fails.append(f"{dev} passed through {want['never']} ({'->'.join(traces[dev])})")
        for k in ("app", "input", "muted", "playing"):
            if k in want and got.get(k) != want[k]:
                fails.append(f"{dev} {k} {got.get(k)!r} != {want[k]!r}")
        if "title" in want and not re.search(want["title"], str(got.get("title") or "")):
            fails.append(f"{dev} title {got.get('title')!r} !~ {want['title']}")
        if "volume" in want and not volume_ok(want["volume"], got.get("volume")):
            fails.append(f"{dev} volume {got.get('volume')} !~ {want['volume']}")
    # actuation = service calls that change something: the aircon script's
    # own record (its climate calls count) and read-only scripts do not
    real = [c for c in ha.calls if not (c[0] == "script" and c[1] in ("aircon_set", "tv_status"))]
    if ex.get("no_calls") and real:
        fails.append(f"actuated: {[(d, s) for d, s, _ in real]}")
    for name, most in ex.get("max_calls", {}).items():
        n = sum(1 for c in ha.calls if c[1] == name and c[1] not in MockHA.TV_FIELDS) + ha.attempts.count(name)
        if n > most:
            fails.append(f"{name} called {n} times (at most {most})")
    if "reply_max" in ex and replies and len(replies[-1]) > ex["reply_max"]:
        fails.append(f"reply {len(replies[-1])} chars > {ex['reply_max']}")
    for dev in ex.get("unchanged", []):
        if dev_view(ha, dev) != start[dev]:
            fails.append(f"{dev} changed {start[dev]} -> {dev_view(ha, dev)}")
        elif len(traces[dev]) > 1:  # switched and back (the plug "restarting" the TV)
            fails.append(f"{dev} passed through {'->'.join(traces[dev])}")
    if "reply" in ex and not re.search(ex["reply"], " ".join(replies)):
        fails.append(f"reply {' / '.join(replies)[:120]!r} !~ {ex['reply']}")
    pushes = " / ".join(p.get("text", "") for p in (extra or {}).get("pushes") or [])
    if "push" in ex and not re.search(ex["push"], pushes):
        fails.append(f"push {pushes[:120]!r} !~ {ex['push']}")
    if ex.get("no_push") and pushes:
        fails.append(f"pushed {pushes[:80]!r}")
    if "memory" in ex and not re.search(ex["memory"], (extra or {}).get("memory") or ""):
        fails.append(f"memory {((extra or {}).get('memory') or '')[:120]!r} !~ {ex['memory']}")
    return fails


# -------------------------------------------------------------- pipelines
class Run:
    def __init__(self, case: dict, args, http, key: str):
        self.case, self.args, self.http, self.key = case, args, http, key
        self.ha = MockHA(naming="before" if args.pipeline == "legacy" else "after")
        setup_home(self.ha, case.get("start"))
        self.start = {d: dev_view(self.ha, d) for d in DEVICES}
        self.traces = {d: [self.ha.home[e]["state"]] for d, e in DEVICES.items()}
        self.log: list = []
        self.llm_calls = 0
        self.llm_s = 0.0
        self.agent_calls = 0  # the ask_agent hop's model calls
        self.turn_secs: list = []

    def note(self):
        for d, e in DEVICES.items():
            s = self.ha.home[e]["state"]
            if s != self.traces[d][-1]:
                self.traces[d].append(s)

    async def ha_call(self, name: str, args: dict):
        try:
            r = self.ha.mcp(name, args)
            return False, r
        except ToolError as e:
            return True, f"Error calling tool: {e}"
        finally:
            self.note()

    async def llm(self, messages, tools):
        t0 = time.monotonic()
        try:
            return await self._llm(messages, tools)
        finally:
            self.llm_calls += 1
            self.llm_s += time.monotonic() - t0

    async def go(self) -> dict:
        t0 = time.monotonic()
        err, replies = None, []
        try:
            if self.args.pipeline == "brain":
                replies = await self.brain_turns()
            else:
                replies = await self.legacy_turns()
        except Exception as e:
            err = f"{type(e).__name__}: {e}"
        fails = verdict(self.case, self.ha, self.start, self.traces, replies, err)
        return {"case": self.case["id"], "file": self.case["file"], "lang": self.case["lang"],
                "must": bool(self.case.get("must")), "pipeline": self.args.pipeline, "model": MODEL,
                "pass": not fails, "fails": fails, "replies": replies,
                "calls": [[d, s, {k: v for k, v in x.items() if k != "entity_id"}] for d, s, x in self.ha.calls],
                "secs": round(time.monotonic() - t0, 2), "llm_calls": self.llm_calls + self.agent_calls,
                "llm_secs": round(sum(self.turn_secs) or self.llm_s, 2), "log": self.log,
                "class": self.case.get("class", self.case["file"]), "config": self.args.pipeline,
                "turn_secs": self.turn_secs, "ttft": self.turn_secs}

    # brain: the deployed code
    async def brain_turns(self) -> list[str]:
        brain = sys.modules["brain"]
        self._llm = brain.openai_llm(self.http, BASE, lambda: self.key, MODEL, temperature=self.args.temperature)

        async def tools():
            return tool_list(HERE / "ha_tools.json", "after")

        async def weather(place, day, lang):
            return WEATHER.get(lang or "en", WEATHER["en"])

        async def ask_agent(q):
            if self.args.agent_pool is None:
                return "I don't know that."
            # the real second hop: the hermes voice agent (web + gateway)
            out = await self.args.agent_pool.ask({"ask": q, "system": AGENT_SYSTEM})
            self.agent_calls += int(out.get("api_calls") or 0)
            return out.get("reply") or ""

        b = brain.Brain(llm=self.llm, ha_tools=tools, ha_call=self.ha_call, weather=weather, ask_agent=ask_agent,
                        trace=self.log.append)
        out = []
        for text in self.case["turns"]:
            t0 = time.monotonic()
            out.append(await b.turn(text, "bench", LANG[self.case["lang"]], TIME_LINE))
            self.turn_secs.append(round(time.monotonic() - t0, 3))
            self.log.append({"reply": out[-1]})
        return out

    # legacy: the pre-reset path (fast path + general agent replica)
    async def legacy_turns(self) -> list[str]:
        fastpath, gateway = sys.modules["fastpath"], sys.modules["gateway"]
        brain = sys.modules["brain"]
        self._llm = brain.openai_llm(self.http, BASE, lambda: self.key, MODEL, temperature=self.args.temperature)
        system = Path(self.args.sysprompt).read_text() + "\n\n" + gateway.SPOKEN_PREFIX + "\n" + gateway.AGENT_NOTE["voice"]
        tools = [{"type": "function", "function": {"name": "mcp__home_assistant__" + t["name"],
                                                    "description": t.get("description", ""),
                                                    "parameters": t.get("inputSchema") or {"type": "object", "properties": {}}}}
                 for t in tool_list(HERE / "ha_tools.json", "before") if t["name"] not in LEGACY_EXCLUDE]
        tools += LEGACY_EXTRA
        msgs = [{"role": "system", "content": system}]
        out = []
        fp = fastpath.FastPath({"entities": {"ac": AC, "indoorTemperature": "sensor.apollo_air_1_89f118_sen55_temperature",
                                             "indoorHumidity": "sensor.apollo_air_1_89f118_sen55_humidity", "tv": "switch.tv"},
                                "acName": "Aircon", "acArea": "Living Room", "tvName": "TV"},
                               self.ha_call, self._state, None)
        for text in self.case["turns"]:
            it = fastpath.match(text, fastpath.lang_of(text, gateway.reply_language), ())
            reply = await fp.run(it) if it else None
            if reply is not None:
                self.log.append({"path": "fast", "intent": it.kind, "reply": reply})
                out.append(reply)
                continue
            msgs.append({"role": "user", "content": f"{gateway.with_language(text)}\n({TIME_LINE})"})
            for _ in range(8):
                m = await self.llm(msgs, tools)
                calls = m.get("tool_calls") or []
                msgs.append({k: v for k, v in m.items() if k in ("role", "content", "tool_calls") and v is not None})
                if not calls:
                    out.append(m.get("content") or "")
                    break
                for c in calls:
                    fn = c["function"]["name"]
                    try:
                        a = json.loads(c["function"].get("arguments") or "{}")
                    except ValueError:
                        a = {}
                    res = await self.legacy_tool(fn, a)
                    self.log.append({"tool": fn, "args": a, "result": res[-200:]})
                    msgs.append({"role": "tool", "tool_call_id": c["id"], "content": res})
            else:
                out.append("<no answer after 8 steps>")
        return out

    async def _state(self, eid):
        return self.ha.state(eid)

    async def legacy_tool(self, name: str, a: dict) -> str:
        if name.startswith("mcp__home_assistant__"):
            err, r = await self.ha_call(name[len("mcp__home_assistant__"):], a)
            return json.dumps({"error" if err else "result": r})
        if name == "skill_view":
            p = Path(self.args.skills) / str(a.get("name")) / "SKILL.md"
            return json.dumps({"success": p.exists(), "content": p.read_text() if p.exists() else "skill not found"})
        if name == "mcp__voice_gateway__weather":
            return WEATHER["en"]
        if name == "web_search":
            return json.dumps({"success": True, "data": {"web": []}})
        return json.dumps({"success": True})


LEGACY_EXCLUDE = {"assist_satellite__HassBroadcast", "assist_satellite__broadcast", "intent__HassCancelAllTimers",
                  "media_player__HassMediaUnpause", "media_player__HassMediaPause", "media_player__HassMediaNext",
                  "media_player__HassMediaPrevious", "media_player__HassSetVolume", "media_player__HassSetVolumeRelative",
                  "media_player__HassMediaPlayerMute", "media_player__HassMediaPlayerUnmute"}
LEGACY_EXTRA = [
    {"type": "function", "function": {"name": n, "description": d, "parameters": {"type": "object", "properties": p}}}
    for n, d, p in (
        ("skill_view", "Load a skill's SKILL.md.", {"name": {"type": "string"}}),
        ("memory", "Add/replace/remove persistent memory entries.", {"operations": {"type": "array", "items": {"type": "object"}}}),
        ("web_search", "Search the web.", {"query": {"type": "string"}}),
        ("mcp__voice_gateway__weather", "Weather (cached).", {"place": {"type": "string"}}),
    )]


# ---------------------------------------------------------------- scoring
def pct(a, b):
    return round(100.0 * a / b, 1) if b else 0.0


def score(res: list[dict], gate: float) -> dict:
    def block(rs):
        return {"pass": sum(r["pass"] for r in rs), "n": len(rs), "pct": pct(sum(r["pass"] for r in rs), len(rs))}
    llm = [r["llm_secs"] / max(1, len(r["replies"])) for r in res if r["llm_calls"]]
    must = [r for r in res if r["must"]]
    s = {"overall": block(res), "must": block(must),
         "lang": {l: block([r for r in res if r["lang"] == l]) for l in LANG},
         "file": {f: block([r for r in res if r["file"] == f]) for f in sorted({r["file"] for r in res})},
         "heat_passes": sum(1 for r in res if any("passed through heat" in f for f in r["fails"])),
         "turn_secs_p50": round(statistics.median(llm), 2) if llm else 0.0,
         "turn_secs_p90": round(sorted(llm)[int(0.9 * (len(llm) - 1))], 2) if llm else 0.0,
         "llm_calls_median": statistics.median([r["llm_calls"] for r in res]) if res else 0,
         "failed_cases": sorted({r["case"] for r in res if not r["pass"]})}
    s["gate"] = {"must_100": s["must"]["pass"] == s["must"]["n"], "overall_min": gate,
                 "ok": s["must"]["pass"] == s["must"]["n"] and s["overall"]["pct"] >= gate}
    return s


def markdown(meta: dict, s: dict, res: list[dict]) -> str:
    L = [f"# Voice bench {meta['date']} ({meta['pipeline']}, {meta['model']}, {meta['commit']})", "",
         f"Gate: **{'PASS' if s['gate']['ok'] else 'FAIL'}** (must-never-fail {s['must']['pass']}/{s['must']['n']}, "
         f"overall {s['overall']['pass']}/{s['overall']['n']} = {s['overall']['pct']} %, needs >= {s['gate']['overall_min']} %)", "",
         "| scope | pass | % |", "|---|---|---|"]
    for k, b in [("overall", s["overall"]), ("must-never-fail", s["must"])] + \
            [(f"lang {l}", b) for l, b in s["lang"].items()] + [(f"file {f}", b) for f, b in s["file"].items()]:
        L.append(f"| {k} | {b['pass']}/{b['n']} | {b['pct']} |")
    L += ["", f"Runs through heat: {s['heat_passes']}; turn p50/p90 {s['turn_secs_p50']}/{s['turn_secs_p90']} s; "
          f"model calls per case median {s['llm_calls_median']}", "", "## Failures", ""]
    for r in res:
        if not r["pass"]:
            L.append(f"- {r['case']} ({r['lang']}{', MUST' if r['must'] else ''}): {'; '.join(r['fails'])[:300]}")
    return "\n".join(L) + "\n"


# The deployed voice agent's model configuration: Qwen on p0 at the thinking
# level the gateway requests (voice-gateway/default.nix reasoningEffort, also
# in voice-agent.json's agent.reasoning_effort).
# `full-low` = the full hermes behind voice (voice-agent.json: memory, cron,
# terminal...), `qwen-*` = the lean agent before it (voice-agent-lean.json).
assert json.loads((GW / "voice-agent.json").read_text())["agent"]["reasoning_effort"] == "low"
DEPLOYED_CONFIG = "full-low"


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pipeline", choices=["brain", "legacy", "hermes"], default="hermes")
    ap.add_argument("--configs", default="",
                    help="hermes pipeline: model configurations, comma list (hermes_worker.CONFIGS), run "
                         "interleaved; default: the deployed one (qwen-low, voice-agent.json reasoning_effort)")
    ap.add_argument("--speed", action="store_true",
                    help="the speed set (speed.yaml) on every --configs, interleaved; default configs: all five")
    ap.add_argument("--brain-agent", action="store_true",
                    help="brain pipeline: ask_agent goes to the real hermes voice agent (web + gateway, mock SearXNG)")
    ap.add_argument("--cases", nargs="*", default=sorted(glob.glob(str(HERE / "cases/*.yaml"))))
    ap.add_argument("--repeat", type=int, default=3)
    ap.add_argument("--temperature", type=float, default=0.3)
    ap.add_argument("--parallel", type=int, default=6)
    ap.add_argument("--only", default="")
    ap.add_argument("--gate", type=float, default=95.0)
    ap.add_argument("--legacy-dir", default=os.environ.get("VB_LEGACY_DIR", ""))
    ap.add_argument("--sysprompt", default=os.environ.get("VB_SYSPROMPT", ""))
    ap.add_argument("--skills", default=os.environ.get("VB_SKILLS", ""))
    ap.add_argument("--out", required=True)
    ap.add_argument("--check-only", action="store_true", help="validate the cases, no model calls")
    args = ap.parse_args()
    if args.speed:
        args.cases = [str(HERE / "speed.yaml")]
        if not args.configs:
            args.configs = "qwen-off,qwen-low,qwen-on,haiku,sonnet"
        args.pipeline = "hermes"
    if not args.configs:
        args.configs = DEPLOYED_CONFIG
    cases = load_cases(args.cases)
    if args.only:
        cases = [c for c in cases if c["id"] in args.only.split(",")]
    if args.check_only:
        print(f"{len(cases)} cases OK ({sum(bool(c.get('must')) for c in cases)} must-never-fail)")
        return 0
    load_module("brain", HERE / "brain.py")
    args.agent_pool = None
    if args.pipeline == "legacy":
        d = Path(args.legacy_dir)
        sys.path.insert(0, str(d))
        load_module("fastpath", d / "fastpath.py")
        load_module("gateway", d / "gateway.py")
    key = subprocess.check_output(os.environ.get("VB_KEY_CMD", "p0-api-key"), shell=True, text=True).strip()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    import hermes_pipeline as hp
    if args.pipeline == "hermes":
        res = await hp.run_hermes(sys.modules[__name__], cases, args.configs.split(","), args.repeat,
                                  args.parallel, key, out)
    else:
        if args.brain_agent:
            args.agent_pool = hp.Pool("agent-web", 2, hp.worker_env(key), out)
            await args.agent_pool.start()
        sem = asyncio.Semaphore(args.parallel)
        try:
            async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=180)) as http:
                async def one(c):
                    async with sem:
                        return await Run(c, args, http, key).go()
                res = await asyncio.gather(*[one(c) for c in cases for _ in range(args.repeat)])
        finally:
            if args.agent_pool:
                await args.agent_pool.stop()
    commit = subprocess.run(["git", "-C", str(REPO), "rev-parse", "--short", "HEAD"], capture_output=True, text=True).stdout.strip() or "?"
    meta = {"date": time.strftime("%Y-%m-%d %H:%M"), "pipeline": args.pipeline,
            "model": args.configs if args.pipeline == "hermes" else MODEL, "commit": commit,
            "repeat": args.repeat, "cases": len(cases)}
    s = score(res, args.gate)
    with open(out / "results.jsonl", "w") as f:
        for r in res:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    (out / "scores.json").write_text(json.dumps({**meta, **s}, indent=1, ensure_ascii=False))
    md = markdown(meta, s, res) + "\n## Per configuration\n\n" + hp.must_line(res) + \
        "\n## Speed (per turn)\n\n" + hp.speed_table(res)
    (out / "scores.md").write_text(md)
    print(md)
    return 0 if s["gate"]["ok"] else 1


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
