# Offline check of ../../modules/core/patches/hermes-chat-upload-1g.patch on
# the patched hermes package: the patch's own pytest file
# (tests/hermes_cli/test_chat_upload_1g.py; the wheel drops tests/, so it
# is taken from the patch; self-contained, no upstream conftest)
# against the installed modules. 1 GiB cap, 16 MiB data-URL read-back,
# the upload route on the standalone dashboard, the TUI gateway's
# file.attach redeeming a staged receipt of its own profile only, and the
# capped streamed copy.
{ pkgs, hermesPackage }:
let
  py = "${hermesPackage.hermesVenv}/bin/python3";
  pytestPath = pkgs.python314Packages.makePythonPath [ pkgs.python314Packages.pytest ];
in
pkgs.runCommand "hyperhermes-chat-upload-1g-check" { nativeBuildInputs = [ pkgs.patchutils ]; } ''
  export HOME=$TMPDIR/home
  mkdir -p $HOME src && cd src
  filterdiff -p1 -i 'tests/hermes_cli/test_chat_upload_1g.py' \
    ${../../modules/core/patches/hermes-chat-upload-1g.patch} | patch -p1 -F0
  PYTHONPATH=${pytestPath} ${py} -m pytest -q -p no:cacheprovider \
    tests/hermes_cli/test_chat_upload_1g.py 2>&1 | tee $out
  [ "''${PIPESTATUS[0]}" = 0 ]
''
