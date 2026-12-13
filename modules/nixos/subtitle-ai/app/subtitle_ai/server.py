"""The Stremio subtitles add-on (aiohttp), behind nginx (../../front.nix):

  GET /token/<token>/manifest.json
  GET /token/<token>/subtitles/<type>/<id>[/<extra>].json
      -> starts (or finds) the job, answers within ~2 s with a Thai (AI)
         and an English entry, or none when OpenSubtitles has no English
         file for the title
  GET /token/<token>/sub/<job>.<tha|eng>.srt
      -> the finished file; while translating, waits up to `wait` seconds
         for it, then answers what is translated so far plus a notice cue
         ("re-select") to the end, Cache-Control: no-store
  GET /healthz

The token is compared in constant time; anything else is 404. nginx passes
the external base URL (scheme, host and port the client used) as
X-Subtitle-AI-Base, set per vhost, never from the client."""

from __future__ import annotations

import argparse
import asyncio
import hmac
import json
import logging
import os
import re
import time
from urllib.parse import unquote

import aiohttp
from aiohttp import web

from . import jobs as jobs_mod
from . import translate
from .sources import DOWNLOAD_PREFIXES, OpenSubtitles

log = logging.getLogger("subtitle-ai")

ROUTE = re.compile(
    r"^/token/(?P<tok>[0-9a-f]{48})/(?:"
    r"(?P<manifest>manifest\.json)"
    r"|subtitles/(?P<type>movie|series)/(?P<id>tt\d{5,10}(?::\d{1,4}:\d{1,5})?)(?:/(?P<extra>[^/]{1,1024}))?\.json"
    r"|sub/(?P<job>[0-9a-f]{32})\.(?P<variant>tha|eng)\.srt"
    r")$"
)

MANIFEST = {
    "id": "com.davhau.subtitle-ai",
    "version": "1.0.0",
    "name": "AI Subtitles (Thai)",
    "description": "Thai subtitles translated on the fly from the English OpenSubtitles file by an LLM, plus that English file.",
    "resources": ["subtitles"],
    "types": ["movie", "series"],
    "idPrefixes": ["tt"],
    "catalogs": [],
    "behaviorHints": {"configurable": False, "configurationRequired": False},
}


def parse_extra(extra: str | None) -> tuple[str | None, int | None, str | None]:
    if not extra:
        return None, None, None
    vh = vs = fn = None
    for part in extra.split("&"):
        k, _, v = part.partition("=")
        v = unquote(v)
        if k == "videoHash" and re.fullmatch(r"[0-9a-fA-F]{16}", v):
            vh = v.lower()
        elif k == "videoSize" and re.fullmatch(r"\d{1,15}", v):
            vs = int(v)
        elif k == "filename" and 0 < len(v) <= 300:
            fn = "".join(ch for ch in v if ch.isprintable())
    return vh, vs, fn


class App:
    def __init__(self, args, token: str, api_key: str):
        self.args = args
        self.token = token.encode()
        self.api_key = api_key
        self.session: aiohttp.ClientSession | None = None
        self.jobs: jobs_mod.Jobs | None = None

    async def start(self, _app) -> None:
        self.session = aiohttp.ClientSession(
            connector=aiohttp.TCPConnector(limit=32),
            headers={"User-Agent": "subtitle-ai/1.0"},
        )
        subs = OpenSubtitles(
            self.session,
            self.args.opensubtitles_rest,
            self.args.opensubtitles_v3,
            tuple(self.args.download_prefix or DOWNLOAD_PREFIXES),
        )

        def llm_factory(sem):
            return translate.LLM(
                base_url=self.args.llm_base_url,
                api_key=self.api_key,
                model=self.args.model,
                session=self.session,
                sem=sem,
                reasoning=self.args.reasoning,
            )

        self.jobs = jobs_mod.Jobs(
            self.args.state_dir,
            subs,
            llm_factory,
            self.args.model,
            self.args.parallel,
            self.args.daily_limit,
            self.args.daily_cost,
        )

    async def stop(self, _app) -> None:
        if self.session:
            await self.session.close()

    def base(self, request: web.Request) -> str:
        b = request.headers.get("X-Subtitle-AI-Base", "")
        if not re.fullmatch(r"https?://[A-Za-z0-9.\-\[\]:]{1,255}", b):
            b = f"http://{self.args.listen}:{self.args.port}"
        return b.rstrip("/")

    async def handle(self, request: web.Request) -> web.StreamResponse:
        if request.method != "GET" and request.method != "HEAD":
            raise web.HTTPMethodNotAllowed(request.method, ["GET"])
        if request.raw_path == "/healthz":
            return web.Response(text="ok")
        m = ROUTE.match(request.raw_path.split("?", 1)[0])
        if not m or not hmac.compare_digest(m.group("tok").encode(), self.token):
            raise web.HTTPNotFound()
        cors = {"Access-Control-Allow-Origin": "*"}
        if m.group("manifest"):
            return web.json_response(MANIFEST, headers=cors)
        if m.group("job"):
            return await self.serve_sub(m.group("job"), m.group("variant"), cors)
        return await self.subtitles(request, m, cors)

    async def subtitles(self, request, m, cors) -> web.Response:
        vh, vs, fn = parse_extra(m.group("extra"))
        type_, id_ = m.group("type"), m.group("id")
        job = self.jobs.ensure(type_, id_, "tha", vh, vs, fn)
        if job is None:  # busy: nothing now, the player asks again next time
            return web.json_response({"subtitles": [], "cacheMaxAge": 0}, headers=cors)
        try:
            await asyncio.wait_for(job.searched.wait(), self.args.list_wait)
        except asyncio.TimeoutError:
            pass
        if job.state == "none":
            return web.json_response({"subtitles": [], "cacheMaxAge": 600}, headers=cors)
        tok = m.group("tok")
        base = f"{self.base(request)}/token/{tok}/sub/{job.key}"
        subs = [
            {"id": f"subtitle-ai-tha-{job.key[:12]}", "url": f"{base}.tha.srt", "lang": "tha", "label": "Thai (AI)"},
            {"id": f"subtitle-ai-eng-{job.key[:12]}", "url": f"{base}.eng.srt", "lang": "eng", "label": "English (OpenSubtitles)"},
        ]
        # no caching of the list: a failed job is retried on the next ask
        return web.json_response({"subtitles": subs, "cacheMaxAge": 0}, headers=cors)

    async def serve_sub(self, key: str, variant: str, cors) -> web.Response:
        job = self.jobs.get(key)
        if job is None:
            raise web.HTTPNotFound()
        # a failed job gets another try when the player asks again
        if self.jobs._stale(job):
            job = self.jobs.ensure(job.type, job.id, job.lang, job.video_hash, job.video_size, job.filename) or job
        deadline = time.monotonic() + self.args.wait
        if variant == "eng":
            while not job.src_eng() and job.state not in ("none", "failed") and time.monotonic() < deadline:
                await self._wait(job, deadline)
            body = job.src_eng()
            if body is None:
                body = self.jobs.partial(job, "eng")
                return self._srt(body, cors, final=False)
            return self._srt(body, cors, final=True)
        while job.state not in ("done", "none", "failed") and time.monotonic() < deadline:
            await self._wait(job, deadline)
        if job.state == "done" and job.result is not None:
            return self._srt(job.result, cors, final=True)
        # Thai formatting of the prefix is CPU work: off the event loop
        body = await asyncio.to_thread(self.jobs.partial, job, "tha")
        return self._srt(body, cors, final=False)

    @staticmethod
    async def _wait(job, deadline) -> None:
        try:
            await asyncio.wait_for(job.event.wait(), max(0.05, deadline - time.monotonic()))
        except asyncio.TimeoutError:
            pass
        else:
            await asyncio.sleep(0.05)

    @staticmethod
    def _srt(body: str, cors: dict, final: bool) -> web.Response:
        headers = dict(cors)
        headers["Cache-Control"] = "public, max-age=86400" if final else "no-store"
        if not final:
            headers["X-Subtitle-Partial"] = "1"
        return web.Response(
            body=body.encode("utf-8"),
            content_type="application/x-subrip",
            charset="utf-8",
            headers=headers,
        )


def read_secret(path: str, what: str) -> str:
    with open(path, encoding="utf-8") as f:
        v = f.read().strip()
    if not v:
        raise SystemExit(f"{what} file {path} is empty")
    return v


def main() -> None:
    p = argparse.ArgumentParser(description="Stremio add-on: Thai subtitles translated by an LLM")
    p.add_argument("--listen", default="127.0.0.1")
    p.add_argument("--port", type=int, default=3347)
    p.add_argument("--state-dir", default=os.environ.get("STATE_DIRECTORY", "/var/lib/subtitle-ai"))
    p.add_argument("--token-file", required=True)
    p.add_argument("--api-key-file", required=True)
    p.add_argument("--llm-base-url", default="https://openrouter.ai/api/v1")
    p.add_argument("--model", default="anthropic/claude-haiku-5.5")
    p.add_argument("--reasoning", default="off", choices=["off", "default", "minimal", "low", "medium", "high"])
    p.add_argument("--parallel", type=int, default=8)
    p.add_argument("--daily-limit", type=int, default=150, help="new translations per day")
    p.add_argument("--daily-cost", type=float, default=3.0, help="LLM spend per day in USD (as the API reports it)")
    p.add_argument("--wait", type=float, default=8.0, help="seconds a .srt request waits for the finished file")
    p.add_argument("--list-wait", type=float, default=2.0, help="seconds a subtitles request waits for the source search")
    p.add_argument("--opensubtitles-rest", default="https://rest.opensubtitles.org")
    p.add_argument("--opensubtitles-v3", default="https://opensubtitles-v3.strem.io")
    p.add_argument("--download-prefix", action="append", help="allowed subtitle download URL prefix (repeatable)")
    args = p.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    token = read_secret(args.token_file, "token")
    if not re.fullmatch(r"[0-9a-f]{48}", token):
        raise SystemExit("token must be 48 lowercase hex characters")
    app_state = App(args, token, read_secret(args.api_key_file, "API key"))
    app = web.Application(client_max_size=4096)
    app.on_startup.append(app_state.start)
    app.on_cleanup.append(app_state.stop)
    app.router.add_route("*", "/{tail:.*}", app_state.handle)
    # access logging off: the token is in every path
    web.run_app(app, host=args.listen, port=args.port, access_log=None, print=None)


if __name__ == "__main__":
    main()
