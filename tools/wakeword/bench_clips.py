#!/usr/bin/env python3
"""Clips for the wake word noise bench (wake_bench.py), from vit's TTS API.

  bench_clips.py <out_dir>

Writes 16 kHz mono wavs (silent work: the API only synthesises, nothing plays):
  <out>/pos_<phrase>/<voice>__<n>.wav   wake phrases ("hey_diggi", "okay_diggi",
                                        "okay_nabu") by voices no model trained
                                        on: the 6 held-out API voices (EN/DE) and
                                        the Thai voices
  <out>/talk/<lang>_<voice>__<n>.wav    everyday sentences (EN/DE/TH, every voice):
                                        the other people in the room
Sequential requests with a short pause: the same service answers Home Assistant.
"""
import io, json, sys, time, urllib.request, pathlib
import numpy as np, soundfile as sf
from scipy.signal import resample_poly
from math import gcd

API = "http://127.0.0.1:10201"
HELD = ["kokoro82/af_sky", "kokoro82/am_echo", "kokoro82/bf_lily", "kokoro82/bm_lewis",
        "supertonic/F3", "supertonic/M4"]
PHRASES = {
    "hey_diggi": {"en": ["Hey Diggi", "Hey, Diggi", "Hey Diggy!", "Hey diggie"],
                  "de": ["Hey Diggi", "Hei Diggi", "Hey, Diggi!"],
                  "th": ["เฮ ดิ๊กกี้", "เฮ้ ดิกกี้"]},
    "okay_diggi": {"en": ["Okay Diggi", "Okay, Diggi", "Okay Diggy!", "Okay diggie"],
                   "de": ["Okay Diggi", "Okeh Diggi", "Okay, Diggi!"],
                   "th": ["โอเค ดิ๊กกี้", "โอเค ดิกกี้"]},
    "okay_nabu": {"en": ["Okay Nabu", "Okay, Nabu", "Okay Nabu!", "Okay nabu"],
                  "de": ["Okay Nabu", "Okeh Nabu", "Okay, Nabu!"],
                  "th": ["โอเค นาบู", "โอเค นาบู้"]},
}
TALK = {
    "en": ["Did you see where I put the car keys this morning?",
           "I think we should leave a bit earlier, the traffic is terrible on Fridays.",
           "No, the other one, the blue bag next to the door.",
           "She said the meeting moved to Thursday afternoon.",
           "Can you pass me the salt, please?",
           "That movie was way too long, but the ending was good.",
           "We're out of milk again, I'll get some later.",
           "Honestly I don't know, ask your brother, he was there.",
           "The kids have football practice at four, who's picking them up?",
           "Wait, is that the new phone? How much was it?",
           "I'm going to make some coffee, do you want one too?",
           "Turn it down a little, I'm on a call in five minutes."],
    "de": ["Hast du gesehen, wo ich heute Morgen den Schlüssel hingelegt habe?",
           "Wir sollten etwas früher losfahren, freitags ist immer Stau.",
           "Nein, die andere, die blaue Tasche neben der Tür.",
           "Sie hat gesagt, das Treffen ist auf Donnerstag verschoben.",
           "Kannst du mir bitte mal das Salz geben?",
           "Der Film war viel zu lang, aber das Ende war gut.",
           "Die Milch ist schon wieder alle, ich hole nachher welche.",
           "Ehrlich gesagt keine Ahnung, frag deinen Bruder, der war dabei.",
           "Ich mache mir einen Kaffee, willst du auch einen?",
           "Mach mal ein bisschen leiser, ich habe gleich einen Anruf."],
    "th": ["เมื่อเช้าเห็นกุญแจรถไหม วางไว้ตรงไหนก็ไม่รู้",
           "วันศุกร์รถติดมาก เราควรออกจากบ้านเร็วหน่อย",
           "ไม่ใช่อันนั้น กระเป๋าสีฟ้าที่อยู่ข้างประตู",
           "เขาบอกว่าประชุมเลื่อนไปวันพฤหัสบ่าย",
           "ช่วยส่งเกลือให้หน่อยได้ไหม",
           "หนังเรื่องนั้นยาวเกินไป แต่ตอนจบดีนะ",
           "นมหมดอีกแล้ว เดี๋ยวไปซื้อมาให้",
           "ไม่รู้เหมือนกัน ลองถามพี่ชายดูสิ เขาอยู่ที่นั่น",
           "จะชงกาแฟ เอาด้วยไหม",
           "เบาเสียงหน่อย อีกห้านาทีมีประชุมออนไลน์"],
}


def tts(lang, vid, text):
    req = urllib.request.Request(API + "/preview", method="POST",
                                 data=json.dumps({"lang": lang, "voice": vid, "text": text}).encode(),
                                 headers={"content-type": "application/json"})
    w, sr = sf.read(io.BytesIO(urllib.request.urlopen(req, timeout=60).read()), dtype="float32")
    if w.ndim > 1:
        w = w.mean(1)
    g = gcd(sr, 16000)
    w = resample_poly(w, 16000 // g, sr // g)
    nz = np.flatnonzero(np.abs(w) > 0.01 * np.abs(w).max())
    if len(nz):
        w = w[max(0, nz[0] - 1600): nz[-1] + 1600]
    return w


def save(p, text, lang, vid):
    if p.exists():
        return
    p.parent.mkdir(parents=True, exist_ok=True)
    try:
        w = tts(lang, vid, text)
    except Exception as e:
        print("fail", vid, text, e, flush=True); return
    sf.write(p, (np.clip(w, -1, 1) * 32767).astype(np.int16), 16000)
    time.sleep(0.2)


def main():
    out = pathlib.Path(sys.argv[1])
    voices = json.load(urllib.request.urlopen(API + "/voices"))["languages"]
    # Thai: all 12 Wayu voices; 8 of them are in hey_diggi v2's training
    # (tts_samples.py hey th): judge Thai only on the other 4 (TH_HELD in
    # bench_talk_held.py) when reading the per-clip results.
    th_voices = [v["id"] for v in voices["th"]["voices"]]
    for ph, by_lang in PHRASES.items():
        for lang in ("en", "de"):
            for vid in HELD:
                if vid not in [v["id"] for v in voices[lang]["voices"]]:
                    continue
                for i, t in enumerate(by_lang[lang]):
                    save(out / f"pos_{ph}" / f"{lang}_{vid.replace('/', '-')}__{i}.wav", t, lang, vid)
        for vid in th_voices:
            for i, t in enumerate(by_lang["th"]):
                save(out / f"pos_{ph}_th" / f"th_{vid.replace('/', '-')}__{i}.wav", t, "th", vid)
    for lang, sents in TALK.items():
        vs = [v["id"] for v in voices[lang]["voices"]]
        for i, t in enumerate(sents):
            for k in range(3):  # three voices per sentence, rotating through all
                vid = vs[(i * 3 + k) % len(vs)]
                save(out / "talk" / f"{lang}_{vid.replace('/', '-')}__{i}.wav", t, lang, vid)
    print("clips-done", flush=True)


if __name__ == "__main__":
    main()
