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
  runner = pkgs.writeText "run-pytest.py" ''
    import os
    import sys

    import pytest

    import agent.vault_store as vault_store
    import persistence.core.io_guard as io_guard

    vault_store.BROKER_DIR = "/nonexistent/hermes-vault"
    # The package is installed elsewhere than this tests/ tree: name the tree's files as upstream's
    # lock guard lists them (tests/...).
    roots = (*io_guard._root_prefixes(), os.getcwd() + os.sep)
    io_guard._root_prefixes = lambda: roots
    # The wheel leaves that list out.
    with open("${hermes-agent}/persistence/core/io_guard_allowlist.txt", encoding="utf-8") as f:
        known = frozenset(line for line in map(str.strip, f) if line and not line.startswith("#"))
    io_guard.allowlist = lambda: known
    # A test's multiprocessing "spawn" child imports this file again: it must not run the suite.
    if __name__ == "__main__":
        sys.exit(pytest.main(sys.argv[1:]))
  '';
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
    PYTHONPATH=${pytestPath} ${py} ${runner} -q -p no:cacheprovider \
      ${pkgs.lib.concatStringsSep " " tests} 2>&1 | tee $out
    [ "''${PIPESTATUS[0]}" = 0 ]
    ${extra}
  ''
