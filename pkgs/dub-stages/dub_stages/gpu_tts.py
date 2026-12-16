"""The voice-take generators, run in the "tts" environment (transformers
5.22.2): OmniVoice (k2-fsa, duration-targeted), VoxCPM2 (openbmb; plus
the SiangTTS Thai LoRA for Thai) and Confucius4-TTS (netease-youdao,
./c4tts.py: speaker-encoder cloning, no accent carried over from the
reference). The actor's own line from the vocals stem is the clone
reference (./plan.py ref_lines) or, in recipes A/N, the character's anchor.
One model per process (the card holds one at a time); every finished take
is a file, so a stopped run resumes.
Usage: python -m dub_stages.gpu_tts <omni|vox|conf> <jobs.json>
jobs: {lang, takes: [{out, text, ref, ref_text, duration, seed[, mode,
timbre, prompt]}]} (duration null: the model's own estimate; mode: VoxCPM2
"cont" (default) or "ref", timbre: VoxCPM2's isolated reference, see vox();
prompt: Confucius4's prosody clip, see conf())"""
import json
import os
import sys
import time

import numpy as np
import soundfile as sf

from . import models, plan


def progress(p, msg=""):
    print(f"progress {max(0.0, min(1.0, p)):.4f} {msg}", flush=True)


def omni(lang):
    import torch
    from omnivoice import OmniVoice
    m = OmniVoice.from_pretrained(models.snapshot("omnivoice"), device_map="cuda:0", dtype=torch.float16)
    cache = {}

    def synth(t):
        if t["ref"] not in cache:
            w, sr = sf.read(t["ref"], dtype="float32")
            cache.clear()
            cache[t["ref"]] = m.create_voice_clone_prompt((torch.from_numpy(w)[None], sr), t["ref_text"])
        with torch.inference_mode():
            a = m.generate(text=t["text"], language=plan.LANG_NAMES.get(lang, lang), voice_clone_prompt=cache[t["ref"]],
                           num_step=32, duration=t["duration"])[0]
        a = a.cpu().float().numpy() if torch.is_tensor(a) else a
        return np.asarray(a, np.float32).squeeze(), m.sampling_rate
    return synth


def vox(lang):
    import torch
    from voxcpm import VoxCPM
    kw = {}
    if lang == "th":
        from voxcpm.model.voxcpm2 import LoRAConfig
        ld = models.snapshot("voxcpm-th")
        with open(os.path.join(ld, "lora_config.json")) as f:
            kw = dict(lora_config=LoRAConfig(**json.load(f)["lora_config"]), lora_weights_path=ld)
    v = VoxCPM.from_pretrained(models.snapshot("voxcpm"), load_denoiser=False, optimize=False, **kw)
    tm = v.tts_model
    cfg = 2.5 if lang == "th" else 2.0
    cache = {}

    def synth(t):
        # "ultimate cloning": the reference as prompt continuation + reference
        # (mode "cont", recipe H and the target-language anchors), or as an
        # isolated reference only (mode "ref": its language and prosody are
        # not continued)
        key = (t["ref"], t.get("mode", "cont"), t.get("timbre"))
        if key not in cache:
            cache.clear()
            if key[1] == "ref":
                cache[key] = tm.build_prompt_cache(reference_wav_path=t.get("timbre") or t["ref"])
            else:
                # timbre: a separate isolated reference (the character's
                # English anchor) next to a target-language prompt
                cache[key] = tm.build_prompt_cache(prompt_text=t["ref_text"], prompt_wav_path=t["ref"],
                                                   reference_wav_path=t.get("timbre") or t["ref"])
        r = tm._generate_with_prompt_cache(target_text=t["text"], prompt_cache=cache[key], min_len=2, max_len=4096,
                                           inference_timesteps=10, cfg_value=cfg, retry_badcase=True,
                                           retry_badcase_max_times=3, retry_badcase_ratio_threshold=6.0,
                                           streaming=False)
        wav = next(r)[0]
        r.close()
        return wav.squeeze().float().cpu().numpy(), tm.sample_rate
    return synth


def conf(lang):
    """Confucius4-TTS (./c4tts.py): the voice from `ref` (the character's
    anchor), prosody and energy from `prompt` (the line's own clip).
    shift (a take key, recipe S): alpha of the accent shift (./accent_shift.py)
    added to the T2S condition, so an English prompt carries its delivery
    but not its English pronunciation into the German tokens. min_rate: the
    S2A compression floor (c4tts.C4.MIN_RATE)."""
    from . import accent_shift, c4tts
    if lang not in c4tts.LANGS:
        raise RuntimeError(f"Confucius4-TTS has no language {lang!r}")
    m = c4tts.C4()
    voices, sems = {}, {}
    vec = {}

    def synth(t):
        if t["ref"] not in voices:
            if len(voices) > 32:
                voices.clear()
            voices[t["ref"]] = m.voice(t["ref"])
        p = t.get("prompt") or t["ref"]
        if p not in sems:
            if len(sems) > 64:
                sems.clear()
            sems[p] = m.semantic(p)
        sh = None
        if t.get("shift"):
            if lang not in vec:
                vec[lang] = accent_shift.vector(lang)
            if vec[lang] is None:
                raise RuntimeError(f"no accent shift vector for {lang!r}")
            sh = float(t["shift"]) * vec[lang]
        m.MIN_RATE = float(t.get("min_rate") or c4tts.C4.MIN_RATE)
        return m.synth(t["text"], lang, sems[p], voices[t["ref"]], t.get("duration"), shift=sh), m.sample_rate
    return synth


def main():
    backend, jobs_path = sys.argv[1], sys.argv[2]
    with open(jobs_path) as f:
        J = json.load(f)
    todo = [t for t in J["takes"] if not os.path.exists(t["out"])]
    if not todo:
        return
    import torch
    try:
        synth = {"omni": omni, "vox": vox, "conf": conf}[backend](J["lang"])
        t0 = time.time()
        failed = 0
        for n, t in enumerate(todo):
            torch.manual_seed(t["seed"])
            try:
                a, sr = synth(t)
            except torch.OutOfMemoryError:
                raise
            except Exception as e:
                print(f"take failed ({os.path.basename(t['out'])}): {e!r}"[:400], file=sys.stderr, flush=True)
                failed += 1
                # a broken CUDA context fails every later take: stop, cache nothing
                if "CUDA" in repr(e) or type(e).__name__ == "AcceleratorError":
                    sys.exit(1)
                if failed > max(3, (n + 1) // 5):
                    print(f"{failed} of {n + 1} takes failed: giving up", file=sys.stderr, flush=True)
                    sys.exit(1)
                # a text this backend can't say: an empty take, scored as unusable
                a, sr = np.zeros(0, np.float32), 24000
            tmp = t["out"] + ".part.wav"
            sf.write(tmp, a, sr)
            os.replace(tmp, t["out"])
            if n % 5 == 4 or n == len(todo) - 1:
                progress((n + 1) / len(todo), f"{backend} {n + 1}/{len(todo)} takes ({time.time() - t0:.0f}s)")
    except torch.OutOfMemoryError:
        print("CUDA out of memory: giving the task back", file=sys.stderr, flush=True)
        sys.exit(75)


if __name__ == "__main__":
    main()
