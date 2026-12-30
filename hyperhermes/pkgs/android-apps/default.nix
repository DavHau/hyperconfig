# The third-party Hermes phone apps, built from their release tags with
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
  unzip,
}:
let
  inherit (callPackage ./builder.nix { }) app;
in
{
  hermes-mobile = app {
    pname = "hermes-mobile";
    # Upstream's version, then our patch level: Obtainium offers an update by
    # the file name, so a changed patch needs a new one.
    version = "5.6.0.1";
    src = fetchFromGitHub {
      owner = "Hy4ri";
      repo = "hermes-mobile";
      tag = "v5.6.0";
      hash = "sha256-hvNGvHeoGc+/AcK1ylX4qxRv1I9G+qoggr4LfGEAMD0=";
    };
    # Release signing is ours (the module); since v4 upstream's release
    # build type signs with nothing (its CI signs outside Gradle).
    patches = [
      ./hermes-mobile-keep-socket-on-app-switch.patch
      ./hermes-mobile-queue-unpark-on-send.patch
      ./hermes-mobile-assist-no-listen-for-apps.patch
    ];
    jdks = [ jdk21_headless ];
    task = ":app:assembleRelease";
    extraGradleFlags = [
      "-PversionName=5.6.0.1"
      "-PversionCode=50600"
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

  kyllene =
    (app {
      pname = "kyllene";
      version = "0.24.0.1"; # upstream's, then our patch level (above)
      src = fetchFromGitHub {
        owner = "Giton22";
        repo = "kyllene";
        tag = "v0.24.0";
        hash = "sha256-CHSOXRfIrsAUCq9DV6lqYgv2yTPzVUiO2MY0l8u8lSY=";
      };
      patches = [ ./kyllene-harden.patch ];
      # Upstream runs Gradle's daemon on a JetBrains JDK 25 it downloads. The
      # version with our patch level: -PappVersion takes three numbers only.
      postPatch = ''
        rm gradle/gradle-daemon-jvm.properties
        substituteInPlace androidApp/build.gradle.kts \
          --replace-fail 'versionName = appVersion' 'versionName = "0.24.0.1"'
      '';
      jdks = [ jdk21_headless ];
      extraPlatforms = [ "37.2" ];
      # The foss flavor: no Google Play Services. Without -PreleasesRepo the app
      # never looks for updates, and without keystore.properties it stays unsigned.
      task = ":androidApp:assembleFossRelease";
      apkGlob = "androidApp/build/outputs/apk/foss/release/androidApp-foss-release-unsigned.apk";
      deps = ./deps-kyllene.json;
    }).overrideAttrs
      (old: {
        nativeBuildInputs = old.nativeBuildInputs ++ [ unzip ];
        # The APK names the commit it was built from, here the builder's empty one:
        # with a fixed date two builds are equal.
        env = (old.env or { }) // {
          GIT_AUTHOR_DATE = "@315532800 +0000";
          GIT_COMMITTER_DATE = "@315532800 +0000";
        };
        # No Google Play Services, Firebase or ML Kit: neither by the names in the
        # APK's dex files nor by the original ones in R8's mapping (it renames).
        postInstall = ''
          google='com[./]google[./](android[./]gms|firebase|mlkit|android[./]play|android[./]datatransport)[./]'
          mkdir dex && (cd dex && unzip -q "$out"/*.apk 'classes*.dex')
          for d in dex/*.dex; do "$ANDROID_HOME/build-tools/37.0.0/dexdump" "$d"; done | grep 'Class descriptor' > classes
          grep -E '^[^ #].* -> .*:$' androidApp/build/outputs/mapping/fossRelease/mapping.txt > mapping
          grep -q 'dev.hermeskotlin.android.HeraldActivity' mapping
          echo "$(wc -l < classes) classes in the APK, $(wc -l < mapping) in R8's mapping"
          if grep -E "$google" classes mapping; then echo "Google components in the APK" >&2; exit 1; fi
        '';
      });
}
