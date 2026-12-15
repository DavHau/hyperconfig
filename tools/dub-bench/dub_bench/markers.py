"""Compare the audit's flags with Dave's marks (the dashboard's marker
tool, GET /dub/api/jobs/<id>/markers): precision and recall per issue
type within a time tolerance. Standard library only.

Markers are read leniently because the tool's schema may still move: a
list, or an object holding one under "markers"/"items"; per marker a
time (`t`, `time`, `at`, `start`, `pos`, seconds or "mm:ss"), an optional
end, and a type (`type`, `kind`, `issue`, `label`, `tag`, free text
mapped through ALIASES; unknown types count for the "any" row only).
`offset` (seconds) is subtracted from marker times: markers on the
film's timeline vs the audit's section timeline."""
import json
import re

from . import analysis as A

TOLERANCE = 1.5

ALIASES = [
    (A.MISSING, r"miss|silen|no[ -]?voice|gone|drop|absent|stumm|fehlt"),
    # before accent: "English left untranslated" is a wrong-language line; the marker tool's "translation" too
    (A.WRONG_LANG, r"wrong[ -]?lang|language|sprache|untranslat|übersetz|translat|\bscript|chines"),
    (A.ACCENT, r"accent|akzent|english|englisch|pronunc"),
    (A.WRONG_VOICE, r"wrong[ -]?voice|other[ -]?voice|swap"),
    (A.SPEAKER, r"speaker|character|who|sprecher|figur"),
    (A.TONE, r"tone|voice|timbre|person|stimme|sound|jump"),
    (A.TIMING, r"timing|sync|lip|late|early|long|short|speed|fast|slow"),
]


def issue_of(label):
    s = str(label or "").strip().lower()
    if s in A.ISSUES:
        return s
    for k, rx in ALIASES:
        if re.search(rx, s):
            return k
    return "other"


def seconds(v):
    if v is None:
        return None
    if isinstance(v, (int, float)):
        return float(v)
    s = str(v).strip()
    if re.fullmatch(r"\d+(:\d+){1,2}(\.\d+)?", s):
        t = 0.0
        for p in s.split(":"):
            t = t * 60 + float(p)
        return t
    try:
        return float(s)
    except ValueError:
        return None


def load_markers(obj, offset=0.0):
    if isinstance(obj, dict):
        for k in ("markers", "items", "data"):
            if isinstance(obj.get(k), list):
                obj = obj[k]
                break
    out = []
    for m in obj or []:
        if not isinstance(m, dict):
            continue
        t = next((seconds(m[k]) for k in ("t", "time", "at", "start", "pos", "position") if m.get(k) is not None), None)
        if t is None:
            continue
        e = next((seconds(m[k]) for k in ("end", "until", "t_end") if m.get(k) is not None), None)
        label = next((m[k] for k in ("type", "kind", "issue", "label", "tag", "category") if m.get(k)), "")
        out.append(dict(t=t - offset, end=None if e is None else e - offset, issue=issue_of(label), label=str(label),
                        note=str(m.get("note") or m.get("text") or m.get("comment") or "")))
    return sorted(out, key=lambda m: m["t"])


def near(m, f, tol):
    """A marker (a point or span) is near a flag span within tol s."""
    ms, me = m["t"], m["end"] if m["end"] is not None else m["t"]
    return ms <= f["end"] + tol and me >= f["start"] - tol


def compare(flags, markers, tol=TOLERANCE):
    """{"by_issue": {issue: {tp_flags, flags, precision, tp_marks, marks,
    recall}}, "any": ..., "missed": [markers], "unconfirmed": [flags]}.
    A flag is a true positive when a marker of the same issue is near it;
    a marker is found when a flag of its issue is near it. "any" ignores
    the type."""
    def score(fl, mk, same):
        tpf = [f for f in fl if any(near(m, f, tol) and same(m, f) for m in mk)]
        tpm = [m for m in mk if any(near(m, f, tol) and same(m, f) for f in fl)]
        return dict(tp_flags=len(tpf), flags=len(fl), precision=round(len(tpf) / len(fl), 3) if fl else None,
                    tp_marks=len(tpm), marks=len(mk), recall=round(len(tpm) / len(mk), 3) if mk else None)
    out = {"tolerance_s": tol, "by_issue": {}}
    # flags the audit itself calls likely natural (missing-minor) are not scored
    flags = [f for f in flags if f["issue"] in A.ISSUES]
    for k in list(A.ISSUES) + ["other"]:
        fl = [f for f in flags if f["issue"] == k]
        mk = [m for m in markers if m["issue"] == k]
        if fl or mk:
            out["by_issue"][k] = score(fl, mk, lambda m, f: True)
    # Dave hears "another person" whether the detector says tone or wrong-voice
    fam = {A.TONE, A.WRONG_VOICE}
    fl = [f for f in flags if f["issue"] in fam]
    mk = [m for m in markers if m["issue"] in fam]
    if fl or mk:
        out["by_issue"]["tone+wrong-voice"] = score(fl, mk, lambda m, f: True)
    out["any"] = score(flags, markers, lambda m, f: True)
    same = lambda a, b: a == b or {a, b} <= fam  # noqa: E731
    out["missed"] = [m for m in markers if not any(near(m, f, tol) and same(f["issue"], m["issue"]) for f in flags)]
    out["unconfirmed"] = [f for f in flags if not any(near(m, f, tol) and same(f["issue"], m["issue"]) for m in markers)]
    return out


def table(res):
    rows = ["| issue | flags | confirmed | precision | marks | found | recall |", "|---|---|---|---|---|---|---|"]
    for k, r in list(res["by_issue"].items()) + [("any (type ignored)", res["any"])]:
        rows.append(f"| {k} | {r['flags']} | {r['tp_flags']} | {r['precision']} | {r['marks']} | {r['tp_marks']} | {r['recall']} |")
    return "\n".join(rows)


def main(audit_dir, markers_path, out=None, tol=TOLERANCE, offset=None):
    with open(f"{audit_dir}/flags.json") as f:
        F = json.load(f)
    with open(markers_path) as f:
        raw = json.load(f)
    off = offset if offset is not None else float(F.get("section_start") or 0.0)
    markers = load_markers(raw, off)
    res = compare(F["flags"], markers, tol)
    res["markers_offset_s"] = off
    text = f"# flags vs Dave's marks (±{tol} s, marker offset {off} s)\n\n" + table(res) + "\n"
    if res["missed"]:
        text += "\n## marks without a matching flag\n" + "\n".join(
            f"- {m['t']:.1f}s {m['issue']} ({m['label']}) {m['note']}" for m in res["missed"]) + "\n"
    print(text)
    if out:
        with open(out + ".json", "w") as f:
            json.dump(res, f, indent=1)
        with open(out + ".md", "w") as f:
            f.write(text)
    return res
