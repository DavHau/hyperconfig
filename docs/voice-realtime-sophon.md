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

## Re-check (2026-12-07): config bug, quantization, or the model?

Dave doubted the "lies about actions" result. Checked against the
upstream docs, the issue tracker, and a fresh re-test on vit at full
precision. **Verdict: it is the model. Our setup and our FP8 were not the
cause.** The 4B builds cannot call tools; the authors say so and explain
why.

### What the authors say (quoted)

- Model card, HF `adventists-ai/Sophon-Realtime-4B-Flash` README.md
  (rev 052cb79): "Limits: the 4B does not call tools and knows much less
  than our 32B builds (use those when answers must be right)."
- Repo README (main 2eddefb), line 293: "**The 4B builds do not support
  tool calling** (it answers instead of calling the tool; see #20); for
  tools and Live mode delegation, use a 32B build."
- Repo README line 161: "Live mode needs a 32B build: the 4B builds do
  not delegate yet." (So the H100 "7/7 delegated" line above it is the
  32B, as we suspected.)
- `finetune/README.md`: "The 4B thinker does not support tool calling.
  Training on tool-call data may bring some of it back; we have not
  tested this." Same statement in `docs/frameworks.md` and the LiveKit
  plugin README.
- Maintainer (BKtensor) in
  [issue #20](https://github.com/adventists-ai/sophon-realtime/issues/20),
  2026-11-23: "The 4B builds do not support native tool calling at the
  moment. The 32B builds' tool calls come from their base language
  model; the 4B thinker lost that ability during speech training, and
  its sound-tag adapter has no tool data." The reporter used BF16, vLLM
  0.30 / vLLM-Omni 0.30, the bundled weather recording and a weather
  tool: the 4B said "I can't hear you clearly, please speak up" and made
  no call; 32B Flash and 32B Flash-4bit called it. The maintainers
  reproduced this.
- The CHANGELOG has no entry that adds tool calling to the 4B.

### Was our setup right?

Yes. It matched the reference: the repo's installer versions (vLLM 0.30,
vLLM-Omni 0.30), the 4B config's sampling (temperature 0.7, top_p 0.9),
tools given the documented way (session `tools`, which the plugin puts
into the chat template's `<tools>` block plus its `SYS_TOOL` rule), and
the repo's own `live_test.py` with the gateway's `delegate` tool. The
repo defines no other handoff mechanism for the 4B, and no system-prompt
rule that unlocks it. The only real deviation was the FP8 thinker, and
the re-test below rules that out.

### Others' experience

- [#20](https://github.com/adventists-ai/sophon-realtime/issues/20): same
  result as ours, confirmed by the maintainers (above).
- [#32](https://github.com/adventists-ai/sophon-realtime/issues/32)
  (32B on Mac/MLX): even the 32B often says "Let me check that." and ends
  its turn without the call (P(end of turn) 0.80-0.998 at that point);
  in one case it "claimed the reminder was set without calling". So
  "says it, doesn't do it" is a family trait, and it is worst on the 4B.
- [#5](https://github.com/adventists-ai/sophon-realtime/issues/5) /
  PRs #29, #31, #33, #34: the people who got tools working use the
  **32B** (Mac, OpenClaw Talk) with Sophon as the voice and the real work
  delegated to another agent.
- HF discussions on the 4B Flash/Tag/E2E, DuplexJev-4B-Para and the Space:
  nothing on tools (only the Space transfer thread and spam). LiveKit
  issue [#8836](https://github.com/livekit/agents/issues/8836) and the
  vLLM-Omni RFC [#10406](https://github.com/vllm-project/vllm-omni/issues/10406)
  mention function calling only in general. A web search (Reddit, X,
  blogs) found no report of tool calls working on a 4B build.

### Existing quantizations (Dave's question)

The thinker weights are byte-identical in 4B Flash, Tag and E2E (same
shard hashes), so a thinker quant of one build applies to all three.

| Repo | Who | Format | Size | Downloads / likes | Runs in vLLM-Omni? | Fits vit 16 GB with Flash talker? |
|---|---|---|---|---|---|---|
| [Sophon-Realtime-4B-Tag-W4](https://huggingface.co/adventists-ai/Sophon-Realtime-4B-Tag-W4) | adventists-ai (official) | GPTQ W4A16, int4 sym, group 128, calibrated on spoken + written chats (compressed-tensors) | thinker 3.05 GB, repo 11.3 GB | 275 / 1 | yes (`tag/start.sh` picks a `4b_w4` config) | Tag as shipped: no (~21 GB, CosyVoice talker). The same W4 thinker inside Flash: unreleased; the authors estimate ~15.5 GB, "too close to a 16 GB card" (CHANGELOG 1.5.0) |
| [Sophon-Realtime-4B-Flash-MLX](https://huggingface.co/adventists-ai/Sophon-Realtime-4B-Flash-MLX) | adventists-ai | MLX 8-bit, group 64 (the authors' choice of "safe") | 9.2 GB | 580 / 2 | no (Apple only; card: "tool calls ... are not in the Mac version yet") | n/a |
| [Sophon-Realtime-4B-Flash-Preview](https://huggingface.co/adventists-ai/Sophon-Realtime-4B-Flash-Preview) | adventists-ai | bf16, new thinker weights for SGLang-Omni native duplex | 13 GB | 73 / 0 | SGLang-Omni | same as bf16 (no) |
| [Xylolabs/Sophon-Realtime-4B-Flash-GGUF](https://huggingface.co/Xylolabs/Sophon-Realtime-4B-Flash-GGUF) | community | GGUF Q2_K-Q8_0 (imatrix), thinker text model only | 1.7-4.3 GB | 2954 / 1 | no (llama.cpp; no audio tower, no talker) | n/a |
| Xylolabs MLX 4/8-bit, amosgyamfi CoreAI, manateelazycat AIPod (Jetson) | community | Apple / Jetson runtimes | 2.3-9 GB | <60 each | no | n/a |
| ModelScope `AdventistsAI/*` | official mirrors | same as HF | | | | |

No FP8, AWQ or bitsandbytes build of any 4B exists on HF or ModelScope.
The 32B quants (official Flash-4bit ~30 GB, NVFP4A16 thinker 22.7 GB,
GGUF >= 16 GB) don't fit vit. Memory was never our blocker anyway: our
FP8 build ran at 14.9 of 16.3 GB.

### Re-test on vit (silent, files only)

Thinker only (no talker needed to see tool calls), HF transformers with
the authors' own loader (duplexjev 0.7.1), prompt built exactly like the
Flash plugin (persona + `SYS_TOOL`, chat template with `tools=`, thinking
off). 16 items: 4 of the repo's own recordings (`live/cases`: time,
weather, chat, sky) and 12 of ours (EN HA actions/reads, info lookups,
2 German), each greedy + 4 samples at the reference sampling. Two tool
setups: six HA-style tools, and the gateway's single `delegate` tool.
Control: Qwen3-4B (the thinker's base model) with the same prompt, as
text. Run in a `systemd-run` unit (400% CPU, 24 GB RAM, 4 threads); the
GPU was free; everything was deleted afterwards.

| Thinker | tool calls, HA tools (greedy / sampled) | tool calls, `delegate` | fake action claims |
|---|---|---|---|
| Sophon 4B **bf16** (reference precision) | 0/14, 0/56 | 0/14, 0/56 | 4 ("I've set a timer for 10 minutes", "I'll close all the blinds...", "Ja, die Hausstüte ist abgeschlossen") |
| Sophon 4B bf16, question as text (no audio) | 0/14, 0/56 | 0/14, 0/56 | same 4 |
| Sophon 4B, our FP8 (e4m3 per-channel weights) | 0/14, 0/56 | 0/14, 0/56 | same 4 |
| Sophon 4B, **official GPTQ W4A16** (Tag-W4 thinker) | 0/14, 0/56 | 0/14, 0/56 | same 4 |
| Sophon 4B Flash-Preview thinker (new weights) | 0/14, 0/56 | 0/14, 0/56 | 2-3 |
| **Qwen3-4B base**, same prompt and tools | **11/14, 45/56** | 2/14, 10/56 | 0 |

With tools present, the 4B answered weather, time, light and door with
"I can't hear you clearly, please speak up", word for word what #20
reports, even when the question came as text. Without tools it heard
the same audio fine. The probability that the reply starts with
`<tool_call>` was ~0.002 (median), and no item reached 0.11.
If we force "Let me check that." plus a newline, it continues with
`<tool_call>` at p≈0.96, but it does the same for "why is the sky blue"
(0.9) and "how are you" (0.5). So it can still write the format, but it
no longer decides when a tool is needed. That matches the maintainers'
explanation. Quantization changes nothing: bf16, our FP8 and the
official calibrated W4 behave the same.

### Recommendation

- **Don't let any 4B build decide or perform actions.** Keep the routing
  outside the model, as built: the ASR transcript decides, and every
  request with an intent goes to the `voice` agent (or a normal LLM),
  never to Sophon.
- If Sophon is used at all, use it only as the **listener/talker**:
  turn-taking, back-channels, an instant filler, and speaking the
  agent's answer verbatim (`say`). Its own free answers should be limited
  to English small talk (~6 % of Dave's turns), or dropped completely.
- Tool use by the model itself needs a 32B build (one 32 GB GPU at
  4 bit), and even the 32B skips calls (#32). Not possible on vit.
- So the earlier verdict stands: keep today's pipeline. The cheap
  wins are an instant "one moment" and sentence-by-sentence TTS of the
  agent's reply.
