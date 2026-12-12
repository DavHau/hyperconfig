"""va_client shim: a Home Assistant Voice PE running the va_client firmware
(TristanBrotherton/voicepe-realtime-firmware, esphome/components/va_client)
talks to Sophon through the bridge's session rules (./bridge.py).

The device protocol (that repo's va_client.cpp):
  device -> us: binary = mic PCM16 mono 16 kHz in 16 ms frames (only while
    its mic gate is open: from the wake until we send phase "replying");
    text = {"type":"start"} once per connection, {"type":"wake",...} on
    every wake word, {"type":"interrupt","reason":...} (stop word, its 12 s
    no-speech watchdog, a wake over a reply), {"type":"flush"},
    {"type":"turn_metrics",...} (its own timings: logged).
  us -> device: {"type":"hello","follow_up_ms":N}; phases
    {"type":"phase","value":"listening|thinking|replying|idle"} drive its LED
    ring, the mic gate ("replying" closes it) and the no-speech watchdog
    (any phase cancels it); binary = reply PCM16 mono 24 kHz, at most 4800
    bytes per frame. No utt_* framing: the device then uses legacy framing.
  The firmware finds every key by SUBSTRING ('"value":"replying"', no
  space), so everything we send is compact JSON (send_json below): with
  json.dumps' default '": "' the device saw no phase at all, kept its mic
  open through the reply (Sophon heard itself and answered again) and its
  watchdog sent interrupt(no_speech) 12 s after every wake.

Sophon's side is the OpenAI Realtime protocol, with the same forced
instructions and the one tool ask_hermes as every bridge session.
  - One FRESH Sophon session per wake, closed when the turn is over: a
    question never sees the previous one (a kept session answered a later
    question from the earlier result, without asking) and nothing can be
    spoken after the turn.
  - Mic audio goes up at 16 kHz (input format rate 16000: no resampling on
    either side) in whole 20 ms frames: the Live gateway's speech detector
    reads only whole 20 ms frames of each append, so the device's 16 ms
    frames gave no speech_started / speech_stopped at all.
  - Mic audio is forwarded only until the reply starts (as the firmware's
    gate), so the reply can't come back in as a new question.
  - One answer per wake: the turn ends (phase idle, session closed) once
    the answer is done; a lead-in ("Let me check.") keeps it open while the
    tool runs.
"""

from __future__ import annotations

import asyncio
import base64
import json
import logging
import re
import time
from typing import Optional

from aiohttp import ClientSession, UnixConnector, WSMsgType, web

log = logging.getLogger("voice-sophon.device")

IN_RATE = 16000
OUT_RATE = 24000
FRAME = 4800  # the device's largest binary frame
UP_CHUNK = 1280  # 40 ms of 16 kHz PCM16: whole 20 ms frames for Sophon's speech detector
# After a response.done with nothing else open, the turn ends after this
# long (another response or a tool call within it keeps the turn open).
IDLE_GRACE = 1.5
# ... unless that response was only the lead-in Sophon speaks before a tool
# call: its ask_hermes call (or, when Sophon's back office answers without
# one, the answer) follows. Wait this long for it.
LEADIN_WAIT = 8.0
# A tool result went up and no answer has started after this long: give up
# (the LED must not hang).
ANSWER_WAIT = 15.0
# Silence sent ahead of the mic audio of each session: the Live gateway's
# speech detector takes its noise floor from the audio it has seen, so a
# question that starts with the very first frames (no room noise before
# it) set the floor to speech level and was never detected.
PRIME_MS = 500
TURN_MAX = 90.0  # a turn ends after this long whatever Sophon does
LEADIN_RE = re.compile(r"^\W*(let me (check|see|look)|one moment|hold on|just a (moment|sec)|我查一下|让我)\W*\w{0,12}\W*$",
                       re.I)


def compact(ev: dict) -> str:
    """The device parses by substring: no spaces after ':' and ','."""
    return json.dumps(ev, separators=(",", ":"), ensure_ascii=False)


def phase(value: str) -> str:
    return compact({"type": "phase", "value": value})


def is_leadin(text: str) -> bool:
    return bool(LEADIN_RE.match((text or "").strip()))


class Device:
    """One device connection (va_client) and the Sophon session of its turn."""

    def __init__(self, bridge, ws: web.WebSocketResponse, peer: str, idle_grace: float = IDLE_GRACE,
                 leadin_wait: float = LEADIN_WAIT, answer_wait: float = ANSWER_WAIT):
        self.b = bridge
        self.ws = ws
        self.peer = peer
        self.idle_grace = idle_grace
        self.leadin_wait = leadin_wait
        self.answer_wait = answer_wait
        self.http: Optional[ClientSession] = None
        self.up = None
        self.up_task: Optional[asyncio.Task] = None
        self.idle_timer: Optional[asyncio.TimerHandle] = None
        self.cap_timer: Optional[asyncio.TimerHandle] = None
        self.pending: set[asyncio.Task] = set()
        self.closing: set[asyncio.Task] = set()
        self.new_turn()

    def new_turn(self) -> None:
        self.turn_open = False  # a wake opened a turn that has not ended yet
        self.mic_open = False  # mic audio goes up (wake .. first reply audio)
        self.micbuf = b""
        self.open_calls = 0  # tool calls without a result yet
        self.awaiting_answer = False  # a result went up; its answer hasn't started
        self.open_resp = 0
        self.replying = False
        self.resp_text = ""
        self.resp_audio = False
        self.answered = False  # an answer (not a lead-in) was spoken this turn
        self.listening_sent = False
        self.answer_resp = False  # the open response follows a tool result: the answer
        self.resp_t_audio: Optional[float] = None  # first audio of the open response
        self.n_resp = 0
        self.audio_out = 0
        self.sent_ms = 0.0  # mic audio sent up in this session (ms)
        self.sent_marks: list[tuple[float, float]] = []  # (sent_ms after an append, monotonic time)
        self.t = {}  # monotonic times of this turn's events

    # --- the Sophon side -------------------------------------------------
    async def open_upstream(self) -> bool:
        conn = UnixConnector(path=self.b.upstream_socket) if self.b.upstream_socket else None
        self.http = ClientSession(connector=conn)
        try:
            self.up = await self.http.ws_connect(self.b.upstream, max_msg_size=0, heartbeat=20)
        except Exception as e:
            log.warning("%s upstream unreachable: %s", self.peer, e)
            await self.http.close()
            self.http = self.up = None
            await self.send_text(compact({"type": "error", "audible": True, "error": "voice engine unreachable"}))
            return False
        await self.up.send_json(self.b.session_update({"audio": {
            "input": {"format": {"type": "audio/pcm", "rate": IN_RATE}},
            "output": {"format": {"type": "audio/pcm", "rate": OUT_RATE}}}}))
        n = PRIME_MS * IN_RATE // 1000 * 2
        await self.up.send_json({"type": "input_audio_buffer.append", "audio": base64.b64encode(b"\0" * n).decode()})
        self.sent_ms += PRIME_MS
        self.sent_marks.append((self.sent_ms, time.monotonic()))
        self.up_task = asyncio.ensure_future(self.up_to_device(self.up))
        self.mark("open")
        log.info("%s sophon session open, %s after wake", self.peer, self.since("open", "wake"))
        return True

    def close_upstream(self) -> None:
        """Detach the session and close it in the background (a new wake
        must not wait for the old session's close handshake)."""
        for t in list(self.pending):
            t.cancel()
        self.pending.clear()
        up, http, task = self.up, self.http, self.up_task
        self.up = self.http = self.up_task = None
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

    # --- the device side -------------------------------------------------
    async def send_text(self, s: str) -> None:
        if not self.ws.closed:
            await self.ws.send_str(s)

    async def send_pcm(self, pcm: bytes) -> None:
        for i in range(0, len(pcm), FRAME):
            if self.ws.closed:
                return
            await self.ws.send_bytes(pcm[i:i + FRAME])

    # --- timings ----------------------------------------------------------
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

    # --- the turn ---------------------------------------------------------
    def cancel_idle(self) -> None:
        if self.idle_timer is not None:
            self.idle_timer.cancel()
            self.idle_timer = None

    def schedule_idle(self, delay: float) -> None:
        self.cancel_idle()
        loop = asyncio.get_running_loop()
        self.idle_timer = loop.call_later(delay, lambda: asyncio.ensure_future(self.end_turn("idle")))

    def busy(self) -> bool:
        return self.open_resp > 0 or self.open_calls > 0 or self.awaiting_answer

    def maybe_idle(self, leadin: bool) -> None:
        if self.awaiting_answer and self.open_resp <= 0 and self.open_calls == 0:
            self.schedule_idle(self.answer_wait)
        elif not self.busy():
            self.schedule_idle(self.leadin_wait if leadin and not self.answered else self.idle_grace)

    async def end_turn(self, why: str) -> None:
        self.idle_timer = None
        if not self.turn_open:
            return
        if why == "timeout":
            await self.up_send({"type": "response.cancel"})
        elif why == "idle" and self.busy() and not (self.awaiting_answer and self.open_calls == 0 and self.open_resp <= 0):
            return
        self.turn_open = False
        self.mic_open = False
        log.info("%s turn done (%s): %d response(s), %d bytes of reply audio; wake -> speech end %s, speech end -> "
                 "first audio %s, tool call %s, ask_hermes result %s, answer audio %s", self.peer, why, self.n_resp,
                 self.audio_out, self.since("speech_end", "wake"), self.since("first_audio"), self.since("tool_call"),
                 self.since("tool_result"), self.since("answer_audio"))
        # The LED and mic gate go back to rest. Not after the device's own
        # interrupt: it is at rest already, and a wake follows a "residual"
        # interrupt at once; an idle arriving after that wake would close
        # the new turn's mic (va_client opens a 0 ms follow-up window).
        if why != "interrupt":
            await self.send_text(phase("idle"))
        self.replying = False
        self.close_upstream()

    async def answer(self, call_id: str, name: str, args: str) -> None:
        t0 = time.monotonic()
        out = await self.b.tool_output(name, args)
        log.info("%s ask_hermes result after %d ms: %r", self.peer, int((time.monotonic() - t0) * 1000), out[:160])
        self.mark("tool_result")
        self.open_calls -= 1
        self.awaiting_answer = True
        await self.up_send({"type": "conversation.item.create",
                            "item": {"type": "function_call_output", "call_id": call_id, "output": out}})
        self.maybe_idle(False)  # its answer must start within answer_wait
        # Sophon answers a result by itself; response.create is for clients
        # of plain OpenAI Realtime (Sophon's realtime face ignores it while
        # its back office waits for this result).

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
            await self.end_turn("engine closed")

    async def on_upstream(self, ev: dict) -> None:
        if not self.turn_open:
            return
        t = ev.get("type", "")
        if t == "input_audio_buffer.speech_started":
            self.mark("speech_start")
            log.info("%s speech started, %s after wake", self.peer, self.since("speech_start", "wake"))
            if not self.busy():
                self.cancel_idle()  # still talking
            if not self.replying:
                self.listening_sent = True
                await self.send_text(phase("listening"))
        elif t == "input_audio_buffer.speech_stopped":
            end_ms = ev.get("audio_end_ms")
            at = self.time_of_audio(float(end_ms)) if isinstance(end_ms, (int, float)) else None
            self.t["speech_end"] = at if at is not None else time.monotonic()
            log.info("%s speech stopped (audio %s ms, %d ms ago)", self.peer, end_ms,
                     int((time.monotonic() - self.t["speech_end"]) * 1000))
            if not self.replying:
                await self.send_text(phase("thinking"))
            if not self.busy():
                self.schedule_idle(self.answer_wait)  # Sophon must answer: the turn can't hang
        elif t == "response.created":
            self.cancel_idle()
            self.open_resp += 1
            self.n_resp += 1
            self.resp_text = ""
            self.resp_audio = False
            self.resp_t_audio = None
            self.answer_resp = self.awaiting_answer
            self.awaiting_answer = False
        elif t in ("response.output_audio.delta", "response.audio.delta"):
            pcm = base64.b64decode(ev.get("delta") or "")
            if not pcm:
                return
            if self.answered and not self.answer_resp and not self.resp_audio:
                # One answer per wake: speech after the answer that answers
                # no tool result of ours is not played.
                log.info("%s extra speech after the answer: cancelled", self.peer)
                await self.up_send({"type": "response.cancel"})
                await self.end_turn("answered")
                return
            if not self.replying:
                self.replying = True
                self.mic_open = False  # as the firmware's gate: the reply must not come back in
                self.micbuf = b""
                if not self.listening_sent:
                    # "listening" lifts the device's drop of reply audio after
                    # a stop / a wake over a reply (legacy framing): without
                    # it this reply would be dropped.
                    self.listening_sent = True
                    await self.send_text(phase("listening"))
                await self.send_text(phase("replying"))
            if "first_audio" not in self.t:
                self.mark("first_audio")
                log.info("%s first reply audio, %s after speech end", self.peer, self.since("first_audio"))
            if not self.resp_audio:
                self.resp_audio = True
                self.resp_t_audio = time.monotonic()
                if self.answer_resp and "answer_audio" not in self.t:
                    self.mark("answer_audio")
                    log.info("%s answer audio, %s after speech end", self.peer, self.since("answer_audio"))
            self.audio_out += len(pcm)
            await self.send_pcm(pcm)
        elif t in ("response.output_audio_transcript.delta", "response.audio_transcript.delta"):
            self.resp_text += str(ev.get("delta") or "")
        elif t == "response.function_call_arguments.done":
            self.cancel_idle()
            self.mark("tool_call")
            self.answered = False  # its answer is still to come
            log.info("%s tool call %s %s", self.peer, ev.get("name"), str(ev.get("arguments"))[:160])
            self.open_calls += 1
            task = asyncio.ensure_future(self.answer(str(ev.get("call_id") or ""), ev.get("name") or "", ev.get("arguments") or ""))
            self.pending.add(task)
            task.add_done_callback(self.pending.discard)
        elif t.endswith("transcription.completed") or t.endswith("transcript.done") or t.endswith("transcription.done"):
            if t.endswith("transcript.done") and ev.get("transcript"):
                self.resp_text = str(ev.get("transcript"))
            log.info("%s %s: %r", self.peer, t, str(ev.get("transcript") or "")[:200])
        elif t == "response.done":
            self.open_resp = max(0, self.open_resp - 1)
            text = self.resp_text
            leadin = self.resp_audio and not self.answer_resp and is_leadin(text)
            if self.resp_audio and not leadin:
                self.answered = True
                if "answer_audio" not in self.t:
                    # an answer without a tool call of ours (small talk, or
                    # Sophon's back office answered by itself)
                    self.mark("answer_audio", self.resp_t_audio)
            self.maybe_idle(leadin)
        elif t == "error":
            log.warning("%s engine error: %s", self.peer, str(ev.get("error"))[:300])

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
            self.cancel_idle()
            self.close_upstream()  # a fresh session per wake
            self.new_turn()
            self.mark("wake")
            if self.cap_timer is not None:
                self.cap_timer.cancel()
            if await self.open_upstream():
                self.turn_open = True
                up = self.up
                self.cap_timer = asyncio.get_running_loop().call_later(
                    TURN_MAX, lambda: asyncio.ensure_future(self.end_turn("timeout")) if self.up is up else None)
                self.mic_open = True
        elif t == "interrupt":
            log.info("%s interrupt (%s)", self.peer, ev.get("reason"))
            if self.turn_open:
                if self.open_resp > 0:
                    await self.up_send({"type": "response.cancel"})
                await self.end_turn("interrupt")
            self.close_upstream()
        elif t == "flush":
            self.micbuf = b""
            await self.up_send({"type": "input_audio_buffer.clear"})
        elif t == "start":
            log.info("%s device start: %s", self.peer, msg[:300])
        elif t == "turn_metrics":
            log.info("%s device metrics: %s", self.peer, msg[:400])
        else:
            log.debug("%s device %s", self.peer, msg[:200])

    async def on_mic(self, pcm: bytes) -> None:
        if not self.mic_open or self.up is None:
            return  # outside a turn, or the reply has started: dropped
        self.micbuf += pcm
        n = len(self.micbuf) // UP_CHUNK * UP_CHUNK
        if n == 0:
            return
        out, self.micbuf = self.micbuf[:n], self.micbuf[n:]
        await self.up_send({"type": "input_audio_buffer.append", "audio": base64.b64encode(out).decode()})
        self.sent_ms += n / 2 / IN_RATE * 1000
        self.sent_marks.append((self.sent_ms, time.monotonic()))


async def handle(bridge, req: web.Request, idle_grace: float = IDLE_GRACE, leadin_wait: float = LEADIN_WAIT,
                 answer_wait: float = ANSWER_WAIT) -> web.StreamResponse:
    """A device connection; the caller has checked its token."""
    peer = req.remote or "?"
    ws = web.WebSocketResponse(max_msg_size=0, heartbeat=20)
    await ws.prepare(req)
    d = Device(bridge, ws, peer, idle_grace, leadin_wait, answer_wait)
    log.info("device %s connected", peer)
    await ws.send_str(compact({"type": "hello", "follow_up_ms": 0}))
    await ws.send_str(phase("idle"))
    try:
        async for m in ws:
            if m.type == WSMsgType.BINARY:
                await d.on_mic(m.data)
            elif m.type == WSMsgType.TEXT:
                await d.on_text(m.data)
    finally:
        d.cancel_idle()
        if d.cap_timer is not None:
            d.cap_timer.cancel()
        d.turn_open = False
        d.close_upstream()
        log.info("device %s disconnected", peer)
    return ws
