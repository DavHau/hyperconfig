# packages.pebble-link-apk: the phone app of ../nixos/pebble-link, unsigned
# and without a server address, built with hyperhermes' Android builder and
# SDK (its own pinned nixpkgs), as ./voice-unlock.nix does.
{ inputs, ... }:
{
  perSystem =
    { pkgs, system, ... }:
    let
      androidPkgs = import inputs.hyperhermes.inputs.nixpkgs-android-apps {
        inherit system;
        config = {
          android_sdk.accept_license = true;
          allowUnfree = true;
        };
      };
    in
    {
      packages = pkgs.lib.optionalAttrs (system == "x86_64-linux") {
        pebble-link-apk = androidPkgs.callPackage ../nixos/pebble-link/android/package.nix {
          inherit (androidPkgs.callPackage "${inputs.hyperhermes}/pkgs/android-apps/builder.nix" { }) app;
        };
      };
    };
}
