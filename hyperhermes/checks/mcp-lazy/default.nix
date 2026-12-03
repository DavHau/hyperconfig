# Offline check of ../../modules/core/patches/hermes-mcp-lazy-absent-ttl.patch
# on the patched hermes package: the patch's own pytest file (the wheel
# drops tests/, so it is taken from the patch) plus upstream's lazy-start
# and schema-cache tests against the installed modules. A tools/list
# without ttlMs leaves a cache entry that a `lazy: true` server can start
# from; a sent ttlMs keeps its meaning.
{ pkgs, hermesPackage, hermes-agent }:
let
  py = "${hermesPackage.hermesVenv}/bin/python3";
  pytestPath = pkgs.python314Packages.makePythonPath [ pkgs.python314Packages.pytest ];
in
pkgs.runCommand "hyperhermes-mcp-lazy-check" { nativeBuildInputs = [ pkgs.patchutils ]; } ''
  export HOME=$TMPDIR/home
  mkdir -p $HOME src/tests/tools && cd src
  filterdiff -p1 -i 'tests/*' ${../../modules/core/patches/hermes-mcp-lazy-absent-ttl.patch} | patch -p1 -F0
  cp ${hermes-agent}/tests/tools/test_mcp_lazy_start.py ${hermes-agent}/tests/tools/test_mcp_schema_cache_ttl.py tests/tools/
  PYTHONPATH=${pytestPath} ${py} -m pytest -q -p no:cacheprovider tests/tools 2>&1 | tee $out
  [ "''${PIPESTATUS[0]}" = 0 ]
''
