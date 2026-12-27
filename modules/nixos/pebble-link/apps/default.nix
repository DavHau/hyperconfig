# Faces and apps for the watch, as .pbw packages; ./buildPebbleApp.nix
# builds them, `nix build .#pebble-apps.<name>` one of them.
# Which of them are on the watch: machines/som/pebble-watch.nix.
#
# A new one is an attribute here: buildPebbleApp with a pinned source and
# patches next to this file or, for an app that needs webpack, a release:
#   timestyle = fetchurl { url = "https://.../timestyle.pbw"; hash = "..."; };
{ callPackage, fetchFromGitHub }:
let
  inherit (callPackage ./buildPebbleApp.nix { }) buildPebbleApp;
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
}
