"""va_client shim: a Home Assistant Voice PE running the va_client firmware
(TristanBrotherton/voicepe-realtime-firmware, esphome/components/va_client)
holds a continuous conversation with Sophon through the bridge's session
rules (./bridge.py).

The device protocol (that repo's va_client.cpp):
  device -> us: binary = mic PCM16 mono 16 kHz in 16 ms frames, whenever
    its mic gate is open: from the wake, through replies if the firmware
    has `barge_in: true`, and in the follow-up window after each reply;
    text = {"type":"start"} once per connection, {"type":"wake",...} on
    every wake word, {"type":"interrupt","reason":...} (stop word, button,
    its 12 s no-speech watchdog after a wake, "residual" = a wake over a
    reply, followed by that wake), {"type":"flush"} (its follow-up window
    expired without speech), {"type":"turn_metrics",...} (logged).
  us -> device: {"type":"hello","follow_up_ms":N}: after every reply the
    device waits for its speaker to drain (+ 1.5 s), then keeps its mic
    open for N ms with the LED ring on "listening" (the conversation goes
    on without a wake word); phases {"type":"phase","value":
    "listening|thinking|replying|idle"} drive the LED ring and the mic
    gate; "listening" while reply audio is still queued flushes it (the
    firmware's barge-in cut-over); "idle" with "followup":false ends the
    conversation on the device (no window). Binary = reply PCM16 mono
    24 kHz, at most 4800 bytes per frame. No utt_* framing (legacy).
  The firmware finds every key by SUBSTRING ('"value":"replying"', no
  space), so everything we send is compact JSON (compact() below).

The conversation: a wake opens ONE Sophon session (OpenAI Realtime
protocol, the bridge's forced instructions and its one tool ask_hermes)
that stays open across turns, so follow-ups ("and tomorrow?") keep their
context. Sophon's speech detector does the turn-taking.

Whom it talks to (2026-12-12 18:23-18:30: Sophon answered people talking
Thai in the room for 7 minutes, and that kept the conversation open): the
person who woke the device. Near field: the first utterance after the
wake sets their level at the mic (`addressee:` log line; a median of
their recent utterances after that); speech more than nearDb under it is
room talk: no turn (no "listening", the device's window runs on),
whatever Sophon says on it is cancelled and never played, a tool call for
it is not run (NOT_FOR_US goes up instead). Relative only, no absolute
level: a soft voice that woke the device is followed at its own level,
and follow-ups up to nearDb softer are theirs. Language: a reply or
ask_hermes task in another script than the conversation's first answer
(Thai in an English/German conversation) answers overheard speech unless
the utterance was within SWITCH_DB of the waker: dropped the same way.
CONVERSATION_NOTE tells Sophon the same (answer only the person who
started, say nothing to others, keep their language).
Voice (2026-12-15 14:42/14:53: people talking next to the device reached
it at Dave's level, the AGC lifts them; their talk kept Sophon's turn
open, Dave's request went unanswered, or became an ask_hermes task):
only the waker's VOICE goes to Sophon (speaker.py SpeakerGate in
forward(), after the noise gate): a speaker embedding enrolled per
conversation from the waker's first speech; anyone else's speech is
replaced by the room floor before Sophon hears it, so it starts no turn
and no ask_hermes. Fails open (no model, slow, errors: forwarded).

It ends when
  - nobody speaks TO it for conversationIdle after the last answer has
    played or after the user last spoke to it, answered or not (the
    follow-up window, "quiet"): speech for us holds and restarts that clock,
    room talk never does; the device's own window
    (follow_up_ms, flush) ends it the same way;
  - the user says goodbye: Sophon is told (CONVERSATION_NOTE) to answer
    with a short goodbye, matched in its short reply (REPLY_BYE_RE: only
    the words it is told to say) or in a short user transcript, if Sophon
    sends them (USER_BYE_RE); after that reply the device gets idle with
    "followup":false;
  - the stop word / button (interrupt), the device's no-speech watchdog.
    A stop word within stopAfterBarge of our barge-in (or while Sophon
    still waits for that speech) belongs to the barge-in ("stop, what time
    is it?"): that question is answered, then the conversation ends;
  - one utterance runs longer than LISTEN_MAX (constant noise keeps the
    speech detector "in speech": the room is not streamed for long),
    EMPTY_TURNS_MAX turns in a row get no answer, CONV_MAX in total;
  - Sophon fails: an audible error ("error" with "audible":true, the
    firmware plays its error sound) if a turn was waiting for an answer.

Echo and interruptions (echoMode 1, the default; 2026-12-14 Dave: "give
everything to sophon and filter out sophon's own voice properly"): the
mic goes to Sophon all the time, also while the device plays a reply.
The XMOS AEC leaves a tenth or more of the speaker in the mic (live p95
0.035-0.45 rms, as loud as the user at times), enough for Sophon to take
its own voice for the user and stop; aec.EchoRemover takes it out against
the reply audio we sent (laid out on the playback schedule, play_pcm),
by spectral suppression that needs no exact delay (the device's queue
and the network move it). Sophon's own turn-taking decides whether the
user talks over it: its speech_started while a reply plays cuts the reply
(begin_speech: cancel + "listening", which flushes the device's queue).
While a reply plays the gate also keeps speech far under the waker (TV,
people across the room: nearDb) away from Sophon, so room talk over a
reply (or its lead-in) no longer reaches it at all. Bench:
tools/voice-bench/aec_bench.py. echoMode 0: the old way, the fallback:
the mic is NOT forwarded during playback and a local detector looks for
the user talking over the reply (detect_barge): bargeMs voiced above
max(bargeRms, bargeK x the echo reference), the reference being the
higher of the mic's envelope over the last bargeEnvMs and the bargePct
percentile of the echo heard so far; the first bargeOnsetIgnore of each
stretch of playback is never a barge-in. One log line per stretch reports
the echo (median, p95, peak; with the remover: frames removed / passed).
On a local barge-in the response is cancelled, the device gets
"listening" (its TTS queue is flushed) and the mic audio (with PREROLL_MS
before the onset) goes to Sophon again; if Sophon hears no speech within
bargeWait, the turn is over. The parameters (TUNABLE) can be overridden
at run time in
TUNING_FILE, read at each conversation start (no deploy to calibrate). A user transcript (if Sophon sends them) that
repeats what Sophon just said is taken as echo: the response it triggers is
cancelled. Speech before a turn's reply is over (the lead-in, the wait for
ask_hermes, the answer) starts a new turn: the open response is cancelled
and a pending ask_hermes result goes up as STALE_RESULT.

Mic audio goes up at 16 kHz (no resampling) in whole 20 ms frames (the
Live gateway's speech detector reads only whole 20 ms frames), after
PRIME_MS of silence at the session's start (its noise floor), through
NoiseGate (a speech model decides what passes): Sophon's engine takes the turn with its own energy detector
(threshold max(0.01, 4 x a noise estimate learned only between
utterances, and pulled to zero by the Live gateway's silence feed while
we hold the mic during replies); a room above 0.01 rms (the XMOS AGC
channel, an aircon) never ended an utterance there, so Sophon never
answered; nor did a non-stationary room (an aircon) through a level gate.
The gate brings everything that is not speech down to gateTarget;
then the speaker gate keeps out speech that is not the waker's.
Each turn logs Sophon's events and the mic floor. The session
opens in a task of its own, bounded by CONNECT_TIMEOUT (the ssh forward
accepts even when the guest is gone): interrupts and wakes are handled
meanwhile, mic audio is held until it is open. Limits: 64 KiB per device
message, MAX_CONNS connections and WAKES_PER_MIN wakes per source address.
"""

from __future__ import annotations

import asyncio
import base64
import json
import logging
import re
import time
from collections import deque
from typing import Optional

import numpy as np
from aiohttp import ClientSession, ClientTimeout, UnixConnector, WSMsgType, web

try:  # the echo remover (./aec.py)
    import aec
except ImportError:  # pragma: no cover  (echoMode then falls back to the local detector)
    aec = None  # type: ignore
import speaker  # who is talking (./speaker.py): only the waker's speech goes to Sophon

log = logging.getLogger("voice-sophon.device")

IN_RATE = 16000
OUT_RATE = 24000
FRAME = 4800  # the device's largest binary frame
UP_CHUNK = 1280  # 40 ms of 16 kHz PCM16: whole 20 ms frames for Sophon's speech detector
# After a response.done with nothing else open, the reply is over after
# this long (another response or a tool call within it keeps it open).
IDLE_GRACE = 1.5
# ... unless that response was only the lead-in Sophon speaks before a tool
# call: its ask_hermes call (or the answer) follows. Wait this long for it.
LEADIN_WAIT = 8.0
# Speech ended / a tool result went up and no answer has started after
# this long: the turn is over without one (the LED must not hang).
ANSWER_WAIT = 15.0
PRIME_MS = 500  # silence ahead of the session's mic audio (the detector's noise floor)
CONNECT_TIMEOUT = 5.0  # opening the session; well below the firmware's 12 s watchdog
LISTEN_MAX = 25.0  # one utterance (speech started .. stopped) at most
# The follow-up window: no speech for us this long after a reply has played
# ends the conversation. 2026-12-12 18:24:07 Dave's slowest follow-up came
# 7.5 s after the window opened.
CONV_IDLE = 10.0
CONV_MAX = 600.0  # a conversation ends after this long whatever happens
# Near field (who the conversation is with): the person who woke the device
# stands close to it; an utterance whose level (p90 at the mic, before the
# gate) is more than NEAR_DB under the waker's is room talk, not a turn.
# Just above the soft-speech range Dave needs (follow-ups up to 15 dB softer
# than his first utterance are his). 2026-12-12 18:23-18:30: Dave -8..-23
# dBFS (first utterance -11), the room's Thai talk -24..-30: this level
# alone catches the farther half; Sophon answering in another language
# (SWITCH_DB) and the follow-up window catch the rest.
NEAR_DB = 16.0
# A reply (or ask_hermes task) in another script than the conversation's
# answers overheard speech, unless the utterance was this close to the
# waker's level (the user switching language themselves).
SWITCH_DB = 6.0
HOLD_MAX_S = 1.5  # such a reply's audio is held at most this long waiting for its transcript
EMPTY_TURNS_MAX = 3  # turns in a row without an answer (noise) end the conversation
PLAY_LATENCY = 0.3  # the device's prebuffer before the first reply sample plays
ECHO_TAIL = 0.6  # after the estimated playback end the mic still carries the speaker's tail
# Barge-in detector (detect_barge). Its parameters can be changed at run
# time in TUNING_FILE (read at each conversation start), so they can be
# calibrated on the live device without a deploy.
BARGE_ONSET_IGNORE = 0.8  # no detection this early in a stretch of playback (AEC not converged)
BARGE_MS = 250.0  # voiced this long (within 1.6 x it) over the threshold -> barge-in
BARGE_RMS = 0.03  # threshold at least this loud (full scale 1.0)
BARGE_K = 2.0  # ... and this many times the echo reference
BARGE_ENV_MS = 300.0  # the echo reference: the mic's envelope (max) over this long before the onset ...
BARGE_PCT = 95.0  # ... or this percentile of the conversation's echo frames, whichever is higher
ECHO_HIST_S = 10.0  # echo frames kept for that percentile (per conversation)
BARGE_WAIT = 4.0  # a barge-in Sophon hears no speech after: the turn is over (no stuck listening)
STOP_AFTER_BARGE = 1.5  # the firmware's stop word this soon after a barge-in belongs to it
PREROLL_MS = 600  # mic audio before the barge-in onset that goes to Sophon too
ECHO_GUARD_S = 3.0  # after an echo transcript, responses starting this soon are cancelled
MAX_MSG = 64 * 1024  # the device's largest message: a trigger_audio snippet, ~6 KiB
MAX_CONNS = 2  # connections per source address (a reconnect overlapping the old one)
WAKES_PER_MIN = 20  # per source address; more are ignored
# Noise gate (NoiseGate) on the mic audio that goes to Sophon.
GATE_P = 0.3  # Silero's speech probability that opens the gate (calibrated: tools/voice-bench/gate_bench.py)
GATE_TARGET = 0.003  # what is not speech goes up at this rms at most (Sophon's engine floor is 0.01)
GATE_HANG_MS = 300.0  # the gate stays open this long after the last speech window (word tails)
TUNING_FILE = "/var/lib/voice-sophon/tuning.json"
LEADIN_RE = re.compile(r"^\W*((let me (check|see|look)|one moment|hold on|just a (moment|sec)|我查一下|让我)\W*\w{0,12}"
                       # the gateway's own fillers (gi-infra: sophon-talk.patch), word for word
                       r"|ich\s+schaue\s+nach|ขอเช็กสักครู่ครับ)\W*$", re.I)
# Goodbyes. The user's (if Sophon sends user transcripts): the phrases
# CONVERSATION_NOTE lists, in a short utterance. Sophon's reply: only the
# words it is told to answer with, in a short reply (a reply that merely
# contains "that's it" or "see you at 3 pm" goes on).
USER_BYE_RE = re.compile(
    r"\b(good ?bye|bye( bye)?|that'?s (all|it)|that is (all|it)|stop listening|"
    r"tsch(ü|ue)ss?|das war'?s|das wäre es|auf wiedersehen)\b|ลาก่อน|บ๊ายบาย|(?<![\u0E00-\u0E7F])บาย|พอแล้ว|แค่นี้", re.I)
REPLY_BYE_RE = re.compile(r"\b(good ?bye|bye( bye)?|tsch(ü|ue)ss?)\b|ลาก่อน|บ๊ายบาย", re.I)
THAI_RE = re.compile(r"[\u0E00-\u0E7F]")

# Added to the bridge's instructions for the device's conversations: the
# goodbye then shows in Sophon's own reply (the Live gateway sends user
# transcripts only when it runs with an ASR model).
CONVERSATION_NOTE = """
This is a spoken conversation: the user can ask follow-up questions
without the wake word. When the user says goodbye or that they are done
(bye, that's all, tschüss, das war's, ลาก่อน, พอแล้ว), answer with a short
goodbye that contains the word "bye" (or "tschüss" in German, "ลาก่อน" in
Thai) and nothing else.
Other people may be talking in the room. Answer only what is said to you,
by the person who started this conversation. Speech that is not meant for
you (people talking to each other, a phone call, the TV) gets no answer at
all: say nothing and do not call ask_hermes. Keep to the language that
person speaks with you; never switch to another language because of
speech you overheard.
"""
# A tool result the user no longer waits for (they talked over it):
# Sophon gets this instead, so it does not answer the old question.
STALE_RESULT = "Cancelled: the user interrupted and asked something else. Say nothing about this request."
# A tool call for speech that was not meant for the device (room talk, or
# a request in another language than the conversation's): not run.
NOT_FOR_US = ("Not done: that was other people talking in the room, not the user speaking to you. "
              "Say nothing about it.")


def script_of(text: str, min_letters: int = 3) -> Optional[str]:
    """'thai' or 'latin' by the letters of `text` (None: too few letters).
    The conversation keeps the script of its first answer: a reply or
    task in the other one answers overheard speech (Sophon switched to
    Thai for people talking in the room)."""
    letters = [c for c in text or "" if c.isalpha()]
    if len(letters) < min_letters:
        return None
    thai = sum(1 for c in letters if "\u0e00" <= c <= "\u0e7f")
    return "thai" if thai * 2 > len(letters) else "latin"


LANG_HINT_RE = re.compile(r"^\(Say this to the user in ([^.)]{1,20})\.\) ")


def db(v: float) -> float:
    return 20 * float(np.log10(max(v, 1e-6)))

OPTS = {  # cfg key -> default (bridge.device_app passes them through)
    "idleGrace": IDLE_GRACE, "leadinWait": LEADIN_WAIT, "answerWait": ANSWER_WAIT,
    "connectTimeout": CONNECT_TIMEOUT, "listenMax": LISTEN_MAX, "conversationIdle": CONV_IDLE,
    "conversationMax": CONV_MAX, "playLatency": PLAY_LATENCY, "echoTail": ECHO_TAIL,
    "bargeOnsetIgnore": BARGE_ONSET_IGNORE, "bargeMs": BARGE_MS, "bargeRms": BARGE_RMS, "bargeK": BARGE_K,
    "bargeEnvMs": BARGE_ENV_MS, "bargePct": BARGE_PCT, "bargeWait": BARGE_WAIT,
    "stopAfterBarge": STOP_AFTER_BARGE,
    "gateP": GATE_P, "gateTarget": GATE_TARGET, "gateHangMs": GATE_HANG_MS,
    "followUpOpenDelay": 1.5,  # the firmware's default delay before its window opens
    "nearDb": NEAR_DB,
    "echoLate": 0.25,  # s the device may play later than scheduled (aec.EchoRemover.set_late)
    "echoMode": 1.0,  # 1: the mic goes to Sophon through the echo remover, Sophon decides barge-ins; 0: local detector
    "speakerGate": 1.0,  # 1: only the waker's voice goes to Sophon (speaker.py); 0: every voice (level rules only)
    "speakerThreshold": speaker.THRESHOLD,  # cosine to the waker's voice that counts as theirs
}
# What TUNING_FILE may override (numbers only; the rest is fixed per deploy).
TUNABLE = ("playLatency", "echoTail", "bargeOnsetIgnore", "bargeMs", "bargeRms", "bargeK", "bargeEnvMs",
           "bargePct", "bargeWait", "stopAfterBarge", "gateP", "gateTarget", "gateHangMs", "nearDb", "echoMode", "echoLate",
           "speakerGate", "speakerThreshold")


# A turn's state (new_turn): what restore_waiting_turn brings back.
TURN_STATE = ("n_turn", "open_calls", "awaiting_answer", "open_resp", "replying", "resp_text", "resp_audio",
              "answered", "answer_resp", "resp_t_audio", "tool_called", "engine_error", "n_resp", "audio_out", "t",
              "ev_counts", "turn_ms", "speech_start_ms", "room_since_turn")


def compact(ev: dict) -> str:
    """The device parses by substring: no spaces after ':' and ','."""
    return json.dumps(ev, separators=(",", ":"), ensure_ascii=False)


def phase(value: str, **kw) -> str:
    return compact({"type": "phase", "value": value, **kw})


def is_leadin(text: str) -> bool:
    return bool(LEADIN_RE.match((text or "").strip()))


def _short(t: str, words: int) -> bool:
    """At most `words` words; Thai (no spaces) at most 40 characters."""
    return len(t) <= 40 if THAI_RE.search(t) else len(t.split()) <= words


def is_user_goodbye(text: str) -> bool:
    t = (text or "").strip()
    return bool(t) and _short(t, 8) and bool(USER_BYE_RE.search(t))


def is_reply_goodbye(text: str) -> bool:
    """Sophon's goodbye: CONVERSATION_NOTE tells it to answer with a short
    goodbye containing exactly these words."""
    t = (text or "").strip()
    return bool(t) and _short(t, 6) and bool(REPLY_BYE_RE.search(t))


def read_tuning(path: str, keys: tuple = TUNABLE) -> dict:
    """TUNING_FILE's numeric keys out of `keys`; {} if it is missing or broken."""
    try:
        with open(path) as f:
            raw = json.load(f)
    except FileNotFoundError:
        return {}
    except (OSError, ValueError) as e:
        log.warning("tuning file %s ignored: %s", path, e)
        return {}
    if not isinstance(raw, dict):
        log.warning("tuning file %s ignored: not an object", path)
        return {}
    out = {k: float(v) for k, v in raw.items()
           if k in keys and isinstance(v, (int, float)) and not isinstance(v, bool) and abs(v) < 1e9}
    bad = sorted(set(raw) - set(out))
    if bad:
        log.warning("tuning file %s: ignored keys %s", path, bad)
    return out


def _grams(text: str) -> set[str]:
    s = re.sub(r"[\W_]+", "", (text or "").lower())
    return {s[i:i + 3] for i in range(len(s) - 2)}


def is_echo(heard: str, said: list[str]) -> bool:
    """`heard` (a user transcript) is mostly what Sophon just said: its own
    voice came back through the mic. Character trigrams, so Thai (no
    spaces) works too."""
    h = _grams(heard)
    if len(h) < 4:
        return False
    s = set().union(*(_grams(x) for x in said)) if said else set()
    return len(h & s) / len(h) >= 0.6


class NoiseGate:
    """Sophon's engine ends a turn by an energy detector whose threshold is
    max(0.01, 4 x its noise estimate), and that estimate learns only from
    frames below the threshold: a room above ~0.01 rms (the XMOS AGC
    channel, an aircon) makes every frame "speech", the turn never ends and
    Sophon never answers. So everything that is not speech goes up at
    `target` rms at most.

    What is speech is decided by a speech model (Silero VAD, the one HA's
    own voice pipeline uses, pysilero-vad: 32 ms windows), not by level: a
    level gate (until 2026-12-14 a downward expander around the room's
    floor, k x floor opening a hang) let a NON-stationary room through. An
    aircon's fan and compressor (floor 0.008 -> 0.018 rms, bursts at 2-3 x)
    opened it on every burst, 80 % of the frames between words reached
    Sophon over 0.01, and three of Dave's turns at 11:30 never ended. The
    speech model opens on voice at any level (soft speech 15-20 dB under a
    normal talker passes in a 0.018 room) and the room between words comes
    out at `target`. After the last window it calls speech the gain stays
    at 1 for `hang_ms` (word tails, short pauses). The audio waits 80 ms in
    a delay line (LOOKAHEAD) so that a speech onset, which the model
    recognises 1-3 windows late, passes whole: soft speech is not cut."""

    FRAME = 320  # 20 ms at 16 kHz
    WINDOW = 512  # Silero's 32 ms window
    LOOKAHEAD = 4  # frames (80 ms) the audio waits for the model's verdict

    def __init__(self, p: float = GATE_P, target: float = GATE_TARGET, hang_ms: float = GATE_HANG_MS, vad=None):
        self.p_open, self.target, self.hang = p, target, hang_ms
        self.vad = vad if vad is not None else silero()
        self.buf = b""
        self.p = 0.0
        self.hist: deque = deque(maxlen=250)  # rms per frame, last 5 s (the room's floor, logged)
        self.gain = 1.0
        self.open_ms = 0.0  # hang time left
        self.attenuated = 0  # frames brought down (logged per turn)
        self.frames = 0
        # the last process() call, per frame out: (rms in, gain, speech: the
        # frame passed as speech, the speaker gate's segments)
        self.trace: list[tuple[float, float, bool]] = []
        # the delay line: frames wait LOOKAHEAD frames, so the gain a frame
        # gets is decided by what the model heard up to 80 ms after it (a
        # speech onset passes whole; the model needs 1-3 windows to fire)
        self.delay: deque = deque()
        # rms: speech under this (while a reply plays: nearDb under the
        # waker) counts as not speech; 0 = off (Device sets it)
        self.near_floor = 0.0
        self.near_env: deque = deque(maxlen=5)

    def floor(self) -> float:
        return float(np.percentile(self.hist, 10)) if self.hist else 0.0

    def process(self, pcm: bytes) -> bytes:
        """Whole frames of PCM16 in, the same length out (delayed by
        LOOKAHEAD frames: the first call's output starts with silence)."""
        x = np.frombuffer(pcm, "<i2").astype(np.float32)
        out = np.empty_like(x)
        n = self.FRAME
        self.trace = []
        for i in range(0, x.size, n):
            f = x[i:i + n]
            self.buf += pcm[2 * i:2 * (i + f.size)]
            while len(self.buf) >= 2 * self.WINDOW:
                self.p = float(self.vad(self.buf[:2 * self.WINDOW]))
                self.buf = self.buf[2 * self.WINDOW:]
            if self.p >= self.p_open:
                # speech now: open for the frames waiting in the line too
                self.open_ms = self.hang + self.LOOKAHEAD * n / IN_RATE * 1000
            rms_in = float(np.sqrt((f * f).mean())) / 32768 if f.size else 0.0
            self.hist.append(rms_in)
            self.delay.append(f)
            if len(self.delay) <= self.LOOKAHEAD:
                out[i:i + n] = 0.0
                self.trace.append((0.0, 1.0, False))  # the line filling: silence went out
                continue
            g = self.delay.popleft()
            rms = float(np.sqrt((g * g).mean())) / 32768 if g.size else 0.0
            self.frames += 1
            speech = self.open_ms > 0
            if speech and self.near_floor:
                # while a reply plays: speech far under the waker (TV, people
                # across the room) is not let through either; Sophon would
                # take it as the user talking over its reply. The level is
                # the median of the last 100 ms: one loud frame (a word of
                # the reply the echo remover missed, a thump) does not hold
                # the gate open for the room behind it.
                self.near_env.append(rms)
                speech = float(np.median(self.near_env)) >= 0.6 * self.near_floor
            want = 1.0 if speech or rms <= self.target else self.target / rms
            if self.open_ms > 0:
                self.open_ms -= f.size / IN_RATE * 1000
            if want < 1.0:
                self.attenuated += 1
            g0 = self.gain
            self.gain = want
            # opening ramps up over the frame; closing is at once: a room
            # burst eased down over frames reached Sophon over its 0.01
            # floor (the hang already holds word tails at full level)
            out[i:i + n] = g * (np.linspace(g0, want, g.size, dtype=np.float32) if want > g0 else want)
            self.trace.append((rms, min(g0, want), speech))
        return np.clip(out, -32768, 32767).astype("<i2").tobytes()


def silero():
    """Silero VAD (pysilero-vad, ggml): chunk of 512 PCM16 samples -> P(speech).
    The tests replace this module function with a stand-in."""
    from pysilero_vad import SileroVoiceActivityDetector
    return SileroVoiceActivityDetector()


class Device:
    """One device connection (va_client) and its conversation's Sophon session."""

    tunable = TUNABLE

    def __init__(self, bridge, ws: web.WebSocketResponse, peer: str, opts: Optional[dict] = None,
                 wakes: Optional[deque] = None):
        self.b = bridge
        self.ws = ws
        self.peer = peer
        self.base = {**OPTS, **(opts or {})}
        self.tuning_file = str((opts or {}).get("tuningFile") or TUNING_FILE)
        self.apply_opts(self.base)
        self.wakes = wakes  # this source's recent wake times (shared by its connections)
        self.http: Optional[ClientSession] = None
        self.up = None
        self.up_task: Optional[asyncio.Task] = None
        self.open_task: Optional[asyncio.Task] = None
        self.timers: dict[str, asyncio.TimerHandle] = {}
        self.pending: set[asyncio.Task] = set()  # ask_hermes calls
        self.closing: set[asyncio.Task] = set()
        self.bg: set[asyncio.Task] = set()  # timer callbacks' tasks
        self.conv_open = False
        self.mic_open = False
        self.micbuf = b""
        self.rawbuf = b""  # micbuf before the echo remover (the levels the addressee rule reads)
        self.raw_q: deque = deque(maxlen=64)
        self.sent_ms = 0.0
        self.sent_marks: list[tuple[float, float]] = []
        self.said: deque = deque(maxlen=4)  # (time, text) of Sophon's recent replies
        self.n_turn = 0
        self.ending = False
        self.empty_turns = 0
        self.echo_until = 0.0
        self.play_start = 0.0  # the current stretch of playback on the device (estimated)
        self.play_end = 0.0
        self.barge_at = 0.0  # our last barge-in (the firmware's stop word may follow it)
        # The mic's level while the device plays (per connection: same room,
        # same volume): the barge-in detector's echo reference.
        self.echo_hist: deque = deque(maxlen=int(ECHO_HIST_S * 1000 / 16))
        self.env: deque = deque(maxlen=max(1, int(self.barge_env_ms // 16)))
        self.stretch: Optional[dict] = None  # this stretch's echo stats (echo_report)
        self.gate: Optional[NoiseGate] = None  # one per conversation (start_conversation)
        self.speakers: Optional[speaker.SpeakerGate] = None  # one per conversation: whose speech goes up
        self.playing_now = False  # a reply plays (on_mic): no speaker enrollment from its echo
        # the echo remover, per connection (same device, room, volume: what
        # it learned about the echo holds across conversations)
        self.echo = None
        self.over_reply = False  # this utterance began over a reply (its raw level holds the echo)
        if aec is not None:
            self.echo = aec.EchoRemover(late_s=self.echo_late)
        # (sent_ms, rms before the gate, the gate's gain) per 20 ms frame
        # sent to Sophon: each utterance's level is logged (speech_level)
        self.mic_trace: deque = deque(maxlen=int(LISTEN_MAX * 50) + 100)
        # a cancelled response's late audio is not played, across turns:
        # until its response.done or the next response.created
        self.dropping = False
        self.reset_addressee()
        self.new_turn()

    def reset_addressee(self) -> None:
        """Who the conversation is with: set by the first utterance after a wake."""
        self.ref_db: Optional[float] = None  # the waker's level (dBFS, p90 at the mic)
        self.conv_script: Optional[str] = None  # the script of the conversation's first answer
        self.far = False  # the latest speech was room talk: what Sophon says on it is not played
        self.overheard = False  # Sophon's speech detector is in an utterance that is room talk
        self.resp_suppressed = False  # the open response answers speech not for us: dropped
        self.n_suppressed = 0
        self.held: Optional[list] = None  # reply audio held back until its language is known
        self.held_leadin: Optional[list] = None  # a soft turn's lead-in, played once its task passes
        self.conv_lang: Optional[str] = None  # the language of the conversation's first ask_hermes result
        self.last_db: Optional[float] = None  # the latest utterance's level (dBFS)

    def apply_opts(self, o: dict) -> None:
        self.idle_grace = float(o["idleGrace"])
        self.leadin_wait = float(o["leadinWait"])
        self.answer_wait = float(o["answerWait"])
        self.connect_timeout = float(o["connectTimeout"])
        self.listen_max = float(o["listenMax"])
        self.conv_idle = float(o["conversationIdle"])
        self.conv_max = float(o["conversationMax"])
        self.play_latency = float(o["playLatency"])
        self.echo_tail = float(o["echoTail"])
        self.barge_onset_ignore = float(o["bargeOnsetIgnore"])
        self.barge_ms = float(o["bargeMs"])
        self.barge_rms = float(o["bargeRms"])
        self.barge_k = float(o["bargeK"])
        self.barge_env_ms = float(o["bargeEnvMs"])
        self.barge_pct = float(o["bargePct"])
        self.barge_wait = float(o["bargeWait"])
        self.stop_after_barge = float(o["stopAfterBarge"])
        self.window_delay = float(o["followUpOpenDelay"])
        self.gate_p = float(o["gateP"])
        self.gate_target = float(o["gateTarget"])
        self.gate_hang = float(o["gateHangMs"])
        self.near_db = float(o["nearDb"])
        self.echo_mode_wanted = float(o["echoMode"]) >= 0.5
        self.echo_mode = self.echo_mode_wanted and aec is not None
        if self.echo_mode_wanted and aec is None and not getattr(self, "aec_warned", False):
            self.aec_warned = True
            log.warning("aec.py not importable: echoMode 0 (local barge-in detector)")
        self.echo_late = float(o["echoLate"])
        self.speaker_gate = float(o["speakerGate"]) >= 0.5
        self.speaker_threshold = float(o["speakerThreshold"])
        if getattr(self, "echo", None) is not None:
            self.echo.set_late(self.echo_late)
        env = getattr(self, "env", None)
        if env is not None and env.maxlen != max(1, int(self.barge_env_ms // 16)):
            self.env = deque(env, maxlen=max(1, int(self.barge_env_ms // 16)))

    def load_tuning(self) -> None:
        """TUNING_FILE over the configured values, at each conversation start."""
        tuning = read_tuning(self.tuning_file, self.tunable)
        self.apply_opts({**self.base, **tuning})
        if tuning:
            log.info("%s tuning from %s: %s", self.peer, self.tuning_file,
                     " ".join(f"{k}={v:g}" for k, v in sorted(tuning.items())))

    def new_turn(self) -> None:
        self.n_turn += 1
        self._turn_seq = getattr(self, "_turn_seq", 0) + 1
        self.turn_id = self._turn_seq  # never reused: a late answer() of an old turn matches no later one
        self.in_speech = False  # Sophon's speech detector is between started and stopped
        self.open_calls = 0  # tool calls without a result yet
        self.awaiting_answer = False  # a result went up; its answer hasn't started
        self.open_resp = 0
        self.replying = False
        self.resp_text = ""
        self.resp_audio = False
        self.answered = False  # an answer (not a lead-in) was spoken this turn
        self.listening_sent = False
        self.answer_resp = False  # the open response follows a tool result: the answer
        self.resp_t_audio: Optional[float] = None
        self.tool_called = False
        self.engine_error = False
        self.n_resp = 0
        self.audio_out = 0
        self.preroll: deque = deque(maxlen=max(1, PREROLL_MS // 16))
        self.voiced_ms = 0.0
        self.vwin: deque = deque()  # (ms, loud) of the last frames (detect_barge)
        self.onset: Optional[float] = None
        self.barge_pending = False  # barged in, Sophon has not heard speech yet
        self.t = {}  # monotonic times of this turn's events
        self.ev_counts: dict[str, int] = {}  # Sophon's events this turn (logged with the turn)
        self.turn_ms = getattr(self, "sent_ms", 0.0)  # mic audio sent when the turn began
        self.speech_start_ms: Optional[float] = None  # Sophon's audio_start_ms of this turn's utterance
        self.held_leadin = None
        self.room_since_turn = False  # room talk was overheard while this turn waited for its answer
        # the user's turn that still waited for its answer when this one began
        # (begin_speech): back if this one turns out to be room talk
        self.waiting_turn: Optional[dict] = None

    # --- helpers ------------------------------------------------------------
    def spawn(self, coro) -> asyncio.Task:
        """A tracked background task whose failure is logged, not lost."""
        task = asyncio.ensure_future(coro)
        self.bg.add(task)

        def done(t: asyncio.Task) -> None:
            self.bg.discard(t)
            if not t.cancelled() and t.exception() is not None:
                log.error("%s background task failed: %r", self.peer, t.exception())
        task.add_done_callback(done)
        return task

    def timer(self, name: str, delay: Optional[float], fn=None) -> None:
        """(Re)arm or (delay None) cancel the named timer; fn is a coroutine
        function run as a tracked task."""
        old = self.timers.pop(name, None)
        if old is not None:
            old.cancel()
        if delay is not None:
            assert fn is not None

            def fire() -> None:
                self.timers.pop(name, None)
                self.spawn(fn())
            self.timers[name] = asyncio.get_running_loop().call_later(max(0.0, delay), fire)

    def cancel_timers(self) -> None:
        for h in self.timers.values():
            h.cancel()
        self.timers.clear()

    def mark(self, k: str, t: Optional[float] = None) -> None:
        self.t.setdefault(k, time.monotonic() if t is None else t)

    def since(self, k: str, ref: str = "speech_end") -> str:
        a, b = self.t.get(ref), self.t.get(k)
        return f"{int((b - a) * 1000)} ms" if a is not None and b is not None else "?"

    def time_of_audio(self, audio_ms: float) -> Optional[float]:
        """When the mic audio at `audio_ms` (Sophon's audio_end_ms, counted
        from the session's first sample) went up: the device streams in real
        time, so that is when it was spoken (plus the device's send delay)."""
        for ms, t in self.sent_marks:
            if ms >= audio_ms:
                return t - (ms - audio_ms) / 1000
        return None

    # --- the Sophon side -------------------------------------------------
    async def open_upstream(self) -> bool:
        """Open the conversation's Sophon session within connect_timeout;
        False (and the audible error sent) if Sophon is unreachable or silent."""
        conn = UnixConnector(path=self.b.upstream_socket) if self.b.upstream_socket else None
        # connect bounds the socket connect; wait_for the whole handshake (a
        # session-wide total would also cut the open websocket later).
        http = ClientSession(connector=conn, timeout=ClientTimeout(
            total=None, connect=self.connect_timeout, sock_connect=self.connect_timeout))
        try:
            up = await asyncio.wait_for(self._handshake(http), self.connect_timeout)
        except asyncio.CancelledError:  # an interrupt or the device left while connecting
            self._close_later(None, http, None)
            raise
        except Exception as e:  # unreachable, refused, or a hung handshake
            log.warning("%s upstream unreachable: %s", self.peer,
                        type(e).__name__ if isinstance(e, asyncio.TimeoutError) else e)
            self._close_later(None, http, None)
            await self.send_error("voice engine unreachable")
            return False
        self.up, self.http = up, http
        self.sent_ms = PRIME_MS
        self.sent_marks = [(self.sent_ms, time.monotonic())]
        self.up_task = asyncio.ensure_future(self.up_to_device(up))
        self.mark("open")
        log.info("%s sophon session open, %s after wake", self.peer, self.since("open", "wake"))
        return True

    async def _handshake(self, http: ClientSession):
        up = await http.ws_connect(self.b.upstream, max_msg_size=0, heartbeat=20)
        upd = self.b.session_update({"audio": {
            "input": {"format": {"type": "audio/pcm", "rate": IN_RATE},
                      # user transcripts (if Sophon runs an ASR): goodbye and echo detection
                      "transcription": {"model": "default"}},
            "output": {"format": {"type": "audio/pcm", "rate": OUT_RATE}}}})
        upd["session"]["instructions"] += CONVERSATION_NOTE
        await up.send_json(upd)
        n = PRIME_MS * IN_RATE // 1000 * 2
        await up.send_json({"type": "input_audio_buffer.append", "audio": base64.b64encode(b"\0" * n).decode()})
        return up

    def close_upstream(self) -> None:
        """Detach the session and close it in the background."""
        if self.open_task is not None:
            self.open_task.cancel()
            self.open_task = None
        for t in list(self.pending):
            t.cancel()
        self.pending.clear()
        up, http, task = self.up, self.http, self.up_task
        self.up = self.http = self.up_task = None
        self._close_later(up, http, task)

    def _close_later(self, up, http, task) -> None:
        if up is None and http is None:
            return

        async def close() -> None:
            if task is not None:
                task.cancel()
            try:
                if up is not None:
                    await up.close()
                if http is not None:
                    await http.close()
            except Exception as e:
                log.debug("%s closing the session: %s", self.peer, e)
            log.info("%s sophon session closed", self.peer)

        c = asyncio.ensure_future(close())
        self.closing.add(c)
        c.add_done_callback(self.closing.discard)

    async def up_send(self, ev: dict) -> None:
        if self.up is not None and not self.up.closed:
            await self.up.send_json(ev)

    async def cancel_response(self) -> None:
        """Cancel what Sophon is saying; its remaining audio is dropped."""
        self.held = self.held_leadin = None
        if self.open_resp > 0 or self.replying:
            await self.up_send({"type": "response.cancel"})
            self.dropping = True
            self.replying = False

    # --- the device side -------------------------------------------------
    async def send_text(self, s: str) -> None:
        if not self.ws.closed:
            await self.ws.send_str(s)

    async def send_error(self, what: str) -> None:
        """A failed turn: the firmware plays its error sound and goes idle."""
        await self.send_text(compact({"type": "error", "audible": True, "error": what}))

    async def send_pcm(self, pcm: bytes) -> None:
        for i in range(0, len(pcm), FRAME):
            if self.ws.closed:
                return
            await self.ws.send_bytes(pcm[i:i + FRAME])

    # --- the conversation ---------------------------------------------------
    async def start_conversation(self) -> None:
        self.load_tuning()
        self.gate = NoiseGate(self.gate_p, self.gate_target, self.gate_hang)
        self.speakers = self.new_speaker_gate()
        self.raw_q.clear()  # aligned with the new gate's delay line
        if self.echo is not None:
            # nothing of an earlier conversation plays any more (a stop word
            # or the button stopped it on the device): its reference would
            # hide this conversation's speech; nor does any of its audio
            # carry over. The learned coupling stays.
            self.echo.reset_stream()
        self.conv_open = True
        # Names this conversation to the gateway (its own ask_hermes history
        # window; recall beyond it is the agent's memory, not shared context).
        self.conv_id = f"c{time.time_ns():x}"
        self.mic_open = True  # held in micbuf until the session is open
        self.ending = False
        self.empty_turns = 0
        self.echo_until = 0.0
        self.play_start = self.play_end = 0.0
        self.said.clear()
        self.reset_addressee()
        self.timer("conv_max", self.conv_max, lambda: self.end_conversation("conversation max"))
        self.arm_quiet()  # nothing said to us after the wake: over (the device's watchdog also)
        self.open_task = self.spawn(self.start_session())

    async def start_session(self) -> None:
        task = self.open_task
        try:
            ok = await self.open_upstream()
        finally:
            if self.open_task is task:
                self.open_task = None
        if not ok:
            await self.end_conversation("unreachable", notify=False)  # the error went out
            return
        await self.forward(b"")  # what the device said while the session opened

    async def end_conversation(self, why: str, notify: bool = True) -> None:
        """Close the session. notify: tell the device (idle, no follow-up
        window; an audible error if a turn failed waiting for its answer)."""
        if not self.conv_open:
            return
        failed = why in ("engine closed", "engine error", "no answer") and self.turn_waiting()
        log.info("%s conversation over (%s), turn %d", self.peer, why, self.n_turn)
        if self.speakers is not None and not self.speakers.refs and not self.speakers.off:
            log.info("%s speaker gate: no reference in this conversation (the waker's speech too short "
                     "or too quiet): every voice was forwarded", self.peer)
        self.log_turn_events()
        self.conv_open = self.mic_open = False
        self.micbuf = self.rawbuf = b""
        if self.echo is not None:
            self.echo.ref.clear()  # the device stops playing with the conversation
        self.cancel_timers()
        if notify:
            if failed:
                await self.send_error(f"voice engine failed ({why})")
            else:
                await self.send_text(phase("idle", followup=False))
        self.close_upstream()
        self.new_turn()

    # --- who is talking to us ------------------------------------------------
    def new_speaker_gate(self) -> Optional[speaker.SpeakerGate]:
        """The conversation's speaker gate (None: speakerGate 0). Without the
        model it passes every voice (speaker.py: fail open)."""
        if not self.speaker_gate:
            return None
        floor = self.near_floor
        return speaker.SpeakerGate(speaker.load_model(), threshold=self.speaker_threshold, floor=self.gate_target,
                                   near=lambda lv: floor() is None or lv >= floor(), waker_db=lambda: self.ref_db,
                                   room=lambda: self.gate.floor() if self.gate is not None else 0.0, peer=self.peer)

    def level_db(self, start_ms: float, end_ms: float, loudest: bool = False) -> Optional[float]:
        """An utterance's level at the mic before the gate: the p90 of its
        20 ms frames in dBFS (the `utterance level` log line's number);
        loudest: the mean of its loudest 300 ms instead (a stretch of mic
        audio mostly without speech). None: no audio there."""
        fr = [r for ms, r, _ in self.mic_trace if start_ms <= ms < end_ms]
        if len(fr) < 5:  # a very short span: the last 200 ms before its end
            fr = [r for ms, r, _ in self.mic_trace if ms < end_ms][-10:]
        if len(fr) < 3:
            return None
        return db(float(np.mean(sorted(fr)[-15:]))) if loudest else db(float(np.percentile(fr, 90)))

    def near_floor(self) -> Optional[float]:
        """Speech under this level (dBFS) is room talk: nearDb under the
        level of the person who woke the device (None: not known yet)."""
        return None if self.ref_db is None else self.ref_db - self.near_db

    def classify(self, start_ms: float, end_ms: float, why: str, learn: bool = True, loudest: bool = False) -> bool:
        """True if the speech in [start_ms, end_ms) is for us. The first
        utterance after a wake sets the reference (the waker, close to the
        device: they just said the wake word to it); later ones count if
        they reach within nearDb of it. Speech far below it is other people
        in the room. No absolute level plays a part: a soft voice that woke
        the device is followed at its own level. learn=False: a first look
        (speech_started) that neither logs nor moves the reference."""
        lv = self.level_db(start_ms, end_ms, loudest)
        if lv is None:
            return True
        floor = self.near_floor()
        if floor is None:
            if learn:
                self.ref_hist = [lv]
                self.ref_db = self.last_db = lv
                log.info("%s addressee: the waker's level %.0f dBFS (%s); speech under %.0f dBFS is room talk",
                         self.peer, lv, why, lv - self.near_db)
            return True
        near = lv >= floor
        if not learn:
            return near
        self.last_db = lv
        log.info("%s %s: %.0f dBFS, %s (waker %.0f dBFS, floor %.0f)", self.peer, why, lv,
                 "for us" if near else "ROOM TALK, not for us", self.ref_db, floor)
        if lv >= self.ref_db - SWITCH_DB and not self.over_reply:
            # the waker's level follows them (moving, turning to the device),
            # robustly: the median of their recent utterances that are
            # clearly theirs (within SWITCH_DB). Softer speech that still
            # counts as theirs does not pull it down: room talk just over the
            # floor would otherwise lower the bar step by step (the replay of
            # 18:23-18:30 drifted from -11 to -24 dBFS that way). Not from
            # an utterance over a reply (echoMode 1): its raw level holds
            # the echo too.
            self.ref_hist = (self.ref_hist + [lv])[-5:]
            self.ref_db = float(np.median(self.ref_hist))
        return near

    async def suppress(self, why: str) -> None:
        """Sophon answers speech that was not for us: the response is
        cancelled and its audio never reaches the device; the turn state for
        the user is not touched, and the conversation's silence clock keeps
        running (room talk never keeps a conversation open)."""
        log.info("%s response not played: %s", self.peer, why)
        self.n_suppressed += 1
        self.resp_suppressed = True
        await self.up_send({"type": "response.cancel"})
        self.dropping = True
        if "quiet" not in self.timers:
            self.arm_quiet()

    async def reject_reply(self, why: str) -> None:
        """A reply in another language: Sophon answers overheard speech.
        While the user's own question still waits for its answer (room talk
        came in between), only this reply is dropped; else the turn."""
        self.n_suppressed += 1
        if self.room_since_turn and self.turn_waiting():
            self.held = None
            await self.suppress(why)
        else:
            await self.drop_turn(why)

    async def drop_turn(self, why: str) -> None:
        """The current turn's speech was not for us (judged at its end, or by
        Sophon answering it in another language): what Sophon says on it is
        not played, the device goes back to its follow-up window, and the
        silence clock keeps running."""
        log.info("%s not a turn for us: %s", self.peer, why)
        self.waiting_turn = None
        was_replying = self.replying
        await self.cancel_response()
        self.timer("idle", None)
        self.timer("listen", None)
        if was_replying:
            await self.send_text(phase("listening"))  # flushes what the device still has queued
            if self.echo is not None:
                self.echo.flushed(time.monotonic())
        await self.send_text(phase("thinking"))
        await self.send_text(phase("idle"))
        self.play_end = min(self.play_end, time.monotonic())
        self.new_turn()
        self.far = True  # Sophon may still answer it: not played
        if "quiet" not in self.timers:
            self.arm_quiet()

    async def restore_waiting_turn(self) -> None:
        """Room talk that began like a turn (a loud onset) while the user's
        own turn waited for its answer: that turn is back (its ask_hermes
        result, still running, goes up as its own); what Sophon says next
        answers the user (Sophon's engine merges the utterances into one
        turn and answers that)."""
        w, self.waiting_turn = self.waiting_turn, None
        log.info("%s room talk while the user's turn %d waits: that turn goes on", self.peer, w["n_turn"])
        self.timer("listen", None)
        for k, v in w.items():
            setattr(self, k, v)  # turn_id too: its pending answer() is the user's again (_turn_seq runs on)
        # what Sophon was saying for it (a lead-in) was cancelled at the onset
        # and its response.done went to the room turn: nothing open of it
        self.open_resp, self.replying = 0, False
        self.in_speech = False
        self.listening_sent = True
        self.far = False
        await self.send_text(phase("thinking"))
        self.arm_quiet()
        if not self.busy():
            self.timer("idle", self.answer_wait, self.reply_over)  # Sophon must answer: no hang

    def arm_quiet(self) -> None:
        """The conversation ends conversationIdle after the last reply has
        played (plus the device's window delay) or after the user last spoke
        to us, whichever is later: speech for us holds the clock while it
        lasts (quiet_over) and starts it again when it ends, answered or
        not (2026-12-14 11:30: three unanswered follow-ups, then the clock
        armed after the last answer ended the conversation 0.5 s into the
        fourth). Room talk never re-arms it; an utterance with a loud onset
        that turns out to be room talk can only delay the end by its own
        length (listenMax at most), while quiet_over holds."""
        delay = max(0.0, self.play_end - time.monotonic()) + self.window_delay + self.conv_idle + 1.0
        self.timer("quiet", delay, self.quiet_over)

    async def quiet_over(self) -> None:
        if not self.conv_open:
            return
        # Speech Sophon reported that we took for a turn (begin_speech: not
        # overheard) holds the end while it lasts, however short it is so
        # far: the old 1.5 s level look missed a sentence 0.5 s old.
        talking = self.in_speech and not self.overheard
        if talking or self.barge_pending or self.turn_waiting() or (
                (self.busy() or self.replying) and not self.resp_suppressed) or self.play_end > time.monotonic():
            self.timer("quiet", 1.0, self.quiet_over)  # the user talks to us / their answer is under way
            return
        await self.cancel_response()
        await self.end_conversation("no speech for us for %.0f s" % self.conv_idle)

    def keep_language(self, out: str) -> str:
        """The result's language hint (the gateway's guess from the task):
        the conversation's language, unless the user spoke at the waker's
        level (they switched language themselves). Overheard Thai mixed
        into Sophon's context made it pass on a Thai hint for Dave's next
        English question, and answer him in Thai."""
        m = LANG_HINT_RE.match(out)
        if not m:
            return out
        lang = m.group(1)
        if self.conv_lang is None:
            self.conv_lang = lang
            return out
        close = self.last_db is not None and self.ref_db is not None and self.last_db >= self.ref_db - SWITCH_DB
        thai = lambda x: x.strip().lower().startswith("thai")
        if thai(lang) != thai(self.conv_lang) and not close:
            # only a switch of script is overheard speech's mark (Thai room
            # talk); English <-> German stays the user's choice at any level
            log.info("%s answer language kept: %s, not %s (the speaker was not at the waker's level)",
                     self.peer, self.conv_lang, lang)
            return f"(Say this to the user in {self.conv_lang}.) " + out[m.end():]
        if close or thai(lang) == thai(self.conv_lang):
            self.conv_lang = lang
        return out

    def wrong_script(self, text: str, min_letters: int = 3) -> bool:
        """A reply/task in another script than the conversation's (Sophon
        answering overheard Thai in an English/German conversation)."""
        sc = script_of(text, min_letters)
        if self.conv_script is None or sc is None or sc == self.conv_script:
            return False
        close = self.last_db is not None and self.ref_db is not None and self.last_db >= self.ref_db - SWITCH_DB
        # room talk came after the user's (near) question: a reply in another
        # language is the room's, however near the question was (not the
        # answer to the user's own call: that one is theirs)
        return not close or self.room_since_turn and not self.answer_resp

    def speech_level(self, start_ms: float, end_ms: float) -> None:
        """One line per utterance: its level at the mic (before the gate) and
        how much of it the gate brought down (calibration: a soft talker's
        words must pass the gate)."""
        fr = [(r, g) for ms, r, g in self.mic_trace if start_ms <= ms < end_ms]
        if not fr:
            return
        lv = np.asarray([r for r, _ in fr])
        p90 = float(np.percentile(lv, 90))
        # the utterance's voiced frames: within 12 dB of its loud part
        voiced = [(r, g) for r, g in fr if r >= p90 / 4]
        cut = sum(1 for _, g in voiced if g < 0.5)
        db = lambda v: 20 * np.log10(max(v, 1e-6))
        log.info("%s utterance level: p50 %.4f, p90 %.4f (%.0f dBFS), peak %.4f; room floor %.4f; "
                 "gate cut %d of %d voiced frames", self.peer, float(np.median(lv)), p90, db(p90),
                 float(lv.max()), self.gate.floor() if self.gate else 0.0, cut, len(voiced))

    def log_turn_events(self) -> None:
        g = self.gate
        if g is None:
            return
        p90 = float(np.percentile(g.hist, 90)) if g.hist else 0.0
        log.info("%s turn %d events from Sophon: %s; mic floor %.4f, p90 %.4f, gate attenuated %d of %d frames",
                 self.peer, self.n_turn, " ".join(f"{k}={v}" for k, v in sorted(self.ev_counts.items())) or "none",
                 g.floor(), p90, g.attenuated, g.frames)

    def turn_waiting(self) -> bool:
        """The user said something this turn and no answer came yet."""
        return "speech_end" in self.t and not self.answered

    def busy(self) -> bool:
        return self.open_resp > 0 or self.open_calls > 0 or self.awaiting_answer

    def maybe_reply_over(self, leadin: bool) -> None:
        if self.in_speech or self.barge_pending:
            return  # the user is talking (a barge-in): their turn, not the end of one
        if self.awaiting_answer and self.open_resp <= 0 and self.open_calls == 0:
            self.timer("idle", self.answer_wait, self.reply_over)
        elif not self.busy():
            self.timer("idle", self.leadin_wait if leadin and not self.answered else self.idle_grace,
                       self.reply_over)

    async def reply_over(self) -> None:
        """The turn's reply is done (or none came): the device opens its
        follow-up window; the conversation waits for the next question."""
        if not self.conv_open or self.in_speech or self.barge_pending:
            return
        if self.busy() and not (self.awaiting_answer and self.open_calls == 0 and self.open_resp <= 0):
            return
        log.info("%s turn %d done: %d response(s), %d bytes of reply audio; speech end -> first audio %s, "
                 "tool call %s, ask_hermes result %s, answer audio %s", self.peer, self.n_turn, self.n_resp,
                 self.audio_out, self.since("first_audio"), self.since("tool_call"), self.since("tool_result"),
                 self.since("answer_audio"))
        self.log_turn_events()
        if self.ending:
            await self.end_conversation("goodbye")
            return
        if not self.answered and (self.engine_error or self.tool_called):
            await self.end_conversation("no answer")
            return
        self.empty_turns = 0 if self.answered or self.audio_out else self.empty_turns + 1
        if self.empty_turns >= EMPTY_TURNS_MAX:
            await self.end_conversation("%d turns without an answer" % self.empty_turns)
            return
        answered = self.answered  # an answer, not just a lead-in
        await self.send_text(phase("idle"))
        self.new_turn()
        # The follow-up window: conversationIdle after this reply has played
        # (the device's own window ends it the same way with a flush). Only
        # a reply to the user opens it again; a turn without an answer
        # (speech Sophon took not for itself) leaves the clock running.
        if answered or "quiet" not in self.timers:
            self.arm_quiet()

    async def listen_cap(self) -> None:
        if self.in_speech and self.conv_open:
            log.info("%s listening cap: no end of speech after %.0f s", self.peer, self.listen_max)
            await self.cancel_response()
            await self.up_send({"type": "input_audio_buffer.clear"})
            await self.end_conversation("listening cap")

    async def answer(self, call_id: str, name: str, args: str) -> None:
        t0 = time.monotonic()
        turn = self.turn_id
        out = self.keep_language(await self.b.tool_output(name, args, getattr(self, "conv_id", None)))
        log.info("%s ask_hermes result after %d ms: %r", self.peer, int((time.monotonic() - t0) * 1000), out[:160])
        # an utterance began over this turn while it waited (begin_speech
        # kept the turn aside): it is ours again if that was room talk;
        # wait for the utterance's end to know (listenMax at most)
        t1 = time.monotonic()
        while self.waiting_turn is not None and self.waiting_turn["turn_id"] == turn and self.conv_open \
                and time.monotonic() - t1 < self.listen_max:
            await asyncio.sleep(0.05)  # until its speech_stopped decides (room talk: restored; else stale)
        if turn != self.turn_id:
            # the user moved on (talked over it, a wake): Sophon's back office
            # still gets an output for the call, but not one to answer; the
            # new turn's state is not touched
            await self.up_send({"type": "conversation.item.create",
                                "item": {"type": "function_call_output", "call_id": call_id,
                                         "output": STALE_RESULT}})
            return
        self.mark("tool_result")
        self.open_calls -= 1
        self.awaiting_answer = True
        await self.up_send({"type": "conversation.item.create",
                            "item": {"type": "function_call_output", "call_id": call_id, "output": out}})
        self.maybe_reply_over(False)  # its answer must start within answer_wait
        # Sophon answers a result by itself (its realtime face ignores a
        # response.create while its back office waits for this result).

    async def up_to_device(self, up) -> None:
        try:
            async for m in up:
                if m.type != WSMsgType.TEXT:
                    continue
                try:
                    ev = json.loads(m.data)
                except ValueError:
                    continue
                if isinstance(ev, dict) and self.up is up:
                    await self.on_upstream(ev)
        except asyncio.CancelledError:
            raise
        except Exception as e:  # a broken device socket must not kill the loop silently
            log.warning("%s upstream loop: %s", self.peer, e)
        if self.up is up:
            log.info("%s sophon session ended by the engine", self.peer)
            await self.end_conversation("engine closed")

    async def barge_in(self, now: float) -> None:
        """The user talks over the reply: stop it, listen."""
        onset = self.onset or now
        self.echo_report("barge-in")
        await self.cancel_response()
        await self.send_text(phase("listening"))  # the firmware flushes its TTS queue
        pre = b"".join(self.preroll)
        self.new_turn()  # an ask_hermes call still running belongs to the old turn (answer())
        self.waiting_turn = None
        self.listening_sent = True
        self.barge_pending = True
        self.barge_at = now
        self.play_end = 0.0  # the device dropped the rest: the mic is the user's again
        if self.echo is not None:
            self.echo.flushed(now)
        self.timer("idle", None)
        # Sophon must hear speech soon, else it was no barge-in: the turn
        # ends (follow-up window) instead of streaming the room
        self.timer("barge", self.barge_wait, self.barge_unheard)
        log.info("%s barge-in: reply cut %d ms after the user started talking", self.peer, int((now - onset) * 1000))
        await self.forward(pre)

    async def barge_unheard(self) -> None:
        if not self.conv_open or not self.barge_pending or self.in_speech:
            return
        log.info("%s barge-in without speech for %.1f s: turn over", self.peer, self.barge_wait)
        self.barge_pending = False
        # "idle" right after "listening" would close the firmware's mic
        # without a follow-up window (an orphaned stream to it); after
        # "thinking" it opens the window.
        await self.send_text(phase("thinking"))
        await self.reply_over()

    def stretch_start(self) -> None:
        """A new stretch of playback (nothing played before it)."""
        self.echo_report("next stretch")
        self.voiced_ms = 0.0
        self.vwin.clear()
        self.onset = None
        self.env.clear()
        self.stretch = {"n": 0, "lv": [], "run": 0.0, "ratio": 0.0, "since": self.play_start}

    def echo_report(self, why: str) -> None:
        """One line per stretch of playback: the echo level the detector saw
        (calibration: bargeK, bargeMs, bargeOnsetIgnore, bargeEnvMs)."""
        st, self.stretch = self.stretch, None
        if not st or not st["lv"]:
            return
        lv = np.asarray(st["lv"])
        if self.echo_mode and self.echo is not None:
            sup = self.echo.sup
            log.info("%s echo over %.1f s of playback (%s): median %.4f, p95 %.4f, peak %.4f before removal; "
                     "removal so far: %d frames echo only, %d with more (user/noise)", self.peer, len(lv) * 0.016, why,
                     float(np.median(lv)), float(np.percentile(lv, 95)), float(lv.max()), sup.cut, sup.passed)
            return
        log.info("%s echo over %.1f s of playback (%s): median %.4f, p95 %.4f, peak %.4f; "
                 "most voiced ms in a window %d, peak ratio over the echo reference %.1f (bargeK %g, bargeMs %g)",
                 self.peer, len(lv) * 0.016, why, float(np.median(lv)), float(np.percentile(lv, 95)),
                 float(lv.max()), int(st["run"]), st["ratio"], self.barge_k, self.barge_ms)

    def echo_ref(self) -> float:
        """The echo level speech must beat: the mic's envelope over the
        last bargeEnvMs (the echo right now) or the bargePct percentile of
        this connection's echo (a loud syllable after a pause), whichever
        is higher."""
        env = max(self.env) if self.env else 0.0
        hist = float(np.percentile(self.echo_hist, self.barge_pct)) if self.echo_hist else 0.0
        return max(env, hist)

    def detect_barge(self, pcm: bytes, now: float) -> bool:
        x = np.frombuffer(pcm[: len(pcm) // 2 * 2], "<i2").astype(np.float32) / 32768
        if x.size == 0:
            return False
        rms = float(np.sqrt((x * x).mean()))
        dur = x.size / IN_RATE * 1000
        self.preroll.append(pcm)
        if now < self.play_start:
            return False  # still the device's prebuffer: not echo yet
        st = self.stretch
        if st is not None:
            st["lv"].append(rms)
        if now - self.play_start < self.barge_onset_ignore:
            # the AEC has not converged on this stretch yet: echo only
            self.env.append(rms)
            self.echo_hist.append(rms)
            return False
        ref = self.echo_ref()
        thr = max(self.barge_rms, self.barge_k * ref)
        if st is not None and ref > 0:
            st["ratio"] = max(st["ratio"], rms / ref)
        loud = rms > thr
        # speech has gaps between syllables: count the voiced time in a
        # window of 1.6 x bargeMs, not one unbroken run
        self.vwin.append((dur, loud))
        win = 1.6 * self.barge_ms
        while sum(x for x, _ in self.vwin) - self.vwin[0][0] >= win:
            self.vwin.popleft()
        voiced = sum(x for x, v in self.vwin if v)
        if loud and self.onset is None:
            self.onset = now - dur / 1000
        elif not loud and voiced == 0:
            self.onset = None
        if not loud and voiced == 0:
            # the reference learns only from echo: not from the quieter
            # frames of someone talking (they would raise the bar)
            self.env.append(rms)
            self.echo_hist.append(rms)
        self.voiced_ms = voiced
        if st is not None:
            st["run"] = max(st["run"], voiced)
        return self.voiced_ms >= self.barge_ms

    async def begin_speech(self, st_ms: Optional[float]) -> None:
        """Sophon hears the user (speech_started for us): a turn."""
        self.overheard = False
        self.far = False
        if self.t.get("speech_end"):
            # a new question before this turn's reply is over: the user
            # talks over it (or the lead-in / the wait for ask_hermes).
            # If the user's turn still waits for its answer, it is kept
            # aside: this utterance may turn out to be room talk at its end
            # (a loud onset, far as a whole), and then the user's turn
            # comes back (2026-12-15 14:44: it was forgotten, the quiet
            # clock ended the conversation with Dave's request unanswered).
            waiting = dict(vars(self)) if self.turn_waiting() else None
            await self.cancel_response()
            self.timer("idle", None)
            self.new_turn()
            if waiting is not None:
                self.waiting_turn = {k: waiting[k] for k in (*TURN_STATE, "turn_id")}
        elif self.replying:
            await self.cancel_response()
            self.listening_sent = False
        if self.over_reply:
            # Sophon heard the user over its reply (its own barge-in): the
            # device drops what it has queued ("listening" below flushes it);
            # a stop word on the same words belongs to it (stopAfterBarge)
            log.info("%s barge-in by Sophon: reply cut", self.peer)
            self.barge_at = time.monotonic()
            self.listening_sent = False
            self.play_end = 0.0
            if self.echo is not None:
                self.echo.flushed(time.monotonic())
        self.in_speech = True
        self.barge_pending = False
        self.timer("barge", None)
        self.speech_start_ms = st_ms
        self.mark("speech_start")
        self.timer("listen", self.listen_max, self.listen_cap)
        log.info("%s speech started (turn %d)", self.peer, self.n_turn)
        if not self.busy():
            self.timer("idle", None)  # still talking
        if not self.listening_sent:
            self.listening_sent = True
            await self.send_text(phase("listening"))

    async def play_pcm(self, pcm: bytes, now: float) -> None:
        """Reply audio to the device (phases, playback estimate, timings)."""
        if not self.replying:
            self.replying = True
            if not self.listening_sent:
                # "listening" lifts the device's drop of reply audio after
                # a stop / a wake over a reply (legacy framing).
                self.listening_sent = True
                await self.send_text(phase("listening"))
            await self.send_text(phase("replying"))
        if self.play_end + self.echo_tail < now:
            # nothing playing (its tail included): a new stretch
            self.play_start = now + self.play_latency
            self.play_end = self.play_start
            self.stretch_start()
        elif self.play_end < now:
            self.play_end = now  # a gap shorter than the tail: the same stretch
        if self.echo is not None:
            self.echo.played(self.play_end, pcm)  # the echo remover's reference, where the device plays it
        self.play_end += len(pcm) / 2 / OUT_RATE
        if "first_audio" not in self.t:
            self.mark("first_audio")
            log.info("%s first reply audio, %s after speech end", self.peer, self.since("first_audio"))
        if not self.resp_audio:
            self.resp_audio = True
            self.resp_t_audio = now
            if self.answer_resp and "answer_audio" not in self.t:
                self.mark("answer_audio")
                log.info("%s answer audio, %s after speech end", self.peer, self.since("answer_audio"))
        self.audio_out += len(pcm)
        await self.send_pcm(pcm)

    async def release_held(self) -> None:
        held, self.held = self.held or [], None
        if held:
            log.info("%s soft turn's reply held %.2f s for its language: played", self.peer,
                     sum(map(len, held)) / 2 / OUT_RATE)
        for pcm in held:
            await self.play_pcm(pcm, time.monotonic())

    async def on_upstream(self, ev: dict) -> None:
        if not self.conv_open:
            return
        t = ev.get("type", "")
        now = time.monotonic()
        if t not in ("response.output_audio.delta", "response.audio.delta"):
            log.debug("%s upstream %s", self.peer, t)
        self.ev_counts[t] = self.ev_counts.get(t, 0) + 1
        if t == "input_audio_buffer.speech_started":
            # began over a reply: its raw level holds the echo (classify
            # learns no waker level from it), and Sophon cut the reply
            self.over_reply = self.echo_mode and self.play_end > now
            st_ms = ev.get("audio_start_ms")
            st_ms = float(st_ms) if isinstance(st_ms, (int, float)) else None
            if st_ms is not None and not self.classify(st_ms, self.sent_ms, "", learn=False):
                # far under the waker: other people in the room. Not a turn:
                # no listening (the device's follow-up window runs on), the
                # reply and the silence clock untouched; judged again on its
                # whole length at its end.
                self.overheard = True
                self.overheard_ms = st_ms
                log.info("%s speech started, far under the waker: overheard (turn %d)", self.peer, self.n_turn)
                return
            await self.begin_speech(st_ms)
        elif t == "input_audio_buffer.speech_stopped":
            end_ms = ev.get("audio_end_ms")
            if self.overheard:
                self.overheard = False
                end = float(end_ms) if isinstance(end_ms, (int, float)) else self.sent_ms
                self.speech_level(self.overheard_ms, end)
                if not self.classify(self.overheard_ms, end, "overheard utterance", learn=not self.turn_waiting()):
                    if self.turn_waiting():
                        log.info("%s room talk while the user's turn waits: its replies get the language check",
                                 self.peer)
                        self.room_since_turn = True  # the user's turn stays
                    else:
                        self.far = True  # Sophon may still answer it: not played
                    return
                # its onset was soft, the whole of it is the user's: a turn
                log.info("%s the overheard utterance was the user's after all: a turn", self.peer)
                await self.begin_speech(self.overheard_ms)
            elif self.speech_start_ms is not None and isinstance(end_ms, (int, float)):
                if not self.classify(self.speech_start_ms, float(end_ms), "utterance"):
                    # started near (a loud onset), far as a whole: room talk
                    self.speech_level(self.speech_start_ms, float(end_ms))
                    if self.waiting_turn is not None:
                        await self.restore_waiting_turn()
                        return
                    await self.drop_turn("room talk")
                    return
            self.in_speech = False
            self.waiting_turn = None  # the new utterance was the user's: the old turn is over (its result: stale)
            self.timer("listen", None)
            at = self.time_of_audio(float(end_ms)) if isinstance(end_ms, (int, float)) else None
            self.t["speech_end"] = at if at is not None else now
            # audio_*_ms count from the session's first sample: the
            # utterance is their difference
            dur = (f"{int(float(end_ms) - self.speech_start_ms)} ms"
                   if isinstance(end_ms, (int, float)) and self.speech_start_ms is not None else "?")
            log.info("%s speech stopped (utterance %s, ended %d ms ago)", self.peer, dur,
                     int((now - self.t["speech_end"]) * 1000))
            if isinstance(end_ms, (int, float)) and self.speech_start_ms is not None:
                self.speech_level(self.speech_start_ms, float(end_ms))
            if not self.replying:
                await self.send_text(phase("thinking"))
            self.arm_quiet()  # the silence clock starts again at the end of speech for us
            if not self.busy():
                self.timer("idle", self.answer_wait, self.reply_over)  # Sophon must answer: no hang
        elif t == "response.created":
            self.timer("idle", None)
            self.open_resp += 1
            self.n_resp += 1
            self.resp_text = ""
            self.resp_audio = False
            self.resp_t_audio = None
            self.answer_resp = self.awaiting_answer
            self.awaiting_answer = False
            self.dropping = False
            self.resp_suppressed = False
            # a reply to a turn clearly softer than the waker (room talk that
            # passed the level test, or the user turned away) waits for the
            # first words of its transcript: another language = not played
            soft = self.last_db is not None and self.ref_db is not None and self.last_db < self.ref_db - SWITCH_DB
            # room talk overheard while the user's turn waits for its answer:
            # this response may be Sophon's reply to it (language check too)
            mixed = self.room_since_turn
            self.held = [] if self.conv_script is not None and (mixed or soft and not self.answer_resp) else None
            if now < self.echo_until:
                log.info("%s response to an echo: cancelled", self.peer)
                await self.cancel_response()
            elif not self.answer_resp and not self.turn_waiting() and not self.barge_pending:
                # nothing of the user's is waiting for an answer: Sophon
                # answers speech we judged room talk, or speech its detector
                # never reported (judged here over the mic since the turn began)
                if self.far or self.overheard:
                    await self.suppress("it answers room talk")
                elif "speech_start" not in self.t and not self.classify(
                        self.turn_ms, self.sent_ms, "", learn=False, loudest=True):
                    self.far = True
                    await self.suppress("it answers unreported speech far under the waker")
        elif t in ("response.output_audio.delta", "response.audio.delta"):
            if self.dropping:
                return
            pcm = base64.b64decode(ev.get("delta") or "")
            if not pcm:
                return
            if self.held is not None:
                # a soft turn's reply: held until its transcript shows the
                # language (on_transcript), at most HOLD_MAX_S of audio
                self.held.append(pcm)
                if sum(map(len, self.held)) < HOLD_MAX_S * OUT_RATE * 2:
                    return
                log.info("%s reply held %.1f s without a transcript: played", self.peer, HOLD_MAX_S)
                await self.release_held()
                return
            await self.play_pcm(pcm, now)
        elif t in ("response.output_audio_transcript.delta", "response.audio_transcript.delta"):
            if not self.dropping:
                self.resp_text += str(ev.get("delta") or "")
                # streaming: judged once enough words are there (a Thai name
                # at the start of an English answer is no switch); the whole
                # reply is judged again at response.done
                if self.wrong_script(self.resp_text, 15) and not is_leadin(self.resp_text):
                    # Sophon switched language: it answers overheard speech
                    # (Thai room talk in Dave's English conversation)
                    await self.reject_reply("Sophon answers in another language than the conversation: %r"
                                            % self.resp_text[:80])
                elif self.held is not None and len(self.resp_text.strip()) >= 30 and not is_leadin(self.resp_text):
                    await self.release_held()  # long enough to know its language, and no lead-in
        elif t == "response.function_call_arguments.done":
            args = str(ev.get("arguments") or "")
            try:
                task = str((json.loads(args or "{}") or {}).get("task") or "")
            except (ValueError, AttributeError):
                task = args
            if self.resp_suppressed or self.dropping or self.far and not self.turn_waiting() \
                    or self.wrong_script(task) or self.room_since_turn and self.tool_called:
                log.info("%s tool call not run (speech not for us): %s", self.peer, task[:160])
                if self.room_since_turn and self.turn_waiting():
                    # the room's call while the user's own answer is pending:
                    # only this call is refused, the user's turn goes on
                    self.held = self.held_leadin = None  # nor its lead-in
                    await self.up_send({"type": "conversation.item.create",
                                        "item": {"type": "function_call_output",
                                                 "call_id": str(ev.get("call_id") or ""), "output": NOT_FOR_US}})
                    return
                if not self.far:
                    # a turn whose task gives it away (another language): its
                    # lead-in may have played, but it reopens no window
                    await self.drop_turn("its ask_hermes task is in another language than the conversation")
                self.far = True
                await self.up_send({"type": "conversation.item.create",
                                    "item": {"type": "function_call_output", "call_id": str(ev.get("call_id") or ""),
                                             "output": NOT_FOR_US}})
                return
            if self.held is not None and is_leadin(self.resp_text):
                # the lead-in and the call in one response: its task passed
                self.held_leadin, self.held = self.held, None
            if self.held_leadin is not None:
                held, self.held_leadin = self.held_leadin, None
                for pcm in held:
                    await self.play_pcm(pcm, time.monotonic())
            self.timer("idle", None)
            self.mark("tool_call")
            self.tool_called = True
            self.answered = False  # its answer is still to come
            log.info("%s tool call %s %s", self.peer, ev.get("name"), str(ev.get("arguments"))[:160])
            self.open_calls += 1
            task = asyncio.ensure_future(self.answer(str(ev.get("call_id") or ""), ev.get("name") or "",
                                                     ev.get("arguments") or ""))
            self.pending.add(task)
            task.add_done_callback(self.pending.discard)
        elif t == "conversation.item.input_audio_transcription.completed":
            text = str(ev.get("transcript") or "")
            log.info("%s heard: %r", self.peer, text[:200])
            recent = [x for at, x in self.said if now - at < 15]
            if is_echo(text, recent + ([self.resp_text] if self.resp_text else [])):
                log.info("%s that was Sophon's own voice (echo): its response is cancelled", self.peer)
                self.echo_until = now + ECHO_GUARD_S
                await self.cancel_response()
            elif is_user_goodbye(text):
                log.info("%s goodbye: the conversation ends after this reply", self.peer)
                self.ending = True
        elif t.endswith("transcript.done"):
            if ev.get("transcript") and not self.dropping:
                self.resp_text = str(ev.get("transcript"))
            log.info("%s %s: %r", self.peer, t, str(ev.get("transcript") or "")[:200])
        elif t == "response.done":
            self.open_resp = max(0, self.open_resp - 1)
            if self.held is not None and not self.dropping and self.wrong_script(self.resp_text) \
                    and not is_leadin(self.resp_text):  # a lead-in is judged by its task (below)
                # a short reply in another language ("ยังหาไม่เจอครับ"), held: not played
                await self.reject_reply("Sophon answers in another language than the conversation: %r"
                                        % self.resp_text[:80])
                self.dropping = False
                return
            if self.held is not None and not self.dropping:
                if is_leadin(self.resp_text):
                    # a soft turn's lead-in: it says nothing about the
                    # language; its ask_hermes task will (played with it)
                    self.held_leadin, self.held = self.held, None
                else:
                    await self.release_held()  # its whole text was in the conversation's language
            if self.dropping:
                self.dropping = False
                if not self.t.get("speech_end") and not self.far:
                    # a cut reply's end; a question asked over it (barge-in)
                    # is still to be answered: that answer ends the turn
                    self.maybe_reply_over(False)
                return
            text = self.resp_text
            if text:
                self.said.append((now, text))
            leadin = (self.resp_audio or self.held_leadin is not None) and not self.answer_resp and is_leadin(text)
            if self.resp_audio and not leadin and not self.answer_resp and is_reply_goodbye(text):
                log.info("%s Sophon said goodbye: the conversation ends after it", self.peer)
                self.ending = True
            if self.resp_audio and not leadin:
                self.answered = True
                if self.conv_script is None:
                    self.conv_script = script_of(text)
                if "answer_audio" not in self.t:
                    # an answer without a tool call (small talk, or Sophon's
                    # back office answered by itself)
                    self.mark("answer_audio", self.resp_t_audio)
            self.maybe_reply_over(leadin)
        elif t == "error":
            err = ev.get("error") if isinstance(ev.get("error"), dict) else {}
            if err.get("code") == "response_cancel_not_active":
                log.info("%s cancel: the response had ended already", self.peer)
                return
            log.warning("%s engine error: %s", self.peer, str(ev.get("error"))[:300])
            self.engine_error = True
            if "speech_end" in self.t and not self.answered and not self.busy() and not self.replying:
                # Sophon should be answering and nothing is under way
                await self.end_conversation("engine error")

    async def on_text(self, msg: str) -> None:
        try:
            ev = json.loads(msg)
        except ValueError:
            return
        if not isinstance(ev, dict):
            return
        t = ev.get("type")
        if t == "wake":
            log.info("%s wake (%s %s)", self.peer, ev.get("src"), ev.get("model"))
            if self.wake_limited():
                log.warning("%s wake ignored: more than %d wakes a minute", self.peer, WAKES_PER_MIN)
                await self.send_text(phase("idle", followup=False))
                return
            if self.conv_open:
                # a wake inside the conversation: same session, a fresh turn
                playing_before = self.replying or self.play_end + self.echo_tail > time.monotonic()
                await self.cancel_response()
                self.new_turn()
                self.timer("idle", None)
                self.play_end = 0.0
                if self.echo is not None:
                    self.echo.flushed(time.monotonic())
                self.mic_open = True
                self.mark("wake")
                if self.speakers is not None and not playing_before:
                    # another person taking over: their (near) voice is
                    # enrolled too. Not a wake over a reply: that is often
                    # the device's own playback (18:25:52, 18:26:51)
                    self.speakers.wake()
                # the addressee and the silence clock stay (a wake inside the
                # conversation is often the device's own playback, 18:25:52 /
                # 18:26:51); a question after it is answered and that answer
                # opens the window again
                log.info("%s wake inside the conversation: session kept", self.peer)
                return
            self.new_turn()
            self.mark("wake")
            await self.start_conversation()  # (handle() ended an older connection's conversation)
        elif t == "interrupt":
            why = ev.get("reason")
            log.info("%s interrupt (%s)", self.peer, why)
            await self.cancel_response()
            if why in ("residual", "wake"):
                # a wake over the reply (the firmware says "wake" or
                # "residual"): the wake follows, the conversation goes on
                self.new_turn()
                self.timer("idle", None)
            elif why == "stop" and self.conv_open and (
                    self.barge_pending or self.in_speech or time.monotonic() - self.barge_at < self.stop_after_barge):
                # The firmware's stop word over a reply we just cut for a
                # barge-in (the user said "stop, ..." and goes on talking):
                # part of the barge-in, not the end. Its interrupt closed the
                # mic: "listening" opens it again. It opens no follow-up
                # window after this turn's reply (suppress_followup), so the
                # conversation ends after that reply.
                log.info("%s stop word within the barge-in: the turn goes on, the conversation ends after it",
                         self.peer)
                self.ending = True
                await self.send_text(phase("listening"))
            else:
                # stop word, button, the no-speech watchdog: the device is at
                # rest already (an idle could close a following wake's mic)
                await self.end_conversation(f"interrupt {why}", notify=False)
        elif t == "flush":
            if self.conv_open and not self.in_speech and not self.busy() and not self.replying:
                # its follow-up window expired without speech
                await self.end_conversation("conversation idle", notify=False)
            else:
                self.micbuf = self.rawbuf = b""
                await self.up_send({"type": "input_audio_buffer.clear"})
        elif t == "start":
            log.info("%s device start: %s", self.peer, msg[:300])
        elif t == "turn_metrics":
            log.info("%s device metrics: %s", self.peer, msg[:400])
        else:
            log.debug("%s device %s", self.peer, msg[:200])

    def wake_limited(self) -> bool:
        if self.wakes is None:
            return False
        now = time.monotonic()
        while self.wakes and now - self.wakes[0] > 60:
            self.wakes.popleft()
        if len(self.wakes) >= WAKES_PER_MIN:
            return True
        self.wakes.append(now)
        return False

    async def on_mic(self, pcm: bytes) -> None:
        if not self.conv_open or not self.mic_open:
            return  # no conversation: dropped
        now = time.monotonic()
        playing = bool(pcm) and bool(self.play_end) and now < self.play_end + self.echo_tail
        self.playing_now = playing
        if self.echo_mode and self.echo is not None:
            # Full duplex: the mic goes to Sophon all the time, its own
            # reply taken out (aec.py, reference = the reply as sent), and
            # Sophon's own turn-taking decides whether the user talks over
            # it (begin_speech then stops the device's playback). While a
            # reply plays, speech far under the waker (TV, people across the
            # room) is kept out too: Sophon would stop for it.
            nf = self.near_floor()
            if self.gate is not None:
                self.gate.near_floor = 10 ** (nf / 20) if playing and nf is not None else 0.0
            # what beats the echo by the user's level is them talking over it
            # (before the first utterance the waker's level is not known: 0)
            self.echo.sup.user_floor = 10 ** (nf / 20) if nf is not None else 0.0
            if playing and self.stretch is not None:
                x = np.frombuffer(pcm[: len(pcm) // 2 * 2], "<i2").astype(np.float32) / 32768
                if x.size:
                    self.stretch["lv"].append(float(np.sqrt((x * x).mean())))  # echo_report: the echo before removal
            elif not playing and self.stretch is not None:
                self.echo_report("played out")
            await self.forward(self.echo.process(pcm, now), raw=pcm)
            return
        if playing:
            # the device is playing the reply: not to Sophon (echo), only
            # listen for the user talking over it (echoMode 0: the local
            # detector, the fallback)
            if self.detect_barge(pcm, now):
                await self.barge_in(now)
            return
        if self.stretch is not None:
            self.echo_report("played out")
        await self.forward(pcm)

    async def forward(self, pcm: bytes, raw: Optional[bytes] = None) -> None:
        """Mic audio to Sophon (whole UP_CHUNKs, through the gate). raw:
        the same audio before the echo remover, whose level is what the
        addressee rule compares (the user's level at the mic, not what is
        left of it after the echo was taken out)."""
        self.micbuf += pcm
        r = raw if raw is not None else pcm
        self.rawbuf += r[: len(r) // 2 * 2]  # whole samples (aligned with micbuf)
        if self.up is None:
            # the session is still opening: hold (bounded: connect_timeout of audio)
            keep = int(self.connect_timeout * IN_RATE * 2) // UP_CHUNK * UP_CHUNK + UP_CHUNK
            if len(self.micbuf) > keep:
                self.micbuf = self.micbuf[-keep:]
            if len(self.rawbuf) > keep:
                self.rawbuf = self.rawbuf[-keep:]
            return
        n = len(self.micbuf) // UP_CHUNK * UP_CHUNK
        if n == 0:
            return
        out, self.micbuf = self.micbuf[:n], self.micbuf[n:]
        raw, self.rawbuf = self.rawbuf[:n], self.rawbuf[n:]
        if self.gate is None:  # audio before start_conversation made one
            self.gate = NoiseGate(self.gate_p, self.gate_target, self.gate_hang)
        out = self.gate.process(out)
        x = np.frombuffer(raw[: len(raw) // 2 * 2], "<i2").astype(np.float32) / 32768
        F_ = NoiseGate.FRAME
        for k in range(x.size // F_):
            f = x[k * F_:(k + 1) * F_]
            self.raw_q.append(float(np.sqrt((f * f).mean())))
        y = np.frombuffer(out, "<i2").astype(np.float32)
        frames = []
        for k, (rms, gain, speech) in enumerate(self.gate.trace):
            # the raw level of the frame the gate let out (its delay line)
            if len(self.raw_q) > NoiseGate.LOOKAHEAD:
                rms = self.raw_q.popleft()
            frames.append((y[k * F_:(k + 1) * F_], speech, (rms, gain)))
        if self.speakers is not None:
            # only the waker's speech goes on; anyone else's becomes the floor
            frames = await self.speakers.process(frames, self.playing_now)
        else:
            frames = [(f, meta, False) for f, _, meta in frames]
        if not frames:
            return
        ms = self.sent_ms
        for f, (rms, gain), replaced in frames:
            self.mic_trace.append((ms, self.gate_target if replaced else rms, 0.0 if replaced else gain))
            ms += f.size / IN_RATE * 1000
        out = np.clip(np.concatenate([f for f, _, _ in frames]), -32768, 32767).astype("<i2").tobytes()
        await self.up_send({"type": "input_audio_buffer.append", "audio": base64.b64encode(out).decode()})
        self.sent_ms = ms
        if self.overheard and self.classify(self.sent_ms - 300, self.sent_ms, "", learn=False, loudest=True):
            # an utterance that started soft (taken for room talk) has
            # reached the user's level: theirs, a turn from its start
            log.info("%s overheard speech rose to the waker's level: a turn", self.peer)
            await self.begin_speech(self.overheard_ms)
        self.sent_marks.append((self.sent_ms, time.monotonic()))
        del self.sent_marks[:-2000]


class Limits:
    """Per source address: open connections and recent wakes."""

    def __init__(self, max_conns: int = MAX_CONNS):
        self.max_conns = max_conns
        self.conns: dict[str, int] = {}
        self.wakes: dict[str, deque] = {}
        self.current: dict[str, "Device"] = {}  # the source's newest connection: its only conversation


async def handle(bridge, req: web.Request, opts: Optional[dict] = None,
                 limits: Optional[Limits] = None) -> web.StreamResponse:
    """A device connection; the caller has checked its token."""
    peer = req.remote or "?"
    limits = limits or Limits()
    if limits.conns.get(peer, 0) >= limits.max_conns:
        log.warning("device %s: more than %d connections, refused", peer, limits.max_conns)
        return web.json_response({"error": "too many connections"}, status=429)
    limits.conns[peer] = limits.conns.get(peer, 0) + 1
    try:
        ws = web.WebSocketResponse(max_msg_size=MAX_MSG, heartbeat=20)
        await ws.prepare(req)
        d = Device(bridge, ws, peer, opts, wakes=limits.wakes.setdefault(peer, deque()))
        log.info("device %s connected", peer)
        old = limits.current.get(peer)
        limits.current[peer] = d
        if old is not None and old.conv_open:
            # one conversation per device: a reconnect replaces the old one
            await old.end_conversation("replaced by a new connection", notify=False)
        await ws.send_str(compact({"type": "hello", "follow_up_ms": int(d.conv_idle * 1000)}))
        await ws.send_str(phase("idle"))
        try:
            async for m in ws:
                if m.type == WSMsgType.BINARY:
                    await d.on_mic(m.data)
                elif m.type == WSMsgType.TEXT:
                    await d.on_text(m.data)
        finally:
            d.conv_open = False
            d.cancel_timers()
            d.close_upstream()
            for t in list(d.bg):
                t.cancel()
            if limits.current.get(peer) is d:
                del limits.current[peer]
            log.info("device %s disconnected (%s)", peer, ws.exception() or ws.close_code)
    finally:
        limits.conns[peer] -= 1
        if limits.conns[peer] <= 0:
            del limits.conns[peer]
    return ws
