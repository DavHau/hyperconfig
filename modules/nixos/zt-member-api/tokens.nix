# The bearer tokens of ./default.nix's clients (./clients.nix), one shared
# clan var `zt-member-api-<client>` each: imported by the controller (edi)
# and by the machine each client calls from (nas, for Roman's slot).
{ lib, pkgs, ... }:
{
  clan.core.vars.generators = lib.mapAttrs' (
    name: _:
    lib.nameValuePair "zt-member-api-${name}" {
      share = true;
      files.token = { };
      runtimeInputs = [ pkgs.openssl pkgs.coreutils ];
      script = ''
        openssl rand -hex 32 | tr -d '\n' > "$out"/token
      '';
    }
  ) (import ./clients.nix);
}
