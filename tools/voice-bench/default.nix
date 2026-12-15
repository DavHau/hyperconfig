# The voice bench (./README.md) as Nix outputs:
#   check   the deterministic part (./test_bench.py: case files, the Thai
#           number normalizer and the voice guards, the mock HA, its MCP
#           and SearXNG stand-ins, the aircon script's semantics, the
#           brain baseline's tool loop with a scripted model, the gate's
#           scoring), sandboxed, no network; flake check `voice-bench`.
#   app     `voice-bench`: the model-dependent text suite (./run.py) against
#           the mock HA, run by hand (needs a model endpoint and key:
#           VB_BASE, VB_MODEL, VB_KEY_CMD). The `hermes` pipeline (default)
#           and `--speed` run the real hermes agent and so run.py itself
#           under VB_HERMES_PYTHON (the voice agent's hermes Python).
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
      ../../modules/nixos/voice-gateway/guard.py
      ../../modules/nixos/voice-gateway/policy.py
      ../../modules/nixos/voice-gateway/skills
      ../../modules/nixos/voice-gateway/voice_agent.py
      ../../modules/nixos/voice-gateway/voice-agent.json
      ../../modules/nixos/voice-gateway/hermes-plugin
    ];
  };
in
{
  check = pkgs.runCommand "voice-bench-check" { nativeBuildInputs = [ python ]; } ''
    cp -r ${src} src && chmod -R u+w src
    cd src/tools/voice-bench
    python -m pytest -q -p no:cacheprovider test_bench.py
    python run.py --check-only --out "$TMPDIR/none"
    python run.py --check-only --cases speed.yaml --out "$TMPDIR/none"
    touch $out
  '';
  app = pkgs.writeShellScriptBin "voice-bench" ''
    exec ''${VB_HERMES_PYTHON:-${python}/bin/python3} ${src}/tools/voice-bench/run.py "$@"
  '';
}
