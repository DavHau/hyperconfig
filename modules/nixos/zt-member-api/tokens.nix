# The bearer tokens of ./default.nix's clients (./clients.nix), one shared
# clan var `zt-member-api-<client>` each: declared by the controller (edi:
# every client) and by the machine each client calls from, which lists
# only its own in `hyper.ztMemberApiTokens.clients` (nas: Roman's slot;
# som: Roman's hermes agent), so no machine holds another client's token.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  clients = import ./clients.nix;
in
{
  options.hyper.ztMemberApiTokens.clients = lib.mkOption {
    type = lib.types.listOf (lib.types.enum (lib.attrNames clients));
    default = lib.attrNames clients;
    description = "The clients of ./clients.nix whose token generator this machine declares (default: all of them, for the controller).";
  };

  config.clan.core.vars.generators = lib.listToAttrs (
    map (
      name:
      lib.nameValuePair "zt-member-api-${name}" {
        share = true;
        files.token = { };
        runtimeInputs = [
          pkgs.openssl
          pkgs.coreutils
        ];
        script = ''
          openssl rand -hex 32 | tr -d '\n' > "$out"/token
        '';
      }
    ) config.hyper.ztMemberApiTokens.clients
  );
}
