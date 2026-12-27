# The TV helper's unit tests (./test_tv_play.py): title and argument checks,
# the stream step, the proof of playback and honest failures against a fake
# TV. Flake check `tv-remote`.
{ pkgs }:
let
  python = pkgs.python3.withPackages (ps: [
    ps.adb-shell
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
  PYTHONDONTWRITEBYTECODE=1 python -m pytest -q -p no:cacheprovider test_tv_play.py
  touch $out
''
