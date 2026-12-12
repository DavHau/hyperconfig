"""va_client shim: a Home Assistant Voice PE running the va_client firmware
(TristanBrotherton/voicepe-realtime-firmware, esphome/components/va_client)
talks to Sophon through the bridge's session rules (./bridge.py).

The device protocol (that repo's docs/device-protocol.md and va_client.cpp):
  device -> us: binary = mic PCM16 mono 16 kHz (only while its mic is open:
    from the wake until we send phase "replying"); text = {"type":"start"}
    once per connection, {"type":"wake",...} on every wake word,
    {"type":"interrupt","reason":...} (stop word, button, ...),
    {"type":"flush"}, turn metrics and others (logged, ignored).
  us -> device: {"type":"hello","follow_up_ms":N}; phases
    {"type":"phase","value":"listening|thinking|replying|idle"} drive its LED
    ring, the mic gate and the 12 s no-speech watchdog (cancelled by
    "listening"); binary = reply PCM16 mono 24 kHz, at most 4800 bytes per
    frame. No utt_* framing: the device then uses legacy framing.

Sophon's side is the OpenAI Realtime protocol (24 kHz pcm16), with the same
forced instructions and the one tool ask_hermes as every bridge session. One
Sophon session per conversation: opened on the wake, closed after
`idleClose` seconds without a turn, so an idle device holds no engine slot.
"""

from __future__ import annotations

import asyncio
import base64
import json
import logging
import time
from typing import Optional

import numpy as np
from aiohttp import ClientSession, UnixConnector, WSMsgType, web

log = logging.getLogger("voice-sophon.device")

IN_RATE = 16000
OUT_RATE = 24000
FRAME = 4800  # the device's largest binary frame
# Sophon's lead-in ("Let me check.") ends with response.done about a second
# BEFORE its ask_hermes call arrives: idle (which closes the device's turn)
# waits this long with nothing open. The device is still playing the
# lead-in's audio meanwhile, so the wait costs nothing audible.
IDLE_GRACE = 2.5


class Resampler:
    """Stateful linear 16 kHz -> 24 kHz for a stream of int16 chunks."""

    def __init__(self, src: int = IN_RATE, dst: int = OUT_RATE):
        self.step = src / dst
        self.pos = 0.0  # next output position, in input samples, relative to `prev`
        self.prev = np.zeros(1, np.float32)  # last input sample of the previous chunk

    def __call__(self, pcm: bytes) -> bytes:
        x = np.frombuffer(pcm[: len(pcm) // 2 * 2], "<i2").astype(np.float32)
        if x.size == 0:
            return b""
        buf = np.concatenate([self.prev, x])  # buf[0] = previous chunk's last sample
        last = buf.size - 1
        n = int(np.floor((last - self.pos) / self.step)) + 1 if self.pos <= last else 0
        t = self.pos + self.step * np.arange(n)
        y = np.interp(t, np.arange(buf.size), buf)
        self.pos = self.pos + self.step * n - last
        self.prev = buf[-1:]
        return np.clip(np.round(y), -32768, 32767).astype("<i2").tobytes()


def phase(value: str) -> str:
    return json.dumps({"type": "phase", "value": value})


class Device:
    """One device connection (va_client) and its current Sophon session."""

    def __init__(self, bridge, ws: web.WebSocketResponse, peer: str, idle_close: float,
                 idle_grace: float = IDLE_GRACE):
        self.b = bridge
        self.ws = ws
        self.peer = peer
        self.idle_close = idle_close
        self.http: Optional[ClientSession] = None
        self.up = None
        self.up_task: Optional[asyncio.Task] = None
        self.close_timer: Optional[asyncio.TimerHandle] = None
        self.idle_timer: Optional[asyncio.TimerHandle] = None
        self.idle_grace = idle_grace
        self.resample = Resampler()
        self.pending: set[asyncio.Task] = set()
        self.open_calls = 0  # tool calls without a result yet
        self.awaiting_answer = False  # a result went up; its answer hasn't started
        self.open_resp = 0
        self.replying = False
        self.t_wake = 0.0
        self.t_stop = 0.0
        self.first_audio_logged = False
        self.audio_out = 0

    # --- the Sophon side -------------------------------------------------
    async def ensure_upstream(self) -> bool:
        if self.up is not None and not self.up.closed:
            return True
        conn = UnixConnector(path=self.b.upstream_socket) if self.b.upstream_socket else None
        self.http = ClientSession(connector=conn)
        try:
            self.up = await self.http.ws_connect(self.b.upstream, max_msg_size=0, heartbeat=20)
        except Exception as e:
            log.warning("%s upstream unreachable: %s", self.peer, e)
            await self.http.close()
            self.http = self.up = None
            await self.send_text(json.dumps({"type": "error", "audible": True, "error": "voice engine unreachable"}))
            return False
        fmt = {"type": "audio/pcm", "rate": OUT_RATE}
        await self.up.send_json(self.b.session_update({"audio": {"input": {"format": fmt}, "output": {"format": fmt}}}))
        self.reset_turn_state()
        self.up_task = asyncio.ensure_future(self.up_to_device(self.up))
        log.info("%s sophon session open", self.peer)
        return True

    def reset_turn_state(self) -> None:
        self.open_calls = 0
        self.awaiting_answer = False
        self.open_resp = 0
        self.replying = False

    async def close_upstream(self) -> None:
        for t in list(self.pending):
            t.cancel()
        if self.up_task is not None:
            self.up_task.cancel()
            self.up_task = None
        if self.up is not None:
            await self.up.close()
            self.up = None
            log.info("%s sophon session closed", self.peer)
        if self.http is not None:
            await self.http.close()
            self.http = None

    def arm_close(self) -> None:
        self.disarm_close()
        loop = asyncio.get_running_loop()
        self.close_timer = loop.call_later(self.idle_close, lambda: asyncio.ensure_future(self.close_upstream()))

    def disarm_close(self) -> None:
        if self.close_timer is not None:
            self.close_timer.cancel()
            self.close_timer = None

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

    def ms(self, t0: float) -> int:
        return int((time.monotonic() - t0) * 1000) if t0 else -1

    def busy(self) -> None:
        """Something is under way again: no idle, no session close."""
        if self.idle_timer is not None:
            self.idle_timer.cancel()
            self.idle_timer = None
        self.disarm_close()

    async def maybe_idle(self) -> None:
        if self.open_resp <= 0 and self.open_calls == 0 and not self.awaiting_answer:
            self.busy()
            loop = asyncio.get_running_loop()
            self.idle_timer = loop.call_later(self.idle_grace, lambda: asyncio.ensure_future(self.go_idle()))

    async def go_idle(self) -> None:
        self.idle_timer = None
        if self.open_resp <= 0 and self.open_calls == 0 and not self.awaiting_answer:
            log.info("%s turn done: %d bytes of reply audio, %d ms after speech end", self.peer, self.audio_out,
                     self.ms(self.t_stop))
            self.replying = False
            await self.send_text(phase("idle"))
            self.arm_close()

    async def answer(self, call_id: str, name: str, args: str) -> None:
        t0 = time.monotonic()
        out = await self.b.tool_output(name, args)
        log.info("%s ask_hermes result after %d ms: %r", self.peer, self.ms(t0), out[:160])
        self.open_calls -= 1
        self.awaiting_answer = True
        await self.up_send({"type": "conversation.item.create",
                            "item": {"type": "function_call_output", "call_id": call_id, "output": out}})

    async def up_to_device(self, up) -> None:
        try:
            async for m in up:
                if m.type != WSMsgType.TEXT:
                    continue
                try:
                    ev = json.loads(m.data)
                except ValueError:
                    continue
                if isinstance(ev, dict):
                    await self.on_upstream(ev)
        except asyncio.CancelledError:
            raise
        except Exception as e:  # a broken device socket must not kill the loop silently
            log.warning("%s upstream loop: %s", self.peer, e)
        if self.up is up:
            log.info("%s sophon session ended by the engine", self.peer)
            self.up = None
            if self.replying or self.open_resp > 0:
                await self.send_text(phase("idle"))
            self.reset_turn_state()

    async def on_upstream(self, ev: dict) -> None:
        t = ev.get("type", "")
        if t == "input_audio_buffer.speech_started":
            log.info("%s speech started (%d ms after wake)", self.peer, self.ms(self.t_wake))
            self.busy()
            await self.send_text(phase("listening"))
        elif t == "input_audio_buffer.speech_stopped":
            self.t_stop = time.monotonic()
            self.audio_out = 0
            self.first_audio_logged = False
            log.info("%s speech stopped", self.peer)
            await self.send_text(phase("thinking"))
        elif t == "response.created":
            self.busy()
            self.open_resp += 1
            self.awaiting_answer = False
        elif t in ("response.output_audio.delta", "response.audio.delta"):
            pcm = base64.b64decode(ev.get("delta") or "")
            if not self.replying:
                self.replying = True
                await self.send_text(phase("replying"))
            if not self.first_audio_logged:
                self.first_audio_logged = True
                log.info("%s first reply audio %d ms after speech end", self.peer, self.ms(self.t_stop))
            self.audio_out += len(pcm)
            await self.send_pcm(pcm)
        elif t == "response.function_call_arguments.done":
            log.info("%s tool call %s %s", self.peer, ev.get("name"), str(ev.get("arguments"))[:160])
            self.busy()
            self.open_calls += 1
            task = asyncio.ensure_future(self.answer(str(ev.get("call_id") or ""), ev.get("name") or "", ev.get("arguments") or ""))
            self.pending.add(task)
            task.add_done_callback(self.pending.discard)
        elif t.endswith("transcription.completed") or t.endswith("transcript.done") or t.endswith("transcription.done"):
            log.info("%s %s: %r", self.peer, t, str(ev.get("transcript") or "")[:200])
        elif t == "response.done":
            self.open_resp -= 1
            await self.maybe_idle()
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
            self.t_wake = time.monotonic()
            log.info("%s wake (%s %s)", self.peer, ev.get("src"), ev.get("model"))
            self.busy()
            if await self.ensure_upstream():
                if self.open_resp > 0:
                    await self.up_send({"type": "response.cancel"})
                await self.up_send({"type": "input_audio_buffer.clear"})
                self.reset_turn_state()
        elif t == "interrupt":
            log.info("%s interrupt (%s)", self.peer, ev.get("reason"))
            if self.open_resp > 0:
                await self.up_send({"type": "response.cancel"})
            self.reset_turn_state()
            self.arm_close()
        elif t == "flush":
            await self.up_send({"type": "input_audio_buffer.clear"})
        elif t == "start":
            log.info("%s device start: %s", self.peer, msg[:300])
        else:
            log.debug("%s device %s", self.peer, msg[:200])

    async def on_mic(self, pcm: bytes) -> None:
        if self.up is None:
            return  # mic audio outside a session (no wake seen): dropped
        out = self.resample(pcm)
        if out:
            await self.up_send({"type": "input_audio_buffer.append", "audio": base64.b64encode(out).decode()})


async def handle(bridge, req: web.Request, idle_close: float, idle_grace: float = IDLE_GRACE) -> web.StreamResponse:
    """A device connection; the caller has checked its token."""
    peer = req.remote or "?"
    ws = web.WebSocketResponse(max_msg_size=0, heartbeat=20)
    await ws.prepare(req)
    d = Device(bridge, ws, peer, idle_close, idle_grace)
    log.info("device %s connected", peer)
    await ws.send_str(json.dumps({"type": "hello", "follow_up_ms": 0}))
    await ws.send_str(phase("idle"))
    try:
        async for m in ws:
            if m.type == WSMsgType.BINARY:
                await d.on_mic(m.data)
            elif m.type == WSMsgType.TEXT:
                await d.on_text(m.data)
    finally:
        d.busy()
        await d.close_upstream()
        log.info("device %s disconnected", peer)
    return ws
