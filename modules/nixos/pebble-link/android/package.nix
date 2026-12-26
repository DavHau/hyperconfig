# The phone app of the Pebble link, unsigned and zip-aligned: Gravel
# (github.com/david-cant-code/pebble-app-degoogled, the de-googled fork of the
# Core Devices app) at a release tag, plus ./patches (`git am` order) and the
# gradle module ./link, which holds everything of ours. Built by hyperhermes'
# Android builder (hyperhermes/pkgs/android-apps/builder.nix); wired as
# packages.pebble-link-apk (../../../flake-parts/pebble-link.nix). It names no
# server: ../stamp-apk.sh adds the address and certificate afterwards.
#
# Refresh the lock after changing the version or gradle files (repo root):
#   nix build .#pebble-link-apk.mitmCache.updateScript -o $TMPDIR/upd && $TMPDIR/upd
{
  app,
  fetchFromGitHub,
  jdk21_headless,
}:
let
  gravel = "0.5.2";
  # Must rise with every build that should reach the phone.
  versionCode = 1;
in
app {
  pname = "pebble-link";
  version = "${gravel}-${toString versionCode}";
  src = fetchFromGitHub {
    owner = "david-cant-code";
    repo = "pebble-app-degoogled";
    tag = gravel;
    fetchSubmodules = true;
    hash = "sha256-/mPRhiIaf9i+4BU6k26zRk29SHE2Ww51eoh0kI9HXsg=";
  };
  patches = map (n: ./patches + "/${n}") (builtins.attrNames (builtins.readDir ./patches));
  postPatch = ''
    cp -r ${./link} link
    chmod -R u+w link
  '';
  jdks = [ jdk21_headless ];
  native = true;
  task = ":androidApp:assembleRelease";
  extraGradleFlags = [
    "-PversionName=${gravel}-${toString versionCode}"
    "-PversionCode=${toString versionCode}"
  ];
  apkGlob = "androidApp/build/outputs/apk/release/androidApp-release-unsigned.apk";
  deps = ./deps.json;
}
