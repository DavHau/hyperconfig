# A guest module: the skill `name` of this repository for the agents of the space. In an Agave (./agave) it is linked
# into the tenant's ~/.omp/agent/skills like upstream's own: an update of this repository updates it, and nothing of
# the tenant's is overwritten. At /etc/<unit>/skill, linked by <unit>-skill.service.
# Users: ./pebble-workshop.nix, ../headwind-mdm/{phone-access,own-server}.nix.
{
  unit,
  name,
  source,
}:
{ config, lib, ... }:
let
  agave = config.services.agave.enable or false;
  user = if agave then "t-infra" else config.space.user;
  home = config.users.users.${user}.home;
  skill = "/etc/${unit}/skill";
in
{
  environment.etc."${unit}/skill".source = source;
  systemd.services."${unit}-skill" = {
    description = "Link the skill ${name} for ${user}'s agents";
    # with agave-setup: an import (./agave/import.sh) replaces the home
    wantedBy = [ "multi-user.target" ] ++ lib.optional agave "agave-setup.service";
    partOf = lib.optional agave "agave-setup.service";
    after = lib.optional agave "agave-setup.service";
    restartTriggers = [ source ];
    unitConfig.ConditionPathIsDirectory = home;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = user;
    };
    # Only our own link is replaced: anything else there is the tenant's own version.
    script = ''
      d=${home}/${if agave then ".omp/agent/skills" else ".agents/skills"}
      mkdir -p "$d"
      l=$d/${name}
      if [ ! -e "$l" ] && [ ! -L "$l" ]; then
        ln -s ${skill} "$l"
      elif [ "$(readlink "$l")" != ${skill} ]; then
        echo "$l is not our link, left alone"
      fi
    '';
  };
}
