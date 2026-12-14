# voice-bench

Benchmark and landing gate for the voice path (Voice PE -> Sophon ->
ask_hermes -> the voice gateway's brain -> Home Assistant). Nothing here
touches a real device: Home Assistant is `mock_ha.py`.

## Parts

| file | what |
|---|---|
| `mock_ha.py` | Dave's entities (names, areas, aliases, hvac modes copied from cm-pi), HA 2026.12 semantics that matter (`climate.turn_on` = HEAT on the Haier), HA's MCP tools, the `aircon_set` script (`modules/nixos/voice-gateway/ha-aircon.nix`, same contract). `naming="before"` = the registry before the reset (both aircons "Aircon", no script). |
| `ha_tools.json` | HA's MCP `tools/list` as cm-pi served it (2026-12-14). |
| `cases/*.yaml` | the cases (format below): aircon, devices (lights, TV on/off, other climate), tv (apps, input, volume, pause, status, TV off, the plug), conversation (weather, time, corrections, ambiguous, overheard, chatter). EN/DE/TH. |
| `run.py` | the text suite: runs `modules/nixos/voice-gateway/brain.py` (the code the gateway runs) or the pre-reset path (`--pipeline legacy`) against the mock; writes `results.jsonl`, `scores.json`, `scores.md`; exit 1 when the gate fails. |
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
`ask_hermes` goes to `mock_gateway.py` (the real brain + the mock HA).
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

## Gate

Must-never-fail set (`must: true`) 100 %, overall >= 95 %, over 3 repeats
(the model is stochastic). Run before landing any change to the voice
gateway, its prompt, the HA aircon script/names or the voice model:

    nix run .#voice-bench -- --repeat 3 --out $TMPDIR/vb

Needs a model endpoint: `VB_BASE` (default p0), `VB_MODEL` (default
`heiko-5.5`, the voice model), `VB_KEY_CMD` (default `p0-api-key`).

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
(the adb key not approved); `expect.tv` `app`, `input`, `muted`,
`playing`, `volume` (`30`, `>20`, `<=15`); `expect.max_calls`
(`{tv_open_app: 2}`: no retry loop) and `expect.reply_max` (characters of
the last reply).
Ambiguous remarks ("it's so hot") must not actuate: the expected answer
offers the aircon (a question), and the next turn's "yes" switches it on in
cool.
