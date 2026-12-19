#!/usr/bin/env python3
"""Chatter-only negatives for wake_bench.py fa (--audio): 60 s files of 1-4
talkers (the bench's TTS-API talk clips, voices no model trained on), with
room reverb, some with the TV (movie audio) under them.

  bench_chatter.py <out_dir> <minutes> <movie audio>...
"""
import glob, os, sys
import numpy as np, soundfile as sf
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import wake_bench as wb

out, minutes, movies = sys.argv[1], int(sys.argv[2]), sys.argv[3:]
rng = np.random.default_rng(99)
clips = os.environ.get("WB_CLIPS", "/var/lib/wakeword/bench/clips")
talk = [(os.path.basename(f), wb.load(f)) for f in sorted(glob.glob(f"{clips}/{os.environ.get('WB_TALK', 'talk')}/*.wav"))]
rirs = [wb.load(f) for f in sorted(glob.glob("/var/lib/wakeword/data/mit_rirs/*.wav"))]
rirs = [h / (np.abs(h).max() + 1e-9) for h in rirs]
room = wb.Room(talk, movies, rirs, rng)
os.makedirs(out, exist_ok=True)
n = 60 * wb.SR
for i in range(minutes):
    k = int(rng.choice([1, 1, 2, 3, 4]))
    x = sum(room.reverb(room.talk_stream(n)) * 10 ** (rng.uniform(-10, 0) / 20) for _ in range(k))
    x = x / (np.sqrt((x ** 2).mean()) + 1e-9)
    if rng.random() < 0.3:
        x = x + room.tv(n) * 10 ** (rng.uniform(-10, 0) / 20)
    x = x * 10 ** (rng.uniform(-36, -20) / 20) + room.floor(n)
    sf.write(f"{out}/c{i:03d}.wav", (np.clip(x, -1, 1) * 32767).astype(np.int16), wb.SR)
print("chatter-done", flush=True)
