# cm-pi's part of ./default.nix: HA's adb key, the tv_control helper, the HA
# package with the TV scripts, their Assist exposure, and the units
# tv-remote-pair (one-time, Dave at the TV), tv-remote-keepalive and
# tv-remote-smarttube.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.tvRemote;
  bp = pkgs.buildPackages;
  key = config.clan.core.vars.generators.tv-remote-adbkey.files.key.path;
  configDir = config.services.home-assistant.configDir;

  python = pkgs.python3.withPackages (ps: [
    ps.adb-shell
    ps.cryptography
  ]);
  helperConfig = pkgs.writeText "tv-remote.json" (
    builtins.toJSON {
      inherit (cfg) host apps deny nuvioSources;
      inherit key;
      lock = "${configDir}/.tv-remote.lock";
    }
  );
  helper = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./tv_control.py
      ./tv_play.py
    ];
  };
  tvControl = pkgs.writeShellScript "tv-control" ''
    exec ${python.interpreter} ${helper}/tv_control.py ${helperConfig} "$@"
  '';
  # What Home Assistant calls: a path that stays the same, so that a change of
  # the helper alone leaves the package below, and with it the unit, as it is
  # (2026-12-28: such a deploy stopped Home Assistant for 30 s in mid-request).
  tvControlPath = "/etc/tv-remote/tv-control";
  packageFile = pkgs.writeText "tv_remote.yaml" (builtins.toJSON package);

  # Every script calls the one shell command and returns the helper's JSON
  # ({"error": ...} when refused or the TV is unreachable).
  call = action: arg: [
    {
      action = "shell_command.tv_control";
      data = {
        inherit action arg;
      };
      response_variable = "r";
    }
    {
      variables.result = "{{ r.stdout | from_json(default={'error': r.stdout or r.stderr}) }}";
    }
    {
      stop = "done";
      response_variable = "result";
    }
  ];
  script = alias: description: fields: sequence: {
    inherit alias description fields sequence;
    mode = "queued";
    max = 5;
    icon = "mdi:television";
  };
  select = options: { select.options = options; };
  # Free text only as base64 of JSON: nothing in it can split into arguments.
  playArgs = "{{ {'title': title | default(''), 'kind': kind | default(''), 'app': app | default(''), 'season': season | default(none), 'episode': episode | default(none), 'muted': muted | default(false)} | to_json | base64_encode }}";

  package = {
    shell_command.tv_control = "${tvControlPath} {{ action }} {{ arg | default('') }}";
    script = {
      tv_open_app = script "TV open app" "Only open an app on the living-room TV (Fernseher) by name, e.g. YouTube, Netflix, Kodi, Plex, Nuvio, SmartTube: exactly the app that was named (YouTube is not SmartTube). It plays nothing: to play or watch something use tv_play. tv_status lists the installed apps." {
        app = {
          description = "The app's name as spoken, e.g. Netflix";
          required = true;
          selector.text = null;
        };
      } (call "open" "{{ app | regex_replace('[^0-9A-Za-z .+-]', '') }}");
      # parallel: a second call waits at the helper's lock, whose time
      # counts, not in HA's queue, where it could pass HA's 60 s
      tv_play = { mode = "parallel"; } // removeAttrs (script "TV play" "Play a film, a series or a YouTube video on the living-room TV (Fernseher): 'play X', 'play something', 'spiel X', 'mach einen Film an'. Works out the stream itself and switches the screen on. Without title it starts something popular: do not ask which. Takes 10-45 s; call it once. The result says playing true or false, what was started (title, year) and, if not playing, what the TV shows instead: tell exactly that." {
        title = {
          description = "The title as spoken, or what to search on YouTube. Leave out for 'something'";
          selector.text = null;
        };
        kind = {
          description = "film, series or video (YouTube). Always say series for a series";
          selector = select [ "film" "series" "video" ];
        };
        app = {
          description = "Only if an app was named; default Nuvio for film and series, SmartTube for video";
          selector = select [ "Nuvio" "SmartTube" "Jellyfin" ];
        };
        season = {
          description = "Season, only if named (series)";
          selector.number = {
            min = 1;
            max = 99;
          };
        };
        episode = {
          description = "Episode, only if named (series)";
          selector.number = {
            min = 1;
            max = 999;
          };
        };
        muted = {
          description = "true if the sound should be off";
          selector.boolean = null;
        };
      } (call "play" playArgs)) [ "mode" ];
      tv_close_app = script "TV close app" "Close (force-stop) an app on the living-room TV and go to the home screen. Without app: the app in the foreground." {
        app = {
          description = "The app to close; empty = the one on screen";
          selector.text = null;
        };
      } (call "close" "{{ app | default('') | regex_replace('[^0-9A-Za-z .+-]', '') }}");
      tv_switch_input = script "TV switch input" "Switch the living-room TV to an input/source: hdmi1 (Steam Deck), hdmi2, hdmi3, hdmi4 (soundbar ARC), tv (antenna tuner), av." {
        input = {
          description = "Input to show";
          required = true;
          selector = select [ "hdmi1" "hdmi2" "hdmi3" "hdmi4" "tv" "av" ];
        };
      } (call "input" "{{ input }}");
      tv_press_key = script "TV remote key" "Press a remote-control key on the living-room TV: navigation, ok, back, home, play/pause, stop, next, previous, rewind, fast forward, volume up/down, mute, channel up/down." {
        key = {
          description = "The key";
          required = true;
          selector = select [
            "up" "down" "left" "right" "ok" "back" "home" "menu" "settings" "info"
            "play_pause" "play" "pause" "stop" "next" "previous" "rewind" "fast_forward"
            "volume_up" "volume_down" "mute" "channel_up" "channel_down"
          ];
        };
        times = {
          description = "How often to press it (1-20, default 1)";
          selector.number = {
            min = 1;
            max = 20;
          };
        };
      } (call "key" "{{ key }} {{ times | default(1) | int }}");
      tv_set_volume = script "TV set volume" "Set the living-room TV's volume to a level from 0 to 100." {
        volume = {
          description = "Volume 0-100";
          required = true;
          selector.number = {
            min = 0;
            max = 100;
          };
        };
      } (call "volume" "{{ volume | int }}");
      tv_status = script "TV status" "What the living-room TV shows: the app in the foreground, the input (when on live TV/HDMI), the volume, and the installed apps. Only while the TV is on (switch.tv)." { } (call "status" "");
    };
  };

  # Area, aliases and Assist exposure of the scripts (./ha_seed.py).
  entities = pkgs.writeText "tv-remote-entities.json" (
    builtins.toJSON (
      lib.mapAttrsToList (name: aliases: {
        entity_id = "script.${name}";
        platform = "script";
        unique_id = name;
        name = package.script.${name}.alias;
        area_id = "living_room";
        expose = true;
        inherit aliases;
      }) {
        tv_open_app = [ "Fernseher App öffnen" "App auf dem Fernseher starten" "open app on the TV" ];
        tv_play = [ "etwas auf dem Fernseher abspielen" "Film abspielen" "play something on the TV" ];
        tv_close_app = [ "Fernseher App schließen" "App auf dem Fernseher beenden" "close app on the TV" ];
        tv_switch_input = [ "Fernseher Eingang" "Fernseher Quelle" "TV source" "TV input" ];
        tv_press_key = [ "Fernbedienung" "Fernseher Taste" "TV remote" ];
        tv_set_volume = [ "Fernseher Lautstärke" "TV volume" ];
        tv_status = [ "Fernseher Status" "was läuft auf dem Fernseher" "what is on the TV" ];
      }
    )
  );

  unit = {
    serviceConfig = {
      Type = "oneshot";
      User = "hass";
      Group = "hass";
      ExecStart = "${tvControl} ${"$"}{TV_ACTION}";
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ReadWritePaths = [ configDir ]; # the helper's lock file
      NoNewPrivileges = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
      CapabilityBoundingSet = "";
      SystemCallFilter = "@system-service";
      UMask = "0077";
      IPAddressDeny = "any";
      IPAddressAllow = cfg.host;
    };
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
  };
in
{
  imports = [ ./default.nix ];

  # HA's own adb key (2048-bit RSA, PEM): the TV authorizes it once, in
  # tv-remote-pair. Generated on the deploying host (cm-pi is cross-built).
  clan.core.vars.generators.tv-remote-adbkey = {
    # read by the helper on every call: it needs no restart on regeneration
    files.key.owner = "hass";
    runtimeInputs = [ bp.openssl ];
    script = ''
      openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$out"/key
    '';
  };

  services.home-assistant.extraComponents = [ "shell_command" ];
  environment.etc."tv-remote/tv-control".source = tvControl;

  systemd.services.home-assistant = {
    # In HA's own start (as hass), so a restart always sees the new
    # package: link it, include packages/, seed the scripts' registry.
    serviceConfig.ExecStartPre = lib.mkAfter [
      "-${pkgs.coreutils}/bin/mkdir -p ${configDir}/packages"
      "-${pkgs.coreutils}/bin/ln -sfn ${packageFile} ${configDir}/packages/tv_remote.yaml"
      "-${pkgs.python3.interpreter} -P ${./ha_seed.py} ${configDir} ${entities}"
    ];
  };

  # Run once with Dave at the TV: offers HA's public key, the TV asks
  # "Allow USB debugging?"; he ticks "Always allow" and presses Allow
  # within 90 s. Prints {"paired": true, ...} on success.
  systemd.services.tv-remote-pair = lib.recursiveUpdate unit {
    description = "Pair Home Assistant's adb key with the living-room TV (Dave presses Allow)";
    environment = {
      TV_CONTROL_PAIR = "1";
      TV_ACTION = "pair";
    };
    serviceConfig.TimeoutStartSec = 120;
  };

  # Android drops adb keys unused for 7 days: one silent status read a day.
  systemd.services.tv-remote-keepalive = lib.recursiveUpdate unit {
    description = "Keep Home Assistant's adb key on the living-room TV in use";
    environment.TV_ACTION = "status";
    serviceConfig.TimeoutStartSec = 60;
  };
  systemd.timers.tv-remote-keepalive = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "1h";
      Persistent = true;
    };
  };

  # SmartTube updates itself, and the live test (./live_test.py) plays only in
  # versions whose incognito flag is proven. One silent read a day; it fails
  # (alert fleet-unit-failed) when the TV has another version, until that is in
  # tv_play.INCOGNITO_KNOWN. A TV that does not answer changes nothing, until
  # no version was read for two weeks.
  systemd.services.tv-remote-smarttube = lib.recursiveUpdate unit {
    description = "Is the TV's SmartTube version proven for the live test";
    environment.TV_ACTION = "smarttube";
    serviceConfig.TimeoutStartSec = 60;
  };
  systemd.timers.tv-remote-smarttube = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "1h";
      Persistent = true;
    };
  };
}
