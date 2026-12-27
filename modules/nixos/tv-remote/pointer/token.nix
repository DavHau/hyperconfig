# What proves to the bridge (./default.nix, cm-pi) that a session comes from
# pebble-link's daemon (./front.nix, som), which lets only approved phones in.
{ pkgs, ... }:
{
  clan.core.vars.generators.tv-pointer-token = {
    share = true;
    files.token.restartUnits = [
      "tv-pointer.service"
      "pebble-link.service"
    ];
    runtimeInputs = [
      pkgs.buildPackages.openssl
      pkgs.buildPackages.coreutils
    ];
    script = ''
      openssl rand -hex 32 | tr -d '\n' > "$out"/token
    '';
  };
}
