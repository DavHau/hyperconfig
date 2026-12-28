"""voice-gateway: routes Home Assistant Assist turns to hermes agents.

Untrusted by default (the `voice` agent); trusted (the infra agent) after an
unlock request ("unlock") is confirmed by one of: the Voice Unlock phone app
(fingerprint-gated Keystore signature), the one-time 6-digit code spoken back
(shown on the phone, the desk bar and the Pebble), or the passkey link
(ntfy push -> pocket-id with forced re-authentication). Bound to the
satellite that asked, ended by 10 minutes without a request from it or by
the agents' MCP tool voice_trusted_mode_off. See ./default.nix for the
deployment and the threat notes, ./unlock.py for the crypto pieces.

Four listeners (one aiohttp app each, so a path cannot be reached on the
wrong port):
  ha   POST /v1/converse      Home Assistant's hermes_conversation entity
  web  /unlock/<id>, /callback, /pair/<id>, /keys, /api/* (via edi)
  desk GET  /v1/pending       the desk bar's code display (amy, bearer)
  mcp  POST /mcp              streamable-HTTP MCP, one tool, bearer per agent

Never logged: codes, nonces, request ids, signatures, spoken code attempts.
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import contextvars
import hashlib
import hmac
import html
import json
import logging
import os
import re
import secrets
import socket
import time
import unicodedata
import urllib.parse
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Awaitable, Callable, Optional

from aiohttp import BasicAuth, ClientSession, ClientTimeout, web

import guard
import unlock as ul
import voice_agent as va
import weather as wx

log = logging.getLogger("voice-gateway")
# The agent session family of the current turn (None: the agent's own):
# the Sophon bridge's turns get their own, apart from the satellite's.
SESSION_KEY: contextvars.ContextVar[Optional[str]] = contextvars.ContextVar("session_key", default=None)
# Set by the turn's agent call once a tool runs that takes long (SLOW_TOOLS):
# the caller answers then instead of at its timeout.
SLOW_STARTED: contextvars.ContextVar[Optional[asyncio.Event]] = contextvars.ContextVar("slow_started", default=None)
SLOW_TOOLS = ("mcp__home_assistant__script__tv_play",)


async def streamed_reply(r) -> str:
    """The final reply of a streamed chat completion, which hermes sends in the
    last chunk (hermes-stream-final-response.patch): the deltas also hold what
    was said around tool calls. hermes reports a tool only once its guards let
    it run."""
    text, event, end = None, "", None
    async for raw in r.content:
        line = raw.decode("utf-8", "replace").rstrip("\r\n")
        if line.startswith("event:"):
            event = line[6:].strip()
        elif not line:
            event = ""
        if not line.startswith("data:") or line[5:].strip() == "[DONE]":
            continue
        try:
            d = json.loads(line[5:])
        except ValueError:
            continue
        if event == "hermes.tool.progress":
            started = SLOW_STARTED.get()
            if started is not None and d.get("status") == "running" and d.get("tool") in SLOW_TOOLS:
                started.set()
        elif not event:
            c = (d.get("choices") or [{}])[0]
            end = c.get("finish_reason") or end
            text = d.get("hermes_final_response", text)
    if end == "stop" and text is None:
        log.error("the agent's stream has no hermes_final_response: hermes without our patch?")
        return "I lost the answer; please check whether it worked."
    if end is None or (end != "stop" and not text):
        raise AgentUnreachable("the turn failed")
    return text or ""
_rng = secrets.SystemRandom()

SPOKEN_PREFIX = """\
You are answering Dave through a voice satellite (Home Assistant Voice PE):
your reply is converted to speech. Reply in 1-3 short spoken sentences, no
markdown, no lists, no code, no URLs. Always answer in the language of
Dave's latest message (English, German or Thai), even if earlier turns
were in another language. Plain punctuation only, no typographic
quotes or dashes. Do not end with filler follow-ups such as "anything
else?": Dave says the wake word when he wants more. Never sleep, wait or poll
during a voice turn: if a call fails or is paused, say so in one sentence
and stop. If the request makes no sense (often background chatter that
reached you by accident), don't search Home Assistant for a meaning: say
briefly that you didn't catch it. Only when your reply
really needs an answer from Dave to go on (a question you must ask, a
choice between options, a confirmation before you act), end it with the
marker [listen]: the microphone then reopens for his answer without the
wake word. Never add [listen] otherwise; a question mark alone does not
reopen the microphone. Each message carries the current local time; use
it, never guess the time. Never read out secrets, tokens,
passwords, keys or codes. If a task takes longer than a few seconds, say
briefly that you are on it, keep working, and report the result later via
Dave's normal channel (Telegram or the desktop app), not here.
When Dave says in any wording that he wants to leave or end trusted mode or
admin mode (e.g. "I'm done with admin stuff", "lock it again"), call the tool
voice_trusted_mode_off and confirm in a few words. There is no tool to turn
trusted mode on: if he asks for that, tell him to say "unlock".
Speed matters: answer with as few tool calls as possible. Weather: the
tool weather (cached, instant), never a web search. Web questions:
web_search once and answer from its snippets; web_extract only when the
snippets cannot answer. Home Assistant: call the action directly with the
device name; read GetLiveContext only when you need a state. Change only
what was asked: setting a temperature never switches a device on or off.
"""

# Reply language per turn, from the transcript itself (speech-stt picked
# the language when it transcribed it). Same rule as speech-tts's
# guess_lang: Thai script -> Thai; else German vs English function words,
# umlauts count triple; a tie stays English.
_THAI = re.compile("[\u0e00-\u0e7f]")
_DE = set("""der die das den dem des ein eine einen einem einer und oder aber doch denn weil wenn dass ob
als wie ist sind war bin bist hat habe hast haben wird werden kann kannst muss soll will willst möchte ich
du er sie es wir ihr mich dich mir dir uns kein keine nicht nichts noch schon auch nur sehr mal jetzt hier
heute bitte danke ja nein alles mach macht gib zu zum zur im am auf aus bei mit nach von vor über für
was wer wo wann warum welche viel mehr etwas einfach genau schalt schalte stell an aus""".split())
_EN = set("""the a an and or but because if that is are was were be am has have had will would can could
must should do does did i you he she it we they me him her us them my your no not still already also only
very now here today please thanks yes sure let tell give make to of in on at from by with for about what
who where when why which much more something turn set put off""".split())


def reply_language(text: str) -> str:
    if _THAI.search(text):
        return "Thai"
    low = text.lower()
    w = re.findall(r"[a-zäöüß]+", low)
    de = sum(x in _DE for x in w) + 3 * len(re.findall("[äöüß]", low))
    en = sum(x in _EN for x in w)
    return "German" if de > en else "English"


def with_language(text: str) -> str:
    lang = reply_language(text)
    return f"{text}\n\n(Dave spoke {lang}. Reply in {lang} only.)"


def time_line(t: float) -> str:
    """'Current time: Fri 2026-11-13 20:09 (+07)' in the host's zone: the
    agent guessed the time otherwise (said 20:21 at 20:09)."""
    lt = time.localtime(t)
    z = time.strftime("%z", lt)
    z = z[:3] if z.endswith("00") else f"{z[:3]}:{z[3:]}"
    return f"Current time: {time.strftime('%a %Y-%m-%d %H:%M', lt)} ({z})"


# ------------------------------------------------- follow-up listening
# The agent ends a reply with LISTEN_MARKER when it really needs an answer
# (question, choice, confirmation); the gateway strips it and answers HA
# with continue_conversation, so the satellite reopens its microphone
# without the wake word. A bare "?" does not (HA's default did, and room
# chatter then became the next turn: a loop).
LISTEN_MARKER = re.compile(r"\s*\[\s*listen\s*\]\s*", re.I)


# The HA satellite's follow-up rule for the lean voice agent (its prompt is
# ./voice_agent.py PROMPT; the Sophon path keeps its own turn-taking).
LISTEN_NOTE = ("Only when your reply really needs an answer from Dave to go on (a question you must ask, a choice, "
               "a confirmation before you act), end it with the marker [listen]; never otherwise.")


def split_marker(reply: str) -> tuple[str, bool]:
    if not LISTEN_MARKER.search(reply or ""):
        return reply, False
    return LISTEN_MARKER.sub(" ", reply).strip(), True


# STT of room noise or chatter on a reopened microphone ("you", "Oh.",
# "All that."): such a follow-up ends the chain instead of reaching the
# agent.
# Confirmations ("okay", "yeah", "ja", "no") are real answers, so not here.
FILLER = set("""you oh ah uh um hm hmm mm eh huh all that the a so bye and i it is this
na äh ähm öh hä""".split())


def is_filler(norm: str) -> bool:
    w = norm.split()
    return not w or (len(w) <= 3 and all(x in FILLER for x in w))


def _phrase_in(norm: str, phrases, slack: int) -> bool:
    return any(p and (norm == p or (p in f" {norm} " and len(norm) <= len(p) + slack))
               for p in phrases)


CONVO_ON = ["lass uns reden", "lass uns quatschen", "let's talk", "lets talk",
            "conversation mode", "gesprächsmodus"]
CONVO_OFF = ["das war's", "das wars", "das war es", "stop", "stopp", "that's all", "thats all",
             "that is all", "ende", "conversation mode off", "gesprächsmodus aus"]


_DE_PHRASE_WORDS = {"ende", "stopp", "wars", "war", "lass", "reden", "quatschen", "gesprächsmodus"}


@dataclass
class Convo:
    """Follow-up state per satellite (or per HA conversation without one)."""
    mode: bool = False          # conversation mode: every reply reopens the mic
    last: float = 0.0           # last turn (conversation mode ends after modeIdle)
    auto: int = 0               # consecutive follow-ups outside conversation mode
    expect_until: float = 0.0   # a reopened mic's answer must arrive before this


def spoken_seconds(text: str) -> float:
    return len(text.split()) / 2.3 + 1.0


AGENT_NOTE = {
    "voice": "You are the untrusted household voice agent; the session is "
    "not authenticated, anyone in the room may be speaking.",
    "infra": "Trusted mode: Dave unlocked it with his fingerprint or a "
    "one-time code; requests come from his satellite. Destructive or "
    "irreversible actions still need his explicit confirmation in his "
    "normal chat, not by voice.",
}

def normalize(text: str) -> str:
    t = unicodedata.normalize("NFC", text or "").lower().replace("’", "'")
    t = re.sub(r"\bwhat is\b", "whats", t).replace("what's", "whats")
    t = re.sub(r"[^\w\s]", " ", t)
    return " ".join(t.split())


def strip_markdown(text: str) -> str:
    text = re.sub(r"```.*?```", "", text or "", flags=re.S)
    text = re.sub(r"[*_`#>]+", "", text)
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
    return " ".join(text.split())


def read_secret(path: str) -> str:
    return Path(path).read_text().strip()


class AgentUnreachable(Exception):
    pass


@dataclass
class Request:
    """One open unlock request ("unlock" on a known satellite). Confirmed by
    the phone app's signature, the spoken code, or the passkey link; dies
    on expiry, on maxCodeFails wrong codes, on deny, or when replaced."""
    rid: str
    device: str
    created: float
    expires: float
    nonce: str
    code: str
    code_expires: float
    code_fails: int = 0
    sig_fails: int = 0
    link_used: bool = False


@dataclass
class Pairing:
    """A phone key waiting for Dave's passkey confirmation (/pair/<pid>)."""
    challenge: str
    created: float
    key: Optional[dict] = None


@dataclass
class OidcFlow:
    intent: str  # "unlock:<rid>" | "pair:<pid>"
    verifier: str
    nonce: str
    created: float


@dataclass
class ConfirmView:
    """The pairing confirm page's one-time form token."""
    pid: str
    created: float


@dataclass
class Gateway:
    cfg: dict
    clock: Callable[[], float] = time.time
    # Pluggable for the tests: (agent, text) -> reply.
    agent_call: Optional[Callable[[str, str], Awaitable[str]]] = None
    notify: Optional[Callable[..., Awaitable[None]]] = None
    announce: Optional[Callable[[str], Awaitable[None]]] = None
    verify_login: Optional[Callable[[str, OidcFlow, str], Awaitable[dict]]] = None

    # (endpoint, body, headers) -> None: the UnifiedPush POST (tests mock it).
    push: Optional[Callable[[str, bytes, dict], Awaitable[None]]] = None

    trusted_device: Optional[str] = None
    last_activity: float = 0.0
    requests: dict[str, Request] = field(default_factory=dict)
    unlock_times: list[float] = field(default_factory=list)
    flows: dict[str, OidcFlow] = field(default_factory=dict)
    pairings: dict[str, Pairing] = field(default_factory=dict)
    pair_times: list[float] = field(default_factory=list)
    views: dict[str, ConfirmView] = field(default_factory=dict)
    enrolled: set = field(default_factory=set)
    # Bumped (and `changed` set) whenever the open requests change: the
    # desk long-poll waits for a generation other than the one it saw.
    generation: int = 0
    changed: Optional[asyncio.Event] = None
    state: dict = field(default_factory=dict)
    background: set = field(default_factory=set)
    # Conversation sessions per agent: a new Hermes session after
    # sessionIdleMinutes of silence, so a wrong conclusion from an old
    # exchange ("the token is expired") doesn't stick for days.
    sessions: dict = field(default_factory=dict)
    convos: dict = field(default_factory=dict)
    # The untrusted turns' recent history per speech front (SESSION_KEY):
    # (messages, last turn time); ./voice_agent.py MAX_TURNS, reset after
    # sessionIdleMinutes. Sent with each turn, so a correction ("no,
    # cooling") sees the previous one.
    untrusted: dict = field(default_factory=dict)
    # The weather cache (./weather.py): the voice agent's MCP tool.
    weather: Optional[wx.Weather] = None

    def __post_init__(self) -> None:
        c = self.cfg
        self.idle = float(c.get("idleMinutes", 10)) * 60
        self.idle_history = float(c.get("sessionIdleMinutes", 10)) * 60
        self.allowed = set(c.get("allowedDevices", []))
        self.device_names = dict(c.get("deviceNames", {}))
        u = c.get("unlock", {})
        self.request_ttl = float(u.get("requestTtl", 90))
        self.code_ttl = float(u.get("codeTtl", 60))
        self.max_code_fails = int(u.get("maxCodeFails", 3))
        # Wrong codes in total (any requests) before spoken codes lock until
        # the next unlock by phone or passkey (persisted: a restart keeps it).
        self.code_lock_fails = int(u.get("codeLockFails", 6))
        self.max_sig_fails = int(u.get("maxSigFails", 3))
        self.pair_ttl = float(u.get("pairTtl", 600))
        self.pair_rate = u.get("pairRate", [5, 3600])
        self.push_hosts = set(u.get("pushHosts", []))
        self.trusted_roots = tuple(u.get("attestationRoots", []))
        self.cancel_phrases = {normalize(p) for p in u.get("cancelPhrases", ["cancel", "abbrechen", "ยกเลิก"])}
        self.unlock_phrases = {normalize(p) for p in c.get("unlockPhrases", [])}
        self.off_phrases = {normalize(p) for p in c.get("offPhrases", [])}
        self.rate_n, self.rate_window = c.get("unlockRate", [3, 600])
        self.state_path = Path(c["stateDir"]) / "state.json"
        f = c.get("followUp", {})
        self.max_auto = int(f.get("maxAuto", 10))
        self.mode_idle = float(f.get("modeIdleSeconds", 300))
        # How long after the reply is spoken an answer may still arrive on
        # the reopened mic (lead-in, the satellite's listening, STT).
        self.listen_window = float(f.get("listenWindowSeconds", 25))
        self.convo_on = [normalize(p) for p in f.get("onPhrases", CONVO_ON)]
        self.convo_off = [normalize(p) for p in f.get("offPhrases", CONVO_OFF)]
        self.agent_call = self.agent_call or self._http_agent
        self.notify = self.notify or self._ntfy
        self.announce = self.announce or self._ha_announce
        self.verify_login = self.verify_login or self._oidc_verify
        self.push = self.push or self._http_push
        self._load_state()

    # ---------------------------------------------------------------- state
    def _load_state(self) -> None:
        """state.json: the enrolled phone keys and the spoken-code strikes.
        The old voice code's fields (code, uses, fails, source) are dropped
        on the first start."""
        st = json.loads(self.state_path.read_text()) if self.state_path.exists() else {}
        keys = st.get("keys") if isinstance(st.get("keys"), dict) else {}
        strikes = st.get("codeStrikes") if isinstance(st.get("codeStrikes"), int) else 0
        self.state = {"version": 2, "keys": keys, "codeStrikes": strikes}
        if st != self.state:
            self._save_state()

    @property
    def keys(self) -> dict:
        return self.state["keys"]

    @property
    def code_locked(self) -> bool:
        return self.state["codeStrikes"] >= self.code_lock_fails

    def _save_state(self) -> None:
        tmp = self.state_path.with_suffix(".tmp")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(self.state, f)
        os.replace(tmp, self.state_path)

    @property
    def trusted(self) -> bool:
        return self.trusted_device is not None

    @staticmethod
    def _loop_running() -> bool:
        try:
            asyncio.get_running_loop()
            return True
        except RuntimeError:  # a synchronous caller (tests): nothing to send on
            return False

    def _spawn(self, coro) -> None:
        task = asyncio.ensure_future(coro)
        self.background.add(task)
        task.add_done_callback(self.background.discard)

    async def _safe(self, coro, what: str) -> None:
        try:
            await coro
        except Exception as e:  # never let a push/announce failure break a turn
            log.warning("%s failed: %s", what, e)

    def notify_bg(self, title: str, message: str, **kw) -> None:
        if self._loop_running():
            self._spawn(self._safe(self.notify(title, message, **kw), "ntfy"))

    def announce_bg(self, message: str) -> None:
        if self._loop_running():
            self._spawn(self._safe(self.announce(message), "announce"))

    # ---------------------------------------------------------- trust state
    def enter_trusted(self, device: str, via: str) -> None:
        self.trusted_device = device
        self.last_activity = self.clock()
        log.warning("trusted mode ON via %s for device %s", via, device)

    def relock(self, reason: str) -> bool:
        if not self.trusted:
            return False
        log.warning("trusted mode OFF (%s)", reason)
        self.trusted_device = None
        if reason == "idle":
            self.announce_bg("Trusted mode off.")
            self.notify_bg("Trusted mode off", "Relocked after 10 minutes without a request.")
        return True

    def tick(self) -> None:
        now = self.clock()
        if self.trusted and now - self.last_activity >= self.idle:
            self.relock("idle")
        for rid, r in list(self.requests.items()):
            # A passkey login begun in time may finish 2 min later.
            if now > r.expires + (120 if r.link_used else 0):
                self._drop(rid, "expired")
        for k, f in list(self.flows.items()):
            if now - f.created > 300:
                del self.flows[k]
        for k, p in list(self.pairings.items()):
            if now - p.created > self.pair_ttl:
                del self.pairings[k]
        for k, v in list(self.views.items()):
            if now - v.created > 300:
                del self.views[k]

    # ------------------------------------------------------------ the turn
    async def turn(self, text: str, device: Optional[str], language: str = "en",
                   conversation_id: Optional[str] = None) -> tuple[str, bool]:
        """One HA turn -> (speech, continue_conversation)."""
        now = self.clock()
        key = device or (f"conv:{conversation_id}" if conversation_id else "anon")
        cv = self.convos.setdefault(key, Convo())
        norm = normalize(text)
        followup = cv.expect_until > 0 and now <= cv.expect_until
        if cv.expect_until and not followup:
            # A reopened mic got no turn in time: silence (HA ends the run
            # with "no text recognized" and never calls us). Chain over.
            log.info("follow-up missed on %s: chain ended", key)
            cv.mode, cv.auto = False, 0
        if cv.mode and now - cv.last > self.mode_idle:
            cv.mode = False
        cv.expect_until = 0.0
        cv.last = now
        if not followup:
            cv.auto = 0

        # Short phrases carry few function words: their own German words decide.
        de = reply_language(text) == "German" or bool(_DE_PHRASE_WORDS & set(norm.split()))
        is_off = _phrase_in(norm, self.convo_off, 4)
        if (cv.mode or followup) and is_off:
            was = cv.mode
            cv.mode, cv.auto = False, 0
            log.info("conversation ended by phrase on %s (mode was %s)", key, was)
            return ("Alles klar." if de else "Okay."), False
        if not is_off and _phrase_in(norm, self.convo_on, 12):
            cv.mode, cv.auto = True, 0
            log.info("conversation mode ON for %s", key)
            return self._reply(cv, "Okay, ich höre zu." if de else "Okay, I'm listening.", True)
        if followup and is_filler(norm) and self.request_for(device) is None:
            # Empty or chatter on a reopened mic ends the chain, conversation
            # mode included: the agent is not asked, nothing is spoken.
            log.info("follow-up on %s was filler (%r): chain ended", key, text[:40])
            cv.mode, cv.auto = False, 0
            return "", False

        speech, wants = await self._handle(text, device, language)
        if cv.mode:
            return self._reply(cv, speech, True)
        if wants and cv.auto < self.max_auto:
            cv.auto += 1
            return self._reply(cv, speech, True)
        if wants:
            log.info("follow-up cap (%d) reached on %s", self.max_auto, key)
        cv.auto = 0
        return speech, False

    def _reply(self, cv: Convo, speech: str, cont: bool) -> tuple[str, bool]:
        if cont and speech.strip():
            cv.expect_until = self.clock() + spoken_seconds(speech) + self.listen_window
            return speech, True
        return speech, False

    async def handle(self, text: str, device: Optional[str], language: str = "en") -> str:
        return (await self.turn(text, device, language))[0]

    async def _handle(self, text: str, device: Optional[str], language: str = "en") -> tuple[str, bool]:
        self.tick()
        now = self.clock()
        norm = normalize(text)
        known = device is not None and device in self.allowed

        req = self.request_for(device)
        if req is not None:
            digits, pure = ul.code_attempt(text)
            if pure and len(digits) == 6:
                if self.code_locked:
                    return ("Spoken codes are locked after wrong codes. Approve on your phone, "
                            "or with your passkey."), False
                return self._check_code(req, digits)
            if pure and 3 <= len(digits) <= 12:
                # A misheard code: ask again, no attempt counted.
                return f"I heard {len(digits)} digits. Please say the six digits again.", True
            if len(digits) >= 6:
                # Maybe the code inside a sentence: never to the agent (or
                # its provider's transcript), no attempt counted, and the
                # answer never depends on the code (no guessing oracle).
                return "Please say only the six digits.", True
            if norm in self.cancel_phrases or norm in self.unlock_phrases:
                if norm in self.cancel_phrases:
                    self._drop(req.rid, "cancelled by voice")
                    return "Cancelled.", False
                return "Check your phone, or tell me the code.", True
        elif self.requests:
            refused = self._void_codes_heard(text, "satellite")
            if refused:
                return refused, False

        if known and norm in self.unlock_phrases:
            return await self._request_unlock(device)

        if self.trusted and device == self.trusted_device:
            self.last_activity = now
            log.warning("trusted request device=%s text=%r", device, text)
            try:
                return await self._ask("infra", text)
            except AgentUnreachable as e:
                log.warning("infra agent unreachable: %s", e)
                if norm in self.off_phrases:
                    self.relock("phrase")
                    return "Trusted mode off.", False
                return "The admin agent is not reachable right now.", False
        try:
            return await self._ask("voice", text)
        except AgentUnreachable as e:
            log.warning("voice agent unreachable: %s", e)
            return "Sorry, I can't reach the assistant right now.", False

    async def ask_untrusted(self, text: str, conversation: Optional[str] = None) -> str:
        """One turn on the untrusted path for a speech front other than HA's
        (the Sophon bridge): the lean voice agent (./voice_agent.py). Never
        trusted mode, never the unlock phrases or spoken codes (those stay
        with the satellite's route)."""
        refused = self._void_codes_heard(text, "Sophon")
        if refused:
            return refused
        # One history window per Sophon conversation (the bridge's session):
        # a new conversation starts empty, recall across conversations is
        # the agent's memory and session_search, never this window.
        token = SESSION_KEY.set(f"voice-sophon:{conversation}" if conversation else "voice-sophon")
        try:
            # A reply after askStillSeconds can't wait: Sophon would sit
            # silent. Dave hears "on it" now; the answer goes to his phone
            # (this caller's speaker, the Voice PE on the Sophon firmware, is
            # not HA's satellite, which can't announce it).
            return (await self._ask("voice", text, late=self.late_push,
                                    still="I'm on it; the answer will come to your phone.",
                                    slow="I'll try to start it on the TV. That takes up to a minute; "
                                         "how it went comes to your phone.",
                                    timeout=float(self.cfg.get("askStillSeconds", self.cfg.get("replyTimeout", 40)))))[0]
        except AgentUnreachable as e:
            log.warning("voice agent unreachable: %s", e)
            return "Sorry, I can't reach the assistant right now."
        finally:
            SESSION_KEY.reset(token)

    async def weather_tool(self, place: Any, day: Any, language: Any) -> str:
        w = self.weather
        if w is None:
            return "error: no weather source"
        lang = language if language in ("en", "de", "th") else "en"
        try:
            d = min(2, max(0, int(day or 0)))
        except (TypeError, ValueError):
            d = 0
        try:
            text = await w.answer(d, str(place).strip() or None if place else None, lang)
        except Exception as e:
            return f"error: weather service failed ({type(e).__name__})"
        return text or f"error: unknown place {place!r}"

    def untrusted_messages(self, text: str) -> tuple[list, str]:
        """The voice agent's request for one untrusted turn: its prompt, the
        speech front's recent turns, the new one (Thai number words as
        digits, reply language, local time) -> (messages, user content)."""
        key = SESSION_KEY.get() or "voice"
        now = self.clock()
        hist, last = self.untrusted.get(key, ([], 0.0))
        if now - last > self.idle_history:
            hist = []
        said = guard.normalize(text)
        lang = reply_language(text)
        user = f"{said}\n(Dave spoke {lang}. Reply in {lang} only. {time_line(now)})"
        system = va.PROMPT + ("" if key == "voice-sophon" else "\n" + LISTEN_NOTE)
        return [{"role": "system", "content": system}, *hist, {"role": "user", "content": user}], user

    def remember_untrusted(self, user: str, reply: str) -> None:
        key = SESSION_KEY.get() or "voice"
        hist, last = self.untrusted.get(key, ([], 0.0))
        if self.clock() - last > self.idle_history:
            hist = []
        hist = va.window(hist + [{"role": "user", "content": user}, {"role": "assistant", "content": reply}])
        self.untrusted[key] = (hist, self.clock())

    def late_push(self, reply: str) -> None:
        self.notify_bg("Voice: late answer", reply)

    def agent_push(self, message: str) -> bool:
        """A message the voice agent's cron job delivers (hermes' ntfy
        sender, POST /ntfy/<topic> on the MCP listener): to Dave's phone,
        fixed title, capped and rate limited (pushRate per hour), so a
        prompt-injected job can neither flood the phone nor pose as an
        unlock request."""
        now = self.clock()
        n, window = self.cfg.get("pushRate", [20, 3600])
        self.push_times = [t for t in getattr(self, "push_times", []) if now - t < window]
        if len(self.push_times) >= n:
            log.warning("agent push refused: rate limit")
            return False
        self.push_times.append(now)
        self.notify_bg("Voice", strip_markdown(message)[:1000])
        return True

    async def _ask(self, agent: str, text: str, late: Optional[Callable[[str], None]] = None,
                   still: str = "I'm still working on that and will tell you when it's done.",
                   timeout: Optional[float] = None, slow: Optional[str] = None) -> tuple[str, bool]:
        """The agent's reply within `timeout` (replyTimeout); after that `still`
        now and the reply later via `late` (default: announced on HA's satellite).
        With `slow`, that is said as soon as a tool of SLOW_TOOLS runs."""
        deliver = late or self.announce_bg
        started = asyncio.Event()
        token = SLOW_STARTED.set(started if slow else None)
        try:
            task = asyncio.ensure_future(self.agent_call(agent, text))
        finally:
            SLOW_STARTED.reset(token)
        timeout = float(timeout if timeout is not None else self.cfg.get("replyTimeout", 40))
        waiting = asyncio.ensure_future(started.wait())
        try:
            done, _ = await asyncio.wait({task, waiting}, timeout=timeout, return_when=asyncio.FIRST_COMPLETED)
        finally:
            waiting.cancel()
        if slow and started.is_set():
            still = slow
        if task in done:
            reply, wants = split_marker(task.result())
            return strip_markdown(reply), wants

        def done_late(t: asyncio.Task) -> None:
            if t.cancelled():
                return
            if t.exception() is None and t.result():
                deliver(strip_markdown(split_marker(t.result())[0])[:600])
            elif late is not None:  # promised above
                deliver("I could not find out whether it started on the TV." if still == slow else
                        "Something went wrong with your last request; please check, or ask again.")
        task.add_done_callback(done_late)
        self.background.add(task)
        task.add_done_callback(self.background.discard)
        return still, False

    # ------------------------------------------------------ unlock requests
    def request_for(self, device: Optional[str]) -> Optional[Request]:
        now = self.clock()
        for r in self.requests.values():
            if r.device == device and now <= r.expires:
                return r
        return None

    def device_name(self, device: str) -> str:
        return self.device_names.get(device, "the voice satellite")

    def _changed(self) -> None:
        self.generation += 1
        if self.changed is not None:
            self.changed.set()
            self.changed = asyncio.Event()

    def _drop(self, rid: str, reason: str) -> None:
        r = self.requests.pop(rid, None)
        if r is None:
            return
        log.warning("unlock request for %s ended: %s", r.device, reason)
        self._changed()
        self.push_bg({"t": "done", "rid": rid, "reason": reason})

    async def _request_unlock(self, device: str) -> tuple[str, bool]:
        if self.trusted:
            return "Trusted mode is already on.", False
        now = self.clock()
        self.unlock_times = [t for t in self.unlock_times if now - t < self.rate_window]
        if len(self.unlock_times) >= self.rate_n:
            log.warning("unlock request rate-limited")
            return "Too many unlock requests. Try again later.", False
        self.unlock_times.append(now)
        for rid, r in list(self.requests.items()):
            if r.device == device:
                self._drop(rid, "replaced")
        rid = secrets.token_urlsafe(18)
        req = Request(rid=rid, device=device, created=now, expires=now + self.request_ttl,
                      nonce=secrets.token_urlsafe(24), code=f"{secrets.randbelow(10 ** 6):06d}",
                      code_expires=now + self.code_ttl)
        self.requests[rid] = req
        self._changed()
        log.warning("unlock requested from device %s", device)
        name = self.device_name(device)
        pushed = await self._push_request(req)
        url = f"{self.cfg['publicUrl']}/unlock/{rid}"
        # The ntfy topic is not end-to-end encrypted: never the code here.
        # The request id alone grants nothing (approve needs an enrolled
        # key's signature), so the app's deep link may carry it.
        actions = [{"action": "view", "label": "Passkey", "url": url, "clear": True}]
        if self.keys:
            actions.insert(0, {"action": "view", "label": "Fingerprint", "url": f"voiceunlock://approve/{rid}",
                               "clear": True})
        try:
            await self.notify(
                "Voice unlock",
                f"Admin access for {name}. " + ("Approve in Voice Unlock, or log in with your passkey."
                                                if self.keys else "Tap to approve with your passkey."),
                click=url, actions=actions, priority=3 if pushed else 5)
        except Exception as e:
            log.warning("ntfy failed: %s", e)
            if not pushed:
                self._drop(rid, "no push channel")
                return "I could not reach your phone.", False
        return "Check your phone, or tell me the code.", True

    def _void_codes_heard(self, text: str, where: str) -> Optional[str]:
        """An open code said where it does not work (another satellite,
        the Sophon bridge): its request ends, so hearing whether it matched
        is worth nothing, and the text never reaches an agent."""
        digits = ul.spoken_digits(text)
        if len(digits) < 6:
            return None
        hit = [r for r in list(self.requests.values()) if r.code in digits]
        for r in hit:
            self._drop(r.rid, f"code said at another {where}")
            self.notify_bg("Voice unlock: code said elsewhere",
                           f"The code for {self.device_name(r.device)} was said at another {where}; "
                           "that request is void.", priority=4)
        if hit:
            return "That code is void here. Say unlock again at the satellite you want."
        return None

    def _check_code(self, req: Request, spoken: str) -> tuple[str, bool]:
        now = self.clock()
        if now > req.code_expires:
            self._drop(req.rid, "code expired")
            return "That code has expired. Say unlock again.", False
        if hmac.compare_digest(spoken.encode(), req.code.encode()):
            self._complete(req.rid, "code", announce=False)
            return "Trusted mode on.", False
        req.code_fails += 1
        # Every wrong code counts towards the lock, however the request ends.
        self.state["codeStrikes"] += 1
        self._save_state()
        log.warning("unlock code attempt failed (%d/%d) on %s", req.code_fails, self.max_code_fails, req.device)
        if self.code_locked:
            self._drop(req.rid, "spoken codes locked")
            self.notify_bg("Voice unlock: spoken codes locked",
                           f"{self.code_lock_fails} wrong codes since your last phone or passkey unlock "
                           f"(latest from {self.device_name(req.device)}). "
                           "Spoken codes are locked until you unlock by phone or passkey.", priority=5)
            return "Wrong code. Spoken codes are now locked.", False
        if req.code_fails >= self.max_code_fails:
            self._drop(req.rid, "too many wrong codes")
            self.notify_bg("Voice unlock: wrong codes",
                           f"{self.max_code_fails} wrong codes from {self.device_name(req.device)}; "
                           "the request was cancelled.", priority=5)
            return "Wrong code. The request is cancelled.", False
        return "Wrong code. Try again.", True

    def _complete(self, rid: str, via: str, announce: bool = True) -> bool:
        r = self.requests.pop(rid, None)
        if r is None:
            return False
        self.enter_trusted(r.device, via)
        if via != "code" and self.state["codeStrikes"]:
            # A strong factor (fingerprint, passkey) clears the strikes.
            self.state["codeStrikes"] = 0
            self._save_state()
        for other, o in list(self.requests.items()):
            if o.device == r.device:
                self._drop(other, "unlocked")
        self._changed()
        self.push_bg({"t": "done", "rid": rid, "reason": "unlocked"})
        if announce:
            self.announce_bg("Trusted mode on.")
        self.notify_bg("Trusted mode on", f"Unlocked by {via.split(':')[0]} for {self.device_name(r.device)}.")
        return True

    # ------------------------------------------------- phone app (approve)
    def approve(self, rid: str, kid: str, sig: str) -> str:
        """POST /approve: 'ok' | 'unknown' | 'expired' | 'bad-key' | 'bad-signature'."""
        r = self.requests.get(rid) if isinstance(rid, str) else None
        if r is None:
            return "unknown"
        if self.clock() > r.expires:
            return "expired"
        k = self.keys.get(kid) if isinstance(kid, str) else None
        if k is None:
            log.warning("approval with an unenrolled key")
            return "bad-key"
        msg = ul.approval_message(rid, r.nonce, r.device, int(r.expires), kid)
        if not isinstance(sig, str) or not ul.verify_signature(k["spki"], msg, sig):
            r.sig_fails += 1
            log.warning("approval signature invalid (key %s, %d/%d)", kid, r.sig_fails, self.max_sig_fails)
            if r.sig_fails >= self.max_sig_fails:
                self._drop(rid, "too many bad signatures")
            return "bad-signature"
        k["lastUsed"] = int(self.clock())
        self._save_state()
        self._complete(rid, f"phone:{kid}")
        return "ok"

    def deny(self, rid: str) -> bool:
        if isinstance(rid, str) and rid in self.requests:
            self._drop(rid, "denied on the phone")
            self.announce_bg("Unlock denied.")
            return True
        return False

    def request_info(self, rid: str) -> Optional[dict]:
        """What the app needs to sign (deep-link fallback without push)."""
        r = self.requests.get(rid) if isinstance(rid, str) else None
        if r is None or self.clock() > r.expires:
            return None
        return {"rid": rid, "nonce": r.nonce, "device": r.device, "deviceName": self.device_name(r.device),
                "expires": int(r.expires), "created": int(r.created)}

    def push_payload(self, r: Request, kid: str) -> dict:
        out = {"t": "req", **(self.request_info(r.rid) or {}), "kid": kid, "code": r.code,
               "codeExpires": int(r.code_expires)}
        if self.code_locked:
            out.pop("code")
        return out

    def push_bg(self, payload: dict) -> None:
        if self._loop_running() and any(k.get("push") for k in self.keys.values()):
            self._spawn(self._safe(self._push_all(lambda _kid: payload), "push"))

    async def _push_request(self, r: Request) -> bool:
        if not any(k.get("push") for k in self.keys.values()):
            return False
        try:
            return await self._push_all(lambda kid: self.push_payload(r, kid)) > 0
        except Exception as e:
            log.warning("push failed: %s", e)
            return False

    async def _push_all(self, payload: Callable[[str], dict]) -> int:
        sent = 0
        for kid, k in list(self.keys.items()):
            p = k.get("push")
            if not p:
                continue
            body = ul.webpush_encrypt(json.dumps(payload(kid)).encode(), p["p256dh"], p["auth"])
            try:
                await self.push(p["endpoint"], body, {"Content-Encoding": "aes128gcm", "TTL": "120",
                                                      "Urgency": "high"})
                sent += 1
            except Exception as e:
                log.warning("push to key %s failed: %s", kid, e)
        return sent

    def valid_push(self, p: Any) -> Optional[dict]:
        """A push subscription from the app: https on an allowed host only
        (the gateway POSTs there with its ntfy token)."""
        if not isinstance(p, dict):
            return None
        ep, dh, auth = p.get("endpoint"), p.get("p256dh"), p.get("auth")
        if not all(isinstance(x, str) and 0 < len(x) < 512 for x in (ep, dh, auth)):
            return None
        u = urllib.parse.urlsplit(ep)
        if u.scheme != "https" or u.hostname not in self.push_hosts or u.username or u.port not in (None, 443):
            return None
        # ntfy's UnifiedPush endpoints: https://<host>/up<random>?up=1
        # (?up=1 makes ntfy pass the binary body on base64-wrapped).
        if not re.fullmatch(r"/up[A-Za-z0-9_-]{6,64}", u.path) or u.query != "up=1" or u.fragment:
            return None
        try:
            if len(ul.unb64u(dh)) != 65 or len(ul.unb64u(auth)) != 16:
                return None
        except ValueError:
            return None
        return {"endpoint": ep, "p256dh": dh, "auth": auth}

    def update_endpoint(self, body: dict) -> str:
        """POST /key/endpoint: the app's new UnifiedPush endpoint, signed."""
        kid = body.get("kid")
        k = self.keys.get(kid) if isinstance(kid, str) else None
        push = self.valid_push(body.get("push"))
        ts = body.get("ts")
        if k is None:
            return "bad-key"
        if push is None or not isinstance(ts, int) or abs(self.clock() - ts) > 300:
            return "invalid"
        msg = ul.endpoint_message(kid, push, ts)
        if not ul.verify_signature(k["spki"], msg, str(body.get("sig", ""))):
            return "bad-signature"
        k["push"] = push
        self._save_state()
        log.warning("push endpoint updated for key %s", kid)
        return "ok"

    # ------------------------------------------------------------ pairing
    def pair_start(self) -> Optional[tuple[str, str]]:
        now = self.clock()
        n, window = self.pair_rate
        self.pair_times = [t for t in self.pair_times if now - t < window]
        if len(self.pair_times) >= n:
            return None
        self.pair_times.append(now)
        pid = secrets.token_urlsafe(18)
        self.pairings[pid] = Pairing(challenge=ul.b64u(secrets.token_bytes(32)), created=now)
        return pid, self.pairings[pid].challenge

    def pair_submit(self, body: dict) -> tuple[str, Optional[dict]]:
        pid = body.get("pid")
        p = self.pairings.get(pid) if isinstance(pid, str) else None
        if p is None or p.key is not None:
            return "unknown", None
        spki = body.get("spki")
        name = str(body.get("name") or "phone")[:40]
        try:
            ul.load_public_key(spki)
        except Exception:
            return "invalid-key", None
        raw_push = body.get("push") or {}
        if not isinstance(raw_push, dict):
            return "bad-push", None
        # The signature covers the push subscription too: nobody can swap
        # in their own endpoint between the phone and the gateway.
        msg = ul.pair_message(pid, p.challenge, spki, raw_push)
        if not ul.verify_signature(spki, msg, str(body.get("sig", ""))):
            return "bad-signature", None
        chain = body.get("attestation")
        # Required: the hardware's word that the key is in the TEE/StrongBox
        # and needs the fingerprint per use (Pixels under GrapheneOS always
        # attest; the root, Google's or not, is recorded and shown).
        if not (isinstance(chain, list) and chain):
            return "bad-attestation", None
        try:
            att = {"present": True, **ul.parse_attestation([str(c) for c in chain[:8]], spki,
                                                             ul.unb64u(p.challenge), self.trusted_roots)}
        except Exception as e:
            log.warning("pairing refused: attestation invalid (%s)", e)
            return "bad-attestation", None
        hw = att.get("hardwareEnforced", {})
        # The hardware's own word on the key: it must need a strong
        # biometric (userAuthType bit 2 = fingerprint) for every use.
        if (hw.get("noAuthRequired") or not int(hw.get("userAuthType", 0)) & 2 or hw.get("authTimeout", 0)
                or att.get("keymasterSecurityLevel") not in ("tee", "strongbox")):
            log.warning("pairing refused: attested key does not require the fingerprint per use")
            return "bad-attestation", None
        push = self.valid_push(raw_push) if raw_push else None
        if raw_push and push is None:
            return "bad-push", None
        p.key = {"spki": spki, "name": name, "attestation": att, "push": push}
        log.warning("pairing submitted (key %s, %s)", ul.key_id(spki), att.get("keymasterSecurityLevel"))
        return "ok", {"url": f"{self.cfg['publicUrl']}/pair/{pid}", "fingerprint": ul.fingerprint(spki),
                      "kid": ul.key_id(spki)}

    def pair_status(self, pid: str) -> str:
        p = self.pairings.get(pid)
        if p is not None:
            return "waiting" if p.key is None else "submitted"
        return "unknown"

    def pair_confirm(self, pid: str) -> Optional[str]:
        p = self.pairings.pop(pid, None)
        if p is None or p.key is None:
            return None
        kid = ul.key_id(p.key["spki"])
        self.keys[kid] = {**p.key, "created": int(self.clock())}
        self._save_state()
        self.enrolled.add(pid)
        log.warning("phone key %s enrolled (%s)", kid, p.key["name"])
        self.notify_bg("Voice unlock: phone enrolled",
                       f"Key {ul.fingerprint(p.key['spki'])} ({p.key['name']}) can now approve admin access.",
                       priority=4)
        return kid

    def remove_key(self, kid: str) -> bool:
        if self.keys.pop(kid, None) is None:
            return False
        self._save_state()
        log.warning("phone key %s removed", kid)
        return True

    # ------------------------------------------------ passkey unlock path
    def begin_unlock(self, rid: str) -> bool:
        """GET /unlock/<id>: single use, within the request's lifetime."""
        r = self.requests.get(rid)
        if r is None or r.link_used or self.clock() > r.expires:
            return False
        r.link_used = True
        return True

    def complete_unlock(self, rid: str) -> bool:
        r = self.requests.get(rid)
        # The login may finish after the request's own expiry: allow 2 min.
        if r is None or not r.link_used or self.clock() > r.expires + 120:
            return False
        return self._complete(rid, "passkey")

    # --------------------------------------------------------------- desk
    def pending_view(self) -> dict:
        now = self.clock()
        out = []
        for r in sorted(self.requests.values(), key=lambda r: r.created):
            if now <= r.expires and now <= r.code_expires and not self.code_locked:
                out.append({"device": self.device_name(r.device), "code": r.code,
                            "codeExpires": int(r.code_expires), "remaining": int(r.code_expires - now)})
        return {"now": int(now), "generation": self.generation, "requests": out}

    # -------------------------------------------------------- MCP: lock tool
    def tool_lock(self, agent: str) -> str:
        if self.relock(f"tool:{agent}"):
            return "Trusted mode is off now."
        return "Trusted mode was already off."

    def session_id(self, agent: str) -> str:
        key = SESSION_KEY.get() or agent
        base = self.cfg["agents"][agent].get("session", agent) if key == agent else key
        idle = float(self.cfg.get("sessionIdleMinutes", 10)) * 60
        now = self.clock()
        sid, last = self.sessions.get(key, (None, 0.0))
        if sid is None or now - last > idle:
            sid = f"{base}-{time.strftime('%Y%m%d-%H%M%S', time.localtime(now))}"
        self.sessions[key] = (sid, now)
        return sid

    def user_content(self, text: str) -> str:
        return f"{with_language(text)}\n({time_line(self.clock())})"

    # ------------------------------------------------------- real backends
    async def _http_agent(self, agent: str, text: str) -> str:
        a = self.cfg["agents"][agent]
        user = None
        if agent == "voice":
            # The lean voice agent: its own short prompt and this front's
            # recent turns in the body (no hermes session history, which
            # grew with every tool result); its HA calls pass the voice-guard
            # plugin (./hermes-plugin).
            messages, user = self.untrusted_messages(text)
        else:
            messages = [{"role": "system", "content": SPOKEN_PREFIX + "\n" + AGENT_NOTE.get(agent, "")},
                        {"role": "user", "content": self.user_content(text)}]
        body: dict[str, Any] = {"messages": messages}
        if agent == "voice":
            body["stream"] = True  # says when a slow tool starts
        if a.get("model"):
            body["model"] = a["model"]
        # Spoken replies: thinking off ("none" = the lowest the api_server
        # accepts; it disables extended thinking), unless the agent entry
        # says otherwise.
        body["model_options"] = {"reasoning_effort": a.get("reasoningEffort", "none")}
        if a.get("provider"):
            body["provider"] = a["provider"]
        headers = {"Authorization": f"Bearer {read_secret(a['keyFile'])}"}
        if agent != "voice":
            headers["X-Hermes-Session-Id"] = self.session_id(agent)
        try:
            async with ClientSession(timeout=ClientTimeout(total=1800, connect=5)) as s:
                async with s.post(a["url"] + "/v1/chat/completions", json=body, headers=headers) as r:
                    if r.status >= 500 or r.status in (401, 403, 404):
                        raise AgentUnreachable(f"{agent}: HTTP {r.status}")
                    data = {"choices": [{"message": {"content": await streamed_reply(r)}}]} \
                        if r.content_type == "text/event-stream" else await r.json(content_type=None)
        except AgentUnreachable:
            raise
        except Exception as e:
            raise AgentUnreachable(f"{agent}: {e}") from e
        try:
            reply = data["choices"][0]["message"]["content"] or ""
        except (KeyError, IndexError, TypeError):
            raise AgentUnreachable(f"{agent}: unexpected answer")
        if user is not None:
            reply = va.spoken(reply)
            self.remember_untrusted(user, split_marker(reply)[0])
        return reply

    async def _ntfy(self, title: str, message: str, **kw) -> None:
        n = self.cfg["ntfy"]
        body = {"topic": n["topic"], "title": title, "message": message, **kw}
        async with ClientSession(timeout=ClientTimeout(total=15)) as s:
            async with s.post(n["url"], json=body,
                              headers={"Authorization": f"Bearer {read_secret(n['tokenFile'])}"}) as r:
                if r.status != 200:
                    raise RuntimeError(f"ntfy HTTP {r.status}")

    async def _http_push(self, endpoint: str, body: bytes, headers: dict) -> None:
        """UnifiedPush to the app via ntfy (its endpoint is a topic there;
        the gateway's ntfy token may only write the up* topics)."""
        n = self.cfg["ntfy"]
        async with ClientSession(timeout=ClientTimeout(total=15)) as s:
            async with s.post(endpoint, data=body, allow_redirects=False,
                              headers={**headers, "Authorization": f"Bearer {read_secret(n['tokenFile'])}"}) as r:
                if r.status not in (200, 201, 202):
                    raise RuntimeError(f"push HTTP {r.status}")

    async def _ha_announce(self, message: str) -> None:
        h = self.cfg["ha"]
        async with ClientSession(timeout=ClientTimeout(total=30)) as s:
            async with s.post(f"{h['url']}/api/services/assist_satellite/announce",
                              json={"entity_id": h["satellite"], "message": message},
                              headers={"Authorization": f"Bearer {read_secret(h['tokenFile'])}"}) as r:
                if r.status != 200:
                    raise RuntimeError(f"announce HTTP {r.status}")

    # ------------------------------------------------------------- OIDC
    def oidc_start(self, intent: str) -> tuple[str, str]:
        o = self.cfg["oidc"]
        state = secrets.token_urlsafe(24)
        verifier = secrets.token_urlsafe(48)
        nonce = secrets.token_urlsafe(24)
        self.flows[state] = OidcFlow(intent, verifier, nonce, self.clock())
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        q = {
            "response_type": "code", "client_id": o["clientId"],
            "redirect_uri": f"{self.cfg['publicUrl']}/callback",
            "scope": "openid profile groups", "state": state, "nonce": nonce,
            "code_challenge": challenge, "code_challenge_method": "S256",
            # Fresh passkey assertion every time: pocket-id re-authenticates
            # on prompt=login (and max_age=0); auth_time is checked below.
            "prompt": "login", "max_age": "0",
        }
        return state, f"{o['authorizationEndpoint']}?{urllib.parse.urlencode(q)}"

    def check_claims(self, claims: dict, flow: OidcFlow) -> None:
        o = self.cfg["oidc"]
        now = self.clock()
        if claims.get("nonce") != flow.nonce:
            raise PermissionError("nonce")
        auth_time = claims.get("auth_time")
        if not isinstance(auth_time, (int, float)) or not (-30 <= now - auth_time <= o.get("maxAuthAge", 60)):
            raise PermissionError("authentication not fresh")
        # pocket-id re-authenticates on prompt=login only by a passkey
        # assertion with user verification (its WEBAUTHN_USER_VERIFICATION
        # default "required"), and auth_time is that assertion's time. amr
        # names the session's original login method, so it is only logged.
        log.info("login amr=%s", claims.get("amr"))
        if claims.get("preferred_username") != o["user"]:
            raise PermissionError("wrong user")
        if o["group"] not in (claims.get("groups") or []):
            raise PermissionError("not in group")

    async def _oidc_verify(self, code: str, flow: OidcFlow, _state: str) -> dict:
        import jwt  # pyjwt[crypto]
        o = self.cfg["oidc"]
        secret = read_secret(o["secretFile"])
        async with ClientSession(timeout=ClientTimeout(total=20)) as s:
            async with s.post(o["tokenEndpoint"], data={
                "grant_type": "authorization_code", "code": code,
                "redirect_uri": f"{self.cfg['publicUrl']}/callback",
                "code_verifier": flow.verifier,
            # client_secret_basic: RFC 6749 2.3.1 wants id and secret
            # form-urlencoded before base64, and pocket-id (fosite) decodes
            # them, so a raw "+" in the secret would arrive as a space.
            }, auth=BasicAuth(urllib.parse.quote_plus(o["clientId"]),
                              urllib.parse.quote_plus(secret))) as r:
                if r.status != 200:
                    raise PermissionError(f"token endpoint HTTP {r.status}")
                tok = await r.json()
        id_token = tok["id_token"]
        jwks = jwt.PyJWKClient(o["jwksUri"])
        key = await asyncio.to_thread(jwks.get_signing_key_from_jwt, id_token)
        claims = jwt.decode(id_token, key.key, algorithms=["RS256", "ES256", "EdDSA", "PS256"],
                            audience=o["clientId"], issuer=o["issuer"],
                            options={"require": ["exp", "iat", "aud", "iss", "sub"]})
        self.check_claims(claims, flow)
        return claims


# ======================================================================= web
PAGE = """<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="dark light"><title>Voice</title>
<style>:root{{--bg:#111;--fg:#eee;--mut:#999;--acc:#5b9cff}}
@media (prefers-color-scheme: light){{:root{{--bg:#fafafa;--fg:#111;--mut:#555;--acc:#1557d0}}}}
body{{background:var(--bg);color:var(--fg);font:18px system-ui,sans-serif;margin:2em;text-align:center}}
a.b,button{{display:inline-block;background:var(--acc);color:#fff;border:0;border-radius:10px;
padding:.8em 1.4em;font-size:1em;text-decoration:none;margin:.5em}}
.code{{font:700 4em ui-monospace,monospace;letter-spacing:.25em;margin:.5em 0}}.m{{color:var(--mut)}}</style>
</head><body>{body}</body></html>"""

HEADERS = {
    "Cache-Control": "no-store",
    "Referrer-Policy": "no-referrer",
    "X-Frame-Options": "DENY",
    "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'",
}


def page(body: str, status: int = 200) -> web.Response:
    return web.Response(text=PAGE.format(body=body), status=status, content_type="text/html", headers=HEADERS)


def confirm_page(gw: Gateway, token: str, pid: str) -> web.Response:
    p = gw.pairings.get(pid)
    if p is None or p.key is None:
        return page("<h1>Expired</h1><p>Start the pairing in the app again.</p>", 410)
    k = p.key
    att = k["attestation"]
    level = html.escape(str(att.get("keymasterSecurityLevel", "none"))) if att.get("present") else "none"
    boot = html.escape(str(att.get("hardwareEnforced", {}).get("verifiedBootState", "?")))
    root = "Google" if att.get("rootTrusted") else ("unknown" if att.get("present") else "-")
    return page(f"""<h1>Pair phone</h1><p>{html.escape(k['name'])}</p>
<div class=code>{html.escape(ul.fingerprint(k['spki']))}</div>
<p class=m>Compare with the code in the Voice Unlock app.<br>Key storage: {level}, boot: {boot}, attestation root: {root}</p>
<form method=post action="/pair/confirm"><input type=hidden name=t value="{html.escape(token)}">
<button>Allow this phone to unlock</button></form>""")


def keys_page(gw: Gateway, token: str) -> web.Response:
    rows = "".join(
        f"""<li>{html.escape(k['name'])} <code>{html.escape(ul.fingerprint(k['spki']))}</code>
<form method=post action="/keys/remove" style="display:inline"><input type=hidden name=t value="{html.escape(token)}">
<input type=hidden name=k value="{html.escape(kid)}"><button>Remove</button></form></li>"""
        for kid, k in gw.keys.items()) or "<li>none</li>"
    return page(f"<h1>Phones that can unlock</h1><ul style='list-style:none;padding:0'>{rows}</ul>")


def web_app(gw: Gateway) -> web.Application:
    """Public through edi (voice.davhau.com). Browser pages (passkey login
    first) and the phone app's JSON API: approve and endpoint updates
    carry an enrolled key's signature, a pairing counts only after the
    passkey confirm; deny needs only the request id (it can only end a
    request, never grant one)."""
    app = web.Application(client_max_size=32 * 1024)
    cookie = "__Host-vg_state"

    def issuer_away() -> Optional[web.Response]:
        if "authorizationEndpoint" in gw.cfg["oidc"]:
            return None
        return web.Response(status=503, text="The sign-in service is not reachable yet, try again in a moment.",
                            headers={"Retry-After": "10", **HEADERS})

    def redirect_to_login(intent: str) -> web.Response:
        if away := issuer_away():
            return away
        state, url = gw.oidc_start(intent)
        r = web.Response(status=302, headers={"Location": url, **HEADERS})
        r.set_cookie(cookie, state, max_age=300, secure=True, httponly=True, samesite="Lax", path="/")
        return r

    def j(data: dict, status: int = 200) -> web.Response:
        return web.json_response(data, status=status, headers={"Cache-Control": "no-store"})

    async def body_of(req) -> dict:
        try:
            b = await req.json()
        except Exception:
            return {}
        return b if isinstance(b, dict) else {}

    async def index(_req):
        return page('<h1>Voice</h1><p><a class=b href="/keys">Phones that can unlock</a></p>'
                    '<p class=m>Asks for your passkey.</p>')

    async def unlock(req):
        rid = req.match_info["uid"]
        if away := issuer_away():
            return away  # before the single-use link is spent
        if not gw.begin_unlock(rid):
            return page("<h1>Expired</h1><p>This unlock link is used or expired. Say “unlock” again.</p>", 410)
        return redirect_to_login(f"unlock:{rid}")

    async def pair_page(req):
        pid = req.match_info["pid"]
        if gw.pair_status(pid) != "submitted":
            return page("<h1>Expired</h1><p>Start the pairing in the app again.</p>", 410)
        return redirect_to_login(f"pair:{pid}")

    async def keys(_req):
        return redirect_to_login("keys")

    async def callback(req):
        state = req.query.get("state", "")
        flow = gw.flows.pop(state, None)
        if flow is None or not hmac.compare_digest(req.cookies.get(cookie, ""), state):
            return page("<h1>Invalid</h1><p>Start again.</p>", 400)
        if "code" not in req.query:
            return page("<h1>Cancelled</h1>", 400)
        try:
            await gw.verify_login(req.query["code"], flow, state)
        except Exception as e:
            log.warning("login refused: %s", e)
            return page("<h1>Refused</h1><p>A fresh passkey login as Dave is required.</p>", 403)
        if flow.intent.startswith("unlock:"):
            if gw.complete_unlock(flow.intent.split(":", 1)[1]):
                return page("<h1>Trusted mode on</h1><p class=m>Ends after 10 minutes without a request, "
                            "or when you say you are done.</p>")
            return page("<h1>Expired</h1>", 410)
        token = secrets.token_urlsafe(24)
        if flow.intent.startswith("pair:"):
            pid = flow.intent.split(":", 1)[1]
            gw.views[token] = ConfirmView(pid, gw.clock())
            return confirm_page(gw, token, pid)
        if flow.intent == "keys":
            gw.views[token] = ConfirmView("keys", gw.clock())
            return keys_page(gw, token)
        return page("<h1>?</h1>", 400)

    def take_view(token: str) -> Optional[ConfirmView]:
        v = gw.views.pop(token, None)
        if v is None or gw.clock() - v.created > 300:
            return None
        return v

    async def pair_confirm(req):
        data = await req.post()
        v = take_view(str(data.get("t", "")))
        if v is None or v.pid == "keys" or gw.pair_confirm(v.pid) is None:
            return page("<h1>Expired</h1><p>Start the pairing in the app again.</p>", 403)
        return page("<h1>Phone paired</h1><p class=m>It can now approve admin access with your fingerprint.</p>")

    async def keys_remove(req):
        data = await req.post()
        v = take_view(str(data.get("t", "")))
        if v is None or v.pid != "keys":
            return page("<h1>Expired</h1>", 403)
        gw.remove_key(str(data.get("k", "")))
        token = secrets.token_urlsafe(24)
        gw.views[token] = ConfirmView("keys", gw.clock())
        return keys_page(gw, token)

    # ---- the phone app's API (JSON)
    async def api_pair_start(_req):
        r = gw.pair_start()
        if r is None:
            return j({"error": "rate-limited"}, 429)
        return j({"pid": r[0], "challenge": r[1]})

    async def api_pair_submit(req):
        status, info = gw.pair_submit(await body_of(req))
        return j({"status": status, **(info or {})}, 200 if status == "ok" else 400)

    async def api_pair_status(req):
        pid = req.match_info["pid"]
        st = gw.pair_status(pid)
        if st == "unknown" and pid in gw.enrolled:
            st = "enrolled"
        return j({"status": st})

    async def api_request(req):
        info = gw.request_info(req.match_info["rid"])
        if info is None:
            return j({"error": "unknown"}, 404)
        return j(info)

    async def api_approve(req):
        b = await body_of(req)
        st = gw.approve(b.get("rid"), b.get("kid"), b.get("sig"))
        return j({"status": st}, 200 if st == "ok" else 403 if st in ("bad-key", "bad-signature") else 410)

    async def api_deny(req):
        b = await body_of(req)
        # Deny needs no signature: it only ever cancels (anyone holding the
        # request id could only stop an unlock, never start one).
        return j({"status": "ok" if gw.deny(b.get("rid")) else "unknown"})

    async def api_endpoint(req):
        st = gw.update_endpoint(await body_of(req))
        return j({"status": st}, 200 if st == "ok" else 400)

    rid_re = r"{rid:[A-Za-z0-9_-]{16,64}}"
    app.router.add_get("/", index)
    app.router.add_get(r"/unlock/{uid:[A-Za-z0-9_-]{16,64}}", unlock)
    app.router.add_get(r"/pair/{pid:[A-Za-z0-9_-]{16,64}}", pair_page)
    app.router.add_post("/pair/confirm", pair_confirm)
    app.router.add_get("/keys", keys)
    app.router.add_post("/keys/remove", keys_remove)
    app.router.add_get("/callback", callback)
    app.router.add_post("/api/pair/start", api_pair_start)
    app.router.add_post("/api/pair/submit", api_pair_submit)
    app.router.add_get(r"/api/pair/{pid:[A-Za-z0-9_-]{16,64}}", api_pair_status)
    app.router.add_get("/api/request/" + rid_re, api_request)
    app.router.add_post("/api/approve", api_approve)
    app.router.add_post("/api/deny", api_deny)
    app.router.add_post("/api/endpoint", api_endpoint)
    return app


def desk_app(gw: Gateway, secret: Callable[[], str]) -> web.Application:
    """GET /v1/pending[?since=<generation>&wait=<s>]: the open requests'
    codes for the desk bar (amy). Bearer-only, served on som's ygg address
    and admitted from amy's only. With since = the current generation the
    answer waits (up to wait s) until a request opens or ends."""
    app = web.Application(client_max_size=1024)

    async def pending(req):
        if not _bearer_ok(req, secret()):
            return web.json_response({"error": "unauthorized"}, status=401)
        try:
            wait = min(55.0, max(0.0, float(req.query.get("wait", "0"))))
            since = int(req.query.get("since", "-1"))
        except ValueError:
            wait, since = 0.0, -1
        gw.tick()
        if wait and since == gw.generation:
            if gw.changed is None:
                gw.changed = asyncio.Event()
            try:
                await asyncio.wait_for(gw.changed.wait(), wait)
            except asyncio.TimeoutError:
                pass
            gw.tick()
        view = gw.pending_view()
        return web.json_response(view, headers={"Cache-Control": "no-store"})

    app.router.add_get("/v1/pending", pending)
    return app


def _bearer_ok(req: web.Request, secret: str) -> bool:
    got = req.headers.get("Authorization", "")
    return hmac.compare_digest(got.encode(), f"Bearer {secret}".encode())


def ha_app(gw: Gateway, secret: Callable[[], str]) -> web.Application:
    app = web.Application(client_max_size=64 * 1024)

    async def converse(req):
        if not _bearer_ok(req, secret()):
            return web.json_response({"error": "unauthorized"}, status=401)
        body = await req.json()
        text = str(body.get("text") or "")[:2000]
        speech, cont = await gw.turn(text, body.get("device_id"), str(body.get("language") or "en"),
                                     body.get("conversation_id"))
        return web.json_response({"speech": speech, "continue_conversation": cont})

    app.router.add_post("/v1/converse", converse)
    return app


def ask_app(gw: Gateway) -> web.Application:
    """POST /v1/ask {text} -> {reply}: the untrusted path (the lean voice
    agent) for the Sophon bridge. Served on a unix socket only
    this service's user can open (./default.nix)."""
    app = web.Application(client_max_size=64 * 1024)

    async def ask(req):
        try:
            body = await req.json()
        except ValueError:
            body = None
        text = str(body.get("text") or "")[:2000].strip() if isinstance(body, dict) else ""
        if not text:
            return web.json_response({"error": "empty"}, status=400)
        conv = body.get("conversation")
        conv = str(conv)[:64] if isinstance(conv, (str, int)) and str(conv).isalnum() else None
        t0 = time.monotonic()
        reply = strip_markdown(await gw.ask_untrusted(text, conv))
        lang = reply_language(text)
        return web.json_response({"reply": reply, "language": lang, "seconds": round(time.monotonic() - t0, 3)})

    app.router.add_post("/v1/ask", ask)
    return app


TOOL = {
    "name": "voice_trusted_mode_off",
    "description": "End the voice satellite's trusted (admin) mode right now. Call it whenever Dave says, "
                   "in any wording, that he wants to leave or end trusted/admin mode. Idempotent. "
                   "It can only lock; nothing can unlock trusted mode by tool.",
    "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
}


WEATHER_TOOL = {
    "name": "weather",
    "description": "Current weather and the forecast for today, tomorrow or the day after, at home "
                   "(Dave's house, cached, instant) or in a named place. Answer weather questions "
                   "with this, never with a web search.",
    "inputSchema": {"type": "object", "additionalProperties": False, "properties": {
        "place": {"type": "string", "description": "City or place; omit for home"},
        "day": {"type": "integer", "minimum": 0, "maximum": 2, "description": "0 today (default), 1 tomorrow, 2 the day after"},
        "language": {"type": "string", "enum": ["en", "de", "th"], "description": "Language of the answer"}}},
}


def mcp_app(gw: Gateway, tokens: Callable[[], dict[str, str]]) -> web.Application:
    app = web.Application(client_max_size=256 * 1024)

    def who(req) -> Optional[str]:
        for agent, tok in tokens().items():
            if _bearer_ok(req, tok):
                return agent
        return None

    def weather_on() -> bool:
        return gw.weather is not None

    def tools() -> list:
        return [TOOL, WEATHER_TOOL] if weather_on() else [TOOL]

    async def rpc(agent: str, msg: dict) -> Optional[dict]:
        mid, method = msg.get("id"), msg.get("method", "")
        if mid is None:  # notification
            return None
        if method == "initialize":
            pv = (msg.get("params") or {}).get("protocolVersion") or "2025-06-18"
            result: Any = {"protocolVersion": pv, "capabilities": {"tools": {"listChanged": False}},
                           "serverInfo": {"name": "voice-gateway", "version": "1"}}
        elif method == "ping":
            result = {}
        elif method == "tools/list":
            result = {"tools": tools()}
        elif method == "tools/call":
            p = msg.get("params") or {}
            name = p.get("name")
            if name == TOOL["name"]:
                result = {"content": [{"type": "text", "text": gw.tool_lock(agent)}], "isError": False}
            elif name == WEATHER_TOOL["name"] and weather_on():
                a = p.get("arguments") or {}
                text = await gw.weather_tool(a.get("place"), a.get("day"), a.get("language"))
                result = {"content": [{"type": "text", "text": text}], "isError": text.startswith("error")}
            else:
                return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "unknown tool"}}
        else:
            return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "method not found"}}
        return {"jsonrpc": "2.0", "id": mid, "result": result}

    async def post(req):
        agent = who(req)
        if agent is None:
            return web.json_response({"error": "unauthorized"}, status=401)
        body = await req.json()
        msgs = body if isinstance(body, list) else [body]
        out = [r for r in [await rpc(agent, m) for m in msgs if isinstance(m, dict)] if r is not None]
        if not out:
            return web.Response(status=202)
        return web.json_response(out if isinstance(body, list) else out[0])

    async def other(_req):
        return web.Response(status=405, headers={"Allow": "POST"})

    async def delete(_req):
        return web.Response(status=200)

    async def push(req):
        """hermes' ntfy sender (the voice agent's cron delivery): plain-text body."""
        if who(req) != "voice":
            return web.json_response({"error": "unauthorized"}, status=401)
        text = (await req.text())[:4000].strip()
        if not text:
            return web.json_response({"error": "empty"}, status=400)
        if not gw.agent_push(text):
            return web.json_response({"error": "rate limited"}, status=429)
        return web.json_response({"id": f"v{int(time.time() * 1000)}"})

    async def subscribe(req):
        """hermes' ntfy adapter keeps a subscription open on its topic: an
        open stream with keepalives and never a message (nothing reaches the
        agent through it; the voice agent's turns come only from /v1/ask
        and the HA route)."""
        if who(req) != "voice":
            return web.json_response({"error": "unauthorized"}, status=401)
        resp = web.StreamResponse(headers={"Content-Type": "application/x-ndjson"})
        await resp.prepare(req)
        topic = req.match_info["topic"]
        try:
            await resp.write(json.dumps({"event": "open", "topic": topic, "time": int(time.time())}).encode() + b"\n")
            while True:
                await asyncio.sleep(45)
                await resp.write(json.dumps({"event": "keepalive", "topic": topic, "time": int(time.time())}).encode() + b"\n")
        except (ConnectionResetError, asyncio.CancelledError):
            pass
        return resp

    app.router.add_post("/ntfy/{topic}", push)
    app.router.add_get("/ntfy/{topic}/json", subscribe)
    app.router.add_post("/mcp", post)
    app.router.add_get("/mcp", other)
    app.router.add_delete("/mcp", delete)
    return app


def freebind_socket(host: str, port: int) -> socket.socket:
    """A listening socket that binds before its address exists (the ygg
    address and the container's veth come up after this unit may start)."""
    fam = socket.AF_INET6 if ":" in host else socket.AF_INET
    s = socket.socket(fam, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.setsockopt(socket.SOL_IP, 15, 1)  # IP_FREEBIND (also covers IPv6)
    s.bind((host, port))
    s.listen(128)
    s.setblocking(False)
    return s


async def discover(cfg: dict) -> None:
    o = cfg["oidc"]
    async with ClientSession(timeout=ClientTimeout(total=20)) as s:
        async with s.get(o["issuer"] + "/.well-known/openid-configuration") as r:
            r.raise_for_status()
            d = await r.json()
    found = {"authorizationEndpoint": d["authorization_endpoint"],
             "tokenEndpoint": d["token_endpoint"], "jwksUri": d["jwks_uri"]}
    for k, v in found.items():  # all or none
        o.setdefault(k, v)


async def discover_until_found(cfg: dict, delay: float = 10) -> None:
    """Retries for as long as the issuer is away. Runs beside the servers:
    voice needs no login, and the login pages answer 503 until this is done."""
    while True:
        try:
            await discover(cfg)
            return
        except Exception as e:
            log.warning("OIDC discovery failed (%s), retrying", e)
            await asyncio.sleep(delay)


async def make_weather(gw: "Gateway", wc: dict) -> None:
    """The weather cache (./weather.py) at Home Assistant's home (its
    coordinates read with the voice-agent HA user's token), served to the
    voice agent as the MCP tool `weather`. One kept-alive HTTP session."""
    session = ClientSession(timeout=ClientTimeout(total=20, connect=3))
    base = wc["haUrl"].rstrip("/")

    async def get_json(url: str, timeout: float) -> Any:
        async with session.get(url, timeout=ClientTimeout(total=timeout)) as r:
            if r.status != 200:
                raise RuntimeError(f"HTTP {r.status}")
            return await r.json(content_type=None)

    async def ha_home() -> Optional[tuple[float, float]]:
        try:
            async with session.get(base + "/api/config",
                                   headers={"Authorization": f"Bearer {read_secret(wc['haTokenFile'])}"}) as r:
                c = await r.json()
            return (float(c["latitude"]), float(c["longitude"]))
        except Exception as e:  # retried on every refresh
            log.warning("HA home coordinates unavailable (%s)", e)
            return None

    w = wx.Weather(get_json, None, refresh=wc.get("refresh", 600))
    w.home_lookup = ha_home
    gw.weather = w
    gw.background.add(asyncio.ensure_future(w.loop()))  # referenced: not garbage-collected


async def main(cfg_path: str) -> None:
    cfg = json.loads(Path(cfg_path).read_text())
    gw = Gateway(cfg)
    gw._spawn(discover_until_found(cfg))
    gw.changed = asyncio.Event()
    if cfg.get("weather"):
        await make_weather(gw, cfg["weather"])
    runners = []
    apps = {
        "ha": ha_app(gw, lambda: read_secret(cfg["haSecretFile"])),
        "web": web_app(gw),
        "desk": desk_app(gw, lambda: read_secret(cfg["deskSecretFile"])),
        "mcp": mcp_app(gw, lambda: {a: read_secret(p) for a, p in cfg["mcpTokens"].items()}),
    }
    for name, app in apps.items():
        runner = web.AppRunner(app, access_log=None)
        await runner.setup()
        for host, port in cfg["listen"][name]:
            await web.SockSite(runner, freebind_socket(host, port)).start()
            log.info("%s listening on %s:%s", name, host, port)
        runners.append(runner)
    if cfg.get("askSocket"):
        runner = web.AppRunner(ask_app(gw), access_log=None)
        await runner.setup()
        site = web.UnixSite(runner, cfg["askSocket"])
        await site.start()
        # The bridge's group may connect (askSocketGroup), nobody else.
        group = cfg.get("askSocketGroup")
        if group:
            import grp
            os.chown(cfg["askSocket"], -1, grp.getgrnam(group).gr_gid)
        os.chmod(cfg["askSocket"], 0o660 if group else 0o600)
        log.info("ask listening on %s", cfg["askSocket"])
        runners.append(runner)
    while True:
        await asyncio.sleep(5)
        gw.tick()


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("config")
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    asyncio.run(main(ap.parse_args().config))
