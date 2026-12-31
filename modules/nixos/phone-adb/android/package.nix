# The phone app of ../README.md, unsigned and zip-aligned, built by hyperhermes'
# Android builder (hyperhermes/pkgs/android-apps/builder.nix: gradle through
# mitm-cache with the lock ./deps.json). Wired as packages.phone-adb-apk
# (../../../flake-parts/phone-adb.nix). It names no server: ../stamp-apk.sh
# adds the address and certificate afterwards.
#
# Refresh the lock after changing the gradle files (from the repo root):
#   nix build .#phone-adb-apk.mitmCache.updateScript -o $TMPDIR/upd && $TMPDIR/upd
{
  app,
  lib,
  fetchFromGitHub,
  runCommand,
  jdk21_headless,
}:
let
  # Must rise with every build that should reach a phone.
  versionCode = 1;
  version = "1.${toString versionCode}";

  # SPAKE2 as BoringSSL has it, which adb's pairing needs: LGPL-3.0, Java only.
  # Its JNI variant (android/) is not used, so there is no native code here.
  # 3.0.0 prints the pairing's private key and shared secret; an app's standard
  # output may end up in Android's log, so those lines go.
  spake2 =
    runCommand "spake2-java"
      {
        src = fetchFromGitHub {
          owner = "MuntashirAkon";
          repo = "spake2-java";
          rev = "39dc3b803874bebbaf0237bc9d6bba2ea0b3f31b"; # 3.0.0
          hash = "sha256-DlXyzCLHUR3u8TbfOf9SrG+oqWCUcrzfQH6yQULct4s=";
        };
      }
      ''
        cp -r $src/java/src/main/java $out
        chmod -R u+w $out
        find $out -name '*.java' -exec sed -i '/^ *System\.out\.print.*;$/d' {} +
        ! grep -rnE 'System\.(out|err)|printStackTrace' $out
      '';
in
(app {
  pname = "phone-adb";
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
  postPatch = "cp -r ${spake2} spake2 && chmod -R u+w spake2";
  jdks = [ jdk21_headless ];
  task = ":app:assembleRelease";
  extraGradleFlags = [
    "-PversionName=${version}"
    "-PversionCode=${toString versionCode}"
  ];
  apkGlob = "app/build/outputs/apk/release/app-release-unsigned.apk";
  deps = ./deps.json;
}).overrideAttrs
  (o: {
    passthru = o.passthru // {
      inherit versionCode spake2;
    };
  })
