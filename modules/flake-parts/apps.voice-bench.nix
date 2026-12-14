# `nix run .#voice-bench -- --out <dir> [--repeat 3] [--pipeline brain|legacy]`:
# the voice bench's model-dependent text suite against its mock Home
# Assistant (../../tools/voice-bench, README there). Its deterministic part
# is the flake check `voice-bench` (flake.nix).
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
