/*
  An aircon control in the desktop's noctalia bar: the living-room AC at
  home (Home Assistant on cm-pi, climate.aircon_living_room_aircon_living_room)
  as a bar item (mode glyph + target, grey when off/unavailable/unreachable)
  and a popup to control it (power, target, mode, fan, swing, preset).
  Design and states: ./DESIGN.md.

  Three parts:
    - ./ha_climate.py, installed as `ha-climate`: `watch` streams the
      entity's state over HA's websocket (state_changed subscription,
      reconnects with backoff), `call <service> <json>` posts one climate
      service for that entity. It reads the token from the clan var; the
      plugin never sees it. Only the climate services the widget uses, one
      data key each, no turn_on.
    - ./noctalia-plugin (`hyperconfig/ha-climate`): a service entry owning
      the helper (optimistic changes, 700 ms debounce on the target, 8 s
      confirm timeout, rollback; restarts the helper only when it exited),
      the bar item and the popup.
    - the token: var `ha-climate-token`, a long-lived token of the HA user
      `aircon-widget`, whose only group's policy grants exactly this entity
      (read + control: HA's entity_ids policy), nothing else. A persisted
      prompt: minted on cm-pi and stored with `clan vars set <machine>
      ha-climate-token/token`; readable by the desktop user only.
  HA is reached over yggdrasil (cm-pi.d), so the same URL works at home
  and away.

  Nothing in the bar turns the AC on: scrolling while it is off only shows
  a hint, right click only turns it off; powering on is the popup's power
  button or a mode tile. Power on restores the last mode it ran in
  (remembered by the plugin), not HA's generic turn_on (that would pick
  heat for this entity).

  The bar picks up a new plugin at noctalia's next start (`systemctl --user
  restart noctalia-shell`). After HA rejected the token the helper waits for
  the var to change (checked every minute) before logging in again, so a
  revoked token can't get amy banned by HA's failed-login counter.
*/
{
  config,
  lib,
  pkgs,
  options,
  ...
}:
let
  url = "http://cm-pi.d:8123";
  entity = "climate.aircon_living_room_aircon_living_room";
  token = config.clan.core.vars.generators.ha-climate-token.files.token.path;

  python = pkgs.python3.withPackages (p: [ p.websockets ]);
  helper = pkgs.writeShellApplication {
    name = "ha-climate";
    text = ''
      export HA_CLIMATE_URL=${lib.escapeShellArg url}
      export HA_CLIMATE_ENTITY=${lib.escapeShellArg entity}
      export HA_CLIMATE_TOKEN_FILE=${lib.escapeShellArg token}
      exec ${python.interpreter} -P ${./ha_climate.py} "$@"
    '';
  };
in
lib.mkMerge [
  {
    clan.core.vars.generators.ha-climate-token = {
      prompts.token = {
        type = "hidden";
        persist = true;
        description = "HA long-lived token of the HA user aircon-widget (cm-pi; may only read and control ${entity})";
      };
      # deployed 0400: the desktop user only
      files.token.owner = config.hyper.daveDesktop.user;
    };

    environment.systemPackages = [ helper ];
  }
  (lib.optionalAttrs (options ? services.noctalia) {
    services.noctalia = lib.mkIf config.services.noctalia.enable {
      plugins.ha-climate = ./noctalia-plugin;
      settings = {
        # right-hand group, after restart-needed (400), before the base widgets (mkBefore = 500)
        bar.default.end = lib.mkOrder 450 [ "aircon" ];
        widget.aircon.type = "hyperconfig/ha-climate:bar";
      };
    };
  })
]
