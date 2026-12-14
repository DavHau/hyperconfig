# cm-pi's part of the voice reset (../../../docs/voice-sophon-v2.md, "Voice brain"):
# the aircons get names a voice can tell apart, and one exposed HA script,
# aircon_set, sets mode and target in one call, so ANY Assist-backed agent
# (HA's own LLM agent, the voice brain ./brain.py behind Sophon) can switch
# the aircon on in COOL.
#
# Why a script: HA's Assist/MCP API has no tool for the HVAC mode (only
# HassClimateSetTemperature), and HassTurnOn on a climate entity calls
# climate.turn_on, which HA 2026.12 implements as "the first of heat_cool,
# heat, cool the entity supports": HEAT on the Haier units. The script never
# calls turn_on: "on" is climate.set_hvac_mode / set_temperature with
# hvac_mode, cool unless another mode is asked for. Mode and target in one
# climate.set_temperature call = one IR frame (the IR unit executes every
# intermediate command).
#
# Same mechanism as ../tv-remote/home-assistant.nix: a package file in
# /var/lib/hass/packages and ../tv-remote/ha_seed.py in HA's ExecStartPre
# (names, aliases, areas, Assist exposure in core.entity_registry, edited
# while HA is stopped). The living-room unit is the one Dave uses (his bar
# widget ../ha-climate, all voice turn-ons in the recorder): it gets the
# plain aliases (aircon, Klimaanlage, แอร์). The dead mitsubishi entity in
# the living room is hidden from Assist (it made "the living room aircon"
# ambiguous).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  configDir = config.services.home-assistant.configDir;
  living = "climate.aircon_living_room_aircon_living_room";
  bedroom = "climate.aircon_bed_room_aircon_bed_room";

  package.script.aircon_set = {
    alias = "Aircon set";
    description = "Switch an aircon on, off or to another mode and/or set its target temperature, in one call. Turning an aircon on means cool unless another mode is asked for. Use this for every aircon request (air conditioner, Klimaanlage, แอร์), never HassTurnOn or HassTurnOff.";
    icon = "mdi:air-conditioner";
    mode = "queued";
    max = 3;
    fields = {
      aircon = {
        description = "Which aircon: living room (default) or bedroom";
        selector.select.options = [ "living room" "bedroom" ];
      };
      hvac_mode = {
        description = "cool = switch on (the default without a temperature), heat, dry, fan_only, auto, off; keep = only change the temperature (the default when only a temperature is given)";
        selector.select.options = [ "cool" "heat" "dry" "fan_only" "auto" "off" "keep" ];
      };
      temperature = {
        description = "Target temperature in degrees Celsius (optional)";
        selector.number = {
          min = 16;
          max = 30;
          step = 1;
        };
      };
    };
    sequence = [
      {
        variables = {
          entity = "{{ '${bedroom}' if (aircon | default('living room') | lower) == 'bedroom' else '${living}' }}";
          want = "{{ (hvac_mode | default('', true) | lower) or ('keep' if temperature is defined and temperature not in [none, ''] else 'cool') }}";
          temp = "{{ temperature | default(none) }}";
        };
      }
      {
        "if" = [ { condition = "template"; value_template = "{{ states(entity) in ['unavailable', 'unknown'] }}"; } ];
        "then" = [
          { variables.result = "{{ {'error': 'that aircon is offline'} }}"; }
          { stop = "offline"; response_variable = "result"; }
        ];
      }
      {
        choose = [
          {
            conditions = [ { condition = "template"; value_template = "{{ want == 'off' }}"; } ];
            sequence = [ { action = "climate.set_hvac_mode"; target.entity_id = "{{ entity }}"; data.hvac_mode = "off"; } ];
          }
          {
            conditions = [ { condition = "template"; value_template = "{{ want == 'keep' and temp is not none }}"; } ];
            sequence = [ { action = "climate.set_temperature"; target.entity_id = "{{ entity }}"; data.temperature = "{{ temp | float }}"; } ];
          }
          {
            conditions = [ { condition = "template"; value_template = "{{ want != 'keep' and temp is not none }}"; } ];
            sequence = [ { action = "climate.set_temperature"; target.entity_id = "{{ entity }}"; data = { temperature = "{{ temp | float }}"; hvac_mode = "{{ want }}"; }; } ];
          }
          {
            conditions = [ { condition = "template"; value_template = "{{ want != 'keep' }}"; } ];
            sequence = [ { action = "climate.set_hvac_mode"; target.entity_id = "{{ entity }}"; data.hvac_mode = "{{ want }}"; } ];
          }
        ];
      }
      # ESPHome confirms by a state push after the call returns: wait for it
      # (bounded), so the result reports the new state, not the old one.
      {
        wait_template = "{{ (want == 'keep' or states(entity) == want) and (temp is none or (state_attr(entity, 'temperature') | float(0)) == (temp | float(0))) }}";
        timeout = 3;
        continue_on_timeout = true;
      }
      {
        variables.result = "{{ {'state': states(entity), 'temperature': state_attr(entity, 'temperature')} }}";
      }
      { stop = "done"; response_variable = "result"; }
    ];
  };
  packageFile = pkgs.writeText "aircon.yaml" (builtins.toJSON package);

  # ESPHome's entities: only renamed/aliased/exposed (create = false), so
  # platform/unique_id/name are placeholders the seed never uses. The seed
  # runs at every HA start: names and aliases edited in HA's UI for these
  # entities are put back (the same policy as the TV scripts).
  entity = entity_id: area_id: rename: aliases: expose: {
    inherit entity_id area_id rename aliases expose;
    platform = "esphome";
    unique_id = entity_id;
    name = rename;
    create = false;
  };
  entities = pkgs.writeText "aircon-entities.json" (builtins.toJSON [
    (entity living "living_room" "Living room aircon" [ "Aircon" "Air conditioner" "AC" "Klimaanlage" "Klima" "Wohnzimmer Klimaanlage" "แอร์" "แอร์ห้องนั่งเล่น" ] true)
    (entity bedroom "bedroom" "Bedroom aircon" [ "Schlafzimmer Klimaanlage" "แอร์ห้องนอน" ] true)
    (entity "climate.mitsubishi_ac_my_heat_pump" "living_room" "Mitsubishi heat pump" [ ] false)
    (entity "button.aircon_living_room_ac_display_toggle" "living_room" "Living room aircon display" [ "Aircon display" "Klimaanlage Display" ] true)
    (entity "button.aircon_bed_room_ac_display_toggle" "bedroom" "Bedroom aircon display" [ ] true)
    {
      entity_id = "script.aircon_set";
      platform = "script";
      unique_id = "aircon_set";
      name = "Aircon set";
      area_id = "living_room";
      # No aliases: a script alias "aircon" would make the name "Aircon"
      # match two entities (the climate and the script) in HassTurnOn.
      aliases = [ ];
      expose = true;
    }
  ]);
in
{
  systemd.services.home-assistant.serviceConfig.ExecStartPre = lib.mkAfter [
    "-${pkgs.coreutils}/bin/mkdir -p ${configDir}/packages"
    "-${pkgs.coreutils}/bin/ln -sfn ${packageFile} ${configDir}/packages/aircon.yaml"
    "-${pkgs.python3.interpreter} ${../tv-remote/ha_seed.py} ${configDir} ${entities}"
  ];
}
