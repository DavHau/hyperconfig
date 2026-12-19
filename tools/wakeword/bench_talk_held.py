#!/usr/bin/env python3
"""Room talk by voices in NO training set (the held-out API voices and the 4
held-out Thai voices), for a fair chatter false-accept test: the other API
voices say "Hey Diggi" in hey_diggi's positives, so their talk can score high
for voice identity alone.

  bench_talk_held.py <clips_dir>   -> <clips_dir>/talk_held/*.wav
"""
import pathlib, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import bench_clips as bc  # noqa: E402

out = pathlib.Path(sys.argv[1]) / "talk_held"
TH_HELD = ["wayu_thai/f_young_clear", "wayu_thai/f_mid_warm", "wayu_thai/m_young_clear", "wayu_thai/f_elderly_soft"]
for lang, sents in bc.TALK.items():
    vs = TH_HELD if lang == "th" else [v for v in bc.HELD if (lang == "en" or v.startswith("supertonic"))]
    for i, t in enumerate(sents):
        for vid in vs:
            bc.save(out / f"{lang}_{vid.replace('/', '-')}__{i}.wav", t, lang, vid)
print("talk-held-done", flush=True)
