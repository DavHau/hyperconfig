# som's part of ./default.nix: the voice agent's skill for the TV
# (./skill), how to use the scripts ./home-assistant.nix gives HA.
{
  pkgs,
  inputs,
  ...
}:
let
  skill = inputs.hyperhermes.lib.mkAgentSkill pkgs {
    name = "tv-remote";
    src = pkgs.lib.fileset.toSource {
      root = ./skill;
      fileset = ./skill/SKILL.md;
    };
  };
in
{
  # hyper.tvRemote.apps: the voice gateway's fast path opens these by name.
  imports = [ ./default.nix ];
  services.hyperhermes.agents.voice.skillDirs = [ "${skill}/share/skills" ];
}
