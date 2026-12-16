"""dub-stub-stage: a stand-in for the real models, implementing the stage
API (`dub-stub-stage <kind> <taskdir>`, ./worker.py) with ffmpeg only, on
the CPU, so the pipeline runs end to end before the models land:
  separate   vocals = the original audio, background = it at -18 dB
  transcribe fixed 4 s "lines" with 1.5 s pauses over the film
  translate  the same lines, text tagged with the target language
  voice      the chunk's vocals pitched up (so a dubbed part is audible)
DUB_STUB_DELAY seconds of sleep per task simulate the GPU's time.
"""
import json
import os
import sys
import time

from . import media


def ff(*a):
    media.run([media.FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", *a], timeout=3600)


def main():
    kind, d = sys.argv[1], sys.argv[2]
    t = json.load(open(os.path.join(d, "task.json")))
    p = lambda n: os.path.join(d, n)  # noqa: E731
    delay = float(os.environ.get("DUB_STUB_DELAY", "0"))
    for i in range(int(delay)):
        print(f"progress {i / max(1, delay):.2f} stub working", flush=True)
        time.sleep(1)
    if kind == "separate":
        ff("-i", "file:" + p("audio.flac"), "-c:a", "flac", p("vocals.flac"))
        ff("-i", "file:" + p("audio.flac"), "-af", "volume=-18dB", "-c:a", "flac", p("background.flac"))
    elif kind == "transcribe":
        dur = t["duration"] or media.probe(p("vocals.flac"))["duration"]
        segs, s, n = [], 0.5, 0
        while s + 4 < dur:
            segs.append({"start": round(s, 3), "end": round(s + 4, 3), "speaker": f"S{n % 2}", "text": f"line {n}"})
            s += 5.5
            n += 1
        json.dump({"segments": segs, "language": "en"}, open(p("script.json"), "w"))
    elif kind == "translate":
        d0 = json.load(open(p("script.json")))
        for s in d0["segments"]:
            s["source"] = s["text"]
            s["text"] = f"[{t['lang']}] {s['text']}"
        json.dump(d0, open(p("translation.json"), "w"))
    elif kind == "voice":
        ff("-i", "file:" + p("vocals.flac"), "-af", "asetrate=48000*1.25,aresample=48000,atempo=0.8", "-ac", "2", "-c:a", "flac", p("voice.flac"))
    else:
        sys.exit(f"unknown kind {kind}")
    # what it was made with (the real stage: its code version and recipe);
    # DUB_STUB_RECIPE lets the test tell a re-dub's chunks from the old ones
    json.dump({"pipeline": "stub", **({"recipe": os.environ["DUB_STUB_RECIPE"]} if kind == "voice" and
                                      os.environ.get("DUB_STUB_RECIPE") else {})}, open(p("result.json"), "w"))
    print("progress 1", flush=True)


if __name__ == "__main__":
    main()
