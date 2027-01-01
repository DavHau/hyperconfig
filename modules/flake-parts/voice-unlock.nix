# packages.voice-unlock-apk / voice-unlock-pbw: the voice gateway's phone app
# and Pebble watchapp (../nixos/voice-gateway/{android,pebble}). The APK is
# built with hyperhermes' Android builder and SDK (its own pinned nixpkgs,
# nixpkgs-android-apps), unsigned: som's services.hyperhermes.androidApps
# signs and serves it.
{ inputs, ... }:
{
  perSystem =
    {
      pkgs,
      system,
      androidPkgs,
      ...
    }:
    {
      packages = pkgs.lib.optionalAttrs (system == "x86_64-linux") {
        voice-unlock-apk = androidPkgs.callPackage ../nixos/voice-gateway/android/package.nix {
          inherit (androidPkgs.callPackage "${inputs.hyperhermes}/pkgs/android-apps/builder.nix" { }) app;
        };
        voice-unlock-pbw = pkgs.callPackage ../nixos/voice-gateway/pebble/package.nix { };
      };
    };
}
