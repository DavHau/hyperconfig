"""`dub-bench run`: the real stage program on a section, outside dubd.

Does what dubd and dub-worker do for one job (docs/ai-dubbing.md): the
section's English audio -> `separate` -> `transcribe` -> `translate` ->
plan (dubd's own media.plan_chunks with its defaults) -> `voice` per
chunk -> mix with the background as dubd mixes (ffmpeg amix). Every kind
runs the stage program itself (`dub-stage <kind> <taskdir>`, the store
path given by --stage, default the build this tool was packaged with), in
a task dir per kind, with the job cache under <out>/cache: so a variant
built from another pkgs/dub-stages, or env switches of the stage
(--env K=V), are A/B-ed with the same command.

One difference to production, bench-side only: the voice stage deletes
its takes/ and refs/ after a chunk; here those deletions are skipped
(./keep/sitecustomize.py on PYTHONPATH patches shutil.rmtree in the stage
processes), so lines.json can name per line the winning take (model,
scores, tempo), every scored take and the reference clip. The winner is
the stage's own record (voice/chunk-N/picks.json) when it writes one,
else recomputed with the stage's plan.pick over the same files (the
stage's choice up to exact ties of its sort key).

Each GPU kind holds the GPU lock (flock on --gpu-lock, shared with other
benches on vit). With a de.flac in the section, the official dub is
separated too (`separate`), for the audit's reference track."""
import fcntl
import json
import os
import shutil
import subprocess
import sys
import time

KEEP = os.path.join(os.path.dirname(os.path.abspath(__file__)), "keep")
FFMPEG = os.environ.get("DUB_FFMPEG", "ffmpeg")
JOB_ID = 990001  # the job id the stage caches under (<out>/cache/dub-stages/job-<id>)


def log(*a):
    print(*a, file=sys.stderr, flush=True)


def jload(p, default=None):
    try:
        with open(p) as f:
            return json.load(f)
    except FileNotFoundError:
        return default


def jsave(p, obj):
    tmp = p + ".part"
    with open(tmp, "w") as f:
        json.dump(obj, f, ensure_ascii=False, indent=1)
    os.replace(tmp, p)


def ff(*args, timeout=3600):
    subprocess.run([FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", *args], check=True,
                   timeout=timeout)


def probe_duration(path):
    import soundfile as sf
    return sf.info(path).duration


class GpuLock:
    """flock(2) on a file, same lock as `flock <file> <cmd>`."""

    def __init__(self, path):
        self.path, self.fd = path, None

    def __enter__(self):
        if self.path:
            os.makedirs(os.path.dirname(self.path), exist_ok=True)
            self.fd = os.open(self.path, os.O_RDWR | os.O_CREAT, 0o666)
            t0 = time.time()
            fcntl.flock(self.fd, fcntl.LOCK_EX)
            if time.time() - t0 > 1:
                log(f"gpu lock: waited {time.time() - t0:.0f}s")
        return self

    def __exit__(self, *a):
        if self.fd is not None:
            fcntl.flock(self.fd, fcntl.LOCK_UN)
            os.close(self.fd)
            self.fd = None


def stage_env(out, extra, hf_hub):
    """The stage's environment: the worker's (dub-worker unit) with the
    job cache and HF cache under the run dir; models offline from the
    worker's hub (symlinked, read-only use)."""
    env = dict(os.environ)
    hf = os.path.join(out, "hf")
    os.makedirs(os.path.join(hf, "hub"), exist_ok=True)
    if hf_hub and os.path.isdir(hf_hub):
        for n in os.listdir(hf_hub):
            if n.startswith("models--"):
                dst = os.path.join(hf, "hub", n)
                if not os.path.lexists(dst):
                    os.symlink(os.path.join(hf_hub, n), dst)
        # the BandIt checkpoint lives next to the hub ($HF_HOME/dub-models, dub_stages.models)
        dm_src = os.path.join(os.path.dirname(os.path.abspath(hf_hub)), "dub-models")
        dm = os.path.join(hf, "dub-models")
        if os.path.isdir(dm_src):
            os.makedirs(dm, exist_ok=True)
            for n in os.listdir(dm_src):
                if not n.endswith(".part") and not os.path.lexists(os.path.join(dm, n)):
                    os.symlink(os.path.join(dm_src, n), os.path.join(dm, n))
        env["HF_HUB_OFFLINE"] = "1"
    xdg = os.path.join(out, "cache")
    env.update(HF_HOME=hf, HF_HUB_DISABLE_TELEMETRY="1", XDG_CACHE_HOME=xdg, TORCH_HOME=os.path.join(xdg, "torch"),
               TRITON_CACHE_DIR=os.path.join(xdg, "triton"), PYTHAINLP_DATA=os.path.join(xdg, "pythainlp"),
               DUB_STAGES_KEEP_DAYS="3650")
    # only the keep shim: the stage wrapper puts its own lib in front
    env["PYTHONPATH"] = KEEP
    key = "/run/secrets/shared/openrouter-api-key/apikey"
    if not env.get("DUB_OPENROUTER_KEY_FILE") and os.path.exists(key):
        env["DUB_OPENROUTER_KEY_FILE"] = key
    env.update(extra)
    return env


def run_kind(stage, kind, task, files, out, env, lock, outputs):
    """One stage task in <out>/tasks/<name>: inputs copied in, the stage
    run (under the GPU lock), outputs moved to <out>. Skipped when every
    output exists (resume)."""
    name = task.get("name") or kind
    if all(os.path.exists(os.path.join(out, o)) for o in outputs.values()):
        return
    d = os.path.join(out, "tasks", name)
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d)
    for dst, src in files.items():
        shutil.copyfile(src, os.path.join(d, dst))
    t = dict(id=0, kind=kind, job=task.get("job", JOB_ID), chunk=task.get("chunk"), lang=task["lang"], title=task.get("title", ""),
             duration=task.get("duration"), inputs=list(files), outputs=list(outputs))
    jsave(os.path.join(d, "task.json"), t)
    t0 = time.time()
    logf = os.path.join(out, "logs", f"{name}.log")
    os.makedirs(os.path.dirname(logf), exist_ok=True)
    with GpuLock(lock), open(logf, "a") as lf:
        log(f"[{time.strftime('%H:%M:%S')}] {name}: dub-stage {kind}")
        p = subprocess.Popen([stage, kind, d], env=env, stdout=subprocess.PIPE, stderr=lf, text=True)
        last = ""
        for line in p.stdout:
            lf.write(line)
            if line.startswith("progress") and line[:14] != last[:14]:
                last = line
        rc = p.wait()
    if rc != 0:
        raise RuntimeError(f"{name}: dub-stage {kind} exited {rc} (log {logf})")
    for src, dst in outputs.items():
        os.replace(os.path.join(d, src), os.path.join(out, dst))
    log(f"[{time.strftime('%H:%M:%S')}] {name}: done in {time.time() - t0:.0f}s")
    shutil.rmtree(d, ignore_errors=True)


def slice_audio(src, start, end, dst, channels=2):
    # as dubd.slice
    ff("-ss", f"{start:.3f}", "-t", f"{end - start:.3f}", "-i", "file:" + src, "-ac", str(channels), "-ar", "48000",
       "-c:a", "flac", dst)


def plan(segs, duration, chunk_s, first_s):
    """dubd's plan step with dubd's parameters (dubbing.media)."""
    from dubbing import media
    return media.plan_chunks(duration, segs, target=chunk_s, first_target=first_s, lo=chunk_s * 2 / 3, hi=chunk_s * 2,
                             first_lo=first_s / 2), media


def stage_plan(stage):
    """The stage's own dub_stages.plan (a variant may pick differently):
    <store>/bin/dub-stage -> <store>/lib/dub-stages, else ours."""
    import importlib.util
    lib = os.path.join(os.path.dirname(os.path.dirname(os.path.realpath(stage or ""))), "lib", "dub-stages")
    f = os.path.join(lib, "dub_stages", "plan.py")
    if os.path.exists(f):
        spec = importlib.util.spec_from_file_location("dub_bench_stage_plan", f)
        m = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(m)
        return m
    from dub_stages import plan
    return plan


def provenance(out, chunks, segs, lang, stage=None):
    """lines.json: per script line its chunk, final text and the voice
    stage's choice, from the kept per-chunk artifacts."""
    P = stage_plan(stage)
    cache = os.path.join(out, "cache", "dub-stages", f"job-{JOB_ID}")
    lines = []
    for ci, (cs, ce) in enumerate(chunks):
        vc = os.path.join(cache, "voice", f"chunk-{ci:05d}")
        tk = os.path.join(vc, "takes")
        state = jload(os.path.join(vc, "state.json"), {}) or {}
        L = [s for s in segs if cs <= float(s["start"]) < ce]
        rel = [dict(s, start=round(float(s["start"]) - cs, 3), end=round(float(s["end"]) - cs, 3)) for s in L]
        voiced = [dict(l, id=str(i)) for i, l in enumerate(rel)
                  if str(l.get("text", "")).strip() and float(l["end"]) > float(l["start"])]
        files = os.listdir(tk) if os.path.isdir(tk) else []
        # a stage that records its own choice (dub-fix's recipe A) wins over re-picking
        picks = jload(os.path.join(vc, "picks.json"))
        for i, s in enumerate(L):
            lid = str(i)
            row = dict(id=f"{ci}.{i}", seg=s.get("id"), chunk=ci, start=float(s["start"]), end=float(s["end"]),
                       speaker=s.get("speaker"), cluster=s.get("cluster"), gender=s.get("gender"),
                       source=s.get("source", ""), text=s.get("text", ""),
                       final_text=(state.get("text") or {}).get(lid), shorten_rounds=state.get("round"))
            v = next((x for x in voiced if x["id"] == lid), None)
            row["voiced"] = v is not None
            if v is not None and files:
                scored = []
                for f in sorted(files):
                    if f.startswith(lid + "-") and f.endswith(".json"):
                        r = jload(os.path.join(tk, f))
                        if r:
                            model = f[:-5].rsplit("-", 1)[-1]
                            scored.append(dict(r, take=os.path.join(tk, f[:-5] + ".wav"),
                                               fit=os.path.join(tk, f[:-5] + ".fit.wav"), model=model))
                ok = [t for t in scored if t.get("cer") is not None]
                b = P.pick(ok, v["end"] - v["start"])
                row["winner_source"] = "plan.pick over the kept takes"
                if isinstance(picks, dict) and isinstance(picks.get(lid), dict):
                    b = dict(picks[lid])
                    b.setdefault("model", b.get("backend") or b.get("name", "").rsplit("-", 1)[-1])
                    row["winner_source"] = "the stage's picks.json"
                elif isinstance(picks, dict) and lid in picks and picks[lid] is None:
                    b = None
                    row["winner_source"] = "the stage's picks.json"
                row["winner_known"] = True
                row["n_takes"], row["n_scored"] = len(scored), len(ok)
                row["takes"] = [{k: t.get(k) for k in ("model", "cer", "sim", "raw_s", "fit_s", "tempo", "text", "hyp")}
                                for t in scored]
                row["winner"] = None if b is None else {k: b.get(k) for k in
                                                         ("model", "cer", "sim", "raw_s", "fit_s", "tempo", "text",
                                                          "hyp", "take", "fit", "ref", "sim_anchor", "p_src", "gain")
                                                         if b.get(k) is not None}
                if row["final_text"] is None and b is not None:
                    row["final_text"] = b.get("text")
                refs = P.ref_lines(v, voiced)
                row["ref"] = dict(path=os.path.join(vc, "refs", f"{lid}.wav"),
                                  lines=[f"{ci}.{r['id']}" for r in refs],
                                  seconds=round(sum(r["end"] - r["start"] for r in refs), 2),
                                  text=" ".join(r.get("source", "") for r in refs).strip())
            lines.append(row)
    return lines


def run(section, out, variant="today", stage=None, extra_env=None, lock=None, hf_hub=None, lang=None,
        chunk_s=180.0, first_s=60.0, title=None, only_reference=False):
    out = os.path.abspath(out)
    os.makedirs(out, exist_ok=True)
    sec = jload(os.path.join(section, "section.json"), {}) or {}
    lang = lang or sec.get("lang") or "de"
    title = title or sec.get("title") or os.path.basename(os.path.abspath(section))
    stage = stage or os.environ.get("DUB_BENCH_STAGE") or "dub-stage"
    env = stage_env(out, dict(extra_env or {}), hf_hub)
    meta = jload(os.path.join(out, "run.json"), {}) or {}
    meta.update(section=os.path.abspath(section), variant=variant, stage=stage, env=dict(extra_env or {}), lang=lang,
                title=title, section_start=float(sec.get("start") or 0.0), job=JOB_ID)
    jsave(os.path.join(out, "run.json"), meta)
    en = os.path.join(section, "en.flac")
    audio = os.path.join(out, "audio.flac")
    if not os.path.exists(audio):
        ff("-i", "file:" + os.path.abspath(en), "-ac", "2", "-ar", "48000", "-c:a", "flac", audio)
    dur = probe_duration(audio)
    meta["duration"] = round(dur, 3)
    for f in ("video.mp4", "section.json"):
        if os.path.exists(os.path.join(section, f)) and not os.path.lexists(os.path.join(out, f)):
            os.symlink(os.path.abspath(os.path.join(section, f)), os.path.join(out, f))
    base = dict(lang=lang, title=title, duration=dur)
    de = os.path.join(section, "de.flac")
    if os.path.exists(de):
        ref = os.path.join(out, "ref.flac")
        if not os.path.exists(ref):
            ff("-i", "file:" + os.path.abspath(de), "-ac", "2", "-ar", "48000", "-c:a", "flac", ref)
        run_kind(stage, "separate", dict(base, name="separate-ref", job=JOB_ID + 1), {"audio.flac": ref}, out, env, lock,
                 {"vocals.flac": "ref-vocals.flac", "background.flac": "ref-background.flac"})
    if only_reference:
        return out
    run_kind(stage, "separate", dict(base), {"audio.flac": audio}, out, env, lock,
             {"vocals.flac": "vocals.flac", "background.flac": "background.flac"})
    run_kind(stage, "transcribe", dict(base), {"vocals.flac": os.path.join(out, "vocals.flac")}, out, env, lock,
             {"script.json": "script.json"})
    run_kind(stage, "translate", dict(base), {"script.json": os.path.join(out, "script.json")}, out, env, None,
             {"translation.json": "translation.json"})
    segs = jload(os.path.join(out, "translation.json"))["segments"]
    chunks, media = plan(segs, dur, chunk_s, first_s)
    meta["chunks"] = [[round(a, 3), round(b, 3)] for a, b in chunks]
    jsave(os.path.join(out, "run.json"), meta)
    os.makedirs(os.path.join(out, "chunks"), exist_ok=True)
    mixes, voices = [], []
    for ci, (cs, ce) in enumerate(chunks):
        cd = os.path.join(out, "chunks", f"{ci:04d}")
        os.makedirs(cd, exist_ok=True)
        lines = [dict(s, start=round(float(s["start"]) - cs, 3), end=round(float(s["end"]) - cs, 3))
                 for s in media.segments_in(segs, cs, ce)]
        jsave(os.path.join(cd, "lines.json"), {"chunk": ci, "start": cs, "end": ce, "duration": round(ce - cs, 3),
                                               "lang": lang, "lines": lines})
        if not os.path.exists(os.path.join(cd, "vocals.flac")):
            slice_audio(os.path.join(out, "vocals.flac"), cs, ce, os.path.join(cd, "vocals.flac"))
        run_kind(stage, "voice", dict(base, name=f"voice-{ci:04d}", chunk=ci, duration=round(ce - cs, 3)),
                 {"vocals.flac": os.path.join(cd, "vocals.flac"), "lines.json": os.path.join(cd, "lines.json")},
                 out, env, lock, {"voice.flac": f"chunks/{ci:04d}/voice.flac"})
        bg = os.path.join(cd, "background.flac")
        if not os.path.exists(bg):
            slice_audio(os.path.join(out, "background.flac"), cs, ce, bg)
        mix = os.path.join(cd, "mix.wav")
        if not os.path.exists(mix):
            # as dubd.mix
            ff("-i", "file:" + bg, "-i", "file:" + os.path.join(cd, "voice.flac"), "-filter_complex",
               f"[1:a]aresample=48000,apad[v];[0:a][v]amix=inputs=2:duration=first:normalize=0,atrim=0:{ce - cs:.3f}[m]",
               "-map", "[m]", "-ac", "2", "-ar", "48000", mix)
        mixes.append(mix)
        voices.append(os.path.join(cd, "voice.flac"))
    for name, parts in (("mix.flac", mixes), ("dialogue.flac", voices)):
        lst = os.path.join(out, "chunks", f"{name}.txt")
        with open(lst, "w") as f:
            f.writelines("file '" + p.replace("'", "'\\''") + "'\n" for p in parts)
        ff("-f", "concat", "-safe", "0", "-i", lst, "-ac", "1" if name == "dialogue.flac" else "2", "-ar", "48000",
           "-c:a", "flac", os.path.join(out, name))
    cache = os.path.join(out, "cache", "dub-stages", f"job-{JOB_ID}")
    diar = jload(os.path.join(cache, "transcribe", "diar.json"))
    if diar:
        jsave(os.path.join(out, "diar.json"), [g for w in diar["windows"].values() for g in w])
    jsave(os.path.join(out, "lines.json"), provenance(out, chunks, segs, lang, shutil.which(stage) or stage))
    meta["finished"] = time.strftime("%Y-%m-%dT%H:%M:%S%z")
    jsave(os.path.join(out, "run.json"), meta)
    log(f"run done: {out}")
    return out


def adopt(out, lines_path, orig, ours, background=None, reference=None, video=None, lang="de", start=0.0,
          provenance_path=None):
    """A run dir from an existing dub (a dubd chunk, a quick-check
    variant): lines (lines.json of a voice task, or a list), the original
    vocals, our dialogue stem, optional background/reference/video. The
    audit needs no more; provenance (per line winner) when given as
    {line id: {...}}."""
    out = os.path.abspath(out)
    os.makedirs(out, exist_ok=True)
    L = jload(lines_path)
    segs = L["lines"] if isinstance(L, dict) and "lines" in L else (L["segments"] if isinstance(L, dict) else L)
    prov = jload(provenance_path, {}) if provenance_path else {}
    rows = []
    for i, s in enumerate(segs):
        lid = str(s.get("id", i)) if not isinstance(s.get("id"), int) else str(i)
        rows.append(dict(id=f"0.{i}", seg=s.get("id"), chunk=0, start=float(s["start"]), end=float(s["end"]),
                         speaker=s.get("speaker"), cluster=s.get("cluster"), source=s.get("source", ""),
                         text=s.get("text", ""), voiced=bool(str(s.get("text", "")).strip()),
                         **({"winner": prov[lid], "winner_known": True} if lid in prov else {})))
    jsave(os.path.join(out, "lines.json"), rows)

    def put(src, name, ch):
        if src:
            ff("-i", "file:" + os.path.abspath(src), "-ac", str(ch), "-ar", "48000", "-c:a", "flac",
               os.path.join(out, name))
    put(orig, "vocals.flac", 1)
    put(ours, "dialogue.flac", 1)
    put(background, "background.flac", 1)
    put(reference, "ref-vocals.flac", 1)
    if background:
        ff("-i", "file:" + os.path.join(out, "background.flac"), "-i", "file:" + os.path.join(out, "dialogue.flac"),
           "-filter_complex", "[0:a][1:a]amix=inputs=2:duration=first:normalize=0[m]", "-map", "[m]", "-ac", "2",
           "-c:a", "flac", os.path.join(out, "mix.flac"))
    if video and not os.path.lexists(os.path.join(out, "video.mp4")):
        os.symlink(os.path.abspath(video), os.path.join(out, "video.mp4"))
    dur = probe_duration(os.path.join(out, "vocals.flac"))
    jsave(os.path.join(out, "run.json"), dict(variant="adopted", lang=lang, section_start=float(start),
                                             duration=round(dur, 3), chunks=[[0.0, round(dur, 3)]],
                                             adopted=dict(lines=os.path.abspath(lines_path), ours=os.path.abspath(ours))))
    return out
