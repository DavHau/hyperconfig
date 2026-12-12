# roman's (./hermes-agents.nix) client `roman-hermes` of edi's zt-eu member
# API (../../modules/nixos/zt-member-api), the access Roman's Agave has
# (Dave, D69): it adds, lists and removes its own members (Roman's devices)
# of zt-eu. The token (shared clan var zt-member-api-roman-hermes, also on
# edi) rides secretEnv into the agent's 0600 .env as ZT_MEMBER_API_TOKEN;
# roman's uid is a noLan user (./hermes-agents-data.nix), so edi's zt-eu
# address is opened on the API's port only.
{ config, ... }:
let
  agent = "roman";
in
{
  imports = [ ../../modules/nixos/zt-member-api/tokens.nix ];
  hyper.ztMemberApiTokens.clients = [ "roman-hermes" ];

  hyper.ztEuLanGuard.noLan.allow.${agent} = [
    {
      # edi's zt-eu IPv4 (from the pool, kept by its member record)
      address = "10.194.0.192";
      ports = [ 9980 ];
    }
  ];

  services.hyperhermes.agents.${agent}.secretEnv.ZT_MEMBER_API_TOKEN =
    config.clan.core.vars.generators.zt-member-api-roman-hermes.files.token.path;

  clan.core.vars.generators.zt-member-api-roman-hermes.files.token.restartUnits = [
    "hermes-agent-${agent}.service"
  ];
}
