# The Voice Unlock watchapp (.pbw) for the Pebble Time 2 (emery; basalt and
# diorite too), built with buildPebbleApp (../../pebble-link/apps/).
# Wired as packages.voice-unlock-pbw (../../../flake-parts/voice-unlock.nix);
# edi serves it at https://voice.davhau.com/pebble/voice-unlock.pbw.
#
# demo = true builds the screenshot variant (a sample code on start, no
# phone needed) for ./test-emulator.sh.
{
  lib,
  callPackage,
  demo ? false,
}:
(callPackage ../../pebble-link/apps/buildPebbleApp.nix { }).buildPebbleApp {
  pname = "voice-unlock-pbw" + lib.optionalString demo "-demo";
  version = "1.0.0";
  file = "voice-unlock.pbw";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./src
      ./package.json
      ./wscript
    ];
  };
  env = lib.optionalAttrs demo { CFLAGS = "-DVOICE_UNLOCK_DEMO"; };
}
