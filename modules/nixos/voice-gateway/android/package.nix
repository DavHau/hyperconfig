# Voice Unlock (./app), unsigned and zip-aligned, built by hyperhermes'
# Android builder (hyperhermes/pkgs/android-apps/builder.nix: gradle through
# mitm-cache with the lock ./deps.json). Wired as packages.voice-unlock-apk
# (../../../flake-parts/voice-unlock.nix).
#
# Refresh the lock after changing the gradle files (from the repo root):
#   nix build .#voice-unlock-apk.mitmCache.updateScript -o $TMPDIR/upd && $TMPDIR/upd
{
  app,
  lib,
  jdk21_headless,
}:
let
  version = "1.0.0";
in
app {
  pname = "voice-unlock";
  inherit version;
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./app
      ./build.gradle.kts
      ./settings.gradle.kts
      ./gradle.properties
    ];
  };
  jdks = [ jdk21_headless ];
  task = ":app:assembleRelease";
  extraGradleFlags = [
    "-PversionName=${version}"
    "-PversionCode=10000"
  ];
  apkGlob = "app/build/outputs/apk/release/app-release-unsigned.apk";
  deps = ./deps.json;
}
