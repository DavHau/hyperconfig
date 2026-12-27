# The TV helper's unit tests against a fake TV: ./test_tv_play.py (title and
# argument checks, the stream step, the proof of playback, honest failures)
# and ./test_live_test.py (the hand-run ./live_test.py); and those of the
# watch pointer's bridge (./pointer/test_tv_pointer.py) against a TV that
# speaks adb. Flake check `tv-remote`.
{ pkgs }:
let
  python = pkgs.python3.withPackages (ps: [
    ps.adb-shell
    ps.aiohttp
    ps.cryptography
    ps.pytest
  ]);
  src = pkgs.lib.fileset.toSource {
    root = ./.;
    fileset = pkgs.lib.fileset.fileFilter (f: f.hasExt "py") ./.;
  };
in
pkgs.runCommand "tv-remote-check" { nativeBuildInputs = [ python ]; } ''
  cd ${src}
  PYTHONDONTWRITEBYTECODE=1 python -m pytest -q -p no:cacheprovider test_tv_play.py test_live_test.py
  cd pointer
  PYTHONPATH=${src} PYTHONDONTWRITEBYTECODE=1 python -W ignore test_tv_pointer.py
  touch $out
''
