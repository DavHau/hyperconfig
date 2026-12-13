# Headwind MDM's Android agent (h-mdm/hmdm-android), built from its
# release tag for our server (../default.nix), unsigned and zip-aligned, by
# hyperhermes' Android builder (gradle through mitm-cache with the lock
# ./deps.json). Wired as packages.headwind-mdm-agent-apk
# (../../../flake-parts/headwind-mdm.nix); som signs it (../agent-sign.nix).
#
# Changes to upstream, all in postPatch (no patch file to rebase):
#   - build.gradle's server settings: BASE_URL/SECONDARY_BASE_URL our
#     public name, SERVER_PROJECT "" (the web app is Tomcat's ROOT), no
#     server-URL prompt, device id entered (or pushed as hmdm_init.json)
#     rather than derived from IMEI/serial.
#   - The two shared secrets (REQUEST_SIGNATURE = the server's hash.secret,
#     LIBRARY_API_KEY) are NOT compiled in: upstream keeps them in
#     BuildConfig, i.e. in the store. They are read at runtime from the
#     classpath resource `hyper-secrets.properties` at the APK's root, which
#     the signing unit adds from clan vars before zipalign + apksigner. No
#     resource: the app throws at first use (fails closed, never falls back
#     to upstream's public defaults).
#   - jcenter() (shut down) -> mavenCentral(); compileSdk 34 -> 36 and
#     build-tools 36.0.0 (the builder's SDK; targetSdk stays 34, so runtime
#     behaviour is unchanged).
#   - Gradle 8 (AGP 8.13 predates Gradle 9): the flake part hands the
#     builder gradle_8.
# Upstream's res/xml/device_admin.xml already declares
# <support-transfer-ownership/> (device ownership can move to another app
# of ours later, DevicePolicyManager.transferOwnership, API 28+): the build
# asserts it so a future tag cannot silently drop it.
#
# Refresh the lock after a version bump (from the repo root):
#   nix build .#headwind-mdm-agent-apk.mitmCache.updateScript -o $TMPDIR/upd && $TMPDIR/upd
{
  app,
  lib,
  fetchFromGitHub,
  jdk21_headless,
  baseUrl ? "https://mdm.davhau.com",
}:
let
  version = "6.42";
  field = name: value: ''
    grep -q 'buildConfigField("[A-Za-z]*", "${name}",' app/build.gradle
    sed -i 's|buildConfigField("\([A-Za-z]*\)", "${name}", .*)|buildConfigField("\1", "${name}", ${value})|' app/build.gradle
  '';
  str = s: ''"\\"${s}\\""'';
in
(app {
  pname = "headwind-mdm-agent";
  inherit version;
  src = fetchFromGitHub {
    owner = "h-mdm";
    repo = "hmdm-android";
    tag = "v${version}";
    hash = "sha256-C0kh4dGKNqRrGRLmaavnTT8MnuAOD0fG3EX9qgZy9n0=";
  };
  jdks = [ jdk21_headless ];
  task = ":app:assembleOpensourceRelease";
  apkGlob = "app/build/outputs/apk/opensource/release/app-opensource-release-unsigned.apk";
  deps = ./deps.json;
}).overrideAttrs
  (old: {
    postPatch = (old.postPatch or "") + ''
      grep -q '<support-transfer-ownership */>' app/src/main/res/xml/device_admin.xml

      sed -i 's/jcenter()/mavenCentral()/' build.gradle app/build.gradle
      sed -i 's/compileSdkVersion 34/compileSdkVersion 36\n    buildToolsVersion "36.0.0"/' app/build.gradle lib/build.gradle
      ${field "BASE_URL" (str baseUrl)}
      ${field "SECONDARY_BASE_URL" (str baseUrl)}
      ${field "SERVER_PROJECT" (str "")}
      ${field "REQUEST_SERVER_URL" ''"false"''}
      ${field "DEVICE_ID_CHOICE" (str "user")}
      ${field "TRUST_ANY_CERTIFICATE" ''"false"''}
      ${field "CHECK_SIGNATURE" ''"true"''}
      # placeholders only: the real values come from hyper-secrets.properties
      ${field "REQUEST_SIGNATURE" (str "unused")}
      ${field "LIBRARY_API_KEY" (str "unused")}

      cat > app/src/main/java/com/hmdm/launcher/HyperSecrets.java <<'EOF'
      package com.hmdm.launcher;

      import java.io.InputStream;
      import java.util.Properties;

      // The shared secrets, added to the APK at signing time (never built in).
      public final class HyperSecrets {
          public static final String REQUEST_SIGNATURE;
          public static final String LIBRARY_API_KEY;

          static {
              Properties p = new Properties();
              try (InputStream in = HyperSecrets.class.getClassLoader()
                      .getResourceAsStream("hyper-secrets.properties")) {
                  if (in == null) {
                      throw new IllegalStateException("hyper-secrets.properties missing");
                  }
                  p.load(in);
              } catch (java.io.IOException e) {
                  throw new IllegalStateException(e);
              }
              REQUEST_SIGNATURE = require(p, "request_signature");
              LIBRARY_API_KEY = require(p, "library_api_key");
          }

          private static String require(Properties p, String key) {
              String v = p.getProperty(key);
              if (v == null || v.isEmpty()) {
                  throw new IllegalStateException(key + " missing");
              }
              return v;
          }

          private HyperSecrets() {}
      }
      EOF
      for f in $(grep -rl 'BuildConfig\.\(REQUEST_SIGNATURE\|LIBRARY_API_KEY\)' app/src); do
        sed -i 's/BuildConfig\.REQUEST_SIGNATURE/com.hmdm.launcher.HyperSecrets.REQUEST_SIGNATURE/g; s/BuildConfig\.LIBRARY_API_KEY/com.hmdm.launcher.HyperSecrets.LIBRARY_API_KEY/g' "$f"
      done
      ! grep -rq 'BuildConfig\.\(REQUEST_SIGNATURE\|LIBRARY_API_KEY\)' app/src
    '';
    passthru = old.passthru // {
      packageName = "com.hmdm.launcher";
      adminReceiver = "com.hmdm.launcher/.AdminReceiver";
      versionCode = 16420;
    };
  })
