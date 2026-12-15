# `nix run .#dub-bench -- <run|adopt|audit|accent-cal|validate|compare-markers> ...`:
# the real dubbing stages on a reference section outside dubd and the
# per-line audit of the result (../../tools/dub-bench, README there). GPU
# parts run on vit under the bench's GPU lock; the unit tests run in the
# package's checkPhase.
{ lib, ... }:
{
  perSystem =
    { pkgs, ... }:
    {
      packages = lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
        dub-bench = pkgs.callPackage ../../tools/dub-bench { };
      };
    };
}
