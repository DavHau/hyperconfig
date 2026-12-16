# AI dubbing (Webtor button → dub, playable while dubbing)

Dave: a pipeline triggered from a button in Webtor, a dashboard showing
its progress, a sample as soon as part of a film is dubbed, dubbed front
to back so the finished part can be watched. Models: chosen separately
(A/B on vit); this is the service around a pluggable voice stage.

## Shape

| piece | where | what |
|---|---|---|
| `dubd` | som, `modules/nixos/dubbing/default.nix` (uid 1232) | job queue (sqlite), CPU stages, HLS, dashboard, add-on |
| `dub-worker` | vit, `modules/nixos/dubbing/worker.nix` (uid 1233) | leases GPU tasks, runs the stage program, GPU politeness |
| package | `pkgs/dubbing` (Python stdlib + ffmpeg, hls.js) | `dubd`, `dub-worker`, `dub-stub-stage`; unit tests in checkPhase |
| models | `pkgs/dub-stages` (`hyper.dubWorker.models.enable`, on for vit) | `dub-stage`: the real stage program (below) |
| button | `modules/nixos/webtor/web-ui-dub.patch` | "Dub (AI)" + language on a video's file card → `/dub/new` |
| front | `modules/nixos/dubbing/front.nix` in Webtor's lan-front site | `/dub/` gated by pocket-id, `/dub/addon/<token>/` ungated |
| test | `checks.dubbing` (`modules/nixos/dubbing/test.nix`) | two VMs, stub stage |

Native systemd units, no containers. Dashboard: https://webtor.davhau.com/dub/
(same origin as Webtor, so no new name, certificate or OIDC callback).

## Pipeline (one job = torrent × file × language)

1. `fetch` (som): Webtor's API export link (agents' key) → the file via
   `/torrent-http-proxy/` on the local front; resumable (Range).
2. `prepare` (som): video **copied** into fMP4 HLS once; original audio →
   AAC HLS + FLAC; the source file is then deleted.
3. Whole-film GPU passes (vit, one task each): `separate` → `transcribe`
   → `translate` (whole-film context).
4. `plan` (som): chunks cut at pauses of the script, first ~60 s, then
   ~3 min (2–6 min bounds).
5. `voice` (vit), front to back, the worker kept two chunks ahead; each
   finished chunk is mixed with the background stem on som, encoded as
   AAC fMP4 segments and put on the film's timeline: each fragment's
   decode time (tfdt) is shifted to the chunk's film time and all chunks
   share one init segment (`dub-init.mp4`, one `EXT-X-MAP`), so players
   seek and stay in sync across chunks. (ffmpeg's `-output_ts_offset`
   only writes an edit list into a per-chunk init, which hls.js and MSE
   ignore: every chunk played from 0. Jobs mixed that way are moved onto
   the timeline in place at dubd's start, `Dubd.migrate`.) Appended
   to the dub track. Intermediates are deleted when the job is done.

Playback while dubbing: `hls/<job>/master.m3u8` (video + `EXT-X-MEDIA
TYPE=AUDIO` "<Lang> (AI dub)" default and "Original"). All three media
playlists are EVENT playlists cut at the dubbed position and get
`#EXT-X-ENDLIST` when the job is done. "Sample" on the dashboard = the
newest finished chunk on the full player (picture + dub), from its first
second to its last (`hls/<job>/sample/<chunk>.m3u8`, audio only, stays
for other clients). Tested in a headless Chromium
(`pkgs/dubbing/tests/browser_check.py`, in `checks.dubbing`: seeks across
chunks, track switch, sample); post-deploy, the same script runs against
som through an ssh tunnel to `ui.sock` (see its docstring). Nuvio/Stremio: add-on
`/dub/addon/<token>/manifest.json`, a stream "Thai dub (AI) – 37% done"
per job linked to a Stremio video, pointing at a dub-only master (video +
dub audio, one rendition).

## Markers (listening tests)

Dave's plan for judging dubs: he watches a short reference dub once and
marks every problem he hears; an automatic detector is tuned until it finds
the same spots, then runs on more samples. On the dashboard's player, phone
first: the big **Mark an issue** button under the video (key M on a
keyboard) pauses (leaving fullscreen) and opens a form at that moment:
issue chips (`missing voice`, `accent`, `tone`, `timing`, `translation`,
`other`), an optional comment, **Save** (playback resumes; Enter) and
**Cancel** (stays paused; Esc). The one-tap chips under the Mark button
save a marker of that type at the current moment at once, without a
comment and without pausing. The markers are listed under the player
(time, type, comment): a tap on one seeks there, `delete` (tap twice)
removes one.

Stored in dubd's sqlite (`markers`: id, job, t, type, comment, created;
deleted with the job). `t` is always **film seconds**, also for a clip job
(below), whose player starts at the section's start; `player_t` is the
position on the job's own player. Deleting a job deletes its markers (the
delete confirm says how many): save the JSON first if they are still
needed. For agents (as uid nginx on som):

    GET  /dub/api/jobs/<id>/markers           -> {job, title, lang, clip, types, markers: [{id, t, player_t, type, comment, created}]}
    POST /dub/api/jobs/<id>/markers           {t, type, comment}   (X-Dub-Request: 1)
    DELETE /dub/api/jobs/<id>/markers/<mid>                         (X-Dub-Request: 1)

Same gate as the rest of the dashboard (pocket-id, `X-Dub-Request`, Fetch
Metadata); never on the add-on's ungated path.

## Re-dub with the current pipeline

A job keeps the voice recipe it started with (a film's voices don't change
mid-film), so a pipeline change (a new recipe, a translation fix) reaches
existing jobs only through **↻ Re-dub** on a job's card: a panel with
**voices only** / **also the translation**, what is kept, a GPU-time
estimate (about 5x the film's length: recipe N needs ~14 min per 210 s,
plus mixing; a finished job separates its audio again, a few minutes) and
Start / Cancel. Works for done, paused, failed and active jobs, not before
the film is fetched and prepared.

    POST /dub/api/jobs/<id>/redub   {from: "voice" (default) | "translate" | "transcribe"}   (X-Dub-Request: 1)
      -> {id, generation, from, stage, redo: [kinds]}   409 while fetching/preparing

- Kept: the HLS video, original audio and reference track, the transcript
  (`from` voice/translate) and translation (`from` voice), the markers (film
  time), the chunk cuts (when the new script cuts the same chunks), and the
  **old dub**: it keeps playing; each chunk's segments are replaced in place
  once that chunk is mixed again, front to back (new fragment names
  `fg<generation>-…`; the old files are swept when the job is done). A new
  script with other cuts (a new translation's timing never changes them; a
  new transcript may) drops the old dub at `plan`: the dub track restarts
  from the film's start while video and original keep their range. A film
  dubbed to its end keeps `#EXT-X-ENDLIST` while it is re-dubbed, so Nuvio
  still treats it as a finished film.
- Redone: the tasks of the redone kinds are deleted (task ids are never
  reused: a worker still holding one gets 410 on every call, and results
  land only after a re-check under the scheduler's lock), every chunk goes
  back to pending, the job is active again. A finished job's separation
  stems were deleted when it was done: `separate` runs again on audio
  decoded back from its original-audio HLS (the 160 kb/s AAC copy, a little
  lossier than the source; a job not yet done keeps its stems and skips it).
- The worker side: each task carries the job's `generation` and `reset`
  `{kind: generation}`; the stage (`dub-stage`) drops that kind's per-job
  cache once per generation (`<job cache>/reset.json`): voice = the recipe
  pin, `voice/`, the per-character model choice and the target-language
  anchors (the English anchors stay: cut from the original along the
  transcript); translate = `translate-<lang>/` and the cast; transcribe =
  `transcribe/` and all anchors (`from: transcribe` is API only: a change to
  ASR, cast or anchor picking reaches a job only that way). So the voices
  use the stage's current default recipe.
- What a dub was made with: the stage writes `result.json`
  (`{pipeline: stages-<hash of its code>, recipe}`, `dub-stage version`
  prints the hash), the worker sends it with `done`, dubd records it per
  chunk; the card shows "made with: recipe N · stages-… (22 chunks)" and
  "being re-dubbed: 3/22 chunks new" while it runs. Chunks from before the
  tracking say "before version tracking".
- The job's log says what was redone, restarted where, and each chunk's
  recipe when mixed. A paused job becomes active (the re-dub is the
  request to run it).
- Deploy order after a change here: vit's dub-worker first (it ignores
  fields an old dubd lacks), then som's dubd; start a re-dub only once both
  run the new code (an old worker would not drop the job's recipe pin).

## Clip jobs and a reference track

`POST /dub/api/jobs` takes two optional keys (API only, no button):

- `clip: {start, end}` (film seconds, at most 3 h): only that section is
  dubbed. `fetch` reads the section plus 10 s margins from Webtor's link
  with ffmpeg (Range requests: Webtor fetches only those pieces, not the
  whole file; film timestamps kept), `prepare` cuts it frame-exact and
  re-encodes the video to H.264 SDR <= 1080p (tone-mapped from HDR), so an
  AV1/HEVC/4K release plays in every browser. The job's timeline starts at
  the section's start. A clip is its own job (`variant`) next to a dub of
  the whole film, and is not listed in the Nuvio add-on.
- `reference: {lang, name}`: one more audio stream of the **same file**,
  picked by its language tag (commentaries skipped), e.g. a release's
  official German dub; offered as an extra rendition `name` (default
  "German (official)") in the dashboard's player (not in the add-on's
  dub-only master), so a listener switches AI dub / official dub /
  original while marking. Only a language and a label come from the
  request, never a path or URL. A second request for the same file,
  language and section returns the existing job (its reference unchanged).

The first dubd start with this version rebuilds the `jobs` table once (new
`variant` column in its unique key; ids, rows and references kept, in one
transaction) and leaves a copy of the old store as `dubd.sqlite.pre-variant`
next to it. Restarting dubd with a job running is safe as before: a
running download/prepare is queued again, the worker's leases survive.

### The reference scene (Knives Out, English -> German)

Release: `Knives.Out.2019.2160p.BluRay.AV1.Opus.Multi.en.de.mkv` (infohash
`518ff88d894257ba6655029e3e8d718c9f634876`, file id
`2b45f5a0d07cd2573057a375918726f38cdfbf2f`, 13.2 GB; audio #1 English 5.1,
#2 German 5.1), the only release with both tracks in bitmagnet and Jackett.
Section: the will reading, film 4118-4362 s (1:08:38-1:12:42, 4 min 4 s):
Alan Stevens reads Harlan's statement (calm), the will leaves everything to
Marta, the family (Linda, Walt, Joni, Richard, Meg, Donna, Ransom) shouts
over each other, Blanc, Elliott and Wagner in between, then they chase
Marta (quiet lines) to her car; about 12 speakers, men and women, overlap,
raised and quiet voices. The swarm serves this release slowly (10-120 KB/s
from som's tunnel): the section's ~450 MB of clusters take hours. Expected
GPU time once fetched: ~28 min per 5.5 min of film, so ~20-25 min.
Creating the job (as uid nginx on som, after the deploy):

    curl -s --unix-socket /run/dubd/ui.sock -H 'X-Dub-Request: 1' -H 'Sec-Fetch-Site: same-origin' \
      -H 'Content-Type: application/json' http://x/dub/api/jobs -d '{"infohash":"518ff88d894257ba6655029e3e8d718c9f634876",
      "content":"2b45f5a0d07cd2573057a375918726f38cdfbf2f","lang":"de","title":"Knives.Out.2019.2160p.BluRay.AV1.Opus.Multi.en.de.mkv",
      "video_id":"tt8946378","clip":{"start":4118,"end":4362},"reference":{"lang":"de","name":"German (official)"}}'

## Linking a dub to Nuvio (no typing)

Dave never enters an id. dubd finds the job's Stremio video id itself
(`pkgs/dubbing/dubbing/resolve.py`) when the job is created, and at every
start for jobs still without one (backfill): `tt<imdb>` for a film,
`tt<imdb>:<season>:<episode>` for an episode (what Stremio/Nuvio ask the
add-on for). Sources, first hit wins:

1. Webtor's own match: the button sends the IMDb id Webtor's enrichment
   gave the torrent (film `video_id`, series `series_id`; the episode
   from the file name) and the torrent's name.
2. bitmagnet (GraphQL on som's loopback, `hyper.dubbing.bitmagnetUrl`):
   its TMDB classification of the infohash with the IMDb id, and the
   episodes the torrent holds.
3. The file/torrent name (guessit: title, year, SxxEyy) searched in
   Cinemeta (`hyper.dubbing.cinemetaUrl`, Stremio's own catalogue), exact
   title of the right type only, by year when the name has one. dubd
   reaches it through the default Mullvad tunnel.

The dashboard shows the display title ("Nathan for You S1E1") and "in
Nuvio", or "not linked to Nuvio" (the reason in the job's log); the dub
runs either way. Agents can still set an id over the API
(`POST /dub/api/jobs/<id>/video-id`, empty = resolve again).

## Stage API (what the model work must implement on vit)

`hyper.dubWorker.stageCommand` = `<cmd> <kind> <taskdir>`; `taskdir/task.json`
holds `{id, kind, job, chunk, lang, title, duration, inputs, outputs}`.
Stereo/mono 48 kHz FLAC in and out; times in seconds.

| kind | inputs | outputs |
|---|---|---|
| `separate` | `audio.flac` (whole film) | `vocals.flac`, `background.flac` (same length) |
| `transcribe` | `vocals.flac` | `script.json`: `{"segments":[{"start","end","speaker","text"}…]}` |
| `translate` | `script.json` | `translation.json`: same segments, `text` translated (extra keys kept) |
| `voice` | `vocals.flac` (chunk), `lines.json` `{chunk,start,end,duration,lang,lines:[segments relative to the chunk]}` | `voice.flac`: the dubbed dialogue of the chunk, same length, chunk-relative |

Optional for every kind: `result.json` `{pipeline, recipe}` (short tokens;
shown per chunk on the dashboard). `task.json` also carries `generation`
and `reset` (re-dub, "Re-dub" above).

Stdout `progress <0..1> [message]` lines show on the dashboard. Exit 0:
done; 75: give the task back (no attempt spent); other: failed (3
attempts). Diarization/cast bank belong in `transcribe` (speaker ids) or
its own state under `$XDG_CACHE_HOME` keyed by job; the voice stage may
keep per-job reference voices there. Extra env: `hyper.dubWorker.environment`.
A real stage replaces the default `dub-stub-stage` (pitch-shifted
original), e.g. `hyper.dubWorker.stageCommand = "${pkg}/bin/dub-stage"`.

## The models (`pkgs/dub-stages`)

Recipe H of the A/B on vit (Memento scene, Thai CER 8.9 %, speaker
similarity at the actor's own level, slot fit 0.92; German CER 4 %):

| kind | what |
|---|---|
| `separate` | BandIt v2 (DnR v3 English checkpoint, Zenodo): vocals = speech stem, background = mix − speech; 60 s blocks cached |
| `transcribe` | Nemotron-3 diarization per 5 min window → utterances → Qwen3-ASR-1.7B + Qwen3-ForcedAligner (split at pauses ≥ 0.7 s) → WavLM-ECAPA embedding per line, whole-film agglomerative clustering → LLM cast step (clusters → characters + gender; merges an actor split into calm/shouting clusters) |
| `translate` | Claude Sonnet (OpenRouter) in batches of 120 lines with 15 lines of context, a syllable budget per line (Thai 4.5 syl/s via PyThaiNLP, German 5), cast/gender/register, one refit pass per batch |
| `voice` | recipe S for German (default, "Accent" and "Accent shift" below): per line 3 Confucius4-TTS takes, the voice from the character's English anchor, the delivery (energy, emotion, shouting) from the line's own clip with its condition shifted toward native German; other languages recipe A: 3 OmniVoice takes (duration-targeted) + 3 VoxCPM2 takes (+ SiangTTS Thai LoRA for Thai), the character's voice anchor as reference; each take trimmed, fitted with rubberband (tempo 0.8–1.25), back-transcribed with Qwen3-ASR and scored for similarity; pick: error-rate bucket (15 %) > fits (≤ 1.3×) > (A: not accented by language ID) > similarity; up to 2 LLM shortening rounds for lines still > 1.25× their slot; loudness matched to the original line. No voice conversion (it hurt Thai). |

### Accent (recipe N, German default Dec 2026, replaced by S)

Dave heard job 7 (Batman reference scene, recipe A) still speak German
with a strong English accent. Causes, measured on that scene
(`$TMPDIR/dub-cause-report.md` of the run, judge below):

1. **The voice models continue English audio.** VoxCPM2's "ultimate
   cloning" (`vox_mode=cont`) and every in-context mode (Qwen3-TTS ICL,
   OmniVoice's prompt) carry the reference recording's pronunciation into
   the German line; OmniVoice's `language=` only adds a language token, and
   VoxCPM2 has none. Same German lines, English reference: phone error
   against canonical German 0.32 (VoxCPM2 cont) / 0.21 (OmniVoice), native
   German reference 0.13–0.16.
2. **Recipe A's German anchor is itself English-accented.** It is made by
   exactly those models from the English anchor, then copied into every
   line of the character. Job 7's anchor of the voice the cast step named
   "Bullock" (Gordon's voice in this scene) carried English r and -er;
   all 6 accent-flagged lines of 58 (accent judge of `tools/dub-bench`) were that
   character, voiced by VoxCPM2.
3. **The accent check was blind.** A picked anchors and takes by Qwen3-ASR
   language ID P(English), which is ~0 for every German take including the
   accented ones (it tells the language, not the nativeness). The overnight
   "accent 0 flags" used the same kind of metric.
4. Separation bleed (English left in the background) is not a cause:
   Whisper hears 4 % of the English words in the background stem.

N's fix: **Confucius4-TTS** (netease-youdao, Apache-2.0, 14 languages incl.
German; `dub_stages/c4tts.py`), which clones from a speaker encoder
(CAMPPlus style vector + reference mel) and a semantic prompt (w2v-BERT
features) and never continues the reference speech (its text-to-token
stage takes only semantic features as a prompt; the mel stage uses the
anchor's mel for timbre only). Split conditioning:
the **voice** from the character's English anchor (`anchors/<n>.wav`, no
two-step anchor), the **delivery** from the line's own clip (lines under
1 s: the extended clip of recipe H), so a shouted line is generated
shouted. Model comparison on 20 lines of 4 characters, 2 seeds each
(EN-leak = a judge trained on the same lines continued from English vs from
native German speech in the same German actor's voice, leave-one-character-
out AUC 0.99; arousal r = Spearman of the take's arousal (audeering
wav2vec2 MSP-dim) with the original line's; official German dub 0.02 / 0.59):

| variant | EN-leak | phone err. | CER | like the actor | arousal r |
|---|---|---|---|---|---|
| A in production (VoxCPM2 / OmniVoice from the German anchor) | 0.61 / 0.53 | 0.14 / 0.13 | 0.06 / 0.04 | 0.52 / 0.51 | 0.57 / 0.63 |
| VoxCPM2 continuing English (H) | 0.47 | 0.32 | 0.14 | 0.60 | 0.66 |
| VoxCPM2 reference-only, English anchor | 0.26 | 0.16 | 0.08 | 0.45 | 0.62 |
| Qwen3-TTS 1.7B x-vector only (language=German) | 0.75–0.84 | 0.13 | 0.05 | 0.40 | 0.84 |
| Confucius4, English anchor | 0.17 | 0.12 | 0.06 | 0.55 | 0.49 |
| **Confucius4 split (N)** | **0.19** | **0.12** | 0.07 | 0.52 | **0.82** |

Rejected: Qwen3-TTS (accented by the judge even from a native voice; needs
transformers 4.57), IndexTTS2 (no German), Higgs/Fish/F5-German (in-context
continuation, licences), forcing Confucius4's length to the slot (CER 0.15).
Not tried: ZONOS3-Mini embedding mode, CosyVoice 3 cross-lingual mode, the
LAION MOSS voice-acting fine-tune (instruction-controlled emotion).

Confucius4 has no duration target; its second stage (semantic tokens to
mel) is compressed toward the line's slot, at most to 0.75 of its natural
length (takes 1.19x -> 1.0x the slot, accent/CER/arousal unchanged; forcing
the slot outright doubled CER), then the rubberband fit (<= 1.25x) and the
LLM shortening rounds as for the other models. Weights (pinned in
`models.py`): Confucius4-TTS 3.1 GB, w2v-BERT 2.0 (model.safetensors
2.3 GB), BigVGAN v2 22 kHz (generator 0.45 GB), CAMPPlus 27 MB; peak 6.2 GB
on the card. Confucius4's own text normaliser
spells digits in English for every language but Chinese/Japanese:
`c4tts.normalize` spells them in the target language (num2words), and the
German translation prompt asks for numbers as words. The translation now
refuses letters of another script (job 7's line 11 was the Cantonese curse the ASR wrote as
"丢你！", copied by the LLM): one retry naming the problem, then the
foreign letters are dropped (`plan.foreign_letters`).

`DUB_VOICE_RECIPE=A` or `H` selects the older recipes; a job keeps the
recipe it started with. To re-voice an existing job with the current
default, use **Re-dub** on the dashboard ("Re-dub" below); deleting only
its pin (`voice-recipe-de.json`) by hand gives a mixed film, because chunks
already voiced keep their old takes.

### Accent shift (recipe S, German default since Dec 2026)

Dave still heard Jim Gordon English-accented in recipe N2 (Batman reference
scene), while the old audit flagged 2 of 58 lines. Measured
(`$TMPDIR/gordon-accent-report.md` of that work): Gordon's judge median 0.50
against the official actor's 0.36 on the same lines; every other character
sat below its official actor. Ablation on 27 lines (11 Gordon), 2-4 seeds,
changing one Confucius4 input at a time:

| Confucius4 input changed | Gordon | all | arousal r | like the actor (ECAPA) |
|---|---|---|---|---|
| none (N2) | 0.48 | 0.41 | 0.70 | 0.52 |
| voice (style vector + reference mel) from the official German actor | 0.49 | 0.36 | 0.56 | 0.23 |
| delivery prompt from the official German line | 0.38 | 0.38 | 0.55 | 0.39 |
| delivery prompt = line's English clip, condition shifted (S) | 0.37 | 0.36 | 0.70 | 0.50 |
| official German dub | 0.36 | 0.42 | 0.58 | – |

So the accent rides on the **delivery prompt**, not the voice: the line's
own English clip (w2v-BERT layer 17, phonetic features) is pooled by the
text-to-token model's speaker encoder into its condition vector, and that
vector carries English pronunciation habits next to energy and emotion.
The language tag (`German:` in the text prompt) is one token against that
vector; Gordon's fast, clipped English lines pull hardest. A German prompt
fixes it but loses the line's delivery and part of the voice. Recipe S keeps
the English prompt and adds a fixed vector to its condition (then rescales
it to its original norm, as activation steering does, arXiv 2603.05977):
mean condition of native German speech (Common Voice German, 160 clips,
CC0) minus mean condition of English film dialogue (Batman + Dexter, 114
lines), `dub_stages/accent_shift_de.npy` (1280 floats). The direction is
stable (two Common Voice halves cos 0.99; via Batman vs via Dexter English
0.80). Alpha 1: accent at the official level, delivery kept,
intelligibility better (German WER 0.10 vs 0.16), likeness −0.03 ECAPA;
alpha 2 costs likeness (0.37). Dexter ch. 8 (42 lines, no official dub):
judge median 0.61 → 0.47, arousal r 0.72 → 0.80, WER 0.29 → 0.16. One take
set per line as before: no extra takes, no judge in the loop.

Tried and rejected (same 27 lines): Chatterbox multilingual
(`cfg_weight` 0, the model card's anti-accent setting: Gordon 0.58,
Batman 0.98), native carrier + Chatterbox VC (S3Gen) back to the actor's
timbre (VC re-adds accent: 0.38 → 0.48, WER 0.21), the delivery prompt
from the whole English anchor (accent fixed, arousal r 0.44). Not tried:
Seed-VC (its repository needs credentials from vit), RVC (per-voice
training), dual-reference guidance (no code).

### Voice consistency (recipe A, default for non-German targets)

Dave heard three faults in recipe H (each line cloned from its own English
clip, the best of six takes per line): a character's accent jumping from
line to line (plain German / English accent), the tone jumping as if
another person spoke, and lines missing. Causes and fixes, all in
`pkgs/dub-stages` (`stage.py` `RECIPES`, `anchors.py`, `plan.py`):

| knob (`DUB_VOICE_<KNOB>`) | A | H | N | why |
|---|---|---|---|---|
| `REF` | `anchor2` | `line` | `anchor` | H's reference changed every line and carried that line's English prosody. A: one anchor per character (8–15 s of its cleanest, neutral-loudness lines near its voice centroid, built in `transcribe` from the whole film, `<job cache>/anchors/`; jobs transcribed earlier build it from the first chunk with ≥ 3 s of the character), then spoken once as a neutral target-language sentence (`plan.ANCHOR_TEXT`), and the take with the least English accent becomes the reference of all later lines (`anchor` = the English anchor itself) |
| `ACCENT` | 1 | 0 | 0 | QA adds P(source language) per take from Qwen3-ASR's own language header (no extra model); an accented take loses inside its error bucket |
| `PER_CHAR` | 1 | 0 | 0 | the winning model alternated between OmniVoice and VoxCPM2 line by line (two different voices); A compares both on a character's first ≥ 4 lines (summed over chunks, `voice-model-scores-<lang>.json`) and uses the better one from then on (`<job cache>/voice-models-<lang>.json`), falling back to the other only for a line it can't say |
| `RETRY` | 1 | 0 | 1 | a line without an intelligible take gets one more round with new seeds |
| `MIN_DUR` | 1 | 0 | 0 | OmniVoice was asked for 0.2–0.4 s for "Hey."/"Hallo." and produced nothing usable: the line went silent |
| `GAIN_FLOOR_DB` | 10 | 0 | 10 | the loudness match copied lines the separation left weak in the vocals stem, burying the dub under the background; floor = 10 dB under the character's median line in the chunk |
| `TIMBRE` | 1 | 0 | 0 | VoxCPM2 continues the target-language anchor (accent) but takes the English anchor as its isolated voice reference: closer to the actor, steadier |
| `VOX_MODE` | `cont` | `cont` | `cont` | `ref` = VoxCPM2 reference-only cloning (no continuation of the reference audio) |
| `MODELS` | `omni,vox` | `omni,vox` | `conf` | `conf` = Confucius4-TTS ("Accent") |
| `PROMPT` | | | `line` | Confucius4's delivery prompt: the line's own clip (lines under 1 s: H's extended clip) |
| `SHIFT` | 0 | 0 | 0 | recipe S = N with `SHIFT=1`: Confucius4's text-to-token condition moved from English toward native German speech (`dub_stages/accent_shift.py`, "Accent shift (recipe S)" above) |
| `FIT` | | | 0.75 | Confucius4's S2A compression floor (`c4tts.C4.MIN_RATE`; S: 0.75) |

`DUB_VOICE_RECIPE=S|N|A|H` picks a recipe (default: S for German, A for
other languages; S/N for a language Confucius4 lacks falls back to the
default), any knob overrides it (the bench's variants). A job's recipe is pinned at its first voice chunk
(`voice-recipe-<lang>.json`): a job with chunks voiced before recipes
existed finishes as H, so voices don't change mid-film; a chunk resumes
with its own recipe (`state.json`). Each voiced chunk keeps `picks.json`
(per line: model, reference, CER, similarity, P(source), gain), which
survives the deletion of the takes.

### Measuring accent (dub-bench accent judge)

Language ID (the `ACCENT` knob's P(source) from Qwen3-ASR, and the bench's
earlier VoxLingua/Whisper score) answers "which language is this", not
"does this German sound native": German words said with English sounds
are still German to it (job 7 scored 0.000-0.002 on lines Dave hears as
plainly English-accented). The bench's accent judge
(`tools/dub-bench/dub_bench/accent.py`, README there) scores pronunciation
of the line's known text instead: forced alignment on an IPA phoneme
recogniser, the German phones an English speaker replaces (r, ich/ach,
umlauts, long vowels, -er, a, l, st/sp) against their English substitutes,
goodness of pronunciation; a logistic trained on Common Voice German
speakers who mark an American/British/Canadian accent vs native speakers,
checked on an unseen learner corpus (LeaP). Its import path and cost for
take selection are in that README ("Pipeline API").

Two Python environments over nixpkgs (torch-bin = the official CUDA 13.2
wheel with sm_120): "front" (transformers 5.27.1, orchestrator, separation,
ASR, QA) and "tts" (5.22.2, OmniVoice + VoxCPM2 + Confucius4-TTS); each
GPU step is a child process, one model on the card at a time. Weights:
pinned revisions (`dub_stages/models.py`) in
`/var/lib/dub-worker/cache/huggingface`, downloaded on first use (16 GB,
plus 5.7 GB for recipe N: Confucius4 3.1 GB, w2v-BERT 2.0 2.3 GB, BigVGAN
0.45 GB, CAMPPlus 27 MB). Per-job work (takes, scores, blocks)
lives in `/var/lib/dub-worker/cache/dub-stages/job-<id>` (the task dir is
wiped per task), so a SIGTERM (GPU yield) exits 75 and the next lease
resumes; job caches idle 7 days are pruned. The worker unit then reaches
the internet (OpenRouter, Hugging Face, Zenodo) but no LAN or overlay
besides dubd; the OpenRouter key is the shared `openrouter-api-key` var,
passed as a systemd credential.

Source audio must be English (ASR, aligner and the BandIt checkpoint are
English). A step that runs out of GPU memory yields (another GPU user);
three times in a row it fails instead. Cost/time: ~28 min per 5.5 min of
film in the A/B (≈ 8–10 h per film); the packaged smoke on vit took 4 min
for the voice stage of a 60 s chunk (21 lines, 3 shortening rounds, peak
6.7 GB).

## Security

- Dashboard/API/HLS only through pocket-id (lan-front gate); dubd listens
  on a unix socket only nginx's group may open. State changes need the
  `X-Dub-Request` header, cross-site requests are refused by the Fetch
  Metadata gate.
- Add-on: ungated path with a uuid token (`dubbing-addon`), GET only,
  rate-limited, dot segments/encoded slashes refused by nginx and dubd.
- som↔vit: TCP 3370 on som's yggdrasil address, firewall and
  `IPAddressAllow` vit's yggdrasil address only, bearer token from the
  shared generator `dubbing-worker`. Inputs/outputs are fixed names per
  task kind; uploads size-capped and refused when the disk is short.
- ffmpeg: argv only, sources as `file:<abs path>` with
  `-protocol_whitelist file` and a container-only `-format_whitelist`.
- Storage: `zroot/root/nobackup/dubbing` with a 150G quota; a download
  waits for `minFree` (20G).

## GPU politeness (vit)

Before each lease and every 5 s during a stage the worker yields when a
foreign NVIDIA process exists (captchakraken/OCR llama-server, an agent's
job), a `yieldUnits` unit is active, or `yieldUrl` (llama-swap `/running`)
lists a model: the stage gets SIGTERM, the task goes back unspent; the
worker waits `DUB_PAUSE_SECONDS` between tasks. The stage should load
models per task (or unload on SIGTERM) so the card is free between chunks.

## Cut-over

1. `clan vars generate som` and `clan vars generate vit` (new: shared
   `dubbing-worker`, som's `dubbing-addon`).
2. Deploy som (dubd, dataset, nginx `/dub/`, Webtor templates) and vit
   (dub-worker with the stub stage).
3. Check: `/dub/` loads after login; the file card shows "Dub (AI)";
   the dashboard shows "GPU worker online".

## Open

- NuvioTV's ExoPlayer with an EVENT playlist and fMP4 audio is unverified
  on the device; the add-on serves the dub-only rendition to keep it simple.
- Songs left undubbed: model-side.
- The issue detector that reproduces the listener's markers (next step of
  the listening-test plan above).
