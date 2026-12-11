#!/usr/bin/env python3
"""Run as an agent with its HERMES_HOME: hermes' own transcribe_audio (the configured provider)
on ./<lang>.ogg; asserts the provider is openai (the shared server), the language-appropriate
error rate (WER for en/de, CER for th) is under a loose bound, and prints the numbers."""
import json, os, re, sys, unicodedata

D = sys.argv[1]
from speech.transcription.transcriber import transcribe_audio  # noqa: E402  (hermes v1; was tools.transcription_tools)

# Loose bounds: large-v3-turbo scored 0.06 / 0.13 / 0.02 on these; Whisper base 0.06 / 0.13 / 0.20.
BOUND = {"en": 0.25, "de": 0.3, "th": 0.15}


def norm(s, lang):
    s = unicodedata.normalize("NFC", s.lower())
    s = re.sub(r"[^\w\s]", " ", s)
    s = re.sub(r"\b9\b", "nine", s)
    return list(s.replace(" ", "")) if lang == "th" else s.split()


def ed(a, b):
    d = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        p, d[0] = d[0], i
        for j, y in enumerate(b, 1):
            p, d[j] = d[j], min(d[j] + 1, d[j - 1] + 1, p + (x != y))
    return d[len(b)]


clips = json.load(open(os.path.join(D, "clips.json")))
for name, c in clips.items():
    r = transcribe_audio(os.path.join(D, f"{name}.ogg"))
    assert r.get("success"), r
    assert r.get("provider") == "openai", r
    ref, hyp = norm(c["text"], c["lang"]), norm(r["transcript"], c["lang"])
    err = ed(ref, hyp) / len(ref)
    print(f"{name}: err={err:.3f} transcript={r['transcript']!r}")
    assert err <= BOUND[c["lang"]], (name, err, r["transcript"])
print("ok")
