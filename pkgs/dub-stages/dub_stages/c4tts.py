"""Confucius4-TTS (netease-youdao, Apache-2.0) for the voice stage, run in the "tts" environment (transformers 5.22).
Its code is vendored from GitHub at a pinned commit (default.nix: $DUB_C4_SRC = the repo root, holding the
`confuciustts` and `external` packages); weights come from pinned snapshots (./models.py). Why this model: it clones
from a speaker encoder (CAMPPlus style vector + reference mel for the voice, w2v-BERT features as the semantic
prompt) and never continues the reference audio, so an English reference does not carry its pronunciation into the
German line (docs/ai-dubbing.md, "Accent"). Split conditioning: the semantic prompt (prosody, energy, emotion) comes
from the line's own clip, the voice (style vector + mel prompt) from the character's anchor.
Compatibility shims for transformers 5 (the upstream pins 4.52): config attribute names, the attention mask of the
KV-cached generation steps and the beam-search cache reorder; BigVGAN is built from its config and generator file
directly (no hub mixin). Numbers in the text are spelled in the target language (upstream spells them in English
for every language but zh/ja)."""
import os
import sys
import types

import numpy as np
import soundfile as sf

from . import models

# language codes the model takes (upstream LANGUAGE_TOKEN_MAP)
LANGS = {"zh", "en", "ja", "ko", "de", "fr", "es", "id", "it", "th", "pt", "ru", "ms", "vi"}

CFG = dict(
    t2s=dict(num_layers=24, model_dim=1280, num_heads=20, max_text_seq_lens=520, max_semantic_seq_lens=1520,
             vocab_size=32000, semantic_vocab_size=8194, text_embedding_dim=4096, speaker_embedding_dim=1024,
             start_semantic_token=8192, stop_semantic_token=8193),
    s2a=dict(input_size=512, output_size=80, spk_embed_dim=192, semantic_embed_dim=1024, lm_latent_dim=1280,
             estimator_mlp_ratio=3.0),
    sr=22050, n_fft=1024, hop=256, win=1024, n_mels=80,
)


def _src():
    src = os.environ.get("DUB_C4_SRC")
    if not src or not os.path.isdir(os.path.join(src, "confuciustts")):
        raise RuntimeError("Confucius4-TTS source not found ($DUB_C4_SRC)")
    if src not in sys.path:
        sys.path.insert(0, src)
    # bigvgan's utils import matplotlib for plotting only
    import importlib.util
    if importlib.util.find_spec("matplotlib") is not None:
        return
    for n in ("matplotlib", "matplotlib.pylab"):
        if n not in sys.modules:
            m = types.ModuleType(n)
            m.use = lambda *a, **k: None
            sys.modules[n] = m


def _shim(llm):
    """transformers 5: PretrainedConfig wants the standard attribute names; the
    KV-cached steps need an attention mask covering the cache."""
    init = llm.Text2SemanticConfig.__init__

    def cfg_init(self, *a, **k):
        init(self, *a, **k)
        self.num_hidden_layers = getattr(self, "num_layers", 24)
        self.hidden_size = getattr(self, "model_dim", 1280)
        self.num_attention_heads = getattr(self, "num_heads", 20)
    llm.Text2SemanticConfig.__init__ = cfg_init
    import torch

    def prep(self, input_ids, past_key_values=None, attention_mask=None, **kw):
        past = 0
        if past_key_values is not None:
            past = past_key_values.get_seq_length() if hasattr(past_key_values, "get_seq_length") else \
                past_key_values[0][0].shape[-2]
        if past:
            input_ids = input_ids[:, -1:]
        n = past + input_ids.shape[1]
        if attention_mask is None or attention_mask.shape[1] != n:
            attention_mask = torch.ones(input_ids.shape[0], n, dtype=torch.long, device=input_ids.device)
        return {"input_ids": input_ids, "past_key_values": past_key_values, "use_cache": kw.get("use_cache", True),
                "attention_mask": attention_mask}
    llm.Text2Semantic.prepare_inputs_for_generation = prep

    def reorder(past_key_values, beam_idx):
        if hasattr(past_key_values, "reorder_cache"):  # transformers 5 Cache object
            past_key_values.reorder_cache(beam_idx)
            return past_key_values
        return tuple(tuple(s.index_select(0, beam_idx.to(s.device)) for s in layer) for layer in past_key_values)
    llm.Text2Semantic._reorder_cache = staticmethod(reorder)


class C4:
    def __init__(self, device="cuda"):
        _src()
        import safetensors.torch
        import torch
        from transformers import AutoTokenizer, SeamlessM4TFeatureExtractor, Wav2Vec2BertModel
        from confuciustts.llm import llm
        _shim(llm)
        from confuciustts.flow.flow import MaskedDiffWithXvec, MaskedDiffWithXvecConfig
        from confuciustts.frontend.text_normalizer import TextNormalizer
        from external.bigvgan.bigvgan import BigVGAN
        from external.campplus import CAMPPlus
        self.torch = torch
        self.device = torch.device(device)
        main = models.snapshot("c4")
        w2v = models.snapshot("w2vbert", allow_patterns=["*.json", "model.safetensors"])
        self.sample_rate, self.hop = CFG["sr"], CFG["hop"]
        self.normalizer = TextNormalizer()
        self.fe = SeamlessM4TFeatureExtractor.from_pretrained(w2v)
        self.w2v = Wav2Vec2BertModel.from_pretrained(w2v).eval().to(self.device)
        st = torch.load(os.path.join(main, "wav2vec2bert_stats.pt"), map_location="cpu")
        self.sem_mean, self.sem_std = st["mean"].to(self.device), torch.sqrt(st["var"]).to(self.device)
        self.style = CAMPPlus(feat_dim=80, embedding_size=192)
        self.style.load_state_dict(torch.load(models.hub_file("campplus"), map_location="cpu"))
        self.style.eval().to(self.device)
        self.tok = AutoTokenizer.from_pretrained(main)
        cfg = llm.Text2SemanticConfig(**CFG["t2s"])
        self.t2s = llm.Text2Semantic(cfg)
        self.t2s.config.vocab_size = cfg.semantic_vocab_size
        self.t2s.load_state_dict(safetensors.torch.load_file(os.path.join(main, "t2s_model.safetensors"), device="cpu"))
        self.t2s.eval().to(self.device)
        self.s2a = MaskedDiffWithXvec(MaskedDiffWithXvecConfig(**CFG["s2a"]))
        self.s2a.load_state_dict(torch.load(os.path.join(main, "s2a_model.pt"), map_location="cpu"))
        self.s2a.eval().to(self.device)
        bv = models.snapshot("bigvgan", allow_patterns=["config.json", "bigvgan_generator.pt"])
        from external.bigvgan.bigvgan import load_hparams_from_json
        self.voc = BigVGAN(load_hparams_from_json(os.path.join(bv, "config.json")), use_cuda_kernel=False)
        self.voc.load_state_dict(torch.load(os.path.join(bv, "bigvgan_generator.pt"), map_location="cpu")["generator"])
        self.voc.remove_weight_norm()
        self.voc.eval().to(self.device)
        from confuciustts.utils.audio_features import mel_spectrogram
        from confuciustts.utils.text_utils import LANGUAGE_TOKEN_MAP
        self.mel_fn, self.lang_tokens = mel_spectrogram, LANGUAGE_TOKEN_MAP

    def _load(self, path):
        import librosa
        w, sr = sf.read(path, dtype="float32", always_2d=True)
        w = w.mean(1)
        w16 = w if sr == 16000 else librosa.resample(w, orig_sr=sr, target_sr=16000)
        wt = w if sr == self.sample_rate else librosa.resample(w, orig_sr=sr, target_sr=self.sample_rate)
        T = self.torch
        return T.from_numpy(np.ascontiguousarray(w16))[None], T.from_numpy(np.ascontiguousarray(wt))[None]

    def semantic(self, path):
        """w2v-BERT layer-17 features of a clip: the T2S prompt (prosody, energy)."""
        w16, _ = self._load(path)
        x = self.fe(w16.squeeze(0).numpy(), sampling_rate=16000, return_tensors="pt")
        am = x.get("attention_mask")
        with self.torch.inference_mode():
            o = self.w2v(input_features=x["input_features"].to(self.device),
                         attention_mask=am.to(self.device) if am is not None else None, output_hidden_states=True)
        return (o.hidden_states[17] - self.sem_mean) / self.sem_std

    def voice(self, path):
        """(style vector, reference mel) of a clip: the voice of the S2A stage."""
        import torchaudio
        w16, wt = self._load(path)
        fb = torchaudio.compliance.kaldi.fbank(w16, num_mel_bins=80, sample_frequency=16000, dither=0.0)
        fb = fb - fb.mean(dim=0, keepdim=True)
        with self.torch.inference_mode():
            s = self.style(fb.unsqueeze(0).to(self.device))
            mel = self.mel_fn(wt.to(self.device).float(), sample_rate=self.sample_rate, n_fft=CFG["n_fft"],
                              hop_length=self.hop, win_length=CFG["win"], n_mels=CFG["n_mels"], fmin=0, fmax=None)
        return s, mel.transpose(1, 2).contiguous()

    # the S2A stage's length is free (upstream: 1.72 mel frames per semantic
    # token); a take longer than its slot is compressed toward the slot, at
    # most to this share of its natural length (measured on the Batman
    # scene: 0.75 brings takes from 1.19x to 1.0x the slot with no loss in
    # accent, CER or arousal; forcing the slot outright hurt CER, 0.07->0.15).
    # Keep it >= 1/1.72 (0.58): every semantic token keeps >= 1 mel frame
    MIN_RATE = 0.75

    def condition(self, sem):
        """The T2S condition vector of a semantic prompt (what the speaker
        encoder pools the prompt into: delivery AND the prompt's language)."""
        with self.torch.inference_mode():
            return self.t2s.speaker_encoder(sem).float()

    def synth(self, text, lang, sem, voice, duration=None, shift=None):
        """One take (mono float32, self.sample_rate). Upstream defaults: beam 3 with sampling, repetition penalty 10,
        25 flow steps, CFG 0.7. duration: the slot in seconds (None: natural length). shift: a vector added to the
        T2S condition (accent_shift(): moves an English prompt's condition to native target-language speech)."""
        T = self.torch
        style, mel = voice
        text = normalize(self.normalizer, text, lang)
        if text and text[-1] not in ".!?…。！？":
            text += "."  # like upstream's segmenter: the model was trained on closed sentences
        prompt = f"You are a helpful assistant. {self.lang_tokens.get(lang, lang)}:{text}"
        ids = self.tok.encode(prompt, return_tensors="pt").to(self.device)
        enc = self.t2s.speaker_encoder
        if shift is not None:
            fwd = enc.forward
            sh = T.as_tensor(shift, device=self.device)

            def shifted(x, *a, **k):
                # add the shift, keep the condition's norm (activation steering, arXiv 2603.05977; measured
                # against the plain add: same accent, likeness +0.01 ECAPA, WER lower). generate() calls the
                # encoder once per take (store_conditioning) and decodes from that cached condition.
                y = fwd(x, *a, **k)
                n0 = y.norm(dim=-1, keepdim=True)
                y = y + sh.to(y.dtype).reshape(1, -1)
                return y * (n0 / y.norm(dim=-1, keepdim=True).clamp_min(1e-6))
            enc.forward = shifted
        try:
            with T.inference_mode():
                out = self.t2s.generate(text_inputs=ids, condition_vector=sem, max_length=1520, num_beams=3,
                                        do_sample=True, top_p=0.8, top_k=30, temperature=0.8, repetition_penalty=10.0,
                                        early_stopping=True, return_latent=True)
        finally:
            if shift is not None:
                del enc.forward   # back to the class's forward
        with T.inference_mode():
            codes, lat = out["semantic_codes"], out["latent"]
            n = target_frames(codes.shape[1], duration, self.sample_rate, self.hop, self.MIN_RATE)
            m = self.s2a.inference(semantic_token=codes, lm_latent=lat, prompt_feat=mel, embedding=style,
                                   target_feat_len=T.tensor([n], device=self.device),
                                   n_timesteps=25, inference_cfg_rate=0.7)
            a = self.voc(m.float()).squeeze()
        return a.float().cpu().numpy()


def spell_numbers(text, lang):
    """Digits left in a line as words of the target language (num2words).
    Upstream's normaliser handles zh/ja and otherwise spells numbers in
    ENGLISH (inflect), which a German line must never get. Only a fallback:
    the translation writes numbers as words itself (llm.STYLE), which
    gets ordinals and years right."""
    import re
    from num2words import num2words

    def say(n):
        try:
            return num2words(n, lang=lang)
        except Exception:
            return str(n)

    def say_ord(n):
        try:
            return num2words(n, lang=lang, to="ordinal")
        except Exception:
            return str(n)
    if lang == "de":
        text = text.replace("%", " Prozent").replace("€", " Euro")
        text = re.sub(r"\b(\d{1,2}):(\d{2})\b(\s+Uhr\b)?", lambda m: f"{int(m.group(1))} Uhr {int(m.group(2)) or ''}",
                      text)
        # thousands with a dot ("1.500"), decimals with a comma or a dot
        text = re.sub(r"\b\d{1,3}(?:[.,]\d{3}){2,}\b|\b\d{1,3}\.\d{3}\b",
                      lambda m: re.sub(r"[.,]", "", m.group(0)), text)
        text = re.sub(r"\b(\d+)[,.](\d+)\b", lambda m: say(float(f"{m.group(1)}.{m.group(2)}")), text)
        # "am 3. Mai", "der 2. Weltkrieg": a number with a dot before a
        # capitalised word is an ordinal (inflection left to the model)
        text = re.sub(r"\b(\d+)\.(?=\s+[A-ZÄÖÜ])", lambda m: say_ord(int(m.group(1))) + " ", text)
    else:
        text = re.sub(r"\b(\d+)\.(\d+)\b", lambda m: say(float(m.group(0))), text)
    return re.sub(r"\d+", lambda m: say(int(m.group(0))), text)


def normalize(normalizer, text, lang):
    """Upstream's text normaliser for zh/ja/en, numbers in the target
    language for every other language (whitespace tidied like upstream)."""
    if lang in ("zh", "ja", "en"):
        return normalizer.normalize(text, language=lang)
    import re
    return re.sub(r"\s+([,.!?;:])", r"\1", re.sub(r"\s+", " ", spell_numbers(text, lang))).strip()


def target_frames(tokens, duration, sr, hop, min_rate):
    """Mel frames for the S2A stage: the natural length (1.72 frames per
    token), compressed toward the slot `duration` but to no less than
    min_rate of the natural length; never stretched."""
    nat = int(tokens * 1.72)
    if not duration:
        return nat
    slot = int(duration * sr / hop)
    return nat if nat <= slot else max(slot, int(nat * min_rate))
