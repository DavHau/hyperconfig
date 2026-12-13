"""Translation jobs and their on-disk cache.

A job is one (title id, video identity, language): it picks the English
source (sources.py), translates it (translate.py) batch by batch, and keeps
the result in memory while it runs and on disk once done:
  <state>/jobs/<key>.json       job metadata (source pick, timings, usage)
  <state>/subs/<src>.<lang>.<model>.srt   finished translation of one
                                 source file (shared by every job that
                                 picks the same source)
  <state>/subs/<src>.eng.srt    the cleaned English source
Keys are hashes, never user-supplied strings, so no request names a path."""

from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import os
import re
import time
from dataclasses import dataclass, field

from . import srt, thai, translate
from .sources import Candidate, OpenSubtitles
from .srt import Cue

log = logging.getLogger("subtitle-ai.jobs")

MAX_CUES = 3000  # a feature film has ~1000-2000

NOTICE = {
    "tha": "กำลังแปล… เลือกคำบรรยายนี้ใหม่อีกครั้งในอีกสักครู่\nTranslating… re-select this subtitle in a moment",
    "eng": "Loading… re-select this subtitle in a moment",
}
FAILED = {
    "tha": "แปลไม่สำเร็จ เลือกคำบรรยายนี้ใหม่เพื่อลองอีกครั้ง\nTranslation failed: re-select this subtitle to retry",
    "eng": "Subtitle download failed: re-select to retry",
}
NONE_FOUND = "ไม่พบคำบรรยายภาษาอังกฤษสำหรับเรื่องนี้\nNo English subtitle found for this title"


def _slug(s: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", s.lower()).strip("-")[:60]


def job_key(id_: str, video_hash: str | None, filename: str | None, lang: str) -> str:
    ident = video_hash or (filename or "").lower()
    return hashlib.sha256(f"{id_}\0{ident}\0{lang}".encode()).hexdigest()[:32]


@dataclass
class Job:
    key: str
    type: str
    id: str
    lang: str
    video_hash: str | None
    video_size: int | None
    filename: str | None
    state: str = "searching"  # searching | translating | done | failed | none
    source: Candidate | None = None
    src_cues: list[Cue] = field(default_factory=list)
    translated: dict[int, str] = field(default_factory=dict)
    batch_ranges: list[range] = field(default_factory=list)
    done_batches: set[int] = field(default_factory=set)
    result: str | None = None
    eng: str | None = None  # the cleaned English source, as SRT
    partial_cache: tuple | None = None  # (prefix length, formatted cues)
    error: str | None = None
    started: float = field(default_factory=time.time)
    finished_at: float | None = None
    timings: dict = field(default_factory=dict)
    usage: dict = field(default_factory=dict)
    event: asyncio.Event = field(default_factory=asyncio.Event)
    searched: asyncio.Event = field(default_factory=asyncio.Event)
    task: asyncio.Task | None = None

    def src_eng(self) -> str | None:
        return self.eng

    def end_ms(self) -> int:
        return max((c.end for c in self.src_cues), default=0)


class Jobs:
    def __init__(
        self,
        state_dir: str,
        subs: OpenSubtitles,
        llm_factory,
        model: str,
        parallel: int,
        daily_limit: int,
        daily_cost: float = 3.0,
    ):
        self.dir = state_dir
        self.subs = subs
        self.llm_factory = llm_factory
        self.model = model
        self.parallel = parallel
        self.daily_limit = daily_limit
        self.jobs: dict[str, Job] = {}
        self.llm_sem = asyncio.Semaphore(parallel)
        self.daily_cost = daily_cost
        # OpenSubtitles lookups at once (all jobs): spares the shared exit
        self.search_sem = asyncio.Semaphore(3)
        # one translation per source file and language at a time: a second
        # job picking the same file waits and reuses the cached result
        self.source_locks: dict[str, asyncio.Lock] = {}
        # job key -> (failures in a row, time of the last)
        self.failures: dict[str, tuple[int, float]] = {}
        os.makedirs(os.path.join(self.dir, "jobs"), exist_ok=True)
        os.makedirs(os.path.join(self.dir, "subs"), exist_ok=True)
        # today's spend survives restarts (a crash must not reset the cap)
        self._budget_path = os.path.join(self.dir, "budget.json")
        try:
            with open(self._budget_path, encoding="utf-8") as f:
                b = json.load(f)
            self.day, self.started_today, self.cost_today = str(b["day"]), int(b["n"]), float(b["cost"])
            self.searches_today = int(b.get("searches", 0))
        except (OSError, ValueError, KeyError, TypeError):
            self.day, self.started_today, self.cost_today = "", 0, 0.0
            self.searches_today = 0

    # ---- paths
    def _sub_path(self, src_id: str, lang: str) -> str:
        if not re.fullmatch(r"(os|v3)[0-9]{1,12}", src_id):
            raise ValueError("bad source id")
        name = f"{src_id}.eng.srt" if lang == "eng" else f"{src_id}.{lang}.{_slug(self.model)}.srt"
        return os.path.join(self.dir, "subs", name)

    def _meta_path(self, key: str) -> str:
        if not re.fullmatch(r"[0-9a-f]{32}", key):
            raise ValueError("bad job key")
        return os.path.join(self.dir, "jobs", key + ".json")

    @staticmethod
    def _write(path: str, text: str) -> None:
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(text)
        os.replace(tmp, path)

    # ---- lookup / start
    def get(self, key: str) -> Job | None:
        job = self.jobs.get(key)
        if job:
            return job
        try:
            with open(self._meta_path(key), encoding="utf-8") as f:
                meta = json.load(f)
        except (OSError, ValueError):
            return None
        job = Job(
            key=key,
            type=meta["type"],
            id=meta["id"],
            lang=meta["lang"],
            video_hash=meta.get("video_hash"),
            video_size=meta.get("video_size"),
            filename=meta.get("filename"),
        )
        job.state = meta.get("state", "failed")
        job.timings = meta.get("timings", {})
        job.finished_at = meta.get("finished")
        job.usage = meta.get("usage", {})
        if meta.get("source"):
            job.source = Candidate(**meta["source"])
        if job.state == "done" and job.source:
            try:
                with open(self._sub_path(job.source.id, job.lang), encoding="utf-8") as f:
                    job.result = f.read()
                with open(self._sub_path(job.source.id, "eng"), encoding="utf-8") as f:
                    job.eng = f.read()
            except OSError:
                return None  # a file is gone: translate again
        if job.state not in ("done", "none"):
            return None  # interrupted by a restart: start over
        if job.state == "none" and time.time() - float(meta.get("finished") or 0) > 6 * 3600:
            return None  # look again: English files appear after a release
        job.searched.set()
        job.event.set()
        self.jobs[key] = job
        self._evict()
        return job

    @staticmethod
    def _backoff(n: int) -> float:
        return (30, 300, 3600)[n - 1] if 1 <= n <= 3 else 86400

    def _stale(self, job: Job) -> bool:
        """A failed job is retried after 30 s, 5 min, 1 h (then once a day:
        a deterministic failure must not repay a film per request); "no
        English file" after 6 h."""
        age = time.time() - (job.finished_at or 0)
        if job.state == "failed":
            n, _ = self.failures.get(job.key, (1, 0.0))
            return age > self._backoff(n)
        return job.state == "none" and age > 6 * 3600

    def _source_backing_off(self, src_key: str) -> bool:
        """The same source file failed recently (for any job): don't pay
        for it again yet."""
        n, at = self.failures.get(f"src:{src_key}", (0, 0.0))
        return n > 0 and time.time() - at < self._backoff(n)

    def _evict(self) -> None:
        """Keep at most MAX_JOBS finished jobs in memory (disk keeps the rest)."""
        if len(self.jobs) <= self.MAX_JOBS:
            return
        finished = sorted(
            (j for j in self.jobs.values() if j.state in ("done", "none", "failed")),
            key=lambda j: j.finished_at or 0,
        )
        for j in finished[: len(self.jobs) - self.MAX_JOBS]:
            del self.jobs[j.key]

    MAX_JOBS = 300
    MAX_ACTIVE = 6
    MAX_SEARCHES = 2000  # new jobs (each one OpenSubtitles lookup) per day

    def active(self) -> int:
        return sum(1 for j in self.jobs.values() if j.state in ("searching", "translating"))

    def ensure(self, type_: str, id_: str, lang: str, video_hash, video_size, filename) -> Job | None:
        """The job for this title and file; a new one is started unless
        MAX_ACTIVE jobs are running already (None: busy, ask again later)."""
        key = job_key(id_, video_hash, filename, lang)
        job = self.get(key)
        if job and not self._stale(job):
            return job
        if job and job.task and not job.task.done():
            return job
        if self.active() >= self.MAX_ACTIVE:
            return None
        # OpenSubtitles lookups go through the shared exit: a daily bound
        self._roll_day()
        if self.searches_today >= self.MAX_SEARCHES:
            return None
        self.searches_today += 1
        self._save_budget()
        job = Job(key, type_, id_, lang, video_hash, video_size, filename)
        self.jobs[key] = job
        self._evict()
        job.task = asyncio.create_task(self._run(job))
        return job

    def _roll_day(self) -> None:
        today = time.strftime("%Y-%m-%d")
        if today != self.day:
            self.day, self.started_today, self.cost_today = today, 0, 0.0
            self.searches_today = 0

    def _save_budget(self) -> None:
        self._write(
            self._budget_path,
            json.dumps(
                {
                    "day": self.day,
                    "n": self.started_today,
                    "cost": round(self.cost_today, 6),
                    "searches": self.searches_today,
                }
            ),
        )

    def _budget_ok(self) -> bool:
        """Room for one more translation today (count and dollars)."""
        self._roll_day()
        if self.started_today >= self.daily_limit or self.cost_today >= self.daily_cost:
            return False
        self.started_today += 1
        self._save_budget()
        return True

    def _spent(self, cost: float) -> None:
        self._roll_day()
        self.cost_today += cost
        self._save_budget()

    def _save_meta(self, job: Job) -> None:
        meta = {
            "type": job.type,
            "id": job.id,
            "lang": job.lang,
            "video_hash": job.video_hash,
            "video_size": job.video_size,
            "filename": job.filename,
            "state": job.state,
            "model": self.model,
            "source": job.source.__dict__ if job.source else None,
            "timings": job.timings,
            "usage": job.usage,
            "started": job.started,
            "finished": job.finished_at,
        }
        self._write(self._meta_path(job.key), json.dumps(meta, ensure_ascii=False, indent=1))

    # ---- the work
    async def _run(self, job: Job) -> None:
        t0 = time.monotonic()
        try:
            async with self.search_sem:
                cands = await self.subs.candidates(
                    job.type, job.id, job.video_hash, job.video_size, job.filename
                )
                job.timings["search_s"] = round(time.monotonic() - t0, 2)
                cues: list[Cue] = []
                for c in cands[:4]:
                    try:
                        cues = srt.clean(await self.subs.download(c))
                    except Exception as e:
                        log.info("source %s: %s", c.id, e)
                        continue
                    # a feature film has ~1000-2000 cues; a giant file is
                    # not a subtitle for it (and would cost)
                    if 20 <= len(cues) <= MAX_CUES:
                        job.source = c
                        break
            if not job.source:
                job.state = "none"
                return
            job.timings["source_s"] = round(time.monotonic() - t0, 2)
            job.eng = srt.write(cues)
            eng_path = self._sub_path(job.source.id, "eng")
            if not os.path.exists(eng_path):
                self._write(eng_path, job.eng)
            job.event.set()
            job.event = asyncio.Event()
            cached = self._sub_path(job.source.id, job.lang)
            lkey = f"{job.source.id}.{job.lang}"
            lock = self.source_locks.setdefault(lkey, asyncio.Lock())
            try:
                async with lock:
                    await self._translate(job, cues, cached)
            finally:
                if not lock.locked() and self.source_locks.get(lkey) is lock:
                    del self.source_locks[lkey]
        except Exception as e:
            log.warning("job %s (%s %s): %s", job.key[:8], job.id, job.lang, e)
            job.error = str(e)[:200]
            job.state = "failed"
            for k in [job.key] + ([f"src:{job.source.id}.{job.lang}"] if job.source else []):
                n, _ = self.failures.get(k, (0, 0.0))
                self.failures[k] = (n + 1, time.time())
            if len(self.failures) > 1000:
                for k in sorted(self.failures, key=lambda k: self.failures[k][1])[:500]:
                    del self.failures[k]
        finally:
            job.finished_at = time.time()
            job.timings["job_s"] = round(time.monotonic() - t0, 2)
            job.searched.set()
            job.event.set()
            if job.state in ("done", "none"):
                self.failures.pop(job.key, None)
                self._save_meta(job)
            log.info(
                "job %s %s %s: %s %s usage=%s",
                job.key[:8], job.id, job.lang, job.state, job.timings, job.usage,
            )

    async def _translate(self, job: Job, cues: list[Cue], cached: str) -> None:
        if os.path.exists(cached):
            with open(cached, encoding="utf-8") as f:
                job.result = f.read()
            job.state = "done"
            job.timings["cache"] = True
            return
        if self._source_backing_off(f"{job.source.id}.{job.lang}"):
            raise RuntimeError("this source failed recently")
        if not self._budget_ok():
            raise RuntimeError("daily translation limit reached")
        job.src_cues = translate.prepare_source(cues)
        job.state = "translating"
        job.searched.set()
        llm = self.llm_factory(self.llm_sem)

        async def on_batch(r: range, res: dict[int, str]) -> None:
            job.translated.update(res)
            job.done_batches.add(r.start)
            job.event.set()
            job.event = asyncio.Event()

        job.batch_ranges = translate.batches(job.src_cues)
        try:
            times = await translate.translate_all(
                llm, job.src_cues, job.lang, on_batch, parallel=self.parallel
            )
        finally:
            job.usage = llm.usage.__dict__.copy()
            self._spent(llm.usage.cost)
        times.pop("cast", None)
        job.timings.update(times)
        missing = len(job.src_cues) - len(job.translated)
        # a few refused or lost cues keep their English text; more fail
        if missing > max(5, len(job.src_cues) // 10):
            raise RuntimeError(f"{missing} of {len(job.src_cues)} cues untranslated")
        job.result = srt.write(await asyncio.to_thread(self._final_cues, job))
        self._write(cached, job.result)
        job.state = "done"

    def _final_cues(self, job: Job, upto: int | None = None) -> list[Cue]:
        n = len(job.src_cues) if upto is None else upto
        tr = dict(job.translated)  # a snapshot: batches land meanwhile
        cues = [Cue(c.start, c.end, tr.get(i, c.text)) for i, c in enumerate(job.src_cues[:n])]
        return thai.format_cues(cues, thai=job.lang == "tha")

    def _prefix_len(self, job: Job) -> int:
        """Cues covered by the batches finished contiguously from the start."""
        n = 0
        for r in job.batch_ranges:
            if r.start in job.done_batches:
                n = r.stop
            else:
                break
        return n

    def partial(self, job: Job, variant: str = "tha") -> str:
        """What the player gets before the job is done: every cue translated
        so far from the start, then one notice cue from there to the end."""
        if job.state == "none":
            return srt.write([Cue(1000, 6 * 3600 * 1000, NONE_FOUND)])
        if job.state == "failed":
            return srt.write([Cue(1000, 6 * 3600 * 1000, FAILED.get(variant, FAILED["eng"]))])
        if variant == "eng":
            return srt.write([Cue(0, 6 * 3600 * 1000, NOTICE["eng"])])
        n = self._prefix_len(job)
        if n and job.partial_cache and job.partial_cache[0] == n:
            cues = list(job.partial_cache[1])
        else:
            cues = self._final_cues(job, n) if n else []
            job.partial_cache = (n, list(cues))
        start = (cues[-1].end + 100) if cues else 0
        end = max(job.end_ms(), start + 60_000) + 3600 * 1000
        cues.append(Cue(start, end, NOTICE.get(variant, NOTICE["eng"])))
        return srt.write(cues)
