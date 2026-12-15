"""The front-end GPU steps, run in the "front" environment (transformers
5.27.1): `separate` (BandIt v2), `transcribe` (Nemotron diarization per
window, Qwen3-ASR + forced aligner per utterance, WavLM-ECAPA speaker
embedding + whole-film clustering) and `qa` (back-transcription CER and
speaker similarity of voice takes, with the slot fit by rubberband).

Each step caches its work under the directory it is given, so a run
stopped by SIGTERM (the worker yielding the GPU) resumes where it stopped.
Usage: python -m dub_stages.gpu_front <step> <args...>; stdout carries
`progress <0..1> <msg>`; exit 75 on CUDA out-of-memory (another GPU user
appeared: give the task back)."""
import json
import os
import sys
import time

import numpy as np
import soundfile as sf

from . import audio, models, plan


def progress(p, msg=""):
    print(f"progress {max(0.0, min(1.0, p)):.4f} {msg}", flush=True)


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


def torch_setup():
    import torch
    torch.backends.cuda.matmul.allow_tf32 = True
    return torch


# ---- separate ---------------------------------------------------------------

def separate(inp, cache, vocals_out, bg_out):
    """BandIt v2 cinematic separation (speech/music/sfx, 48 kHz), 8 s
    windows with 50 % Hann overlap-add, computed in 60 s blocks (each a
    cache part) so a stopped run resumes. vocals = speech stem,
    background = mix - speech (the remix bed, no dialogue)."""
    torch = torch_setup()
    import yaml
    from .vendor.bandit_v2.bandit import Bandit
    os.makedirs(cache, exist_ok=True)
    info = sf.info(inp)
    sr, N, ch = info.samplerate, info.frames, info.channels
    if sr != 48000:
        raise SystemExit(f"separate: expected 48 kHz, got {sr}")
    with open(os.path.join(os.path.dirname(__file__), "bandit_v2_mus64.yaml")) as f:
        kw = yaml.safe_load(f)["kwargs"]
    C = 8 * sr
    H = C // 2
    win = np.maximum(np.hanning(C).astype(np.float32), 1e-3)
    pad = C
    L = N + 2 * pad + C
    B = 15 * H
    nblocks = -(-N // B)
    model = None

    def read(a, b):
        """padded-signal frames [a, b) as (2, b-a)."""
        out = np.zeros((2, b - a), np.float32)
        s0, s1 = max(0, a - pad), min(N, b - pad)
        if s1 > s0:
            with sf.SoundFile(inp) as f:
                f.seek(s0)
                x = f.read(s1 - s0, dtype="float32", always_2d=True).T
            if x.shape[0] == 1:
                x = np.repeat(x, 2, 0)
            out[:, s0 + pad - a:s1 + pad - a] = x[:2]
        return out

    t0 = time.time()
    for j in range(nblocks):
        part = os.path.join(cache, f"speech-{j:05d}.flac")
        if os.path.exists(part):
            continue
        if model is None:
            model = Bandit(fs=48000, **kw)
            ck = torch.load(models.bandit_checkpoint(), map_location="cpu", weights_only=True)
            sd = ck.get("state_dict", ck)
            sd = {k[len("model."):] if k.startswith("model.") else k: v for k, v in sd.items()}
            model.load_state_dict(sd, strict=False)
            model = model.cuda().eval()
        a = pad + j * B
        b = min(pad + N, a + B)
        first = max(0, ((a - C) // H + 1) * H)
        sts = [st for st in range(first, min(b, L - C + 1), H) if st + C > a]
        lo, hi = sts[0], sts[-1] + C
        seg = read(lo, hi)
        acc = np.zeros((2, b - a), np.float32)
        ws = np.zeros(b - a, np.float32)
        with torch.inference_mode():
            for st in sts:
                y = model(torch.from_numpy(seg[:, st - lo:st - lo + C].copy())[None].cuda())
                sp = y[0, kw["stems"].index("speech")].float().cpu().numpy()
                s0, s1 = max(a, st), min(b, st + C)
                acc[:, s0 - a:s1 - a] += sp[:, s0 - st:s1 - st] * win[s0 - st:s1 - st]
                ws[s0 - a:s1 - a] += win[s0 - st:s1 - st]
        audio.write_atomic(part, (acc / ws).T, sr, subtype="PCM_24")
        progress(0.95 * (j + 1) / nblocks, f"separation {j + 1}/{nblocks} blocks ({time.time() - t0:.0f}s)")
    with sf.SoundFile(vocals_out + ".part.flac", "w", sr, 2, subtype="PCM_24") as fv, \
            sf.SoundFile(bg_out + ".part.flac", "w", sr, 2, subtype="PCM_24") as fb, \
            sf.SoundFile(inp) as fi:
        for j in range(nblocks):
            sp, _ = sf.read(os.path.join(cache, f"speech-{j:05d}.flac"), dtype="float32", always_2d=True)
            x = fi.read(len(sp), dtype="float32", always_2d=True)
            if x.shape[1] == 1:
                x = np.repeat(x, 2, 1)
            x = x[:, :2]
            fv.write(np.clip(sp, -1, 1))
            fb.write(np.clip(x - sp, -1, 1))
    os.replace(vocals_out + ".part.flac", vocals_out)
    os.replace(bg_out + ".part.flac", bg_out)
    progress(1.0, "separation done")


# ---- transcribe ---------------------------------------------------------------

def load16(path):
    x, sr = audio.read_mono(path)
    return audio.resample(x, sr, 16000)


def diarize(m16, cache, window=300.0):
    torch = torch_setup()
    from transformers import AutoModelForAudioFrameClassification, AutoProcessor
    out = jload(os.path.join(cache, "diar.json"), {"windows": {}})
    wins = plan.windows(len(m16) / 16000, window)
    todo = [w for w in wins if f"{w[0]:.3f}" not in out["windows"]]
    if todo:
        d = models.snapshot("diar")
        dp = AutoProcessor.from_pretrained(d)
        dm = AutoModelForAudioFrameClassification.from_pretrained(d, device_map="cuda")
        for i, (s, e) in enumerate(todo):
            x = m16[int(s * 16000):int(e * 16000)]
            inputs = dp(x, sampling_rate=16000).to(dm.device, dtype=dm.dtype)
            with torch.inference_mode():
                logits = dm(**inputs).logits
            segs = dp.extract_speaker_dict(logits, inputs.attention_mask)[0]
            out["windows"][f"{s:.3f}"] = [dict(spk=f"w{wins.index((s, e))}:{int(g['Speaker'])}",
                                               start=s + float(g["Start"]), end=s + float(g["End"])) for g in segs]
            jsave(os.path.join(cache, "diar.json"), out)
            progress(0.15 * (i + 1) / len(todo), f"diarization {i + 1}/{len(todo)}")
        del dm
        torch.cuda.empty_cache()
    return [g for w in wins for g in out["windows"][f"{w[0]:.3f}"]]


def asr_align(m16, utts, cache):
    torch = torch_setup()
    from transformers import AutoModelForMultimodalLM, AutoModelForTokenClassification, AutoProcessor
    path = os.path.join(cache, "asr.json")
    done = jload(path, {})
    T = len(m16) / 16000
    todo = [i for i in range(len(utts)) if str(i) not in done]
    if todo:
        ad, fd = models.snapshot("asr"), models.snapshot("aligner")
        ap = AutoProcessor.from_pretrained(ad)
        am = AutoModelForMultimodalLM.from_pretrained(ad, dtype=torch.bfloat16, attn_implementation="sdpa").cuda().eval()
        fp = AutoProcessor.from_pretrained(fd)
        fm = AutoModelForTokenClassification.from_pretrained(fd, dtype=torch.bfloat16).cuda().eval()

        def asr(a):
            xx = ap.apply_transcription_request(audio=a, language="English").to("cuda", torch.bfloat16)
            with torch.inference_mode():
                o = am.generate(**xx, max_new_tokens=256, do_sample=False)
            return ap.decode(o[:, xx["input_ids"].shape[1]:], return_format="transcription_only")[0].strip()

        def align(a, text):
            fi, wl = fp.prepare_forced_aligner_inputs(audio=a, transcript=text, language="English")
            fi = fi.to("cuda", torch.bfloat16)
            with torch.inference_mode():
                out = fm(**fi)
            return fp.decode_forced_alignment(logits=out.logits, input_ids=fi["input_ids"], word_lists=wl,
                                              timestamp_token_id=fm.config.timestamp_token_id)[0]
        PAD = 0.15
        t0 = time.time()
        for n, i in enumerate(todo):
            u = utts[i]
            a0, a1 = max(0, u["start"] - PAD), min(T, u["end"] + PAD)
            text = asr(m16[int(a0 * 16000):int(a1 * 16000)])
            res = []
            if text and text.strip(" .,!?-"):
                try:
                    words = [dict(w=w["text"], s=a0 + float(w["start_time"]), e=a0 + float(w["end_time"]))
                             for w in align(m16[int(a0 * 16000):int(a1 * 16000)], text)]
                except Exception as ex:
                    print("align failed:", repr(ex)[:200], file=sys.stderr, flush=True)
                    words = []
                groups = plan.split_words(words)
                if len(groups) <= 1:
                    s, e = (words[0]["s"], words[-1]["e"]) if words else (u["start"], u["end"])
                    res.append(dict(start=s, end=e, text=text))
                else:
                    for g in groups:
                        b0, b1 = max(0, g[0]["s"] - PAD), min(T, g[-1]["e"] + PAD)
                        t2 = asr(m16[int(b0 * 16000):int(b1 * 16000)]) or " ".join(w["w"] for w in g)
                        res.append(dict(start=g[0]["s"], end=g[-1]["e"], text=t2))
            done[str(i)] = res
            if n % 20 == 19 or n == len(todo) - 1:
                jsave(path, done)
                progress(0.15 + 0.6 * (n + 1) / len(todo),
                         f"transcription {n + 1}/{len(todo)} ({time.time() - t0:.0f}s)")
        del am, fm
        torch.cuda.empty_cache()
    lines = []
    for i, u in enumerate(utts):
        for r in done[str(i)]:
            if r["end"] > r["start"]:
                lines.append(dict(r, diar=u["spk"]))
    lines.sort(key=lambda l: l["start"])
    return lines


def embedder():
    torch = torch_setup()
    from .vendor import score_similarity as S
    ck = models.hub_file("sim")
    return S.WavLMSeedTtsEmbedder(ck, models.snapshot("wavlm"), "cuda", torch.float32)


def embed(E, a16):
    if len(a16) < E.min_samples:
        a16 = np.pad(a16, (0, E.min_samples - len(a16)))
    e = np.asarray(E([a16.astype(np.float32)])[0], np.float32).reshape(-1)
    return e / (np.linalg.norm(e) + 1e-9)


def cluster(lines, m16, cache):
    """WavLM-ECAPA embedding per line >= 1 s, agglomerative (cosine,
    average) over the whole film, k by silhouette; median F0 per line for
    the cast step's gender hint."""
    import librosa
    from sklearn.cluster import AgglomerativeClustering
    from sklearn.metrics import silhouette_score
    path = os.path.join(cache, "emb.npz")
    idx = [i for i, l in enumerate(lines) if l["end"] - l["start"] >= 1.0]
    if os.path.exists(path):
        z = np.load(path)
        X, f0 = z["X"], z["f0"]
    else:
        E = embedder()
        X = np.zeros((len(idx), 256), np.float32)
        f0 = np.zeros(len(lines), np.float32)
        for n, i in enumerate(idx):
            l = lines[i]
            a = m16[int(l["start"] * 16000):int(l["end"] * 16000)]
            X[n] = embed(E, a)[:256]
            try:
                f = librosa.yin(a, fmin=60, fmax=500, sr=16000)
                f0[i] = float(np.median(f))
            except Exception:
                pass
            if n % 50 == 49:
                progress(0.75 + 0.2 * (n + 1) / max(1, len(idx)), f"speaker embeddings {n + 1}/{len(idx)}")
        np.savez(path + ".part.npz", X=X, f0=f0)
        os.replace(path + ".part.npz", path)
    labels = {}
    if len(idx) >= 3:
        scores, labs = {}, {}
        for k in range(2, min(15, len(idx) - 1) + 1):
            lab = AgglomerativeClustering(n_clusters=k, metric="cosine", linkage="average").fit_predict(X)
            scores[k] = float(silhouette_score(X, lab, metric="cosine"))
            labs[k] = lab
        k = plan.cluster_choice(scores)
        print("clusters: silhouette", {k_: round(s, 3) for k_, s in scores.items()}, "-> k", k, file=sys.stderr)
        labels = {i: int(c) for i, c in zip(idx, labs[k])}
    else:
        labels = {i: 0 for i in idx}
    for i, l in enumerate(lines):
        l["cluster"] = labels.get(i)
        l["f0"] = round(float(f0[i]), 1) if f0[i] else None
    plan.short_line_clusters(lines)
    return lines


def transcribe(vocals, cache, out):
    os.makedirs(cache, exist_ok=True)
    m16 = load16(vocals)
    diar = diarize(m16, cache)
    utts = plan.merge_segments(diar)
    lines = asr_align(m16, utts, cache)
    lines = cluster(lines, m16, cache)
    jsave(out, {"lines": lines, "duration": len(m16) / 16000})
    progress(1.0, f"{len(lines)} lines")


# ---- qa -------------------------------------------------------------------------

def lid_scorer(am, ap, torch):
    """P(source language) of a clip from Qwen3-ASR's own language token
    (the model writes `language <NAME><asr_text>` when not forced): the
    teacher-forced log-likelihood of each candidate header, softmaxed over
    the candidates. An accent proxy with the model already on the card."""
    tok = ap.tokenizer
    cache = {}

    def ids(name):
        if name not in cache:
            cache[name] = tok(f"language {name}<asr_text>", add_special_tokens=False, return_tensors="pt").input_ids
        return cache[name]

    def p_first(a16, names):
        xx = ap.apply_transcription_request(audio=a16, language=None).to("cuda", torch.bfloat16)
        base = xx["input_ids"]
        lls = []
        for n in names:
            c = ids(n).to(base.device)
            inp = dict(xx)
            inp["input_ids"] = torch.cat([base, c], 1)
            if "attention_mask" in xx:
                inp["attention_mask"] = torch.cat([xx["attention_mask"], torch.ones_like(c)], 1)
            with torch.inference_mode():
                lo = am(**inp).logits[0, base.shape[1] - 1:-1].float().log_softmax(-1)
            lls.append(float(lo.gather(1, c[0][:, None]).sum()))
        m = max(lls)
        ex = [np.exp(x - m) for x in lls]
        return ex[0] / sum(ex)
    return p_first


def qa(jobs_path):
    """Score voice takes: trim, fit to the slot (rubberband, tempo clamped
    0.8-1.25), back-transcribe in the target language (Qwen3-ASR), error
    rate against the text, WavLM-ECAPA similarity to the actor's original
    line. jobs: {lang, vocals, [lid: [source, target]], takes: [{take, fit,
    score, text, start, end, [sim_ref], [meta]}]}: `lid` adds p_src (the
    take's probability of sounding like the source language: accent),
    `sim_ref` a second similarity (sim_anchor) to that clip (the
    character's anchor; a take without start/end is scored against it
    only), `meta` is copied into the score."""
    torch = torch_setup()
    from transformers import AutoModelForMultimodalLM, AutoProcessor
    J = jload(jobs_path)
    todo = [t for t in J["takes"] if not os.path.exists(t["score"])]
    if not todo:
        return
    ad = models.snapshot("asr")
    ap = AutoProcessor.from_pretrained(ad)
    am = AutoModelForMultimodalLM.from_pretrained(ad, dtype=torch.bfloat16, attn_implementation="sdpa").cuda().eval()
    E = embedder()
    lang = J["lang"]
    lname = plan.LANG_NAMES.get(lang, lang)
    lid = J.get("lid")
    p_src = lid_scorer(am, ap, torch) if lid else None
    sp, ssr = audio.read_mono(J["vocals"]) if J.get("vocals") else (None, None)
    orig, refs = {}, {}
    for n, t in enumerate(todo):
        key = (t.get("start"), t.get("end"))
        if key not in orig and key[0] is not None and sp is not None:
            orig[key] = embed(E, audio.resample(sp[int(t["start"] * ssr):int(t["end"] * ssr)], ssr, 16000))
        sr_path = t.get("sim_ref")
        if sr_path and sr_path not in refs:
            w, wsr = audio.read_mono(sr_path)
            refs[sr_path] = embed(E, audio.resample(w, wsr, 16000))
        a, sr = sf.read(t["take"], dtype="float32", always_2d=True)
        a = audio.trim(a.mean(1), sr)
        rec = dict(raw_s=round(len(a) / sr, 3), cer=None, sim=None, text=t["text"], **(t.get("meta") or {}))
        if len(a) >= 0.1 * sr:
            a48 = audio.resample(a, sr, 48000)
            slot = (t["end"] - t["start"]) if key[0] is not None else len(a48) / 48000
            f = plan.tempo(len(a48) / 48000, slot)
            fit = audio.stretch(a48, 48000, f)
            audio.write_atomic(t["fit"], fit, 48000, subtype="PCM_24")
            a16 = audio.resample(fit, 48000, 16000)
            xx = ap.apply_transcription_request(audio=a16, language=lname).to("cuda", torch.bfloat16)
            with torch.inference_mode():
                o = am.generate(**xx, max_new_tokens=256, do_sample=False)
            hyp = ap.decode(o[:, xx["input_ids"].shape[1]:], return_format="transcription_only")[0].strip()
            e = embed(E, a16)
            sa = round(float(np.dot(e, refs[sr_path])), 4) if sr_path else None
            rec.update(tempo=round(f, 3), fit_s=round(len(fit) / 48000, 3), hyp=hyp,
                       cer=round(plan.error_rate(t["text"], hyp, lang), 4),
                       sim=round(float(np.dot(e, orig[key])), 4) if key in orig else sa)
            if sr_path:
                rec["sim_anchor"] = sa
            if p_src:
                names = [plan.LANG_NAMES.get(x, x) for x in lid]
                rec["p_src"] = round(float(p_src(a16, names)), 4)
        jsave(t["score"], rec)
        if n % 10 == 9 or n == len(todo) - 1:
            progress((n + 1) / len(todo), f"checked {n + 1}/{len(todo)} takes")


def main():
    step, args = sys.argv[1], sys.argv[2:]
    try:
        {"separate": separate, "transcribe": transcribe, "qa": qa}[step](*args)
    except Exception as e:
        if type(e).__name__ == "OutOfMemoryError":
            print("CUDA out of memory: giving the task back", file=sys.stderr, flush=True)
            sys.exit(75)
        raise


if __name__ == "__main__":
    main()
