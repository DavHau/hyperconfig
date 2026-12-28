# Roman's watch, controlled by his own Agave (the space agave-roman)
# through his phone (../../modules/nixos/pebble-link). What is on it is his:
# ~/fleet/pebble in his Agave, applied from there without a deploy of som.
#
# No voiceSocket and no pointer: Dave's voice assistant and his TV do not
# answer this watch, a double tap ends in "Switched off on phone". No adb: that
# key is root's here, for Dave's phone.
{
  config,
  lib,
  ...
}:
let
  # One app per house, each with a user of its own there, `pebble-watch`, no
  # admin (../../home-assistant/hosts.nix; `nix run .#home-assistant-apply`
  # creates it and stores its token in these vars; there too: how to shut
  # the watch out).
  houses = {
    casa = "https://casa.bruch-bu.de";
    playa = "https://playa.bruch-bu.de";
  };
  generator = house: "pebble-roman-home-assistant-${house}";
in
{
  clan.core.vars.generators = lib.mapAttrs' (
    house: url:
    lib.nameValuePair (generator house) {
      prompts.token = {
        type = "hidden";
        persist = true;
        description = "long-lived access token of the Home Assistant user pebble-watch at ${url}";
      };
      files.token.restartUnits = [ "pebble-link-roman.service" ];
    }
  ) houses;

  hyper.pebbleLink.instances.roman = {
    uid = 1243;
    host = "watch-roman.davhau.com";
    space = {
      name = "agave-roman";
      user = "t-infra";
    };
    watch = "$HOME/fleet/pebble/result";
    # Any build: he changes the app himself, and it is his own Home Assistant.
    presets = lib.mapAttrs' (
      house: url:
      lib.nameValuePair "home-assistant-${house}" {
        inherit url;
        pbw = null;
        tokenFile = config.clan.core.vars.generators.${generator house}.files.token.path;
      }
    ) houses;
    release = { inherit (config.hyper.pebbleLink.instances.dave.release) signer; };
  };
}
