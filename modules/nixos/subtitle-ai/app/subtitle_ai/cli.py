"""`subtitle-ai-translate`: one translation from the command line, for
quality comparisons between models (no server, no cache):

  subtitle-ai-translate --api-key-file F --model M --id tt0209144 --out DIR

Writes DIR/<id>.<model>.srt (full), DIR/<id>.<model>.first40.srt,
DIR/<id>.eng.srt and DIR/<id>.<model>.json (source pick, timings, token
usage and cost as reported by the API)."""

from __future__ import annotations

import argparse
import asyncio
import json
import logging
import os
import re
import time

import aiohttp

from . import srt, thai, translate
from .sources import OpenSubtitles


async def run(a) -> None:
    with open(a.api_key_file, encoding="utf-8") as f:
        key = f.read().strip()
    os.makedirs(a.out, exist_ok=True)
    slug = re.sub(r"[^a-z0-9]+", "-", a.model.lower()).strip("-") + (f"-{a.tag}" if a.tag else "")
    async with aiohttp.ClientSession() as s:
        subs = OpenSubtitles(s, a.opensubtitles_rest, a.opensubtitles_v3)
        t0 = time.monotonic()
        cands = await subs.candidates(a.type, a.id, None, None, a.filename)
        src = None
        cues = []
        for c in cands[:4]:
            cues = srt.clean(await subs.download(c))
            if len(cues) >= 20:
                src = c
                break
        if not src:
            raise SystemExit("no English subtitle")
        t_src = time.monotonic() - t0
        with open(os.path.join(a.out, f"{a.id}.eng.srt"), "w", encoding="utf-8") as f:
            f.write(srt.write(cues))
        src_cues = translate.prepare_source(cues)
        llm = translate.LLM(a.llm_base_url, key, a.model, s, sem=asyncio.Semaphore(a.parallel), reasoning=a.reasoning)
        done: dict[int, str] = {}

        async def on_batch(r, res):
            done.update(res)

        times = await translate.translate_all(llm, src_cues, "tha", on_batch, parallel=a.parallel)
        out = thai.format_cues(
            [srt.Cue(c.start, c.end, done.get(i, c.text)) for i, c in enumerate(src_cues)]
        )
        with open(os.path.join(a.out, f"{a.id}.{slug}.srt"), "w", encoding="utf-8") as f:
            f.write(srt.write(out))
        with open(os.path.join(a.out, f"{a.id}.{slug}.first40.srt"), "w", encoding="utf-8") as f:
            f.write(srt.write(out[:40]))
        over = [c for c in out if any(thai.visible_len(ln) > thai.MAX_LINE for ln in c.text.split("\n"))]
        report = {
            "id": a.id,
            "model": a.model,
            "source": src.__dict__,
            "source_s": round(t_src, 2),
            "cues": len(src_cues),
            "translated": len(done),
            "out_cues": len(out),
            "lines_over_35": len(over),
            "cues_over_2_lines": sum(1 for c in out if c.text.count("\n") >= 2),
            "usage": llm.usage.__dict__,
            **times,
        }
        with open(os.path.join(a.out, f"{a.id}.{slug}.json"), "w", encoding="utf-8") as f:
            json.dump(report, f, ensure_ascii=False, indent=1)
        report.pop("cast", None)
        print(json.dumps(report, ensure_ascii=False))


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--api-key-file", required=True)
    p.add_argument("--model", default="anthropic/claude-haiku-5.5")
    p.add_argument("--type", default="movie")
    p.add_argument("--id", required=True)
    p.add_argument("--filename")
    p.add_argument("--out", required=True)
    p.add_argument("--parallel", type=int, default=8)
    p.add_argument("--reasoning", default="off")
    p.add_argument("--tag", default="", help="suffix of the output names")
    p.add_argument("--llm-base-url", default="https://openrouter.ai/api/v1")
    p.add_argument("--opensubtitles-rest", default="https://rest.opensubtitles.org")
    p.add_argument("--opensubtitles-v3", default="https://opensubtitles-v3.strem.io")
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    asyncio.run(run(p.parse_args()))


if __name__ == "__main__":
    main()
