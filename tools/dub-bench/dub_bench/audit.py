"""`dub-bench audit`: per line and per character, where our dub of a
section loses a voice, changes tone, slides into an English accent, gives
a line to the wrong character or runs off its slot; calibrated on the
official German dub of the same section (else on the English original).

Tracks (16 kHz mono, all from the run dir): orig = the English vocals
stem (vocals.flac), ours = our dialogue stem (dialogue.flac, the voice
stage's output; the mix only for the reel), ref = the official German
dub's vocals (ref-vocals.flac from `run` with de.flac, or --reference).
Features come from ./features.py (cached), every decision from
./analysis.py. Outputs in --out: lines.tsv, flags.json, summary.md,
calibration.json, reel.mp4 (+ reel.tsv)."""
import csv
import json
import math
import os
import subprocess
import sys

import numpy as np

from . import analysis as A

FFMPEG = os.environ.get("DUB_FFMPEG", "ffmpeg")


def log(*a):
    print(*a, file=sys.stderr, flush=True)


def jload(p, default=None):
    try:
        with open(p) as f:
            return json.load(f)
    except FileNotFoundError:
        return default


def jsave(p, obj):
    tmp = p + ".part"
    with open(tmp, "w") as f:
        json.dump(obj, f, ensure_ascii=False, indent=1, default=float)
    os.replace(tmp, p)


def window_levels(path, windows):
    """rms dB of a track in each window (no model): background levels."""
    import soundfile as sf
    x, sr = sf.read(path, dtype="float32", always_2d=True)
    x = x.mean(1)
    return {k: A.rms_db(x[int(lo * sr):int(hi * sr)]) for k, (lo, hi) in windows.items()}


def accent_score(row, how):
    if how == "mean":
        v = [row.get(k) for k in ("p_en", "w_en") if row.get(k) is not None]
        return float(np.mean(v)) if v else None
    return row.get(how)


def char_jumps(lines, score):
    """Per line the change of `score` from the same character's previous
    scored line."""
    prev, out = {}, {}
    for l in sorted(lines, key=lambda l: l["start"]):
        s = score.get(l["id"])
        if s is None:
            continue
        p = prev.get(l["speaker"])
        if p is not None:
            out[l["id"]] = s - p
        prev[l["speaker"]] = s
    return out


def cluster_track(ids, emb, k):
    X = [emb[i] for i in ids]
    return A.agglomerative(X, k) if X else []


def two_fold(rows, metric):
    """Cross-calibration on the calibration track itself: thresholds from
    even lines applied to odd ones and back; the share flagged is the
    detector's false-alarm rate on a native dub."""
    even, odd = rows[0::2], rows[1::2]
    n = hit = 0
    for train, test in ((even, odd), (odd, even)):
        cal = A.calibrate(train, [metric])
        for r in test:
            if r.get(metric) is None or (r.get("speech_s") or 0) < A.MIN_EMBED_S:
                continue
            t = A.threshold(cal, metric, r["speech_s"])
            if t is None:
                continue
            n += 1
            hit += r[metric] > t
    return (hit, n)


def audit(run_dir, out, reference=None, accent_cal=None, accent_how="mean", reel=True, as_ours=None,
          models=("speaker", "lid", "whisper", "accent"), min_missing=A.MIN_MISSING, label=None, text_override=None):
    """text_override: {line id: the German text actually spoken} where it
    differs from the run's translation (validate's injected faults); when
    ours IS the reference, the official dub's own Whisper text is used."""
    from . import features as F
    run_dir, out = os.path.abspath(run_dir), os.path.abspath(out)
    os.makedirs(out, exist_ok=True)
    R = jload(os.path.join(run_dir, "run.json"), {}) or {}
    lines = jload(os.path.join(run_dir, "lines.json"))
    lines = [l for l in lines if l["end"] > l["start"]]
    for l in lines:
        l["speaker"] = l.get("speaker") or "?"
    by_id = {l["id"]: l for l in lines}
    orig_p = os.path.join(run_dir, "vocals.flac")
    ours_p = as_ours or os.path.join(run_dir, "dialogue.flac")
    ref_p = reference or (os.path.join(run_dir, "ref-vocals.flac") if os.path.exists(
        os.path.join(run_dir, "ref-vocals.flac")) else None)
    dur = float(R.get("duration") or F.load16(orig_p).shape[0] / F.SR)
    win = A.line_windows(lines, dur)
    fc = os.path.join(run_dir, "features")
    os.makedirs(fc, exist_ok=True)
    tag = lambda p: os.path.basename(p).replace(".flac", "").replace(".wav", "")  # noqa: E731
    log(f"features: orig")
    fo = F.track_features(orig_p, win, os.path.join(fc, "orig.json"), models=("speaker",), log=log)
    log(f"features: ours ({tag(ours_p)})")
    feat_models = tuple(m for m in models if m != "accent")
    fu = F.track_features(ours_p, win, os.path.join(fc, f"ours-{tag(ours_p)}.json"), models=feat_models, log=log)
    fr = None
    if ref_p:
        log("features: reference")
        # + "asr": the official dub's own German text, which the accent judge scores the pronunciation of
        fr = F.track_features(ref_p, win, os.path.join(fc, f"ref-{tag(ref_p)}.json"),
                              models=feat_models + (("asr",) if "accent" in models else ()), log=log)
    bg_p = os.path.join(run_dir, "background.flac")
    bg = window_levels(bg_p, win) if os.path.exists(bg_p) else {}

    O, U = fo["rows"], fu["rows"]
    Rr = fr["rows"] if fr else None
    emb = lambda rows: {k: np.array(v["emb"]) for k, v in rows.items() if v.get("emb")}  # noqa: E731
    eo, eu = emb(O), emb(U)
    er = emb(Rr) if Rr else {}

    # ---- who speaks when: reference voices (else the original's) vs our characters
    who_src, who_emb = ("ref", er) if er else ("orig", eo)
    ids = [l["id"] for l in sorted(lines, key=lambda l: l["start"]) if l["id"] in who_emb]
    chars = sorted({by_id[i]["speaker"] for i in ids})
    k = max(1, len(chars))
    vlab = dict(zip(ids, cluster_track(ids, who_emb, k)))
    conf, mapping = A.map_clusters([by_id[i]["speaker"] for i in ids], [vlab[i] for i in ids])
    # a line given to the wrong character: its voice sits closer to another character's centroid
    # than to its own, in the original AND in the reference (two independent actors agreeing; the
    # cluster mapping above merges similar voices, e.g. two deep male voices, and is shown only)
    margins = {t: A.tone_metrics(lines, e) for t, e in (("orig", eo), ("ref", er)) if e}
    wrong_spk = A.wrong_character(ids, {i: by_id[i]["speaker"] for i in ids}, margins)

    # ---- tone: ours grouped by our characters; calibration = the reference
    # grouped by its own voice clusters (same actor), else the original
    tone_u = A.tone_metrics(lines, eu)
    if er:
        cal_lines = [dict(l, speaker=f"v{vlab[l['id']]}") for l in lines if l["id"] in vlab]
        tone_c, cal_src, cal_rows_src = A.tone_metrics(cal_lines, er), "official German dub (its own voice clusters)", Rr
    else:
        cal_lines = [dict(l, speaker=f"v{vlab[l['id']]}") for l in lines if l["id"] in vlab]
        tone_c, cal_src, cal_rows_src = A.tone_metrics(cal_lines, eo), "English original (its own voice clusters)", O
    cal_rows = [dict(tone_c.get(i, {}), speech_s=cal_rows_src[i]["speech_s"]) for i in tone_c]
    cal = A.calibrate(cal_rows, ["dist", "jump", "margin"])
    margin_thr = (cal.get("margin") or {}).get("all")
    margin_thr = max(0.0, margin_thr) if margin_thr is not None else 0.0

    # ---- accent: the accent judge (./accent.py: how the line's known German text is pronounced, by a
    # phoneme recogniser; trained on human English-accented vs native German speech); thresholds from the
    # official dub judged the same way (its own text by Whisper, features.py "asr"). German targets only.
    from . import accent as AC
    from . import langcheck as LC
    lang = R.get("lang") or "de"
    use_judge = "accent" in models and lang == "de"
    ref_txt = lambda i: ((Rr or {}).get(i) or {}).get("asr_text") or ""  # noqa: E731
    same_as_ref = bool(ref_p) and os.path.abspath(ours_p) == os.path.abspath(ref_p)
    texts_u = {}
    for l in lines:
        t = l.get("final_text") or l.get("text") or ""
        if same_as_ref:
            t = ref_txt(l["id"])     # the official dub judged as ours: its actors speak their own words
        elif text_override and l["id"] in text_override:
            t = text_override[l["id"]]
        # a text in another script is a wrong-language line, not an accent: no German reading to score
        # (untranslated English likewise: one wrong-language flag, no accent verdict on English words)
        texts_u[l["id"]] = "" if set(LC.text_issues(t, l.get("source"), lang)) & {"script", "empty", "english"} else t
    src_u = {l["id"]: l.get("source") for l in lines}
    acc_u = AC.track_scores(ours_p, win, texts_u, fu["speech"], os.path.join(fc, f"accent-ours-{tag(ours_p)}.json"),
                            log=log, sources=src_u) if use_judge else {}
    acc_r = {}
    if fr and use_judge:
        # Whisper hears 30 s at most: a longer official line has no full text, so no reference score
        texts_r = {i: ref_txt(i) if (win[i][1] - win[i][0]) <= 30.0 else "" for i in win}
        acc_r = AC.track_scores(ref_p, win, texts_r, fr["speech"], os.path.join(fc, f"accent-ref-{tag(ref_p)}.json"),
                                log=log, sources=src_u)
    sc_u = {i: v["severity"] for i, v in acc_u.items() if v.get("severity") is not None}
    sc_r = {i: v["severity"] for i, v in acc_r.items() if v.get("severity") is not None}
    judge_thr = (AC.load_model_json() or {}).get("threshold", 0.5)
    acc_thr, acc_how = A.accent_threshold([v for i, v in sc_r.items() if (Rr[i]["speech_s"] or 0) >= A.MIN_EMBED_S],
                                          fallback=judge_thr)
    jump_u = char_jumps(lines, sc_u)
    ref_jump_thr = None
    if sc_r:
        jr = char_jumps([dict(l, speaker=f"v{vlab.get(l['id'], -1)}") for l in lines], sc_r)
        ref_jump_thr = A.p95_threshold([abs(v) for v in jr.values()])
    # language ID stays, for the wrong-language check only
    lid_u = {i: accent_score(U[i], accent_how) for i in U}

    # ---- missing voices
    runs = A.missing_runs(fo["speech"], fu["speech"], dur, fr["speech"] if fr else None, min_len=min_missing)
    chunks = R.get("chunks") or []
    diar = jload(os.path.join(run_dir, "diar.json"))
    diar_iv = [(g["start"], g["end"]) for g in diar] if diar else None

    flags, rows, acc_rows = [], [], []
    order = sorted(lines, key=lambda l: l["start"])
    nxt_start = {a["id"]: b["start"] for a, b in zip(order, order[1:])}
    for l in sorted(lines, key=lambda l: l["start"]):
        i = l["id"]
        o, u = O.get(i, {}), U.get(i, {})
        r = Rr.get(i, {}) if Rr else {}
        t = tone_u.get(i, {})
        w = l.get("winner") or {}
        lo, hi = win[i]
        # timing: our speech vs the original's in the window extended up to the next line's start (max
        # 3 s past the slot); overrun = our speech where the original is already silent
        ext = min(nxt_start.get(i, dur), l["end"] + 3.0)
        ours_iv = A.speech_in(fu["speech"], lo, max(hi, ext))
        orig_iv = A.speech_in(fo["speech"], lo, max(hi, ext))
        ours_span = A.total(ours_iv)
        orig_sp = A.total(orig_iv)
        spill = A.total(A.subtract(A.clip(ours_iv, l["end"] + 0.2, max(hi, ext)), A.dilate(orig_iv, 0.2)))
        # the official dub at the same line: German runs long, an overrun it has as well is no fault
        ref_spill = None
        if fr:
            ref_iv = A.speech_in(fr["speech"], lo, max(hi, ext))
            ref_spill = A.total(A.subtract(A.clip(ref_iv, l["end"] + 0.2, max(hi, ext)), A.dilate(orig_iv, 0.2)))
        ref_span = (r["last"] - r["first"]) if r.get("first") is not None else None
        bgl = bg.get(i)
        buried = bgl is not None and u.get("speech_s", 0) > 0.3 and u["level_db"] < bgl - 12
        l["buried"], l["dub_vs_bg_db"] = buried, None if bgl is None else round(u.get("level_db", -120) - bgl, 1)
        row = dict(line=i, t=round(l["start"], 2), end=round(l["end"], 2), slot_s=round(l["end"] - l["start"], 2),
                   speaker=l["speaker"], ref_voice=vlab.get(i), chunk=l.get("chunk"),
                   source=l.get("source", ""), text=l.get("final_text") or l.get("text", ""),
                   model=w.get("model"), cer=w.get("cer"), sim=w.get("sim"), tempo=w.get("tempo"),
                   ref_clip_s=(l.get("ref") or {}).get("seconds"), ref_clip_lines=" ".join((l.get("ref") or {}).get("lines", [])),
                   orig_speech_s=o.get("speech_s"), ours_speech_s=u.get("speech_s"), ref_speech_s=r.get("speech_s") if r else None,
                   ours_span_s=round(ours_span, 2), ref_span_s=None if ref_span is None else round(ref_span, 2),
                   dub_vs_bg_db=l["dub_vs_bg_db"],
                   tone_dist=t.get("dist"), tone_jump=t.get("jump"), nearest_other=t.get("other"), margin=t.get("margin"),
                   p_en=u.get("p_en"), w_en=u.get("w_en"), lid_en=lid_u.get(i), accent=sc_u.get(i),
                   accent_jump=jump_u.get(i),
                   accent_parts=" ".join(f"{k}={v}" for k, v in ((acc_u.get(i) or {}).get("parts") or {}).items()),
                   accent_phones=" ".join(f"{p.get('text')}:{p['de']}>{p['en']}" for p in
                                          ((acc_u.get(i) or {}).get("phones") or [])[:4]),
                   ref_p_en=r.get("p_en") if r else None, ref_w_en=r.get("w_en") if r else None, ref_accent=sc_r.get(i),
                   ref_text=r.get("asr_text") if r else None)
        row["flags"] = ""
        frow = dict(speech_s=u.get("speech_s") or 0.0, dist=t.get("dist"), jump=t.get("jump"), margin=t.get("margin"),
                    other=t.get("other"), accent=sc_u.get(i), accent_phones=row["accent_phones"],
                    accent_ref=sc_r.get(i) if (r.get("speech_s") or 0) >= A.MIN_EMBED_S else None,
                    accent_floor=judge_thr)
        acc_rows.append(dict(speaker=l["speaker"], accent=sc_u.get(i) if frow["speech_s"] >= A.MIN_EMBED_S else None,
                             accent_ref=frow["accent_ref"]))
        for issue, score, why in A.flag_line(frow, cal, acc_thr, margin_thr):
            if issue == A.ACCENT and ref_jump_thr is not None and jump_u.get(i) is not None and abs(jump_u[i]) > ref_jump_thr:
                why += f"; jump {jump_u[i]:+.2f} from the character's previous line (ref p95 {ref_jump_thr:.2f})"
            flags.append(dict(issue=issue, line=i, start=lo, end=hi, speaker=l["speaker"], model=w.get("model"),
                              score=round(score, 3), why=why))
        wl = A.wrong_language(LC.text_issues(row["text"], l.get("source"), R.get("lang") or "de"),
                              LC.take_issues(row["text"], w.get("hyp"), w.get("cer")),
                              lid_u.get(i), u.get("speech_s") or 0.0)
        if wl:
            flags.append(dict(issue=A.WRONG_LANG, line=i, start=lo, end=hi, speaker=l["speaker"], model=w.get("model"),
                              score=float(len(wl)), why="; ".join(wl) + f" (text {row['text']!r})"))
        if i in wrong_spk:
            o_, e_ = wrong_spk[i]
            flags.append(dict(issue=A.SPEAKER, line=i, start=lo, end=hi, speaker=l["speaker"], model=w.get("model"),
                              score=1.0, why=f"the line's voice is closer to {e_} than to {o_} in the original"
                              + (" and in the official dub" if len(margins) > 1 else "")
                              + f" (voice cluster v{vlab[i]})"))
        if buried:
            flags.append(dict(issue=A.MISSING, line=i, start=lo, end=hi, speaker=l["speaker"], model=w.get("model"),
                              score=round(-(l["dub_vs_bg_db"] or 0) / 12, 2), stage="mix (buried)",
                              why=f"dub {l['dub_vs_bg_db']} dB against the background"))
        orig_s = l["end"] - l["start"]
        if orig_sp >= 0.6 and ours_span > 0.3:
            ratio = ours_span / orig_sp
            ref_ratio = (ref_span / orig_s) if ref_span else None
            row["ours_vs_orig_speech"], row["spill_s"] = round(ratio, 2), round(spill, 2)
            row["ref_vs_slot"] = None if ref_ratio is None else round(ref_ratio, 2)
            # overrun: >= 0.5 s of our speech after the line where the original is silent; rushed:
            # under half the original's speech time (a dropped part of the line is `missing`)
            over = spill - (ref_spill or 0.0)
            row["ref_spill_s"] = None if ref_spill is None else round(ref_spill, 2)
            if over >= 0.5 or ratio < 0.5:
                flags.append(dict(issue=A.TIMING, line=i, start=lo, end=max(hi, l["end"] + spill), speaker=l["speaker"],
                                  model=w.get("model"), score=round(max(over, abs(math.log(max(ratio, 1e-3)))), 2),
                                  why=(f"{spill:.2f}s of ours after the original stopped"
                                       + (f" ({ref_spill:.2f}s in the official dub)" if ref_spill is not None else "")
                                       if over >= 0.5 else
                                       f"{ours_span:.2f}s of speech for the original's {orig_sp:.2f}s")
                                      + (f" (official dub {ref_span:.2f}s)" if ref_span else "")
                                      + (f", tempo {w.get('tempo')}" if w.get("tempo") else "")))
        rows.append(row)
    for run in runs:
        ids_ = A.runs_lines(run, lines)
        stage, detail = A.trace_missing(run, by_id, ids_, diar_iv, [tuple(c) for c in chunks])
        likely = A.missing_is_issue(run) and (run["ref_cover"] is None or run["ref_cover"] >= 0.3)
        f = dict(issue=A.MISSING, line=ids_[0] if ids_ else None, start=run["start"], end=run["end"],
                 speaker=by_id[ids_[0]]["speaker"] if ids_ else None,
                 model=(by_id[ids_[0]].get("winner") or {}).get("model") if ids_ else None, score=run["len"],
                 stage=stage, why=f"{run['len']:.2f}s silent while the original speaks"
                 + (" (whole utterance)" if run["whole"] else " (tail)" if run["tail"] else " (head)" if run["head"] else "")
                 + (f"; official dub speaks {run['ref_cover']:.0%} of it" if run["ref_cover"] is not None else "")
                 + f"; {detail}", run=run)
        if likely:
            flags.append(f)
        else:
            f["issue"] = "missing-minor"
            flags.append(f)
    acc_chars = A.accent_characters(acc_rows, judge_thr)
    for r in rows:
        r["flags"] = ",".join(sorted({f["issue"] for f in flags if f.get("line") == r["line"]}))
    flags.sort(key=lambda f: f["start"])

    # ---- calibration and validation on the reference itself (a)
    ref_self = None
    if Rr:
        ref_self = {"tone_dist (2-fold)": two_fold(cal_rows, "dist")}
        rs = [dict(speech_s=Rr[i]["speech_s"], acc=sc_r.get(i)) for i in sorted(sc_r)]
        ref_self["accent (2-fold)"] = two_fold([dict(speech_s=x["speech_s"], acc=x["acc"]) for x in rs], "acc")
        ref_runs = A.missing_runs(fo["speech"], fr["speech"], dur, None, min_len=min_missing)
        ref_self["missing runs vs original"] = (len([x for x in ref_runs if A.missing_is_issue(x)]), len(lines))
    calib = dict(source=cal_src, thresholds=cal, margin_thr=margin_thr, accent_thr=acc_thr, accent_how=acc_how,
                 accent_score="accent judge severity (accent.py); language ID only for wrong-language",
                 accent_model=(AC.load_model_json() or {}).get("trained_on"), accent_floor=judge_thr,
                 accent_margin=A.ACCENT_MARGIN, accent_characters=acc_chars, accent_jump_thr=ref_jump_thr, who_source=who_src,
                 mapping={f"v{k_}": v for k_, v in mapping.items()},
                 confusion={o: {f"v{k_}": n for k_, n in d.items()} for o, d in conf.items()}, reference_self=ref_self)
    jsave(os.path.join(out, "calibration.json"), calib)
    keys = list(rows[0].keys()) if rows else []
    with open(os.path.join(out, "lines.tsv"), "w", newline="") as f:
        w = csv.DictWriter(f, keys + [k for k in ("ours_vs_orig_speech", "spill_s", "ref_spill_s", "ref_vs_slot") if k not in keys], delimiter="\t",
                           extrasaction="ignore")
        w.writeheader()
        for r in rows:
            w.writerow({k: ("" if v is None else round(v, 4) if isinstance(v, float) else v) for k, v in r.items()})
    jsave(os.path.join(out, "flags.json"), dict(run=run_dir, ours=ours_p, reference=ref_p, label=label,
                                                section_start=float(R.get("section_start") or 0.0), duration=dur,
                                                n_lines=len(lines), calibration=calib, flags=flags))
    summary = summarize(rows, flags, calib, run_dir, ours_p, ref_p, dur, label)
    with open(os.path.join(out, "summary.md"), "w") as f:
        f.write(summary)
    print(summary)
    if reel:
        try:
            make_reel(run_dir, out, flags)
        except Exception as e:  # the audit stands without its reel
            log(f"reel failed: {e!r}")
    return dict(rows=rows, flags=flags, calibration=calib)


def summarize(rows, flags, calib, run_dir, ours, ref, dur, label=None):
    n = len(rows)
    rt = A.rates([f for f in flags if f["issue"] != "missing-minor"], n)
    voiced = [r for r in rows if (r.get("ours_speech_s") or 0) >= A.MIN_EMBED_S]
    out = [f"# dub audit{': ' + label if label else ''}", "",
           f"- run: `{run_dir}`", f"- ours: `{ours}`", f"- reference: `{ref or 'none (calibrated on the English original)'}`",
           f"- {n} lines, {dur:.1f} s; calibration: {calib['source']}; accent: severity > {calib['accent_thr']:.3f} "
           f"({calib['accent_how']}), or >= {min(calib.get('accent_floor', calib['accent_thr']), A.ACCENT_PAIRED_FLOOR):.3f} and "
           f"{calib.get('accent_margin', 0):.2f} above the official dub's line (no official line: >= "
           f"{calib.get('accent_floor', calib['accent_thr']):.3f}); score {calib['accent_score']}", "",
           "| issue | lines flagged | rate per line |", "|---|---|---|"]
    for k, (c, r) in rt.items():
        out.append(f"| {k} | {c} | {r:.1%} |")
    mm = [f for f in flags if f["issue"] == "missing-minor"]
    out += ["", f"missing-minor (short tails, or the official dub is silent there too): {len(mm)}"]
    st = {}
    for f in flags:
        if f["issue"] == A.MISSING:
            st[f.get("stage", "?")] = st.get(f.get("stage", "?"), 0) + 1
    if st:
        out += ["", "missing voices by the stage that lost them: " + ", ".join(f"{k} {v}" for k, v in sorted(st.items()))]
    if calib.get("reference_self"):
        out += ["", "official dub judged by the same rules (false alarms on a native dub): " + ", ".join(
            f"{k} {v[0]}/{v[1]}" for k, v in calib["reference_self"].items())]
    ac = [r["accent"] for r in voiced if r.get("accent") is not None]
    ra = [r["ref_accent"] for r in rows if r.get("ref_accent") is not None]
    if ac:
        out.append(f"accent score ours median {np.median(ac):.3f} p90 {np.percentile(ac, 90):.3f}"
                   + (f" | official median {np.median(ra):.3f} p90 {np.percentile(ra, 90):.3f}" if ra else ""))
    if calib.get("accent_characters"):
        out.append(f"accent per character (median severity ours / official dub on the same lines; ACCENTED = median >= "
                   f"{A.CHAR_FLOOR:.2f} and {A.CHAR_MARGIN:.2f} above the official actor): " + ", ".join(
            f"{k} {v['median']:.2f}/{'-' if v['ref_median'] is None else format(v['ref_median'], '.2f')}"
            + (" ACCENTED" if v["accented"] else "")
            for k, v in sorted(calib["accent_characters"].items(), key=lambda kv: -kv[1]["median"])))
    td = [r["tone_dist"] for r in voiced if r.get("tone_dist") is not None]
    if td:
        out.append(f"tone distance to own centroid ours median {np.median(td):.3f} p90 {np.percentile(td, 90):.3f}; "
                   f"threshold (all) {calib['thresholds']['dist'].get('all')}")
    ms = {}
    for r in rows:
        if r.get("model"):
            m = ms.setdefault(r["model"].rstrip("0123456789"), [0, 0])
            m[0] += 1
            m[1] += bool(set(r["flags"].split(",")) & {A.TONE, A.ACCENT, A.WRONG_VOICE})
    if ms:
        out.append("tone/accent/wrong-voice flags by winning model: " + ", ".join(
            f"{k} {v[1]}/{v[0]}" for k, v in sorted(ms.items())))
    if calib.get("confusion"):
        out += ["", f"who speaks when ({calib['who_source']} voice clusters -> our characters):", "",
                "| ours \\ voice | " + " | ".join(sorted({c for d in calib["confusion"].values() for c in d})) + " |"]
        cols = sorted({c for d in calib["confusion"].values() for c in d})
        out.append("|---" * (len(cols) + 1) + "|")
        for o, d in sorted(calib["confusion"].items()):
            out.append(f"| {o} | " + " | ".join(str(d.get(c, 0)) for c in cols) + " |")
    out += ["", "## flags", ""]
    for f in flags:
        if f["issue"] == "missing-minor":
            continue
        out.append(f"- {f['start']:.1f}-{f['end']:.1f}s line {f.get('line')} {f['issue']} [{f.get('speaker')}, "
                   f"{f.get('model') or '-'}]{' stage: ' + f['stage'] if f.get('stage') else ''}: {f['why']}")
    return "\n".join(out) + "\n"


def make_reel(run_dir, out, flags, pad=2.0, max_clips=80):
    """Every flagged line ±pad s from the video (or a black frame) with our
    mix, a burned-in label: line, issue, character, winning model."""
    font = os.environ.get("DUB_BENCH_FONT", "")
    run_dir, out = os.path.abspath(run_dir), os.path.abspath(out)
    video = os.path.join(run_dir, "video.mp4")
    mix = os.path.join(run_dir, "mix.flac")
    if not os.path.exists(mix):
        mix = os.path.join(run_dir, "dialogue.flac")
    fl = [f for f in flags if f["issue"] != "missing-minor"]
    groups = []
    for f in sorted(fl, key=lambda f: f["start"]):
        s, e = max(0.0, f["start"] - pad), f["end"] + pad
        if groups and s <= groups[-1]["end"]:
            groups[-1]["end"] = max(groups[-1]["end"], e)
            groups[-1]["flags"].append(f)
        else:
            groups.append(dict(start=s, end=e, flags=[f]))
    groups = groups[:max_clips]
    if not groups:
        return None
    cd = os.path.join(out, "reel")
    os.makedirs(cd, exist_ok=True)
    parts = []
    has_video = os.path.exists(video)
    for n, g in enumerate(groups):
        txt = os.path.join(cd, f"{n:03d}.txt")
        with open(txt, "w") as f:
            for x in g["flags"][:4]:
                # drawtext's text expansion is off (expansion=none) so '%' prints as is
                f.write(f"line {x.get('line')} {x['issue'].upper()} | {x.get('speaker')} | {x.get('model') or '-'}"
                        f" | {x['start']:.1f}s\n")
                f.write(f"  {x['why'][:110]}\n")
        clip = os.path.join(cd, f"{n:03d}.mp4")
        d = g["end"] - g["start"]
        # ffmpeg runs in the reel dir: the filtergraph names only plain relative files (no ':' ',' quotes)
        fnt = os.path.join(cd, "font.ttf")
        if font and not os.path.lexists(fnt):
            os.symlink(font, fnt)
        draw = (f"drawtext=textfile={n:03d}.txt:expansion=none:x=20:y=20:fontsize=22:fontcolor=white:box=1:boxcolor=black@0.6"
                + (":fontfile=font.ttf" if font else ""))
        if has_video:
            vin = ["-ss", f"{g['start']:.3f}", "-t", f"{d:.3f}", "-i", "file:" + video]
        else:
            vin = ["-f", "lavfi", "-t", f"{d:.3f}", "-i", "color=c=black:s=1280x720:r=25"]
        cmd = [FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", *vin,
               "-ss", f"{g['start']:.3f}", "-t", f"{d:.3f}", "-i", "file:" + mix,
               "-filter_complex", f"[0:v]scale=-2:720,fps=25,{draw}[v]", "-map", "[v]", "-map", "1:a",
               "-c:v", "libx264", "-preset", "veryfast", "-crf", "26", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a",
               "128k", "-ar", "48000", "-ac", "2", "-shortest", clip]
        subprocess.run(cmd, check=True, timeout=600, cwd=cd)
        parts.append(clip)
    lst = os.path.join(cd, "list.txt")
    with open(lst, "w") as f:
        f.writelines("file '" + p.replace("'", "'\\''") + "'\n" for p in parts)
    reel = os.path.join(out, "reel.mp4")
    subprocess.run([FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-f", "concat", "-safe", "0", "-i",
                    lst, "-c", "copy", reel], check=True, timeout=600)
    with open(os.path.join(out, "reel.tsv"), "w") as f:
        f.write("clip\treel_t\tsection_t\tissues\tlines\n")
        t = 0.0
        for n, g in enumerate(groups):
            f.write(f"{n}\t{t:.1f}\t{g['start']:.1f}\t{','.join(x['issue'] for x in g['flags'])}\t"
                    f"{','.join(str(x.get('line')) for x in g['flags'])}\n")
            t += g["end"] - g["start"]
    log(f"reel: {reel} ({len(groups)} clips)")
    return reel
