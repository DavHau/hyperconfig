/*
  The desk half of the voice unlock code (./default.nix): on Dave's
  desktop (amy) the noctalia bar shows the open request's one-time code.

    - voice-unlock-desk (user service of the desktop user, ./desk.py):
      long-polls som's voice gateway, GET http://[som ygg]:deskPort/
      v1/pending with the shared bearer var voice-desk-token (./desk-token.nix) (deployed
      0400 to the desktop user), and keeps $XDG_RUNTIME_DIR/
      voice-unlock.json (0600) for the bar. som admits deskPort only from
      the ygg addresses of hyper.voiceGateway.deskMachines; the token keeps
      other local users of this machine out.
    - ./noctalia-plugin (`hyperconfig/voice-unlock`): reads that file,
      hidden unless a code is open.
  Tested by ./test-desk.nix (plugin smoke under luau, poller against a
  stub gateway).
*/
{
  config,
  lib,
  pkgs,
  options,
  inputs,
  ...
}:
let
  user = config.hyper.daveDesktop.user;
  somYgg = inputs.clan-core.clanLib.getPublicValue {
    flake = config.clan.core.settings.directory;
    machine = "som";
    generator = "yggdrasil";
    file = "address";
  };
  deskPort = 8654; # som's hyper.voiceGateway.deskPort
in
{
  imports = [ ./desk-token.nix ];
  config = lib.mkMerge [
    {
      clan.core.vars.generators.voice-desk-token.files.token.owner = user;

      systemd.user.services.voice-unlock-desk = {
        description = "Voice unlock code for the bar (long-polls som's voice gateway)";
        wantedBy = [ "graphical-session.target" ];
        partOf = [ "graphical-session.target" ];
        unitConfig.ConditionUser = user;
        environment = {
          VOICE_DESK_URL = "http://[${somYgg}]:${toString deskPort}";
          VOICE_DESK_TOKEN_FILE = config.clan.core.vars.generators.voice-desk-token.files.token.path;
        };
        serviceConfig = {
          ExecStart = "${pkgs.python3}/bin/python3 -P ${./desk.py}";
          Restart = "always";
          RestartSec = 5;
        };
      };
    }
    (lib.optionalAttrs (options ? services.noctalia) {
      services.noctalia = lib.mkIf config.services.noctalia.enable {
        plugins.voice-unlock = ./noctalia-plugin;
        settings = {
          # First in the right-hand group: the code is what matters then.
          bar.default.end = lib.mkOrder 300 [ "voice-unlock" ];
          widget.voice-unlock.type = "hyperconfig/voice-unlock:code";
        };
      };
    })
  ];
}
