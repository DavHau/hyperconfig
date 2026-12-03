# Offline check of ../../modules/core/patches/hermes-dashboard-idle-exit.patch
# on the patched hermes package: the patch's own pytest file
# (tests/hermes_cli/test_dashboard_idle_exit_on_demand.py; the wheel drops
# tests/, so it is taken from the patch) against the installed modules. HTTP
# requests in flight count as clients; the watchdog waits for the idle
# window, for no background work and for the retirement fence;
# dashboard.idle_exit_seconds arms it for a plain dashboard. The unit side
# (start on connection, idle exit, nothing lost) is ../core.
{ pkgs, hermesPackage }:
let
  py = "${hermesPackage.hermesVenv}/bin/python3";
  pytestPath = pkgs.python314Packages.makePythonPath [ pkgs.python314Packages.pytest ];
in
pkgs.runCommand "hyperhermes-dashboard-idle-exit-check" { nativeBuildInputs = [ pkgs.patchutils ]; } ''
  export HOME=$TMPDIR/home
  mkdir -p $HOME src && cd src
  filterdiff -p1 -i 'tests/*' ${../../modules/core/patches/hermes-dashboard-idle-exit.patch} | patch -p1 -F0
  PYTHONPATH=${pytestPath} ${py} -m pytest -q -p no:cacheprovider \
    tests/hermes_cli/test_dashboard_idle_exit_on_demand.py 2>&1 | tee $out
  [ "''${PIPESTATUS[0]}" = 0 ]
''
