# `nix run .#voice-bench -- --out <dir> [--repeat 3] [--pipeline hermes|brain|legacy] [--speed]`:
# the voice bench's model-dependent text suite against its mock Home
# Assistant (../../tools/voice-bench, README there). The hermes pipeline
# and --speed run the real hermes agent: VB_HERMES_PYTHON = the voice
# agent's hermes Python (README). Its deterministic part is the flake
# check `voice-bench` (flake.nix).
{ lib, ... }:
{
  perSystem =
    { pkgs, ... }:
    {
      apps.voice-bench = {
        type = "app";
        program = lib.getExe (import ../../tools/voice-bench { inherit pkgs; }).app;
      };
    };
}
