# The clan var voice-desk-token: the bearer the desk bar (./desk.nix, amy)
# sends to the router's deskPort (./default.nix, som) for the open unlock
# codes. Shared, but imported only by those two (not ./shared-vars.nix,
# which edi and cm-pi import too); each sets the owner of its copy.
{ pkgs, ... }:
let
  bp = pkgs.buildPackages;
in
{
  clan.core.vars.generators.voice-desk-token = {
    share = true;
    files.token = { };
    runtimeInputs = [
      bp.openssl
      bp.coreutils
    ];
    script = ''
      openssl rand -hex 32 | tr -d '\n' > "$out"/token
    '';
  };
}
