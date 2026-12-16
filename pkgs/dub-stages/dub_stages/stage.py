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
              takes (+ the Thai LoRA for Thai) per line; each take fitted
              to its slot (rubberband) and back-transcribed: pick by error
              rate bucket > fits the slot > speaker similarity; up to two
              rounds of LLM shortening for lines that still overrun; no
              voice conversion. Recipe A (default) clones every line of a
              character from one voice anchor (first spoken once in the
              target language), scores accent, keeps one model per
              character and retries lost lines; recipe H (each line from
              its own clip) stays selectable (RECIPES below)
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


def film_anchors(lines, vocals_path, tc, cache):
    """Per-character English anchors from the whole film (./anchors.py),
    preferring lines close to the character's voice centroid (the WavLM
    embeddings of the clustering; far lines are often mis-attributed)."""
    import numpy as np
    from . import anchors
    cent = None
    z = os.path.join(tc, "emb.npz")
    if os.path.exists(z):
        X = np.load(z)["X"]
        idx = [i for i, l in enumerate(lines) if l["end"] - l["start"] >= 1.0]
        if len(idx) == len(X):
            cent = anchors.centrality(lines, X, idx)
    idx = anchors.build(lines, anchors.reader(vocals_path), os.path.join(cache, "anchors"), cent, src="film")
    log(f"anchors: {len(idx)} characters, " + ", ".join(f"{k} {v['dur']}s" for k, v in list(idx.items())[:8]))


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
    try:
        film_anchors(lines, os.path.join(d, "vocals.flac"), tc, cache)
    except Exception as e:  # the voice stage builds them per chunk instead
        log(f"anchors from the film failed ({type(e).__name__}: {e}); the voice stage builds them per chunk")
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
        # a cached batch from before the script check is cleaned here too
        text = plan.strip_foreign(tr.get(i, "").strip(), lang)
        out.append(dict(s, id=s.get("id", i), source=s["text"], text=text, syllables=syl(text),
                        budget=items[i]["budget"]))
    jsave(os.path.join(d, "translation.json"), {"segments": out, "language": lang, "cast": characters})


# ---- voice ----------------------------------------------------------------------
# Recipes of the voice stage. H = the A/B winner as first shipped: every line
# cloned from its own English clip, the best of 3 OmniVoice + 3 VoxCPM2
# takes per line. A = H plus what fixed the tone jumps and the missing lines
# Dave heard (docs/ai-dubbing.md, "Voice consistency"). N (the default for
# German; other languages keep A until measured) = what
# fixed the English accent A still had ("Accent"): Confucius4-TTS, which
# clones from a speaker encoder and never continues the reference audio,
# the voice from the character's English anchor and the delivery (energy,
# emotion, shouting) from the line's own clip:
#   ref      anchor2: one reference per character for all its lines, the
#            English anchor first spoken once in the target language and
#            that take used from then on; anchor = the English anchor
#            itself; line = recipe H's own clip
#   models   which TTS models make takes (omni, vox, conf)
#   vox_mode VoxCPM2 conditioning: "cont" continues the reference audio
#   timbre   VoxCPM2 continues the target-language anchor but takes the
#            English anchor as its isolated voice reference
#   accent   take scoring adds P(source language) (Qwen3-ASR language id;
#            blind to an accent, kept for A only)
#   per_char one TTS model per character, chosen on its first lines
#   retry    one more round of takes for lines without an intelligible take
#   gain_floor_db  loudness floor under the character's median (0 = off)
#   min_dur  OmniVoice is never asked for less than the text needs
#   prompt   line: Confucius4's prosody prompt is the line's own clip
#   shift    Confucius4: the T2S condition moved by this many times the
#            accent shift (./accent_shift.py: native German minus English
#            film speech), so the line's English clip gives its delivery but
#            not its English pronunciation (0 = off)
#   fit      Confucius4's S2A compression floor (c4tts.C4.MIN_RATE)
# DUB_VOICE_RECIPE picks a recipe, DUB_VOICE_<KNOB> overrides one knob (the
# bench's variants). A chunk keeps the recipe it was started with (its
# state.json), so a job that was half done continues coherently.
RECIPES = {
    "H": dict(ref="line", models="omni,vox", vox_mode="cont", accent=0, per_char=0, retry=0, gain_floor_db=0,
              min_dur=0, timbre=0, prompt="", shift=0.0, fit=0.75),
    "A": dict(ref="anchor2", models="omni,vox", vox_mode="cont", accent=1, per_char=1, retry=1, gain_floor_db=10,
              min_dur=1, timbre=1, prompt="", shift=0.0, fit=0.75),
    "N": dict(ref="anchor", models="conf", vox_mode="cont", accent=0, per_char=0, retry=1, gain_floor_db=10,
              min_dur=0, timbre=0, prompt="line", shift=0.0, fit=0.75),
    # S = N with the accent shift on the line's prompt ("Accent", Gordon in the Batman scene)
    "S": dict(ref="anchor", models="conf", vox_mode="cont", accent=0, per_char=0, retry=1, gain_floor_db=10,
              min_dur=0, timbre=0, prompt="line", shift=1.0, fit=0.75),
}
# S is measured on German only (Batman reference scene, Dexter; docs/ai-dubbing.md
# "Accent"); other target languages keep A until they are checked
DEFAULT = {"de": "S"}
DEFAULT_OTHER = "A"


# languages Confucius4-TTS speaks (c4tts.LANGS; kept here so the front
# environment needs no import of the model code)
CONF_LANGS = {"zh", "en", "ja", "ko", "de", "fr", "es", "id", "it", "th", "pt", "ru", "ms", "vi"}


def recipe(lang=None):
    dflt = DEFAULT.get(lang or "", DEFAULT_OTHER)
    name = os.environ.get("DUB_VOICE_RECIPE", "").strip() or dflt
    if name not in RECIPES:
        log(f"DUB_VOICE_RECIPE={name!r} is no recipe ({', '.join(RECIPES)}): {dflt}")
    base = name if name in RECIPES else dflt
    r = dict(RECIPES[base], name=base)
    for k, v in list(r.items()):
        e = os.environ.get(f"DUB_VOICE_{k.upper()}")
        if e is not None and k != "name":
            r[k] = type(v)(e) if not isinstance(v, str) else e
            r["name"] += f"+{k}={e}"
    if lang and lang not in CONF_LANGS and "conf" in str(r["models"]).split(","):
        log(f"recipe {r['name']}: Confucius4-TTS has no {lang}, using {dflt}")
        r = dict(RECIPES[dflt], name=dflt)
    return r


def job_recipe(cache, lang):
    """The recipe of a job's voice stage, pinned at its first voice chunk
    (<job cache>/voice-recipe-<lang>.json): a job that has chunks voiced
    before recipes existed keeps H to its end, so a character's voice
    doesn't change in the middle of a film; new jobs take recipe()."""
    p = os.path.join(cache, f"voice-recipe-{lang}.json")
    r = jload(p)
    if r is None:
        vd = os.path.join(cache, "voice")
        old = os.path.isdir(vd) and any(
            os.path.exists(os.path.join(vd, c, "voice.flac")) and not os.path.exists(os.path.join(vd, c, "picks.json"))
            for c in os.listdir(vd))
        r = dict(RECIPES["H"], name="H") if old else recipe(lang)
        jsave(p, r)
    return r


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


PROMPT_MIN_S = 1.0


def prompt_clips(lines, vocals, sr, rdir, line_refs):
    """Per line the clip Confucius4 takes its delivery from: the line's own
    audio (shouted stays shouted), or for a line under PROMPT_MIN_S the
    extended reference clip of build_refs (too little audio to carry it)."""
    from . import audio
    out = {}
    for l in lines:
        if l["end"] - l["start"] < PROMPT_MIN_S:
            out[l["id"]] = line_refs[l["id"]][0]
            continue
        p = os.path.join(rdir, f"{l['id']}.own.wav")
        if not os.path.exists(p):
            a = vocals[int(max(0.0, l["start"] - 0.08) * sr):int((l["end"] + 0.12) * sr)]
            if a.size == 0:  # a line at the very edge of the chunk
                out[l["id"]] = line_refs[l["id"]][0]
                continue
            # peak-normalised like the references: the prompt's level is its
            # energy relative to the line's own peak, the mix restores loudness
            import numpy as np
            a = a / max(1e-4, float(np.abs(a).max())) * 0.9
            audio.write_atomic(p, a.astype(np.float32), sr)
        out[l["id"]] = p
    return out


def chunk_anchors(lines, vocals, sr, cache):
    """English anchors of the speakers in this chunk: built in `transcribe`
    from the whole film; for jobs transcribed before anchors existed, from
    the first chunk with >= 3 s of the speaker (a speaker with less keeps
    per-line references until then)."""
    from . import anchors
    adir = os.path.join(cache, "anchors")
    idx = anchors.jload(os.path.join(adir, "index.json"), {})
    need = {l["speaker"] for l in lines} - set(idx)
    if need:
        idx = anchors.build(lines, anchors.array_reader(vocals, sr), adir, only=need, src="chunk", min_total=3.0)
    return adir, idx


def target_anchors(adir, idx, speakers, lang, r, models, vc, lo, hi):
    """Two-step anchors: per speaker without one, ANCHOR_TEXT spoken with
    the English anchor as reference (4 takes per model), scored (CER,
    P(English), similarity to the English anchor), the best kept as
    <n>.<lang>.wav. Returns {speaker: (path, text)}."""
    import shutil as _sh
    text = plan.ANCHOR_TEXT.get(lang)
    out = {}
    if not text:
        return out
    todo = []
    for s in sorted(speakers):
        a = idx.get(s)
        if not a:
            continue
        p = os.path.join(adir, f"{a['n']}.{lang}.wav")
        if os.path.exists(p):
            out[s] = (p, text)
        elif not (a.get(f"target_{lang}") or {}).get("failed"):
            todo.append((s, a))
    if not todo:
        return out
    ad = os.path.join(vc, "anchor-takes")
    os.makedirs(ad, exist_ok=True)
    jobs = {"omni": [], "vox": []}
    qa_jobs = []
    for s, a in todo:
        eref = os.path.join(adir, f"{a['n']}.wav")
        for be in models:
            for k in range(4):
                stem = os.path.join(ad, f"{a['n']}-{be}{k}")
                jobs[be].append(dict(out=stem + ".wav", text=text, ref=eref, ref_text=a["text"], duration=None,
                                     mode=r["vox_mode"], seed=int(plan.text_key(f"anchor/{a['n']}/{be}/{k}"), 16) % (1 << 31)))
                qa_jobs.append(dict(take=stem + ".wav", fit=stem + ".fit.wav", score=stem + ".json", text=text,
                                    sim_ref=eref, meta=dict(model=be, speaker_n=a["n"])))
    span = hi - lo
    for n, be in enumerate(b for b in ("omni", "vox") if jobs.get(b)):
        jsave(os.path.join(ad, f"{be}.json"), {"lang": lang, "takes": jobs[be]})
        step(TTS, "dub_stages.gpu_tts", [be, os.path.join(ad, f"{be}.json")], lo + span * 0.3 * n, lo + span * 0.3 * (n + 1))
    jsave(os.path.join(ad, "qa.json"), {"lang": lang, "lid": ["en", lang], "takes": qa_jobs})
    step(FRONT, "dub_stages.gpu_front", ["qa", os.path.join(ad, "qa.json")], lo + span * 0.6, hi)
    for s, a in todo:
        sc = []
        for f in os.listdir(ad):
            if f.startswith(f"{a['n']}-") and f.endswith(".json"):
                x = jload(os.path.join(ad, f))
                if x and x.get("cer") is not None:
                    sc.append(dict(x, fit=os.path.join(ad, f[:-5] + ".fit.wav"), take=os.path.join(ad, f[:-5] + ".wav")))
        ok = [x for x in sc if x["cer"] < 2 * plan.CER_BUCKET and (x.get("p_src") or 0) < plan.ACCENT_BAD]
        b = min(ok, key=plan.anchor_take_key) if ok else None
        if b is None:
            b = min(sc, key=plan.anchor_take_key) if sc else None
            # recorded, so later chunks don't spend the same takes again
            log(f"anchor of {s}: no clean {lang} take (best CER/P(en) {b and (b['cer'], b.get('p_src'))}), "
                "English anchor kept")
            meta = jload(os.path.join(adir, "index.json"), {})
            if s in meta:
                meta[s][f"target_{lang}"] = {"failed": True}
                jsave(os.path.join(adir, "index.json"), meta)
            continue
        p = os.path.join(adir, f"{a['n']}.{lang}.wav")
        _sh.copyfile(b["take"], p + ".part.wav")
        os.replace(p + ".part.wav", p)
        meta = jload(os.path.join(adir, "index.json"), {})
        if s in meta:
            meta[s][f"target_{lang}"] = dict(model=b.get("model"), cer=b["cer"], p_src=b.get("p_src"),
                                             sim=b.get("sim_anchor"))
            jsave(os.path.join(adir, "index.json"), meta)
        log(f"anchor of {s} in {lang}: {b.get('model')} CER {b['cer']} P(en) {b.get('p_src')} sim {b.get('sim_anchor')}")
        out[s] = (p, text)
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
    # ids: the line's index in this chunk (file names never come from input);
    # letters outside the target language's script are never voiced
    lines = [dict(l, id=str(i), start=float(l["start"]), end=float(l["end"]),
                  text=plan.strip_foreign(str(l["text"]), lang), speaker=str(l.get("speaker") or "?"))
             for i, l in enumerate(L["lines"])
             if plan.strip_foreign(str(l.get("text", "")), lang).strip() and float(l["end"]) > float(l["start"])]
    skipped = len(L["lines"]) - len(lines)
    if skipped:
        log(f"{skipped} lines without text or length: not voiced")
    state_p = os.path.join(vc, "state.json")
    state = jload(state_p)
    if state is None:
        state = {"text": {l["id"]: l["text"] for l in lines}, "round": 0, "recipe": job_recipe(cache, lang)}
        jsave(state_p, state)
    # a chunk begun before recipes existed continues as H
    r = state.get("recipe") or dict(RECIPES["H"], name="H")
    models = [m for m in r["models"].split(",") if m in ("omni", "vox", "conf")] or ["omni", "vox"]
    th = thai_syllables() if lang == "th" else None
    # references: per line (H) or per character (anchors)
    refs = {}
    line_refs = None
    anchor_of = {}
    if r["ref"] in ("anchor", "anchor2"):
        adir, idx = chunk_anchors(lines, vocals, sr, cache)
        tgt = {}
        if r["ref"] == "anchor2":
            tgt = target_anchors(adir, idx, {l["speaker"] for l in lines if l["speaker"] in idx}, lang, r, models,
                                 vc, 0, 0.1)
        for l in lines:
            s = l["speaker"]
            if s in tgt:
                refs[l["id"]] = tgt[s]
                anchor_of[l["id"]] = os.path.join(adir, f"{idx[s]['n']}.wav")
            elif s in idx:
                refs[l["id"]] = (os.path.join(adir, f"{idx[s]['n']}.wav"), idx[s]["text"])
                anchor_of[l["id"]] = refs[l["id"]][0]
    missing_ref = [l for l in lines if l["id"] not in refs]
    if missing_ref or r.get("prompt") == "line":
        line_refs = build_refs(lines, vocals, sr, os.path.join(vc, "refs"))
        for l in missing_ref:
            refs[l["id"]] = line_refs[l["id"]]
    # Confucius4's prosody prompt: the line's own clip (its energy, emotion,
    # shouting), the extended clip of build_refs when the line is too short
    prompts = {}
    if r.get("prompt") == "line":
        prompts = prompt_clips(lines, vocals, sr, os.path.join(vc, "refs"), line_refs)
    # one model per character (persisted per job and language)
    mc_p = os.path.join(cache, f"voice-models-{lang}.json")
    char_model = jload(mc_p, {}) if r["per_char"] else {}
    characters = jload(os.path.join(cache, f"cast-{lang}.json"), {})
    rounds = 1 + SHORTEN_ROUNDS
    base = 0.1 if r["ref"] == "anchor2" else 0.0
    # Confucius4: the accent shift (recipe S) where the language has a vector;
    # the take key keeps N's takes (shift 0, fit 0.75) under their old names
    from . import accent_shift
    shift = float(r.get("shift") or 0.0)
    if shift and not os.path.exists(accent_shift.path(lang)):
        log(f"recipe {r['name']}: no accent shift for {lang}, shift off")
        shift = 0.0
        r = dict(r, shift=0.0, name=r["name"] + "+shift=0")
    fit = float(r.get("fit") or 0.75)
    # the vector's own hash in the key: a rebuilt vector never reuses takes of the old one
    conf_key = f"/fit{int(round(fit * 100))}" + (f"/shiftn{shift:g}-{accent_shift.digest(lang)}" if shift else "")

    def gen_round(texts, lo, hi, extra=None):
        """Takes for every line (or `extra` {id: attempt} retry lines with
        new seeds), then QA. Takes already on disk are reused."""
        jobs = {m: [] for m in models}
        qa_jobs = []
        for l in lines:
            if extra is not None and l["id"] not in extra:
                continue
            txt = texts[l["id"]]
            key = plan.text_key(txt)
            ref, rtext = refs[l["id"]]
            slot = l["end"] - l["start"]
            dur = slot + 0.1
            if r["min_dur"]:
                dur = max(dur, plan.min_duration(plan.syllables(txt, lang, th)))
            cm = char_model.get(l["speaker"])
            use = models if (cm is None or extra is not None) else [cm]
            for be in use:
                for k in range(TAKES):
                    if r["ref"] == "line" and not extra:
                        # recipe H's names and seeds: a chunk H began resumes on its takes
                        stem = os.path.join(tk, f"{l['id']}-{key}-{be}{k}")
                        seed = f"{l['id']}/{be}/{k}"
                    else:
                        a = (extra or {}).get(l["id"], 0)
                        rk = plan.text_key(ref + ("" if be != "vox" else ("/ref" if r["vox_mode"] != "cont" else "")
                                                  + ("/timbre" if r.get("timbre") else ""))
                                           + ("/prompt" if be == "conf" and prompts else "")
                                           + (conf_key if be == "conf" else ""))[:6]
                        stem = os.path.join(tk, f"{l['id']}-{key}-{rk}-{be}{k}" + (f"r{a}" if a else ""))
                        seed = f"{l['id']}/{be}/{k}" + (f"/retry{a}" if a else "")
                    jobs[be].append(dict(out=stem + ".wav", text=txt, ref=ref, ref_text=rtext,
                                         duration=round(dur, 2), mode=r["vox_mode"],
                                         timbre=anchor_of.get(l["id"]) if r.get("timbre") and be == "vox" else None,
                                         prompt=prompts.get(l["id"]) if be == "conf" else None,
                                         **({"shift": shift, "min_rate": fit} if be == "conf" else {}),
                                         seed=int(plan.text_key(seed), 16) % (1 << 31)))
                    qa_jobs.append(dict(take=stem + ".wav", fit=stem + ".fit.wav", score=stem + ".json", text=txt,
                                        start=l["start"], end=l["end"], sim_ref=anchor_of.get(l["id"]),
                                        meta=dict(model=be, ref=os.path.relpath(ref, cache),
                                                  **({"vox_mode": r["vox_mode"], "timbre": int(bool(r.get("timbre")))}
                                                     if be == "vox" else {}),
                                                  **({"conf": conf_key} if be == "conf" else {}))))
        span = hi - lo
        used = [m for m in ("omni", "vox", "conf") if jobs.get(m)]
        for n, be in enumerate(used):
            jsave(os.path.join(vc, f"{be}.json"), {"lang": lang, "takes": jobs[be]})
            step(TTS, "dub_stages.gpu_tts", [be, os.path.join(vc, f"{be}.json")],
                 lo + span * 0.7 * n / len(used), lo + span * 0.7 * (n + 1) / len(used))
        q = {"lang": lang, "vocals": os.path.join(d, "vocals.flac"), "takes": qa_jobs}
        if r["accent"]:
            q["lid"] = ["en", lang]
        jsave(os.path.join(vc, "qa.json"), q)
        step(FRONT, "dub_stages.gpu_front", ["qa", os.path.join(vc, "qa.json")], lo + span * 0.7, hi)

    cur_refs = {l["id"]: os.path.relpath(refs[l["id"]][0], cache) for l in lines}

    def scored(l):
        """Scored takes of the line from this recipe's models and reference
        (takes of another recipe in the same cache are not candidates)."""
        out = []
        for f in os.listdir(tk):
            if f.startswith(l["id"] + "-") and f.endswith(".json"):
                s = jload(os.path.join(tk, f))
                if s and s.get("cer") is not None:
                    if "model" not in s:
                        s["model"] = f[:-5].rsplit("-", 1)[1].rstrip("0123456789r")[:4]
                    if s["model"] not in models:
                        continue
                    # a score without "ref" is a recipe-H take (own clip)
                    if s.get("ref") != cur_refs[l["id"]] and not (r["ref"] == "line" and "ref" not in s):
                        continue
                    if r["ref"] != "line" and s.get("vox_mode", "cont") != r["vox_mode"] and s["model"] == "vox":
                        continue
                    if r["ref"] != "line" and bool(s.get("timbre")) != bool(r.get("timbre")) and s["model"] == "vox":
                        continue
                    # Confucius4 takes of another shift/fit (a take scored before the knob existed was N's)
                    if s["model"] == "conf" and s.get("conf", "/fit75") != conf_key:
                        continue
                    out.append(dict(s, fit=os.path.join(tk, f[:-5] + ".fit.wav"), name=f[:-5]))
        return out

    def choose(texts):
        best = {}
        for l in lines:
            # every scored take of the line (earlier texts included)
            best[l["id"]] = plan.pick(scored(l), l["end"] - l["start"], accent=bool(r["accent"]),
                                      model=char_model.get(l["speaker"]))
        return best

    ms_p = os.path.join(cache, f"voice-model-scores-{lang}.json")

    def decide_models(texts):
        """Characters without a model yet: compare the models on their
        lines (both models made takes for them), the line scores summed
        over the chunks so far (a minor character with a few lines per
        chunk is decided once it has 4)."""
        changed = False
        H = jload(ms_p, {}) or {}
        hist = H.get("speakers", {})
        by = {}
        for l in lines:
            if l["speaker"] in char_model:
                continue
            sc = [s for s in scored(l) if s["text"] == texts[l["id"]]]
            for m in models:
                mine = [s for s in sc if s.get("model") == m]
                b = plan.pick(mine, l["end"] - l["start"], accent=bool(r["accent"])) if mine else None
                by.setdefault(l["speaker"], {}).setdefault(m, []).append(plan.line_score(b))
        cn = int(L["chunk"])
        if cn not in H.get("chunks", []):
            # this chunk's scores join the history once, in the same write
            # as its chunk number (a resumed chunk never adds them twice)
            for spk, per in by.items():
                h = hist.setdefault(spk, {})
                for m_, v in per.items():
                    h[m_] = h.get(m_, []) + v
            jsave(ms_p, {"chunks": H.get("chunks", []) + [cn], "speakers": hist})
        for spk in by:
            per = hist.get(spk) or by[spk]
            m = plan.model_choice(per)
            if m:
                char_model[spk] = m
                changed = True
                log(f"voice model of {spk}: {m} ({', '.join(f'{k} {sum(v) / len(v):.2f}' for k, v in per.items())})")
        if changed:
            jsave(mc_p, char_model)

    best, retried = {}, state.get("retried", {})
    while True:
        rn = state["round"]
        lo, hi = base + (1 - base) * rn / rounds, base + (1 - base) * (rn + 1) / rounds
        texts = state["text"]
        gen_round(texts, lo, lo + (hi - lo) * 0.85)
        if r["per_char"] and len(models) > 1:
            decide_models(texts)
        best = choose(texts)
        if r["retry"]:
            again = {l["id"]: retried.get(l["id"], 0) + 1 for l in lines
                     if plan.needs_retry(best[l["id"]]) and retried.get(l["id"], 0) < 1}
            if again:
                log(f"round {rn}: {len(again)} lines without an intelligible take, one more try")
                gen_round(texts, lo + (hi - lo) * 0.85, hi, extra=again)
                retried.update(again)
                state["retried"] = retried
                jsave(state_p, state)
                best = choose(texts)
        requests = []
        for l in lines:
            b = best[l["id"]]
            if b is not None and b["text"] == texts[l["id"]]:
                q = plan.shrink_request(dict(l, source=l.get("source", "")), b, rn + 1)
                if q:
                    requests.append(q)
        log(f"round {rn}: {len(requests)} lines overrun their slot")
        if rn + 1 >= rounds or not requests:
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
        state["round"] = rn + 1
        jsave(state_p, state)
    # assemble: each chosen (fitted) take at its line's start, loudness
    # matched to the actor's original line (with a floor under the
    # character's median, recipe A)
    out = np.zeros(n_out, np.float32)
    orms = {l["id"]: audio.rms(vocals[int(l["start"] * sr):int(l["end"] * sr)]) for l in lines}
    med = {}
    for l in lines:
        med.setdefault(l["speaker"], []).append(orms[l["id"]])
    med = {k: float(np.median(v)) for k, v in med.items()}
    miss, picks = 0, {}
    for l in lines:
        b = best.get(l["id"])
        if b is None or not os.path.exists(b["fit"]):
            miss += 1
            log(f"line {l['id']} ({l['start']:.1f}s, {l['speaker']}): no usable take")
            picks[l["id"]] = None
            continue
        a, asr_ = sf.read(b["fit"], dtype="float32")
        a = audio.resample(a if a.ndim == 1 else a.mean(1), asr_, 48000)
        tgt = orms[l["id"]]
        if r["gain_floor_db"]:
            tgt = plan.gain_target(tgt, med[l["speaker"]], r["gain_floor_db"])
        g = min(8.0, tgt / max(1e-5, audio.rms(a)))
        a = a * g
        f = min(len(a) // 2, int(0.01 * 48000))
        if f:
            a[:f] *= np.linspace(0, 1, f, dtype=np.float32)
            a[-f:] *= np.linspace(1, 0, f, dtype=np.float32)
        st = int(l["start"] * 48000)
        en = min(n_out, st + len(a))
        if en > st:
            out[st:en] += a[:en - st]
        picks[l["id"]] = {k: b.get(k) for k in ("name", "model", "ref", "cer", "sim", "sim_anchor", "p_src", "raw_s",
                                                  "tempo", "text", "hyp")}
        picks[l["id"]].update(start=l["start"], end=l["end"], speaker=l["speaker"], gain=round(float(g), 3),
                              retried=retried.get(l["id"], 0))
    if miss and (miss == len(lines) or miss > max(2, len(lines) // 5)):
        # not cached: a broken model run must not become a silent chunk
        raise RuntimeError(f"{miss}/{len(lines)} lines got no usable take")
    pk = float(np.abs(out).max()) if len(out) else 0
    if pk > 0.99:
        out *= 0.99 / pk
    stereo = np.stack([out, out], 1)
    # provenance per line (which model, reference, scores): stays with the
    # chunk when the takes are deleted
    jsave(os.path.join(vc, "picks.json"), {"recipe": r, "lines": picks, "models": char_model})
    audio.write_atomic(final, stereo, 48000, subtype="PCM_24")
    shutil.copyfile(final, os.path.join(d, "voice.flac"))
    if not os.environ.get("DUB_KEEP_TAKES"):
        shutil.rmtree(tk, ignore_errors=True)
        shutil.rmtree(os.path.join(vc, "refs"), ignore_errors=True)
        shutil.rmtree(os.path.join(vc, "anchor-takes"), ignore_errors=True)
    progress(1, f"{len(lines) - miss}/{len(lines)} lines voiced ({r['name']})")


KINDS = {"separate": k_separate, "transcribe": k_transcribe, "translate": k_translate, "voice": k_voice}


def main():
    if sys.argv[1:] == ["version"]:
        print(PIPELINE)
        return
    if len(sys.argv) != 3 or sys.argv[1] not in KINDS:
        sys.exit("usage: dub-stage <separate|transcribe|translate|voice> <taskdir> | dub-stage version")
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
    apply_reset(cache, t.get("reset"))
    if kind == "translate":
        # the voice stage's shortening needs the cast; keep it per job
        S = jload(os.path.join(d, "script.json")) or {}
        jsave(os.path.join(cache, f"cast-{t['lang']}.json"), S.get("cast") or {})
    KINDS[kind](t, d, cache)
    # what the task was made with: dub-worker hands it to dubd, the dashboard
    # shows it per chunk (whether a job is on the current pipeline)
    res = {"pipeline": PIPELINE}
    if kind == "voice":
        L = jload(os.path.join(d, "lines.json")) or {}
        vc = os.path.join(cache, "voice", f"chunk-{int(L.get('chunk', 0)):05d}")
        r = (jload(os.path.join(vc, "picks.json")) or {}).get("recipe") or (jload(os.path.join(vc, "state.json")) or {}).get("recipe")
        if r and r.get("name"):
            res["recipe"] = str(r["name"])
    jsave(os.path.join(d, "result.json"), res)


def pipeline_version():
    """The stage code's identity: a hash of this package's sources and data
    files (so any change to a recipe, prompt, model pin or the accent shift
    vector gives a new one)."""
    import hashlib
    h = hashlib.sha256()
    here = os.path.dirname(os.path.abspath(__file__))
    for n in sorted(os.listdir(here)):
        if n.endswith((".py", ".yaml", ".npy")):
            with open(os.path.join(here, n), "rb") as f:
                h.update(n.encode() + b"\0" + f.read())
    return "stages-" + h.hexdigest()[:8]


PIPELINE = pipeline_version()


# Re-dub (docs/ai-dubbing.md, "Re-dub"): dubd's task carries reset {kind:
# generation}; a generation newer than the one this job's cache last applied
# drops that kind's per-job state once, so the kind runs with the code and
# default recipe the stage has now. Never paths from the task: only these
# fixed names under the job's cache.
def reset_voice(cache):
    """The voice recipe pin, every chunk's takes and results, the
    per-character model choice, and the target-language anchors (spoken by
    the old recipe's TTS). The English anchors stay: cut from the original
    audio along the transcript, no recipe in them (a transcribe reset
    drops them)."""
    shutil.rmtree(os.path.join(cache, "voice"), ignore_errors=True)
    for n in os.listdir(cache):
        if n.startswith(("voice-recipe-", "voice-models-", "voice-model-scores-")) and n.endswith(".json"):
            os.unlink(os.path.join(cache, n))
    adir = os.path.join(cache, "anchors")
    if os.path.isdir(adir):
        for n in os.listdir(adir):
            parts = n.split(".")
            if len(parts) == 3 and parts[2] == "wav" and parts[0].isdigit():   # <n>.<lang>.wav
                os.unlink(os.path.join(adir, n))
        ip = os.path.join(adir, "index.json")
        idx = jload(ip)
        if isinstance(idx, dict):
            for v in idx.values():
                for k in [k for k in v if k.startswith("target_")]:
                    del v[k]
            jsave(ip, idx)


def reset_translate(cache):
    for n in os.listdir(cache):
        p = os.path.join(cache, n)
        if n.startswith("translate-") and os.path.isdir(p):
            shutil.rmtree(p, ignore_errors=True)
        elif n.startswith("cast-") and n.endswith(".json"):
            os.unlink(p)


def reset_transcribe(cache):
    for n in ("transcribe", "anchors"):
        shutil.rmtree(os.path.join(cache, n), ignore_errors=True)


def reset_separate(cache):
    shutil.rmtree(os.path.join(cache, "separate"), ignore_errors=True)


RESETS = {"separate": reset_separate, "transcribe": reset_transcribe, "translate": reset_translate, "voice": reset_voice}


def apply_reset(cache, reset):
    if not isinstance(reset, dict):
        return
    p = os.path.join(cache, "reset.json")
    done = jload(p, {}) or {}
    for kind, fn in RESETS.items():   # pipeline order: transcribe before voice
        gen = reset.get(kind)
        if isinstance(gen, int) and not isinstance(gen, bool) and gen > int(done.get(kind) or 0):
            fn(cache)
            done[kind] = gen
            jsave(p, done)
            log(f"re-dub {gen}: dropped this job's cached {kind} state")


if __name__ == "__main__":
    main()
