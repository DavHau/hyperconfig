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
    version = "1.0.2";
    file = "ahead.pbw";
    src = ./ahead;
  };
}
