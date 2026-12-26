# The gradle + androidenv + mitm-cache APK builder shared by ./default.nix
# (the Hermes phone apps) and hyperconfig's own apps (e.g. Voice Unlock,
# modules/nixos/voice-gateway/android): one SDK, one recipe. The APK comes
# out UNSIGNED and zip-aligned; ../../modules/android-apps.nix signs it.
#
# app { pname; version; src; patches ? [ ]; jdks; task; apkGlob; deps;
#       extraGradleFlags ? [ ]; native ? false; postPatch ? ""; }
# native: the app compiles C/C++ (adds the NDK and CMake to the SDK).
# Keep additions conditional: an app whose derivation changes is rebuilt,
# and its lock may name Google index files that have moved on since.
{
  lib,
  stdenv,
  gradle_9,
  jdk21_headless,
  androidenv,
  git,
  which,
}:
let
  mkSdk =
    native:
    (androidenv.composeAndroidPackages ({
      platformToolsVersion = "37.0.1";
      buildToolsVersions = [
        "36.0.0"
        "37.0.0"
      ];
      platformVersions = [
        "36"
        "37.0"
        # Hermes Mobile >= 3.7 compiles against the minor platform 37.1.
        "37.1"
      ];
      includeEmulator = false;
      includeSystemImages = false;
      includeNDK = native;
    }
    // lib.optionalAttrs native {
      ndkVersions = [ "28.2.13676358" ];
      cmakeVersions = [ "3.22.1" ];
    })).androidsdk;
  homeOf = sdk: "${sdk}/libexec/android-sdk";
  sdk = mkSdk false;

  app =
    {
      pname,
      version,
      src,
      patches ? [ ],
      jdks,
      task,
      apkGlob,
      deps,
      extraGradleFlags ? [ ],
      native ? false,
      postPatch ? "",
    }:
    let
      androidHome = homeOf (mkSdk native);
    in
    stdenv.mkDerivation (finalAttrs: lib.optionalAttrs (postPatch != "") { inherit postPatch; } // {
      inherit
        pname
        version
        src
        patches
        ;
      nativeBuildInputs = [
        gradle_9
        jdk21_headless
        git
      ]
      ++ lib.optional native which;
      mitmCache = gradle_9.fetchDeps {
        pkg = finalAttrs.finalPackage;
        data = deps;
      };
      # Gradle runs on JDK 21; the app's toolchain (17 or 21) comes from the
      # store, never from foojay's downloader.
      env = {
        JAVA_HOME = jdk21_headless.home;
        ANDROID_HOME = androidHome;
        ANDROID_SDK_ROOT = androidHome;
      };
      gradleFlags = [
        "-Dorg.gradle.java.installations.auto-download=false"
        "-Dorg.gradle.java.installations.auto-detect=false"
        "-Dorg.gradle.java.installations.paths=${lib.concatMapStringsSep "," (j: j.home) jdks}"
        "-Dorg.gradle.configuration-cache=false"
        "-Dorg.gradle.caching=false"
        # The SDK's own aapt2: the one in Maven is a dynamically linked
        # binary for FHS systems.
        "-Pandroid.aapt2FromMavenOverride=${androidHome}/build-tools/37.0.0/aapt2"
      ]
      ++ extraGradleFlags;
      gradleBuildTask = task;
      # Recording the deps runs the real build: the generic nixDownloadDeps
      # resolves every configuration, which AGP's variants refuse.
      gradleUpdateTask = task;
      # Hermes Mobile asks git for the commit it embeds (GIT_SHA).
      preBuild = ''
        git init -q && git -c user.email=b@b -c user.name=b commit -q --allow-empty -m build
      '';
      installPhase = ''
        runHook preInstall
        mkdir -p $out
        apk=$(echo ${apkGlob})
        ${androidHome}/build-tools/37.0.0/zipalign -c -P 16 4 "$apk"
        cp "$apk" $out/${pname}-${version}-unsigned.apk
        runHook postInstall
      '';
      dontFixup = true;
      passthru.apk = "${pname}-${version}-unsigned.apk";
      passthru.buildTools = "${androidHome}/build-tools/37.0.0";
      meta.platforms = [ "x86_64-linux" ];
    });
in
{
  inherit app sdk;
  androidHome = homeOf sdk;
}
