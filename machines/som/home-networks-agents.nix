# The home-networks skill (./home-networks-skill) for the som agents that
# may reach Roman's home LANs over zt-eu (../../home-networks): roman and
# Dave's dave-hermes; roman's root ssh to the sites' routers
# (./roman-site-routers.nix).
{
  inputs,
  lib,
  pkgs,
  ...
}:
let
  skill = inputs.hyperhermes.lib.mkAgentSkill pkgs {
    name = "home-networks";
    src = lib.fileset.toSource {
      root = ./home-networks-skill;
      fileset = ./home-networks-skill/SKILL.md;
    };
  };
in
{
  imports = [ ./roman-site-routers.nix ];

  services.hyperhermes.agents = lib.genAttrs [ "roman" "dave-hermes" ] (_: {
    skillDirs = [ "${skill}/share/skills" ];
  });
}
