# dub-bench

The AI dub's reference-scene bench (docs/ai-dubbing.md): run the real
pipeline on a short section outside dubd, then audit the result per line
for what Dave hears: voices that go missing, a character whose accent or
tone jumps between lines, lines given to the wrong character, lines off
their slot. Calibrated on the official German dub of the same section;
validated with injected faults; compared with Dave's marks.

Built as `.#dub-bench` (`modules/flake-parts/dub-bench.nix`). GPU parts run
on vit; every GPU command takes `flock /var/lib/dub-bench/gpu.lock`
(`--gpu-lock`), the lock the other benches on vit share. No data leaves the
fleet: the models come from Hugging Face at pinned revisions (stage
weights read offline from the worker's cache), the translation step calls
OpenRouter exactly as the worker does.

## Section dir

`en.flac` (original audio), optional `de.flac` (official German dub, same
cut), optional `video.mp4`, `section.json` (`{start, end, title, lang}`;
`start` = the section's place in the film, used to align Dave's marks).

## Commands

```
dub-bench run <section> --out <run> [--variant name] [--env K=V ...] [--stage /nix/store/...-dub-stages/bin/dub-stage]
dub-bench audit <run> --out <audit> [--reference de-vocals.flac] [--ours other-dialogue.flac] [--accent-cal cal.json]
dub-bench accent-cal <run> --out <run>/accent-cal.json   # obsolete (language-ID era); audit ignores it
dub-bench validate <run> --out <dir>            # (a) clean vs itself, (b) injected faults
dub-bench adopt --out <run> --lines lines.json --orig vocals.flac --ours voice.flac [--background ..] [--video ..]
dub-bench compare-markers <audit> markers.json  # precision/recall per issue, ±1.5 s
dub-bench accent-train items.json --work <dir>  # (re)train the accent judge on labelled clips
dub-bench accent-score take1.wav take2.wav --text "German line"   # takes of one line, worst first
```

## Pipeline API (accent judge, for take selection)

```python
from dub_bench.accent import AccentJudge          # PYTHONPATH: <.#dub-bench>/lib/dub-bench
j = AccentJudge(device="cuda")                    # once per process
r = j.score(wav_16k_mono_float32, "Ich kenne Falcone gar nicht.",
            source="I don't even know Carmine Falcone.")   # source optional
r["severity"]   # 0..1, P(English-accented); r["accented"] = severity >= the model's threshold
r["phones"]     # the English-sounding phones: [{text, de, en, cls, llr, t}]
```

Needs espeak-ng (`$DUB_BENCH_ESPEAK`, set by the package wrapper, else
PATH) and the phoneme model's weights in `$DUB_BENCH_HF/hub` (default
`/var/lib/dub-bench/hf/hub`; `facebook/wav2vec2-xlsr-53-espeak-cv-ft` at a
pinned revision, 1.2 GB, downloaded on first use). fp32, ~1.3 GB on the
card; numpy for the rest. Rank the takes of one line by severity: the
ranking is the robust part; the absolute cut is calibrated per section on
the official dub by `audit`. `source` (the English line) keeps shared names
and loan words ("Harrison", "Freakshow") from counting against a take;
words espeak itself reads as English ("cool") never count either.

How it was trained and checked (ground truth, numbers, blind spots):
`accent-train` on Common Voice 17 German (CC0): clips whose speakers mark
their accent "Amerikanisches/Britisches/Kanadisches Deutsch" against
"Deutschland Deutsch" speakers, cross-validated with speakers kept apart,
then tested on an unseen learner corpus (LeaP: English-L1 learners vs
natives). Training clips are whole recordings, the audit scores
VAD-gathered speech of a line window: a small domain shift. The judge
separates speakers (a character's lines together) much better than single
lines, and it also reacts to short, shouted or mumbled lines; hence the
audit compares each line with the official dub's same line and reports a
per-character verdict.

`run` = dubd's steps for one job: `dub-stage separate|transcribe|translate`
on the section, dubd's own chunk planning (`dubbing.media.plan_chunks`,
180 s / 60 s first chunk), `dub-stage voice` per chunk, dubd's mix (ffmpeg
amix with the background). The stage is the packaged one unless `--stage`
names a variant build (the dub-fix agent A/Bs its branch with the same
command: `nix build ../hyperconfig-dub-fix#dub-bench` or pass its
`dub-stage`). Bench-side only, the voice stage's deletion of takes/ and
refs/ is skipped (`dub_bench/keep/sitecustomize.py`), so `lines.json`
holds per line the winning take (model, CER, similarity, tempo), every
scored take and the reference clip. With `de.flac`, the official dub is
separated too (`ref-vocals.flac`). Everything resumes from the run dir.

`audit` tracks: `vocals.flac` (English vocals), `dialogue.flac` (ours,
the voice stage's output), `ref-vocals.flac` (official German vocals).
Per line (window: line start - 0.25 s to end + 0.6 s, never into the next
line):

| issue | how | calibration |
|---|---|---|
| missing | Silero VAD on the English vocals vs ours: silence >= 0.5 s where the original speaks; whole utterances and inner gaps count, tails < 1.2 s (a shorter German line) are `missing-minor`, as are gaps where the official dub is silent too; plus lines buried > 12 dB under the background. Each traced to a stage: not diarized / not transcribed / empty translation / all takes rejected / chunk boundary / take too short / mix | the official dub judged by the same rule |
| tone | SpeechBrain ECAPA (VoxCeleb; not the WavLM-ECAPA the pipeline selects with) per line; leave-one-out distance to the character's centroid and the jump from the character's previous line, both above p95 | p95 per duration bin of the official dub's same-actor lines (its own voice clusters) |
| wrong-voice | the line is closer to another character's centroid than to its own (margin above the reference's p95) | same |
| speaker | a line given to the wrong character: its voice is closer to the same other character's centroid than to its own (by > 0.05, `SPEAKER_MARGIN`) in the English original AND in the official dub (two independent actors agree). The official dub's lines clustered by voice and mapped to our characters give the confusion matrix in summary.md (display only: similar voices merge) | - |
| accent | the accent judge (`dub_bench/accent.py`): the line's known German text is phonemised (espeak-ng) and force-aligned on a multilingual IPA phoneme recogniser (wav2vec2 XLSR-53 espeak, `facebook/wav2vec2-xlsr-53-espeak-cv-ft`); per German phone an English reader typically replaces (r→ɹ, ç→ʃ, x→k, umlauts, eː/oː→eɪ/oʊ, a→æ, l→ɫ, ʃt→st, -er→ɚ) the English substitute's likelihood against the German one, plus goodness of pronunciation, the CTC likelihood of the English-ised vs the German phone string, English-only phone mass and phone error rate; a logistic over these (`accent_model.json`, trained by `accent-train` on human speech: Common Voice German speakers marking their accent American/British/Canadian German vs native speakers) gives the severity P(English-accented); the English-sounding phones are listed per line. Language ID is NOT the accent score any more: it says "German" for German words spoken with English phonetics | a line is flagged above the official dub's p97.5 (its lines judged the same way, their text from Whisper large-v3), or at least 0.55 and 0.2 above the official dub's severity on the same line (`ACCENT_PAIRED_FLOOR`, `ACCENT_MARGIN`); without an official line: the judge's own threshold (native p95 of its training speakers); lines under 1.5 s of speech never. A character is ACCENTED (summary.md) when its median is at least 0.40 and 0.08 above the official actor's on the same lines (`CHAR_FLOOR`, `CHAR_MARGIN`). Calibrated on the Batman runs H/A/N/N2/job7: characters heard clean sat 0.06-0.25 below their official actor and never had a line more than 0.17 above it; N2's Gordon (heard accented, the old rule flagged 2 of his 16 lines) sits 0.14 above and now fails |
| wrong-language | the translated text in another script (`丢你！`) or with no letters at all (an empty or "..." translation of a grunt), English left untranslated (English function words, or the text equal to the English source), a take whose back-transcription misses the text (CER >= 0.5), language ID P(en) >= 0.8 on >= 1.5 s of our speech (`dub_bench/langcheck.py`) | - |
| timing | >= 0.5 s more of our speech after the line (where the original is already silent) than the official dub has there (window extended to the next line, at most 3 s), or under half the original's speech time; the official dub's span alongside | - |

Caveat: tone thresholds come from the official dub grouped by its own voice clusters, which are tight by
construction, so the reference p95 is a little low (more tone flags on ours); Dave's marks settle the margin.

Outputs: `lines.tsv` (every metric + provenance), `flags.json`,
`summary.md` (rates per issue, ours vs the official dub's self-check),
`calibration.json`, `reel.mp4` + `reel.tsv` (every flag ±2 s with a label:
line, issue, character, winning model). Features are cached in
`<run>/features/`, so re-running with other thresholds costs seconds.

`compare-markers` reads the marker tool's JSON leniently (a list or
`{markers: [...]}`, times `t`/`time`/`at`/`start` in seconds or mm:ss,
types mapped by keyword: missing, accent, tone/voice/person, speaker,
timing) and subtracts the section's start (`--offset`).

## Tests

`checkPhase` runs `tests/test_bench.py` on synthetic signals and
embeddings: intervals and VAD, missing runs and the stage trace, tone
calibration/flags, speaker mapping, fault injection and recall, marker
parsing and scoring, the keep shim.
