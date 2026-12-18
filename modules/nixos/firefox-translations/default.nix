# Firefox with local page translation for machines without home-manager
# Firefox (joy): the system Firefox gets ./prefs.nix (and WebGPU,
# ./webgpu.nix) as default prefs through a policy
# (/etc/firefox/policies/policies.json); the user can still change them
# in about:config.
#
# Machines with home-manager Firefox (amy, som, vit) get the same prefs
# through ../../home-manager/firefox.nix instead. This module refuses to
# evaluate there: Firefox reads /etc/firefox/policies/policies.json
# INSTEAD of the wrapper's distribution/policies.json, which would drop
# home-manager's policies.
{
  config,
  lib,
  options,
  ...
}:
let
  hmFirefoxUsers = lib.optionals (options ? home-manager.users) (
    builtins.filter (u: config.home-manager.users.${u}.programs.firefox.enable or false) (
      builtins.attrNames config.home-manager.users
    )
  );
in
{
  assertions = [
    {
      assertion = hmFirefoxUsers == [ ];
      message = "firefox-translations: home-manager Firefox (${toString hmFirefoxUsers}) gets ./prefs.nix from modules/home-manager/firefox.nix; this module's /etc policies would replace its policies.";
    }
  ];

  programs.firefox = {
    enable = true;
    preferences = import ./prefs.nix // import ./webgpu.nix;
    preferencesStatus = "default";
  };
}
