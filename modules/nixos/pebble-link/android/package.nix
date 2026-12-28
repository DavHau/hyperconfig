# The phone app of the Pebble link, unsigned and zip-aligned: Gravel
# (github.com/david-cant-code/pebble-app-degoogled, the de-googled fork of the
# Core Devices app) at a release tag, plus ./patches (`git am` order) and the
# gradle module ./link, which holds everything of ours. Built by hyperhermes'
# Android builder (hyperhermes/pkgs/android-apps/builder.nix); wired as
# packages.pebble-link-apk (../../../flake-parts/pebble-link.nix). It names no
# server: ../stamp-apk.sh adds the address and certificate afterwards.
#
# Two derivations: `base` builds upstream, the patches and an empty ./link and
# keeps the gradle tree; the app continues from it, so a change in ./link does
# not compile upstream again. `scratch` builds all in one go, to the same bytes.
# `dev` is the edit loop outside the sandbox (./dev.sh).
#
# Refresh the lock after changing the version or gradle files (repo root):
#   nix build .#pebble-link-apk.mitmCache.updateScript -o $TMPDIR/upd && $TMPDIR/upd
{
  lib,
  app,
  fetchFromGitHub,
  jdk21_headless,
  zstd,
  writeShellApplication,
  gradle_9,
  git,
  rsync,
  gnupatch,
}:
let
  gravel = "0.5.2";
  # Must rise with every build that should reach the phone.
  versionCode = 18;

  build =
    {
      version,
      versionCode,
      link,
    }:
    (app {
      pname = "pebble-link";
      inherit version;
      task = ":androidApp:assembleRelease";
      src = fetchFromGitHub {
        owner = "david-cant-code";
        repo = "pebble-app-degoogled";
        tag = gravel;
        fetchSubmodules = true;
        hash = "sha256-/mPRhiIaf9i+4BU6k26zRk29SHE2Ww51eoh0kI9HXsg=";
      };
      patches = map (n: ./patches + "/${n}") (builtins.attrNames (builtins.readDir ./patches));
      postPatch = ''
        cp -r ${link} link
        chmod -R u+w link
        export GRADLE_USER_HOME=$NIX_BUILD_TOP/gradle-home
      '';
      jdks = [ jdk21_headless ];
      native = true;
      extraGradleFlags = [
        "-PversionName=${version}"
        "-PversionCode=${toString versionCode}"
      ];
      apkGlob = "androidApp/build/outputs/apk/release/androidApp-release-unsigned.apk";
      deps = ./deps.json;
    }).overrideAttrs
      (o: {
        # The commit's hash is built into the app: with a fixed date the same
        # sources give the same APK.
        env = o.env // {
          GIT_AUTHOR_DATE = "@315532800 +0000";
          GIT_COMMITTER_DATE = "@315532800 +0000";
        };
      });

  version = "${gravel}-${toString versionCode}";

  # Everything in one go, as the lock's refresh needs it.
  scratch = build {
    inherit version versionCode;
    link = ./link;
  };

  base =
    (build {
      version = "${gravel}-base";
      versionCode = 1;
      link = lib.fileset.toSource {
        root = ./link;
        fileset = ./link/build.gradle.kts;
      };
    }).overrideAttrs
      (o: {
        nativeBuildInputs = o.nativeBuildInputs ++ [ zstd ];
        installPhase = ''
          mkdir $out
          tar -C $NIX_BUILD_TOP -cf - source gradle-home | zstd -T0 -3 -o $out/tree.tar.zst
        '';
      });

  # ./dev.sh, with the same SDK, JDK and gradle flags as the build above.
  dev = writeShellApplication {
    name = "pebble-link-dev";
    runtimeInputs = [
      gradle_9
      git
      gnupatch
      rsync
    ];
    text = ''
      ${lib.toShellVars {
        UPSTREAM = scratch.src;
        FLAGS = lib.filter (f: !lib.hasInfix "configuration-cache" f && !lib.hasInfix "caching" f) scratch.gradleFlags;
      }}
      export JAVA_HOME=${scratch.JAVA_HOME} ANDROID_HOME=${scratch.ANDROID_HOME} ANDROID_SDK_ROOT=${scratch.ANDROID_HOME}
      ${builtins.readFile ./dev.sh}
    '';
  };
in
scratch.overrideAttrs (o: {
  nativeBuildInputs = o.nativeBuildInputs ++ [ zstd ];
  inherit (scratch) mitmCache;
  patches = [ ];
  src = "${base}/tree.tar.zst";
  sourceRoot = "source";
  postPatch = "rm -r link\n" + o.postPatch;
  preBuild = "";
  passthru = o.passthru // {
    inherit base scratch dev versionCode;
  };
})
