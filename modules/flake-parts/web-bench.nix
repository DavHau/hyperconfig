{ lib, ... }: {
  perSystem = { pkgs, inputs', ... }: {
    # x86_64-linux only: the Camoucat release is a prebuilt x86_64 binary.
    packages = lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
      # Camoucat and CaptchaKraken are hyperhermes' builds (its browser
      # feature), against our nixpkgs through the input's follows.
      web-bench = pkgs.callPackage ../../tools/web-bench {
        inherit (inputs'.hyperhermes.packages) camoucat camoucat-python captchakraken-python;
      };
    };
    # hyperhermes' launch check against our nixpkgs (another Playwright than
    # its own lock's), which web-bench and som's agents use.
    checks = lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
      inherit (inputs'.hyperhermes.checks) camoucat;
    };
  };
}
