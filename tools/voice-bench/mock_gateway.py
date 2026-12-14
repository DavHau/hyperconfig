#!/usr/bin/env python3
"""A stand-in for the voice gateway's /v1/ask on a unix socket, answered by
the real voice brain (modules/nixos/voice-gateway/brain.py) against the
mock Home Assistant (./mock_ha.py): the Sophon path's audio bench points a
transient listener's askSocket here, so a spoken "turn on the aircon"
reaches the brain and changes only the mock. Every ask and the mock's
service calls/end state are appended to --log (JSON lines); GET /state
returns the mock's devices, POST /reset {start} resets it for a new case.

usage: mock_gateway.py --socket PATH --log FILE   (VB_BASE/VB_MODEL/VB_KEY_CMD as run.py)
"""
from __future__ import annotations

import argparse
import asyncio
import json
import os
import subprocess
import sys
import time
from pathlib import Path

from aiohttp import ClientSession, ClientTimeout, web

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import run  # noqa: E402
from mock_ha import MockHA, ToolError, tool_list  # noqa: E402

run.load_module("brain", run.GW / "brain.py")
import brain as br  # noqa: E402


def lang_of(text: str) -> str:
    if any("\u0e00" <= ch <= "\u0e7f" for ch in text):
        return "Thai"
    w = set(text.lower().replace(",", " ").replace(".", " ").split())
    return "German" if w & {"die", "der", "das", "mach", "schalte", "stell", "ist", "wie", "nein", "auf", "an", "aus"} else "English"


class State:
    def __init__(self, args, http, key):
        self.args, self.http, self.key = args, http, key
        self.reset({})

    def reset(self, start: dict):
        self.ha = MockHA()
        run.setup_home(self.ha, start)
        self.trace = {d: [self.ha.home[e]["state"]] for d, e in run.DEVICES.items()}
        llm = br.openai_llm(self.http, run.BASE, lambda: self.key, run.MODEL)

        async def tools():
            return tool_list(HERE / "ha_tools.json", "after")

        async def call(name, a):
            try:
                return False, self.ha.mcp(name, a)
            except ToolError as e:
                return True, f"Error calling tool: {e}"
            finally:
                for d, e in run.DEVICES.items():
                    s = self.ha.home[e]["state"]
                    if s != self.trace[d][-1]:
                        self.trace[d].append(s)

        async def weather(place, day, lang):
            return run.WEATHER.get(lang or "en", run.WEATHER["en"])

        async def ask_agent(q):
            return "I don't know that."
        self.brain = br.Brain(llm=llm, ha_tools=tools, ha_call=call, weather=weather, ask_agent=ask_agent)

    def view(self):
        return {"devices": {d: run.dev_view(self.ha, d) for d in run.DEVICES}, "trace": self.trace,
                "calls": [[d, s, {k: v for k, v in x.items() if k != "entity_id"}] for d, s, x in self.ha.calls]}


def app(st: State) -> web.Application:
    a = web.Application()

    async def ask(req):
        body = await req.json()
        text = str(body.get("text") or "").strip()
        if not text:
            return web.json_response({"error": "empty"}, status=400)
        t0 = time.monotonic()
        lang = lang_of(text)
        reply = await st.brain.turn(text, "voice-sophon", lang, run.TIME_LINE)
        rec = {"t": time.time(), "task": text, "reply": reply, "secs": round(time.monotonic() - t0, 2), **st.view()}
        with open(st.args.log, "a") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")
        return web.json_response({"reply": reply, "language": lang, "seconds": rec["secs"]})

    async def state(_req):
        return web.json_response(st.view())

    async def reset(req):
        st.reset((await req.json()).get("start") or {})
        return web.json_response({"ok": True})

    a.router.add_post("/v1/ask", ask)
    a.router.add_get("/state", state)
    a.router.add_post("/reset", reset)
    return a


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--socket", required=True)
    ap.add_argument("--log", required=True)
    ap.add_argument("--mode", default="0660")
    args = ap.parse_args()
    key = subprocess.check_output(os.environ.get("VB_KEY_CMD", "p0-api-key"), shell=True, text=True).strip()
    async with ClientSession(timeout=ClientTimeout(total=60)) as http:
        st = State(args, http, key)
        runner = web.AppRunner(app(st), access_log=None)
        await runner.setup()
        if os.path.exists(args.socket):
            os.unlink(args.socket)
        await web.UnixSite(runner, args.socket).start()
        os.chmod(args.socket, int(args.mode, 8))
        print("mock gateway on", args.socket, flush=True)
        while True:
            await asyncio.sleep(3600)


if __name__ == "__main__":
    asyncio.run(main())
