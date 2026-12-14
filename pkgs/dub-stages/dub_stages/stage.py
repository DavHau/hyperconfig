"""dub-stage: the real stage program of the AI-dubbing worker
(docs/ai-dubbing.md, Stage API): `dub-stage <kind> <taskdir>`.

Recipe (the A/B winner on vit):
  separate    BandIt v2 speech/music/sfx -> vocals = speech stem,
              background = mix - speech
  transcribe  Nemotron-3 diarization (5 min windows) -> utterances,
              Qwen3-ASR-1.7B + Qwen3-ForcedAligner (lines split at pauses),
              WavLM-ECAPA embedding per line and whole-film clustering,
              then the LLM cast step maps clusters to characters (merging
              an actor's calm/shouting clusters) with gender
  translate   Claude via OpenRouter in batches, a syllable budget per
              line, cast/gender/register, one refit pass per batch
  voice       per chunk: 3 OmniVoice takes (duration-targeted) + 3 VoxCPM2
              takes (+ the Thai LoRA for Thai) per line, the actor's own
              line as reference; each take fitted to its slot
              (rubberband) and back-transcribed: pick by error rate bucket
              > fits the slot > speaker similarity; up to two rounds of LLM
              shortening for lines that still overrun; no voice conversion
Models load in child processes, one at a time (two transformers versions:
the "front" and "tts" environments, $DUB_FRONT_PY / $DUB_TTS_PY).
Work is cached per job under $XDG_CACHE_HOME/dub-stages (the worker wipes
the task dir), so a stage stopped by SIGTERM (the worker yielding the GPU)
exits 75 and resumes there next time. Job caches untouched for
$DUB_STAGES_KEEP_DAYS (7) days are pruned."""
import json
import os
import shutil
import signal
import subprocess
import sys
import time

from . import plan

FRONT = os.environ.get("DUB_FRONT_PY", sys.executable)
TTS = os.environ.get("DUB_TTS_PY", sys.executable)
TAKES = int(os.environ.get("DUB_TAKES_PER_MODEL", "3"))
SHORTEN_ROUNDS = int(os.environ.get("DUB_SHORTEN_ROUNDS", "2"))


class Yield(BaseException):
    """SIGTERM: not an Exception, so no retry loop swallows it."""


def progress(p, msg=""):
    print(f"progress {max(0.0, min(1.0, p)):.4f} {msg}".rstrip(), flush=True)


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
        json.dump(obj, f, ensure_ascii=False)
    os.replace(tmp, p)


def cache_root():
    base = os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache")
    return os.path.join(base, "dub-stages")


def prune(root, keep_days):
    now = time.time()
    try:
        names = os.listdir(root)
    except FileNotFoundError:
        return
    for n in names:
        p = os.path.join(root, n)
        try:
            if n.startswith("job-") and now - os.stat(p).st_mtime > keep_days * 86400:
                shutil.rmtree(p, ignore_errors=True)
        except FileNotFoundError:
            pass


OOM_LIMIT = 3
CACHE = None  # the job's cache dir, set by run()


def oom_count(key, change):
    """Consecutive CUDA out-of-memory exits of one step: a step that runs
    out of memory OOM_LIMIT times in a row fails instead of yielding (the
    model itself doesn't fit, not another GPU user)."""
    p = os.path.join(CACHE, "oom.json") if CACHE else None
    if not p:
        return 0
    c = jload(p, {})
    c[key] = 0 if change is None else c.get(key, 0) + change
    jsave(p, c)
    return c[key]


def step(py, module, args, lo, hi):
    """Run a GPU step in a child; its progress mapped to [lo, hi]. Child
    exit 75 (CUDA out of memory) = yield, unless it keeps happening;
    SIGTERM to us = yield."""
    p = None
    try:
        p = subprocess.Popen([py, "-m", module, *args], stdout=subprocess.PIPE, text=True)
        for line in p.stdout:
            parts = line.split(None, 2)
            if len(parts) >= 2 and parts[0] == "progress":
                try:
                    progress(lo + (hi - lo) * float(parts[1]), parts[2].strip() if len(parts) > 2 else "")
                    continue
                except ValueError:
                    pass
            log(line.rstrip())
        rc = p.wait()
    except Yield:
        if p is not None:
            p.terminate()
            p.wait()
        raise
    key = f"{module}:{args[0] if args else ''}"
    if rc == 75:
        if oom_count(key, 1) >= OOM_LIMIT:
            oom_count(key, None)
            raise RuntimeError(f"{key}: out of GPU memory {OOM_LIMIT} times in a row")
        raise Yield()
    if rc == -signal.SIGTERM:
        raise Yield()
    oom_count(key, None)
    if rc != 0:
        raise RuntimeError(f"{module} {args[0] if args else ''} exited {rc}")


# ---- kinds ------------------------------------------------------------------

def k_separate(t, d, cache):
    step(FRONT, "dub_stages.gpu_front",
         ["separate", os.path.join(d, "audio.flac"), os.path.join(cache, "separate"),
          os.path.join(d, "vocals.flac"), os.path.join(d, "background.flac")], 0, 1)
    shutil.rmtree(os.path.join(cache, "separate"), ignore_errors=True)


def k_transcribe(t, d, cache):
    tc = os.path.join(cache, "transcribe")
    os.makedirs(tc, exist_ok=True)
    lines_p = os.path.join(tc, "lines.json")
    if not os.path.exists(lines_p):
        step(FRONT, "dub_stages.gpu_front", ["transcribe", os.path.join(d, "vocals.flac"), tc, lines_p], 0, 0.95)
    lines = jload(lines_p)["lines"]
    cast_p = os.path.join(tc, "cast.json")
    cast = jload(cast_p)
    if cast is None:
        progress(0.96, "cast: clusters -> characters")
        from . import llm
        try:
            cast = llm.cast(t.get("title") or "", lines)
            jsave(cast_p, cast)
        except RuntimeError as e:
            # not cached: the next run of this kind asks again
            log(f"cast step failed, keeping cluster labels: {e}")
            cast = {"clusters": {}, "characters": {}}
    plan.apply_cast(lines, cast["clusters"], cast["characters"])
    segs = [{"id": i, "start": round(l["start"], 3), "end": round(l["end"], 3), "speaker": l["speaker"],
             "gender": l["gender"], "cluster": l["cluster"], "text": l["text"]} for i, l in enumerate(lines)]
    jsave(os.path.join(d, "script.json"), {"segments": segs, "language": "en", "cast": cast["characters"]})
    progress(1, f"{len(segs)} lines, {len(set(s['speaker'] for s in segs))} characters")


def thai_syllables():
    from pythainlp.tokenize import syllable_tokenize
    return syllable_tokenize


def k_translate(t, d, cache):
    from . import llm
    lang = t["lang"]
    S = jload(os.path.join(d, "script.json"))
    segs = S["segments"]
    characters = S.get("cast") or {}
    th = thai_syllables() if lang == "th" else None
    syl = lambda x: plan.syllables(x, lang, th)  # noqa: E731
    tc = os.path.join(cache, f"translate-{lang}")
    os.makedirs(tc, exist_ok=True)
    sysmsg = llm.system_prompt(t.get("title"), lang, characters)
    items = [dict(id=i, speaker=s.get("speaker"), start=round(s["start"], 2), dur=round(s["end"] - s["start"], 2),
                  en=s["text"], budget=plan.budget(s["end"] - s["start"], lang)) for i, s in enumerate(segs)]
    bs = plan.batches(items)
    tr = {}
    for n, b in enumerate(bs):
        p = os.path.join(tc, f"batch-{n:04d}.json")
        got = jload(p)
        if got is None:
            context = [dict(speaker=items[i]["speaker"], en=items[i]["en"], text=tr.get(i, ""))
                       for i in range(max(0, b[0]["id"] - 15), b[0]["id"])]
            got = {str(k): v for k, v in llm.translate_batch(sysmsg, b, context, lang, syl).items()
                   if k in {it["id"] for it in b}}
            jsave(p, got)
        tr.update({int(k): v for k, v in got.items()})
        progress((n + 1) / len(bs), f"translated {sum(len(x) for x in bs[:n + 1])}/{len(items)} lines")
    out = []
    for i, s in enumerate(segs):
        text = tr.get(i, "").strip()
        out.append(dict(s, id=s.get("id", i), source=s["text"], text=text, syllables=syl(text),
                        budget=items[i]["budget"]))
    jsave(os.path.join(d, "translation.json"), {"segments": out, "language": lang, "cast": characters})


def build_refs(lines, vocals, sr, rdir):
    """Reference clip (actor's own line, extended to >= 3 s with the
    nearest lines of the same speaker in this chunk) per line."""
    import numpy as np
    from . import audio
    os.makedirs(rdir, exist_ok=True)
    out = {}
    for l in lines:
        p = os.path.join(rdir, f"{l['id']}.wav")
        chosen = plan.ref_lines(l, lines)
        txt = " ".join(c.get("source", "") for c in chosen).strip()
        if not os.path.exists(p):
            gap = np.zeros(int(0.25 * sr), np.float32)
            parts = []
            for c in chosen:
                parts += [vocals[int(max(0, c["start"] - 0.08) * sr):int((c["end"] + 0.12) * sr)], gap]
            a = np.concatenate(parts[:-1]) if parts else np.zeros(sr, np.float32)
            a = a / max(1e-4, float(np.abs(a).max())) * 0.9
            audio.write_atomic(p, a, sr)
        out[l["id"]] = (p, txt)
    return out


def k_voice(t, d, cache):
    import numpy as np
    import soundfile as sf
    from . import audio
    L = jload(os.path.join(d, "lines.json"))
    lang = L.get("lang") or t["lang"]
    vc = os.path.join(cache, "voice", f"chunk-{int(L['chunk']):05d}")
    final = os.path.join(vc, "voice.flac")
    if os.path.exists(final):
        shutil.copyfile(final, os.path.join(d, "voice.flac"))
        progress(1, "cached")
        return
    tk = os.path.join(vc, "takes")
    os.makedirs(tk, exist_ok=True)
    vocals, sr = audio.read_mono(os.path.join(d, "vocals.flac"))
    n_out = int(round(float(L["duration"]) * 48000))
    # ids: the line's index in this chunk (file names never come from input)
    lines = [dict(l, id=str(i), start=float(l["start"]), end=float(l["end"]), text=str(l["text"]))
             for i, l in enumerate(L["lines"])
             if str(l.get("text", "")).strip() and float(l["end"]) > float(l["start"])]
    state_p = os.path.join(vc, "state.json")
    state = jload(state_p) or {"text": {l["id"]: l["text"] for l in lines}, "round": 0}
    refs = build_refs(lines, vocals, sr, os.path.join(vc, "refs"))
    characters = jload(os.path.join(cache, f"cast-{lang}.json"), {})
    rounds = 1 + SHORTEN_ROUNDS
    best = {}
    while True:
        r = state["round"]
        lo, hi = r / rounds, (r + 1) / rounds
        texts = state["text"]
        omni_jobs, vox_jobs, qa_jobs = [], [], []
        for l in lines:
            txt = texts[l["id"]]
            key = plan.text_key(txt)
            ref, rtext = refs[l["id"]]
            for be, jobs in (("omni", omni_jobs), ("vox", vox_jobs)):
                for k in range(TAKES):
                    stem = os.path.join(tk, f"{l['id']}-{key}-{be}{k}")
                    jobs.append(dict(out=stem + ".wav", text=txt, ref=ref, ref_text=rtext,
                                     duration=round(l["end"] - l["start"] + 0.1, 2),
                                     seed=int(plan.text_key(f"{l['id']}/{be}/{k}"), 16) % (1 << 31)))
                    qa_jobs.append(dict(take=stem + ".wav", fit=stem + ".fit.wav", score=stem + ".json", text=txt,
                                        start=l["start"], end=l["end"]))
        span = hi - lo
        jsave(os.path.join(vc, "omni.json"), {"lang": lang, "takes": omni_jobs})
        step(TTS, "dub_stages.gpu_tts", ["omni", os.path.join(vc, "omni.json")], lo, lo + span * 0.3)
        jsave(os.path.join(vc, "vox.json"), {"lang": lang, "takes": vox_jobs})
        step(TTS, "dub_stages.gpu_tts", ["vox", os.path.join(vc, "vox.json")], lo + span * 0.3, lo + span * 0.7)
        jsave(os.path.join(vc, "qa.json"), {"lang": lang, "vocals": os.path.join(d, "vocals.flac"), "takes": qa_jobs})
        step(FRONT, "dub_stages.gpu_front", ["qa", os.path.join(vc, "qa.json")], lo + span * 0.7, hi)
        # every scored take of the line (earlier texts included)
        best, requests = {}, []
        for l in lines:
            scored = []
            for f in os.listdir(tk):
                if f.startswith(l["id"] + "-") and f.endswith(".json"):
                    s = jload(os.path.join(tk, f))
                    if s and s.get("cer") is not None:
                        scored.append(dict(s, fit=os.path.join(tk, f[:-5] + ".fit.wav")))
            b = plan.pick(scored, l["end"] - l["start"])
            best[l["id"]] = b
            if b is not None and b["text"] == texts[l["id"]]:
                q = plan.shrink_request(dict(l, source=l.get("source", "")), b, r + 1)
                if q:
                    requests.append(q)
        log(f"round {r}: {len(requests)} lines overrun their slot")
        if r + 1 >= rounds or not requests:
            break
        from . import llm
        try:
            new = llm.shorten(t.get("title"), lang, characters, requests)
        except RuntimeError as e:
            log(f"shortening failed, keeping the takes: {e}")
            break
        for k, v in new.items():
            if str(k) in texts:
                texts[str(k)] = v
        state["round"] = r + 1
        jsave(state_p, state)
    # assemble: each chosen (fitted) take at its line's start, loudness
    # matched to the actor's original line
    out = np.zeros(n_out, np.float32)
    miss = 0
    for l in lines:
        b = best.get(l["id"])
        if b is None or not os.path.exists(b["fit"]):
            miss += 1
            continue
        a, asr_ = sf.read(b["fit"], dtype="float32")
        a = audio.resample(a if a.ndim == 1 else a.mean(1), asr_, 48000)
        o = vocals[int(l["start"] * sr):int(l["end"] * sr)]
        g = min(8.0, audio.rms(o) / max(1e-5, audio.rms(a)))
        a = a * g
        f = min(len(a) // 2, int(0.01 * 48000))
        if f:
            a[:f] *= np.linspace(0, 1, f, dtype=np.float32)
            a[-f:] *= np.linspace(1, 0, f, dtype=np.float32)
        st = int(l["start"] * 48000)
        en = min(n_out, st + len(a))
        if en > st:
            out[st:en] += a[:en - st]
    if miss and (miss == len(lines) or miss > max(2, len(lines) // 5)):
        # not cached: a broken model run must not become a silent chunk
        raise RuntimeError(f"{miss}/{len(lines)} lines got no usable take")
    pk = float(np.abs(out).max()) if len(out) else 0
    if pk > 0.99:
        out *= 0.99 / pk
    stereo = np.stack([out, out], 1)
    audio.write_atomic(final, stereo, 48000, subtype="PCM_24")
    shutil.copyfile(final, os.path.join(d, "voice.flac"))
    shutil.rmtree(tk, ignore_errors=True)
    shutil.rmtree(os.path.join(vc, "refs"), ignore_errors=True)
    progress(1, f"{len(lines) - miss}/{len(lines)} lines voiced")


KINDS = {"separate": k_separate, "transcribe": k_transcribe, "translate": k_translate, "voice": k_voice}


def main():
    if len(sys.argv) != 3 or sys.argv[1] not in KINDS:
        sys.exit("usage: dub-stage <separate|transcribe|translate|voice> <taskdir>")
    kind, d = sys.argv[1], sys.argv[2]

    def on_term(*_):
        raise Yield()
    signal.signal(signal.SIGTERM, on_term)
    try:
        run(kind, d)
    except Yield:
        log("stopped (SIGTERM / GPU yield): the task goes back, work so far is cached")
        sys.exit(75)


def run(kind, d):
    t = jload(os.path.join(d, "task.json"))
    root = cache_root()
    prune(root, float(os.environ.get("DUB_STAGES_KEEP_DAYS", "7")))
    cache = os.path.join(root, f"job-{int(t['job'])}")
    os.makedirs(cache, exist_ok=True)
    global CACHE
    CACHE = cache
    os.utime(cache)
    if kind == "translate":
        # the voice stage's shortening needs the cast; keep it per job
        S = jload(os.path.join(d, "script.json")) or {}
        jsave(os.path.join(cache, f"cast-{t['lang']}.json"), S.get("cast") or {})
    KINDS[kind](t, d, cache)


if __name__ == "__main__":
    main()
