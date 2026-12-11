# ./pins.py's unit tests (./test_pins.py, no network) and its `audit` of
# the real tree: every .nix file with a fetcher call is in ./pins.json
# (followed or frozen with a reason) and every registered regex matches
# exactly once, so a refactor that breaks a pin's pattern fails here, not
# on the weekly run.
{ pkgs, src }:
let
  # only the .nix files and the registry: a change elsewhere doesn't rerun it
  tree = pkgs.lib.fileset.toSource {
    root = src;
    fileset = pkgs.lib.fileset.unions [
      (pkgs.lib.fileset.fileFilter (f: f.hasExt "nix") src)
      ./pins.json
    ];
  };
in
pkgs.runCommand "inputs-bump-pins-test"
  {
    nativeBuildInputs = [
      pkgs.python3
      pkgs.git
    ];
  }
  ''
    cp ${./pins.py} pins.py
    cp ${./test_pins.py} test_pins.py
    HOME=$TMPDIR python3 -m unittest -v test_pins
    python3 pins.py --root ${tree} audit
    touch $out
  ''
