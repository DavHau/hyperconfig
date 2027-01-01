# `androidPkgs`, a perSystem argument: hyperhermes' Android builder's own pinned
# nixpkgs (nixpkgs-android-apps) with the SDK's license accepted, for the phone
# apps built here (./headwind-mdm.nix, ./pebble-link.nix, ./phone-adb.nix,
# ./voice-unlock.nix).
{ inputs, ... }:
{
  perSystem =
    { system, ... }:
    {
      _module.args.androidPkgs = import inputs.hyperhermes.inputs.nixpkgs-android-apps {
        inherit system;
        config = {
          android_sdk.accept_license = true;
          allowUnfree = true;
        };
      };
    };
}
