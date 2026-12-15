"""Who is talking: the listener forwards to Sophon only the speech of the
person who woke the device (./device.py, Device.forward after NoiseGate).

2026-12-15 14:42/14:53: other people talking in the room reached Sophon
at Dave's level (the XMOS AGC lifts far talk; -12 dBFS vs Dave's -10), so
no level rule could keep them out: their speech kept Sophon's turn open
(no answer to "turn on the aircon") or went to ask_hermes as a request. A
speaker embedding tells voices apart at any level: CAM++ (3D-Speaker,
zh/en "advanced", 192 dims, ~28 MB ONNX, sherpa-onnx on the CPU, ~10 ms
per second of audio on som). Bench (TTS voices, 0.01 rms room): the
waker's 0.8 s windows score cosine >= 0.47 against a 2 s enrollment,
other voices <= 0.34 (German, Thai, English; male and female).

Per speech segment (a run of frames the noise gate passes as speech):
until there is a verdict its frames are held and the room floor (FLOOR
rms noise) goes to Sophon in their place, in real time; on "the waker"
the held frames follow at once (Sophon's Live gateway and engine take
appended audio as it comes, they don't pace it), on "someone else" they
are dropped: only the floor ever went up. The first look after FIRST_S
of voice passes a clear match (SURE; barge-in over a reply); otherwise the
verdict comes after DECIDE_S. A segment that ends before a verdict is
judged on what it has: the end of speech reaches Sophon one embedding
later (~10 ms; budget slow_ms). Trade-off: a pause longer than the noise
gate's hang inside the waker's sentence starts a new segment, and Sophon
hears that pause lengthened by up to DECIDE_S of floor. A decided segment
is checked again every CHECK_S of voice: a passing one is cut only on a
clear miss (under SWITCH_LOW; someone else whose voice scores between
that and the threshold, talking on right after the waker without a
pause, goes through with that segment), a blocked one is released if it
turns out to be the waker (that window's frames were held, so they still
go up). Under MIN_S of voice the voice can't be judged: right after
someone else's speech (OTHER_HOLD_S, the waker not heard since) it is
theirs, otherwise the level test (`near`, the waker's near field)
decides; that is the one path where a level decides, for fragments under
0.25 s. The soft bar (a soft segment of the waker embeds worse) likewise
applies only while nobody else is talking, and never releases a segment
already judged someone else's.

Enrollment: the firmware streams no wake word audio (its pre-roll is
dropped at the session's start), so the waker's voice comes from the
conversation's first speech segment (not over a reply: echo). If that had
less than ENROLL_MIN_S of voice, later segments are compared with it and
only a clear match (>= threshold) is learned; until then nothing is
blocked (such a short reference can't tell the waker reliably: towards
forwarding). A first segment with under YOUNG_MIN_S of real voice (a
breath, a click; the noise gate's hang is not counted) is no reference:
the next segment is enrolled, whoever speaks it (a known residual risk:
someone talking right after the waker's breath). Clear matches refine the reference up to
ENROLL_MAX_S. A wake inside the conversation, not over a
reply (the device's own playback can trigger one), enrolls the next voice
at the waker's level within ADD_WINDOW_S as another speaker (a second
person takes over: both are answered from then on). Every conversation
starts from nothing: no household enrollment, guests work.

Failure mode: no model (missing file, import error), an embedding error
or one slower than slow_ms (or the one model worker still busy): the
segment passes (fail towards forwarding the waker, never silently
dropping them); three failures in a row turn the gate off for the
conversation. Each verdict is one log line.
"""
from __future__ import annotations

import asyncio
import logging
import os
import time
from concurrent.futures import ThreadPoolExecutor
from typing import Callable, Optional

import numpy as np

log = logging.getLogger("voice-sophon.speaker")

SR = 16000
FRAME = 320  # 20 ms (NoiseGate.FRAME)
MODEL_ENV = "VOICE_SOPHON_SPEAKER_MODEL"
FIRST_S = 0.5  # first look: a clear match (SURE) passes this early (barge-in)
DECIDE_S = 0.8  # the verdict if the first look was not clear
CHECK_S = 0.8  # a decided segment is checked again every this much voice
MIN_S = 0.25  # less voice than this: the level test decides
YOUNG_MIN_S = 0.15  # a first speech with less real voice (a breath, a click) is no reference at all
ENROLL_MIN_S = 0.6  # the reference needs this much voice (a short request: "turn on the aircon" ~0.9 s)
ENROLL_MAX_S = 4.0
OTHER_HOLD_S = 10.0  # someone else spoke this recently (and the waker not since): fragments are theirs, no soft bar
GRAY = 0.1  # a short segment (under DECIDE_S) this close under the threshold: the level test decides
ADD_WINDOW_S = 5.0  # after a wake inside the conversation (not over a reply): a near new voice is enrolled
THRESHOLD = 0.35  # cosine against an enrolled voice: theirs
# A soft segment (SOFT_DB or more under the waker's level) embeds worse in
# a noisy room (the waker 10 dB softer in a 0.01 rms room: 0.35): it needs
# less. Someone else at the waker's level (the case no level rule catches)
# still faces THRESHOLD.
SOFT_DB = 6.0
SOFT_THRESHOLD = 0.25
SURE = 0.42  # first look: passes at once over this (bench: others <= 0.32 at 0.5 s); refines the reference
SWITCH_LOW = 0.2  # a passing segment is cut at a check under this (someone else went on)
SLOW_MS = 150.0
FLOOR = 0.003  # what goes up in place of someone else's speech (rms; the noise gate's target)

_model = None
_model_err: Optional[str] = None
# One worker for every embedding: a hung model call can't pile up threads,
# and calls into the one extractor never overlap; while it is busy, a
# verdict fails open (forwarded).
_worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix="speaker")
_busy = [False]


class Embedder:
    """sherpa-onnx's speaker embedding extractor."""

    def __init__(self, path: str, threads: int = 1):
        import sherpa_onnx  # noqa: PLC0415  (only where the model is used)
        self.ex = sherpa_onnx.SpeakerEmbeddingExtractor(
            sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=path, num_threads=threads))
        self(np.zeros(SR, np.float32))  # warm up: the first call allocates (~0.2 s)

    def __call__(self, x: np.ndarray) -> np.ndarray:
        s = self.ex.create_stream()
        s.accept_waveform(SR, np.asarray(x, dtype=np.float32))
        s.input_finished()
        v = np.asarray(self.ex.compute(s), dtype=np.float32)
        return v / (float(np.linalg.norm(v)) + 1e-9)


def load_model(path: Optional[str] = None):
    """The process-wide embedder, loaded once; None (logged) if unavailable:
    then every voice is forwarded."""
    global _model, _model_err
    if _model is not None or _model_err is not None:
        return _model
    path = path or os.environ.get(MODEL_ENV, "")
    try:
        if not path or not os.path.exists(path):
            raise FileNotFoundError(path or f"${MODEL_ENV} unset")
        _model = Embedder(path)
        log.info("speaker model %s loaded", os.path.basename(path))
    except Exception as e:  # noqa: BLE001
        _model_err = repr(e)[:200]
        log.warning("speaker model unavailable, every voice is forwarded: %s", _model_err)
    return _model


class SpeakerGate:
    """One per conversation. process(): 20 ms frames (float32 in sample
    units, after the noise gate) with the noise gate's speech flag and the
    caller's meta; returns the frames that leave, in order and one for one,
    each (samples, meta, replaced)."""

    def __init__(self, embed: Optional[Callable[[np.ndarray], np.ndarray]], *, threshold: float = THRESHOLD,
                 slow_ms: float = SLOW_MS, floor: float = FLOOR, near: Optional[Callable[[float], bool]] = None,
                 waker_db: Optional[Callable[[], Optional[float]]] = None,
                 room: Optional[Callable[[], float]] = None, peer: str = ""):
        self.embed = embed
        self.threshold, self.slow_ms, self.floor = threshold, slow_ms, floor
        self.near = near  # dBFS -> True if that level is the waker's (segments too short to judge by voice)
        self.waker_db = waker_db  # the waker's level (dBFS), if known
        self.room = room  # the room's floor at the mic (rms, full scale 1), if known
        self.peer = peer
        self.refs: list[np.ndarray] = []  # enrolled voices (the waker; more after later wakes)
        self.pools: list[list[np.ndarray]] = []  # each voice's enrolled frames
        self.adding_until = 0.0
        self.new_voice = 0
        self.young: Optional[np.ndarray] = None  # the first voice's embedding while it has < ENROLL_MIN_S
        self.fails = 0
        self.off = embed is None
        self.last_ms = 0.0
        self.other_at = -1e9  # when someone else's speech was last kept out
        self.waker_at = -1e9  # when the waker's voice last passed a verdict
        self.rng = np.random.default_rng()
        self.stats = {"segments": 0, "blocked_segments": 0, "passed": 0, "replaced": 0}
        self.reset_segment()

    def reset_segment(self) -> None:
        self.state = "idle"  # idle | enroll | pending | pass | block
        self.hold: list[tuple] = []  # (frame, meta) waiting for the verdict
        self.voice: list[np.ndarray] = []  # voiced frames since the last verdict
        self.seg_rms: list[float] = []
        self.next_check = FIRST_S
        self.match = -1
        self.add = False  # a voice right after a wake inside the conversation: enrolled if near

    def wake(self) -> None:
        """A wake inside the conversation: the next voice may be another person."""
        self.adding_until = time.monotonic() + ADD_WINDOW_S

    async def _embed(self, x: np.ndarray, timeout: float) -> Optional[np.ndarray]:
        t = time.monotonic()
        try:
            if _busy[0]:
                raise TimeoutError("the model is still busy with an earlier call")
            _busy[0] = True
            embed = self.embed

            def call():
                try:
                    return embed(x)  # type: ignore[misc]
                finally:
                    _busy[0] = False  # in the worker: also when the caller gave up waiting
            fut = asyncio.get_running_loop().run_in_executor(_worker, call)
            v = await asyncio.wait_for(asyncio.shield(fut), timeout)
        except Exception as e:  # noqa: BLE001  (slow or broken: forwarded)
            self.fails += 1
            log.warning("%s speaker check failed (%s): forwarded", self.peer,
                        "slower than %.0f ms" % (timeout * 1000) if isinstance(e, asyncio.TimeoutError)
                        else repr(e)[:120])
            if self.fails >= 3:
                self.off = True
                log.warning("%s speaker gate off for this conversation (%d failed checks)", self.peer, self.fails)
            return None
        self.fails = 0
        self.last_ms = (time.monotonic() - t) * 1000
        return v

    def _voiced_s(self, frames: list[np.ndarray]) -> float:
        """Seconds of real voice in frames the noise gate passed as speech
        (its 300 ms hang marks room as speech too): within 12 dB of their
        loud part and 3.5 dB over the room's floor; none if their loud part
        is under 10 dB over it."""
        if not frames:
            return 0.0
        r = np.array([float(np.sqrt(np.mean(f * f))) for f in frames])
        floor = (self.room() if self.room is not None else 0.0) * 32768
        p90 = float(np.percentile(r, 90))
        if p90 < 3.0 * floor:
            return 0.0  # the whole stretch is the room (a breath in an aircon room): no voice
        return float((r >= max(p90 / 4, 1.5 * floor)).sum()) * FRAME / SR

    async def _learn(self, k: int, frames: list[np.ndarray], min_s: float = ENROLL_MIN_S) -> None:
        """Add voiced frames to voice k's pool (k = len(refs): a new voice) and
        re-embed it once there is min_s of voice."""
        if k == len(self.pools):
            self.pools.append([])
        pool = self.pools[k]
        room = int(ENROLL_MAX_S * SR / FRAME) - len(pool)
        if room <= 0 or not frames:
            return
        pool += frames[:room]
        if self._voiced_s(pool) < min_s or self.off:  # real voice, not the noise gate's hang
            return
        v = await self._embed(np.concatenate(pool) / 32768, self.slow_ms / 1000)
        if v is None:
            return
        new = k == len(self.refs)
        if new:
            self.refs.append(v)
        else:
            self.refs[k] = v
        log.info("%s speaker %s from %.1f s of voice (%d voice(s) in this conversation)", self.peer,
                 "enrolled" if new else "reference refined", len(pool) * FRAME / SR, len(self.refs))

    def _others_around(self) -> bool:
        """Someone else spoke within OTHER_HOLD_S and the waker not since."""
        return self.other_at > self.waker_at and time.monotonic() - self.other_at < OTHER_HOLD_S

    def _filler(self, n: int) -> np.ndarray:
        return self.rng.normal(0, self.floor * 32768, n).astype(np.float32)

    async def _verdict(self, final: bool) -> Optional[bool]:
        """True: an enrolled voice; False: someone else; None: not yet."""
        secs = len(self.voice) * FRAME / SR
        if secs < MIN_S:
            if self.state != "pending":
                return self.state != "block"  # a tail: as decided
            if not final:
                return None
            if self._others_around():
                log.info("%s speaker: too short to judge (%.2f s), right after someone else: not forwarded",
                         self.peer, secs)
                return False
            if self.near is not None and self.seg_rms:
                lv = 20 * float(np.log10(max(float(np.percentile(self.seg_rms, 90)) / 32768, 1e-6)))
                ok = bool(self.near(lv))
                log.info("%s speaker: too short to judge by voice (%.2f s), by level %.0f dBFS: %s", self.peer,
                         secs, lv, "passed" if ok else "not forwarded")
                return ok
            return True
        if self.off or not self.pools:
            return True  # nothing enrolled yet (only over a reply so far): forwarded
        if self.add:
            # right after a wake inside the conversation: another person
            # taking over, if at the waker's level (near field); learned
            self.add = False
            lv = 20 * float(np.log10(max(float(np.percentile(self.seg_rms, 90)) / 32768, 1e-6)))
            if self.near is None or self.near(lv):
                k = len(self.refs)
                await self._learn(k, self.voice, min_s=MIN_S)
                log.info("%s speaker: a new voice after the wake, %.0f dBFS: %s", self.peer, lv,
                         "enrolled" if len(self.refs) > k else "forwarded (enrollment failed)")
                return True
        refs = self.refs
        if not refs:
            # the first speech was short (under ENROLL_MIN_S): compare with
            # what there is of it (a weaker reference: the soft bar), and
            # learn on a match; never pooled by level alone. Under MIN_S of
            # it (a breath, a click, "uh"): no reference at all; this
            # segment starts the enrollment afresh (forwarded, learned)
            if self._voiced_s(self.pools[0]) < YOUNG_MIN_S:
                self.pools[0] = []
                self.young = None
                if not self.playing:  # never learned from a reply's echo
                    await self._learn(0, self.voice)
                return True
            if self.young is None:
                self.young = await self._embed(np.concatenate(self.pools[0]) / 32768, self.slow_ms / 1000)
            if self.young is None:
                return True  # fail open
            refs = [self.young]
        v = await self._embed(np.concatenate(self.voice) / 32768, self.slow_ms / 1000)
        if v is None:
            return True  # fail open
        scores = [float(v @ r) for r in refs]
        s = max(scores)
        self.match = -1  # only this check's clear match is learned
        if not self.refs:
            # a reference from under ENROLL_MIN_S of voice is too weak to
            # block on (the waker's own next request scored 0.12-0.25
            # against 0.2-0.45 s of it): forwarded, never blocked (towards
            # the waker), and only a clear match (>= threshold) is learned
            if s >= self.threshold:
                self.match = 0
            log.info("%s speaker: %.2f against a short first utterance (%.1f s of voice, %s): forwarded%s",
                     self.peer, s, secs, self.state, ", learned" if self.match == 0 else "")
            return True
        if self.state == "pending" and not final and secs < DECIDE_S and s < SURE:
            self.next_check = DECIDE_S
            return None  # not clear yet: listen on
        if self.state == "pass":
            ok = s >= SWITCH_LOW  # cut on a clear miss only (a wrong cut costs one window: re-checked)
        else:
            lv = 20 * float(np.log10(max(float(np.percentile(self.seg_rms, 90)) / 32768, 1e-6)))
            ref = self.waker_db() if self.waker_db is not None else None
            soft = (ref is not None and lv < ref - SOFT_DB) or not self.refs
            # the soft bar only while nobody else is talking, and never to
            # release a segment already judged someone else's
            bar = SOFT_THRESHOLD if soft and self.state == "pending" and not self._others_around() else self.threshold
            ok = s >= bar
            if not ok and final and secs < DECIDE_S and s >= bar - GRAY and self.near is not None \
                    and not self._others_around():
                ok = bool(self.near(lv))  # a short utterance scores lower: near the bar, its level decides
        if ok and (s >= SURE or not self.refs and s >= self.threshold):
            self.match = scores.index(s)
        if not ok:
            self.other_at = time.monotonic()
        elif s >= self.threshold:
            self.waker_at = time.monotonic()
        log.info("%s speaker: %s (%.2f over %.1f s of voice, %s, %.0f ms)", self.peer,
                 "the waker" if ok else "someone else, not forwarded", s, secs, self.state, self.last_ms)
        return ok

    def _release(self, ok: bool) -> list[tuple]:
        """The held frames (their floor already went up): the waker's go up
        now, ahead of real time (Sophon hears the whole utterance); someone
        else's are dropped."""
        out = [(f, meta, False) for f, meta in self.hold] if ok else []
        self.stats["passed" if ok else "replaced"] += len(self.hold)
        self.hold = []
        return out

    playing = False  # a reply plays (process()): nothing is learned

    async def process(self, frames: list[tuple], playing: bool = False) -> list[tuple]:
        """frames: (samples, speech, meta); playing: a reply plays (no
        enrollment then: the mic holds its echo). Out: (samples, meta,
        replaced) in stream order: in real time (a held frame's place gets
        the floor, replaced=True), plus a passed segment's held frames."""
        out: list[tuple] = []
        self.playing = playing
        for f, speech, meta in frames:
            if self.state == "idle":
                if not speech:
                    out.append((f, meta, False))
                    continue
                self.stats["segments"] += 1
                adding = time.monotonic() < self.adding_until and not playing
                if self.off or (not self.pools and playing):
                    self.state = "pass"  # no model, or nobody enrolled yet (not from echo): forwarded
                elif not self.pools:
                    # the conversation's first speech: the waker, by
                    # definition; forwarded and learned
                    self.state = "enroll"
                    self.new_voice = 0
                else:
                    self.state = "pending"
                    if adding:  # judged at the verdict: near = another person, enrolled
                        self.add, self.adding_until, self.next_check = True, 0.0, DECIDE_S
            if speech:
                self.voice.append(f)
                self.seg_rms.append(float(np.sqrt(np.mean(f * f))))
            ended = not speech  # the noise gate's hang already spans the gaps between words
            if self.state == "enroll":
                out.append((f, meta, False))
                self.stats["passed"] += 1
                if ended or len(self.voice) * FRAME >= ENROLL_MIN_S * SR:
                    await self._learn(self.new_voice, self.voice)
                    self.voice = []
                    if not ended and self.new_voice < len(self.refs):
                        # enrolled: the rest of the segment is checked like any
                        # other (someone else talking on right after the
                        # waker without a pause is not enrolled with them)
                        self.state, self.next_check = "pass", CHECK_S
                        continue
                if ended:
                    # a first speech shorter than ENROLL_MIN_S: what follows
                    # is compared with it (_verdict) before it is learned
                    self.young = None
                    self.reset_segment()
                continue
            if self.state == "pass":
                out.append((f, meta, False))
                self.stats["passed"] += 1
            else:  # pending / block: the floor now, the frame waits for the verdict
                out.append((self._filler(f.size), meta, True))
                self.hold.append((f, meta))
            secs = len(self.voice) * FRAME / SR
            # a passing segment is re-checked on whole CHECK_S windows only:
            # a short tail scores low on anyone (it already went up anyway)
            if (ended and self.state != "pass") or secs >= self.next_check:
                ok = await self._verdict(final=ended)
                if ok is not None:
                    prev, self.state = self.state, ("pass" if ok else "block")
                    if prev == "pending" and not ok:
                        self.stats["blocked_segments"] += 1
                    elif prev in ("pass", "block") and prev != self.state:
                        log.info("%s speaker changed within a segment: now %s", self.peer,
                                 "the waker" if ok else "someone else")
                    if ok and self.match >= 0 and not playing:
                        await self._learn(self.match if self.refs else 0, self.voice)
                        self.young = None
                    out += self._release(ok)
                    self.voice = []
                    self.next_check = CHECK_S
            if ended:
                out += self._release(self.state != "block")
                self.reset_segment()
        return out
