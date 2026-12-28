# The offline pytest checks of the hermes wheel patches, one shared runner.
#
# The wheel drops tests/, and from hermes v1 a test file no longer runs
# alone: it needs upstream's tests/ tree (tests/conftest.py's hermetic-home
# fixtures, tests/fixtures/, tests/_fixtures/, strict compat imports that
# refuse a moved module's old name). So the runner copies the pinned
# source's tests/ and pyproject.toml (the pytest options and markers), adds
# the test hunks of every wheel patch in package.nix order (as the wheel
# gets the code hunks), and runs the given test files against the installed,
# patched modules. The vault's broker directory points to a path that does
# not exist: these tests use the file vault, as on a host without a broker.
#
#   import ./patch-tests.nix { inherit pkgs hermesPackage hermes-agent; }
#     { name = "hyperhermes-x-check"; tests = [ "tests/..." ]; extra = ""; }
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
{
  name,
  tests,
  # Shell run after pytest passed, in the same build (cwd: the tests' src).
  extra ? "",
  # Split the test files over this many processes, for long lists. Fixed per
  # check, so that the same files share a process on every machine.
  shards ? 1,
  nativeBuildInputs ? [ ],
}:
let
  py = "${hermesPackage.hermesVenv}/bin/python3";
  pp = pkgs.python314Packages;
  pytestPath = pp.makePythonPath [
    pp.pytest
    pp.pytest-asyncio
    pp.pytest-timeout
    pp.hypothesis
  ];
  patches = (import ../modules/core/package-patches.nix).hermesWheelPatches;
  # Named `pytest`, by which hermes knows a test run (the file's docstring).
  runner = pkgs.runCommand "patch-tests-runner" { } "install -D ${./patch-tests-runner.py} $out/pytest";
in
pkgs.runCommand name
  {
    nativeBuildInputs = [ pkgs.patchutils ] ++ nativeBuildInputs;
  }
  ''
    export HOME=$TMPDIR/home
    mkdir -p $HOME src && cd src
    cp -r ${hermes-agent}/tests tests
    cp ${hermes-agent}/pyproject.toml .
    chmod -R u+w .
    ${pkgs.lib.concatMapStrings (p: ''
      filterdiff -p1 -i 'tests/*' ${p} | patch -p1 -F0 -s
    '') patches}
    # the user-facing texts some tests compare (else they see message keys)
    export HERMES_BUNDLED_LOCALES=${hermes-agent}/locales
    export PATCH_TESTS_SHARDS=${toString shards}
    export PATCH_TESTS_IO_ALLOWLIST=${hermes-agent}/persistence/core/io_guard_allowlist.txt
    PYTHONPATH=${pytestPath} ${py} ${runner}/pytest -q -pno:cacheprovider \
      ${pkgs.lib.concatStringsSep " " tests} 2>&1 | tee $out
    [ "''${PIPESTATUS[0]}" = 0 ]
    ${extra}
  ''
