# The two third-party Hermes phone apps, built from their release tags with
# our patches (./README.md says which and why). The APKs come out UNSIGNED
# and zip-aligned: a signature needs the key, which lives in clan vars
# (generator android-app-signing) and so never in the store:
# ../../modules/android-apps.nix signs them on the host and serves them.
#
# Dependencies: gradle's own downloads run through nixpkgs' mitm-cache with
# per-app lock files (deps-<app>.json), recorded against the flake's own
# nixpkgs-android-apps; refresh as ./README.md says (Updating).
{
  callPackage,
  fetchFromGitHub,
  jdk17_headless,
  jdk21_headless,
}:
let
  inherit (callPackage ./builder.nix { }) app;
in
{
  hermes-mobile = app {
    pname = "hermes-mobile";
    # Upstream's version, then our patch level: Obtainium offers an update by
    # the file name, so a changed patch needs a new one.
    version = "5.3.5.1";
    src = fetchFromGitHub {
      owner = "Hy4ri";
      repo = "hermes-mobile";
      tag = "v5.3.5";
      hash = "sha256-Ai5lcFbirtsWjgKJx5hRxJ7SIktgie5uEmg2Ml+JWZ0=";
    };
    # Release signing is ours (the module); since v4 upstream's release
    # build type signs with nothing (its CI signs outside Gradle).
    patches = [
      ./hermes-mobile-keep-socket-on-app-switch.patch
      ./hermes-mobile-queue-unpark-on-send.patch
    ];
    jdks = [ jdk21_headless ];
    task = ":app:assembleRelease";
    extraGradleFlags = [
      "-PversionName=5.3.5.1"
      "-PversionCode=50305"
    ];
    apkGlob = "app/build/outputs/apk/release/app-release-unsigned.apk";
    deps = ./deps-hermes-mobile.json;
  };

  hermes-relay = app {
    pname = "hermes-relay";
    version = "1.19.0.2"; # upstream's, then our patch level (above)
    src = fetchFromGitHub {
      owner = "Codename-11";
      repo = "hermes-relay";
      tag = "android-v1.19.0";
      hash = "sha256-KZyy8sZo1Wgq3/IhASkBVzIFcdNW0xke4yGx8XCdJrw=";
    };
    patches = [
      ./hermes-relay-keep-composer-on-resume.patch
      ./hermes-relay-unsigned-release.patch
      ./hermes-relay-queue-unpark-on-send.patch
      ./hermes-relay-queue-server-turn.patch
    ];
    jdks = [
      jdk17_headless
      jdk21_headless
    ];
    # The sideload flavor: package com.axiomlabs.hermesrelay.sideload, the
    # one Dave had from the GitHub releases.
    task = ":app:assembleSideloadRelease";
    apkGlob = "app/build/outputs/apk/sideload/release/hermes-relay-*-sideload-release-unsigned.apk";
    deps = ./deps-hermes-relay.json;
  };
}
