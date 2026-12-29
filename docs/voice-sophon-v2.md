# Voice v2: Sophon-Realtime v2 front + one full Hermes voice agent

Status (2026-12-15, voice-full): the Sophon realtime path is THE voice
path. Behind `ask_hermes` there is ONE model stage of ours: the gateway's
`/v1/ask` goes straight to the hermes `voice` agent
(`voice-gateway/voice_agent.py`, settings `voice-agent.json`), since
2026-12-15 a full hermes (Dave: "remember stuff, schedule crons, do web
research", skills maintained by a strong model). The turn still runs on
p0's Qwen with thinking low.

What it can do: house control through HA's Assist MCP (non-admin HA user
voice-agent, incl. the script `aircon_set`), weather and the trusted-mode
lock (the gateway's MCP), web research (SearXNG), memory (MEMORY.md /
USER.md, linted), session_search (recall of past voice sessions),
reminders and scheduled answers (cronjob, delivered as a push to Dave's
phone through the gateway's ntfy relay), skills (read; written only by
the nightly curator), a terminal and file tools confined by hyperhermes
`toolSandbox` (Landlock + seccomp: workspace and /tmp writable, home
read-only, no state dir, no /run, TCP 53/80/443 only, no unix sockets,
secrets unset), todo; at most 12 model calls per turn.

What it can't, and why: execute_code (python outside the shell sandbox),
delegation (subagents outside the guards), browser/camofox and
vision/image/video/TTS generation ("fancy", heavy, not needed by voice),
computer use, kanban, desktop UI, vault requests. Timed house changes
("at six, turn on the aircon"): cron jobs may only remind (no HA writes
outside a spoken turn). No spoken announcement: the Voice PE on Sophon
has no announce path, so reminders go to the phone.

Curation (skills and memory): a declared cron job of the voice agent,
`voice-curator` (hyperhermes `cronJobs`, 03:30 daily), pinned to
anthropic `claude-opus-5-6`, reasoning medium, runs the skill
`voice-gateway/skills/voice-curator` over the last day's sessions with
the toolsets memory, skills, session_search. hermes' own background
review, curator and nudges are off for this agent, so the Qwen turn model
never writes skills.

Guards (code, `voice-gateway/hermes-plugin` + `guard.py` + `policy.py`;
`guard_check.py` and the toolSandbox check fail the unit if missing):
- HA: no HassTurnOn/Off on the aircon, aircon_set needs a request word, a
  temperature needs a number or relative cue in Dave's words, heat only
  when named, the TV plug only when named; HA writes only in spoken turns
  (platform api_server), never in cron/curator turns, never after any tool
  that brought outside text into the turn (web, terminal, files,
  transcripts, skills).
- skill_manage: only the declared curator's own run (cron session of the
  ledger's job id, on Opus), and its text is linted.
- memory: no writes after outside text in the turn (the curator excepted);
  every stored string is linted (`policy.lint`: heat/auto/warm for the
  aircon, generic on/off on the aircon, any aircon set point incl. words
  and Sophon-chosen numbers, HA API/tokens/curl, instruction overrides).
- cronjob: create/update only from spoken turns; delivery and failure
  delivery forced to `ntfy:voice`; no script/no_agent/model/provider/
  skills/attach; >= 15 min between recurring runs, <= 20 jobs; the
  declared curator job can't be run, changed or removed from a turn.
- files: only under the home or /tmp, never the state dir or ~/.ssh.

History window: the gateway sends the front's last 6 turns per Sophon
conversation (the bridge passes its session id; a new conversation
starts empty), reset after 10 min idle. Recall across conversations comes
only from memory and session_search.

Gate: `tools/voice-bench` (text: EN/DE/TH incl. TV, web and the full
agent's memory/reminder/recall/research cases against a mock HA and a mock
push relay, must-never-fail 100 %, overall >= 95 %; `--speed`: the
day-to-day speed set; `--configs qwen-low` = the lean agent before
(`voice-agent-lean.json`), `full-low` = now). Numbers:
`tools/voice-bench/README.md`.

Earlier evaluation of the 4B on vit (not deployed): `voice-realtime-sophon.md`.

## Architecture

```
Voice PE (va_client fw) --ws--> voice-sophon-device (som, device.py)
   --ssh -L unix socket--> inference guest (gi-infra), container
   sophon-realtime-v2: Sophon-Realtime-v2-29B-4bit (Live gateway :30013)
     front: Sophon hears, speaks, takes turns; its ONE tool is `delegate`
     back office (SOPHON_LIVE_BACKEND=qwen, the guest's vLLM Qwen4 35B on
     :30000): gets our tool ask_hermes(task) and calls it
   --function call--> voice-sophon bridge --unix socket /v1/ask-->
   voice-gateway (som): Thai numbers -> digits, language + time note,
     the front's last 6 turns
   --> hermes `voice` agent api_server (p0 Qwen, thinking low, 128 tokens)
       tools: HA Assist MCP (+ aircon_set, tv_* scripts) | weather | web
       voice-guard plugin: vetoes / TV boot retry (code, not prompt)

HA satellite route (stock pipeline): HA -> /v1/converse -> the same agent
(trusted mode -> the infra agent, unchanged).
```

Model stages per turn today: Sophon (front) -> Sophon's back office
(Qwen4 35B on the inference guest, a short relay step) -> the hermes voice
agent. The back office is Sophon's own Live-gateway mode (gi-infra), not
ours: with SOPHON_LIVE_BACKEND set, every client tool goes to it and the
front only sees `delegate`. So a second client tool (e.g. a direct
`aircon`) would also be called by the back office, not by Sophon, and
saves nothing; a tool Sophon calls itself needs that mode off (gi-infra,
see "Direct aircon tool" below).

- **Voice agent** (`voice-gateway/voice_agent.py`, `voice-agent.json`,
  `machines/som/hermes-agents.nix` agent `voice`): system prompt = the
  voice PROMPT (the brain's rules: aircon via aircon_set only, "it's hot"
  is no request, TV keys, weather tool, one web_search for facts) plus
  hermes' own api_server scaffold; skills index, memory, environment
  probe, task/parallel/execution guidance all off. p0 prefix caching makes
  the prompt's size nearly free (18.7 kB prompt: first token 0.09 s cold,
  0.05 s warm; 75 kB: 0.37 s cold, 0.05 s warm; a 100-byte prompt 0.05 s),
  so the prompt is sized by content, not bytes. History: the gateway sends
  the speech front's last 6 turns in each request (no hermes session
  history), reset after 10 min idle.
- **Why one stage is enough now**: the old general agent's failures
  (16 kB prompt with a skills index and self-written HA notes, HEAT,
  8 model calls per aircon turn) came from its configuration, not from
  hermes. The lean configuration with the guards as a plugin passes the
  same gate as the brain and answers web questions without the extra hop.
- **Aircon script** `aircon_set` (`voice-gateway/ha-aircon.nix`): mode + set
  point in one `climate.set_temperature`, a temperature alone keeps the
  mode, no arguments = cool. The aircons are "Living room aircon"
  (aliases aircon, แอร์, Klimaanlage) and "Bedroom aircon" in HA.
- **Weather**: Open-Meteo (no key), home = HA's coordinates, refreshed
  every 10 min in the gateway; also an MCP tool `weather` on the gateway's
  MCP server, so the agent answers weather without a web search.
- **Web search**: already the fleet's SearXNG (hyperhermes browser module,
  `SEARXNG_URL=127.0.0.1:8890`). SearXNG through Mullvad takes 1.5-4 s per
  query. Do NOT pass a short `timeout_limit`: engines that time out get
  suspended for every agent on som (tried 1.0 s: all three suspended).
- **Sophon bridge** (`modules/nixos/voice-sophon/`): speaks OpenAI Realtime
  to Sophon's Live gateway, forces its own instructions and the single
  tool `ask_hermes(task)`, answers the calls itself (a client can't set
  instructions/tools or inject tool results), returns the gateway's reply
  prefixed with the turn's language. Client events are allowlisted
  (audio, commit/clear, response.create/cancel without overrides,
  session.update reduced to audio/turn/voice). Its own user
  `voice-sophon` (uid 1224, no network: `PrivateNetwork`), unix sockets
  only: the forward (`/run/voice-sophon-forward/sophon.sock`, root:
  voice-sophon), the bridge (`/run/voice-sophon/bridge.sock`, 0700), the
  gateway's ask socket (`/run/voice-gateway-ask/ask.sock`, 0660 group
  voice-ask): no port anyone could squat. Token: clan var
  `voice-sophon-token/token` (som; Bearer or WebSocket subprotocol
  `bearer.<token>`). The bridge path is untrusted only: no unlock, no
  trusted mode; those stay with HA. Bridge turns have their own agent
  session family (`voice-sophon-*`).
- Sophon itself: gi-infra `machines/inference/sophon-v2.md` (Live gateway
  :30013, PCM16 24 kHz in/out, firewall drops 30010-30013; reached via
  `voice-sophon-forward`, an ssh -L as root with root's key, host key
  pinned, forwarding only).

## Numbers

Test set: 39 TTS'd requests (`/root/vv2/wav` on vit, 24 kHz): EN 17 (Kokoro
af_heart), DE 11 (Supertonic M3), TH 11 (Wayu Kokoro-Thai), classes small
talk / facts / HA / weather / multi-step; all transcribed back correctly by
the fleet's Whisper. Agent and gateway benches call som directly (no
router, nothing announced). Actuations only on the living-room aircon
(set point, while off; restored to 27), the Apollo AIR-1 RGB light (on/off)
and the TV (not paired for adb yet: every TV script answers "needs a
one-time approval" after a ~3 s adb timeout).

### Brain: request -> reply text (seconds)

2026-12-14 (voice reset, `tools/voice-bench`, mock HA, 56 cases x3):
voice brain 168/168 (must-never-fail 96/96, EN/DE/TH 100 %, no run
through heat, p50 0.94 s / p90 1.21 s); the fast path + agent it replaced
35/56 = 62.5 % (12/32 must, 11 runs switched the aircon to HEAT). The
table below is the 2026-12-11 history of the fast path (removed).

| command class | before (agent, full tools) | after: fast path | after: agent (slim), when not matched |
|---|---|---|---|
| aircon set temp EN/DE | 0.9-4.1 (2-5 tool calls; once switched the AC on) | **0.11** (HA state change at 0.5: IR/ESP) | - |
| aircon set temp TH | 7.1-12.3 (terminal/execute_code, Chinese leak, switched AC on) | **0.11** | - |
| lights on/off | 0.6-1.7 | **0.07** (state change 0.14) | 0.6 |
| HA read (temp, AC setting, TV on?) EN/DE/TH | 1.1-5.4 | **0.01-0.03** | 0.7-2.6 |
| TV volume / app | 4.0-4.8 | 2.9 (adb timeout: TV unpaired) | - |
| weather home EN/DE/TH | 8.5-8.6 (web_search + web_extract) | **0.001-0.004** | (MCP weather tool) |
| weather other city | - | 0.4-1.7 (Open-Meteo live) | - |
| web facts | 4.2 | - | median 1.1, max 7.1 (SearXNG) |
| small talk | - | - | 0.27-0.58 |
| multi-step ("warmer outside than inside?") | - | - | 0.4-4.6 |
| prompt tokens per model call | ~32k | 0 | ~10.6k |

Matching: 43/43 test phrasings (EN/DE/TH incl. STT slips like "air can")
and 13/13 must-not-match cases in `test_fastpath.py` (removed 2026-12-14).

### Sophon-Realtime v2 end to end (bridge on som, Sophon on inference)

Seconds after the end of the user's speech; 38 single turns + 3
code-switching sessions (run2, Qwen4 otherwise idle).

| | EN | DE | TH |
|---|---|---|---|
| small talk: first audio = answer | 1.09 | 0.70 | 1.59 |
| facts: lead-in / answer audio | 0.99 / 5.4 | 0.51 / 7.1 | 1.50 / 8.8 |
| HA: lead-in / answer audio | 0.87 / 4.6 | 0.42 / 2.1 | 1.16 / 5.5 |
| weather: lead-in / answer audio | 1.09 / 2.7 | 0.41 / 3.3 | 1.74 / 4.0 |

Per turn: Sophon issues ask_hermes 1.34 s (median) after end of speech,
after a "Let me check." lead-in; Hermes answers in 0.00 (weather), 0.11
(HA), 0.36 (multi), 3.2 (facts, web); Sophon speaks the result 1.15 s
after receiving it. So an HA command is ~2.6 s from end of speech to the
answer audio; the HA action itself happens at ~1.5 s.

- ask_hermes call rate on non-small-talk: **30/31** (the miss: de-ha2,
  lead-in spoken then the response ended without a call; nothing claimed).
  Small talk: 0/7 calls (correct).
- Fake actions: **0** (no turn claimed an action without a tool result).
- Mishearing: Thai "ยี่สิบหก" (26) was passed as **20** in both runs: the
  aircon set point went to 20 (while off; restored). Thai numbers are not
  reliable through Sophon's ears.
- Language: German and Thai turns answered in the turn's language once the
  bridge tags the result with it (before the tag, Thai results came back
  in English). The lead-in "Let me check." was always English
  (Sophon's TOOL_FILL has en/zh only); device.py also knows the German and
  Thai ones of gi-infra's gateway patch (LEADIN_RE, word for word).
- Code-switching sessions EN -> TH -> DE, DE -> EN -> TH, TH -> DE -> EN:
  Sophon followed every switch for its own speech, without a pinned
  language. In cs2 Sophon passed the Thai HA question to ask_hermes in
  English, so the result was tagged English, yet Sophon still answered in
  Thai. The gateway tags the language of the task text, so a task that
  Sophon rewrites into another language is the remaining risk.
- Speech output quality (Whisper re-transcription of Sophon's audio): EN
  clean; DE good with some number errors ("2,922" for 2962, "9.20 Grad");
  TH intelligible but numbers often garbled ("สูญ 13 องศา" for 23). For
  Thai, numbers are the weak spot in both directions.

## Running it

- Units on som: `voice-gateway` (ask socket, weather cache; the turns go to `hermes-agent-voice`), `voice-sophon`
  (bridge), `voice-sophon-forward` (ssh -L to the inference guest).
- Test page: `ssh -L 8654:/run/voice-sophon/bridge.sock som.d`, open
  `http://127.0.0.1:8654/`, paste the token
  (`ssh som.d cat /var/lib/voice-sophon/token`).
- Bench (on som as root, through the same kind of forward):
  `voice-sophon-bench ws://127.0.0.1:8654/v1/realtime <tokenfile> <outdir>
  sessions.json` (sessions: `[{id, turns: [{id, wav}]}]`).

## The Voice PE on Sophon (device listener)

- `voice-sophon-device` (som): a second bridge instance with the same
  session rules, speaking the va_client firmware's protocol
  (`modules/nixos/voice-sophon/device.py`) at
  `ws://192.168.8.20:8790/v1/device`. 192.168.8.20/24 is a static
  secondary address on som's br0 (som's own .176 is DHCP; .20 is outside
  the Beryl's pool .100-.249). nftables accepts 8790 on br0 only from
  the Voice PE (192.168.8.248 and its SLAAC
  2405:9800:b901:94e3:22f8:3bff:fe09:fcea), the unit's `IPAddressAllow`
  admits only those plus localhost; token required. Plain ws, no TLS: LAN
  only, one allowed source, and the firmware has no CA handling for a
  private cert.
- Its address is a DHCP reservation on the Beryl, declared once in
  `home-networks/sites.nix` (`home.router.dhcp.reservations.voice-pe`,
  MAC 20:f8:3b:09:fc:ea -> 192.168.8.248) and put on the router with
  `nix run .#home-dhcp-apply` (`--dry-run` first; tools/router-cm-beryl
  `dhcp-reservations`). som's `allowedSources` are derived from that
  entry (`homeDevice "voice-pe"` in `home-networks/default.nix`: the
  reserved IPv4 and the EUI-64 SLAAC address of the MAC), so a change of
  address is one edit plus the apply and a som deploy. Until 2026-12-19
  the lease was not reserved; it moved from .249 to .248 and the device
  blinked red until a runtime allowlist fix.
- Why the source allowlist stays narrow although a token is required (the
  token check is strong: 256 bit, constant-time compare, a token of its
  own per device): the WebSocket handshake and HTTP parsing run before
  the token is checked, the token crosses the LAN in plain ws, and what
  it opens is the voice agent (house control, a terminal). A /24 allowlist
  would expose that pre-auth surface, and any replay of a sniffed token,
  to every LAN device (guests' phones, cloud-firmware IoT). Against an
  active attacker on the LAN (ARP spoofing can steal the token and fake
  the source address alike) neither fence helps; the narrow list is
  against the parser surface and compromised or careless devices. With the
  reservation the device's address is stable, so the narrow list costs
  nothing; the alert below covers the residual case.
- **Red blinking LED = no bridge connection** (the firmware turns the wake
  models off: `bridge not connected: wake models off` in its log). Check
  in this order: is `voice-sophon-device` running on som; does the
  device's current address (HA's esphome config entry on cm-pi, or `ip
  neigh | grep 20:f8:3b:09:fc:ea` on som) match `allowedSources`; was the
  reservation lost on the router (`nix run .#home-dhcp-apply --
  --dry-run`). The `voice-pe-not-connected` alert (critical, Grafana on
  edi) fires when the device answers ping on the LAN (found by MAC in
  som's neighbour table, so a moved device still counts) but has had no
  connection to the listener for 10 min (probe `voice-pe-probe` on som,
  `deviceListener.deviceMac`).
- Conversation (since 2026-12-12 afternoon; the morning version answered
  one question per wake and closed the session): one wake word opens ONE
  Sophon session for the whole conversation. Follow-ups need no wake word
  and keep their context ("and tomorrow?" after the weather); Sophon's
  speech detector does the turn-taking. The listener's `hello` sets the
  firmware's follow-up window (`follow_up_ms` = `conversationIdle`, 10 s):
  after each reply the device keeps its mic open with the LED ring on
  "listening". The conversation ends when nobody speaks TO it for that
  long after the last answer has played (the listener's "quiet" clock;
  the device's `flush` ends it the same way; only a reply to the waker
  starts the clock again, room talk never does),
  on a goodbye (Sophon is told to answer "bye/tschüss/ลาก่อน" to a
  goodbye; the listener matches that in its reply and then sends idle
  with `"followup":false`), on the stop word / button, after
  `conversationMax` (600 s), after 3 turns in a row without an answer,
  or when one utterance runs 25 s without an end (constant noise: the room
  is not streamed). Sophon failing (unreachable, no handshake within 5 s,
  the session or an engine error before the answer) gives the device an
  audible error (`"audible":true`: its error sound).
- Whom it answers (2026-12-12 18:23-18:30: Dave woke it, then people
  talking Thai in the room kept ONE conversation open for 7 min over 41
  turns; Sophon answered them in Thai, called ask_hermes for them and
  said "Let me check." before each). Cause: nothing in the path decided
  whether speech was meant for the device. Sophon's engine takes every
  utterance its energy detector hears as the user's; the listener's
  soft-speech gate (2abde223, rightly) let distant talk through; every
  answer reopened the 20 s follow-up window, so room talk alone kept the
  conversation alive. Fix (device.py, "who is talking to us"):
  - near field: the first utterance after the wake sets the waker's level
    at the mic (p90, before the gate; `addressee:` log line, then the
    median of their recent utterances within 6 dB of it). Speech more
    than `nearDb` (16 dB) under it is room talk: no turn, no
    "listening", whatever Sophon says on it is cancelled and never
    played, an ask_hermes call for it is not run (`NOT_FOR_US` goes up
    instead). Relative only: a soft voice that woke the device is followed
    at its own level, follow-ups up to 16 dB softer are theirs.
  - language: Sophon switching language (a reply or ask_hermes task in
    another script than the conversation's first answer) means it answers
    overheard speech, unless that utterance was within 6 dB of the waker
    (the user switching language): dropped the same way. A reply to a
    turn more than 6 dB under the waker is held until its first words
    show the language (a lead-in until its ask_hermes task), and the
    gateway's "(Say this in X)" hint keeps the conversation's language.
  - the window: only a reply to the waker reopens it; the conversation
    ends `conversationIdle` (10 s) after the last answer has played,
    whatever the room says. Sophon is also told (CONVERSATION_NOTE) to
    answer only the person who started and to stay in their language.
  Replay of the 18:23-18:30 per-utterance log through these rules: the
  conversation ends at 18:24:39 (10 s window after the last answer for
  Dave); of the 13 Thai/room replies, every one after that point is moot,
  and inside it the language rule drops all Thai replies and tasks.
  Silent bench (real Sophon, temp listener on loopback, `ROOM=0.018`
  noise all the time; `device_bench.py` `~N:room.wav` = other people N dB
  under the waker, Thai and English TTS):

  | run | waker turns (level) | answered | room talk (dB under waker) | answered | end after last reply |
  |---|---|---|---|---|---|
  | b1 | en 0, tomorrow -10, de -15, en -15 | 4/4 (first audio 0.9-2.7 s) | none | - | 11.0 s (listener) |
  | b3 | en 0 | 1/1 | th -12, en -18, th -10, th -20, th -15 | 0/5 | 10 s (listener), room still talking |
  | b4 | en 0, tomorrow 0, barge-in 0 | 3/3 (barge-in cut, answered) | - | - | listener |
  | b5 | en 0, tomorrow -10, de -15 | 3/3 | th -12, en -15, th -12 | 0/3 | listener |
  | c1 (after review fixes) | en 0, tomorrow -10, de -15, en -15 | 4/4 (first audio 1.0-2.7 s) | - | - | 11.0 s |
  | c2 | en 0 | 1/1 | th -12, en -18, th -10, th -20, th -15 | 0/5 | 8.8 s |
  | c3 | en 0, tomorrow -10, de -15 | 1/3 | th -12, th -12 | 0/2 | 10 s after the last answer |
  | c4 (= c3) | en 0, tomorrow -10, de -15 | 2/3 | th -12, th -12 | 0/2 | 10 s |
  | d2 (= c3, 2nd review fixes) | en 0, tomorrow -10 | 1/2 | th -12 | 0/1 | 10 s (de not reached) |
  | d3 | en 0, tomorrow -15, de -10, en -15 | 4/4 (first audio 0.9-2.7 s) | - | - | 11.0 s |

  c3 shows the limit of level + language: room talk only 12 dB under the
  waker is inside the soft-speech range (nearDb 16, needed for Dave's
  -15 dB follow-ups), so it counts as a turn; Sophon merged it with
  Dave's next soft question into one Thai task, which was dropped, and
  Dave's two soft follow-ups went unanswered (the same sequence in b5 was
  answered 3/3). Nothing Thai was played and the conversation still
  ended 10 s after the last answer. Closing it needs Sophon to tell
  speakers apart (a speaker embedding of the waker) or to report its own
  "not for me" decision; neither exists in its realtime face today.
  Trade-off (decision for Dave): nearDb 16 keeps his -15 dB follow-ups;
  room talk within 16 dB of him then counts as speech, and when it comes
  right before his soft follow-up Sophon may answer both in Thai: nothing
  is played, but that follow-up is lost (c3/c4/d2: 4 of his 8 soft
  follow-ups after close room talk; 0 lost without room talk, b1/c1/d3
  12/12). A smaller nearDb (10) would catch -12 dB room talk by level but
  drop his -15 dB follow-ups. `nearDb` is tunable in tuning.json.
  A guest-side VAD change (the parked relative VAD draft) would make
  this worse, not better: speech_started for room talk is exactly what
  must not get easier. Useful on the guest instead: a VAD threshold
  relative to the WAKER's level (start only above ref - nearDb), which
  only the listener knows today (it could pass it per session).
  The other unsolved class: an overheard ENGLISH (or German) question
  close to the device and in the conversation's language (b5: "did you
  see the message from your sister" at -15 dB was answered as if Dave
  asked it). Level and language can't tell it from Dave; it still never
  keeps the conversation open past one answer plus the window.
- Speaker gate (2026-12-15, after 14:42 "turn on the aircon" got no answer
  and 14:53 a German conversation next to the device went to ask_hermes
  twice): the XMOS AGC lifts people talking nearby to Dave's level (-12
  vs -10 dBFS), so level rules can't keep them out, and their talk right
  after a request kept Sophon's engine in one growing turn (any onset
  after a release cancels the pending reply and merges: `/sophon/gateway.py`
  `Sess.feed`). Now only the waker's VOICE reaches Sophon
  (`modules/nixos/voice-sophon/speaker.py`, in `Device.forward` after the
  noise gate): CAM++ speaker embedding (3D-Speaker zh/en, sherpa-onnx,
  CPU, ~10 ms per verdict on som), enrolled per conversation from the
  waker's first speech (the firmware sends no wake-word audio), more
  voices after a wake inside the conversation (a second person), nothing
  kept across conversations (guests work). Per speech segment the audio
  waits for the verdict (first look 0.5 s of voice, else 0.8 s; the end
  of speech at most one embedding later, ~10 ms) and Sophon gets the room
  floor meanwhile; the waker's frames then go up at once, anyone else's
  never. Costs: a barge-in over a reply reaches Sophon after >= 0.5 s of
  voice (was ~0.2 s; not benched with echo residual yet); a pause inside
  the waker's sentence longer than the noise gate's hang is lengthened by
  up to 0.8 s of floor; fragments under 0.25 s are judged by level (not
  while someone else talks).
  Fails open: no model / slow (>150 ms) / error = forwarded. **Off since
  2026-12-27** (Dave: "it didn't work"): with real microphones the waker
  himself often scored under the threshold and lost sentences. `speakerGate
  = 1` (tuning.json) turns it on. Unit tests: test_device.py (fake
  voices), test_speaker.py (the real model on recorded voices: waker
  incl. 10 dB softer passes, German/Thai others at and above his level
  do not). Live A/B against the real Sophon: see "Speaker gate A/B" below.
  Also fixed: room talk with a loud onset (a turn at its start, far as a
  whole) while the user's turn waited for its answer forgot that turn
  (begin_speech -> new_turn; 14:44): it is kept aside and restored.
- Barge-in (since 2026-12-14, Dave: "the root cause of the issue is our
  custom interruption hack ... give everything to sophon and filter out
  sophon's own voice properly"): full duplex. The listener forwards the
  mic to Sophon also while a reply plays, with Sophon's own voice taken
  out (`modules/nixos/voice-sophon/aec.py`: spectral suppression against
  the reply audio we sent, laid out on the playback schedule; it needs no
  exact delay, which the device's queue and the network move). Sophon's
  own turn-taking decides interruptions; its `speech_started` over a reply
  cuts it (cancel + "listening", the firmware flushes its queue: log line
  `barge-in by Sophon: reply cut`). While a reply plays, speech far under
  the waker (TV, people across the room, `nearDb`) is kept from Sophon by
  the gate. Bench (`tools/voice-bench/aec_bench.py`, README there):
  without removal every reply interrupts itself; with it 5/150 noisy
  replies (door/dishes at a loud echo); Dave's interruption reaches Sophon
  after p50 0.18 s at echo p95 0.05 (20/20 within 0.4 s), 0.36 s at 0.2
  (9/20 within 0.4 s, 15/20 at all), 0.9 s at 0.45 (4/20 within 0.4 s,
  10/20 at all: a very loud echo masks him). `echoMode = 0` (deviceListener.tuning or
  tuning.json, no deploy) brings back the old way below as the fallback.
  Before (and with echoMode 0): the XMOS AEC lets about a tenth of the
  speaker through, and upstream's feedback loops came from forwarding
  that to the model. So
  the listener never forwards mic audio while a reply plays (playback
  estimated from the audio sent + 0.6 s tail); there it only looks for
  speech well above the echo (`bargeMs` voiced within 1.6x that window
  above max(`bargeRms`, `bargeK` x the echo reference = the higher of the
  mic's envelope over `bargeEnvMs` and the `bargePct` percentile of the
  echo so far)), never in the first `bargeOnsetIgnore` (0.8 s) of a
  stretch of playback: the AEC has not converged there (both false
  triggers seen live, 2026-12-12, were ~300 ms into "Let me check.").
  On a barge-in it cancels the response (its late audio is dropped),
  sends "listening" (the firmware flushes its speaker queue) and forwards
  the mic again with 0.6 s of pre-roll; if Sophon hears no speech within
  `bargeWait` (4 s), the turn is over (the device's follow-up window, not
  an open mic). The firmware's stop word on the same words ("stop, what
  time is it?") within `stopAfterBarge` (1.5 s) belongs to the barge-in:
  that question is answered, then the conversation ends (the firmware
  opens no window after a stop). A wake over a reply (`interrupt` wake /
  residual) keeps the session.
  Calibration: `hyper.voiceSophon.deviceListener.tuning` (defaults); a
  root-written `/var/lib/voice-sophon/tuning.json` with any of those keys
  overrides them at each conversation start (no deploy); one journal line
  per stretch of playback reports the echo (median, p95, peak, the most
  voiced ms in a window, the peak ratio over the reference).
  Speech before a reply has started (over the lead-in, while ask_hermes
  runs) starts a new turn too; a pending ask_hermes result then goes up
  as "cancelled, say nothing". A user transcript repeating Sophon's last
  reply would be treated as echo (only if Sophon sends user transcripts;
  the Live gateway on the inference guest sends none today).
- Turns Sophon never answered (2026-12-12 14:31 and 14:35, first turns of
  fresh sessions too): Sophon's ENGINE (`/sophon/gateway.py` on the
  guest) takes the turn with its own energy detector, threshold max(0.01,
  4 x a noise estimate learned only between utterances; the Live
  gateway's silence feed pulls it to ~0 while we hold the mic during a
  reply). The Voice PE streams the XMOS channel 0 (AEC+IC+NS+AGC); the AGC
  lifts a quiet room to 0.015-0.02 rms (live.log input p10/p50
  0.0175/0.0223 at 14:35), so the engine heard one endless utterance and
  never released the turn (no `response.created`; the Live gateway's own
  detector still sent speech_started/stopped). Bench repro with 0.015 rms
  noise under the question: the answer only after the noise stopped.
  Fix: the listener's noise gate (`NoiseGate`) brings the room between
  words down to `gateTarget` (0.003 rms) before Sophon; speech passes
  unchanged. Channel 1 (no AGC) was tried and is too quiet across the
  room (nothing detected). Each turn logs Sophon's event counts and the
  mic floor/p90 (`turn N events from Sophon`).
- Soft speech (Dave: the old pipeline handled it badly): the first gate
  was a hard gate at 2.5 x the room's floor, so in a 0.018 room it ate
  most of a voice 15 dB under the test level (bench, real Sophon, 0.018
  room noise on the mic all the time: -15 dB and -20 dB questions got NO
  answer and the conversation ended). It is a downward expander relative
  to the room now (`gateRatio` 4, `gateK` 2): the room's floor comes out
  at `gateTarget`, anything 3-5 dB above the room passes at full level,
  with no fixed level a talker must reach. Same bench after: every turn
  answered at 0, -10, -15 and -20 dB (first audio 1.0-2.1 s), barge-in at
  -10 dB still cut.
  2026-12-14: a level gate fails in a NON-stationary room. With the
  aircon on (floor 0.008 -> 0.018 rms, fan/compressor bursts at 2-3x)
  every burst opened the expander's hang, ~80 % of the frames between
  words reached Sophon over 0.01, its engine (turn after 2 s below
  max(0.01, 4 x noise)) never took the turn: three of Dave's turns at
  11:30 got no answer. The gate now asks a speech model (Silero via
  pysilero-vad, the VAD HA's own pipeline uses) what is speech; speech
  passes at any level, everything else goes up at `gateTarget`, closing at
  once (`gateP` 0.3). `tools/voice-bench/gate_bench.py`: old 8/24 (no turn
  ended in the 0.018 room), new 24/24. Same day: the silence clock is
  re-armed by speech for us, answered or not (it was re-armed only by
  answers, so unanswered turns let the conversation end mid-sentence).
  The remaining floor is in Sophon's Live gateway on
  the guest (`SOPHON_LIVE_VAD_RMS`, default 0.015, a fixed level: at -20
  dB its speech_started/stopped often don't fire while the engine still
  answers, so the listener logs no speech-end timings for that turn).
  Each utterance logs its level at the mic before the gate and how many
  of its voiced frames the gate brought down (`utterance level: ...`).
- Mic audio goes up at 16 kHz in whole 20 ms frames after 0.5 s of silence
  (the Live gateway's speech detector reads only whole 20 ms frames and
  takes its noise floor from what it has seen). Sophon's
  speech_started/stopped/audio/response.done map to the phases
  listening/thinking/replying/idle; reply PCM goes out in <= 4800-byte
  frames. After the lead-in ("Let me check.") a turn waits for the tool
  call and its answer. No `utt_*` framing (legacy framing on the device).
- Everything sent to the device is compact JSON: va_client finds keys by
  substring (`"value":"replying"`, no space). With Python's default
  `": "` the first version's phases never reached the device, so its mic
  stayed open through the reply (Sophon heard itself: answers spoken 2-3
  times, an unsolicited English answer after a Thai turn) and its
  watchdog sent `interrupt(no_speech)` 12 s after every wake.
- Journal per turn: `speech stopped (utterance N ms, ended M ms ago)` (the
  speech end from Sophon's `audio_end_ms`, mapped to when that audio was
  sent; `audio_*_ms` count from the session's start),
  `answer audio, N ms after speech end`, and a `turn N done` line with
  speech end -> first audio (lead-in) / tool call / ask_hermes result /
  answer audio; `barge-in: reply cut N ms after the user started talking`;
  `conversation over (<why>)`. Device-side timings arrive as `device
  metrics`.
- Firmware `locations/home/esphome/voice-pe-realtime.yaml` (va_client fork
  pinned, Hey Diggi by default, Okay Nabu selectable in HA's wake word
  select; same api key, OTA password; `barge_in: true`). `va_token` comes
  from `esphome-secrets.sh locations/home/esphome` (reads som's
  `voice-sophon-device-token`, the device's own token since 2026-12-12;
  the listener also accepts the bridge token `voice-sophon-token` the
  first flash carried while `deviceListener.acceptBridgeToken` is on:
  turn it off after the re-flash).
- Lost on that device while on Sophon: HA timers, announcements
  (`assist_satellite.announce`, so also the voice gateway's late
  replies), and the trusted-voice unlock (the bridge path is untrusted
  only). HA keeps its entities (LEDs, volume, wake word select).
- Bench without the device: `voice-sophon-device-bench
  ws://127.0.0.1:8790/v1/device <tokenfile> <outdir> a.wav [+3:b.wav] ...`
  on som: ONE wake, each WAV a turn of the same conversation (`+N:`
  = spoken N s into the previous answer: a barge-in), the mic streaming
  all the time with a tenth of the reply mixed in as echo, then silence
  until the conversation ends. 2026-12-12 afternoon (real Sophon, temp
  instance, 4 conversations of 6 turns: weather EN, "and what about
  tomorrow?", weather DE / TH, a story, a barge-in "what time is it?",
  "bye"): one session each; the follow-up answered about tomorrow every
  time; speech end -> first audio (the lead-in, or the answer when there
  is none) EN 1.2-2.1 s, follow-up 0.9-1.1 s, DE 1.0-2.3 s, TH 1.0-2.5 s;
  speech end -> answer audio 2.1-4.1 s (TH 4.1-4.4 s); barge-in cut 0.35-0.74 s
  after the user started talking (the listener's detector; the device's
  speaker flush adds its own few ms), the interrupting question answered
  2.0-2.1 s (lead-in) / 4.0-5.0 s (answer) after it ended; "bye" -> Sophon
  "Bye!" and the conversation over at once; without it over 20 s after
  the last reply. Earlier (one question per wake):
  2026-12-12 (dev instance, real Sophon, device-sized 16 ms frames, two
  runs of weather EN/DE/TH + small talk): every turn one lead-in and one
  answer in the turn's language, nothing after it. After the end of
  speech: lead-in 1.2 s (EN/DE) / 2.1 s (TH), ask_hermes call 1.5 / 2.4-2.6
  s (fast path 1-2 ms), answer audio 2.7 / 2.9 / 4.8-5.1 s; small talk
  3.6 s (no lead-in). All of that is Sophon's: its engine decides on the
  call (~1.2 s, nothing is spoken before), speaks the lead-in, its Live
  gateway's back office (qwen) relays the call (~0.2 s) and writes the
  result up (~0.15 s), then the engine writes and voices the answer
  (~1.1 s after the result). The fast path itself costs 1-2 ms, and the
  lead-in is already spoken when the bridge sees the call, so dropping it
  here would only add silence; a shorter path needs Sophon-side changes
  (gi-infra: no lead-in, `TOOL_FILL_EN=""`; or the result spoken
  verbatim instead of rewritten).
- Flash (OTA, from vit: on the home LAN and reaches the device; never
  compile on som): copy the yaml and the secrets
  (`esphome-secrets.sh locations/home/esphome`) to vit:/root/vpe-build/esphome,
  then as root on vit `systemd-run -u vpe-flash --collect -E
  PATH=/run/current-system/sw/bin -E HOME=/root
  /run/current-system/sw/bin/bash /root/vpe-build/build.sh
  voice-pe-realtime.yaml run --no-logs` (the address comes from the
  reservation, `vpe.py`). Back: the same with `voice-pe.yaml`. The tools
  in vit:/root/vpe-build are `locations/home/esphome/vpe-build/`, put
  there by its `sync-to-vit.sh`; ESPHome and the aioesphomeapi Python
  are GC roots there (`esphome-env`, `py-env`), so nix GC can't break
  them.
- Bench with room noise (2026-12-12 15:13-15:30, real Sophon, temp
  instance of this listener, every WAV with 0.018 rms noise under it, 4
  conversations of en / "and tomorrow?" / "what is the aircon in the
  bedroom set to?" / de / story / barge-in): every turn answered (3
  responses: lead-in, call, answer), speech end -> lead-in 0.7-1.3 s,
  answer audio 2.1-5.0 s, barge-in cut 335-383 ms after the user started,
  0 false barge-ins over 27 stretches of playback, end by the follow-up
  window. Offline sweep over 21 recorded replies (echo 0.1, 0.2, 0.4 of
  the reply): 0 false triggers at bargeK 2 up to echo 0.2.
- Late ask_hermes replies: the bridge waits askTimeout = the gateway's
  replyTimeout + 5 s (45 s), so the gateway answers "still working" itself
  at 40 s; a reply after that goes to Dave's phone (ntfy "Voice: late
  answer"), not to HA's satellite (this firmware is no longer on HA's
  pipeline).
- Still open: the forward uses root's key on the inference guest (a
  restricted `restrict,port-forwarding,permitopen="127.0.0.1:30013"` key
  of its own is the follow-up: needs a gi-infra change).

## Speaker gate A/B (live, real Sophon, 2026-12-15)

Transient listener on som 127.0.0.1:8791 (old = main's device.py, new =
this change) + the voice bench's mock gateway (mock HA: nothing actuates,
no speaker), the real Sophon through the forward; `device_bench.py`
plays the WAVs. Times from the end of the request; "asks" = ask_hermes
calls (only the request may be one).

| case | old (3 runs) | new (gate code across the review rounds) |
|---|---|---|
| 14:42 repro: request, then far German talk (-31 dBFS, 0.25 s gaps), ROOM 0.012 | 0/3 answered (no tool call, conversation ends) | 12/12 answered, answer 3.2-5.8 s, 1 ask each |
| 14:53-like: request, then a German conversation AT the waker's level (-12..-14 dBFS) | 3/3 answered only after the talk ended (49-54 s), 2 asks each (the request again) | 11/12 answered in 3.3-5.4 s with 1 ask; 1 run Sophon asked "just to confirm ...?" instead of calling the tool (the talk was kept out: its decision, nobody answered in the WAV); 1 run (before the review-2 fix) let a 2nd ask through, see below |
| plain EN request | 3/3, 3.1-3.5 s | 9/9, 2.9-5.1 s |
| plain DE request | 3/3, 2.3-4.7 s | 6/6, 2.3-3.1 s |
| plain TH request | 3/3, 7.2-15 s | 6/6 (+1 running), 5.3-15 s (Sophon's Thai, also before) |

One earlier new-arm run (between the reviews) let a second ask through
("turn off the aircon" made of the room talk): a blocked segment was
released at 0.26 by the soft bar and level-judged fragments passed; both
paths are closed since (soft bar only while nobody else talks and never
to release a block; fragments after someone else's speech are theirs).
Soft follow-ups of the same voice (request, then two -10 dB follow-ups):
old 3/3 conversations fully answered, new 3/3. Not live-tested: the
waker barging in over a reply with real speech (the bench clips for that
use a different TTS voice per turn, which the gate correctly kept out),
a second person waking it live. Known limit: while the first utterance
had under ~0.6 s of voice (a very short request), the reference is too
weak to block on: everything is forwarded (not learned) until the waker
speaks again.
Engine side: `/sophon/gateway.py` logs per reply (cancelled:barge_in,
merged) only with `LOG` set; the container has none (patch for gi-infra
`engines/sophon-realtime-v2.nix`: `LOG = "/logs/engine.jsonl"`).

## Review

Independent read-only review (fresh hermes, Opus): "request changes", 19
findings, all addressed before landing except two kept on purpose (the
bridge token as a runtime file instead of a clan var, since made a clan
var; root's key for the forward, still open). Fixed: the matcher no
longer fires on substrings ("place", "backlight", "Klimawandel"), Thai
negations/questions or number words inside words; "turn up/down" is no
on/off; weather declines days it can't answer (weekdays, weekend, noon);
unix sockets and an own user for the bridge; client-event allowlist;
pinned host key; home weather falls back to the agent; `skills` kept in
the agent's toolsets (the tv-remote guide).

## The Pebble watch on Sophon

    watch <-Bluetooth, endpoint 0xda1e-> phone app (Voice.kt) <-wss, its enrolled key-> nginx
    -> pebble-link /v1/voice -> unix socket -> voice-sophon-watch (watch.py on device.py) -> Sophon

A double tap opens a conversation, a goodbye, silence, the time cap or
another double tap ends it. It is the Voice PE's conversation: `watch.py`
stands where the device's WebSocket is and `device.py` does the rest
(whom it answers, follow-ups, goodbye, idle end, `ask_hermes`). A process of
its own, so the watch cannot slow down the Voice PE's listener; both can
talk at once, each in a Sophon session and an agent conversation of its own.
The message format is in `watch.py`'s header.

- **Trust:** the phone's key, as approved with `pebblectl approve`, is the
  only credential; revoking it ends a running conversation. The socket opens
  for the `pebble-link` user only. Like the Voice PE, the watch reaches the
  untrusted agent and nothing else: no trusted mode, no unlock.
- **What differs from the Voice PE:**
  - no wake word, and outside a reply every voice is forwarded: the watch is
    on its owner's wrist, and losing their words is worse than hearing others.
    So a television nearly as loud as the user is heard too;
  - quiet speech is made louder: Sophon's detector starts at 0.01 rms and
    Dave's voice arrives at about that level;
  - audio is Speex wideband, 9.8 kbit/s up and 27.8 down, 16 kHz;
  - the reply is sent at most 1 s ahead of what the watch reports as played;
  - the watch has no echo canceller and its microphone gets x6 here. The
    echo remover starts from a much louder echo and learns differently, but
    knows exactly when the reply plays, so it looks in a narrower window. The
    price: talking over a reply rarely gets through at a normal voice; a
    double tap ends the conversation at any time.
- **Loudness:** the watch plays at full volume already, so the reply itself is
  made louder (`loud.py`: high-pass, presence boost, compression, peak
  limiter; 11 ms). How much follows the noise at the microphone before each
  piece of reply: nothing up to a quarter of `loudNoise` (a quiet room),
  all of it from `loudNoise` on.
  `loud` is the most it may do (0 = never), `loudNoise` 0 = always all of it.
  Each conversation's `watch:` line in the journal says how much it was.
- **The reply as text:** the watch and the phone show the words as they are
  spoken (`Caption` in watch.py). The listener sends a word when its turn to
  be said comes, so what was not said is never shown. The words go when the
  reply is interrupted, when the next answer begins and with the
  conversation; nobody stores or logs them on the way (a crash of the watch in
  a conversation leaves them in its core dump, like all of its memory). On the watch: over the
  watchface only, light on until 10 s after the last word if the settings
  allow it. Its fonts have no Thai: the watch then says that the words are on
  the phone. On the phone: one notification without sound that changes in place;
  with sensitive content hidden, the lock screen shows it without the words.
  Older firmware and app versions ignore the messages.
- **Not recorded:** no audio is stored on phone or server. The listener's
  journal holds what the Voice PE's holds: tool calls, their results, reply
  texts and, if Sophon sends them, transcripts of what the user said.
- **Others in the room:** they are heard like the user, there is no speaker
  check. Talk that Sophon does not answer keeps a conversation open for at
  40 s after its last answer, up to 70 s while somebody is speaking or just
  spoke (`unanswered` in watch.py). Talk it does answer, or
  passes on as a request, keeps it open until the time cap.
- Tuning without a deploy: `/var/lib/voice-sophon/watch-tuning.json`, read at
  each start. `echoMode` 0 closes the watch's microphone while it speaks, for
  when it hears itself; then only a double tap interrupts it.
  `loud` and `loudNoise` as above, e.g. `{"loud": 1, "loudNoise": 0}`.
- Tests: `test_watch.py`; `../modules/nixos/pebble-link/e2e/run.py --voice`
  (real app, nginx rules, daemon and listener, emulated phone); silent runs
  against the real Sophon with `watch_bench.py`.

## Open points

- Thai numbers through Sophon (misheard and mis-spoken); the gateway
  normalises Thai number words (`guard.py`), the bridge passes the task
  verbatim.
  Sophon's Thai recognition of soft short phrases stays the weakest spot
  (audio bench: "ไม่ใช่ โหมดเย็น" heard as "ไมใช่หมดยัง").
- HA satellite route (the stock pipeline, /v1/converse): the agent gets
  the [listen] rule there again (the brain had none).
- TV: adb pairing (`systemctl start tv-remote-pair` on cm-pi with Dave at
  the TV); until then every TV script waits ~3 s for adb.
- SearXNG latency (1.5-4 s via Mullvad) bounds web answers.
- The lead-in is English; a localized TOOL_FILL would need Sophon's
  gateway env (gi-infra).

## Direct aircon tool for Sophon (Dave, 2026-12-14): not built

Dave: "better to give sophon an extra aircon tool if that path should be
sped up". Found: the deployed Live gateway runs in back-office mode
(`SOPHON_LIVE_BACKEND=qwen`, `/sophon/live/sophon_live_v2/realtime.py`:
with a back office, the front gets only `delegate`; `backend.py` runs the
client tools). So a second tool in our bridge's `session.update` would be
called by the back office (Qwen4 35B), exactly like ask_hermes, and the
voice agent's own aircon turn is ~1.0-1.3 s (bench, qwen-low, p50); the
Sophon-side floor (end of speech -> tool call ~1.3 s, result -> audio
~1.15 s) stays either way. A tool Sophon itself calls needs the back
office off on the guest (gi-infra `engines/sophon-realtime-v2.nix`: unset
`SOPHON_LIVE_BACKEND`), which also changes how ask_hermes is decided
(Sophon's own tool choice; its card: 49 % Pass@1 on Full-Duplex-Bench v3
function calling) and needs its own audio bench. Not done here (no deploy
to the inference host); the measurement to make first: speech end ->
answer audio for "turn on the aircon" with the back office on vs off, on a
temporary instance.
