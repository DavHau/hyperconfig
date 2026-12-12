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
    version = "3.5.3";
    src = fetchFromGitHub {
      owner = "Hy4ri";
      repo = "hermes-mobile";
      tag = "v3.5.3";
      hash = "sha256-JLj9oycW1BDQuTezsBJXCYHVh/wuSm2NpUnN5PLh5BE=";
    };
    # Release signing is ours (the module); upstream's config would demand
    # its CI keystore.
    patches = [
      ./hermes-mobile-keep-socket-on-app-switch.patch
      ./hermes-mobile-unsigned-release.patch
    ];
    jdks = [ jdk21_headless ];
    task = ":app:assembleRelease";
    extraGradleFlags = [
      "-PversionName=3.5.3"
      "-PversionCode=30503"
    ];
    apkGlob = "app/build/outputs/apk/release/app-release-unsigned.apk";
    deps = ./deps-hermes-mobile.json;
  };

  hermes-relay = app {
    pname = "hermes-relay";
    version = "1.19.0";
    src = fetchFromGitHub {
      owner = "Codename-11";
      repo = "hermes-relay";
      tag = "android-v1.19.0";
      hash = "sha256-KZyy8sZo1Wgq3/IhASkBVzIFcdNW0xke4yGx8XCdJrw=";
    };
    patches = [
      ./hermes-relay-keep-composer-on-resume.patch
      ./hermes-relay-unsigned-release.patch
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
