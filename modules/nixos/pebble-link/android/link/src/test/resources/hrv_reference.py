"""Makes hrv-neurokit.txt, the reference of HrvTest: pip install neurokit2==0.3.0, then run it here.

Per case two lines: intervals in ms, and the indices NeuroKit2 (MIT) calls artifacts.
"""

import numpy as np
from neurokit2.signal.signal_fixpeaks import _find_artifacts

rng = np.random.default_rng(7)
with open("hrv-neurokit.txt", "w") as out:
    for case in range(40):
        n = [30, 90, 150, 330][case % 4]
        t = np.arange(n)
        rr = 900 + rng.uniform(5, 60) * np.sin(t / rng.uniform(2, 6)) + 40 * np.sin(t / 50) + rng.normal(0, rng.uniform(2, 25), n)
        for i in rng.choice(np.arange(2, n - 3), size=case % 7, replace=False):
            kind = rng.integers(4)
            if kind == 0:
                rr[i] *= 2
            elif kind == 1:
                rr[i] *= 0.45
                rr[i + 1] *= 0.55
            elif kind == 2:
                rr[i] -= 260
                rr[i + 1] += 260
            else:
                rr[i] += 400
        rr = np.rint(rr).astype(int)
        found, _ = _find_artifacts(np.concatenate([[0], np.cumsum(rr)]), sampling_rate=1000)
        # Theirs index beats, ours the interval before the beat
        artifacts = sorted({int(i) - 1 for v in found.values() for i in v if i > 0})
        print(*rr, file=out)
        print(*artifacts, file=out)
