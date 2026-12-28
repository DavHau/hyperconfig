# Test of ../../tools/land-build: what a landing builds before it is pushed
# (land.sh of the skill fleet-change-delegation calls it).
{ ... }:
{
  perSystem =
    { pkgs, ... }:
    {
      checks.land-build =
        pkgs.runCommand "land-build-test"
          {
            nativeBuildInputs = [
              pkgs.python3
              pkgs.git
            ];
          }
          ''
            PYTHONDONTWRITEBYTECODE=1 python3 ${../../tools/land-build}/test_land_build.py
            touch $out
          '';
    };
}
