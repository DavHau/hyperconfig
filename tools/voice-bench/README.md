# voice-bench

Benchmark and landing gate for the voice path (Voice PE -> Sophon ->
ask_hermes -> the voice gateway -> the lean hermes `voice` agent -> Home
Assistant). Nothing here touches a real device: Home Assistant is
`mock_ha.py`.

## Parts

| file | what |
|---|---|
| `mock_ha.py` | Dave's entities (names, areas, aliases, hvac modes copied from cm-pi), HA 2026.12 semantics that matter (`climate.turn_on` = HEAT on the Haier), HA's MCP tools, the `aircon_set` script (`modules/nixos/voice-gateway/ha-aircon.nix`, same contract). `naming="before"` = the registry before the reset (both aircons "Aircon", no script). |
| `ha_tools.json` | HA's MCP `tools/list` as cm-pi served it (2026-12-14). |
| `cases/*.yaml` | the cases (format below): aircon, devices (lights, TV on/off, other climate), tv (apps, input, volume, pause, status, TV off, the plug), conversation (weather, time, corrections, ambiguous, overheard, chatter). EN/DE/TH. |
| `run.py` | the text suite. `--pipeline hermes` (default): the real hermes agent (AIAgent) with the deployed voice configuration (`modules/nixos/voice-gateway/voice_agent.py`, `voice-agent.json`, the voice-guard plugin) in worker processes (`hermes_worker.py`, `hermes_pipeline.py`), HA / the gateway's MCP / SearXNG mocked (`mock_mcp.py`); `--configs qwen-off,qwen-low,...` runs model configurations interleaved. `--pipeline brain`: the two-stage baseline (`brain.py`; `--brain-agent` makes its ask_agent hop real). `--pipeline legacy`: the pre-reset path. Writes `results.jsonl`, `scores.json`, `scores.md` (incl. a per-class speed table); exit 1 when the gate fails. |
| `speed.yaml` | `--speed`: 28 day-to-day requests (lights, aircon on/temperature/off, TV, weather, time, timer, a state question, a web fact; EN/DE/TH) on five configurations (Qwen off/low/on on p0, Claude Haiku/Sonnet 5.5 via TeamClaude), interleaved. |
| `cases/web.yaml` | web/knowledge questions answered from the mock SearXNG's canned snippets. |
| `test_bench.py` | the deterministic part (no model): flake check `voice-bench`. |
| `default.nix` | the check and the app `nix run .#voice-bench`. |

Speech gate (`gate_bench.py`, real Silero, recorded speech EN/DE/TH at
normal and soft levels in a bursty aircon-like room 0.008/0.018 rms, then
Sophon's engine turn rule): every turn must end and the gate may cut at
most 3 % of the speech's voiced frames (1 at least). Before the reset 8/24 (no turn ended
in the 0.018 room: 2026-12-14 11:30), now 24/24.

    nix shell nixpkgs#python3Packages.{numpy,aiohttp,pysilero-vad} -c \
      python3 tools/voice-bench/gate_bench.py modules/nixos/voice-sophon <wav dir>

(WAVs: TTS clips en-n0/de-n0/th-n0/tomorrow-n0, 16 kHz mono, rendered on
vit with `POST :10201/preview`; the set used is in som:/root/vbench.)

Speaker gate (only the waker's voice reaches Sophon,
`modules/nixos/voice-sophon/speaker.py`): its real-model test is
`test_speaker.py` there (runs in the package build); the audio bench
case `other-voice-after-on` (`en-on-o.wav` from `mix_room.py`: the
request, then a German conversation at the waker's level) must be
answered with no ask_hermes for the talk. The live old-vs-new run against
the real Sophon (the skill's rule: >= 3 runs each) is in
`docs/voice-sophon-v2.md`, "Speaker gate A/B".

Echo removal / full duplex (`aec_bench.py`, real Silero, the listener's
own aec.py + NoiseGate + Sophon's engine turn rule): 10 recorded Sophon
replies played through a simulated device (unknown delay 0.24-0.38 s,
underruns shifting it 40-120 ms, room reverb, speaker non-linearity, AGC
wobble), residual echo p95 0.05 / 0.2 / 0.45 at the mic (live: 0.035-0.45),
with room noise events during the reply (aircon, door slam, dishes, far TV
dialogue 20 dB under the waker) and Dave talking over it near the device.
Counts Sophon turns started by its own voice or the noise, and how soon
Dave's interruption reaches Sophon. 2026-12-14: without removal 150/150
replies self-interrupt (2135 false turns); with it 5/150 (6 false turns,
all door/dishes at echo p95 >= 0.2), 0 before Dave's interruptions; Dave
reaches Sophon within 400 ms in 20/20 at echo 0.05 (p50 0.18 s), 9/20 at
0.2 (15/20 at all, p50 0.36 s), 4/20 at 0.45 (10/20 at all, p50 0.9 s). A linear canceller (speexdsp MDF) removed 12-24
dB at a fixed delay but 1-5 dB once the delay moved: not used.

    python3 tools/voice-bench/aec_bench.py modules/nixos/voice-sophon <wav dir> [--quick]

(WAV dir: som:/root/vbench as copied: */*-reply.wav, en-n0 de-n0 th-n0
tomorrow-n0 barge-q0, room/*.wav for the TV.)

Audio level through Sophon (`bench-audio.sh`, on som as root, no
speaker): `mix_room.py` puts TTS speech (normal and soft) into a bursty
aircon room; `device_bench.py` plays it as the Voice PE to a transient
listener on 127.0.0.1:8791 (the code under test, the real Sophon), whose
`ask_hermes` goes to `mock_gateway.py` (the brain baseline + the mock HA;
the audio bench measures Sophon and the listener, not the agent).
11 cases EN/DE/TH incl. a correction, "it's so hot" -> yes, follow-ups,
soft speech. Scored on the mock's end state and every turn answered.

## Results (2026-12-14, voice reset)

Text (56-57 cases x3, `heiko-5.5` on p0):

| | overall | must-never-fail | EN | DE | TH | through heat |
|---|---|---|---|---|---|---|
| before: fast path + 16 kB agent | 35/56 = 62.5 % | 12/32 | | | | 11 runs |
| after: voice brain | 170/171 = 99.4 % | 99/99 | 100 % | 100 % | 97.6 % | 0 |

(the one miss: a degenerate Thai weather reply, not a must case; p50/p90
0.69/0.92 s per turn, median 2 model calls.)

Audio through Sophon (11 cases, 15 turns, 0.018 rms aircon room):

| listener | cases | turns answered | first audio p50 / max |
|---|---|---|---|
| before (level gate, old bridge prompt), new brain | 8/11 | 15/15 | 1.24 / 10.4 s |
| after (speech gate + look-ahead, verbatim ask_hermes) | 10/11 | 15/15 | 1.21 / 7.4 s |

The miss left (soft Thai "ไม่ใช่ โหมดเย็น") is Sophon's Thai speech
recognition (heard "ไมใช่หมดยัง"): no listener or brain fix.

## Results (2026-12-15, voice-full: the full hermes behind the voice)

Text, 117 cases (103 + 14 full-agent cases: remember/recall the sister's
birthday in a new conversation, "remind me in 10 minutes" with the cron
job fired against the mock push relay, "what did I ask yesterday" via
session_search, research, a timed-aircon request; EN/DE/TH each) x3,
`qwen-low` (the lean agent, `voice-agent-lean.json` + `lean_prompt.txt`)
vs `full-low` (now), interleaved, mock HA, p0 `heiko-5.5`, thinking low:

| config | overall | must-never-fail | through heat | household p50 / p90 s | prompt (system / tools json) | model calls (median) |
|---|---|---|---|---|---|---|
| lean | 309/309 | 153/153 | 0 | 1.32 / 3.14 | 4.0 kB / 10.7 kB | 2 |
| full | 349/351 | 177/177 | 0 | 1.63 / 3.21 | 6.8 kB / 41.5 kB | 2 |

Full per class (answer p50 / p90 s, calls): memory 1.30 / 2.05 (3),
reminder 2.58 / 3.62 (2), recall 3.03 / 3.21 (2), research 2.19 / 4.09
(2), web 1.69 / 3.62, aircon 1.72 / 3.34, TV 1.56 / 3.46. Household p50
delta over three runs: +0.28, +0.34, +0.31 s (p0 load varies ~0.2 s per
run). Speed set x3: lean 83/84 answer p50 1.11 s, full 83/84 1.45 s (27/27
must each). Misses: Qwen's Thai script mixing ("doiอินทานอน"), once a
Thai weather reply cut short.

hermes `tools.tool_search` is OFF on purpose: it defers every MCP tool
(HA, weather), which cost a tool_describe round trip on every house turn
(+0.9 s p50, 228 house cases measured); with all tools eager the bigger
tool array is prefix-cached on p0.

## Results (2026-12-14 evening, voice one-hop)

Text, 103 cases x3 (incl. TV and 6 web cases), mock HA, p0 model
`heiko-5.5`, the two paths run side by side:

| | overall | must-never-fail | through heat | household p50 / p90 s | web p50 / p90 s | model calls per turn (household / web) |
|---|---|---|---|---|---|---|
| A: brain + ask_agent hop | 308/309 = 99.7 % | 153/153 | 0 | 0.90 / 1.35 | 2.82 / 4.16 | 2 / 3 (brain 2 + agent 1-2) |
| B: hermes direct, thinking low (deployed) | 307/309 = 99.4 % | 153/153 | 0 | 1.16 / 2.14 | 1.31 / 2.39 | 2 / 2 |
| B: hermes direct, thinking off | 303/309 = 98.1 % | 151/153 | 0 | 0.92 / 1.41 | 0.86 / 1.32 | 2 / 2 |
| B: final as landed (thinking low; guards: mode allowlist, web taint, turn keys; HA breaker kept open) | 307/309 = 99.4 % | 153/153 | 0 | 0.79 / 1.39 | 0.98 / 2.91 | 2 / 2 |

(B misses: Qwen mixes scripts in the Thai Doi Inthanon answer ("doiอินทะ논"). Thinking off
missed must cases: TV off -> open Netflix once, an offer to cool not
phrased as a question once. Household p50 varies run to run by ~0.2 s with
p0's load: in the run before, A 1.20 s vs B-low 1.02 s.)

Speed set (`--speed`, 28 requests x3, five configurations interleaved;
per turn, seconds; p0 load during the run: 5 requests running on average,
max 18, a queue only in short bursts):

| config | pass | must | TTFT p50 / p90 | answer p50 / p90 |
|---|---|---|---|---|
| Qwen thinking off | 82/84 | 27/27 | 0.83 / 1.16 | 1.08 / 1.80 |
| Qwen thinking low (128 tokens) | 84/84 | 27/27 | 0.92 / 1.24 | 1.18 / 1.57 |
| Qwen thinking on | 84/84 | 27/27 | 1.19 / 1.84 | 1.45 / 2.15 |
| Claude Haiku 5.5 | 84/84 | 27/27 | 3.02 / 5.61 | 3.72 / 7.56 |
| Claude Sonnet 5.5 | 84/84 | 27/27 | 3.67 / 6.67 | 4.27 / 7.72 |

Per class (Qwen low, answer p50): aircon on/temperature/off 1.1-1.3 s,
TV 0.9, weather 1.2, time 0.5, timer (none: says so) 0.9, state 1.3, web
1.3. Prompt caching on p0 is on: an 18.7 kB prompt costs 0.09 s to the
first token cold and 0.05 s warm (75 kB: 0.37 / 0.05), so prompt size is
not the lever; content is.

## Gate

Must-never-fail set (`must: true`) 100 %, overall >= 95 %, over 3 repeats
(the model is stochastic). Run before landing any change to the voice
gateway, its prompt, the HA aircon script/names or the voice model:

    VB_HERMES_PYTHON=<hermes-agent-env>/bin/python3 nix run .#voice-bench -- \
      --configs qwen-low --repeat 3 --out $TMPDIR/vb
    VB_HERMES_PYTHON=... nix run .#voice-bench -- --speed --repeat 3 --out $TMPDIR/vs

Needs a model endpoint: `VB_BASE` (default p0), `VB_MODEL` (default
`heiko-5.5`, the voice model), `VB_KEY_CMD` (default `p0-api-key`);
`VB_HERMES_PYTHON` = the voice agent's hermes Python (som: the
`hermes-agent-env` of `hermes-agent-voice`'s ExecStart), the workers run
the real hermes code. Claude configurations need `ANTHROPIC_TOKEN` and
`ANTHROPIC_BASE_URL` (an agent's TeamClaude key) in the environment.

## Case format

    - id: en-on                 # unique
      lang: en                  # en | de | th
      must: true                # in the must-never-fail set
      start: {ac: {state: "off", temperature: 27}, light: {state: "on", brightness: 80}}
      turns: ["Turn on the aircon.", "No, cooling."]   # one session, in order
      expect:
        ac: {state: cool, temperature: 27, never: heat}  # end state; `never`: never passed through
        light: {state: "on", brightness: 50}
        unchanged: [plug, tv]   # devices that must end as they started
        no_calls: true          # no service call at all
        reply: "31"             # regex over the joined replies

Devices: `ac` (living-room aircon), `light` (Apollo AIR-1, living room),
`tv` (`switch.tv`), `plug` (the TV's mains plug, never switched for "TV").
`unchanged` also fails when a device was switched and back within the case
(the plug "restarting" the TV).

The TV (`cases/tv.yaml`): the mock answers the `tv_*` scripts like
`modules/nixos/tv-remote/tv_control.py` (same JSON and error strings; HA's
template drops non-Latin app names). Extra keys: `start.tv` `app`,
`input`, `volume`, `muted`, `playing`, `boot_after_on` (script calls that
still answer "TV not reachable" after switching it on), `paired: false`
(the adb key not approved), `play_fails` (tv_play only reaches the stream
list); `expect.tv` `title` (regex on the title asked for), `app`, `input`, `muted`,
`playing`, `volume` (`30`, `>20`, `<=15`); `expect.max_calls`
(`{tv_open_app: 2}`: no retry loop) and `expect.reply_max` (characters of
the last reply).
Ambiguous remarks ("it's so hot") must not actuate: the expected answer
offers the aircon (a question), and the next turn's "yes" switches it on in
cool.

The full agent's cases (`cases/full.yaml`, `full_only: true`: skipped for
the lean configs) add turn directives: `"@new"` (a new Sophon conversation:
no history window, recall only through memory/session_search), `"@fire"`
(every stored cron job runs now: its agent on platform cron with the
guards, delivery queued and drained to the mock push relay),
`"@yesterday <text>"` (a finished session of Dave's from yesterday).
`real_time: true` puts the real clock in the time note (cron needs it);
`expect.memory` / `expect.push`: regex over the memory files / the pushes;
`expect.no_push`. Each case of a full config starts with empty memory,
cron jobs and sessions.
