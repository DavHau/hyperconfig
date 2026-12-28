# The TV helper's unit tests against a fake TV: ./test_tv_play.py (title and
# argument checks, the stream step, the proof of playback, honest failures)
# and ./test_live_test.py (the hand-run ./live_test.py); and those of the
# watch pointer's bridge (./pointer/test_tv_pointer.py) against a TV that
# speaks adb, and of its service on the TV (./pointer/test_service.py) against
# stand-ins for Android. Flake check `tv-remote`.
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
    fileset = pkgs.lib.fileset.fileFilter (f: f.hasExt "py" || f.hasExt "java") ./.;
  };
in
pkgs.runCommand "tv-remote-check"
  {
    nativeBuildInputs = [
      python
      pkgs.jdk21_headless # as ./pointer/dex.nix
    ];
  }
  ''
    cd ${src}
    PYTHONDONTWRITEBYTECODE=1 python -m pytest -q -p no:cacheprovider test_tv_play.py test_live_test.py
    cd pointer
    PYTHONPATH=${src} PYTHONDONTWRITEBYTECODE=1 python -W ignore test_tv_pointer.py
    PYTHONDONTWRITEBYTECODE=1 python test_service.py
    touch $out
  ''
