"""The speaker gate (./speaker.py) with the real model (CAM++ via
sherpa-onnx, $VOICE_SOPHON_SPEAKER_MODEL; skipped without it) on recorded
voices with a room under them: the waker's other utterance passes, other
voices (German, Thai) do not, within the latency budget.
testdata: en-question.wav + en-waker-2.wav = one TTS voice (the waker),
de-other.wav (another German voice), th-question.wav (a Thai voice).
Run: VOICE_SOPHON_SPEAKER_MODEL=<onnx> python -m pytest test_speaker.py"""

import asyncio
import os
import time
import wave

import numpy as np
import pytest

import simclock
import speaker as s

MODEL = os.environ.get(s.MODEL_ENV, "")
pytestmark = pytest.mark.skipif(not os.path.exists(MODEL), reason="no speaker model")
HERE = os.path.dirname(os.path.abspath(__file__))
RNG = np.random.default_rng(5)


def load(name: str, level: float = 0.125, room: float = 0.01) -> np.ndarray:
    """A testdata WAV at p90 `level` (frames of 20 ms) with a room under it, sample units."""
    w = wave.open(os.path.join(HERE, "testdata", name))
    x = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32) / 32768
    fr = np.sqrt((x[: x.size // 320 * 320].reshape(-1, 320) ** 2).mean(1))
    x = x * (level / np.percentile(fr[fr > fr.max() * 0.05], 90))
    return (x + RNG.normal(0, room, x.size)).astype(np.float32) * 32768


def frames(x: np.ndarray):
    """(frame, speech, meta): speech = over the room, held 300 ms (the
    noise gate's verdict with its hang, roughly)."""
    out, hang = [], 0
    for i in range(0, x.size // 320 * 320, 320):
        f = x[i:i + 320]
        hang = 15 if float(np.sqrt(np.mean(f * f))) / 32768 > 0.03 else hang - 1
        out.append((f, hang > 0, i))
    return out


def run(gate, x, playing=False, wake=False):
    async def go():
        out = []
        if wake:
            gate.wake()
        for k in range(0, len(fr := frames(x)), 2):
            await asyncio.sleep(0.04)
            out += await gate.process(fr[k:k + 2], playing)
        for _ in range(20):  # the room after it: the segment ends
            out += await gate.process([(RNG.normal(0, 0.003 * 32768, 320).astype(np.float32), False, -1)])
            await asyncio.sleep(0.02)
        return out
    return simclock.run(go())


def passed(out) -> float:
    """Seconds of speech frames (meta >= 0) that went up as themselves."""
    return sum(1 for f, meta, rep in out if meta >= 0 and not rep and float(np.sqrt(np.mean(f * f))) / 32768 > 0.03) * 0.02


def voiced(x: np.ndarray) -> float:
    return sum(1 for f, _, _ in frames(x) if float(np.sqrt(np.mean(f * f))) / 32768 > 0.03) * 0.02


def enrolled_gate():
    g = s.SpeakerGate(s.Embedder(MODEL), waker_db=lambda: -18.0)  # load()'s level 0.125
    run(g, load("en-question.wav"))
    assert len(g.refs) == 1
    return g


def test_the_waker_passes_others_do_not():
    for name, level, theirs in (("en-waker-2.wav", 0.125, True), ("en-waker-2.wav", 0.04, True),
                                ("de-other.wav", 0.125, False), ("de-other.wav", 0.25, False),
                                ("th-question.wav", 0.125, False)):
        g = enrolled_gate()
        x = load(name, level)
        n, got = voiced(x), passed(run(g, x))
        if theirs:
            assert got >= 0.95 * n, (name, level, got, n)
        else:
            assert got <= 0.05 * n, (name, level, got, n)


def test_the_verdict_fits_the_latency_budget():
    g = enrolled_gate()
    x = load("de-other.wav")[: 16000 * 3] / 32768
    g.embed(x)
    took = []
    for _ in range(5):
        t = time.thread_time()  # its own CPU time, and the best one: what else the host does is not the model's
        g.embed(x)
        took.append(time.thread_time() - t)
    assert 0.001 < min(took) < s.SLOW_MS / 1000 / 2


def test_no_enrollment_from_a_reply_and_none_before_it():
    g = s.SpeakerGate(s.Embedder(MODEL))
    out = run(g, load("de-other.wav"), playing=True)  # echo or anyone while a reply plays: passes, not learned
    assert not g.refs and passed(out) > 1.0


def test_a_short_first_request_does_not_enroll_whoever_talks_next():
    """The waker's first speech is short (under ENROLL_MIN_S of voice, "lights
    off"): too weak a reference to block on, so the next speech is forwarded
    (towards the waker), but someone else is not learned as the waker; the
    waker going on is, and from then on the other voice is kept out."""
    g = s.SpeakerGate(s.Embedder(MODEL), waker_db=lambda: -18.0, near=lambda lv: True)
    q = load("en-question.wav")
    on = next(i for i, (_, sp, _) in enumerate(frames(q)) if sp) * 320
    run(g, q[on:on + int(0.45 * 16000)])  # 0.45 s of voice
    assert g.pools and not g.refs  # too short for a reference
    x = load("de-other.wav")
    run(g, x)
    assert not g.refs  # someone else: not learned
    y = load("en-question.wav")
    assert passed(run(g, y)) >= 0.9 * voiced(y) and g.refs  # the waker: learned
    assert passed(run(g, load("de-other.wav"))) <= 0.05 * voiced(x)  # now kept out


def test_a_wake_inside_the_conversation_enrolls_a_near_second_voice():
    g = enrolled_gate()
    g.near = lambda lv: lv >= -30.0
    x = load("de-other.wav")
    assert passed(run(g, x)) <= 0.05 * voiced(x)  # a stranger
    # the second person says the wake word
    assert passed(run(g, x, wake=True)) >= 0.9 * voiced(x) and len(g.refs) == 2
    assert passed(run(g, load("de-other.wav"))) >= 0.9 * voiced(x)  # and is theirs from now on


@pytest.mark.parametrize("room", [0.01, 0.03])
def test_a_breath_first_does_not_become_the_reference(room):
    """A first segment with almost no voice (a breath, "uh"; the noise
    gate's 300 ms hang after it, in a loud room too): the waker's real
    request after it is forwarded and becomes the reference."""
    g = s.SpeakerGate(s.Embedder(MODEL), waker_db=lambda: -18.0, near=lambda lv: True, room=lambda: room)
    q = load("en-question.wav")
    on = next(i for i, (_, sp, _) in enumerate(frames(q)) if sp) * 320
    breath = q[on:on + int(0.1 * 16000)] * 0.3  # a breath: quiet
    hang = RNG.normal(0, room * 32768, int(0.3 * 16000)).astype(np.float32)  # the noise gate's hang: still "speech"

    async def first():
        fr = [(f, True, -1) for f, _, _ in frames(np.concatenate([breath, hang]))]
        await g.process(fr)
        await g.process([(RNG.normal(0, 0.003 * 32768, 320).astype(np.float32), False, -1)])
    simclock.run(first())
    assert g.pools and len(g.pools[0]) * 320 >= 0.35 * 16000  # the hang is in the pool ...
    y = load("en-waker-2.wav")
    assert passed(run(g, y)) >= 0.9 * voiced(y)  # ... yet not taken as the waker's voice


def test_someone_else_going_on_is_not_learned_into_the_waker():
    """Other voices passing inside a segment the waker started are never
    added to the reference (only a check's own clear match is learned)."""
    g = enrolled_gate()
    before = [len(p) for p in g.pools]
    both = np.concatenate([load("en-waker-2.wav"), load("de-other.wav")])
    run(g, both)
    assert len(g.pools[0]) - before[0] <= int(0.9 * 16000 / 320)  # at most the waker's own part
