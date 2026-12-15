"""dub-bench: run the real dubbing stages on a reference section and audit
the result per line (README.md next to this package).

  dub-bench run <section dir> --out <run dir> [--variant NAME] [--env K=V ...] [--stage PATH]
  dub-bench adopt --out <run dir> --lines L --orig O --ours U [--background B] [--reference R] [--video V]
  dub-bench audit <run dir> --out <dir> [--reference de.flac] [--ours X.flac] [--accent-cal F] [--no-reel]
  dub-bench accent-cal <run dir> --out accent-cal.json [--n 12]
  dub-bench validate <run dir> --out <dir> [--clean ref-vocals.flac] [--n 4]
  dub-bench compare-markers <audit dir> <markers.json> [--tolerance 1.5] [--offset S]
  dub-bench accent-train <items.json> --work <dir> [--layer 16] [--with-embedding]
  dub-bench accent-score <take.wav> ... --text "the line's German text"

GPU commands take the GPU lock (--gpu-lock, default /var/lib/dub-bench/gpu.lock)."""
import argparse
import json
import os
import sys

LOCK = os.environ.get("DUB_BENCH_GPU_LOCK", "/var/lib/dub-bench/gpu.lock")


def kv(s):
    k, _, v = s.partition("=")
    if not k or not _:
        raise argparse.ArgumentTypeError("expected K=V")
    return k, v


def main(argv=None):
    ap = argparse.ArgumentParser(prog="dub-bench", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--gpu-lock", default=LOCK, help="flock file shared by every GPU user of the bench ('' = none)")
    ap.add_argument("--cpu", action="store_true", help="audit models on the CPU (no GPU, no lock; slower)")
    sub = ap.add_subparsers(dest="cmd", required=True)

    r = sub.add_parser("run", help="the real stage program on a section (en.flac [+ de.flac])")
    r.add_argument("section")
    r.add_argument("--out", required=True)
    r.add_argument("--variant", default="today", help="a name for this variant (recorded in run.json)")
    r.add_argument("--env", type=kv, action="append", default=[], help="extra stage env K=V (repeatable)")
    r.add_argument("--stage", help="dub-stage executable (default: the packaged pipeline)")
    r.add_argument("--hf-hub", default=os.environ.get("DUB_BENCH_HF_HUB", "/var/lib/dub-worker/cache/huggingface/hub"),
                   help="read the stage's model weights from this HF hub dir (offline)")
    r.add_argument("--lang", help="target language (default: section.json's, else de)")
    r.add_argument("--chunk-seconds", type=float, default=180.0)
    r.add_argument("--first-chunk-seconds", type=float, default=60.0)
    r.add_argument("--reference-only", action="store_true", help="only separate de.flac (the official dub)")

    a = sub.add_parser("adopt", help="a run dir from an existing dub (dubd chunk, quick-check variant)")
    a.add_argument("--out", required=True)
    a.add_argument("--lines", required=True, help="lines.json of a voice task (or translation.json, a list)")
    a.add_argument("--orig", required=True, help="English vocals of the section")
    a.add_argument("--ours", required=True, help="our dialogue stem (voice.flac)")
    a.add_argument("--background")
    a.add_argument("--reference", help="vocals of a reference dub")
    a.add_argument("--video")
    a.add_argument("--provenance", help="{line index: winner {model, ...}} json")
    a.add_argument("--lang", default="de")
    a.add_argument("--start", type=float, default=0.0, help="section start on the film's timeline")

    u = sub.add_parser("audit", help="per-line flags: missing, tone, accent, speaker, timing")
    u.add_argument("run_dir")
    u.add_argument("--out", required=True)
    u.add_argument("--reference", help="official dub vocals (default: <run>/ref-vocals.flac if present)")
    u.add_argument("--ours", help="audit this dialogue stem instead of <run>/dialogue.flac (variants, faults)")
    u.add_argument("--accent-cal", help="ignored (the accent judge replaced language ID; kept for old scripts)")
    u.add_argument("--accent-score", default="mean", choices=["mean", "p_en", "w_en"],
                   help="language ID for the wrong-language check: VoxLingua107 P(en), Whisper P(en) or their mean")
    u.add_argument("--no-reel", action="store_true")
    u.add_argument("--label")

    c = sub.add_parser("accent-cal", help="score German lines spoken by an English-only voice vs a German one")
    c.add_argument("run_dir")
    c.add_argument("--out", required=True)
    c.add_argument("--n", type=int, default=12)

    v = sub.add_parser("validate", help="inject drop/swap/accent faults into a clean track and measure recall")
    v.add_argument("run_dir")
    v.add_argument("--out", required=True)
    v.add_argument("--clean", help="clean track (default: <run>/ref-vocals.flac, else dialogue.flac)")
    v.add_argument("--n", type=int, default=4, help="faults per type")
    v.add_argument("--seed", type=int, default=1)
    v.add_argument("--donor", help="speech of an unrelated speaker for swaps in single-speaker sections")
    v.add_argument("--accent-cal")

    m = sub.add_parser("compare-markers", help="flags vs Dave's marks: precision/recall per issue")
    m.add_argument("audit_dir")
    m.add_argument("markers")
    m.add_argument("--tolerance", type=float, default=1.5)
    m.add_argument("--offset", type=float, help="subtract from marker times (default: the section's start)")
    m.add_argument("--out", help="write <out>.json and <out>.md")

    t = sub.add_parser("accent-train", help="extract, cross-validate and fit the accent judge on labelled clips")
    t.add_argument("items", help="[{id, path, text, label 1/0, group, [start, end]}] json")
    t.add_argument("--work", required=True, help="feature cache + eval.json + model.json")
    t.add_argument("--layer", type=int, default=16)
    t.add_argument("--with-embedding", action="store_true", help="ship the pooled-state part too (channel-sensitive)")

    s = sub.add_parser("accent-score", help="the accent judge on clips: one json line per clip, worst first")
    s.add_argument("clips", nargs="+", help="audio files: takes of ONE line")
    s.add_argument("--text", required=True, help="the line's German text")

    x = ap.parse_args(argv)
    lock = x.gpu_lock or None
    if x.cpu:
        if x.cmd == "run":
            ap.error("--cpu: the stage program needs the GPU")
        os.environ["DUB_BENCH_CPU"] = "1"
        os.environ["CUDA_VISIBLE_DEVICES"] = ""
        lock = None
    if x.cmd == "run":
        from . import run
        run.run(x.section, x.out, variant=x.variant, stage=x.stage, extra_env=dict(x.env), lock=lock, hf_hub=x.hf_hub,
                lang=x.lang, chunk_s=x.chunk_seconds, first_s=x.first_chunk_seconds, only_reference=x.reference_only)
    elif x.cmd == "adopt":
        from . import run
        run.adopt(x.out, x.lines, x.orig, x.ours, x.background, x.reference, x.video, x.lang, x.start, x.provenance)
    elif x.cmd == "audit":
        from . import audit
        from .run import GpuLock
        with GpuLock(lock):
            audit.audit(x.run_dir, x.out, reference=x.reference, accent_cal=x.accent_cal, accent_how=x.accent_score,
                        reel=False, as_ours=x.ours, label=x.label)
        if not x.no_reel:
            F = json.load(open(os.path.join(x.out, "flags.json")))
            audit.make_reel(x.run_dir, os.path.abspath(x.out), F["flags"])
    elif x.cmd == "accent-cal":
        from . import calib
        from .run import GpuLock
        with GpuLock(lock):
            calib.accent_cal(x.run_dir, x.out, x.n)
    elif x.cmd == "validate":
        from . import calib
        from .run import GpuLock
        with GpuLock(lock):
            calib.validate(x.run_dir, x.out, clean=x.clean, n_per=x.n, seed=x.seed, donor=x.donor,
                           accent_cal=x.accent_cal)
    elif x.cmd == "compare-markers":
        from . import markers
        markers.main(x.audit_dir, x.markers, x.out, x.tolerance, x.offset)
    elif x.cmd == "accent-train":
        from . import accent_train
        from .run import GpuLock
        with GpuLock(lock):
            accent_train.main(x.items, x.work, layer=x.layer, use_emb=x.with_embedding)
    elif x.cmd == "accent-score":
        from . import accent
        from .run import GpuLock
        with GpuLock(lock):
            j = accent.AccentJudge()
            res = []
            for path in x.clips:
                r = j.score_file(path, x.text or "")
                r.pop("features", None)
                res.append(dict(clip=path, **r))
        for r in sorted(res, key=lambda r: -(r["severity"] or 0)):
            print(json.dumps(r, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
