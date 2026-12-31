# packages.phone-adb-apk: the phone app of ../nixos/phone-adb, unsigned and
# without a server address, built with hyperhermes' Android builder and SDK
# (its own pinned nixpkgs), as ./voice-unlock.nix does.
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
        phone-adb-apk = androidPkgs.callPackage ../nixos/phone-adb/android/package.nix {
          inherit (androidPkgs.callPackage "${inputs.hyperhermes}/pkgs/android-apps/builder.nix" { }) app;
        };
      };
    };
}
