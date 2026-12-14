# voice-bench

Benchmark and landing gate for the voice path (Voice PE -> Sophon ->
ask_hermes -> the voice gateway's brain -> Home Assistant). Nothing here
touches a real device: Home Assistant is `mock_ha.py`.

## Parts

| file | what |
|---|---|
| `mock_ha.py` | Dave's entities (names, areas, aliases, hvac modes copied from cm-pi), HA 2026.12 semantics that matter (`climate.turn_on` = HEAT on the Haier), HA's MCP tools, the `aircon_set` script (`modules/nixos/voice-gateway/ha-aircon.nix`, same contract). `naming="before"` = the registry before the reset (both aircons "Aircon", no script). |
| `ha_tools.json` | HA's MCP `tools/list` as cm-pi served it (2026-12-14). |
| `cases/*.yaml` | the cases (format below): aircon, devices (lights, TV, other climate), conversation (weather, time, corrections, ambiguous, overheard, chatter). EN/DE/TH. |
| `run.py` | the text suite: runs `modules/nixos/voice-gateway/brain.py` (the code the gateway runs) or the pre-reset path (`--pipeline legacy`) against the mock; writes `results.jsonl`, `scores.json`, `scores.md`; exit 1 when the gate fails. |
| `test_bench.py` | the deterministic part (no model): flake check `voice-bench`. |
| `default.nix` | the check and the app `nix run .#voice-bench`. |

Audio level through Sophon: `modules/nixos/voice-sophon/device_bench.py`
with `bench-audio.sh` here (TTS WAVs with room noise, soft speech,
multi-turn), the bridge's ask socket pointed at a gateway on the mock HA.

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
Ambiguous remarks ("it's so hot") must not actuate: the expected answer
offers the aircon (a question), and the next turn's "yes" switches it on in
cool.
