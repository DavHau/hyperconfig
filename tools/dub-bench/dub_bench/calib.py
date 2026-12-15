"""Calibration sets and validation of the detector without Dave.

accent-cal: German lines of the section (the translation's final texts)
spoken by an English-only voice (Piper en_US lessac: English phonemes for
German text = a strong English accent) and by a German Piper voice
(thorsten), scored like every audited line; audit --accent-cal uses the
accented median to place the accent threshold, and the AUC says whether
the score separates accented from native German at all.

validate: (a) the clean track judged against itself, (b) synthetic faults
(./inject.py) injected into it, recall per fault type and false alarms."""
import json
import os
import tempfile

import numpy as np

from . import analysis as A

PIPER_REV = "58a8b9408e89ae616f72cdef2df05ebce43aa58d"
PIPER = {"en": "en/en_US/lessac/medium/en_US-lessac-medium.onnx", "de": "de/de_DE/thorsten/medium/de_DE-thorsten-medium.onnx"}


def piper_model(lang):
    from huggingface_hub import hf_hub_download
    from .features import hf_home
    p = None
    for f in (PIPER[lang], PIPER[lang] + ".json"):
        p0 = hf_hub_download("rhasspy/piper-voices", f, revision=PIPER_REV, cache_dir=os.path.join(hf_home(), "hub"))
        p = p or p0
    return p


def german_texts(run_dir, n, min_words=5):
    with open(os.path.join(run_dir, "lines.json")) as f:
        L = json.load(f)
    t = [(l.get("final_text") or l.get("text") or "").strip() for l in L]
    t = [x for x in t if len(x.split()) >= min_words]
    step = max(1, len(t) // max(1, n))
    return t[::step][:n]


def accent_cal(run_dir, out, n=12):
    from . import features as F
    from .inject import piper
    texts = german_texts(run_dir, n)
    res = {}
    with tempfile.TemporaryDirectory() as td:
        paths = {"accented": [], "native": []}
        for lang, kind in (("en", "accented"), ("de", "native")):
            m = piper_model(lang)
            for k, t in enumerate(texts):
                p = os.path.join(td, f"{kind}-{k}.wav")
                piper(t, m, p)
                paths[kind].append(p)
        sc = F.score_clips(paths["accented"] + paths["native"], models=("lid", "whisper"))
        for kind, ps in paths.items():
            rows = [sc[p] for p in ps]
            res[kind] = {"p_en": [r.get("p_en") for r in rows], "w_en": [r.get("w_en") for r in rows],
                         "mean": [float(np.mean([r[k] for k in ("p_en", "w_en") if r.get(k) is not None]))
                                  if any(r.get(k) is not None for k in ("p_en", "w_en")) else None for r in rows]}
    res["texts"] = texts
    res["auc"] = {k: A.auc(res["native"][k], res["accented"][k]) for k in ("p_en", "w_en", "mean")}
    res["voices"] = {k: f"rhasspy/piper-voices@{PIPER_REV[:8]}:{v}" for k, v in PIPER.items()}
    with open(out, "w") as f:
        json.dump(res, f, indent=1)
    for k in ("p_en", "w_en", "mean"):
        a = [x for x in res["accented"][k] if x is not None]
        nn = [x for x in res["native"][k] if x is not None]
        print(f"{k}: accented median {np.median(a):.3f}, native(piper de) median {np.median(nn):.3f}, AUC {res['auc'][k]}")
    return res


def validate(run_dir, out, clean=None, n_per=4, seed=1, donor=None, accent_cal=None):
    """(a) clean judged as ours, calibrated on itself; (b) faults injected
    into the clean track, recall per fault type; flags of the clean audit
    on the same line and issue do not count as found."""
    from . import audit as AU
    from .inject import inject, recall
    run_dir, out = os.path.abspath(run_dir), os.path.abspath(out)
    clean = clean or (os.path.join(run_dir, "ref-vocals.flac") if os.path.exists(os.path.join(run_dir, "ref-vocals.flac"))
                      else os.path.join(run_dir, "dialogue.flac"))
    os.makedirs(out, exist_ok=True)
    a0 = AU.audit(run_dir, os.path.join(out, "clean"), reference=clean, as_ours=clean, reel=False,
                  accent_cal=accent_cal, label="clean track vs itself (a)")
    with open(os.path.join(run_dir, "lines.json")) as f:
        lines = [l for l in json.load(f) if l["end"] > l["start"]]
    for l in lines:
        l["speaker"] = l.get("speaker") or "?"
    tag = os.path.basename(clean).rsplit(".", 1)[0]
    with open(os.path.join(run_dir, "features", f"ours-{tag}.json")) as f:
        fc = json.load(f)
    piper_en = None
    try:
        piper_en = piper_model("en")
    except Exception as e:
        print(f"no Piper voice, accent faults skipped: {e!r}")
    fd = os.path.join(out, "faulty")
    truth = inject(clean, lines, fc["rows"], fc["speech"], fd, n_per=n_per, seed=seed, piper_en=piper_en, donor=donor)
    # the faulty track speaks the clean track's words (its Whisper text, from the clean audit's reference
    # features), except the re-synthesised accent lines, which say our translation
    with open(os.path.join(run_dir, "features", f"ref-{tag}.json")) as f:
        ref_rows = json.load(f)["rows"]
    spoken = {i: (ref_rows.get(i) or {}).get("asr_text") or "" for i in ref_rows}
    by_id = {l["id"]: l for l in lines}
    for t in truth:
        if t["fault"] == "accent":
            spoken[t["line"]] = by_id[t["line"]].get("final_text") or by_id[t["line"]].get("text") or ""
    a1 = AU.audit(run_dir, os.path.join(out, "faults"), reference=clean, as_ours=os.path.join(fd, "faulty.flac"),
                  reel=False, accent_cal=accent_cal, label="clean track with injected faults (b)", text_override=spoken)
    base = {(f.get("line"), f["issue"]) for f in a0["flags"]}
    new = [f for f in a1["flags"] if (f.get("line"), f["issue"]) not in base]
    rec, extra = recall(truth, new)
    rec_all, _ = recall(truth, a1["flags"])
    clean_flags = [f for f in a0["flags"] if f["issue"] != "missing-minor"]
    n = len(lines)
    res = dict(clean=clean, n_lines=n, clean_flags={k: v[0] for k, v in A.rates(clean_flags, n).items()},
               clean_flag_rate=round(len({f.get('line') for f in clean_flags}) / max(1, n), 3),
               recall={k: f"{a}/{b}" for k, (a, b) in rec.items()},
               recall_incl_preexisting={k: f"{a}/{b}" for k, (a, b) in rec_all.items()},
               new_false_alarms=len(extra), truth=truth)
    with open(os.path.join(out, "validate.json"), "w") as f:
        json.dump(res, f, indent=1)
    md = ["# detector validation", "", f"clean track: `{clean}` ({n} lines)", "",
          "(a) clean track judged by the same rules: " + ", ".join(f"{k} {v}" for k, v in res["clean_flags"].items())
          + f" (lines with any flag: {res['clean_flag_rate']:.1%})", "",
          "(b) injected faults found (new flags of an expected issue on the faulty line):", "",
          "| fault | found | expected issues |", "|---|---|---|"]
    from .inject import EXPECT
    for k, v in res["recall"].items():
        md.append(f"| {k} | {v} | {', '.join(sorted(EXPECT[k]))} |")
    md += ["", f"new flags on clean lines after injection (false alarms): {len(extra)}", ""]
    with open(os.path.join(out, "validate.md"), "w") as f:
        f.write("\n".join(md))
    print("\n".join(md))
    return res
