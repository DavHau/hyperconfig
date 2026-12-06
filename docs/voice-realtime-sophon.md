# Realtime voice front (Sophon-Realtime-4B-Flash) on vit: evaluation

Status: **evaluated, not cut over.** The production path stays as described
in the voice-assistant notes: Voice PE -> HA pipeline -> STT on vit -> voice
router on som -> hermes `voice` agent -> TTS on vit. Nothing here is deployed.
The prototype runs by hand on vit as transient units. The firmware for a
full-duplex Voice PE is prepared but not flashed:
`locations/home/esphome/voice-pe-realtime.yaml`.

## What was tested

- Model: adventists-ai/Sophon-Realtime-4B-Flash (Apache-2.0, weights
  1.4.0) on vLLM-Omni, on vit's RTX 5080 Laptop (16 GB). The 4B is a
  Qwen3-4B thinker with a Qwen3-ASR audio tower, plus a Qwen3-TTS talker.
  The upstream configs want ~21 GB, so ours is a 16 GB variant: online fp8
  for the thinker, max_model_len 4096, max_num_seqs 2. The engine uses
  13.5 GB; with the live gateway and its side ASR (Qwen3-ASR-0.6B) it is
  14.9 of 16.3 GB.
- Test set: 48 requests (32 EN, 16 DE): small talk, HA reads and actions,
  facts, multi-step and big tasks. Each has 2 synthetic voices plus a noisy
  copy (144 wavs). Every run used audio files only and played nothing.
- Old pipeline on the same wavs: speech-stt, then the `voice` agent's
  api_server on som (directly, never the router, so no late announce),
  then speech-tts time to first audio. Actuating items were never sent to
  the agent.

## Findings

1. **The 4B never calls tools.** That is 0 of 96 benchmark turns, 0 of 9
   targeted tries, and 0 of 7 in the repo's own delegation test on our
   build. Instead it claims actions it did not do ("I'll turn on the
   bedroom AC", "Ja, die Haustür ist abgeschlossen"). This matches its
   model card ("the 4B does not call tools"). It cannot hand off by itself.
2. **German content is unreliable.** The audio is clear (the old STT
   recovers its words), but the answers are often wrong or nonsense.
   Examples: "how hot does water boil" got "compute the water in grams";
   "who wrote Faust" got "I can't hear you, speak up"; "Wärmepumpe" was
   explained wrongly. English small talk and simple facts are fine, but
   with noise it said Thailand's currency is "the New Taiwan Dollar".
3. **Design that works without tool calls (front routing):** the gateway's
   side ASR produces a transcript at the end of the turn, and a rule
   router decides per turn:
   - English small talk (greetings, thanks, jokes, name, goodbyes) goes to
     **self**: Sophon's own reply.
   - Everything else, and all German, goes to **handoff**: Sophon's own
     reply is dropped (prototype "hush" patch), it speaks a filler ("One
     moment"), the `voice` agent answers with the same HA tools and the
     same trusted/untrusted model, and Sophon speaks the agent's text
     verbatim (`say`).
4. **Routing accuracy:** 44/48 on the test set, where all 4 misses are
   German small talk sent to the agent by design. On Dave's 142 real voice
   turns (Thai removed), 9 route to self, all genuine small talk or
   acknowledgements, with 0 actions or questions wrongly kept by Sophon.
   **So only ~6 % of real turns benefit from Sophon's speed.**

## Numbers

Seconds after the end of speech in the file, median (p90). "Answer" is the
first audio of the real answer, not the filler. Old pipeline = STT + agent
+ TTS first audio. That excludes HA's end-of-speech wait, while the realtime
numbers include their own VAD (0.5 s silence). Agent times for the front
are the same agent's measured times. Front run: v0 voice, gateway energy
VAD threshold 0.008.

| group (n) | front: first audio | front: answer | old: answer (n) |
|---|---|---|---|
| EN small talk (6) | 0.65 (0.69) | 0.65 (0.69) | 1.64 (2.98) (6) |
| EN facts (8) | 0.90 | 2.93 (3.18) | 1.39 (2.64) (8) |
| EN HA (8) | 1.03 | 2.51 (5.39) | 1.84 (5.47) (3 reads) |
| EN multi-step/big (10) | 1.26 | 11.5 (19.9) | 13.0 (21.2) (6) |
| German, all (16) | 0.98 | 3.22 (3.74) | 2.47 (6.44) (11) |

Second voice (v1) and the noisy copy give the same picture: small talk
0.84 / 0.54, facts 2.93 / 2.21, HA 4.23 / 5.41, German 3.27 / 1.40.
Failures across the 144 front runs: 1 turn got no gateway VAD (ha12 v1, so
Sophon answered alone: "Ja, die Hausaufgabe ist abgeschlossen"). In 2
noisy turns the filler played but the answer never did: the plugin only
emits a `say` when it thinks the user is silent, and steady noise keeps
that from happening.

Front breakdown on a handoff: the transcript is ready at 0.70 s (p90 1.27).
The agent's own time is the same as today. Speaking the result via `say`
adds 1.0 s (p90 1.7), the same as Kokoro's first audio in the old TTS
(median 1.03). Sophon alone (no routing) answers in 0.26 s, but it is
wrong or fake for anything beyond small talk.

## Verdict

**No cutover.** For Dave's real use (HA control and questions), the
answer comes from the same agent at about the same time. What the front
adds: a filler at ~1 s instead of silence, a faster answer for ~6 % of
turns (small talk), and full duplex once the device streams. What it
costs: 15 GB of the GPU around the clock, a second voice path outside HA,
custom firmware without HA timers or announcements, and a prototype engine
patch. German must go through the agent anyway.

Options, best first:
1. Keep the old pipeline. Cheapest wins on it: stream the agent reply
   into sentence-wise TTS, and play an instant "one moment" clip when the
   agent takes over ~1.5 s.
2. Sophon only for an explicit "conversation mode" (English chat, no HA).
3. Re-test when a Sophon size that calls tools fits 16 GB (the 4-bit
   Flash-4B is announced but needs ~15.5 GB), or when HA PR #188283
   (audio conversation agents) lands. Our front could then sit behind HA
   with stock firmware.

## Prototype on vit (by hand, root, `/var/lib/voice-realtime`)

- Units (transient, gone at reboot): `vrt-engine` (engine.sh, :8000/:8700
  loopback), `vrt-live` (live.sh, gateway :8780 loopback,
  `SOPHON_LIVE_VAD_RMS=0.008`).
- Patches to the upstream code (`*.orig` kept): `/bridge/<key>/hush` and
  `_bridge_hush` in the plugin, `response.cancel` -> hush in the gateway.
  Needed so a routed turn's own reply is dropped. Without it the filler
  waited 5-9 s.
- Engine pitfall: `say` uses constrained decoding with one choice. Text
  with typographic quotes makes the grammar invalid and the turn goes
  silent, so sanitise first (the router's TTS rule).
- Gateway pitfall: the energy VAD floor of 0.015 missed 7 of 144 quieter
  wavs (no transcript, so no routing, so Sophon answered alone and made
  claims). 0.008 catches all of them. Silero catches all too, but costs
  +0.6-1 s.
- Bench data: `bench/` (testset, wavs, `front_bench.py`, `runs/`).
  Handoffs in the bench replay the agent's measured reply and time
  (`old_agent_full.json`): vit cannot reach som's api_server, and no
  p0/agent key is put on vit.

## Firmware (prepared, not flashed)

`locations/home/esphome/voice-pe-realtime.yaml` is the va_client fork
(TristanBrotherton/voicepe-realtime-firmware, pinned) with Hey Diggi and our
api/OTA keys. `esphome config` passes. It needs a va_client endpoint on vit
(`ws://<vit>:8790/`), which does not exist yet: only build/flash it when
that bridge exists. Back to production: flash `voice-pe.yaml`.
