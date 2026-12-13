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
   AAC fMP4 segments with film timestamps (`-output_ts_offset`), appended
   to the dub track. Intermediates are deleted when the job is done.

Playback while dubbing: `hls/<job>/master.m3u8` (video + `EXT-X-MEDIA
TYPE=AUDIO` "<Lang> (AI dub)" default and "Original"). All three media
playlists are EVENT playlists cut at the dubbed position and get
`#EXT-X-ENDLIST` when the job is done. "Sample" = the newest finished chunk
(`hls/<job>/sample/<chunk>.m3u8`). Nuvio/Stremio: add-on
`/dub/addon/<token>/manifest.json`, a stream "Thai dub (AI) – 37% done"
per job with an IMDb id (from Webtor's metadata or typed on `/dub/new`),
pointing at a dub-only master (video + dub audio, one rendition).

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

Stdout `progress <0..1> [message]` lines show on the dashboard. Exit 0:
done; 75: give the task back (no attempt spent); other: failed (3
attempts). Diarization/cast bank belong in `transcribe` (speaker ids) or
its own state under `$XDG_CACHE_HOME` keyed by job; the voice stage may
keep per-job reference voices there. Extra env: `hyper.dubWorker.environment`.
A real stage replaces the default `dub-stub-stage` (pitch-shifted
original), e.g. `hyper.dubWorker.stageCommand = "${pkg}/bin/dub-stage"`.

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

- Real models (the A/B agent's choice) as the stage program.
- NuvioTV's ExoPlayer with an EVENT playlist and fMP4 audio is unverified
  on the device; the add-on serves the dub-only rendition to keep it simple.
- Songs left undubbed, accent leakage: model-side.
