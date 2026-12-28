# packages.pebble-link-apk: the phone app of ../nixos/pebble-link, unsigned
# and without a server address, built with hyperhermes' Android builder and
# SDK (its own pinned nixpkgs), as ./voice-unlock.nix does.
# legacyPackages.pebble-apps.<name>: the faces and apps for the watch.
# packages.pebble-emulator: the emulated watch and the python its tests use.
# packages.pebble-workshop: builds, tests and applies faces, apps and firmware
# (../nixos/pebble-workshop).
# packages.pebble-watch: the declared watch, for `pebblectl plan|apply`.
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
      pebble-apps = pkgs.callPackage ../nixos/pebble-link/apps { };
      pebble-emulator = pkgs.callPackage ../nixos/pebble-link/emulator { };
    in
    {
      legacyPackages = pkgs.lib.optionalAttrs (system == "x86_64-linux") { inherit pebble-apps; };
      packages = pkgs.lib.optionalAttrs (system == "x86_64-linux") {
        pebble-link-apk = androidPkgs.callPackage ../nixos/pebble-link/android/package.nix {
          inherit (androidPkgs.callPackage "${inputs.hyperhermes}/pkgs/android-apps/builder.nix" { }) app;
          # The Android pin's rsync 3.5.0 fails below a directory it cannot list.
          inherit (pkgs) rsync;
        };
        inherit pebble-emulator;
        pebble-workshop = pkgs.callPackage ../nixos/pebble-workshop { inherit pebble-apps pebble-emulator; };
        tv-pointer-dex = androidPkgs.callPackage ../nixos/tv-remote/pointer/dex.nix {
          androidHome = inputs.self.packages.${system}.pebble-link-apk.ANDROID_HOME;
        };
        pebble-watch = pkgs.writeText "pebble-watch.json" (
          builtins.toJSON (import ../../machines/som/pebble-watch.nix { apps = pebble-apps; })
        );
      };
    };
}
