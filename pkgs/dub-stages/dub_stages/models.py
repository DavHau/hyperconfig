"""Model pins and resolution. Every Hugging Face model is fetched at its
pinned revision into $HF_HOME on first use (snapshot_download), the BandIt
checkpoint from Zenodo by its sha256. Override a pin with a JSON file in
$DUB_MODEL_PINS: {"name": {"repo": .., "revision": ..}}."""
import hashlib
import json
import os
import urllib.request

PINS = {
    "diar": {"repo": "nvidia/Nemotron-3-Diarization", "revision": "52a432672732425e4c19765b9fec9b5810e6f4ba"},
    "asr": {"repo": "Qwen/Qwen3-ASR-1.7B-hf", "revision": "bcd2b5b7f32b480ab5790554cfa8347f246a14f3"},
    "aligner": {"repo": "Qwen/Qwen3-ForcedAligner-0.6B-hf", "revision": "c07281df297b9905d24a508279258cccf987a064"},
    "sim": {"repo": "bezzam/wavlm_large_finetune_seed_tts_eval", "revision": "f127f699a44abb1c6e05f03522bd1b8c48be3184",
            "file": "wavlm_large_finetune.pth",
            "sha256": "51f07e3b94d9e0262a6a675ef5a087be3dd09e8c62e9d886827f44f82fe7f94b"},
    "wavlm": {"repo": "microsoft/wavlm-large", "revision": "c1423ed94bb01d80a3f5ce5bc39f6026a0f4828c"},
    "omnivoice": {"repo": "k2-fsa/OmniVoice", "revision": "3fc979d1cd72492cd679c5ac2611e0d7ac047ba1"},
    "voxcpm": {"repo": "openbmb/VoxCPM2", "revision": "7936080b41163874f38610f46f438e2c0757f9fd"},
    "voxcpm-th": {"repo": "dubbing-ai/SiangTTS-VoxCPM2-Thai-LoRA", "revision": "7629a2421954ade454b9b46853aeddadbabec711"},
    # Confucius4-TTS (recipe N): the model, its semantic encoder, style encoder and vocoder
    "c4": {"repo": "netease-youdao/Confucius4-TTS", "revision": "36b10dd6ff5026e333123bda5f6366de27c8b7a1"},
    "w2vbert": {"repo": "facebook/w2v-bert-2.0", "revision": "da985ba0987f70aaeb84a80f2851cfac8c697a7b"},
    "bigvgan": {"repo": "nvidia/bigvgan_v2_22khz_80band_256x", "revision": "633ff708ed5b74903e86ff1298cf4a98e921c513"},
    "campplus": {"repo": "funasr/campplus", "revision": "e4b6ede7ce16997aff4ae69fbca1f0175e2afede",
                 "file": "campplus_cn_common.bin",
                 "sha256": "3388cf5fd3493c9ac9c69851d8e7a8badcfb4f3dc631020c4961371646d5ada8"},
}
BANDIT = {
    "url": "https://zenodo.org/records/12701995/files/checkpoint-eng.ckpt?download=1",
    "sha256": "3d14c48399ddb42be6fca6c316adc1b7d67d0e648e4e937359811aa6fa8b8cd2",
    "file": "bandit-v2-checkpoint-eng.ckpt",
}


def pins():
    p = dict(PINS)
    f = os.environ.get("DUB_MODEL_PINS")
    if f:
        with open(f) as fh:
            for k, v in json.load(fh).items():
                p[k] = dict(p.get(k, {}), **v)
    return p


def snapshot(name, **kw):
    """Local directory of a pinned model snapshot (downloads if absent)."""
    from huggingface_hub import snapshot_download
    p = pins()[name]
    try:
        return snapshot_download(p["repo"], revision=p["revision"], local_files_only=True, **kw)
    except Exception:
        return snapshot_download(p["repo"], revision=p["revision"], **kw)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 22), b""):
            h.update(b)
    return h.hexdigest()


def hub_file(name):
    """One pinned file of a repo, sha256-checked when the pin has one."""
    from huggingface_hub import hf_hub_download
    p = pins()[name]
    try:
        path = hf_hub_download(p["repo"], p["file"], revision=p["revision"], local_files_only=True)
    except Exception:
        path = hf_hub_download(p["repo"], p["file"], revision=p["revision"])
    if p.get("sha256") and sha256(path) != p["sha256"]:
        raise RuntimeError(f"{p['repo']}/{p['file']}: checksum mismatch")
    return path


def bandit_checkpoint():
    """The BandIt v2 (DnR v3, English) checkpoint, from Zenodo, sha256-checked."""
    d = os.path.join(os.environ.get("HF_HOME", os.path.expanduser("~/.cache/huggingface")), "dub-models")
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, BANDIT["file"])
    if os.path.exists(path):
        return path
    tmp = path + ".part"
    with urllib.request.urlopen(BANDIT["url"], timeout=120) as r, open(tmp, "wb") as f:
        while True:
            b = r.read(1 << 20)
            if not b:
                break
            f.write(b)
    if sha256(tmp) != BANDIT["sha256"]:
        os.unlink(tmp)
        raise RuntimeError("BandIt checkpoint: checksum mismatch")
    os.replace(tmp, path)
    return path
