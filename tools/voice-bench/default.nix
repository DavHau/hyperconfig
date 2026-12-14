# The voice bench (./README.md) as Nix outputs:
#   check   the deterministic part (./test_bench.py: case files, the Thai
#           number normalizer, the mock HA and the aircon script's
#           semantics, the voice brain's tool loop with a scripted model,
#           the gate's scoring), sandboxed, no network; flake check
#           `voice-bench`.
#   app     `voice-bench`: the model-dependent text suite (./run.py) against
#           the mock HA, run by hand or by the nightly job on som (needs a
#           model endpoint and key: VB_BASE, VB_MODEL, VB_KEY_CMD).
{ pkgs }:
let
  python = pkgs.python3.withPackages (ps: [
    ps.aiohttp
    ps.pyyaml
    ps.pytest
    ps.numpy
  ]);
  src = pkgs.lib.fileset.toSource {
    root = ../..;
    fileset = pkgs.lib.fileset.unions [
      ./.
      ../../modules/nixos/voice-gateway/brain.py
    ];
  };
in
{
  check = pkgs.runCommand "voice-bench-check" { nativeBuildInputs = [ python ]; } ''
    cp -r ${src} src && chmod -R u+w src
    cd src/tools/voice-bench
    python -m pytest -q -p no:cacheprovider test_bench.py
    python run.py --check-only --out "$TMPDIR/none"
    touch $out
  '';
  app = pkgs.writeShellScriptBin "voice-bench" ''
    exec ${python}/bin/python3 ${src}/tools/voice-bench/run.py "$@"
  '';
}
