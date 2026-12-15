"""`dub-bench accent-train`: extract the accent judge's inputs for a labelled
clip list, evaluate every judge with speaker-grouped cross-validation, and
write the model (accent_model.json) the judge loads.

items.json: [{id, path, text, label (1 = English-accented German, 0 =
native, null = unlabelled), group (speaker), [start, end], [set]}]. The
ground truth used for the shipped model: Common Voice 17 German
(CC0; HF mirror fsicoli/common_voice_17_0), every clip whose speaker marked
the accent "Amerikanisches/Britisches/Kanadisches Deutsch" against a sample
of "Deutschland Deutsch" speakers (see README.md).

Outputs in --work: feats.jsonl (+ feats.jsonl.emb/<sha1(id)[:16]>.npy:
pooled hidden states of layers LAYERS), eval.json (per judge: AUC per clip
and per speaker, precision/recall/FPR at the native p95), model.json."""
import collections
import hashlib
import json
import os
import sys
import time

import numpy as np

from . import accent as AC
from . import langcheck as LC
from .analysis import auc

LAYERS = (8, 16, 24)
MIN_DUR, MIN_PHONES = 1.5, 8


def log(*a):
    print(*a, file=sys.stderr, flush=True)


def emb_path(embdir, cid):
    return os.path.join(embdir, hashlib.sha1(cid.encode()).hexdigest()[:16] + ".npy")


def extract(items, out, device=None):
    """Features + pooled embeddings of every item (resumable: ids already in
    out are skipped)."""
    ed = out + ".emb"
    os.makedirs(ed, exist_ok=True)
    done = set()
    if os.path.exists(out):
        with open(out) as f:
            for line in f:
                try:
                    done.add(json.loads(line)["id"])
                except ValueError:
                    pass
    todo = [it for it in items if it["id"] not in done]
    if not todo:
        return
    J = AC.AccentJudge(device=device, model_json=None)
    t0 = time.time()
    with open(out, "a") as fo:
        for n, it in enumerate(todo):
            x, f, ph, emb = None, None, [], {}
            try:
                x = AC.load16(it["path"], it.get("start"), it.get("end"))
                t = it.get("text") or ""
                t = "" if set(LC.text_issues(t, it.get("source"))) & {"script", "empty", "english"} else t
                f, ph, _, emb = J.features(x, t, layers=LAYERS, source=it.get("source"))
            except OSError:
                raise              # espeak-ng or a file system missing: stop, don't mark the set done
            except Exception as e:  # one unreadable clip must not stop the set
                log(f"accent extract {it['id']}: {e!r}"[:300])
            if emb:
                np.save(emb_path(ed, it["id"]), np.stack([emb[k] for k in LAYERS]).astype(np.float16))
            fo.write(json.dumps(dict(it, features=f, phones=sorted(ph, key=lambda p: -p["llr"])[:8],
                                     dur=None if x is None else round(len(x) / AC.SR, 2)), ensure_ascii=False) + "\n")
            fo.flush()
            if n % 50 == 49:
                log(f"accent extract: {n + 1}/{len(todo)} ({time.time() - t0:.0f}s)")


def load_rows(path, labelled=True):
    rows = []
    with open(path) as f:
        for line in f:
            r = json.loads(line)
            if labelled and r.get("label") is None:
                continue
            r["_emb"] = emb_path(path + ".emb", r["id"])
            rows.append(r)
    return rows


def usable(r):
    return (r.get("dur") or 0) >= MIN_DUR and os.path.exists(r["_emb"]) and r.get("features") and \
        r["features"]["n_phones"] >= MIN_PHONES


def emb_of(r, layer_i):
    return np.load(r["_emb"])[layer_i].astype(np.float32)


def folds(groups, k=5, seed=3):
    g = sorted(set(groups))
    np.random.RandomState(seed).shuffle(g)
    f = {x: i % k for i, x in enumerate(g)}
    return np.array([f[x] for x in groups])


def weights(y, groups):
    """Every speaker the same total weight within its class, the classes equal."""
    cnt = collections.Counter(groups)
    w = np.array([1.0 / cnt[g] for g in groups])
    for c in (0, 1):
        if (y == c).any():
            w[y == c] /= w[y == c].sum()
    return w


def fit(X, y, w, l2):
    return AC.fit_logistic(X, y, [str(i) for i in range(X.shape[1])], l2=l2, w=w)


def logits(M, X):
    return ((X - np.array(M["mean"])) / np.array(M["std"])) @ np.array(M["coef"]) + M["bias"]


def oof(X, y, groups, l2, k=5):
    """Out-of-fold logits (speaker-grouped k-fold)."""
    fo = folds(groups, k)
    w = weights(y, groups)
    z = np.zeros(len(y))
    for i in range(fo.max() + 1):
        tr, te = fo != i, fo == i
        z[te] = logits(fit(X[tr], y[tr], w[tr], l2), X[te])
    return z


def metrics(y, s, groups):
    """AUC per clip and per speaker (mean score), P/R/FPR at the natives' p95."""
    y, s = np.asarray(y), np.asarray(s, float)
    a = auc(list(s[y == 0]), list(s[y == 1]))
    sp = collections.defaultdict(list)
    for g, yy, ss in zip(groups, y, s):
        sp[(g, int(yy))].append(ss)
    ys = np.array([k[1] for k in sp])
    ss = np.array([np.mean(v) for v in sp.values()])
    a_sp = auc(list(ss[ys == 0]), list(ss[ys == 1]))
    thr = float(np.percentile(s[y == 0], 95))
    pr = s >= thr
    tp, fp = int((pr & (y == 1)).sum()), int((pr & (y == 0)).sum())
    return dict(auc=round(a, 3), auc_speaker=round(a_sp, 3), n=int(len(y)), n_pos=int(y.sum()),
                precision=round(tp / max(1, tp + fp), 3), recall=round(tp / max(1, int(y.sum())), 3),
                fpr=round(fp / max(1, int((y == 0).sum())), 3))


def train(rows, layer_i=1, l2_emb=50.0, l2_gop=1.0, use_emb=False):
    """Cross-validated evaluation of every judge and the final model fitted on
    all rows. Returns (eval, model). The shipped model is the pronunciation
    logistic only (use_emb=False): the pooled hidden state separates the
    human corpora best in-domain but also scores the official studio dub as
    accented (it learns the recording channel), while the pronunciation
    features rank the dubs and a held-out corpus (LeaP) correctly."""
    rows = [r for r in rows if usable(r)]
    y = np.array([int(r["label"]) for r in rows])
    groups = [r["group"] for r in rows]
    ev = {"clips": len(rows), "accented": int(y.sum()), "native": int((y == 0).sum()),
          "speakers_accented": len({g for g, t in zip(groups, y) if t}),
          "speakers_native": len({g for g, t in zip(groups, y) if not t}), "judges": {}}
    F = np.array([[r["features"][k] for k in AC.FEATURES] for r in rows])
    for i, k in enumerate(AC.FEATURES):
        ev["judges"][f"feature {k}"] = metrics(y, -F[:, i] if k in ("gop", "de_mass") else F[:, i], groups)
    zg = oof(F, y, groups, l2_gop)
    ev["judges"]["pronunciation (GOP features, logistic)"] = metrics(y, zg, groups)
    E = {li: np.array([emb_of(r, li) for r in rows]) for li in range(len(LAYERS))}
    ze = {}
    for li in E:
        ze[li] = oof(E[li], y, groups, l2_emb)
        ev["judges"][f"embedding layer {LAYERS[li]} (logistic)"] = metrics(y, ze[li], groups)
    # stack: emb + gop logits -> 2-weight logistic, nested in the same folds
    S = np.stack([ze[layer_i], zg], 1)
    zs = oof(S, y, groups, 1.0)
    ev["judges"]["combined (embedding + pronunciation)"] = metrics(y, zs, groups)
    w = weights(y, groups)
    Me = fit(E[layer_i], y, w, l2_emb)
    Mg = AC.fit_logistic(F, y, list(AC.FEATURES), l2=l2_gop, w=w)
    Ms = fit(S, y, w, 1.0)
    # the stack is a plain 2-input logistic over raw logits: fold its standardisation in
    sc = np.array(Ms["coef"]) / np.array(Ms["std"])
    stack = dict(coef=sc.tolist(), bias=float(Ms["bias"] - np.dot(np.array(Ms["mean"]), sc)))
    # threshold: the natives' p95 of the OUT-OF-FOLD scores (in-sample scores would sit optimistically low)
    z_ship = zs if use_emb else zg
    p_nat = 1 / (1 + np.exp(-z_ship[y == 0]))
    thr = float(np.percentile(p_nat, 95))
    model = dict(version=1, phoneme_model=f"{AC.PIN[0]}@{AC.PIN[1]}", layer=LAYERS[layer_i],
                 emb=dict(Me, features=f"hidden_states[{LAYERS[layer_i]}] mean over speech frames") if use_emb else None,
                 gop=Mg, stack=stack if use_emb else None, threshold=round(thr, 4),
                 threshold_how="95th percentile of the native training clips' out-of-fold severity",
                 trained_on=dict(clips=len(rows), accented=int(y.sum()), native=int((y == 0).sum()),
                                 speakers=len(set(groups))))
    return ev, model


def main(items_path, work, device=None, layer=16, use_emb=False):
    os.makedirs(work, exist_ok=True)
    with open(items_path) as f:
        items = json.load(f)
    feats = os.path.join(work, "feats.jsonl")
    extract(items, feats, device)
    ev, model = train(load_rows(feats), LAYERS.index(layer), use_emb=use_emb)
    with open(os.path.join(work, "eval.json"), "w") as f:
        json.dump(ev, f, indent=1)
    with open(os.path.join(work, "model.json"), "w") as f:
        json.dump(model, f)
    for k, v in ev["judges"].items():
        print(f"{k:44s} AUC {v['auc']:.3f} (speaker {v['auc_speaker']:.3f})  P {v['precision']:.2f} R {v['recall']:.2f}"
              f" FPR {v['fpr']:.2f}")
    return ev, model
