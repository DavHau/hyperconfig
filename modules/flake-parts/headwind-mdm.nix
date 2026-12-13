# packages.headwind-mdm-agent-apk: Headwind MDM's Android agent for our
# server (../nixos/headwind-mdm/agent), unsigned. Built with hyperhermes'
# Android builder and SDK (its own pinned nixpkgs, nixpkgs-android-apps) on
# Gradle 8 (the app's AGP 8.13 refuses Gradle 9); som's
# headwind-mdm-agent-sign.service adds the secrets and signs it.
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
      builder = androidPkgs.callPackage "${inputs.hyperhermes}/pkgs/android-apps/builder.nix" {
        gradle_9 = androidPkgs.gradle_8;
      };
    in
    {
      packages = pkgs.lib.optionalAttrs (system == "x86_64-linux") {
        headwind-mdm-agent-apk = androidPkgs.callPackage ../nixos/headwind-mdm/agent/package.nix {
          inherit (builder) app;
        };
      };
    };
}
