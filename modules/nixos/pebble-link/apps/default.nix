# Faces and apps for the watch, as .pbw packages; ./buildPebbleApp.nix
# builds them, `nix build .#pebble-apps.<name>` one of them.
# Which of them are on the watch: machines/som/pebble-watch.nix.
#
# A new one is an attribute here: buildPebbleApp with a pinned source and
# patches next to this file or, for an app that needs webpack, a release:
#   timestyle = fetchurl { url = "https://.../timestyle.pbw"; hash = "..."; };
{
  lib,
  callPackage,
  fetchFromGitHub,
  stdenv,
}:
let
  inherit (callPackage ./buildPebbleApp.nix { }) buildPebbleApp;

  # The same app again under a name and uuid of its own: one build holds one
  # server, and the watch keeps apps apart by uuid. The name is in the watch's
  # menu and above the first screen.
  homeAssistantFor =
    { name, uuid }:
    homeAssistant.overrideAttrs (old: {
      pname = "home-assistant-${lib.toLower name}";
      postPatch = old.postPatch + ''
        substituteInPlace appinfo.json \
          --replace-fail '"longName": "Home Assistant"' '"longName": "${name}"' \
          --replace-fail '"shortName": "Home Assistant"' '"shortName": "${name}"' \
          --replace-fail d75f6046-9504-4d50-ad01-8d7ec23a6138 ${uuid}
        substituteInPlace src/js/app/pages/MainMenuPage.js --replace-fail "title: 'Home Assistant'" "title: '${name}'"
      '';
    });

  # Home Assistant on the watch: Home Assistant WS (MIT) without its settings
  # page (it opened a foreign website with the token in the address), its
  # plugin for other apps, account and timeline tokens and location. Address,
  # token and the rows of the first screen are put in at the installation
  # (../server/preset.py). A press on such a row acts, a long press opens it;
  # an air conditioner goes to `cool`, never through `turn_on`, which may heat.
  # When there is no answer the screen says so. Needs `network`.
  homeAssistant = buildPebbleApp {
    pname = "home-assistant";
    version = "5.0";
    file = "home-assistant.pbw";
    src = fetchFromGitHub {
      owner = "skylord123";
      repo = "pebble-home-assistant-ws";
      rev = "a30da95e4b5979e32b258819656219490e7ddd24";
      hash = "sha256-X+SStZvZY1BstP3lGGR0NUKKe0zvKvO713CBvn6e5Vg=";
    };
    patches = [ ./home-assistant.patch ];
    postPatch = ''
      rm -r config plugin src/js/clay.js src/js/ui/tests.js src/js/app/ConfigBridge.js \
        waftools/bundle_config_page.py
    '';
  };
in
{
  # Core Devices' Sliding Text with the heart rate at the bottom.
  sliding-text = buildPebbleApp {
    pname = "sliding-text";
    version = "1.0.3";
    file = "sliding-text.pbw";
    src = fetchFromGitHub {
      owner = "coredevices";
      repo = "pebble-apps";
      rev = "1df23e15a908cece10649d8dff1ac07ca85a53a8";
      rootDir = "sliding-text";
      hash = "sha256-sbUWeqBHz9wHulKat67R7p9Iky92etOrNwsuZosz9IA=";
    };
    patches = [ ./sliding-text-heart-rate.patch ];
  };

  # Our own light face: time, weather now, heart rate and the forecast in steps
  # of three hours. Its phone script asks Open-Meteo, so it needs `network` and
  # `location`. MIT; the digits are rendered from Rubik (OFL, Rubik-OFL.txt).
  ahead = buildPebbleApp {
    pname = "ahead";
    version = "1.0.3";
    file = "ahead.pbw";
    src = ./ahead;
  };

  # Stopgap TV remote by tilting and pinching (../../tv-remote/mouse.nix). Not
  # in machines/som/pebble-watch.nix: what is installed carries a token, put in
  # by ../../tv-remote/stamp-mouse.py.
  tv-mouse = buildPebbleApp {
    pname = "tv-mouse";
    version = "1.4.0";
    file = "tv-mouse.pbw";
    src = fetchFromGitHub {
      owner = "TheBart91";
      repo = "pebble-mouse";
      rev = "4a82a0bd0ec8e09cd8a374cc60601d52f8a1a712";
      rootDir = "pebble-app";
      hash = "sha256-7f+6UHWs+F6aJSKywf5vBb759CBsmcr3VOcik/ijsaI=";
    };
    patches = [ ../../tv-remote/mouse-app/relay.patch ];
    # Without webpack the phone script has to have this name.
    postPatch = ''
      mkdir -p src/js
      mv src/pkjs/index.js src/js/pebble-js-app.js
    '';
  };

  # Moves an arrow on the TV with the forearm. Needs the gyroscope calls of our
  # own firmware (0xf0 = the version it keeps for them) and ../../tv-remote/pointer.
  tv-pointer = buildPebbleApp {
    pname = "tv-pointer";
    version = "1.3.0";
    file = "tv-pointer.pbw";
    src = ./tv-pointer;
    sdkMinor = "0xf0";
    nativeCheckInputs = [ stdenv.cc ];
    doCheck = true;
    checkPhase = "export CC=cc; python3 test/test_pointer.py && python3 test/test_main.py";
  };

  home-assistant = homeAssistant;
  # Two houses, two servers: machines/som/pebble-link-roman.nix.
  home-assistant-casa = homeAssistantFor {
    name = "Casa";
    uuid = "bdce257f-2494-40ba-9d34-4e9ebde472b4";
  };
  home-assistant-playa = homeAssistantFor {
    name = "Playa";
    uuid = "418c251a-66fb-4768-8210-c48a92e91834";
  };
}
