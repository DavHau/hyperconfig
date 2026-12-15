"""The models of the audit (GPU on vit, CPU works too, slowly). None of
them is a model the pipeline picks takes with (that is WavLM-ECAPA
seed-tts-eval in dub_stages.gpu_front): an audit that shared the
selector's embedding would be blind to exactly what the selector
optimises.

  vad      Silero VAD (pip silero-vad, model in the package)
  speaker  SpeechBrain ECAPA-TDNN trained on VoxCeleb
           (speechbrain/spkrec-ecapa-voxceleb), 192-d
  lid      SpeechBrain ECAPA VoxLingua107 language ID
           (speechbrain/lang-id-voxlingua107-ecapa): P(en | audio)
  whisper  Whisper large-v3 language ID: P(en) over the language tokens

Weights at pinned revisions into $DUB_BENCH_HF (default
/var/lib/dub-bench/hf); features are cached per track and window in
<audit>/features-<track>.json, so a rerun with other thresholds is
instant. One model on the card at a time; the caller holds the GPU
lock."""
import json
import os

import numpy as np

PINS = {
    "speaker": ("speechbrain/spkrec-ecapa-voxceleb", "0f99f2d0ebe89ac095bcc5903c4dd8f72b367286"),
    "lid": ("speechbrain/lang-id-voxlingua107-ecapa", "0253049ae131d6a4be1c4f0d8b0ff483a0f8c8e9"),
    "whisper": ("openai/whisper-large-v3", "06f233fe06e710322aca913c1bc4249a0d71fce1"),
}
SR = 16000


def hf_home():
    return os.environ.get("DUB_BENCH_HF", "/var/lib/dub-bench/hf")


def snapshot(name):
    from huggingface_hub import snapshot_download
    repo, rev = PINS[name]
    pats = ["*.json", "*.yaml", "*.ckpt", "*.txt", "*.safetensors", "*.tiktoken", "tokenizer*", "*.model"]
    if name == "whisper":
        pats = ["*.json", "*.txt", "model.safetensors", "tokenizer*", "*.tiktoken"]
    return snapshot_download(repo, revision=rev, cache_dir=os.path.join(hf_home(), "hub"), allow_patterns=pats)


def device():
    import torch
    if torch.cuda.is_available() and os.environ.get("DUB_BENCH_CPU") != "1":
        return "cuda"
    torch.set_num_threads(max(1, (os.cpu_count() or 2) // 2))
    return "cpu"


def load16(path):
    import soundfile as sf
    x, sr = sf.read(path, dtype="float32", always_2d=True)
    x = x.mean(1)
    if sr != SR:
        import librosa
        x = librosa.resample(x, orig_sr=sr, target_sr=SR).astype(np.float32)
    return x


def vad(x, threshold=0.5):
    """Speech intervals (s) of a 16 kHz mono signal."""
    import torch
    from silero_vad import get_speech_timestamps, load_silero_vad
    m = load_silero_vad()
    ts = get_speech_timestamps(torch.from_numpy(x), m, sampling_rate=SR, threshold=threshold,
                               min_speech_duration_ms=150, min_silence_duration_ms=200, speech_pad_ms=30)
    return [(round(t["start"] / SR, 3), round(t["end"] / SR, 3)) for t in ts]


def gather(x, iv, pad=0.05):
    """The samples of x inside the intervals, concatenated."""
    parts = [x[max(0, int((s - pad) * SR)):int((e + pad) * SR)] for s, e in iv]
    return np.concatenate(parts) if parts else np.zeros(0, np.float32)


class Speaker:
    def __init__(self):
        import torch
        from speechbrain.inference.speaker import EncoderClassifier
        self.torch = torch
        self.m = EncoderClassifier.from_hparams(source=snapshot("speaker"),
                                                savedir=os.path.join(hf_home(), "sb", "spkrec"),
                                                run_opts={"device": device()})

    def __call__(self, a):
        with self.torch.inference_mode():
            e = self.m.encode_batch(self.torch.from_numpy(a.astype(np.float32))[None].to(self.m.device))
        e = e.squeeze().float().cpu().numpy()
        return e / (np.linalg.norm(e) + 1e-9)


class Lid:
    def __init__(self):
        import torch
        from speechbrain.inference.classifiers import EncoderClassifier
        self.torch = torch
        self.m = EncoderClassifier.from_hparams(source=snapshot("lid"), savedir=os.path.join(hf_home(), "sb", "lid"),
                                                run_opts={"device": device()})
        labs = self.m.hparams.label_encoder.ind2lab
        self.idx = {str(v).split(":")[0].strip(): k for k, v in labs.items()}

    def __call__(self, a):
        with self.torch.inference_mode():
            out = self.m.classify_batch(self.torch.from_numpy(a.astype(np.float32))[None].to(self.m.device))
        lp = out[0].squeeze().float()
        p = self.torch.softmax(lp, 0) if lp.max() > 0 or lp.min() < -50 else lp.exp()
        p = (p / p.sum()).cpu().numpy()
        return {k: float(p[self.idx[k]]) for k in ("en", "de") if k in self.idx}


class Whisper:
    def __init__(self):
        import torch
        from transformers import WhisperForConditionalGeneration, WhisperProcessor
        self.torch = torch
        d = snapshot("whisper")
        self.p = WhisperProcessor.from_pretrained(d)
        dt = torch.float16 if device() == "cuda" else torch.float32
        self.m = WhisperForConditionalGeneration.from_pretrained(d, dtype=dt).to(device()).eval()
        tok = self.p.tokenizer
        self.sot = tok.convert_tokens_to_ids("<|startoftranscript|>")
        self.langs = {t[2:-2]: i for t, i in tok.get_vocab().items()
                      if t.startswith("<|") and t.endswith("|>") and 2 <= len(t) - 4 <= 3 and t[2:-2].isalpha()
                      and t[2:-2].islower()}
        self.ids = torch.tensor(list(self.langs.values()))
        self.names = list(self.langs)

    def __call__(self, a):
        t = self.torch
        f = self.p(a[:30 * SR], sampling_rate=SR, return_tensors="pt").input_features.to(self.m.device, self.m.dtype)
        with t.inference_mode():
            lg = self.m(input_features=f, decoder_input_ids=t.tensor([[self.sot]], device=self.m.device)).logits[0, -1]
        p = t.softmax(lg.float()[self.ids.to(lg.device)], 0).cpu().numpy()
        d = dict(zip(self.names, p.tolist()))
        return {"en": d.get("en", 0.0), "de": d.get("de", 0.0)}

    def transcribe(self, a, lang="de"):
        """The German text of a line (the official dub's, for the accent
        judge, which scores the pronunciation of a known text)."""
        f = self.p(a[:30 * SR], sampling_rate=SR, return_tensors="pt").input_features.to(self.m.device, self.m.dtype)
        with self.torch.inference_mode():
            g = self.m.generate(input_features=f, language=lang, task="transcribe", max_new_tokens=160)
        return self.p.tokenizer.batch_decode(g, skip_special_tokens=True)[0].strip()


def track_features(path, windows, cache_path, models=("speaker", "lid", "whisper"), min_s=1.0, log=print):
    """VAD over the whole track, then per window (line) the speech inside
    it: seconds, level, speaker embedding and language scores (lines with
    >= min_s s of speech). Cached in cache_path keyed by the windows."""
    from . import analysis as A
    old = None
    if os.path.exists(cache_path):
        with open(cache_path) as f:
            old = json.load(f)
    key = {k: [round(a, 3), round(b, 3)] for k, (a, b) in windows.items()}
    if old and old.get("windows") == key and old.get("models") == list(models) and old.get("mtime") == os.path.getmtime(path):
        return old
    x = load16(path)
    speech = vad(x)
    rows = {}
    for lid, (lo, hi) in windows.items():
        iv = A.speech_in(speech, lo, hi)
        seg = gather(x, iv)
        rows[lid] = dict(speech_s=round(A.total(iv), 3), level_db=round(A.rms_db(seg), 1) if len(seg) else -120.0,
                         first=iv[0][0] if iv else None, last=iv[-1][1] if iv else None)
    for name in models:
        if name == "accent":  # the accent judge runs on its own (accent.track_scores), with the line texts
            continue
        M = {"speaker": Speaker, "lid": Lid, "whisper": Whisper, "asr": Whisper}[name]()
        for lid, (lo, hi) in windows.items():
            if rows[lid]["speech_s"] < min_s:
                continue
            seg = gather(x, A.speech_in(speech, lo, hi))
            if name == "asr":
                rows[lid]["asr_text"] = M.transcribe(seg)
                continue
            v = M(seg)
            if name == "speaker":
                rows[lid]["emb"] = [round(float(z), 5) for z in v]
            elif name == "lid":
                rows[lid]["p_en"], rows[lid]["p_de"] = round(v.get("en", 0), 4), round(v.get("de", 0), 4)
            else:
                rows[lid]["w_en"], rows[lid]["w_de"] = round(v["en"], 4), round(v["de"], 4)
        del M
        try:
            import torch
            torch.cuda.empty_cache()
        except Exception:
            pass
        log(f"  {os.path.basename(path)}: {name} done")
    out = dict(windows=key, models=list(models), mtime=os.path.getmtime(path), duration=round(len(x) / SR, 3),
               speech=speech, rows=rows)
    tmp = cache_path + ".part"
    with open(tmp, "w") as f:
        json.dump(out, f)
    os.replace(tmp, cache_path)
    return out


def score_clips(paths, models=("speaker", "lid", "whisper"), min_s=0.5):
    """The same features for standalone clips (calibration sets):
    {path: {speech_s, emb, p_en, w_en}}."""
    from . import analysis as A
    xs = {}
    for p in paths:
        x = load16(p)
        iv = vad(x)
        xs[p] = (gather(x, iv), A.total(iv))
    out = {p: dict(speech_s=round(s, 3)) for p, (_, s) in xs.items()}
    for name in models:
        M = {"speaker": Speaker, "lid": Lid, "whisper": Whisper}[name]()
        for p, (seg, s) in xs.items():
            if s < min_s:
                continue
            v = M(seg)
            if name == "speaker":
                out[p]["emb"] = [round(float(z), 5) for z in v]
            elif name == "lid":
                out[p]["p_en"] = round(v.get("en", 0), 4)
            else:
                out[p]["w_en"] = round(v["en"], 4)
        del M
    return out
