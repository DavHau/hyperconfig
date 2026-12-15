"""dub-bench only (never in production): loaded by every Python process
of a bench stage run, as `sitecustomize` (this dir is first on their
PYTHONPATH, so it shadows the interpreter's own sitecustomize, which it
then runs: nixpkgs' NIX_PYTHONPATH handling stays intact; usercustomize
is no option, the stage's interpreters run without user site).

The voice stage deletes a chunk's takes/ and refs/ once voice.flac is
written; the bench keeps them so lines.json can name per line the winning
take, every scored take and the reference clip. Every other deletion goes
through unchanged. DUB_BENCH_KEEP=0 turns the shim off."""
import os
import shutil
import sys

_rmtree = shutil.rmtree


def _keeping_rmtree(path, *a, **kw):
    p = os.fspath(path).rstrip("/")
    if os.path.basename(p) in ("takes", "refs") and "/voice/chunk-" in p:
        return None
    return _rmtree(path, *a, **kw)


if os.environ.get("DUB_BENCH_KEEP", "1") == "1":
    shutil.rmtree = _keeping_rmtree

# the shadowed sitecustomize (nixpkgs' NIX_PYTHONPATH loader)
_here = os.path.dirname(os.path.abspath(__file__))
for _d in sys.path:
    _f = os.path.join(_d or ".", "sitecustomize.py")
    if os.path.abspath(_d or ".") != _here and os.path.isfile(_f):
        with open(_f) as _fh:
            exec(compile(_fh.read(), _f, "exec"), {"__name__": "sitecustomize", "__file__": _f})
        break
